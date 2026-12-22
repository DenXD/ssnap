import AppKit
import AVKit

/// In-app window for captures. Screenshots open straight in the editor; videos open in a player
/// with an Edit button, and ← and → step through the library.
final class MediaWindowController: NSObject, NSWindowDelegate {
    static let shared = MediaWindowController()

    private var window: NSWindow?
    private var url: URL?
    private var player: AVPlayer?
    private var isEditing = false

    func show(_ url: URL) {
        if window == nil { makeWindow() }
        guard confirmDiscardingChanges() else { return }
        self.url = url
        if Self.isVideo(url) || Self.isGIF(url) || isBusy(url) {
            showViewer()
        } else {
            edit()
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func edit(_ url: URL) {
        show(url)
        if Self.isVideo(url) { edit() }
    }

    private static func isVideo(_ url: URL) -> Bool {
        LibraryStore.videoExtensions.contains(url.pathExtension.lowercased())
    }

    private static func isGIF(_ url: URL) -> Bool { url.pathExtension.lowercased() == "gif" }

    private static func isUnplayableAV1(_ url: URL) -> Bool {
        guard !AV1Support.isPlayable, let item = LibraryStore.shared.items.first(where: { $0.url == url }) else { return false }
        return LibraryStore.shared.videoInfo[item.cacheKey]?.codec == "AV1"
    }

    private static func unplayableNotice() -> NSView {
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: 34, weight: .light))!)
        icon.contentTintColor = .systemOrange
        let title = NSTextField(labelWithString: "This Mac can't play AV1 video")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        let text = NSTextField(wrappingLabelWithString: "The file is fine. It plays on Macs with M3 or later, or in an app such as VLC or IINA. "
            + "To keep new recordings playable here, set Settings → Optimize → Videos to HEVC or Off.")
        text.alignment = .center
        text.textColor = .secondaryLabelColor
        text.preferredMaxLayoutWidth = 440
        let stack = NSStackView(views: [icon, title, text])
        stack.orientation = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.identifier = NSUserInterfaceItemIdentifier("ssnap-media-unplayable")
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            text.widthAnchor.constraint(lessThanOrEqualToConstant: 440),
        ])
        return container
    }

    /// Background compression keeps away from a file while it is open in an editor.
    func isEditing(_ url: URL) -> Bool { isEditing && self.url == url }

    private func isBusy(_ url: URL) -> Bool {
        GIFExporter.shared.progress[url] != nil || ScreenRecorder.current?.url == url
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        confirmDiscardingChanges()
    }

    /// Asks before unsaved annotations on a screenshot are thrown away.
    private func confirmDiscardingChanges() -> Bool {
        guard let editor = window?.contentView as? ImageEditorView, editor.overlay.hasChanges else { return true }
        return ImageEditorView.confirmDiscard()
    }

    /// Swaps the window's content; a screenshot editor going away hands its file to background re-encoding.
    private func setContent(_ view: NSView?) {
        (window?.contentView as? ImageEditorView)?.release()
        window?.contentView = view
    }

    private func makeWindow() {
        let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 760),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.identifier = NSUserInterfaceItemIdentifier("ssnap-media-window")
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = NSColor(white: 0.08, alpha: 1)
        w.minSize = CGSize(width: 900, height: 520)
        w.isReleasedWhenClosed = false
        w.delegate = self
        w.setFrameAutosaveName("SSnapMediaWindow")
        if !w.setFrameUsingName("SSnapMediaWindow") { w.center() }
        window = w
    }

    func windowWillClose(_ notification: Notification) {
        player?.pause()
        player = nil
        isEditing = false
        setContent(nil)
    }

    // MARK: - Viewer

    private var item: LibraryItem? {
        LibraryStore.shared.items.first { $0.url == url }
    }

    private func showViewer() {
        guard let url, let window else { return }
        player?.pause()
        player = nil
        isEditing = false
        window.title = url.deletingPathExtension().lastPathComponent

        let isVideo = Self.isVideo(url)
        let isUnplayable = isVideo && Self.isUnplayableAV1(url)
        let media: NSView
        if isUnplayable {
            media = Self.unplayableNotice()
        } else if isVideo {
            let playerView = AVPlayerView()
            playerView.identifier = NSUserInterfaceItemIdentifier("ssnap-media-player")
            playerView.controlsStyle = .inline
            let player = AVPlayer(url: url)
            playerView.player = player
            self.player = player
            media = playerView
        } else {
            let imageView = NSImageView()
            imageView.identifier = NSUserInterfaceItemIdentifier("ssnap-media-image")
            imageView.image = NSImage(contentsOf: url)
            imageView.imageScaling = .scaleProportionallyDown
            imageView.animates = true
            media = imageView
        }

        let items = LibraryStore.shared.visibleItems
        let index = items.firstIndex { $0.url == url }
        let previous = button("chevron.left", "Newer capture (←)", "ssnap-media-previous") { [weak self] in self?.step(-1) }
        let next = button("chevron.right", "Older capture (→)", "ssnap-media-next") { [weak self] in self?.step(1) }
        previous.isEnabled = (index ?? 0) > 0
        next.isEnabled = index.map { $0 < items.count - 1 } ?? false

        let edit = NSButton(title: "Edit", target: nil, action: nil)
        edit.identifier = NSUserInterfaceItemIdentifier("ssnap-media-edit")
        edit.bezelStyle = .push
        edit.bezelColor = .ssnapAccent
        edit.keyEquivalent = "e"
        edit.keyEquivalentModifierMask = []
        edit.toolTip = "Edit (E)"
        edit.onClick { [weak self] in self?.edit() }

        let gif = button("photo.stack", "Save as GIF", "ssnap-media-gif") { GIFExporter.shared.export(url) }
        gif.isHidden = !isVideo || isUnplayable
        // The editor would flatten a GIF to one frame.
        edit.isHidden = Self.isGIF(url) || isUnplayable

        let bar = NSStackView(views: [
            previous, next, NSView(),
            button("doc.on.doc", "Copy", "ssnap-media-copy") { [weak self] in
                if let item = self?.item { LibraryStore.shared.copy(item) }
            },
            gif,
            button("folder", "Show in Finder", "ssnap-media-reveal") { NSWorkspace.shared.activateFileViewerSelecting([url]) },
            button("trash", "Move to Trash", "ssnap-media-delete") { [weak self] in self?.deleteCurrent() },
            edit,
        ])
        bar.setHuggingPriority(.defaultLow, for: .horizontal)
        let root = MediaRootView(bar: bar, content: media)
        root.onArrow = { [weak self] in self?.step($0) }
        setContent(root)
        window.makeFirstResponder(root)
    }

    private func step(_ offset: Int) {
        let items = LibraryStore.shared.visibleItems
        guard !isEditing, let index = items.firstIndex(where: { $0.url == url }),
              items.indices.contains(index + offset) else { return }
        show(items[index + offset].url)
    }

    private func deleteCurrent() {
        guard let item else { return }
        let items = LibraryStore.shared.visibleItems
        let index = items.firstIndex(of: item) ?? 0
        let neighbour = items.indices.contains(index + 1) ? items[index + 1] : (index > 0 ? items[index - 1] : nil)
        LibraryStore.shared.delete(item)
        if let neighbour { show(neighbour.url) } else { window?.close() }
    }

    // MARK: - Editing

    private func edit() {
        guard let url, let window, !isEditing, !Self.isGIF(url), !(Self.isVideo(url) && Self.isUnplayableAV1(url)) else { return }
        if isBusy(url) {
            let alert = NSAlert()
            alert.messageText = "This capture is still being written"
            alert.informativeText = "Wait until recording or GIF export finishes, then edit it."
            alert.beginSheetModal(for: window, completionHandler: nil)
            return
        }
        Transcoder.shared.interrupt(url)
        player?.pause()
        let editor: NSView?
        if Self.isVideo(url) {
            editor = VideoEditorView(url: url) { [weak self] _ in self?.showViewer() }
            resize(window, to: CGSize(width: 1100, height: 760))
        } else {
            let imageEditor = ImageEditorView(url: url) { [weak window] _ in window?.close() }
            if let imageEditor { resize(window, to: imageEditor.preferredSize) }
            editor = imageEditor
        }
        guard let editor else {
            NSAlert(error: CocoaError(.fileReadCorruptFile)).beginSheetModal(for: window, completionHandler: nil)
            return
        }
        player = nil
        isEditing = true
        window.title = url.deletingPathExtension().lastPathComponent
        setContent(editor)
        window.makeFirstResponder((editor as? ImageEditorView)?.overlay ?? editor)
    }

    /// Fits the window to its content, within the screen, and centers it if it moved off.
    private func resize(_ window: NSWindow, to size: CGSize) {
        let area = (window.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(max(size.width, window.minSize.width), area.width * 0.92)
        let height = min(max(size.height, window.minSize.height), area.height * 0.92)
        window.setContentSize(CGSize(width: width.rounded(), height: height.rounded()))
        if !area.contains(window.frame) || !window.isVisible { window.center() }
    }

    private func button(_ symbol: String, _ tip: String, _ id: String, action: @escaping () -> Void) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: nil, action: nil)
        b.identifier = NSUserInterfaceItemIdentifier(id)
        b.bezelStyle = .texturedRounded
        b.toolTip = tip
        b.onClick(action)
        return b
    }
}

