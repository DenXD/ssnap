import AppKit

/// One capture: freezes every screen, shows an overlay per screen, and lets the user
/// select and annotate in place on one of them.
final class CaptureSession {
    private(set) static var current: CaptureSession?

    private var windows: [OverlayWindow] = []
    /// The selection starts a screen recording instead of the annotation editor.
    let recordsVideo: Bool

    private init(recordsVideo: Bool) {
        self.recordsVideo = recordsVideo
    }

    static func start(fullScreen: Bool, video: Bool = false) {
        guard current == nil, ScreenRecorder.current == nil || !video, ScreenCapturer.ensurePermission() else { return }
        let session = CaptureSession(recordsVideo: video)
        current = session
        Task { @MainActor in await session.begin(fullScreen: fullScreen) }
    }

    @MainActor
    private func begin(fullScreen: Bool) async {
        let windowRects = ScreenCapturer.windowRects()
        let shots: [ScreenShot]
        do {
            shots = try await ScreenCapturer.captureAllScreens()
        } catch {
            close()
            NSApp.activate(ignoringOtherApps: true)
            NSAlert(error: error).runModal()
            return
        }

        windows = shots.map { OverlayWindow(shot: $0, windowRects: windowRects, session: self) }
        windows.forEach { $0.orderFrontRegardless() }

        let mouse = NSEvent.mouseLocation
        guard let active = windows.first(where: { $0.targetScreen.frame.contains(mouse) }) ?? windows.first else {
            close()
            return
        }
        active.makeKeyAndOrderFront(nil)
        active.makeFirstResponder(active.overlay)
        windows.forEach { $0.overlay.updateHover() }
        if fullScreen {
            active.overlay.choose(active.overlay.bounds)
        }
    }

    func editingStarted(on overlay: OverlayView) {
        for window in windows where window.overlay !== overlay {
            window.orderOut(nil)
        }
        windows.removeAll { $0.overlay !== overlay }
    }

    func cancel() {
        close()
    }

    func record(_ rect: CGRect, options: RecordingOptions, on overlay: OverlayView) {
        let screen = (overlay.window as? OverlayWindow)?.targetScreen
        close()
        guard let screen else { return }
        ScreenRecorder.start(screen: screen, rect: rect == overlay.bounds ? nil : rect, options: options)
    }

    func finish(_ overlay: OverlayView, save: Bool, copy: Bool) {
        let state = overlay.state
        let screen = (overlay.window as? OverlayWindow)?.targetScreen
        let image = Exporter.render(base: overlay.screenImage, pixelated: overlay.pixelatedIfNeeded, canvas: overlay.bounds,
                                    scale: overlay.scale, selection: state.selection, annotations: state.annotations)
        close()
        guard let image else { return }
        Exporter.deliver(image: image, source: overlay.screenImage, scale: overlay.scale, canvasSize: overlay.bounds.size,
                         state: state, save: save, copy: copy, screen: screen)
    }

    private func close() {
        windows.forEach { $0.orderOut(nil) }
        windows.removeAll()
        CaptureSession.current = nil
    }
}

final class OverlayWindow: NSPanel {
    let overlay: OverlayView
    let targetScreen: NSScreen

    init(shot: ScreenShot, windowRects: [CGRect], session: CaptureSession) {
        let frame = shot.screen.frame
        let bounds = CGRect(origin: .zero, size: frame.size)
        let localRects = windowRects
            .map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY).intersection(bounds) }
            .filter { !$0.isEmpty }
        targetScreen = shot.screen
        overlay = OverlayView(frame: bounds, image: shot.image, windowRects: localRects, session: session)

        // Non-activating so the previously active app keeps focus and ⌘V works right after.
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .screenSaver
        isFloatingPanel = true
        isOpaque = true
        hasShadow = false
        backgroundColor = .black
        animationBehavior = .none
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = overlay
        setFrame(frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
