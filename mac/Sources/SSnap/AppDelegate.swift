import AppKit
import Combine
import os
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu?
    private lazy var popover: NSPopover = {
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.appearance = AppSettings.shared.theme.appearance
        popover.contentViewController = NSHostingController(rootView: LibraryView { [weak self] in self?.perform($0) })
        return popover
    }()
    private var hotKeys: [HotKey] = []
    private static let log = Logger(subsystem: "dev.ssnap.mac", category: "menubar")
    private var clicks = MenuBarClicks()
    private var appBeforePanel: NSRunningApplication?
    /// The panel that is about to open.
    private var openingPanel: DispatchWorkItem?
    /// Where the click that opened the panel was.
    private var panelClick = CGPoint.zero
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = makeMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "SSnap")
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        let settings = AppSettings.shared
        settings.$captureAreaShortcut
            .combineLatest(settings.$captureScreenShortcut, settings.$recordAreaShortcut, settings.$recordScreenShortcut)
            .combineLatest(settings.$captureLastShortcut, settings.$recordEverythingShortcut, settings.$isRecordingShortcut)
            .sink { [weak self] shortcuts, last, everything, isRecording in
                self?.registerHotKeys(Shortcuts(area: shortcuts.0, screen: shortcuts.1, last: last, recordArea: shortcuts.2,
                                                recordScreen: shortcuts.3, everything: everything), paused: isRecording)
            }
            .store(in: &cancellables)

        settings.$theme
            .sink { [weak self] theme in
                NSApp.appearance = theme.appearance
                self?.popover.appearance = theme.appearance
            }
            .store(in: &cancellables)

        QuickPreview.shared.anchorWindow = { [weak self] in
            guard let popover = self?.popover, popover.isShown else { return nil }
            return popover.contentViewController?.view.window
        }
        ScreenRecorder.onChange = { [weak self] in
            self?.updateStatusItem()
            LibraryStore.shared.reload()
        }
        LibraryStore.shared.willOpen = { [weak self] in self?.popover.performClose(nil) }
        LibraryStore.shared.reload()
        Transcoder.shared.start()
        Updater.shared.start()
        Cleaner.shared.start()
        WelcomeWindowController.shared.showIfNeeded()
        Task { @MainActor in
            guard let url = await RecordingRecovery.recover() else { return }
            LibraryStore.shared.reload()
            Transcoder.shared.enqueue(url)
            Toast.show("Saved the recording that was interrupted", on: nil, duration: 5)
        }
    }

    /// Quitting while recording saves the recording first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let recorder = ScreenRecorder.current else { return .terminateNow }
        Task { @MainActor in
            await recorder.stopAndWait()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        Transcoder.shared.stop()
    }

    // Left click: recent captures. Double-click or ⌥-click: record everything. Right click: the classic menu.
    // While recording, any click stops it.
    @objc private func statusItemClicked() {
        openingPanel?.cancel()
        if !isBusy, NSApp.currentEvent?.type == .rightMouseUp {
            popover.performClose(nil)
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        // macOS 27 passes the click on without the keys, so ask for what is held down now.
        let action = clicks.click(at: Date(), isBusy: isBusy, isPanelShown: popover.isShown,
                                  isOptionDown: NSEvent.modifierFlags.contains(.option))
        Self.log.notice("Click: \(String(describing: action), privacy: .public)")
        switch action {
        case .stop where Countdown.current != nil: Countdown.cancel()
        case .stop: ScreenRecorder.current?.stop()
        case .openPanel: openPanelSoon()
        case .closePanel: popover.performClose(nil)
        case .recordEverything: recordAfterPanel()
        case .nothing: break
        }
    }

    private var isBusy: Bool { Countdown.current != nil || ScreenRecorder.current != nil }

    /// Leaves time for the second click of a double-click: macOS 27 takes the open panel for a menu,
    /// so a click on the icon then only closes it and isn't sent to the button.
    private func openPanelSoon() {
        let work = DispatchWorkItem { [weak self] in self?.openPanel() }
        openingPanel = work
        panelClick = NSEvent.mouseLocation
        DispatchQueue.main.asyncAfter(deadline: .now() + MenuBarClicks.panelDelay, execute: work)
    }

    /// A slow second click comes when the panel is already open, and closes it.
    private func panelClosed() {
        let mouse = NSEvent.mouseLocation
        guard !isBusy, abs(mouse.x - panelClick.x) < 20, abs(mouse.y - panelClick.y) < 20,
              clicks.panelClosed(at: Date()) else { return }
        Self.log.notice("Second click closed the panel")
        DispatchQueue.main.async { [weak self] in self?.recordAfterPanel() }
    }

    private func recordAfterPanel() {
        recordEverything()
        // The panel took the keyboard from the app that is about to be recorded.
        appBeforePanel?.activate()
    }

    private func openPanel() {
        guard !isBusy, CaptureSession.current == nil, let button = statusItem.button else { return }
        LibraryStore.shared.reload()
        appBeforePanel = NSWorkspace.shared.frontmostApplication
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// The whole screen with the pointer on it, with system sound and microphone, without countdown.
    @objc private func recordEverything() {
        popover.performClose(nil)
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? .main else { return }
        ScreenRecorder.startEverything(on: screen)
    }

    func popoverWillClose(_ notification: Notification) {
        QuickPreview.shared.close()
        LibraryStore.shared.clearHover()
        panelClosed()
    }

    func popoverDidClose(_ notification: Notification) {
        appBeforePanel = nil
    }

    private func perform(_ action: LibraryAction) {
        popover.performClose(nil)
        // Let the popover fade out first so it doesn't end up in the capture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            switch action {
            case .captureArea: self?.captureArea()
            case .captureScreen: self?.captureScreen()
            case .recordArea: self?.recordArea()
            case .recordScreen: self?.recordScreen()
            case .openFolder: self?.openFolder()
            case .settings: self?.openSettings()
            }
        }
    }

    private struct Shortcuts {
        var area, screen, last, recordArea, recordScreen, everything: Shortcut?
    }

    // Hotkeys are paused while a shortcut is being recorded, so the current combo can be typed.
    private func registerHotKeys(_ shortcuts: Shortcuts, paused: Bool) {
        hotKeys.removeAll()
        statusMenu = makeStatusMenu(shortcuts)
        updateStatusItem()
        guard !paused else { return }

        let actions: [(Shortcut?, () -> Void)] = [
            (shortcuts.area, { CaptureSession.start(.selection) }),
            (shortcuts.screen, { CaptureSession.start(.fullScreen) }),
            (shortcuts.last, { CaptureSession.start(.lastArea) }),
            (shortcuts.recordArea, { [weak self] in self?.toggleRecording(fullScreen: false) }),
            (shortcuts.recordScreen, { [weak self] in self?.toggleRecording(fullScreen: true) }),
            (shortcuts.everything, { [weak self] in self?.toggleEverything() }),
        ]
        var unavailable: [Shortcut] = []
        for (shortcut, action) in actions {
            guard let shortcut else { continue }
            let hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers, handler: action)
            if hotKey.isRegistered { hotKeys.append(hotKey) } else { unavailable.append(shortcut) }
        }
        AppSettings.shared.unavailableShortcuts = unavailable
    }

    private func toggleRecording(fullScreen: Bool) {
        if let recorder = ScreenRecorder.current {
            recorder.stop()
        } else {
            CaptureSession.start(fullScreen ? .fullScreen : .selection, video: true)
        }
    }

    private func toggleEverything() {
        if let recorder = ScreenRecorder.current {
            recorder.stop()
        } else if Countdown.current != nil {
            Countdown.cancel()
        } else {
            recordAfterPanel()
        }
    }

    // While recording, the menu bar icon turns into a pulsing red stop button.
    private func updateStatusItem() {
        guard let button = statusItem.button else { return }
        if ScreenRecorder.current != nil {
            popover.performClose(nil)
            // The color is baked into the image: the macOS 27 menu bar ignores contentTintColor.
            let image = NSImage(systemSymbolName: "stop.circle.fill", accessibilityDescription: "Stop Recording")?
                .withSymbolConfiguration(.init(paletteColors: [.white, .systemRed]))
            image?.isTemplate = false
            button.image = image
            button.toolTip = "Stop Recording"
            if ScreenRecorder.current?.isPaused == true {
                button.layer?.removeAnimation(forKey: Self.pulseKey)
            } else {
                startPulse(on: button)
            }
        } else {
            button.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "SSnap")
            button.toolTip = "Double-click or ⌥-click to record the screen with all sound"
            button.layer?.removeAnimation(forKey: Self.pulseKey)
        }
    }

    private static let pulseKey = "ssnap-recording-pulse"

    private func startPulse(on button: NSStatusBarButton) {
        button.wantsLayer = true
        guard button.layer?.animation(forKey: Self.pulseKey) == nil else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.35
        pulse.duration = 0.8
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        pulse.isRemovedOnCompletion = false
        pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        button.layer?.add(pulse, forKey: Self.pulseKey)
    }

    private func makeStatusMenu(_ shortcuts: Shortcuts) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(menuItem("Capture Area", #selector(captureArea), shortcut: shortcuts.area))
        menu.addItem(menuItem("Capture Full Screen", #selector(captureScreen), shortcut: shortcuts.screen))
        menu.addItem(menuItem("Capture Last Area", #selector(captureLast), shortcut: shortcuts.last))
        menu.addItem(.separator())
        menu.addItem(menuItem("Record Area", #selector(recordArea), shortcut: shortcuts.recordArea))
        menu.addItem(menuItem("Record Full Screen", #selector(recordScreen), shortcut: shortcuts.recordScreen))
        let everything = menuItem("Record Screen and All Sound", #selector(recordEverything), shortcut: shortcuts.everything)
        everything.toolTip = "Starts right away. Double-clicking or ⌥-clicking the menu bar icon does the same."
        menu.addItem(everything)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Open Captures Folder", action: #selector(openFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(.separator())
        let version = NSMenuItem(title: "SSnap \(Updater.currentVersion)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)
        menu.addItem(NSMenuItem(title: "Quit SSnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
        return menu
    }

    private func menuItem(_ title: String, _ action: Selector, shortcut: Shortcut?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: shortcut?.menuKeyEquivalent ?? "")
        item.keyEquivalentModifierMask = shortcut?.flags ?? []
        return item
    }

    // Accessory apps have no visible menu bar, but the Edit menu still routes
    // copy/paste key equivalents into the in-place text fields.
    private func makeMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu()
        appItem.submenu?.addItem(withTitle: "Close Window", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu?.addItem(withTitle: "Quit SSnap", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(appItem)

        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }

    @objc private func captureArea() { CaptureSession.start(.selection) }
    @objc private func captureScreen() { CaptureSession.start(.fullScreen) }
    @objc private func captureLast() { CaptureSession.start(.lastArea) }
    @objc private func recordArea() { CaptureSession.start(.selection, video: true) }
    @objc private func recordScreen() { CaptureSession.start(.fullScreen, video: true) }
    @objc private func openSettings() { SettingsWindowController.shared.show() }
    @objc private func checkForUpdates() {
        Updater.shared.check(userInitiated: true)
        SettingsWindowController.shared.show()
    }
    @objc private func openFolder() {
        let url = AppSettings.shared.saveDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
}

/// What a click on the menu bar icon means.
struct MenuBarClicks {
    enum Action { case openPanel, closePanel, recordEverything, stop, nothing }
    private enum Row { case new, opening, closing, done }

    /// How long the panel waits for a second click.
    static let panelDelay = min(0.3, NSEvent.doubleClickInterval)

    private let interval: TimeInterval
    private var last = Date.distantPast
    private var row = Row.new

    init(interval: TimeInterval = NSEvent.doubleClickInterval) {
        self.interval = interval
    }

    /// `isBusy` while recording or counting down.
    mutating func click(at now: Date, isBusy: Bool, isPanelShown: Bool = false, isOptionDown: Bool = false) -> Action {
        if now.timeIntervalSince(last) >= interval { row = .new }
        last = now
        switch row {
        case .new where isBusy:
            row = .done
            return .stop
        case .new where isOptionDown:
            row = .done
            return .recordEverything
        case .new:
            row = isPanelShown ? .closing : .opening
            return isPanelShown ? .closePanel : .openPanel
        case .opening, .closing:
            row = .done
            return isBusy ? .nothing : .recordEverything
        // More clicks in a row neither stop what just started nor start what just stopped.
        case .done:
            return .nothing
        }
    }

    /// The panel closed while the pointer was on the icon. True if the second click of a double-click did it.
    mutating func panelClosed(at now: Date) -> Bool {
        guard row == .opening, now.timeIntervalSince(last) < interval else { return false }
        row = .done
        last = now
        return true
    }
}
