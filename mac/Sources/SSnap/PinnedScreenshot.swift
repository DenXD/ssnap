import AppKit

/// A screenshot kept above all other windows. Drag to move, scroll or pinch to resize, double-click or Esc to close.
final class PinnedScreenshot: NSPanel {
    private static var pinned: [PinnedScreenshot] = []
    /// Pinned screenshots are the only SSnap windows that belong in a recording.
    static var windowIDs: Set<CGWindowID> { Set(pinned.map { CGWindowID($0.windowNumber) }) }

    private let image: CGImage
    private let imageScale: CGFloat
    private static let minSide: CGFloat = 60

    static func pin(_ url: URL, near point: CGPoint = NSEvent.mouseLocation) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            Toast.show("Couldn't read the screenshot", on: nil)
            return
        }
        let dpi = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyDPIWidth] as? CGFloat ?? 72
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        let window = PinnedScreenshot(image: image, scale: max(1, dpi / 72), area: screen?.visibleFrame ?? .zero)
        pinned.append(window)
        window.orderFrontRegardless()
    }

    private init(image: CGImage, scale: CGFloat, area: CGRect) {
        self.image = image
        imageScale = scale
        let full = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        // A full-screen capture at its real size would cover everything.
        let fit = min(1, area.width * 0.5 / full.width, area.height * 0.5 / full.height)
        let size = CGSize(width: max(1, (full.width * fit).rounded()), height: max(1, (full.height * fit).rounded()))
        // Each new one a little lower, so they don't hide each other.
        let step = CGFloat(Self.pinned.count % 8) * 24
        super.init(contentRect: CGRect(x: area.midX - size.width / 2 + step, y: area.midY - size.height / 2 - step, width: size.width, height: size.height),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        hasShadow = true
        backgroundColor = .clear
        isOpaque = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let view = PinnedView(frame: CGRect(origin: .zero, size: size))
        view.identifier = NSUserInterfaceItemIdentifier("ssnap-pinned")
        view.wantsLayer = true
        view.layer?.contents = image
        view.layer?.contentsGravity = .resize
        view.layer?.cornerRadius = 6
        view.layer?.masksToBounds = true
        view.layer?.borderWidth = 0.5
        view.layer?.borderColor = NSColor(white: 0.5, alpha: 0.6).cgColor
        view.toolTip = "Drag to move · Scroll to resize · Double-click to close"
        view.menu = makeMenu()
        contentView = view
    }

    override var canBecomeKey: Bool { true }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy", action: #selector(copyImage), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Actual Size", action: #selector(actualSize), keyEquivalent: "").target = self
        let opacity = NSMenuItem(title: "Opacity", action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        for percent in [100, 75, 50, 25] {
            let item = submenu.addItem(withTitle: "\(percent)%", action: #selector(setOpacity), keyEquivalent: "")
            item.target = self
            item.tag = percent
        }
        opacity.submenu = submenu
        menu.addItem(opacity)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Close", action: #selector(unpin), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Close All Pinned", action: #selector(unpinAll), keyEquivalent: "").target = self
        return menu
    }

    @objc private func copyImage() {
        guard let png = Exporter.encode(image, as: .png, scale: imageScale) else { return }
        Exporter.copyToClipboard(png: png, image: image)
        Toast.show("Copied to clipboard", on: screen?.visibleFrame)
    }

    @objc private func actualSize() { resize(toWidth: CGFloat(image.width) / imageScale) }
    @objc private func setOpacity(_ item: NSMenuItem) { alphaValue = CGFloat(item.tag) / 100 }
    @objc private func unpinAll() { Self.pinned.forEach { $0.unpin() } }

    @objc fileprivate func unpin() {
        orderOut(nil)
        Self.pinned.removeAll { $0 === self }
    }

    fileprivate func zoom(by factor: CGFloat) { resize(toWidth: frame.width * factor) }

    /// Keeps the proportions and the middle of the window.
    private func resize(toWidth width: CGFloat) {
        let aspect = CGFloat(image.height) / CGFloat(image.width)
        let largest = CGFloat(image.width) / imageScale * 4
        let smallest = min(largest, max(Self.minSide, Self.minSide / aspect))
        let width = min(max(width, smallest), largest)
        let size = CGSize(width: width, height: width * aspect)
        setFrame(CGRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height), display: true)
    }
}

private final class PinnedView: NSView {
    private var pin: PinnedScreenshot? { window as? PinnedScreenshot }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        if event.clickCount == 2 { pin?.unpin() } else { window?.performDrag(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY / 300 : event.scrollingDeltaY / 20
        pin?.zoom(by: 1 + min(max(delta, -0.2), 0.2))
    }

    override func magnify(with event: NSEvent) { pin?.zoom(by: 1 + event.magnification) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { pin?.unpin() } else { super.keyDown(with: event) }
    }
}
