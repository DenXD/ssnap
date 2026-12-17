import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var hotKeys: [HotKey] = []
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.mainMenu = makeMainMenu()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "SSnap")

        let settings = AppSettings.shared
        settings.$captureAreaShortcut
            .combineLatest(settings.$captureScreenShortcut, settings.$isRecordingShortcut)
            .sink { [weak self] area, screen, isRecording in
                self?.registerHotKeys(area: area, screen: screen, paused: isRecording)
            }
            .store(in: &cancellables)
    }

    // Hotkeys are paused while a shortcut is being recorded, so the current combo can be typed.
    private func registerHotKeys(area: Shortcut?, screen: Shortcut?, paused: Bool) {
        hotKeys.removeAll()
        statusItem.menu = makeStatusMenu(area: area, screen: screen)
        guard !paused else { return }

        var unavailable: [Shortcut] = []
        for (shortcut, fullScreen) in [(area, false), (screen, true)] {
            guard let shortcut else { continue }
            let hotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers) {
                CaptureSession.start(fullScreen: fullScreen)
            }
            if hotKey.isRegistered { hotKeys.append(hotKey) } else { unavailable.append(shortcut) }
        }
        AppSettings.shared.unavailableShortcuts = unavailable
    }

    private func makeStatusMenu(area: Shortcut?, screen: Shortcut?) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(menuItem("Capture Area", #selector(captureArea), shortcut: area))
        menu.addItem(menuItem("Capture Full Screen", #selector(captureScreen), shortcut: screen))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Open Captures Folder", action: #selector(openFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(.separator())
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
    @objc private func openSettings() { SettingsWindowController.shared.show() }
    @objc private func openFolder() {
        let url = AppSettings.shared.saveDirectory
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }
}