/// A bar on top, the media below. Handles ← and → when nothing inside takes them.
private final class MediaRootView: NSView {
    var onArrow: ((Int) -> Void)?

    init(bar: NSStackView, content: NSView) {
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-media-viewer")
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        // The media takes all the space left, whatever size its image is.
        bar.setHuggingPriority(.required, for: .vertical)
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            content.setContentHuggingPriority(.init(1), for: axis)
            content.setContentCompressionResistancePriority(.init(1), for: axis)
        }
        [bar, content].forEach {
            $0.translatesAutoresizingMaskIntoConstraints = false
            addSubview($0)
        }
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: topAnchor),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: bar.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 123: onArrow?(-1)
        case 124: onArrow?(1)
        default: super.keyDown(with: event)
        }
    }
}

extension NSButton {
    private final class ClickHandler: NSObject {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run() { action() }
    }

    private static var handlerKey = 0

    /// Runs `action` on click; the button keeps the closure alive.
    func onClick(_ action: @escaping () -> Void) {
        let handler = ClickHandler(action)
        objc_setAssociatedObject(self, &Self.handlerKey, handler, .OBJC_ASSOCIATION_RETAIN)
        target = handler
        self.action = #selector(ClickHandler.run)
    }
}

// MARK: - Image editor

/// Re-opens a screenshot for editing: from its editable project when there is one, else from the file itself.
/// Saving replaces the file and keeps the original pixels and annotations in Projects/.
final class ImageEditorView: NSView, OverlayHost {
    let overlay: OverlayView
    private let url: URL
    private let project: ProjectFile?
    private let canvasSize: CGSize
    private let onClose: (Bool) -> Void

