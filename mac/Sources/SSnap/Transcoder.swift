import AppKit
import AVFoundation
import CSvtAv1
import ImageIO
import os
import VideoToolbox

extension Notification.Name {
    /// Posted when files in the captures folder were added, replaced or removed.
    static let libraryChanged = Notification.Name("ssnap.libraryChanged")
}

/// Compresses saved captures as far as possible, one at a time, while the Mac is idle. Recording uses the fast hardware
/// encoder, so the slow work happens here. The queue survives a restart; a file is replaced only by a smaller, checked result.
/// Use from the main thread.
final class Transcoder: ObservableObject {
    static let shared = Transcoder()

    /// The file being compressed (0...1).
    @Published private(set) var progress: [URL: Double] = [:]
    /// The current file is on hold because the Mac is in use.
    @Published private(set) var isPaused = false
    /// Files still to compress, including the current one.
    @Published private(set) var waiting: [URL] = [] {
        didSet { UserDefaults.standard.set(waiting.map(\.path), forKey: Self.queueKey) }
    }

    /// Files the user asked to compress. They go first, don't wait for the Mac to be idle, and work with compression turned off.
    @Published private(set) var requested: Set<URL> = [] {
        didSet { if requested.isEmpty { results = Results() } }
    }
    /// What came of the requested files so far, for one message when all are done.
    private var results = Results()

    private static let queueKey = "optimizeQueue"
    private static let interval = 2.0
    /// The encoder holds up to a few GB. After this long on hold it gives them back, and the file starts over later.
    private static let maxPause = 300.0

    private var running: (url: URL, gate: Gate)?
    private var pausedAt = Date()
    private var timer: Timer?
    private let idle = IdleMonitor()
    /// "Compress Now": doesn't wait for the Mac to be idle until the queue is empty.
    @Published private(set) var isForced = false

    /// Continues what was left when SSnap last quit.
    func start() {
        let saved = UserDefaults.standard.stringArray(forKey: Self.queueKey) ?? []
        enqueue(saved.map { URL(fileURLWithPath: $0) })
    }

    func enqueue(_ url: URL) { enqueue([url]) }

