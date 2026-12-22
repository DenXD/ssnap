import AppKit

/// Quick settings shown under the selected area before a recording starts. Changes apply to this recording only.
final class RecordingSetupBar: NSView {
    private weak var editor: OverlayView?
    private let resolutionPopup = RecordingSetupBar.popup("ssnap-record-resolution", tip: "Final resolution")
    private let fpsPopup = RecordingSetupBar.popup("ssnap-record-fps", tip: "Frame rate")
    private let codecPopup = RecordingSetupBar.popup("ssnap-record-codec", tip: "Codec")
    private let qualityPopup = RecordingSetupBar.popup("ssnap-record-quality", tip: "Quality")
    private let microphonePopup = RecordingSetupBar.popup("ssnap-record-microphone", tip: "Microphone")
    private let soundButton = NSButton(checkboxWithTitle: "System sound", target: nil, action: nil)
    private let microphones = MicrophoneCapture.choices
    private let sizeLabel = NSTextField(labelWithString: "")
    private static let qualities = [0.4, 0.5, 0.65, 0.8, 0.9, 1.0]

    init(editor: OverlayView) {
        self.editor = editor
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-record-setup")
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.96).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.15).cgColor

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let icon = NSImageView(image: NSImage(systemSymbolName: "video.fill", accessibilityDescription: nil)!)
        icon.contentTintColor = .systemRed
        stack.addArrangedSubview(icon)

        resolutionPopup.addItems(withTitles: VideoResolution.allCases.map(\.title))
        fpsPopup.addItems(withTitles: RecordingOptions.frameRates.map { "\($0) fps" })
        codecPopup.addItems(withTitles: VideoCodec.allCases.map(\.title))
        qualityPopup.addItems(withTitles: Self.qualities.map { "Quality \(Int($0 * 100))%" })
        // By menu item: two microphones can have the same name, which addItems(withTitles:) would drop.
        microphones.forEach { microphonePopup.menu?.addItem(withTitle: $0.title, action: nil, keyEquivalent: "") }
        for popup in [resolutionPopup, fpsPopup, codecPopup, qualityPopup, microphonePopup] {
            popup.target = self
            popup.action = #selector(changed)
            stack.addArrangedSubview(popup)
        }

        microphonePopup.widthAnchor.constraint(lessThanOrEqualToConstant: 150).isActive = true
        soundButton.identifier = NSUserInterfaceItemIdentifier("ssnap-record-sound")
        soundButton.controlSize = .small
        soundButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        soundButton.refusesFirstResponder = true
        soundButton.toolTip = "Record the sound of other apps"
        soundButton.target = self
        soundButton.action = #selector(changed)
        stack.addArrangedSubview(soundButton)

        sizeLabel.identifier = NSUserInterfaceItemIdentifier("ssnap-record-size")
        sizeLabel.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        sizeLabel.textColor = .secondaryLabelColor
        stack.addArrangedSubview(sizeLabel)

        let close = ToolButton(symbol: "xmark", tip: "Cancel (Esc)", target: self, action: #selector(closeTapped))
        close.identifier = NSUserInterfaceItemIdentifier("ssnap-record-cancel")
        stack.addArrangedSubview(close)

        let record = NSButton(title: "Record", target: self, action: #selector(recordTapped))
        record.identifier = NSUserInterfaceItemIdentifier("ssnap-record-start")
        record.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil)
        record.imagePosition = .imageLeading
        record.bezelStyle = .push
        record.bezelColor = .systemRed
        record.refusesFirstResponder = true
        record.toolTip = "Start recording (Return)"
        stack.addArrangedSubview(record)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh(options: RecordingOptions, outputSize: CGSize) {
        resolutionPopup.selectItem(at: VideoResolution.allCases.firstIndex(of: options.resolution) ?? 0)
        fpsPopup.selectItem(at: RecordingOptions.frameRates.firstIndex(of: options.frameRate) ?? 2)
        codecPopup.selectItem(at: VideoCodec.allCases.firstIndex(of: options.codec) ?? 0)
        let nearest = Self.qualities.enumerated().min { abs($0.element - options.quality) < abs($1.element - options.quality) }
        qualityPopup.selectItem(at: nearest?.offset ?? 2)
        qualityPopup.isHidden = !options.codec.supportsQuality
        // A microphone that isn't connected now is replaced by the default one.
        microphonePopup.selectItem(at: microphones.firstIndex { $0.id == options.microphone } ?? 1)
        soundButton.state = options.systemAudio ? .on : .off
        sizeLabel.stringValue = "\(Int(outputSize.width)) × \(Int(outputSize.height))"
    }

    // Swallow clicks on the bar background so they don't reach the canvas.
    override func mouseDown(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    private static func popup(_ id: String, tip: String) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.identifier = NSUserInterfaceItemIdentifier(id)
        popup.controlSize = .small
        popup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        popup.refusesFirstResponder = true
        popup.toolTip = tip
        return popup
    }

    @objc private func changed() {
        guard let editor else { return }
        var options = editor.recordingOptions
        options.resolution = VideoResolution.allCases[resolutionPopup.indexOfSelectedItem]
        options.frameRate = RecordingOptions.frameRates[fpsPopup.indexOfSelectedItem]
        options.codec = VideoCodec.allCases[codecPopup.indexOfSelectedItem]
        options.quality = Self.qualities[qualityPopup.indexOfSelectedItem]
        options.microphone = microphones[microphonePopup.indexOfSelectedItem].id
        options.systemAudio = soundButton.state == .on
        editor.setRecordingOptions(options)
    }

    @objc private func closeTapped() { editor?.cancel() }
    @objc private func recordTapped() { editor?.startRecording() }
}
