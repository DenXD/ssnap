import AppKit

/// Counts down before a delayed screenshot or a recording. Clicking the number cancels it.
/// The panel takes neither focus nor the active app, so open menus and tooltips stay open.
final class Countdown {
    private(set) static var current: Countdown?

    private let panel: NSPanel
    private let view: CountdownView
    private let completion: () -> Void
    private var timer: Timer?

    /// `area` is in global coordinates; the number appears in its middle. Calls `completion` right away for 0 seconds.
    static func run(seconds: Int, over area: CGRect, completion: @escaping () -> Void) {
        cancel()
        guard seconds > 0 else { return completion() }
        current = Countdown(seconds: seconds, area: area, completion: completion)
    }

    static func cancel() {
        current?.close()
    }

    private init(seconds: Int, area: CGRect, completion: @escaping () -> Void) {
        self.completion = completion
        let side: CGFloat = 104
        view = CountdownView(frame: CGRect(x: 0, y: 0, width: side, height: side))
        view.seconds = seconds
        panel = NSPanel(contentRect: CGRect(x: (area.midX - side / 2).rounded(), y: (area.midY - side / 2).rounded(), width: side, height: side),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.contentView = view
        view.onClick = { Countdown.cancel() }
        panel.orderFrontRegardless()

        // .common: an open menu of our own would hold up the default mode.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        view.seconds -= 1
        guard view.seconds <= 0 else { return }
        close()
        // Off the screen before anything is captured.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: completion)
    }

    private func close() {
        timer?.invalidate()
        panel.orderOut(nil)
        if Countdown.current === self { Countdown.current = nil }
    }
}

private final class CountdownView: NSView {
    var seconds = 0 { didSet { needsDisplay = true } }
    var onClick: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = NSUserInterfaceItemIdentifier("ssnap-countdown")
        toolTip = "Click to cancel"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(white: 0.1, alpha: 0.85).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2)).fill()
        let draw = { (text: String, font: NSFont, color: NSColor, center: CGFloat) in
            let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            let size = label.size()
            label.draw(at: CGPoint(x: self.bounds.midX - size.width / 2, y: center - size.height / 2))
        }
        draw("\(seconds)", .monospacedDigitSystemFont(ofSize: 46, weight: .semibold), .white, bounds.midY + 4)
        draw("Click to cancel", .systemFont(ofSize: 9, weight: .medium), NSColor(white: 1, alpha: 0.6), bounds.minY + 22)
    }
}