    func enqueue(_ urls: [URL]) {
        let temporary = FileManager.default.temporaryDirectory.path
        let new = urls.filter { url in
            !waiting.contains(url) && Self.isEnabled(for: url) && !url.path.hasPrefix(temporary)
                && FileManager.default.fileExists(atPath: url.path)
        }
        if !new.isEmpty { waiting += new }
        if !waiting.isEmpty { startTimer() }
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Starts on the queue right away.
    func compressNow() {
        isForced = true
        tick()
    }

    func compress(_ url: URL) { compress([url]) }

    /// Compresses files now, one after another. A background file that is being worked on goes back to the queue.
    func compress(_ urls: [URL]) {
        let new = urls.filter { !requested.contains($0) }
        guard !new.isEmpty else { return }
        requested.formUnion(new)
        waiting += new.filter { !waiting.contains($0) }
        if let running, !requested.contains(running.url) { running.gate.cancel() }
        startTimer()
        tick()
    }

    /// Stops compressing a file and forgets about it. It stays as it is.
    func cancel(_ url: URL) {
        requested.remove(url)
        waiting.removeAll { $0 == url }
        if running?.url == url { running?.gate.cancel() }
    }

    /// Stops everything the user asked for. Files that are done stay compressed.
    func cancelRequested() {
        let stopped = requested
        requested = []
        waiting.removeAll { stopped.contains($0) }
        if let running, stopped.contains(running.url) { running.gate.cancel() }
    }

    /// Whether compressing this screenshot now could make it smaller.
    static func canCompressImage(_ url: URL) -> Bool { canCompressImage(url, Options(AppSettings.shared, isRequested: true)) }

    /// The same for a video whose tracks SSnap can handle.
    static func isCompressed(_ url: URL) -> Bool { isMarked(url, Options(AppSettings.shared, isRequested: true).video.rawValue) }

    /// Stops work on a file someone needs now. It stays in the queue and starts over later.
    func interrupt(_ url: URL) {
        if running?.url == url { running?.gate.cancel() }
    }

    /// SSnap is quitting: a helper on hold would stay behind. The queue is saved.
    func stop() { running?.gate.cancel() }

    private static func isVideo(_ url: URL) -> Bool { LibraryStore.videoExtensions.contains(url.pathExtension.lowercased()) }

    private static func isEnabled(for url: URL) -> Bool {
        let s = AppSettings.shared
        return s.compressCaptures && (isVideo(url) ? s.videoReencode != .off : s.imageReencode != .off)
    }

    private func shouldCompress(_ url: URL) -> Bool { requested.contains(url) || Self.isEnabled(for: url) }

    private var mayWork: Bool {
        // Always measured, so the load is fresh when it's needed.
        let isIdle = idle.isIdle(helper: running?.gate.helper)
        guard ScreenRecorder.current == nil, CaptureSession.current == nil else { return false }
        return isForced || !requested.isEmpty || !AppSettings.shared.optimizeWhenIdle || isIdle
    }

    private func tick() {
        let mayWork = mayWork
        if let running {
            guard shouldCompress(running.url) else { return running.gate.cancel() }
            if isPaused == mayWork {
                isPaused = !mayWork
                pausedAt = Date()
                running.gate.setPaused(!mayWork)
            }
            if isPaused, Date().timeIntervalSince(pausedAt) > Self.maxPause { running.gate.cancel() }
            return
        }
        waiting.removeAll { !FileManager.default.fileExists(atPath: $0.path) || !shouldCompress($0) }
        requested.formIntersection(waiting)
        guard !waiting.isEmpty else {
            timer?.invalidate()
            timer = nil
            isForced = false
            return
        }
        // While something requested has to wait, for example for the editor, the rest waits too.
        guard mayWork, let next = waiting.first(where: { requested.contains($0) && Self.isFree($0, isRequested: true) })
            ?? (requested.isEmpty ? waiting.first { Self.isFree($0) } : nil) else { return }
        run(next)
    }

    /// Not open in an editor, being exported, or (as it may be renamed) on the clipboard.
    private static func isFree(_ url: URL, isRequested: Bool = false) -> Bool {
        !MediaWindowController.shared.isEditing(url) && GIFExporter.shared.progress[url] == nil
            && (isRequested || !LibraryStore.shared.isOnClipboard(url))
    }

    private func run(_ url: URL) {
        let gate = Gate()
        let isRequested = requested.contains(url)
        let options = Options(AppSettings.shared, isRequested: isRequested)
        let sizeBefore = Self.size(of: url)
        running = (url, gate)
        isPaused = false
        progress[url] = 0
        // Without this the Mac would go to sleep before a long video is done.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .background], reason: "Compressing captures")
        Task.detached(priority: .utility) { [self] in
            let report: (Double) -> Void = { value in
                Task { @MainActor in if self.running?.gate === gate { self.progress[url] = value } }
            }
            var sizeAfter: Int?
            do {
                var output = url
                if Self.isVideo(url) {
                    try await Self.optimizeVideo(url, options, gate: gate, progress: report)
                } else {
                    output = try await Self.optimizeImage(url, options, gate: gate)
                }
                sizeAfter = Self.size(of: output)
            } catch is CancellationError {
            } catch {
                NSLog("SSnap: compressing \(url.lastPathComponent) failed: \(error)")
            }
            await MainActor.run { [sizeAfter] in
                ProcessInfo.processInfo.endActivity(activity)
                if !gate.isCancelled {
                    if self.requested.contains(url) {
                        self.results.add(before: sizeBefore, after: sizeAfter)
                        if self.requested.count == 1 { Toast.show(self.results.summary, on: nil, duration: 2.5) }
                        self.requested.remove(url)
                    }
                    self.waiting.removeAll { $0 == url }
                }
                self.progress[url] = nil
                self.running = nil
                self.isPaused = false
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.tick()
            }
        }
    }

    struct Results {
        private var smaller = 0, unchanged = 0, failed = 0
        private var before = 0, after = 0

        /// `after` is nil if the file couldn't be compressed.
        mutating func add(before: Int, after: Int?) {
            guard let after else { return failed += 1 }
            guard after < before else { return unchanged += 1 }
            smaller += 1
            self.before += before
            self.after += after
        }

        var summary: String {
            let isSingle = smaller + unchanged + failed == 1
            if smaller == 0 {
                if failed == 0 { return "Already as small as it gets" }
                return isSingle ? "Couldn't compress this capture" : "Couldn't compress \(failed) of \(failed + unchanged) captures"
            }
            let text = { (bytes: Int) in ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file) }
            let count = isSingle ? "" : smaller == 1 ? " 1 capture" : " \(smaller) captures"
            return "Compressed\(count): \(text(before)) → \(text(after))" + (failed > 0 ? ", \(failed) failed" : "")
        }
    }

