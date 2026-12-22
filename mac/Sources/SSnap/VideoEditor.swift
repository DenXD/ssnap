import AppKit
import AVFoundation
import CoreImage

/// An annotation shown from `start` to `end`, in seconds of the source video.
struct TimedAnnotation: Codable, Equatable {
    var annotation: Annotation
    var start: Double
    var end: Double

    func isVisible(at t: Double) -> Bool { start <= t && t < end }
}

/// A part of the video that is left out, in seconds of the source video.
struct VideoCut: Codable, Equatable {
    var start: Double
    var end: Double

    /// What stays of start...end without the cuts, which may overlap.
    static func kept(from start: Double, to end: Double, cuts: [VideoCut]) -> [VideoCut] {
        var result: [VideoCut] = []
        var position = start
        for cut in cuts.sorted(by: { $0.start < $1.start }) where cut.end > position && cut.start < end {
            if cut.start > position { result.append(VideoCut(start: position, end: cut.start)) }
            position = cut.end
        }
        if position < end { result.append(VideoCut(start: position, end: end)) }
        // Less than a frame would be an empty piece.
        return result.filter { $0.end - $0.start > 0.02 }
    }
}

/// Editable project for an edited video: the original recording, the trim, the cuts and the timed annotations.
struct VideoProjectFile: Codable {
    var schemaVersion = 1
    var createdAt: Date
    var video: String
    var source: String
    var scale: CGFloat
    var canvasSize: CGSize
    var trimStart: Double
    var trimEnd: Double
    /// Missing in projects from before 0.6.
    var cuts: [VideoCut]?
    /// By `SoundChannel.id`. Missing when all sound is as recorded.
    var sound: [String: SoundLevel]?
    var annotations: [TimedAnnotation]

    static func url(for video: URL) -> URL {
        video.deletingLastPathComponent().appendingPathComponent("Projects/\(video.deletingPathExtension().lastPathComponent).video.json")
    }
}

/// Draws the annotations visible at a frame's time onto it. Playback preview and export use the same code,
/// so the saved video looks like the editor. Called from AVFoundation's rendering threads.
final class VideoAnnotationRenderer: @unchecked Sendable {
    private let canvasSize: CGSize
    private let lock = NSLock()
    private var annotations: [TimedAnnotation] = []
    private var revision = 0
    private var cached: (key: String, image: CIImage?)?

    init(canvasSize: CGSize) {
        self.canvasSize = canvasSize
    }

    func update(_ annotations: [TimedAnnotation]) {
        lock.lock()
        self.annotations = annotations
        revision += 1
        lock.unlock()
    }

    func composition(for asset: AVAsset) async throws -> AVVideoComposition {
        try await AVMutableVideoComposition.videoComposition(with: asset) { [self] request in
            request.finish(with: render(request.sourceImage, at: request.compositionTime.seconds), context: nil)
        }
    }

    func render(_ source: CIImage, at t: Double) -> CIImage {
        lock.lock()
        let visible = annotations.filter { $0.isVisible(at: t) }.map(\.annotation)
        let revision = revision
        lock.unlock()
        guard !visible.isEmpty else { return source }

        let extent = source.extent
        let scale = extent.width / canvasSize.width
        var image = source
        for a in visible where a.kind.isRedaction {
            let rect = CGRect(x: extent.minX + a.rect.minX * scale, y: extent.minY + a.rect.minY * scale,
                              width: a.rect.width * scale, height: a.rect.height * scale).intersection(extent)
            guard !rect.isEmpty else { continue }
            let filtered = a.kind == .blur ? Redaction.blur(source, scale: scale) : Redaction.pixelate(source, scale: scale)
            image = filtered.cropped(to: rect).composited(over: image)
        }
        let drawings = visible.filter { !$0.kind.isRedaction }
        if !drawings.isEmpty, let overlay = overlay(drawings, size: extent.size, scale: scale, revision: revision) {
            image = overlay.transformed(by: CGAffineTransform(translationX: extent.minX, y: extent.minY)).composited(over: image)
        }
        return image.cropped(to: extent)
    }

    /// The drawn annotations as one transparent image, reused while the same ones stay visible.
    private func overlay(_ drawings: [Annotation], size: CGSize, scale: CGFloat, revision: Int) -> CIImage? {
        let key = "\(revision)|" + drawings.map(\.id.uuidString).joined(separator: ",")
        lock.lock()
        if let cached, cached.key == key {
            lock.unlock()
            return cached.image
        }
        lock.unlock()

        var image: CIImage?
        if let ctx = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            ctx.scaleBy(x: scale, y: scale)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            let rc = RenderContext(pixelated: nil, blurred: nil, canvas: CGRect(origin: .zero, size: canvasSize))
            drawings.forEach { $0.draw(rc) }
            NSGraphicsContext.restoreGraphicsState()
            image = ctx.makeImage().map { CIImage(cgImage: $0) }
        }
        lock.lock()
        cached = (key, image)
        lock.unlock()
        return image
    }
}

// MARK: - Editor

/// Trims a recording and adds annotations that show for a while: pause, draw, then adjust the timing on the timeline.
/// Saving replaces the file; the original recording and the edit are kept in Projects/ so it can be edited again.
final class VideoEditorView: NSView, OverlayHost {
    private let url: URL
    private let onClose: (Bool) -> Void
    private let project: VideoProjectFile?
    private let sourceURL: URL

