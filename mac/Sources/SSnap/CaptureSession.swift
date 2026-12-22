import AppKit

/// One capture: freezes every screen, shows an overlay per screen, and lets the user
/// select and annotate in place on one of them.
final class CaptureSession: OverlayHost {
    private(set) static var current: CaptureSession?

    private var windows: [OverlayWindow] = []
    /// The selection starts a screen recording instead of the annotation editor.
    let recordsVideo: Bool

    private init(recordsVideo: Bool) {
        self.recordsVideo = recordsVideo
    }

    enum Target {
        /// The user picks an area or window.
        case selection
        case fullScreen
        /// The area picked last time, without asking.
        case lastArea
    }

    /// Screenshots wait for the delay in Settings first, with a countdown. Starting again while it runs cancels it.
    static func start(_ target: Target, video: Bool = false) {
        if Countdown.current != nil { return Countdown.cancel() }
        guard current == nil, ScreenRecorder.current == nil || !video, ScreenCapturer.ensurePermission() else { return }
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
        Countdown.run(seconds: video ? 0 : AppSettings.shared.captureDelay.rawValue, over: screen?.frame ?? .zero) {
            guard current == nil else { return }
            let session = CaptureSession(recordsVideo: video)
            current = session
            Task { @MainActor in await session.begin(target) }
        }
    }

    @MainActor
    private func begin(_ target: Target) async {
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

        if target == .lastArea, hasLastArea { return chooseLastArea() }

        let mouse = NSEvent.mouseLocation
        guard let active = windows.first(where: { $0.targetScreen.frame.contains(mouse) }) ?? windows.first else {
            close()
            return
        }
        active.makeKeyAndOrderFront(nil)
        active.makeFirstResponder(active.overlay)
        windows.forEach { $0.overlay.updateHover() }
        if target == .fullScreen {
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

    private var lastAreaWindow: OverlayWindow? { windows.first { $0.overlay.lastArea != nil } }
    var hasLastArea: Bool { lastAreaWindow != nil }

    func chooseLastArea() {
        guard let window = lastAreaWindow, let area = window.overlay.lastArea else { return }
        window.makeKeyAndOrderFront(nil)
        window.overlay.choose(area)
    }

    func record(_ rect: CGRect, options: RecordingOptions, on overlay: OverlayView) {
        let screen = (overlay.window as? OverlayWindow)?.targetScreen
        close()
        guard let screen else { return }
        let rect = rect == overlay.bounds ? nil : rect
        Task { @MainActor in await ScreenRecorder.prepare(screen: screen, rect: rect, options: options) }
    }

    func finish(_ overlay: OverlayView, save: Bool, copy: Bool) {
        let state = overlay.state
        let screen = (overlay.window as? OverlayWindow)?.targetScreen
        let image = Exporter.render(base: overlay.screenImage, context: overlay.renderContext,
                                    scale: overlay.scale, selection: state.selection, annotations: state.annotations)
        close()
        guard let image else { return }
        Exporter.deliver(image: image, scale: overlay.scale, save: save, copy: copy, screen: screen)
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
        overlay = OverlayView(frame: bounds, image: shot.image, windowRects: localRects, host: session,
                              display: shot.screen.displayID)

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