    /// Captures in the folder that were never compressed with the current settings, and their total size.
    func uncompressed() async -> (urls: [URL], bytes: Int) {
        let options = Options(AppSettings.shared)
        let folder = AppSettings.shared.saveDirectory
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)) ?? []
        var urls: [URL] = [], bytes = 0
        for url in files {
            if Self.isVideo(url) {
                guard options.video != .off, await Self.canCompressVideo(url, options) else { continue }
            } else {
                guard Self.canCompressImage(url, options) else { continue }
            }
            urls.append(url)
            bytes += Self.size(of: url)
        }
        return (urls, bytes)
    }

    // MARK: - Shared by images and videos

    private struct Options {
        let video: VideoReencode, videoQuality: Double, speed: EncodeSpeed
        let image: ImageReencode, imageQuality: Double
        /// Someone is waiting for a requested file. The rest leaves the fast cores to other apps.
        let priority: QualityOfService

        /// A requested file is compressed even when its kind is turned off, in the format that is best here.
        init(_ s: AppSettings, isRequested: Bool = false) {
            video = isRequested && s.videoReencode == .off ? AV1Support.bestReencode : s.videoReencode
            videoQuality = s.videoReencodeQuality
            speed = s.videoReencodeSpeed
            image = isRequested && s.imageReencode == .off ? .automatic : s.imageReencode
            imageQuality = s.imageReencodeQuality
            priority = isRequested ? .userInitiated : .utility
        }
    }

    /// Lets the main thread pause or stop the work, including the helper process that encodes videos.
    private final class Gate: Sendable {
        private struct State {
            var isPaused = false
            var isCancelled = false
            var helper: pid_t?
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        var isCancelled: Bool { state.withLock { $0.isCancelled } }
        var helper: pid_t? { state.withLock { $0.helper } }

        func cancel() {
            state.withLock {
                $0.isCancelled = true
                if let helper = $0.helper { kill(helper, SIGKILL) }
            }
        }

        func setPaused(_ paused: Bool) {
            state.withLock {
                $0.isPaused = paused
                if let helper = $0.helper { kill(helper, paused ? SIGSTOP : SIGCONT) }
            }
        }

        /// nil once the helper has exited.
        func setHelper(_ pid: pid_t?) {
            state.withLock {
                $0.helper = pid
                guard let pid else { return }
                if $0.isCancelled { kill(pid, SIGKILL) } else if $0.isPaused { kill(pid, SIGSTOP) }
            }
        }

        /// Returns when work may go on, throws once it's cancelled.
        func pass() async throws {
            while true {
                let (paused, cancelled) = state.withLock { ($0.isPaused, $0.isCancelled) }
                if cancelled { throw CancellationError() }
                if !paused { return }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        }
    }

    /// What a file looked like when work on it started. It is replaced only if nothing else changed it since.
    private struct Original {
        let url: URL
        let size: Int
        let modified: Date?
        let created: Date?

        init(_ url: URL) {
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            self.url = url
            size = attributes?[.size] as? Int ?? 0
            modified = attributes?[.modificationDate] as? Date
            created = attributes?[.creationDate] as? Date
        }

        /// Run on the main thread, right before replacing the file.
        func check(_ gate: Gate) throws {
            let now = Original(url)
            guard !gate.isCancelled, now.size == size, now.modified == modified else { throw CancellationError() }
        }

        /// The library is sorted by date, so a compressed file keeps the date of the capture.
        func copyDates(to output: URL) {
            var attributes: [FileAttributeKey: Any] = [:]
            attributes[.modificationDate] = modified
            attributes[.creationDate] = created
            try? FileManager.default.setAttributes(attributes, ofItemAtPath: output.path)
        }
    }

    private static func size(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
    }

    /// Encodes in a process of its own: encoders use up to a few GB, and macOS gets all of it back only when the process ends.
    private static func runHelper(_ arguments: [String], priority: QualityOfService, gate: Gate, onLine: (String) -> Void) async throws {
        try await gate.pass()
        let helper = Process()
        helper.executableURL = Bundle.main.executableURL
        helper.arguments = arguments
        helper.qualityOfService = priority
        let pipe = Pipe()
        helper.standardOutput = pipe
        try helper.run()
        gate.setHelper(helper.processIdentifier)
        for try await line in pipe.fileHandleForReading.bytes.lines { onLine(line) }
        helper.waitUntilExit()
        gate.setHelper(nil)
        try await gate.pass()
        guard helper.terminationReason == .exit, helper.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    // Finished files carry a mark with their size, so they aren't compressed twice, but are after an edit.
    private static let markName = "top.onoff.ssnap.optimized"

    private static func mark(_ url: URL, _ mode: String) {
        let value = Array("\(mode):\(size(of: url))".utf8)
        setxattr(url.path, markName, value, value.count, 0, 0)
    }

    private static func isMarked(_ url: URL, _ mode: String) -> Bool {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(url.path, markName, &buffer, buffer.count, 0, 0)
        return count > 0 && String(decoding: buffer[..<count], as: UTF8.self) == "\(mode):\(size(of: url))"
    }

    /// A project's source file, if it is where SSnap puts them.
    private static func projectSource(_ path: String, in folder: URL) -> URL? {
        guard path.hasPrefix("Projects/"), !path.contains("..") else { return nil }
        let url = folder.appendingPathComponent(path)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Images

    private static func canCompressImage(_ url: URL, _ options: Options) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard LibraryStore.imageExtensions.contains(ext), ext != "gif", !isMarked(url, options.image.rawValue) else { return false }
        return switch options.image {
        case .off: false
        // A JPEG or HEIC would only get bigger, or worse.
        case .automatic: ["png", WebP.fileExtension].contains(ext)
        case .avif, .heic: ext != options.image.rawValue
        }
    }

    /// Returns where the screenshot is now: its extension can change.
    private static func optimizeImage(_ url: URL, _ options: Options, gate: Gate) async throws -> URL {
        let original = Original(url)
        let folder = url.deletingLastPathComponent()
        let projectURL = ImageEditorView.projectURL(for: url)
        let project = (try? Data(contentsOf: projectURL)).flatMap { try? decoder.decode(ProjectFile.self, from: $0) }
            .flatMap { $0.image == url.lastPathComponent ? $0 : nil }
        let source = project.flatMap { projectSource($0.source, in: folder) }

        let temp = folder.appendingPathComponent(".\(url.lastPathComponent).reencode")
        let tempSource = folder.appendingPathComponent(".\(url.lastPathComponent).source.reencode")
        let removeTemp = { [temp, tempSource].forEach { try? FileManager.default.removeItem(at: $0) } }
        removeTemp()
        defer { removeTemp() }
        let isPlain = project.map { $0.annotations.isEmpty && $0.crop == CGRect(origin: .zero, size: $0.canvasSize) } ?? false
        var newExtension: String?, isCopy = false, hasNewSource = false
        try await runHelper(ImageCompressor.arguments(input: canCompressImage(url, options) ? url : nil, output: temp, mode: options.image,
                                                      quality: options.imageQuality, source: source, sourceOutput: tempSource,
                                                      copyOf: isPlain ? url : nil), priority: options.priority, gate: gate) { line in
            switch ImageCompressor.Result(rawValue: line) {
            case .copy: isCopy = true
            case .source: hasNewSource = true
            case nil: newExtension = line
            }
        }
        let result = newExtension, replacesSource = hasNewSource, dropsProject = isCopy

        return try await MainActor.run {
            try original.check(gate)
            var output = url
            if let result {
                if result != url.pathExtension.lowercased() {
                    var name = url.deletingPathExtension().lastPathComponent
                    if FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(name).\(result)").path) {
                        name = Exporter.uniqueName(prefix: name, ext: result, in: folder)
                    }
                    output = folder.appendingPathComponent("\(name).\(result)")
                }
                if output == url {
                    _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
                } else {
                    try FileManager.default.moveItem(at: temp, to: output)
                }
                original.copyDates(to: output)
            }
            mark(output, options.image.rawValue)

            // The project is updated before the old files go, so it never points at a missing one.
            var old: [URL] = output == url ? [] : [url]
            if dropsProject, let source {
                old += [projectURL, source]
            } else if var project {
                project.image = output.lastPathComponent
                if replacesSource, let source {
                    let sourceOutput = source.deletingPathExtension().appendingPathExtension(WebP.fileExtension)
                    try? FileManager.default.removeItem(at: sourceOutput)
                    try FileManager.default.moveItem(at: tempSource, to: sourceOutput)
                    project.source = "Projects/\(sourceOutput.lastPathComponent)"
                    old.append(source)
                }
                let newProjectURL = ImageEditorView.projectURL(for: output)
                try encoder.encode(project).write(to: newProjectURL, options: .atomic)
                if newProjectURL != projectURL { old.append(projectURL) }
            }
            for file in old { try FileManager.default.removeItem(at: file) }
            return output
        }
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    // MARK: - Video

    /// SSnap records MP4 with one video track and at most one with sound. Videos with anything else, which would be lost, are left alone.
    private static func canCompressVideo(_ url: URL, _ options: Options) async -> Bool {
        guard !isMarked(url, options.video.rawValue) else { return false }
        return await hasCompressibleTracks(url)
    }

    static func hasCompressibleTracks(_ url: URL) async -> Bool {
        guard url.pathExtension.lowercased() == "mp4" else { return false }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.load(.tracks), let track = tracks.first(where: { $0.mediaType == .video }),
              tracks.allSatisfy({ $0 === track || $0.mediaType == .audio }),
              let format = try? await track.load(.formatDescriptions).first else { return false }
        return CMFormatDescriptionGetMediaSubType(format) != kCMVideoCodecType_AV1
    }

    /// Compresses a recording and, if it was edited, the original kept for the editor.
    private static func optimizeVideo(_ url: URL, _ options: Options, gate: Gate, progress: @escaping (Double) -> Void) async throws {
        var files = [url]
        if let data = try? Data(contentsOf: VideoProjectFile.url(for: url)), let project = try? decoder.decode(VideoProjectFile.self, from: data),
           project.video == url.lastPathComponent, let source = projectSource(project.source, in: url.deletingLastPathComponent()) {
            files.append(source)
        }
        for (i, file) in files.enumerated() where await canCompressVideo(file, options) {
            try await reencodeVideo(file, options, gate: gate) { progress((Double(i) + $0) / Double(files.count)) }
        }
    }

    private static func reencodeVideo(_ url: URL, _ options: Options, gate: Gate, progress: @escaping (Double) -> Void) async throws {
        let original = Original(url)
        let source = AVURLAsset(url: url)
        // Hidden temp file next to the original, so the replace is a same-volume move.
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).reencode.mp4")
        try? FileManager.default.removeItem(at: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        try await runHelper(VideoCompressor.arguments(input: url, output: temp, mode: options.video, quality: options.videoQuality,
                                                      speed: options.speed), priority: options.priority, gate: gate) { line in
            Double(line).map { progress($0 * 0.98) }
        }
        progress(1)

        // Never trade the original for a file that lost something.
        let result = AVURLAsset(url: temp)
        guard try await abs(result.load(.duration).seconds - source.load(.duration).seconds) < 0.1,
              try await sampleCount(result, .video) == sampleCount(source, .video),
              try await sampleCount(result, .audio) == sampleCount(source, .audio) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSDebugDescriptionErrorKey: "The compressed video is incomplete"])
        }
        try await gate.pass()
        try await MainActor.run {
            try original.check(gate)
            if Self.size(of: temp) < original.size {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
                original.copyDates(to: url)
            }
            mark(url, options.video.rawValue)
        }
    }

    /// One number for each track.
    private static func sampleCount(_ asset: AVAsset, _ type: AVMediaType) async throws -> [Int] {
        try await asset.loadTracks(withMediaType: type).map { try sampleCount(asset, $0) }
    }

    private static func sampleCount(_ asset: AVAsset, _ track: AVAssetTrack) throws -> Int {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { return 0 }
        var count = 0
        while let sample = output.copyNextSampleBuffer() { count += CMSampleBufferGetNumSamples(sample) }
        return count
    }
}

