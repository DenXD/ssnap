import AppKit
import ServiceManagement
import SwiftUI

final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            w.title = "SSnap Settings"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.identifier = NSUserInterfaceItemIdentifier("ssnap-settings")
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

final class LoginItemModel: ObservableObject {
    @Published var isEnabled = SMAppService.mainApp.status == .enabled
    @Published var error: String?

    func set(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        isEnabled = SMAppService.mainApp.status == .enabled
    }
}

struct SettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var loginItem = LoginItemModel()

    var body: some View {
        Form {
            Section {
                LabeledContent("Capture area") { ShortcutRecorder(shortcut: $settings.captureAreaShortcut) }
                LabeledContent("Capture full screen") { ShortcutRecorder(shortcut: $settings.captureScreenShortcut) }
                if let warning = shortcutWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            } header: {
                Text("Shortcuts")
            } footer: {
                Text("⇧⌘3, ⇧⌘4 and ⇧⌘5 belong to macOS screenshots. To use them here, turn them off in System Settings → Keyboard → Keyboard Shortcuts → Screenshots.")
            }

            Section {
                LabeledContent("Folder") {
                    HStack {
                        Text(abbreviatedPath(settings.saveDirectory))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                        Button {
                            try? FileManager.default.createDirectory(at: settings.saveDirectory, withIntermediateDirectories: true)
                            NSWorkspace.shared.open(settings.saveDirectory)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .help("Show in Finder")
                    }
                }
                TextField("File name prefix", text: $settings.fileNamePrefix)
                Picker("Format", selection: $settings.imageFormat) {
                    ForEach(ImageFormat.available) { Text($0.title).tag($0) }
                }
                if settings.imageFormat.isLossy {
                    LabeledContent("Quality") {
                        HStack {
                            Slider(value: $settings.quality, in: 0.5...1)
                            Text("\(Int((settings.quality * 100).rounded()))%")
                                .monospacedDigit()
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                Picker("Retina captures", selection: $settings.retinaScaling) {
                    ForEach(RetinaScaling.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Keep editable project and original screenshot", isOn: $settings.saveProject)
            } header: {
                Text("Saving")
            } footer: {
                Text("Example: \(settings.fileNameExample). The clipboard always gets a PNG so it pastes everywhere. AVIF and HEIC files are much smaller than PNG.")
            }

            Section("After capture") {
                Picker("Done button", selection: $settings.doneAction) {
                    ForEach(DoneAction.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Play sound", isOn: $settings.playSound)
                Toggle("Show confirmation", isOn: $settings.showConfirmation)
                Toggle("Include mouse pointer", isOn: $settings.showsCursor)
            }

            Section("General") {
                Toggle("Launch at login", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.set($0) }))
                if let error = loginItem.error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                HStack {
                    Spacer()
                    Button("Restore Defaults") { settings.resetToDefaults() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 780)
    }

    private var shortcutWarning: String? {
        if let area = settings.captureAreaShortcut, area == settings.captureScreenShortcut {
            return "Both actions use the same shortcut."
        }
        if let taken = settings.unavailableShortcuts.first {
            return "\(taken.displayString) is already used by another app."
        }
        return nil
    }

    private func abbreviatedPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.directoryURL = settings.saveDirectory
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectory = url
        }
    }
}
