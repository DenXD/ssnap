import AppKit
import AVFoundation
import ScreenCaptureKit
import VideoToolbox

/// Records one display, or a region of it, to an MP4 (HEVC or H.264) in the captures folder, with system sound and
/// the microphone if the options ask for them.
/// The file is queued for background re-encoding afterwards when that is turned on.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private(set) static var current: ScreenRecorder?
    static var onChange: (() -> Void)?

    private let screen: NSScreen
    let url: URL
    private let options: RecordingOptions
    private var stream: SCStream?
    private var writer: RecordingWriter?
    private var microphone: MicrophoneCapture?
    private var isStopping = false
    private var discards = false
    /// Why the recording ended by itself.
    private var stopReason: String?
    private var frameWindow: NSPanel?
    private var barWindow: NSPanel?
    private var listingWindow: NSPanel?
    private var spaceTimer: Timer?

    var isPaused: Bool { writer?.isPaused ?? false }
    /// Length of the video so far, in seconds.
    var elapsed: Double { writer?.elapsed ?? 0 }
    var recordsMicrophone: Bool { microphone != nil }
    func takeMicrophonePeak() -> Float { writer?.takeMicrophonePeak() ?? 0 }

    /// Records the whole screen with system sound and microphone right away, whatever the settings for sound say.
    static func startEverything(on screen: NSScreen) {
        guard current == nil, CaptureSession.current == nil, ScreenCapturer.ensurePermission() else { return }
        var options = RecordingOptions.defaults
        options.systemAudio = true
        if options.microphone == MicrophoneCapture.off { options.microphone = MicrophoneCapture.systemDefault }
        Task { @MainActor in await prepare(screen: screen, rect: nil, options: options, countdown: 0) }
    }

    /// Asks for the microphone if it's needed, counts down, then starts.
    @MainActor
    static func prepare(screen: NSScreen, rect: CGRect?, options: RecordingOptions,
                        countdown: Int = AppSettings.shared.recordingCountdown.rawValue) async {
        var options = options
        if options.microphone != MicrophoneCapture.off {
            switch await MicrophoneCapture.requestAccess() {
            case .granted: break
            case .withoutMicrophone: options.microphone = MicrophoneCapture.off
            case .cancelled: return
            }
        }
        let area = rect?.offsetBy(dx: screen.frame.minX, dy: screen.frame.minY) ?? screen.frame
        Countdown.run(seconds: countdown, over: area) {
            start(screen: screen, rect: rect, options: options)
        }
    }

    /// `rect` is in the screen's local point space (origin bottom-left); nil records the whole screen.
    static func start(screen: NSScreen, rect: CGRect?, options: RecordingOptions) {
        guard current == nil else { return }
        guard DiskSpace.available(at: AppSettings.shared.saveDirectory) ?? .max >= DiskSpace.neededToStart else {
            Toast.show("Not enough free disk space to record", on: screen.visibleFrame)
            return
        }
        let recorder = ScreenRecorder(screen: screen, options: options)
        current = recorder
        onChange?()
        Task { @MainActor in
            do {
                try await recorder.begin(rect: rect)
            } catch {
                recorder.isStopping = true
                await recorder.end(error: error)
            }
        }
    }

    private init(screen: NSScreen, options: RecordingOptions) {
        self.screen = screen
        self.options = options
        let root = AppSettings.shared.saveDirectory
        url = root.appendingPathComponent("\(Exporter.uniqueName(prefix: AppSettings.shared.fileNamePrefix, ext: "mp4", in: root)).mp4")
    }

    /// `discard` moves the recording to the Trash instead of keeping it.
    func stop(discard: Bool = false) {
        guard !isStopping else { return }
        isStopping = true
        discards = discard
        Task { @MainActor in
            // Still starting: begin() sees isStopping and finishes.
            guard let stream else { return }
            try? await stream.stopCapture()
            await end(error: nil)
        }
    }

    /// Stops and waits until the file is complete, for quitting.
    @MainActor
    func stopAndWait() async {
        stop()
        while ScreenRecorder.current === self { try? await Task.sleep(nanoseconds: 50_000_000) }
    }

    func togglePause() {
        guard !isStopping, let writer else { return }
        if writer.isPaused {
            writer.resume { DispatchQueue.main.async { ScreenRecorder.onChange?() } }
        } else {
            writer.pause()
            ScreenRecorder.onChange?()
        }
    }

    @MainActor
    private func begin(rect: CGRect?) async throws {
        let content = try await contentListingThisApp()
        guard let id = screen.displayID, let display = content.displays.first(where: { $0.displayID == id }) else {
            throw CocoaError(.featureUnsupported)
        }
        // Our own windows (recording frame, toasts, capture overlay) stay out of the video, but not pinned screenshots.
        let pid = ProcessInfo.processInfo.processIdentifier
        let pinned = PinnedScreenshot.windowIDs
        let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == pid },
                                     exceptingWindows: content.windows.filter { pinned.contains($0.windowID) })

        let frame = screen.frame
        let region = rect ?? CGRect(origin: .zero, size: frame.size)
        let codec = options.codec
        let size = Self.outputSize(points: region.size, scale: screen.backingScaleFactor, options: options)

        let config = SCStreamConfiguration()
        if rect != nil {
            config.sourceRect = CGRect(x: region.minX, y: frame.height - region.maxY, width: region.width, height: region.height)
        }
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.frameRate))
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true

        if options.systemAudio {
            config.capturesAudio = true
            config.sampleRate = AudioMixer.sampleRate
            config.channelCount = AudioMixer.channels
            config.excludesCurrentProcessAudio = true
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let outputSettings = codec.outputSettings(width: config.width, height: config.height, quality: options.quality,
                                                  frameRate: options.frameRate)
        let device = MicrophoneCapture.device(for: options.microphone)
        var sources: Set<AudioMixer.Source> = []
        if options.systemAudio { sources.insert(.system) }
        if device != nil { sources.insert(.microphone) }
        let writer = try RecordingWriter(url: url, videoSettings: outputSettings, sources: sources)
        writer.onFailure = { [weak self] in
            DispatchQueue.main.async { self?.stop(because: "the file could not be written") }
        }
        self.writer = writer
        RecordingRecovery.began(url)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writer.queue)
        if options.systemAudio { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: writer.queue) }
        if let device {
            do {
                microphone = try MicrophoneCapture(device: device, writer: writer)
            } catch {
                Toast.show("Recording without the microphone: \(error.localizedDescription)", on: screen.visibleFrame)
            }
        }
        try await stream.startCapture()
        self.stream = stream

        let area = rect == nil ? nil : region.offsetBy(dx: frame.minX, dy: frame.minY)
        if let area, !isStopping { showFrame(around: area) }
        if AppSettings.shared.showRecordingBar, !isStopping { barWindow = RecordingBar.show(for: self, on: screen, region: area) }
        if isStopping {
            try? await stream.stopCapture()
            await end(error: nil)
            return
        }
        spaceTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self, let space = DiskSpace.available(at: self.url), space < DiskSpace.neededToContinue else { return }
            self.stop(because: "the disk is almost full")
        }
    }

    /// Ends the recording and keeps it, telling the user why.
    private func stop(because reason: String) {
        guard !isStopping else { return }
        stopReason = reason
        stop()
    }

    /// macOS lists only apps that have a window, and an app missing from the list can't be left out of the video.
    /// The capture overlay is already closed here, so an invisible window stands in for SSnap during the recording.
    @MainActor
    private func contentListingThisApp() async throws -> SCShareableContent {
        let panel = NSPanel(contentRect: CGRect(x: screen.frame.minX, y: screen.frame.minY, width: 1, height: 1),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.orderFrontRegardless()
        listingWindow = panel

        let pid = ProcessInfo.processInfo.processIdentifier
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // The window server can take a moment to report a new window.
        for _ in 0..<10 where !content.applications.contains(where: { $0.processID == pid }) {
            try await Task.sleep(nanoseconds: 50_000_000)
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        }
        return content
    }

    /// Video size for a region of `points`: the chosen resolution, then scaled down further if the encoder can't take it.
    static func outputSize(points: CGSize, scale: CGFloat, options: RecordingOptions) -> CGSize {
        let px = options.resolution.pixelSize(points: points, scale: scale)
        let limit = options.codec.maxFrame
        let fit = min(1, limit.side / max(px.width, px.height), sqrt(limit.pixels / (px.width * px.height)))
        let even = { (v: CGFloat) in max(2, (v * fit / 2).rounded(.down) * 2) }
        return CGSize(width: even(px.width), height: even(px.height))
    }

    // MARK: - SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .audio {
            writer?.addSound(sampleBuffer, from: .system, at: sampleBuffer.presentationTimeStamp)
            return
        }
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }
        writer?.addFrame(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard !self.isStopping else { return }
            self.isStopping = true
            await self.end(error: error)
        }
    }

    // MARK: - Finishing

    @MainActor
    private func end(error: Error?) async {
        frameWindow?.orderOut(nil)
        frameWindow = nil
        barWindow?.close()
        barWindow?.contentView = nil
        barWindow = nil
        listingWindow?.close()
        listingWindow = nil
        spaceTimer?.invalidate()
        spaceTimer = nil
        microphone?.stop()
        // If the system ended the capture (display unplugged, sharing stopped), what was recorded so far is kept.
        let saved = await writer?.finish() ?? false
        RecordingRecovery.ended()
        ScreenRecorder.current = nil
        ScreenRecorder.onChange?()

        let settings = AppSettings.shared
        if discards {
            if saved { _ = try? await NSWorkspace.shared.recycle([url]) }
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            if settings.showConfirmation { Toast.show(saved ? "Recording moved to Trash" : "Recording discarded", on: screen.visibleFrame) }
            return
        }
        guard saved else {
            Toast.show("Recording failed\(error.map { ": \($0.localizedDescription)" } ?? "")", on: screen.visibleFrame)
            return
        }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        Transcoder.shared.enqueue(url)
        if settings.playSound { Exporter.playCaptureSound() }
        let copy = settings.doneAction != .save
        if copy {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([url as NSURL])
        }
        if let stopReason {
            Toast.show("Recording stopped and saved: \(stopReason)", on: screen.visibleFrame, duration: 5)
        } else if settings.showConfirmation {
            Toast.show(copy ? "Recording saved & copied" : "Recording saved to \(url.deletingLastPathComponent().lastPathComponent)",
                       on: screen.visibleFrame)
        }
    }

    @MainActor
    private func showFrame(around rect: CGRect) {
        let panel = NSPanel(contentRect: rect.insetBy(dx: -3, dy: -3), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let border = NSView()
        border.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-frame")
        border.wantsLayer = true
        border.layer?.borderColor = NSColor.systemRed.cgColor
        border.layer?.borderWidth = 2
        panel.contentView = border
        panel.orderFrontRegardless()
        frameWindow = panel
    }
}

enum DiskSpace {
    static let neededToStart: Int64 = 1_000_000_000
    static let neededToContinue: Int64 = 300_000_000

    /// Free space on the disk that holds `url`, or will hold it.
    static func available(at url: URL) -> Int64? {
        var url = url
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        // The second value counts space macOS can clear, but is 0 on some external disks.
        return [values?.volumeAvailableCapacity.map(Int64.init), values?.volumeAvailableCapacityForImportantUsage].compactMap { $0 }.max()
    }
}