/// What SSnap does when it's started as a helper process instead of as the app.
enum CompressionHelper {
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let work = VideoCompressor.work(for: args) ?? ImageCompressor.work(for: args) else { return }
        Task.detached(priority: .utility) {
            do {
                try await work()
                exit(0)
            } catch {
                NSLog("SSnap: compressing \(args[1]) failed: \(error)")
                exit(1)
            }
        }
        dispatchMain()
    }

    /// Tells the app something. If the app is gone, writing to the closed pipe ends this process too.
    static func report(_ text: String) {
        let line = Array("\(text)\n".utf8)
        write(STDOUT_FILENO, line, line.count)
    }
}

/// Compresses a screenshot and the source image of its project in a helper process.
enum ImageCompressor {
    private static let flag = "--compress-image"

    /// Printed on a line of its own. Any other line is the file extension of the compressed image.
    enum Result: String {
        /// The project's source is the same picture as the screenshot.
        case copy = "=copy"
        /// The source was compressed.
        case source = "=source"
    }

    static func arguments(input: URL?, output: URL, mode: ImageReencode, quality: Double, source: URL?, sourceOutput: URL, copyOf: URL?) -> [String] {
        [flag, input?.path ?? "", output.path, mode.rawValue, "\(quality)", source?.path ?? "", sourceOutput.path, copyOf?.path ?? ""]
    }

