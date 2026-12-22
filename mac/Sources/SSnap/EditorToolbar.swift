import AppKit

/// Floating toolbar shown under the selection while editing.
final class EditorToolbar: NSView {
    private weak var editor: OverlayView?
    private var toolButtons: [Tool: ToolButton] = [:]
    private var swatches: [SwatchButton] = []
    private let widthPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private var undoButton: NSButton!
    private var redoButton: NSButton!

    init(editor: OverlayView, tools: [Tool], copiesText: Bool) {
        self.editor = editor
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-toolbar")
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.96).cgColor
        layer?.cornerRadius = 10
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.15).cgColor

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.spacing = 2
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 6, bottom: 5, right: 6)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        for tool in tools {
            let button = ToolButton(symbol: tool.symbol, tip: "\(tool.title) (\(tool.key.uppercased()))", target: self, action: #selector(toolTapped(_:)))
            button.tag = tool.rawValue
            button.identifier = NSUserInterfaceItemIdentifier("ssnap-tool-\(tool)")
            toolButtons[tool] = button
            stack.addArrangedSubview(button)
        }
        stack.addArrangedSubview(separator())

        for (index, color) in Palette.colors.enumerated() {
            let swatch = SwatchButton(color: color.nsColor, target: self, action: #selector(colorTapped(_:)))
            swatch.tag = index
            swatch.identifier = NSUserInterfaceItemIdentifier("ssnap-color-\(index)")
            swatches.append(swatch)
            stack.addArrangedSubview(swatch)
        }

        widthPopup.identifier = NSUserInterfaceItemIdentifier("ssnap-width")
        widthPopup.addItems(withTitles: Palette.widths.map(\.title))
        widthPopup.controlSize = .small
        widthPopup.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        widthPopup.refusesFirstResponder = true
        widthPopup.toolTip = "Stroke width"
        widthPopup.target = self
        widthPopup.action = #selector(widthChanged)
        stack.addArrangedSubview(widthPopup)
        stack.addArrangedSubview(separator())

        undoButton = ToolButton(symbol: "arrow.uturn.backward", tip: "Undo (⌘Z)", target: self, action: #selector(undoTapped))
        undoButton.identifier = NSUserInterfaceItemIdentifier("ssnap-undo")
        redoButton = ToolButton(symbol: "arrow.uturn.forward", tip: "Redo (⇧⌘Z)", target: self, action: #selector(redoTapped))
        redoButton.identifier = NSUserInterfaceItemIdentifier("ssnap-redo")
        let save = ToolButton(symbol: "square.and.arrow.down", tip: "Save (⌘S)", target: self, action: #selector(saveTapped))
        save.identifier = NSUserInterfaceItemIdentifier("ssnap-save")
        let copy = ToolButton(symbol: "doc.on.doc", tip: "Copy (⌘C)", target: self, action: #selector(copyTapped))
        copy.identifier = NSUserInterfaceItemIdentifier("ssnap-copy")
        let text = ToolButton(symbol: "text.viewfinder", tip: "Copy Text (⇧⌘C)", target: self, action: #selector(textTapped))
        text.identifier = NSUserInterfaceItemIdentifier("ssnap-copy-text")
        let close = ToolButton(symbol: "xmark", tip: "Cancel (Esc)", target: self, action: #selector(closeTapped))
        close.identifier = NSUserInterfaceItemIdentifier("ssnap-cancel")
        [undoButton!, redoButton!, save, copy].forEach { stack.addArrangedSubview($0) }
        if copiesText { stack.addArrangedSubview(text) }
        [close].forEach { stack.addArrangedSubview($0) }

        let done = NSButton(title: "Done", target: self, action: #selector(doneTapped))
        done.identifier = NSUserInterfaceItemIdentifier("ssnap-done")
        done.bezelStyle = .push
        done.bezelColor = .ssnapAccent
        done.refusesFirstResponder = true
        done.toolTip = "Done (Return)"
        stack.setCustomSpacing(8, after: close)
        stack.addArrangedSubview(done)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func refresh(tool: Tool, color: RGBA, lineWidth: CGFloat, canUndo: Bool, canRedo: Bool) {
        toolButtons.forEach { $0.value.isActive = $0.key == tool }
        swatches.enumerated().forEach { $0.element.isChosen = Palette.colors[$0.offset] == color }
        if let index = Palette.widths.firstIndex(where: { $0.value == lineWidth }) {
            widthPopup.selectItem(at: index)
        }
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
    }

    // Swallow clicks on the toolbar background so they don't reach the canvas.
    override func mouseDown(with event: NSEvent) {}
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }

    private func separator() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            line.widthAnchor.constraint(equalToConstant: 1),
            line.heightAnchor.constraint(equalToConstant: 20),
        ])
        return line
    }

    @objc private func toolTapped(_ sender: NSButton) {
        if let tool = Tool(rawValue: sender.tag) { editor?.setTool(tool) }
    }
    @objc private func colorTapped(_ sender: NSButton) { editor?.setColor(Palette.colors[sender.tag]) }
    @objc private func widthChanged() { editor?.setLineWidth(Palette.widths[widthPopup.indexOfSelectedItem].value) }
    @objc private func undoTapped() { editor?.undo() }
    @objc private func redoTapped() { editor?.redo() }
    @objc private func saveTapped() { editor?.finish(save: true, copy: false) }
    @objc private func copyTapped() { editor?.finish(save: false, copy: true) }
    @objc private func textTapped() { editor?.copyText() }
    @objc private func closeTapped() { editor?.cancel() }
    @objc private func doneTapped() { editor?.finishWithDoneAction() }
}

final class ToolButton: NSButton {
    var isActive = false { didSet { needsDisplay = true } }

    init(symbol: String, tip: String, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        let config = NSImage.SymbolConfiguration(pointSize: 14, weight: .medium)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        imagePosition = .imageOnly
        isBordered = false
        contentTintColor = .white
        toolTip = tip
        refusesFirstResponder = true
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 30),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        if isActive {
            NSColor.ssnapAccent.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }
}

final class SwatchButton: NSButton {
    private let swatchColor: NSColor
    var isChosen = false { didSet { needsDisplay = true } }

    init(color: NSColor, target: AnyObject, action: Selector) {
        swatchColor = color
        super.init(frame: .zero)
        title = ""
        isBordered = false
        refusesFirstResponder = true
        self.target = target
        self.action = action
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 22),
            heightAnchor.constraint(equalToConstant: 28),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let ring = CGRect(x: bounds.midX - 10, y: bounds.midY - 10, width: 20, height: 20)
        if isChosen {
            let path = NSBezierPath(ovalIn: ring.insetBy(dx: 0.75, dy: 0.75))
            path.lineWidth = 1.5
            NSColor.white.setStroke()
            path.stroke()
        }
        let dot = NSBezierPath(ovalIn: ring.insetBy(dx: 4, dy: 4))
        swatchColor.setFill()
        dot.fill()
        dot.lineWidth = 0.5
        NSColor(white: 1, alpha: 0.35).setStroke()
        dot.stroke()
    }
}
