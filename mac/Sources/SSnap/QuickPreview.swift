import AppKit
import AVFoundation

/// How long the pointer rests on a thumbnail before its preview opens.
enum PreviewDelay: String, CaseIterable, Identifiable {
    case short, medium, long

    var id: String { rawValue }
    var title: String {
        switch self {
        case .short: "Short"
        case .medium: "Medium"
        case .long: "Long"
        }
    }
    var seconds: TimeInterval {
        switch self {
        case .short: 0.25
        case .medium: 0.5
        case .long: 1
        }
    }
}

/// Large preview beside the menu bar panel while the pointer rests on a capture's thumbnail.
/// Videos play muted in a loop. It ignores the mouse and never takes focus, so the panel stays open.
final class QuickPreview {
    static let shared = QuickPreview()

    private static let maxSize = CGSize(width: 640, height: 460)
    private static let minSize = CGSize(width: 200, height: 120)
    private static let gap: CGFloat = 10

    /// The menu bar panel's window; the preview opens next to it.
    var anchorWindow: (() -> NSWindow?)?
    private(set) var item: LibraryItem?
    private var pending: DispatchWorkItem?
    private var panel: NSPanel?
    private var content: QuickPreviewView?
    private var closedAt = Date.distantPast

    private init() {
        // Rows move under a still pointer while scrolling, so the preview would no longer match.
        NotificationCenter.default.addObserver(forName: NSScrollView.didLiveScrollNotification, object: nil, queue: .main) { [weak self] _ in
            self?.close()
        }
    }

    /// The pointer is on `item`'s thumbnail.
    func thumbnailEntered(_ item: LibraryItem) {
        let settings = AppSettings.shared
        guard settings.hoverPreview, self.item != item else { return }
        pending?.cancel()
        // Going from one preview straight to the next shouldn't wait the full delay again.
        let isBrowsing = Date().timeIntervalSince(closedAt) < 0.5
        let work = DispatchWorkItem { [weak self] in self?.show(item) }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (isBrowsing ? 0.1 : settings.hoverPreviewDelay.seconds), execute: work)
    }

    /// Leaving the thumbnail stops a preview that hasn't opened yet; an open one stays until the pointer leaves the row.
    func thumbnailExited() {
        pending?.cancel()
        pending = nil
    }

    func rowExited(_ item: LibraryItem) {
        if self.item?.url == item.url { close() }
    }

    func close() {
        pending?.cancel()
        pending = nil
        guard let panel else { return }
        content?.stop()
        content = nil
        item = nil
        self.panel = nil
        closedAt = Date()
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; panel.animator().alphaValue = 0 }) { panel.close() }
    }

    func show(_ item: LibraryItem) {
        close()
        let store = LibraryStore.shared
        guard let anchor = anchorWindow?(), anchor.isVisible, let screen = anchor.screen,
              !store.isRecording(item), FileManager.default.fileExists(atPath: item.url.path) else { return }

        let area = screen.visibleFrame.insetBy(dx: Self.gap, dy: Self.gap)
        let left = anchor.frame.minX - Self.gap - area.minX
        let right = area.maxX - anchor.frame.maxX - Self.gap
        let onLeft = left >= right
        let limit = CGSize(width: min(Self.maxSize.width, max(left, right)), height: min(Self.maxSize.height, area.height))
        guard limit.width >= Self.minSize.width else { return }

        let thumbnail = store.thumbnails[item.cacheKey]
        let media = Self.pixelSize(of: item) ?? thumbnail?.size ?? limit
        let scale = min(1, limit.width / max(media.width, 1), limit.height / max(media.height, 1))
        let size = CGSize(width: max(Self.minSize.width, (media.width * scale).rounded()),
                          height: max(Self.minSize.height, (media.height * scale).rounded()))
        let x = onLeft ? anchor.frame.minX - Self.gap - size.width : anchor.frame.maxX + Self.gap
        let y = min(max(NSEvent.mouseLocation.y - size.height / 2, area.minY), area.maxY - size.height)
        let frame = CGRect(x: x, y: y, width: size.width, height: size.height)

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = anchor.level
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        let content = QuickPreviewView(item: item, thumbnail: thumbnail,
                                       maxPixels: max(size.width, size.height) * screen.backingScaleFactor)
        panel.contentView = content
        self.item = item
        self.panel = panel
        self.content = content

        let animated = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = 0
        if animated { panel.setFrame(frame.insetBy(dx: size.width * 0.04, dy: size.height * 0.04), display: false) }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.16
            $0.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
            if animated { panel.animator().setFrame(frame, display: true) }
        }
    }

    private static func pixelSize(of item: LibraryItem) -> CGSize? {
        if item.isVideo { return LibraryStore.shared.videoInfo[item.cacheKey]?.size }
        guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        return CGSize(width: width, height: height)
    }
}

/// The thumbnail right away, then the full image or the playing video on top of it.
private final class QuickPreviewView: NSView {
    private let imageLayer = CALayer()
    private let progressLayer = CALayer()
    private var playerLayer: AVPlayerLayer?
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var timeObserver: Any?
    private var progress: CGFloat = 0

    init(item: LibraryItem, thumbnail: NSImage?, maxPixels: CGFloat) {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-quick-preview")
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.1, alpha: 1).cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.25).cgColor
        imageLayer.contentsGravity = .resizeAspect
        imageLayer.contents = thumbnail
        layer?.addSublayer(imageLayer)
        if item.isVideo { play(item.url) } else if item.isGIF { animate(item.url) } else { loadImage(item.url, maxPixels: maxPixels) }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = bounds
        playerLayer?.frame = bounds
        layoutProgress()
        CATransaction.commit()
    }

    private func layoutProgress() {
        progressLayer.frame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: 3)
    }

    private func loadImage(_ url: URL, maxPixels: CGFloat) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: Int(maxPixels)]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self?.imageLayer.contents = image
                CATransaction.commit()
            }
        }
    }

    private func animate(_ url: URL) {
        let view = NSImageView(frame: bounds)
        view.autoresizingMask = [.width, .height]
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.image = NSImage(contentsOf: url)
        addSubview(view)
    }

    /// A video this Mac can't decode (AV1 on M1/M2) just keeps showing its thumbnail.
    private func play(_ url: URL) {
        let player = AVQueuePlayer()
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
        let playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
        progressLayer.backgroundColor = NSColor.ssnapAccent.cgColor
        layer?.addSublayer(progressLayer)
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self, weak player] time in
            guard let self, let duration = player?.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
            self.progress = min(1, max(0, time.seconds / duration))
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.layoutProgress()
            CATransaction.commit()
        }
        self.player = player
        self.playerLayer = playerLayer
        player.play()
    }

    func stop() {
        if let timeObserver { player?.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player?.pause()
        looper?.disableLooping()
        looper = nil
        player = nil
    }
}