    static func work(for args: [String]) -> (() async throws -> Void)? {
        guard args.count == 8, args[0] == flag, let mode = ImageReencode(rawValue: args[3]), let quality = Double(args[4]) else { return nil }
        let url = { (path: String) in path.isEmpty ? nil : URL(fileURLWithPath: path) }
        return {
            if let input = url(args[1]) {
                let (image, scale) = try load(input)
                if let result = compress(image, scale: scale, mode: mode, quality: quality), result.data.count < size(of: input) {
                    try result.data.write(to: URL(fileURLWithPath: args[2]))
                    CompressionHelper.report(result.ext)
                }
            }
            guard let source = url(args[5]) else { return }
            let (image, scale) = try load(source)
            // Without annotations the project is only a second copy of the capture: the editor can open the capture itself.
            if let original = url(args[7]), let pixels = Pixels(image), try pixels == Pixels(load(original).image) {
                CompressionHelper.report(Result.copy.rawValue)
            } else if source.pathExtension.lowercased() == "png", let data = WebP.lossless(image, scale: scale, effort: 9), data.count < size(of: source) {
                try data.write(to: URL(fileURLWithPath: args[6]))
                CompressionHelper.report(Result.source.rawValue)
            }
        }
    }

    private static func size(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0
    }

    private static func load(_ url: URL) throws -> (image: CGImage, scale: CGFloat) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (image, (props?[kCGImagePropertyDPIWidth] as? CGFloat ?? 72) / 72)
    }

    /// Text and interfaces are smallest, and exact, as lossless WebP. Photos and games are many times smaller as AVIF.
    private static func compress(_ image: CGImage, scale: CGFloat, mode: ImageReencode, quality: Double) -> (data: Data, ext: String)? {
        let format: ImageFormat = mode == .heic ? .heic : .avif
        let lossy = ImageFormat.available.contains(format)
            ? Exporter.encode(image, as: format.utType, scale: scale, quality: quality).flatMap { data -> Data? in
                guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                      let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil),
                      decoded.width == image.width, decoded.height == image.height else { return nil }
                return data
            } : nil
        if mode == .automatic, let exact = WebP.lossless(image, scale: scale, effort: 9), lossy.map({ exact.count <= $0.count * 2 }) ?? true {
            return (exact, WebP.fileExtension)
        }
        return lossy.map { ($0, format.fileExtension) }
    }
}

