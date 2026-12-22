import AppKit

/// Floating controls while recording: elapsed time, pause, stop and discard. Drag it anywhere.
/// Like all SSnap windows it is left out of the video.
final class RecordingBar: NSView {
    private let recorder: ScreenRecorder
    private let dot = NSView()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private var pauseButton: ToolButton!
    private let microphoneIcon = NSImageView()
    private var timer: Timer?

    /// `region` is the recorded area in global coordinates; nil when the whole screen is recorded.
    static func show(for recorder: ScreenRecorder, on screen: NSScreen, region: CGRect?) -> NSPanel {
        let bar = RecordingBar(recorder: recorder)
        let size = bar.fittingSize
        let panel = NSPanel(contentRect: CGRect(origin: origin(size, area: screen.visibleFrame, region: region), size: size),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = bar
        panel.orderFrontRegardless()
        return panel
    }

    /// Under the recorded area, above it if there's no room, else at the bottom of the screen.
    static func origin(_ size: CGSize, area: CGRect, region: CGRect?) -> CGPoint {
        let center = region?.midX ?? area.midX
        let x = min(max(center - size.width / 2, area.minX + 8), area.maxX - size.width - 8)
        var y = area.minY + 24
        if let region {
            if region.minY - size.height - 12 >= area.minY {
                y = region.minY - size.height - 12
            } else if region.maxY + 12 + size.height <= area.maxY {
                y = region.maxY + 12
            }
        }
        return CGPoint(x: x.rounded(), y: y.rounded())
    }

    private init(recorder: ScreenRecorder) {
        self.recorder = recorder
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-recording-bar")
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.96).cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.15).cgColor

        dot.wantsLayer = true
        dot.layer?.cornerRadius = 5
        dot.translatesAutoresizingMaskIntoConstraints = false
        timeLabel.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-time")
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
        timeLabel.alignment = .left
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        pauseButton = ToolButton(symbol: "pause.fill", tip: "Pause", target: self, action: #selector(pauseTapped))
        pauseButton.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-pause")
        let stop = ToolButton(symbol: "stop.fill", tip: "Stop and save", target: self, action: #selector(stopTapped))
        stop.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-stop")
        stop.contentTintColor = .systemRed
        let discard = ToolButton(symbol: "trash", tip: "Stop and move to Trash", target: self, action: #selector(discardTapped))
        discard.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-discard")

        microphoneIcon.identifier = NSUserInterfaceItemIdentifier("ssnap-recording-microphone")
        microphoneIcon.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "Microphone")
        microphoneIcon.toolTip = "Microphone: green while it hears you"
        microphoneIcon.isHidden = !recorder.recordsMicrophone

        let stack = NSStackView(views: [dot, timeLabel, microphoneIcon, pauseButton, stop, discard])
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.setCustomSpacing(8, after: dot)
        stack.setCustomSpacing(6, after: timeLabel)
        stack.setCustomSpacing(6, after: microphoneIcon)
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 10),
            dot.heightAnchor.constraint(equalToConstant: 10),
            // Wide enough for 0:00:00, so the bar doesn't resize as time passes.
            timeLabel.widthAnchor.constraint(equalToConstant: 62),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        refresh()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { timer?.invalidate() }
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

    private func refresh() {
        let paused = recorder.isPaused
        timeLabel.stringValue = Self.format(recorder.elapsed)
        timeLabel.textColor = paused ? .secondaryLabelColor : .labelColor
        dot.layer?.backgroundColor = (paused ? NSColor.systemOrange : .systemRed).cgColor
        if recorder.recordsMicrophone {
            microphoneIcon.contentTintColor = recorder.takeMicrophonePeak() > 0.02 && !paused ? .systemGreen : .tertiaryLabelColor
        }
        let tip = paused ? "Resume" : "Pause"
        if pauseButton.toolTip != tip {
            pauseButton.toolTip = tip
            pauseButton.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: tip)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .medium))
        }
    }

    static func format(_ seconds: Double) -> String {
        let s = Int(max(0, seconds))
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    @objc private func pauseTapped() {
        recorder.togglePause()
        refresh()
    }
    @objc private func stopTapped() { recorder.stop() }
    @objc private func discardTapped() { recorder.stop(discard: true) }
}