    init?(url: URL, onClose: @escaping (Bool) -> Void) {
        let projectURL = Self.projectURL(for: url)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let project = (try? Data(contentsOf: projectURL)).flatMap { try? decoder.decode(ProjectFile.self, from: $0) }
            .flatMap { $0.image == url.lastPathComponent ? $0 : nil }
        let root = url.deletingLastPathComponent()

        let image: CGImage
        let crop: CGRect?
        if let project, let source = Self.loadImage(root.appendingPathComponent(project.source)) {
            image = source.image
            canvasSize = project.canvasSize
            crop = project.crop
            self.project = project
        } else {
            guard let file = Self.loadImage(url) else { return nil }
            image = file.image
            canvasSize = CGSize(width: CGFloat(image.width) / file.scale, height: CGFloat(image.height) / file.scale)
            crop = nil
            self.project = nil
        }
        self.url = url
        self.onClose = onClose
        overlay = OverlayView(frame: CGRect(origin: .zero, size: canvasSize), image: image, windowRects: [],
                              host: nil, embedded: true)
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("ssnap-image-editor")
        overlay.host = self
        addSubview(overlay)
        addSubview(overlay.toolbar)
        overlay.startEditing(crop ?? CGRect(origin: .zero, size: canvasSize), annotations: project?.annotations ?? [])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Room for the toolbar and the whole canvas at its actual size.
    var preferredSize: CGSize {
        let bar = overlay.toolbar.fittingSize
        return CGSize(width: max(bar.width + 40, canvasSize.width + 32), height: canvasSize.height + bar.height + 36)
    }

    override func layout() {
        super.layout()
        let toolbar = overlay.toolbar
        let barSize = toolbar.fittingSize
        toolbar.frame = CGRect(x: ((bounds.width - barSize.width) / 2).rounded(), y: bounds.height - barSize.height - 10,
                               width: barSize.width, height: barSize.height)
        let area = CGRect(x: 16, y: 16, width: bounds.width - 32, height: bounds.height - barSize.height - 36)
        overlay.fit(canvasSize, in: area)
    }

    nonisolated static func projectURL(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("Projects/\(url.deletingPathExtension().lastPathComponent).json")
    }

    private static func loadImage(_ url: URL) -> (image: CGImage, scale: CGFloat)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = props?[kCGImagePropertyDPIWidth] as? CGFloat ?? 72
        return (image, max(1, dpi / 72))
    }