    private var asset: AVURLAsset?
    private let player = AVPlayer()
    private let stage = NSView()
    private let playerLayer = AVPlayerLayer()
    private var renderer: VideoAnnotationRenderer?
    private var overlay: OverlayView?
    private var frameImage: CGImage?
    private var overlayTime = 0.0
    private var frameRequest = 0
    private var pendingSelection: UUID?
    private var isScrubbing = false
    private var isSaving = false

    private var annotations: [TimedAnnotation] = []
    private var duration = 0.0
    private var trimStart = 0.0
    private var trimEnd = 0.0
    private var cuts: [VideoCut] = []
    private var sounds: [SoundChannel] = []
    private var levels: [String: SoundLevel] = [:]
    private var canvasSize = CGSize(width: 16, height: 9)
    private var scale: CGFloat = 1
    private var frameRate: Float = 30

    private let timeline = TimelineView()
    private let playButton = NSButton()
    private let cutButton = NSButton()
    private var soundControls: [SoundControl] = []
    private let timeLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "Pause and draw: shapes show for 3 seconds. Drag their bars to change when; drag the yellow edges to trim. The scissors cut out a part.")
    private let spinner = NSProgressIndicator()
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var tracksObservation: NSKeyValueObservation?

    private static let newAnnotationDuration = 3.0
    private static let newCutDuration = 2.0

    init(url: URL, onClose: @escaping (Bool) -> Void) {
        self.url = url
        self.onClose = onClose
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let root = url.deletingLastPathComponent()
        let project = (try? Data(contentsOf: VideoProjectFile.url(for: url))).flatMap { try? decoder.decode(VideoProjectFile.self, from: $0) }
            .flatMap { $0.video == url.lastPathComponent && FileManager.default.fileExists(atPath: root.appendingPathComponent($0.source).path) ? $0 : nil }
        self.project = project
        sourceURL = project.map { root.appendingPathComponent($0.source) } ?? url
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-video-editor")
        setUpViews()
        Task { @MainActor in await load() }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
    }

    private func setUpViews() {
        stage.identifier = NSUserInterfaceItemIdentifier("ssnap-video-stage")
        stage.wantsLayer = true
        stage.layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        stage.layer?.addSublayer(playerLayer)
        addSubview(stage)

        playButton.identifier = NSUserInterfaceItemIdentifier("ssnap-video-play")
        playButton.bezelStyle = .texturedRounded
        playButton.toolTip = "Play / Pause (Space)"
        playButton.onClick { [weak self] in self?.togglePlay() }
        timeLabel.identifier = NSUserInterfaceItemIdentifier("ssnap-video-time")
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        cutButton.identifier = NSUserInterfaceItemIdentifier("ssnap-video-cut")
        cutButton.bezelStyle = .texturedRounded
        cutButton.onClick { [weak self] in self?.toggleCut() }
        [playButton, cutButton, timeLabel, hintLabel, spinner].forEach(addSubview)
        updateCutButton()
        updatePlayButton()

        timeline.identifier = NSUserInterfaceItemIdentifier("ssnap-video-timeline")
        timeline.onSeek = { [weak self] t, final in self?.seek(to: t, final: final) }
        timeline.onSelect = { [weak self] id in self?.selectFromTimeline(id) }
        timeline.onTimingChanged = { [weak self] changed in self?.timingChanged(changed) }
        timeline.onCutsChanged = { [weak self] cuts, edge, final in self?.cutsChanged(cuts, edge: edge, final: final) }
        timeline.onTrimChanged = { [weak self] start, end, edge, final in self?.trimChanged(start: start, end: end, edge: edge, final: final) }
        addSubview(timeline)
    }

    @MainActor
    private func load() async {
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let length = try? await asset.load(.duration), length.seconds > 0 else {
            if let window { NSAlert(error: CocoaError(.fileReadCorruptFile)).beginSheetModal(for: window, completionHandler: nil) }
            onClose(false)
            return
        }
        self.asset = asset
        frameRate = (try? await track.load(.nominalFrameRate)) ?? 30
        duration = length.seconds
        // Annotation sizes are in points: a Retina-sized recording gets the same stroke widths as a screenshot.
        scale = project?.scale ?? (size.width > 2000 ? 2 : 1)
        canvasSize = project?.canvasSize ?? CGSize(width: size.width / scale, height: size.height / scale)
        trimStart = project?.trimStart ?? 0
        trimEnd = min(project?.trimEnd ?? duration, duration)
        cuts = project?.cuts ?? []
        sounds = (try? await SoundChannel.load(from: asset)) ?? []
        levels = project?.sound ?? [:]
        addSoundControls()
        annotations = project?.annotations ?? []

        let renderer = VideoAnnotationRenderer(canvasSize: canvasSize)
        renderer.update(annotations)
        self.renderer = renderer
        let item = AVPlayerItem(asset: asset)
        item.videoComposition = try? await renderer.composition(for: asset)
        item.forwardPlaybackEndTime = time(trimEnd)
        player.replaceCurrentItem(with: item)
        // The tracks can be switched only once the player knows them.
        tracksObservation = item.observe(\.tracks, options: .initial) { [weak self] _, _ in
            DispatchQueue.main.async { self?.chooseSoundTracks() }
        }
        applySound()

        timeObserver = player.addPeriodicTimeObserver(forInterval: time(1.0 / 30), queue: .main) { [weak self] t in
            self?.timeChanged(t.seconds)
        }
        statusObservation = player.observe(\.timeControlStatus) { [weak self] player, _ in
            DispatchQueue.main.async { self?.playbackStatusChanged() }
        }

        timeline.configure(duration: duration, trimStart: trimStart, trimEnd: trimEnd, cuts: cuts, annotations: annotations)
        timeline.loadThumbnails(from: asset)
        needsLayout = true
        seek(to: trimStart, final: true)
    }

    override func layout() {
        super.layout()
        let margin: CGFloat = 12
        let timelineHeight: CGFloat = 120
        let transportHeight: CGFloat = 30
        timeline.frame = CGRect(x: margin, y: margin, width: bounds.width - margin * 2, height: timelineHeight)
        let transportY = timeline.frame.maxY + 8
        playButton.frame = CGRect(x: margin, y: transportY, width: 40, height: transportHeight - 2)
        cutButton.frame = CGRect(x: playButton.frame.maxX + 6, y: transportY, width: 40, height: transportHeight - 2)
        timeLabel.sizeToFit()
        timeLabel.frame = CGRect(x: cutButton.frame.maxX + 10, y: transportY + (transportHeight - timeLabel.frame.height) / 2,
                                 width: max(timeLabel.frame.width, 150), height: timeLabel.frame.height)
        spinner.frame = CGRect(x: bounds.width - margin - 16, y: transportY + 7, width: 16, height: 16)
        hintLabel.sizeToFit()
        var hintX = timeLabel.frame.maxX + 12
        for control in soundControls {
            control.frame = CGRect(x: hintX, y: transportY, width: SoundControl.width, height: transportHeight - 2)
            hintX = control.frame.maxX + 12
        }
        hintLabel.frame = CGRect(x: hintX, y: transportY + (transportHeight - hintLabel.frame.height) / 2,
                                 width: max(0, spinner.frame.minX - 8 - hintX), height: hintLabel.frame.height)

        var top = bounds.height
        if let toolbar = overlay?.toolbar {
            let size = toolbar.fittingSize
            toolbar.frame = CGRect(x: ((bounds.width - size.width) / 2).rounded(), y: bounds.height - size.height - 10,
                                   width: size.width, height: size.height)
            top = toolbar.frame.minY - 10
        } else {
            top -= 52
        }
        let area = CGRect(x: margin, y: transportY + transportHeight + 8, width: bounds.width - margin * 2,
                          height: top - transportY - transportHeight - 8)
        let videoRect = OverlayView.fittedRect(canvasSize, in: area)
        stage.frame = videoRect
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = stage.bounds
        CATransaction.commit()
        overlay?.fit(canvasSize, in: area)
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 49: togglePlay() // space
        case 40: toggleCut() // k
        case 123: stepFrames(-1)
        case 124: stepFrames(1)
        default: super.keyDown(with: event)
        }
    }

    // MARK: Playback

    private func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 600) }

    private var isPlaying: Bool { player.timeControlStatus != .paused }

    private func togglePlay() {
        guard !isSaving, asset != nil else { return }
        if isPlaying {
            player.pause()
            return
        }
        overlay?.endTextEditing()
        overlay?.isHidden = true
        let now = player.currentTime().seconds
        if now >= trimEnd - 0.05 || now < trimStart {
            player.seek(to: time(trimStart), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in self?.player.play() }
        } else {
            player.play()
        }
    }

    private func stepFrames(_ count: Int) {
        guard !isPlaying, !isSaving else { return }
        let target = min(max(player.currentTime().seconds + Double(count) / Double(max(frameRate, 1)), 0), duration)
        seek(to: target, final: true)
    }

    private func seek(to t: Double, final: Bool) {
        guard asset != nil else { return }
        isScrubbing = !final
        if isPlaying { player.pause() }
        overlay?.endTextEditing()
        if !final { overlay?.isHidden = true }
        timeChanged(t)
        player.seek(to: time(t), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard let self, finished, final else { return }
            self.isScrubbing = false
            self.showFrame(at: t)
        }
    }

    private func playbackStatusChanged() {
        updatePlayButton()
        if isPlaying {
            overlay?.isHidden = true
        } else if !isScrubbing {
            showFrame(at: player.currentTime().seconds)
        }
    }

    private func timeChanged(_ t: Double) {
        timeline.playhead = t
        timeLabel.stringValue = "\(Self.format(t)) / \(Self.format(duration))"
        updateCutButton()
        // Playback jumps over what is cut out.
        if player.timeControlStatus == .playing, let cut = cut(at: t) {
            if cut.end >= trimEnd - 0.05 { player.pause() } else {
                player.seek(to: time(cut.end), toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
    }

    // MARK: Sound

    private func addSoundControls() {
        soundControls = sounds.map { channel in
            let control = SoundControl(channel, level: levels[channel.id] ?? SoundLevel()) { [weak self] level in
                self?.levels[channel.id] = level
                self?.applySound()
            }
            addSubview(control)
            return control
        }
    }

    /// Plays the separate tracks instead of the mix.
    private func chooseSoundTracks() {
        for track in player.currentItem?.tracks ?? [] where track.assetTrack?.mediaType == .audio {
            let isSeparate = sounds.contains { $0.track.trackID == track.assetTrack?.trackID }
            if track.isEnabled != isSeparate { track.isEnabled = isSeparate }
        }
    }

    /// By volume, because switching a track off while playing makes the others skip.
    private func applySound() {
        guard let item = player.currentItem, !sounds.isEmpty else { return }
        let mix = AVMutableAudioMix()
        mix.inputParameters = sounds.map { channel in
            let parameters = AVMutableAudioMixInputParameters(track: channel.track)
            let level = levels[channel.id] ?? SoundLevel()
            parameters.setVolume(level.isOn ? Float(level.volume) : 0, at: .zero)
            return parameters
        }
        item.audioMix = mix
    }

    // MARK: Cuts

    private func cut(at t: Double) -> VideoCut? { cuts.first { $0.start <= t && t < $0.end } }

    /// Cuts out a part from the playhead on, or puts back the part the playhead is in.
    private func toggleCut() {
        guard asset != nil, !isSaving else { return }
        let now = timeline.playhead
        if let current = cut(at: now) {
            cuts.removeAll { $0 == current }
        } else {
            let next = cuts.map(\.start).filter { $0 > now }.min() ?? duration
            // At the very end the part before the playhead is meant.
            let end = min(now + Self.newCutDuration, next)
            let new = end - now >= TimelineView.minimumDuration ? VideoCut(start: now, end: end)
                : VideoCut(start: max(0, end - Self.newCutDuration), end: end)
            guard !VideoCut.kept(from: trimStart, to: trimEnd, cuts: cuts + [new]).isEmpty else { return NSSound.beep() }
            cuts.append(new)
        }
        timeline.cuts = cuts
        updateCutButton()
    }

    private func cutsChanged(_ changed: [VideoCut], edge: Double, final: Bool) {
        cuts = changed
        seek(to: edge, final: final)
    }

    private func updateCutButton() {
        let isInside = cut(at: timeline.playhead) != nil
        let tip = isInside ? "Put this part back (K)" : "Cut out a part (K), then drag its red edges"
        guard cutButton.toolTip != tip else { return }
        cutButton.toolTip = tip
        cutButton.image = NSImage(systemSymbolName: isInside ? "arrow.uturn.backward" : "scissors", accessibilityDescription: tip)
    }

    private func updatePlayButton() {
        let symbol = isPlaying ? "pause.fill" : "play.fill"
        playButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: isPlaying ? "Pause" : "Play")
    }

    static func format(_ t: Double) -> String {
        let tenths = Int((max(0, t) * 10).rounded())
        return String(format: "%d:%02d.%d", tenths / 600, (tenths / 10) % 60, tenths % 10)
    }

    // MARK: Drawing on the paused frame

    /// Paused: the exact source frame goes under an editable overlay with the annotations visible at that time.
    private func showFrame(at t: Double) {
        guard let asset else { return }
        frameRequest += 1
        let request = frameRequest
        Task { @MainActor in
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            guard let frame = try? await generator.image(at: time(t)).image,
                  request == frameRequest, !isPlaying, !isScrubbing else { return }
            frameImage = frame
            overlayTime = t
            installOverlay()
        }
    }

    private func installOverlay() {
        guard let frameImage else { return }
        let selected = pendingSelection ?? overlay?.selectedID
        pendingSelection = nil
        overlay?.toolbar.removeFromSuperview()
        overlay?.removeFromSuperview()
        let o = OverlayView(frame: CGRect(origin: .zero, size: canvasSize), image: frameImage, windowRects: [], host: nil,
                            embedded: true, canCrop: false)
        o.startEditing(o.bounds, annotations: annotations.filter { $0.isVisible(at: overlayTime) }.map(\.annotation))
        addSubview(o)
        addSubview(o.toolbar)
        overlay = o
        o.select(selected)
        o.host = self
        layout()
        window?.makeFirstResponder(o)
        timeline.selectedID = o.selectedID
    }

    func stateChanged(_ overlay: OverlayView) {
        guard overlay === self.overlay else { return }
        let current = overlay.state.annotations
        let ids = Set(current.map(\.id))
        annotations.removeAll { $0.isVisible(at: overlayTime) && !ids.contains($0.annotation.id) }
        for a in current {
            if let i = annotations.firstIndex(where: { $0.annotation.id == a.id }) {
                annotations[i].annotation = a
            } else {
                let end = max(min(overlayTime + Self.newAnnotationDuration, duration), overlayTime + 0.1)
                annotations.append(TimedAnnotation(annotation: a, start: overlayTime, end: end))
            }
        }
        renderer?.update(annotations)
        timeline.annotations = annotations
        timeline.selectedID = overlay.selectedID
    }

    private func selectFromTimeline(_ id: UUID?) {
        guard let id, let a = annotations.first(where: { $0.annotation.id == id }) else {
            overlay?.select(nil)
            return
        }
        if a.isVisible(at: overlayTime), overlay?.isHidden == false {
            overlay?.select(id)
            timeline.selectedID = id
        } else {
            pendingSelection = id
            seek(to: a.start, final: true)
        }
    }

    private func timingChanged(_ changed: [TimedAnnotation]) {
        annotations = changed
        renderer?.update(annotations)
        if !isPlaying { installOverlay() }
    }

    private func trimChanged(start: Double, end: Double, edge: Double, final: Bool) {
        trimStart = start
        trimEnd = end
        player.currentItem?.forwardPlaybackEndTime = time(trimEnd)
        seek(to: edge, final: final)
    }

    // MARK: OverlayHost

    func cancel() {
        guard !isSaving else { return }
        player.pause()
        onClose(false)
    }

    /// Videos are always saved; `copy` also puts the file on the clipboard.
    func finish(_ overlay: OverlayView, save: Bool, copy: Bool) {
        guard !isSaving, let asset, let renderer else { return }
        player.pause()
        guard !VideoCut.kept(from: trimStart, to: trimEnd, cuts: cuts).isEmpty else {
            hintLabel.stringValue = "Nothing is left of the video. Put a part back first."
            return
        }
        isSaving = true
        spinner.startAnimation(nil)
        hintLabel.stringValue = "Saving…"
        let ranges = VideoCut.kept(from: trimStart, to: trimEnd, cuts: cuts).map { CMTimeRange(start: time($0.start), end: time($0.end)) }
        let screen = window?.screen?.visibleFrame
        Task { @MainActor in
            do {
                try await writeEdit(asset: asset, renderer: renderer, ranges: ranges)
                if copy {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([url as NSURL])
                }
                if AppSettings.shared.showConfirmation { Toast.show(copy ? "Saved & copied" : "Saved", on: screen) }
                onClose(true)
            } catch {
                isSaving = false
                spinner.stopAnimation(nil)
                hintLabel.stringValue = "Save failed: \(error.localizedDescription)"
            }
        }
    }

    @MainActor
    private func writeEdit(asset: AVAsset, renderer: VideoAnnotationRenderer, ranges: [CMTimeRange]) async throws {
        let root = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent
        let temp = root.appendingPathComponent(".\(name).edit.mp4")
        try? FileManager.default.removeItem(at: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let settings = AppSettings.shared
        try await Self.export(asset, to: temp, ranges: ranges, sound: levels, renderer: renderer, codec: settings.videoCodec,
                              quality: settings.videoQuality, frameRate: Int(frameRate.rounded()))

        // The first save moves the original recording into Projects/, so every later edit starts from it.
        let source = project?.source ?? "Projects/\(name)-source.\(url.pathExtension)"
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        if project == nil {
            try FileManager.default.moveItem(at: url, to: root.appendingPathComponent(source))
            try FileManager.default.moveItem(at: temp, to: url)
        } else {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        }

        let file = VideoProjectFile(createdAt: project?.createdAt ?? Date(), video: url.lastPathComponent, source: source,
                                    scale: scale, canvasSize: canvasSize, trimStart: trimStart, trimEnd: trimEnd,
                                    cuts: cuts.isEmpty ? nil : cuts,
                                    sound: levels.values.allSatisfy { $0 == SoundLevel() } ? nil : levels, annotations: annotations)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(file).write(to: VideoProjectFile.url(for: url))
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
        Transcoder.shared.enqueue(url)
    }

    /// Renders the kept ranges with their annotations, one after another, and encodes them like a new recording.
    static func export(_ asset: AVAsset, to output: URL, ranges: [CMTimeRange], sound levels: [String: SoundLevel] = [:], renderer: VideoAnnotationRenderer,
                       codec: VideoCodec, quality: Double, frameRate: Int) async throws {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let composition = try await renderer.composition(for: asset)
        let size = composition.renderSize
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: codec.outputSettings(
            width: Int(size.width), height: Int(size.height), quality: quality, frameRate: max(frameRate, 1)))
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
        let sound = try await SoundExporter(asset: asset, levels: levels, ranges: ranges, writer: writer)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: .zero)
        sound?.start()

        var position = CMTime.zero
        for range in ranges {
            let reader = try AVAssetReader(asset: asset)
            reader.timeRange = range
            let frames = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
            frames.videoComposition = composition
            frames.alwaysCopiesSampleData = false
            reader.add(frames)
            guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }
            while let sample = frames.copyNextSampleBuffer() {
                guard let pixels = CMSampleBufferGetImageBuffer(sample) else { continue }
                while !input.isReadyForMoreMediaData {
                    guard writer.status == .writing else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
                    try await Task.sleep(nanoseconds: 2_000_000)
                }
                guard adaptor.append(pixels, withPresentationTime: position + (sample.presentationTimeStamp - range.start)) else {
                    throw writer.error ?? CocoaError(.fileWriteUnknown)
                }
            }
            guard reader.status == .completed else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
            position = position + range.duration
        }
        input.markAsFinished()
        try await sound?.finish()
        writer.endSession(atSourceTime: position)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}