/// Encodes one video in a helper process, printing the progress (0...1) line by line.
enum VideoCompressor {
    private static let flag = "--compress-video"

    static func arguments(input: URL, output: URL, mode: VideoReencode, quality: Double, speed: EncodeSpeed) -> [String] {
        [flag, input.path, output.path, mode.rawValue, "\(quality)", speed.rawValue]
    }

    static func work(for args: [String]) -> (() async throws -> Void)? {
        guard args.count == 6, args[0] == flag, let mode = VideoReencode(rawValue: args[3]), let quality = Double(args[4]),
              let speed = EncodeSpeed(rawValue: args[5]) else { return nil }
        return { try await compress(URL(fileURLWithPath: args[1]), to: URL(fileURLWithPath: args[2]), mode: mode, quality: quality, speed: speed) }
    }

    private static func compress(_ url: URL, to temp: URL, mode: VideoReencode, quality: Double, speed: EncodeSpeed) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let duration = try await asset.load(.duration)
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)

        let pixelFormat = mode == .av1 ? kCVPixelFormatType_420YpCbCr8Planar : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let writer = try AVAssetWriter(outputURL: temp, fileType: .mp4)
        let width = Int(size.width), height = Int(size.height)
        let encoder: FrameEncoder = mode == .av1
            ? try AV1Encoder(writer: writer, width: width, height: height, fps: Double(fps), quality: quality, preset: speed.svtPreset)
            : try HEVCSoftwareEncoder(writer: writer, width: width, height: height, fps: Double(fps), quality: quality)
        var sounds: [SoundCopier] = []
        for track in try await asset.loadTracks(withMediaType: .audio) {
            sounds.append(try await SoundCopier(track: track, of: asset, writer: writer))
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

        var started = false
        var lastReported = -1.0
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetImageBuffer(sample) != nil else { continue }
            let pts = sample.presentationTimeStamp
            if !started {
                writer.startSession(atSourceTime: pts)
                started = true
                sounds.forEach { $0.start() }
            }
            try encoder.encode(sample)
            let fraction = duration.seconds > 0 ? min(1, pts.seconds / duration.seconds) : 0
            if fraction - lastReported >= 0.01 {
                lastReported = fraction
                CompressionHelper.report("\(fraction)")
            }
        }
        guard reader.status == .completed, started else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        try encoder.finish()
        for sound in sounds { try await sound.finish() }
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

/// Moves one sound track of a video to its compressed copy without encoding it again.
/// On a thread of its own: the writer holds back whichever of picture and sound is ahead.
final class SoundCopier: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private var copying: Task<Void, Error>?

    /// Create before the writer starts.
    init(track: AVAssetTrack, of asset: AVAsset, writer: AVAssetWriter) async throws {
        self.writer = writer
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        reader.add(output)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: try await track.load(.formatDescriptions).first)
        // The editor needs the names, and players must go on ignoring the tracks that are switched off.
        input.marksOutputTrackAsEnabled = try await track.load(.isEnabled)
        input.metadata = try await track.load(.metadata)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    func start() {
        copying = Task.detached(priority: .utility) { [self] in
            defer { input.markAsFinished() }
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            while let sample = output.copyNextSampleBuffer() {
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                guard input.append(sample) else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
            }
            guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        }
    }

    func finish() async throws { try await copying?.value }
}

