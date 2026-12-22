import AppKit
import SwiftUI

/// Thumbnail in the screen corner after a capture: click it to annotate, drag it into another app,
/// or let it fade away. It never activates SSnap, so ⌘V still pastes into the app you were in.
final class CapturePreview {
    private static var current: CapturePreview?
    private static let lifetime: TimeInterval = 6

    private let url: URL
    private let panel: NSPanel
    private var timer: Timer?
    private var isFinished = false

    /// `area` is the visible frame of the screen the capture came from.
    static func show(_ url: URL, image: CGImage, in area: CGRect?) {
        current?.dismiss(editing: false)
        current = CapturePreview(url: url, image: image, area: area ?? NSScreen.main?.visibleFrame ?? .zero)
    }

    private init(url: URL, image: CGImage, area: CGRect) {
        self.url = url
        let aspect = CGFloat(image.width) / CGFloat(max(image.height, 1))
        let size = aspect >= 1.2
            ? CGSize(width: 220, height: max(90, (220 / aspect).rounded()))
            : CGSize(width: max(120, (160 * aspect).rounded()), height: 160)
        panel = NSPanel(contentRect: CGRect(x: area.maxX - size.width - 20, y: area.minY + 20, width: size.width, height: size.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        let thumbnail = NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height))
        let view = PreviewView(image: thumbnail, url: url,
                               onEdit: { [weak self] in self?.edit() },
                               onCopy: { [weak self] in self?.copy() },
                               onText: { [weak self] in self?.copyText() },
                               onPin: { [weak self] in self?.pin() },
                               onClose: { [weak self] in self?.dismiss(editing: false) },
                               onHover: { [weak self] inside in inside ? self?.timer?.invalidate() : self?.startTimer() })
        let host = FirstMouseHostingView(rootView: view)
        host.identifier = NSUserInterfaceItemIdentifier("ssnap-capture-preview")
        panel.contentView = host
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        startTimer()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.lifetime, repeats: false) { [weak self] _ in
            self?.dismiss(editing: false)
        }
    }

    private func edit() {
        dismiss(editing: true)
        MediaWindowController.shared.show(url)
    }

    private func copy() {
        LibraryStore.shared.copy(LibraryItem(url: url, date: Date(), size: 0, isVideo: false))
        startTimer()
    }

    private func copyText() {
        TextRecognizer.copyText(from: url, on: panel.screen?.visibleFrame)
        startTimer()
    }

    private func pin() {
        PinnedScreenshot.pin(url, near: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
        dismiss(editing: false)
    }

    /// When the capture isn't being edited, it can now be re-encoded in the background.
    private func dismiss(editing: Bool) {
        guard !isFinished else { return }
        isFinished = true
        timer?.invalidate()
        if !editing { Transcoder.shared.enqueue(url) }
        if Self.current === self { Self.current = nil }
        let panel = panel
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; panel.animator().alphaValue = 0 }) {
            panel.close()
        }
    }
}

/// Clicks work on the first try even though the panel isn't key.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct PreviewView: View {
    let image: NSImage
    let url: URL
    let onEdit: () -> Void
    let onCopy: () -> Void
    let onText: () -> Void
    let onPin: () -> Void
    let onClose: () -> Void
    let onHover: (Bool) -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture(perform: onEdit)
                .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }

            HStack {
                CornerButton(symbol: "pin.fill", help: "Pin above other windows", id: "ssnap-preview-pin", action: onPin)
                Spacer()
                CornerButton(symbol: "xmark", help: "Close", id: "ssnap-preview-close", action: onClose)
            }
            .padding(6)

            VStack {
                Spacer()
                HStack(spacing: 6) {
                    PreviewButton(title: "Edit", symbol: "pencil.tip", id: "ssnap-preview-edit", action: onEdit)
                    PreviewButton(title: "Copy", symbol: "doc.on.doc", id: "ssnap-preview-copy", action: onCopy)
                    PreviewButton(title: "Text", symbol: "text.viewfinder", id: "ssnap-preview-text", action: onText)
                        .help("Copy the text in this screenshot")
                }
                .padding(8)
            }
            .frame(maxWidth: .infinity)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white.opacity(0.3), lineWidth: 1))
        .onHover(perform: onHover)
        .help("Click to add arrows, shapes or blur · Drag into another app")
    }
}

private struct CornerButton: View {
    let symbol: String
    let help: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(.black.opacity(0.6)))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier(id)
    }
}

private struct PreviewButton: View {
    let title: String
    let symbol: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(.black.opacity(0.65)))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}
