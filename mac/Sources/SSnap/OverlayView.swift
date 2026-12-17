import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins

struct EditorState: Equatable {
    var selection: CGRect
    var annotations: [Annotation]
}

/// Full-screen view over the frozen screenshot: first picks a region/window,
/// then becomes the in-place annotation editor for that region.
final class OverlayView: NSView, NSTextFieldDelegate {
    let screenImage: CGImage
    let scale: CGFloat
    private let windowRects: [CGRect]
    private weak var session: CaptureSession?

    private enum Phase { case selecting, editing, recordSetup }
    private enum Drag {
        case none, selecting, crop
        case resizeSelection(handle: Int)
        case drawing(UUID)
        case moving(UUID, last: CGPoint)
        case annotationHandle(UUID, handle: Int)
    }
    private struct TextEdit {
        var id: UUID?
        var anchor: CGPoint
        var isStep: Bool
    }

    private var phase = Phase.selecting
    private(set) var state = EditorState(selection: .zero, annotations: [])
    private var undoStack: [EditorState] = []
    private var redoStack: [EditorState] = []
    private var snapshot: EditorState?

    private var tool = AppSettings.shared.lastTool
    private var color = Palette.colors[min(AppSettings.shared.lastColorIndex, Palette.colors.count - 1)]
    private var lineWidth = CGFloat(AppSettings.shared.lastLineWidth)
    private var selectedID: UUID?

    private var hoverRect: CGRect?
    private var drag = Drag.none
    private var dragStart = CGPoint.zero
    private var dragOrigin = CGRect.zero
    private var didDrag = false
    private var cropRect: CGRect?

    private var textField: NSTextField?
    private var textEdit: TextEdit?

    private lazy var toolbar = EditorToolbar(editor: self)
    private lazy var setupBar = RecordingSetupBar(editor: self)
    private(set) var recordingOptions = RecordingOptions.defaults
    private lazy var pixelated: CGImage? = Self.pixelate(screenImage, blockSize: 12 * scale)

    var pixelatedIfNeeded: CGImage? {
        state.annotations.contains { $0.kind == .blur } ? pixelated : nil
    }