private protocol FrameEncoder {
    func encode(_ sample: CMSampleBuffer) throws
    func finish() throws
}

/// Apple's software HEVC encoder: slower than the hardware one but a bit smaller at the same quality.
private final class HEVCSoftwareEncoder: FrameEncoder {
    private let input: AVAssetWriterInput

    init(writer: AVAssetWriter, width: Int, height: Int, fps: Double, quality: Double) throws {
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false],
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: quality, AVVideoExpectedSourceFrameRateKey: max(1, fps)],
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    func encode(_ sample: CMSampleBuffer) throws {
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard input.append(sample) else { throw CocoaError(.fileWriteUnknown) }
    }

    func finish() throws { input.markAsFinished() }
}

/// SVT-AV1 encoding, with the AV1 samples muxed into MP4 by AVAssetWriter (passthrough).
private final class AV1Encoder: FrameEncoder {
    private let handle: UnsafeMutablePointer<EbComponentType>
    private let input: AVAssetWriterInput
    private let format: CMVideoFormatDescription
    private let width: Int, height: Int
    private var timescale: CMTimeScale = 600

    init(writer: AVAssetWriter, width: Int, height: Int, fps: Double, quality: Double, preset: Int) throws {
        self.width = width
        self.height = height
        setenv("SVT_LOG", "1", 0) // errors only

        var handle: UnsafeMutablePointer<EbComponentType>?
        var config = EbSvtAv1EncConfiguration()
        guard svt_av1_enc_init_handle(&handle, &config) == EB_ErrorNone, let handle else { throw CocoaError(.featureUnsupported) }
        self.handle = handle
        config.source_width = UInt32(width)
        config.source_height = UInt32(height)
        config.frame_rate_numerator = UInt32(max(1, fps.rounded()))
        config.frame_rate_denominator = 1
        // 100% → CRF 20, 65% → 34, 40% → 44.
        let crf = Int((60 - 40 * quality).rounded())
        let params = [("preset", "\(preset)"), ("crf", "\(crf)"), ("scm", "2"),
                      // Half the memory of the default, for the same size and about a quarter more time.
                      ("lp", "3"), ("keyint", "\(Int(max(1, fps.rounded())) * 10)"),
                      ("color-primaries", "bt709"), ("transfer-characteristics", "bt709"),
                      ("matrix-coefficients", "bt709"), ("color-range", "studio")]
        for (key, value) in params where svt_av1_enc_parse_parameter(&config, key, value) != EB_ErrorNone {
            svt_av1_enc_deinit_handle(handle)
            throw CocoaError(.featureUnsupported, userInfo: [NSDebugDescriptionErrorKey: "SVT-AV1 rejected \(key)=\(value)"])
        }
        guard svt_av1_enc_set_parameter(handle, &config) == EB_ErrorNone, svt_av1_enc_init(handle) == EB_ErrorNone else {
            svt_av1_enc_deinit_handle(handle)
            throw CocoaError(.featureUnsupported)
        }

        var header: UnsafeMutablePointer<EbBufferHeaderType>?
        guard svt_av1_enc_stream_header(handle, &header) == EB_ErrorNone, let header else { throw CocoaError(.featureUnsupported) }
        let headerData = Data(bytes: header.pointee.p_buffer, count: Int(header.pointee.n_filled_len))
        svt_av1_enc_stream_header_release(header)
        guard let sequenceHeader = AV1.obus(headerData).first(where: { $0.type == AV1.sequenceHeaderType })?.data,
              let av1C = AV1.configurationRecord(sequenceHeader: sequenceHeader) else { throw CocoaError(.featureUnsupported) }

        var format: CMVideoFormatDescription?
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": av1C],
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1, width: Int32(width), height: Int32(height),
                                       extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        guard let format else { throw CocoaError(.featureUnsupported) }
        self.format = format

        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    deinit {
        svt_av1_enc_deinit(handle)
        svt_av1_enc_deinit_handle(handle)
    }

    func encode(_ sample: CMSampleBuffer) throws {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        timescale = sample.presentationTimeStamp.timescale
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }

        var picture = EbSvtIOFormat()
        let plane = { (i: Int) in CVPixelBufferGetBaseAddressOfPlane(pixels, i)!.assumingMemoryBound(to: UInt8.self) }
        picture.luma = plane(0)
        picture.cb = plane(1)
        picture.cr = plane(2)
        picture.y_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 0))
        picture.cb_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 1))
        picture.cr_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 2))

        var buffer = EbBufferHeaderType()
        buffer.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
        buffer.n_filled_len = UInt32(width * height * 3 / 2)
        buffer.n_alloc_len = buffer.n_filled_len
        buffer.pts = sample.presentationTimeStamp.value
        buffer.pic_type = EB_AV1_INVALID_PICTURE
        let status = withUnsafeMutablePointer(to: &picture) { p -> EbErrorType in
            buffer.p_buffer = UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt8.self)
            return svt_av1_enc_send_picture(handle, &buffer)
        }
        guard status == EB_ErrorNone else { throw CocoaError(.fileWriteUnknown) }
        try drain(final: false)
    }

    func finish() throws {
        var end = EbBufferHeaderType()
        end.flags = UInt32(EB_BUFFERFLAG_EOS)
        svt_av1_enc_send_picture(handle, &end)
        try drain(final: true)
        input.markAsFinished()
    }

    private func drain(final: Bool) throws {
        while true {
            var packet: UnsafeMutablePointer<EbBufferHeaderType>?
            guard svt_av1_enc_get_packet(handle, &packet, final ? 1 : 0) == EB_ErrorNone, let p = packet else { return }
            defer { svt_av1_enc_release_out_buffer(&packet) }
            let isEnd = p.pointee.flags & UInt32(EB_BUFFERFLAG_EOS) != 0
            if p.pointee.n_filled_len > 0 {
                let unit = Data(bytes: p.pointee.p_buffer, count: Int(p.pointee.n_filled_len))
                try append(unit, pts: p.pointee.pts, isKey: p.pointee.pic_type == EB_AV1_KEY_PICTURE)
            }
            if isEnd { return }
        }
    }

    private func append(_ temporalUnit: Data, pts: Int64, isKey: Bool) throws {
        // MP4 samples carry no temporal delimiters.
        var sample = Data()
        for obu in AV1.obus(temporalUnit) where obu.type != AV1.temporalDelimiterType { sample.append(obu.data) }

        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: sample.count, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: sample.count,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { throw CocoaError(.fileWriteUnknown) }
        sample.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: sample.count) }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: pts, timescale: timescale), decodeTimeStamp: .invalid)
        var size = sample.count
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        if !isKey, let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments[0][kCMSampleAttachmentKey_NotSync] = true
        }
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard input.append(buffer) else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Just enough AV1 bitstream parsing to mux into MP4.
private enum AV1 {
    static let sequenceHeaderType = 1
    static let temporalDelimiterType = 2