/// Writes the sounds that are on, in the kept ranges and mixed to one track, while the picture is being exported.
private final class SoundExporter: @unchecked Sendable {
    private let reader: AVAssetReader
    private let output: AVAssetReaderAudioMixOutput
    private let input: AVAssetWriterInput
    private let writer: AVAssetWriter
    private var writing: Task<Void, Error>?

    /// nil when nothing can be heard: the video then has no sound track. Create before the writer starts.
    init?(asset: AVAsset, levels: [String: SoundLevel], ranges: [CMTimeRange], writer: AVAssetWriter) async throws {
        let joined = AVMutableComposition()
        let mix = AVMutableAudioMix()
        var tracks: [AVMutableCompositionTrack] = []
        for channel in try await SoundChannel.load(from: asset) {
            let level = levels[channel.id] ?? SoundLevel()
            guard level.isAudible, let track = joined.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { continue }
            let available = try await channel.track.load(.timeRange)
            var position = CMTime.zero
            for range in ranges {
                // Sound that ends before the picture leaves a gap instead of moving what follows.
                let part = range.intersection(available)
                if part.duration > .zero { try track.insertTimeRange(part, of: channel.track, at: position + (part.start - range.start)) }
                position = position + range.duration
            }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(Float(level.volume), at: .zero)
            mix.inputParameters.append(parameters)
            tracks.append(track)
        }
        guard tracks.contains(where: { !$0.segments.isEmpty }) else { return nil }
        self.writer = writer
        reader = try AVAssetReader(asset: joined)
        output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: AudioMixer.sampleRate, AVNumberOfChannelsKey: AudioMixer.channels,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        output.audioMix = mix
        reader.add(output)
        input = AVAssetWriterInput(mediaType: .audio, outputSettings: AudioSamples.encoderSettings)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    func start() {
        writing = Task.detached(priority: .userInitiated) { [self] in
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

    func finish() async throws { try await writing?.value }
}

// MARK: - Sound

/// Turns one sound of the video on and off, with a slider for its volume.
final class SoundControl: NSView {
    static let width: CGFloat = 114

    private let channel: SoundChannel
    private var level: SoundLevel
    private let onChange: (SoundLevel) -> Void
    private let button = NSButton()
    private let slider = NSSlider()

    init(_ channel: SoundChannel, level: SoundLevel, onChange: @escaping (SoundLevel) -> Void) {
        self.channel = channel
        self.level = level
        self.onChange = onChange
        super.init(frame: .zero)
        button.identifier = NSUserInterfaceItemIdentifier("ssnap-video-sound-\(channel.id)")
        button.bezelStyle = .texturedRounded
        button.onClick { [weak self] in self?.toggle() }
        slider.identifier = NSUserInterfaceItemIdentifier("ssnap-video-volume-\(channel.id)")
        slider.minValue = 0
        slider.maxValue = 1
        slider.controlSize = .small
        slider.doubleValue = level.volume
        slider.toolTip = "\(channel.title): volume"
        slider.setAccessibilityLabel("\(channel.title) volume")
        slider.target = self
        slider.action = #selector(volumeChanged)
        addSubview(button)
        addSubview(slider)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        button.frame = CGRect(x: 0, y: 0, width: 40, height: bounds.height)
        slider.frame = CGRect(x: 46, y: (bounds.height - 18) / 2, width: bounds.width - 46, height: 18)
    }

    func toggle() {
        level.isOn.toggle()
        // On again at volume 0 would still be silent.
        if level.isOn, level.volume == 0 { level.volume = 1 }
        refresh()
        onChange(level)
    }

    @objc private func volumeChanged() {
        level.volume = slider.doubleValue
        level.isOn = level.volume > 0
        refresh()
        onChange(level)
    }

    private func refresh() {
        let isOn = level.isAudible
        let symbol = channel.source == .microphone ? (isOn ? "mic.fill" : "mic.slash.fill") : (isOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
        let tip = "\(channel.title): \(isOn ? "on" : "off, left out of the saved video")"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        button.contentTintColor = isOn ? nil : .systemRed
        button.toolTip = tip
        slider.doubleValue = level.isOn ? level.volume : 0
    }
}

// MARK: - Timeline

/// Frame strip with trim edges and a playhead, and below it one bar per timed annotation.
final class TimelineView: NSView {
    var onSeek: ((Double, Bool) -> Void)?
    var onSelect: ((UUID?) -> Void)?
    var onTimingChanged: (([TimedAnnotation]) -> Void)?
    /// All cuts, the edge being dragged, final.
    var onCutsChanged: (([VideoCut], Double, Bool) -> Void)?
    /// start, end, the edge being dragged, final.
    var onTrimChanged: ((Double, Double, Double, Bool) -> Void)?

    var playhead = 0.0 { didSet { needsDisplay = true } }
    var annotations: [TimedAnnotation] = [] { didSet { needsDisplay = true } }
    var cuts: [VideoCut] = [] {
        didSet {
            needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var selectedID: UUID? { didSet { needsDisplay = true } }

    private var duration = 1.0
    private var trimStart = 0.0
    private var trimEnd = 1.0
    private var thumbnails: [CGImage?] = []

    private enum Drag {
        case none, scrub
        case trimStart, trimEnd
        case cutStart(Int), cutEnd(Int)
        case move(UUID, grabOffset: Double)
        case resizeStart(UUID), resizeEnd(UUID)
    }
    private var drag = Drag.none

    private let inset: CGFloat = 10
    private let stripTop: CGFloat = 6
    private let stripHeight: CGFloat = 46
    private let laneHeight: CGFloat = 18
    private let laneGap: CGFloat = 4
    private let laneCount = 3
    static let minimumDuration = 0.2
    private static let thumbnailCount = 24

    override var isFlipped: Bool { true }

    func configure(duration: Double, trimStart: Double, trimEnd: Double, cuts: [VideoCut], annotations: [TimedAnnotation]) {
        self.duration = max(duration, 0.1)
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.cuts = cuts
        self.annotations = annotations
    }

    func loadThumbnails(from asset: AVAsset) {
        thumbnails = Array(repeating: nil, count: Self.thumbnailCount)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 160, height: 100)
        let step = duration / Double(Self.thumbnailCount)
        let times = (0..<Self.thumbnailCount).map { CMTime(seconds: (Double($0) + 0.5) * step, preferredTimescale: 600) }
        Task { @MainActor in
            for await result in generator.images(for: times) {
                guard let image = try? result.image,
                      let index = times.firstIndex(of: result.requestedTime) else { continue }
                thumbnails[index] = image
                needsDisplay = true
            }
        }
    }

    // MARK: Geometry

    private var trackWidth: CGFloat { max(1, bounds.width - inset * 2) }
    private func x(_ t: Double) -> CGFloat { inset + CGFloat(t / duration) * trackWidth }
    private func t(_ x: CGFloat) -> Double { min(max(Double((x - inset) / trackWidth) * duration, 0), duration) }
    private var strip: CGRect { CGRect(x: inset, y: stripTop, width: trackWidth, height: stripHeight) }

    /// Bars stack into lanes so overlapping annotations stay visible.
    private func barRects() -> [(TimedAnnotation, CGRect)] {
        var laneEnds = Array(repeating: -Double.infinity, count: laneCount)
        return annotations.sorted { $0.start < $1.start }.map { a in
            let lane = laneEnds.firstIndex { $0 <= a.start } ?? laneCount - 1
            laneEnds[lane] = a.end
            let y = strip.maxY + 8 + CGFloat(lane) * (laneHeight + laneGap)
            let rect = CGRect(x: x(a.start), y: y, width: max(4, x(a.end) - x(a.start)), height: laneHeight)
            return (a, rect)
        }
    }

    // MARK: Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if strip.insetBy(dx: -6, dy: -4).contains(p) {
            if abs(p.x - x(trimStart)) <= 6 {
                drag = .trimStart
            } else if abs(p.x - x(trimEnd)) <= 6 {
                drag = .trimEnd
            } else if let i = cuts.firstIndex(where: { abs(p.x - x($0.start)) <= 6 }) {
                drag = .cutStart(i)
            } else if let i = cuts.firstIndex(where: { abs(p.x - x($0.end)) <= 6 }) {
                drag = .cutEnd(i)
            } else {
                drag = .scrub
                onSeek?(t(p.x), false)
            }
            return
        }
        if let (a, rect) = barRects().last(where: { $0.1.insetBy(dx: -3, dy: 0).contains(p) }) {
            let id = a.annotation.id
            if p.x <= rect.minX + 5 {
                drag = .resizeStart(id)
            } else if p.x >= rect.maxX - 5 {
                drag = .resizeEnd(id)
            } else {
                drag = .move(id, grabOffset: t(p.x) - a.start)
            }
            onSelect?(id)
            return
        }
        drag = .scrub
        onSeek?(t(p.x), false)
    }

    override func mouseDragged(with event: NSEvent) {
        let time = t(convert(event.locationInWindow, from: nil).x)
        switch drag {
        case .none:
            break
        case .scrub:
            onSeek?(time, false)
        case .trimStart:
            trimStart = min(time, trimEnd - Self.minimumDuration)
            onTrimChanged?(trimStart, trimEnd, trimStart, false)
        case .trimEnd:
            trimEnd = max(time, trimStart + Self.minimumDuration)
            onTrimChanged?(trimStart, trimEnd, trimEnd, false)
        case .cutStart(let i):
            // Up to the cut before it.
            let limit = cuts.map(\.end).filter { $0 <= cuts[i].start }.max() ?? 0
            cuts[i].start = min(max(time, limit), cuts[i].end - Self.minimumDuration)
            onCutsChanged?(cuts, cuts[i].start, false)
        case .cutEnd(let i):
            let limit = cuts.map(\.start).filter { $0 >= cuts[i].end }.min() ?? duration
            cuts[i].end = max(min(time, limit), cuts[i].start + Self.minimumDuration)
            onCutsChanged?(cuts, cuts[i].end, false)
        case .move(let id, let offset):
            update(id) { a in
                let length = a.end - a.start
                a.start = min(max(time - offset, 0), duration - length)
                a.end = a.start + length
            }
        case .resizeStart(let id):
            update(id) { $0.start = min(time, $0.end - Self.minimumDuration) }
        case .resizeEnd(let id):
            update(id) { $0.end = max(time, $0.start + Self.minimumDuration) }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let time = t(convert(event.locationInWindow, from: nil).x)
        switch drag {
        case .scrub:
            onSeek?(time, true)
        case .trimStart:
            onTrimChanged?(trimStart, trimEnd, trimStart, true)
        case .trimEnd:
            onTrimChanged?(trimStart, trimEnd, trimEnd, true)
        case .cutStart(let i):
            onCutsChanged?(cuts, cuts[i].start, true)
        case .cutEnd(let i):
            onCutsChanged?(cuts, cuts[i].end, true)
        case .move, .resizeStart, .resizeEnd:
            onTimingChanged?(annotations)
        case .none:
            break
        }
        drag = .none
    }

    override func resetCursorRects() {
        for edge in [trimStart, trimEnd] + cuts.flatMap({ [$0.start, $0.end] }) {
            addCursorRect(CGRect(x: x(edge) - 6, y: strip.minY, width: 12, height: strip.height), cursor: .resizeLeftRight)
        }
    }

    private func update(_ id: UUID, _ change: (inout TimedAnnotation) -> Void) {
        guard let i = annotations.firstIndex(where: { $0.annotation.id == id }) else { return }
        change(&annotations[i])
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.13, alpha: 1).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()

        let strip = strip
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: strip, xRadius: 4, yRadius: 4).addClip()
        NSColor.black.setFill()
        strip.fill()
        if let ctx = NSGraphicsContext.current?.cgContext, !thumbnails.isEmpty {
            let width = strip.width / CGFloat(thumbnails.count)
            for (i, image) in thumbnails.enumerated() {
                guard let image else { continue }
                let cell = CGRect(x: strip.minX + CGFloat(i) * width, y: strip.minY, width: width, height: strip.height)
                let aspect = CGFloat(image.width) / CGFloat(image.height)
                let drawWidth = max(cell.width, cell.height * aspect)
                ctx.saveGState()
                ctx.clip(to: cell)
                // Flipped view: draw the image upside down so it appears upright.
                ctx.translateBy(x: 0, y: cell.maxY + cell.minY)
                ctx.scaleBy(x: 1, y: -1)
                ctx.draw(image, in: CGRect(x: cell.midX - drawWidth / 2, y: cell.minY, width: drawWidth, height: cell.height))
                ctx.restoreGState()
            }
        }
        NSColor.black.withAlphaComponent(0.6).setFill()
        CGRect(x: strip.minX, y: strip.minY, width: x(trimStart) - strip.minX, height: strip.height).fill()
        CGRect(x: x(trimEnd), y: strip.minY, width: strip.maxX - x(trimEnd), height: strip.height).fill()
        for cut in cuts {
            let part = CGRect(x: x(cut.start), y: strip.minY, width: x(cut.end) - x(cut.start), height: strip.height)
            NSColor.black.withAlphaComponent(0.6).setFill()
            part.fill()
            NSColor.systemRed.withAlphaComponent(0.35).setFill()
            part.fill()
            NSColor.systemRed.setFill()
            for edge in [part.minX, part.maxX] { CGRect(x: edge - 2, y: strip.minY, width: 4, height: strip.height).fill() }
        }
        NSGraphicsContext.restoreGraphicsState()

        let kept = CGRect(x: x(trimStart), y: strip.minY, width: x(trimEnd) - x(trimStart), height: strip.height)
        let border = NSBezierPath(roundedRect: kept.insetBy(dx: 1, dy: 1), xRadius: 4, yRadius: 4)
        border.lineWidth = 2
        NSColor.systemYellow.setStroke()
        border.stroke()
        NSColor.systemYellow.setFill()
        for edge in [x(trimStart), x(trimEnd)] {
            NSBezierPath(roundedRect: CGRect(x: edge - 3, y: strip.minY, width: 6, height: strip.height), xRadius: 2, yRadius: 2).fill()
        }

        for (a, rect) in barRects() {
            let isSelected = a.annotation.id == selectedID
            let fill = a.annotation.kind.isRedaction ? NSColor.systemGray : a.annotation.color.nsColor
            fill.withAlphaComponent(isSelected ? 1 : 0.75).setFill()
            let path = NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4)
            path.fill()
            if isSelected {
                path.lineWidth = 2
                NSColor.white.setStroke()
                path.stroke()
            }
            let label = NSAttributedString(string: a.annotation.timelineTitle, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .medium),
                .foregroundColor: a.annotation.kind.isRedaction || !a.annotation.color.isLight ? NSColor.white : NSColor.black,
            ])
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect.insetBy(dx: 5, dy: 0)).addClip()
            label.draw(at: CGPoint(x: rect.minX + 6, y: rect.midY - label.size().height / 2))
            NSGraphicsContext.restoreGraphicsState()
        }

        let px = x(playhead)
        NSColor.systemRed.setFill()
        CGRect(x: px - 1, y: 2, width: 2, height: bounds.height - 4).fill()
        let head = NSBezierPath()
        head.move(to: CGPoint(x: px - 5, y: 0))
        head.line(to: CGPoint(x: px + 5, y: 0))
        head.line(to: CGPoint(x: px, y: 6))
        head.close()
        head.fill()
    }
}

private extension Annotation {
    var timelineTitle: String {
        switch kind {
        case .text: text
        case .step: "\(number). \(text)"
        case .rect: "Rectangle"
        case .ellipse: "Ellipse"
        case .arrow: "Arrow"
        case .line: "Line"
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        }
    }
}
