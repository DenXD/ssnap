import AppKit
import Combine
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
            .combineLatest(settings.$isRecordingShortcut)
            .sink { [weak self] shortcuts, isRecording in
                self?.registerHotKeys(Shortcuts(area: shortcuts.0, screen: shortcuts.1, recordArea: shortcuts.2,
                                                recordScreen: shortcuts.3), paused: isRecording)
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
    }

    func applicationWillTerminate(_ notification: Notification) {
        Transcoder.shared.stop()
    }

    // Left click: recent captures. Right click: the classic menu. While recording, any click stops it.
    @objc private func statusItemClicked() {
        if let recorder = ScreenRecorder.current {
            recorder.stop()
        } else if NSApp.currentEvent?.type == .rightMouseUp {
            popover.performClose(nil)
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else if popover.isShown {
            popover.performClose(nil)
        } else if let button = statusItem.button {
            LibraryStore.shared.reload()
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    func popoverWillClose(_ notification: Notification) {
        QuickPreview.shared.close()
        LibraryStore.shared.clearHover()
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
        var area, screen, recordArea, recordScreen: Shortcut?
    }

    // Hotkeys are paused while a shortcut is being recorded, so the current combo can be typed.
    private func registerHotKeys(_ shortcuts: Shortcuts, paused: Bool) {
        hotKeys.removeAll()
        statusMenu = makeStatusMenu(shortcuts)
        updateStatusItem()
        guard !paused else { return }

        let actions: [(Shortcut?, () -> Void)] = [
            (shortcuts.area, { CaptureSession.start(fullScreen: false) }),
            (shortcuts.screen, { CaptureSession.start(fullScreen: true) }),
            (shortcuts.recordArea, { [weak self] in self?.toggleRecording(fullScreen: false) }),
            (shortcuts.recordScreen, { [weak self] in self?.toggleRecording(fullScreen: true) }),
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
            CaptureSession.start(fullScreen: fullScreen, video: true)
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
            button.toolTip = nil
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
        menu.addItem(.separator())
        menu.addItem(menuItem("Record Area", #selector(recordArea), shortcut: shortcuts.recordArea))
        menu.addItem(menuItem("Record Full Screen", #selector(recordScreen), shortcut: shortcuts.recordScreen))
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

    @objc private func captureArea() { CaptureSession.start(fullScreen: false) }
    @objc private func captureScreen() { CaptureSession.start(fullScreen: true) }
    @objc private func recordArea() { CaptureSession.start(fullScreen: false, video: true) }
    @objc private func recordScreen() { CaptureSession.start(fullScreen: true, video: true) }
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
