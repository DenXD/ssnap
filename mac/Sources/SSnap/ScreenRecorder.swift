import AppKit
import AVFoundation
import os
import ScreenCaptureKit
import VideoToolbox

/// Maps capture time to video time: starts at the first frame and leaves out pauses.
struct RecordingClock {
    private(set) var start: CMTime?
    private(set) var pausedAt: CMTime?
    private var pausedTotal = CMTime.zero

    var isPaused: Bool { pausedAt != nil }

    mutating func begin(at time: CMTime) { if start == nil { start = time } }
    mutating func pause(at time: CMTime) { if pausedAt == nil { pausedAt = time } }
    mutating func resume(at time: CMTime) {
        guard let pausedAt else { return }
        // Time paused before the first frame isn't part of the video anyway.
        if start != nil { pausedTotal = pausedTotal + (time - pausedAt) }
        self.pausedAt = nil
    }
    /// `time` with the pauses so far taken out.
    func videoTime(_ time: CMTime) -> CMTime { (pausedAt.map { min($0, time) } ?? time) - pausedTotal }
    func elapsed(at time: CMTime) -> Double {
        start.map { max(0, (videoTime(time) - $0).seconds) } ?? 0
    }
}

/// Records one display, or a region of it, to an MP4 (HEVC or H.264) in the captures folder. No audio.
/// The file is queued for background re-encoding afterwards when that is turned on.
final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private(set) static var current: ScreenRecorder?
    static var onChange: (() -> Void)?

    private let screen: NSScreen
    let url: URL
    private let options: RecordingOptions
    private let queue = DispatchQueue(label: "ssnap.screen-recorder")
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var sessionStarted = false
    private var isStopping = false
    private var discards = false
    private var frameWindow: NSPanel?
    private var barWindow: NSPanel?
    private var listingWindow: NSPanel?
    private let clock = OSAllocatedUnfairLock(initialState: RecordingClock())
    // Used on `queue` only.
    private var lastTime = CMTime.invalid
    private var pausedFrame: CMSampleBuffer?

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }
    var isPaused: Bool { clock.withLock { $0.isPaused } }
    /// Length of the video so far, in seconds.
    var elapsed: Double {
        let now = Self.now
        return clock.withLock { $0.elapsed(at: now) }
    }

    /// `rect` is in the screen's local point space (origin bottom-left); nil records the whole screen.
    static func start(screen: NSScreen, rect: CGRect?, options: RecordingOptions) {
        guard current == nil else { return }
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

    func togglePause() {
        guard !isStopping else { return }
        let now = Self.now
        guard isPaused else {
            clock.withLock { $0.pause(at: now) }
            ScreenRecorder.onChange?()
            return
        }
        queue.async { [self] in
            clock.withLock { $0.resume(at: now) }
            // The screen may have changed while paused and be still now, which sends no new frame.
            if let frame = pausedFrame { append(frame, at: now) }
            pausedFrame = nil
            DispatchQueue.main.async { ScreenRecorder.onChange?() }
        }
    }

    @MainActor
    private func begin(rect: CGRect?) async throws {
        let content = try await contentListingThisApp()
        guard let id = screen.displayID, let display = content.displays.first(where: { $0.displayID == id }) else {
            throw CocoaError(.featureUnsupported)
        }
        // Our own windows (recording frame, toasts, capture overlay) stay out of the video.
        let pid = ProcessInfo.processInfo.processIdentifier
        let filter = SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == pid },
                                     exceptingWindows: [])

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

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let outputSettings = codec.outputSettings(width: config.width, height: config.height, quality: options.quality,
                                                  frameRate: options.frameRate)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: outputSettings)
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        self.writer = writer
        self.input = input

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream

        let area = rect == nil ? nil : region.offsetBy(dx: frame.minX, dy: frame.minY)
        if let area, !isStopping { showFrame(around: area) }
        if AppSettings.shared.showRecordingBar, !isStopping { barWindow = RecordingBar.show(for: self, on: screen, region: area) }
        if isStopping {
            try? await stream.stopCapture()
            await end(error: nil)
        }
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
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }
        if isPaused {
            pausedFrame = sampleBuffer
        } else {
            append(sampleBuffer, at: sampleBuffer.presentationTimeStamp)
        }
    }

    /// Writes a frame captured at `time`, moved earlier by the pauses so far. Runs on `queue`.
    private func append(_ sampleBuffer: CMSampleBuffer, at time: CMTime) {
        guard let writer, let input, writer.status == .writing else { return }
        let videoTime = clock.withLock { clock -> CMTime in
            clock.begin(at: time)
            return clock.videoTime(time)
        }
        if !sessionStarted {
            writer.startSession(atSourceTime: videoTime)
            sessionStarted = true
        }
        guard input.isReadyForMoreMediaData, !lastTime.isValid || videoTime > lastTime else { return }
        var timing = CMSampleTimingInfo(duration: sampleBuffer.duration, presentationTimeStamp: videoTime, decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sampleBuffer, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &retimed)
        if let retimed, input.append(retimed) { lastTime = videoTime }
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
        // If the system ended the capture (display unplugged, sharing stopped), what was recorded so far is kept.
        let saved = await finishWriting()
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
        if settings.showConfirmation {
            Toast.show(copy ? "Recording saved & copied" : "Recording saved to \(url.deletingLastPathComponent().lastPathComponent)",
                       on: screen.visibleFrame)
        }
    }

    private func finishWriting() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let writer, writer.status == .writing, sessionStarted else {
                    writer?.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: false)
                    return
                }
                input?.markAsFinished()
                // Frames only arrive when the screen changes, so end at "now" rather than at the last frame.
                let now = Self.now
                let end = clock.withLock { $0.videoTime(now) }
                writer.endSession(atSourceTime: lastTime.isValid ? max(end, lastTime) : end)
                writer.finishWriting { continuation.resume(returning: writer.status == .completed) }
            }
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