    static func obus(_ data: Data) -> [(type: Int, data: Data)] {
        let bytes = [UInt8](data)
        var result: [(Int, Data)] = []
        var i = 0
        while i < bytes.count {
            let start = i
            let header = bytes[i]
            let type = Int(header >> 3) & 0xF
            i += header & 0x04 != 0 ? 2 : 1
            guard header & 0x02 != 0 else { break } // SVT always writes obu_size
            i += leb128(bytes, &i)
            guard i <= bytes.count else { break }
            result.append((type, Data(bytes[start..<i])))
        }
        return result
    }

    private static func leb128(_ bytes: [UInt8], _ i: inout Int) -> Int {
        var value = 0
        for k in 0..<8 where i < bytes.count {
            let b = bytes[i]
            i += 1
            value |= Int(b & 0x7F) << (7 * k)
            if b & 0x80 == 0 { break }
        }
        return value
    }

    /// av1C box payload (AV1-ISOBMFF §2.3) for 8-bit 4:2:0 main profile, from the sequence header OBU.
    static func configurationRecord(sequenceHeader obu: Data) -> Data? {
        let bytes = [UInt8](obu)
        var i = bytes[0] & 0x04 != 0 ? 2 : 1
        _ = leb128(bytes, &i)
        var reader = BitReader(bytes: Array(bytes[i...]))
        let profile = reader.read(3)
        _ = reader.read(1) // still_picture
        var level = 0, tier = 0
        if reader.read(1) == 1 { // reduced_still_picture_header
            level = reader.read(5)
        } else {
            guard reader.read(1) == 0 else { return nil } // timing_info_present_flag: SVT leaves it off
            _ = reader.read(1) // initial_display_delay_present_flag
            _ = reader.read(5) // operating_points_cnt_minus_1
            _ = reader.read(12) // operating_point_idc[0]
            level = reader.read(5)
            if level > 7 { tier = reader.read(1) }
        }
        var record = Data([0x81, UInt8(profile << 5 | level), UInt8(tier << 7 | 1 << 3 | 1 << 2), 0])
        record.append(obu)
        return record
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        mutating func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                let byte = position / 8 < bytes.count ? bytes[position / 8] : 0
                value = value << 1 | Int(byte >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }
    }
}
