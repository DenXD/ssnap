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
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Form {
            Section {
                LabeledContent("Capture area") { ShortcutRecorder(shortcut: $settings.captureAreaShortcut) }
                LabeledContent("Capture full screen") { ShortcutRecorder(shortcut: $settings.captureScreenShortcut) }
                LabeledContent("Record area") { ShortcutRecorder(shortcut: $settings.recordAreaShortcut) }
                LabeledContent("Record full screen") { ShortcutRecorder(shortcut: $settings.recordScreenShortcut) }
                if let warning = shortcutWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            } header: {
                Text("Shortcuts")
            } footer: {
                Text("⇧⌘3, ⇧⌘4 and ⇧⌘5 belong to macOS screenshots. To use them here, turn them off in System Settings → Keyboard → Keyboard Shortcuts → Screenshots. A record shortcut pressed again stops the recording.")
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
                    ForEach(ImageFormat.available) { Text($0.pickerTitle).tag($0) }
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

            Section {
                Picker("Codec", selection: $settings.videoCodec) {
                    ForEach(VideoCodec.allCases) { Text($0.title).tag($0) }
                }
                if settings.videoCodec.supportsQuality {
                    LabeledContent("Quality") {
                        HStack {
                            Slider(value: $settings.videoQuality, in: 0.4...1)
                            Text("\(Int((settings.videoQuality * 100).rounded()))%")
                                .monospacedDigit()
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                Picker("Frame rate", selection: $settings.videoFrameRate) {
                    ForEach(RecordingOptions.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                Picker("Resolution", selection: $settings.videoResolution) {
                    ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
                }
            } header: {
                Text("Screen recording")
            } footer: {
                Text("Defaults for new recordings; the bar shown before recording can change them for one recording. HEVC files are about 30% smaller than H.264 at the same quality; H.264 plays everywhere. 65% keeps text sharp. \"As on screen\" keeps text exactly as readable as you see it, with 4× fewer pixels than Retina.")
            }

            Section {
                Picker("Videos", selection: $settings.videoReencode) {
                    ForEach(VideoReencode.allCases) { Text($0.title).tag($0) }
                }
                if settings.videoReencode != .off {
                    LabeledContent("Video quality") {
                        HStack {
                            Slider(value: $settings.videoReencodeQuality, in: 0.4...1)
                            Text("\(Int((settings.videoReencodeQuality * 100).rounded()))%")
                                .monospacedDigit()
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
                if settings.videoReencode == .av1 {
                    Picker("AV1 speed", selection: $settings.videoReencodeSpeed) {
                        ForEach(EncodeSpeed.allCases) { Text($0.title).tag($0) }
                    }
                }
                Picker("Screenshots", selection: $settings.imageReencode) {
                    ForEach(ImageReencode.allCases.filter { $0.format.map(ImageFormat.available.contains) ?? true }) {
                        Text($0.title).tag($0)
                    }
                }
                if settings.imageReencode != .off {
                    LabeledContent("Image quality") {
                        HStack {
                            Slider(value: $settings.imageReencodeQuality, in: 0.5...1)
                            Text("\(Int((settings.imageReencodeQuality * 100).rounded()))%")
                                .monospacedDigit()
                                .frame(width: 40, alignment: .trailing)
                        }
                    }
                }
            } header: {
                Text("Background re-encoding")
            } footer: {
                Text("After saving, files are re-encoded in the background (progress shows in the menu bar list) and replaced only if the result is smaller. AV1 is about 2–3× smaller than hardware HEVC, but on M1/M2 Macs QuickTime and Safari can't play it.")
            }

            Section("After capture") {
                Picker("Captures", selection: $settings.doneAction) {
                    ForEach(DoneAction.allCases) { Text($0.title).tag($0) }
                }
                Picker("Then", selection: $settings.afterCapture) {
                    ForEach(AfterCapture.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Play sound", isOn: $settings.playSound)
                Toggle("Show confirmation", isOn: $settings.showConfirmation)
                Toggle("Include mouse pointer", isOn: $settings.showsCursor)
            }

            Section {
                Toggle("Check for updates automatically", isOn: $settings.checkForUpdates)
                LabeledContent("Version \(Updater.currentVersion)") { UpdateStatus(updater: updater) }
            } header: {
                Text("Updates")
            } footer: {
                Text("SSnap checks GitHub once a day. Updates are installed only after you click Install, and only if they are signed with the same certificate as this copy.")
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
        let shortcuts = [settings.captureAreaShortcut, settings.captureScreenShortcut,
                         settings.recordAreaShortcut, settings.recordScreenShortcut].compactMap { $0 }
        if shortcuts.enumerated().contains(where: { i, s in shortcuts[(i + 1)...].contains(s) }) {
            return "Two actions use the same shortcut."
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

private struct UpdateStatus: View {
    @ObservedObject var updater: Updater

    var body: some View {
        HStack(spacing: 8) {
            switch updater.state {
            case .idle:
                checkButton
            case .checking, .downloading, .installing:
                ProgressView().controlSize(.small)
                Text(progressTitle).foregroundStyle(.secondary)
            case .upToDate:
                Text("Up to date").foregroundStyle(.secondary)
                checkButton
            case .available:
                if let release = updater.release {
                    Link("Version \(release.version) is available", destination: release.page)
                }
                installButton
            case .failed(let message):
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
                if updater.release != nil { installButton } else { checkButton }
            }
        }
    }

    private var progressTitle: String {
        switch updater.state {
        case .downloading: "Downloading…"
        case .installing: "Installing…"
        default: "Checking…"
        }
    }

    private var checkButton: some View {
        Button("Check Now") { updater.check(userInitiated: true) }
            .accessibilityIdentifier("ssnap-settings-check-updates")
    }

    private var installButton: some View {
        Button("Install and Relaunch") { updater.install() }
            .accessibilityIdentifier("ssnap-settings-install-update")
    }
}
