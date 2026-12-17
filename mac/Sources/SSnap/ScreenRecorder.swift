import AppKit
import AVFoundation
import ScreenCaptureKit
import VideoToolbox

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
    private var frameWindow: NSPanel?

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

    func stop() {
        guard !isStopping else { return }
        isStopping = true
        Task { @MainActor in
            try? await stream?.stopCapture()
            await end(error: nil)
        }
    }

    @MainActor
    private func begin(rect: CGRect?) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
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
        var outputSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
        ]
        // Without asking for the hardware encoder, AVFoundation checks the settings against the software one,
        // which rejects a quality target for H.264.
        if codec.isHardwareAccelerated {
            outputSettings[AVVideoEncoderSpecificationKey] = [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true,
            ]
        }
        if codec.supportsQuality {
            outputSettings[AVVideoCompressionPropertiesKey] = [
                AVVideoQualityKey: options.quality,
                AVVideoExpectedSourceFrameRateKey: options.frameRate,
            ]
        }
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

        if rect != nil { showFrame(around: region.offsetBy(dx: frame.minX, dy: frame.minY)) }
        if isStopping {
            try? await stream.stopCapture()
            await end(error: nil)
        }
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
        guard type == .screen, sampleBuffer.isValid, let writer, let input, writer.status == .writing,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let rawStatus = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete else { return }
        if !sessionStarted {
            writer.startSession(atSourceTime: sampleBuffer.presentationTimeStamp)
            sessionStarted = true
        }
        if input.isReadyForMoreMediaData {
            input.append(sampleBuffer)
        }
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
        let saved = await finishWriting(discard: error != nil)
        ScreenRecorder.current = nil
        ScreenRecorder.onChange?()

        let settings = AppSettings.shared
        guard saved else {
            Toast.show("Recording failed\(error.map { ": \($0.localizedDescription)" } ?? "")", on: screen.visibleFrame)
            return
        }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        Transcoder.shared.enqueueVideo(url)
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

    private func finishWriting(discard: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let writer, writer.status == .writing, sessionStarted, !discard else {
                    writer?.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    continuation.resume(returning: false)
                    return
                }
                input?.markAsFinished()
                // Frames only arrive when the screen changes, so end at "now" rather than at the last frame.
                writer.endSession(atSourceTime: CMClockGetTime(CMClockGetHostTimeClock()))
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