    init(frame: CGRect, image: CGImage, windowRects: [CGRect], session: CaptureSession) {
        screenImage = image
        scale = CGFloat(image.width) / frame.width
        self.windowRects = windowRects
        self.session = session
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("ssnap-overlay")
        addSubview(toolbar)
        toolbar.isHidden = true
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: - Phases

    func updateHover() {
        guard phase == .selecting, let window else { return }
        // The panel never activates the app, so cursor rects alone don't apply.
        NSCursor.crosshair.set()
        let p = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let rect = windowRects.first { $0.contains(p) }
        if rect != hoverRect {
            hoverRect = rect
            needsDisplay = true
        }
    }

    func startEditing(_ rect: CGRect) {
        phase = .editing
        hoverRect = nil
        state.selection = rect.intersection(bounds)
        toolbar.isHidden = false
        refreshToolbar()
        layoutToolbar()
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        session?.editingStarted(on: self)
        needsDisplay = true
    }

    func choose(_ rect: CGRect) {
        if session?.recordsVideo == true {
            startRecordSetup(rect)
        } else {
            startEditing(rect)
        }
    }

    // MARK: - Recording setup

    private func startRecordSetup(_ rect: CGRect) {
        phase = .recordSetup
        hoverRect = nil
        state.selection = rect.intersection(bounds)
        addSubview(setupBar)
        refreshSetupBar()
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        session?.editingStarted(on: self)
        needsDisplay = true
    }

    func setRecordingOptions(_ options: RecordingOptions) {
        recordingOptions = options
        refreshSetupBar()
        window?.makeFirstResponder(self)
    }

    func startRecording() {
        session?.record(state.selection, options: recordingOptions, on: self)
    }

    private func refreshSetupBar() {
        let size = ScreenRecorder.outputSize(points: state.selection.size, scale: scale, options: recordingOptions)
        setupBar.refresh(options: recordingOptions, outputSize: size)
        layoutToolbar()
    }

    // MARK: - Toolbar actions

    func setTool(_ newTool: Tool) {
        finishTextEditing(commit: true)
        tool = newTool
        if newTool.annotationKind != nil || newTool == .text || newTool == .step {
            AppSettings.shared.lastTool = newTool
        }
        if newTool != .select { selectedID = nil }
        refreshToolbar()
        window?.invalidateCursorRects(for: self)
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func setColor(_ newColor: RGBA) {
        color = newColor
        AppSettings.shared.lastColorIndex = Palette.colors.firstIndex(of: newColor) ?? 0
        applyToSelected { $0.color = newColor }
    }

    func setLineWidth(_ width: CGFloat) {
        lineWidth = width
        AppSettings.shared.lastLineWidth = Double(width)
        applyToSelected { $0.lineWidth = width }
    }

    func undo() {
        finishTextEditing(commit: true)
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(state)
        state = previous
        historyChanged()
    }

    func redo() {
        finishTextEditing(commit: true)
        guard let next = redoStack.popLast() else { return }
        undoStack.append(state)
        state = next
        historyChanged()
    }

    func finish(save: Bool, copy: Bool) {
        finishTextEditing(commit: true)
        selectedID = nil
        session?.finish(self, save: save, copy: copy)
    }

    func finishWithDoneAction() {
        let action = AppSettings.shared.doneAction
        finish(save: action != .copy, copy: action != .save)
    }

    func cancel() {
        session?.cancel()
    }

    private func applyToSelected(_ change: (inout Annotation) -> Void) {
        if let id = selectedID {
            snapshot = state
            update(id, change)
            commitSnapshot()
        }
        refreshToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func deleteSelected() {
        guard let id = selectedID else { return }
        snapshot = state
        state.annotations.removeAll { $0.id == id }
        selectedID = nil
        commitSnapshot()
        needsDisplay = true
    }

    private func historyChanged() {
        if selectedAnnotation == nil { selectedID = nil }
        refreshToolbar()
        layoutToolbar()
        needsDisplay = true
    }

    private func commitSnapshot() {
        if let snapshot, snapshot != state {
            undoStack.append(snapshot)
            redoStack.removeAll()
        }
        snapshot = nil
        refreshToolbar()
    }

    private func refreshToolbar() {
        toolbar.refresh(tool: tool, color: color, lineWidth: lineWidth, canUndo: !undoStack.isEmpty, canRedo: !redoStack.isEmpty)
    }

    private func layoutToolbar() {
        guard phase != .selecting else { return }
        let bar: NSView = phase == .editing ? toolbar : setupBar
        let size = bar.fittingSize
        let sel = state.selection
        let x = min(max(sel.midX - size.width / 2, bounds.minX + 8), bounds.maxX - size.width - 8)
        var y = sel.minY - size.height - 10
        if y < bounds.minY + 8 {
            y = sel.maxY + 10
            if y + size.height > bounds.maxY - 8 { y = sel.minY + 10 }
        }
        bar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        window?.invalidateCursorRects(for: self)
    }

    // MARK: - Annotations

    private func annotation(_ id: UUID?) -> Annotation? {
        state.annotations.first { $0.id == id }
    }

    private var selectedAnnotation: Annotation? { annotation(selectedID) }

    private func topAnnotation(at p: CGPoint) -> Annotation? {
        state.annotations.last { $0.hitTest(p) }
    }

    private func update(_ id: UUID, _ change: (inout Annotation) -> Void) {
        guard let i = state.annotations.firstIndex(where: { $0.id == id }) else { return }
        change(&state.annotations[i])
    }

    private func constrained(_ a: CGPoint, _ b: CGPoint, kind: Annotation.Kind) -> CGPoint {
        let dx = b.x - a.x, dy = b.y - a.y
        if kind == .line || kind == .arrow {
            let step = CGFloat.pi / 4
            let angle = (atan2(dy, dx) / step).rounded() * step
            let length = hypot(dx, dy)
            return CGPoint(x: a.x + cos(angle) * length, y: a.y + sin(angle) * length)
        }
        let side = max(abs(dx), abs(dy))
        return CGPoint(x: a.x + (dx < 0 ? -side : side), y: a.y + (dy < 0 ? -side : side))
    }

    private func selectionHandles(_ r: CGRect) -> [CGPoint] {
        [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.midX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
         CGPoint(x: r.maxX, y: r.midY), CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.midX, y: r.maxY),
         CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.minX, y: r.midY)]
    }

    private func resized(_ r: CGRect, handle: Int, to p: CGPoint) -> CGRect {
        var minX = r.minX, maxX = r.maxX, minY = r.minY, maxY = r.maxY
        if [0, 6, 7].contains(handle) { minX = p.x }
        if [2, 3, 4].contains(handle) { maxX = p.x }
        if [0, 1, 2].contains(handle) { minY = p.y }
        if [4, 5, 6].contains(handle) { maxY = p.y }
        return CGRect(from: CGPoint(x: minX, y: minY), to: CGPoint(x: maxX, y: maxY)).intersection(bounds)
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, bounds.minX), bounds.maxX), y: min(max(p.y, bounds.minY), bounds.maxY))
    }

    // MARK: - Text editing

    private func beginTextEditing(id: UUID?, anchor: CGPoint, isStep: Bool) {
        let existing = annotation(id)
        let font = isStep ? Annotation.bubbleFont : Annotation.textFont(existing?.lineWidth ?? lineWidth)
        let field = NSTextField(string: existing?.text ?? "")
        field.identifier = NSUserInterfaceItemIdentifier("ssnap-text-field")
        field.font = font
        field.textColor = isStep ? .white : (existing?.color ?? color).nsColor
        field.isBordered = false
        field.isBezeled = false
        field.focusRingType = .none
        field.drawsBackground = true
        field.backgroundColor = NSColor(white: 0, alpha: 0.55)
        field.placeholderString = isStep ? "Comment" : "Text"
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.delegate = self

        let height = ceil(font.ascender - font.descender + font.leading) + 4
        let origin: CGPoint
        if isStep, let step = existing {
            origin = CGPoint(x: anchor.x + step.stepRadius + 6, y: anchor.y - height / 2)
        } else {
            origin = CGPoint(x: anchor.x, y: anchor.y - height)
        }
        field.frame = CGRect(origin: origin, size: CGSize(width: 120, height: height))
        addSubview(field)
        textField = field
        textEdit = TextEdit(id: id, anchor: anchor, isStep: isStep)
        resizeTextField()
        window?.makeFirstResponder(field)
        needsDisplay = true
    }

    private func resizeTextField() {
        guard let field = textField else { return }
        let text = field.stringValue.isEmpty ? (field.placeholderString ?? "") : field.stringValue
        let width = NSAttributedString(string: text, attributes: [.font: field.font as Any]).size().width
        field.frame.size.width = max(120, ceil(width) + 24)
    }

    private func finishTextEditing(commit: Bool) {
        guard let field = textField, let edit = textEdit else { return }
        textField = nil
        textEdit = nil
        field.delegate = nil
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        window?.makeFirstResponder(self)
        field.removeFromSuperview()

        if commit {
            let before = state
            if let id = edit.id {
                if text.isEmpty && !edit.isStep {
                    state.annotations.removeAll { $0.id == id }
                } else {
                    update(id) { $0.text = text }
                }
            } else if !text.isEmpty {
                state.annotations.append(Annotation(kind: .text, points: [edit.anchor], color: color, lineWidth: lineWidth, text: text))
            }
            if before != state {
                undoStack.append(before)
                redoStack.removeAll()
            }
        }
        refreshToolbar()
        needsDisplay = true
    }

    func controlTextDidChange(_ obj: Notification) { resizeTextField() }
    func controlTextDidEndEditing(_ obj: Notification) { finishTextEditing(commit: true) }

    // MARK: - Mouse

    override func mouseMoved(with event: NSEvent) {
        updateHover()
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        window?.makeKey()
        if textField != nil {
            finishTextEditing(commit: true)
            return
        }
        dragStart = p
        didDrag = false
        if phase == .selecting {
            drag = .selecting
            return
        }

        snapshot = state
        if let handle = selectionHandles(state.selection).firstIndex(where: { $0.distance(to: p) <= 8 }) {
            drag = .resizeSelection(handle: handle)
            dragOrigin = state.selection
            return
        }
        guard phase == .editing else { return }

        switch tool {
        case .select:
            if let a = selectedAnnotation, let handle = a.handles.firstIndex(where: { $0.distance(to: p) <= 8 }) {
                drag = .annotationHandle(a.id, handle: handle)
            } else if let a = topAnnotation(at: p) {
                selectedID = a.id
                if event.clickCount == 2 && (a.kind == .text || a.kind == .step) {
                    beginTextEditing(id: a.id, anchor: a.points[0], isStep: a.kind == .step)
                } else {
                    drag = .moving(a.id, last: p)
                }
            } else {
                selectedID = nil
            }
        case .eraser:
            if let a = topAnnotation(at: p) {
                state.annotations.removeAll { $0.id == a.id }
            }
        case .crop:
            drag = .crop
        case .text:
            if let a = topAnnotation(at: p), a.kind == .text {
                beginTextEditing(id: a.id, anchor: a.points[0], isStep: false)
            } else {
                beginTextEditing(id: nil, anchor: p, isStep: false)
            }
        case .step:
            let number = (state.annotations.filter { $0.kind == .step }.map(\.number).max() ?? 0) + 1
            let step = Annotation(kind: .step, points: [p], color: color, lineWidth: lineWidth, number: number)
            state.annotations.append(step)
            commitSnapshot()
            beginTextEditing(id: step.id, anchor: p, isStep: true)
        case .rect, .ellipse, .arrow, .line, .pen, .highlighter, .blur:
            guard let kind = tool.annotationKind else { break }
            let points = kind == .pen || kind == .highlighter ? [p] : [p, p]
            let a = Annotation(kind: kind, points: points, color: color, lineWidth: lineWidth)
            state.annotations.append(a)
            drag = .drawing(a.id)
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let p = clamp(convert(event.locationInWindow, from: nil))
        if !didDrag && p.distance(to: dragStart) > 2 { didDrag = true }
        guard didDrag else { return }

        switch drag {
        case .none:
            return
        case .selecting:
            hoverRect = nil
            state.selection = CGRect(from: dragStart, to: p)
        case .crop:
            cropRect = CGRect(from: dragStart, to: p)
        case .resizeSelection(let handle):
            state.selection = resized(dragOrigin, handle: handle, to: p)
            if phase == .recordSetup { refreshSetupBar() } else { layoutToolbar() }
        case .drawing(let id):
            update(id) { a in
                if a.kind == .pen || a.kind == .highlighter {
                    a.points.append(p)
                } else {
                    a.points[1] = event.modifierFlags.contains(.shift) ? constrained(a.points[0], p, kind: a.kind) : p
                }
            }
        case .moving(let id, let last):
            update(id) { $0.offset(by: p - last) }
            drag = .moving(id, last: p)
        case .annotationHandle(let id, let handle):
            update(id) { $0.moveHandle(handle, to: p) }
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        switch drag {
        case .selecting:
            if !didDrag {
                choose(hoverRect ?? bounds)
            } else if state.selection.width >= 4 && state.selection.height >= 4 {
                choose(state.selection)
            } else {
                state.selection = .zero
            }
        case .crop:
            if let crop = cropRect, crop.width >= 4, crop.height >= 4 {
                state.selection = crop
                selectedID = nil
                layoutToolbar()
            }
            cropRect = nil
        case .drawing(let id):
            if annotation(id)?.isDegenerate == true {
                state.annotations.removeAll { $0.id == id }
            }
        default:
            break
        }
        drag = .none
        commitSnapshot()
        needsDisplay = true
    }

    // MARK: - Keyboard

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: // esc
            cancelOperation(nil)
            return
        case 36, 76: // return, enter
            if phase == .editing { finishWithDoneAction() }
            if phase == .recordSetup { startRecording() }
            return
        case 51, 117: // delete, forward delete
            deleteSelected()
            return
        default:
            break
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option])
        if phase == .editing, modifiers.isEmpty,
           let key = event.charactersIgnoringModifiers?.lowercased(),
           let newTool = Tool.allCases.first(where: { $0.key == key }) {
            setTool(newTool)
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard phase == .editing, textField == nil, event.type == .keyDown,
              let key = event.charactersIgnoringModifiers?.lowercased() else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if modifiers == [.command] {
            switch key {
            case "z": undo(); return true
            case "c": finish(save: false, copy: true); return true
            case "s": finish(save: true, copy: false); return true
            default: break
            }
        } else if modifiers == [.command, .shift], key == "z" {
            redo()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func cancelOperation(_ sender: Any?) {
        if textField != nil {
            finishTextEditing(commit: false)
        } else {
            cancel()
        }
    }

    override func resetCursorRects() {
        let usesArrow = phase == .editing && (tool == .select || tool == .eraser)
        addCursorRect(bounds, cursor: usesArrow ? .arrow : .crosshair)
    }

    // MARK: - Drawing

    private var focusRect: CGRect? {
        switch phase {
        case .editing, .recordSetup:
            return state.selection
        case .selecting:
            if case .selecting = drag, didDrag { return state.selection }
            return hoverRect
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.draw(screenImage, in: bounds)

        let focus = focusRect
        let dim = CGMutablePath()
        dim.addRect(bounds)
        if let focus { dim.addRect(focus) }
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.45).cgColor)
        ctx.addPath(dim)
        ctx.fillPath(using: .evenOdd)

        if phase == .editing {
            ctx.saveGState()
            ctx.clip(to: state.selection)
            let rc = RenderContext(pixelated: pixelatedIfNeeded, canvas: bounds)
            for a in state.annotations where !(a.kind == .text && a.id == textEdit?.id) {
                a.draw(rc)
            }
            ctx.restoreGState()
        }

        if let focus {
            let border = NSBezierPath(rect: focus.insetBy(dx: -0.5, dy: -0.5))
            border.lineWidth = phase == .editing ? 1 : 2
            NSColor.controlAccentColor.setStroke()
            border.stroke()
            drawSizeLabel(for: focus)
        }

        if phase == .recordSetup {
            selectionHandles(state.selection).forEach { drawHandle(at: $0, square: true) }
        }
        if phase == .editing {
            selectionHandles(state.selection).forEach { drawHandle(at: $0, square: true) }
            if let a = selectedAnnotation {
                let outline = NSBezierPath(rect: a.bounds.insetBy(dx: -4, dy: -4))
                outline.lineWidth = 1
                outline.setLineDash([4, 3], count: 2, phase: 0)
                NSColor.white.setStroke()
                outline.stroke()
                a.handles.forEach { drawHandle(at: $0, square: false) }
            }
        }

        if let crop = cropRect {
            let path = NSBezierPath(rect: crop)
            path.lineWidth = 1.5
            path.setLineDash([6, 4], count: 2, phase: 0)
            NSColor.white.setStroke()
            path.stroke()
        }

        if phase == .selecting, !didDrag {
            let action = session?.recordsVideo == true ? "Drag to select an area to record" : "Drag to select an area"
            drawHint("\(action)  ·  Click a window  ·  Click empty space for full screen  ·  Esc to cancel")
        }
    }

    private func drawHint(_ text: String) {
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        let size = label.size()
        let box = CGRect(x: bounds.midX - (size.width + 28) / 2, y: bounds.maxY - size.height - 16 - 60,
                         width: ceil(size.width) + 28, height: ceil(size.height) + 16)
        NSColor(white: 0.1, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: box, xRadius: box.height / 2, yRadius: box.height / 2).fill()
        label.draw(at: CGPoint(x: box.minX + 14, y: box.minY + 8))
    }

    private func drawHandle(at p: CGPoint, square: Bool) {
        let r = CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)
        let path = square ? NSBezierPath(rect: r) : NSBezierPath(ovalIn: r)
        NSColor.white.setFill()
        path.fill()
        path.lineWidth = 1
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }

    private func drawSizeLabel(for r: CGRect) {
        let text = "\(Int((r.width * scale).rounded())) × \(Int((r.height * scale).rounded()))"
        let label = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ])
        let size = label.size()
        var box = CGRect(x: r.minX, y: r.maxY + 6, width: ceil(size.width) + 12, height: ceil(size.height) + 6)
        if box.maxY > bounds.maxY {
            box.origin = CGPoint(x: r.minX + 6, y: r.maxY - box.height - 6)
        }
        NSColor(white: 0, alpha: 0.75).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        label.draw(at: CGPoint(x: box.minX + 6, y: box.minY + 3))
    }

    private static func pixelate(_ image: CGImage, blockSize: CGFloat) -> CGImage? {
        let input = CIImage(cgImage: image)
        let filter = CIFilter.pixellate()
        filter.inputImage = input.clampedToExtent()
        filter.scale = Float(blockSize)
        filter.center = .zero
        guard let output = filter.outputImage?.cropped(to: input.extent) else { return nil }
        return CIContext().createCGImage(output, from: input.extent)
    }
}
