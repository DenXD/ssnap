import AppKit
import SwiftUI

/// Shown once on a new Mac: the permission SSnap can't work without, the shortcut and launch at login.
final class WelcomeWindowController {
    static let shared = WelcomeWindowController()
    private var window: NSWindow?

    /// People who already gave the permission have nothing to set up.
    func showIfNeeded() {
        guard !AppSettings.shared.didOnboard else { return }
        if CGPreflightScreenCaptureAccess() { AppSettings.shared.didOnboard = true } else { show() }
    }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: WelcomeView { [weak self] in self?.close() })
            host.sizingOptions = .preferredContentSize
            let w = NSWindow(contentViewController: host)
            w.title = "Welcome to SSnap"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.identifier = NSUserInterfaceItemIdentifier("ssnap-welcome")
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func close() {
        AppSettings.shared.didOnboard = true
        window?.close()
        window = nil
    }
}

private final class WelcomeModel: ObservableObject {
    @Published var hasAccess = CGPreflightScreenCaptureAccess()
    @Published var didAsk = false
    private var timer: Timer?

    func watch() {
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let hasAccess = CGPreflightScreenCaptureAccess()
            if hasAccess != self.hasAccess { self.hasAccess = hasAccess }
        }
    }

    func stopWatching() { timer?.invalidate() }

    /// macOS asks only the first time; after that the switch is in System Settings.
    func ask() {
        if !ScreenCapturer.requestPermissionOnce() {
            NSWorkspace.shared.open(ScreenCapturer.permissionSettings)
        }
        didAsk = true
    }
}

private struct WelcomeView: View {
    let done: () -> Void
    @StateObject private var model = WelcomeModel()
    @StateObject private var loginItem = LoginItemModel()
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 60, height: 60)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Welcome to SSnap").font(.title2.weight(.semibold))
                    Text("Screenshots and screen recordings, from the menu bar.").foregroundStyle(.secondary)
                }
            }
            step("record.circle", "Allow screen recording",
                 "macOS asks for this before any app can take screenshots. Everything stays on this Mac.") {
                if model.hasAccess {
                    Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    HStack {
                        Button("Allow…") { model.ask() }
                            .accessibilityIdentifier("ssnap-welcome-allow")
                        if model.didAsk {
                            // The permission counts only for a newly started app.
                            Button("Relaunch SSnap") { Updater.relaunch() }
                                .accessibilityIdentifier("ssnap-welcome-relaunch")
                        }
                    }
                }
            }
            step("keyboard", "Capture with a shortcut", "Drag over an area, or click a window. More shortcuts are in Settings.") {
                ShortcutRecorder(shortcut: $settings.captureAreaShortcut, alignment: .leading)
            }
            step("menubar.rectangle", "Find it in the menu bar", "Click the camera icon for recent captures and recording. Double-click or ⌥-click it to record the screen with all sound.") {
                Toggle("Launch at login", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.set($0) }))
            }
            HStack {
                Spacer()
                Button(model.hasAccess ? "Start Using SSnap" : "Later", action: done)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("ssnap-welcome-done")
            }
        }
        .padding(26)
        .frame(width: 480)
        .tint(settings.accent.color)
        .onAppear { model.watch() }
        .onDisappear { model.stopWatching() }
    }

    private func step(_ symbol: String, _ title: String, _ text: String, @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(.tint).frame(width: 30)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                control()
            }
        }
    }
}