    // MARK: OverlayHost

    func finish(_ overlay: OverlayView, save: Bool, copy: Bool) {
        // Nothing drawn: the file on disk is already right, so only copy it.
        if !overlay.hasChanges {
            if copy { LibraryStore.shared.copy(LibraryItem(url: url, date: Date(), size: 0, isVideo: false)) }
            if copy, AppSettings.shared.showConfirmation { Toast.show("Copied to clipboard", on: window?.screen?.visibleFrame) }
            onClose(false)
            return
        }
        let state = overlay.state
        guard let rendered = Exporter.render(base: overlay.screenImage, context: overlay.renderContext, scale: overlay.scale,
                                             selection: state.selection, annotations: state.annotations) else { return }
        let settings = AppSettings.shared
        let downscale = settings.retinaScaling == .downscale && overlay.scale > 1
        let output = downscale ? Exporter.downscaled(rendered, by: overlay.scale) : rendered
        let outputScale = downscale ? 1 : overlay.scale
        let screen = window?.screen?.visibleFrame

        if copy, let png = Exporter.encode(output, as: .png, scale: outputScale) {
            Exporter.copyToClipboard(png: png, image: output)
        }
        if save {
            do {
                try write(output, scale: outputScale, state: state)
            } catch {
                Toast.show("Save failed: \(error.localizedDescription)", on: screen)
                return
            }
        }
        if settings.showConfirmation {
            Toast.show(save && copy ? "Copied & saved" : save ? "Saved" : "Copied to clipboard", on: screen)
        }
        onClose(save)
    }

    func cancel() {
        guard !overlay.hasChanges || Self.confirmDiscard() else { return }
        onClose(false)
    }

    static func confirmDiscard() -> Bool {
        let alert = NSAlert()
        alert.messageText = "Discard your changes to this screenshot?"
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Keep Editing")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private var isReleased = false

    /// The editor is done with the file: background re-encoding may now replace it. Safe to call more than once.
    func release() {
        guard !isReleased else { return }
        isReleased = true
        Transcoder.shared.enqueue(url)
    }

    private func write(_ image: CGImage, scale: CGFloat, state: EditorState) throws {
        let settings = AppSettings.shared
        let format = ImageFormat(fileExtension: url.pathExtension) ?? .png
        let isCompressed = format == settings.imageReencode.format || (format == .avif && settings.imageReencode == .automatic)
        let quality = format.isLossy ? (isCompressed ? settings.imageReencodeQuality : settings.quality) : nil
        // A quick WebP for now: the background compression makes it smaller later.
        let data = url.pathExtension.lowercased() == WebP.fileExtension
            ? WebP.lossless(image, scale: scale, effort: 2)
            : Exporter.encode(image, as: format.utType, scale: scale, quality: quality)
        guard let data else {
            throw CocoaError(.fileWriteUnknown)
        }
        try data.write(to: url, options: .atomic)

        if project != nil || settings.saveProject {
            let name = url.deletingPathExtension().lastPathComponent
            let root = url.deletingLastPathComponent()
            let updated = ProjectFile(createdAt: project?.createdAt ?? Date(), image: url.lastPathComponent,
                                      source: project?.source ?? "Projects/\(name)-source.png", scale: overlay.scale,
                                      canvasSize: canvasSize, crop: state.selection, annotations: state.annotations)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
            if project == nil, let png = Exporter.encode(overlay.screenImage, as: .png, scale: overlay.scale) {
                try png.write(to: root.appendingPathComponent(updated.source))
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(updated).write(to: Self.projectURL(for: url))
        }
        NotificationCenter.default.post(name: .libraryChanged, object: nil)
    }
}

extension ImageFormat {
    init?(fileExtension ext: String) {
        let ext = ext.lowercased()
        guard let format = Self.allCases.first(where: { $0.fileExtension == ext || $0.rawValue == ext }) else { return nil }
        self = format
    }
}
