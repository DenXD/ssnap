import AppKit
import ServiceManagement
import SwiftUI

final class SettingsWindowController {
    static let shared = SettingsWindowController()
    private var window: NSWindow?

    func show() {
        if window == nil {
            let tabs = NSTabViewController()
            tabs.tabStyle = .toolbar
            for pane in SettingsPane.allCases {
                let host = NSHostingController(rootView: SettingsView(pane: pane))
                host.sizingOptions = .preferredContentSize
                host.title = pane.title
                let item = NSTabViewItem(viewController: host)
                item.label = pane.title
                item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: pane.title)
                tabs.addTabViewItem(item)
            }
            let w = NSWindow(contentViewController: tabs)
            w.styleMask = [.titled, .closable]
            w.toolbarStyle = .preference
            w.isReleasedWhenClosed = false
            w.identifier = NSUserInterfaceItemIdentifier("ssnap-settings")
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

enum SettingsPane: String, CaseIterable {
    case general, capture, recording, optimize, shortcuts, updates

    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .capture: "camera.viewfinder"
        case .recording: "record.circle"
        case .optimize: "arrow.down.right.and.arrow.up.left"
        case .shortcuts: "keyboard"
        case .updates: "arrow.down.circle"
        }
    }
}

final class LoginItemModel: ObservableObject {
    @Published private(set) var isEnabled = false
    /// macOS keeps the app from starting until it is allowed in System Settings.
    @Published private(set) var needsApproval = false
    @Published private(set) var error: String?
    private var observer: Any?

    init() {
        refresh()
        // Login items can also be changed in System Settings.
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.refresh()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func refresh() {
        let status = SMAppService.mainApp.status
        isEnabled = status == .enabled || status == .requiresApproval
        needsApproval = status == .requiresApproval
    }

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
        refresh()
        // Registering an app that was turned off in System Settings throws, but the button below the switch says what to do.
        if needsApproval { error = nil }
    }
}

/// The switch used in Settings and the welcome window.
struct LoginItemToggle: View {
    @StateObject private var model = LoginItemModel()

    var body: some View {
        Toggle("Launch at login", isOn: Binding(get: { model.isEnabled }, set: { model.set($0) }))
            .accessibilityIdentifier("ssnap-launch-at-login")
        if model.needsApproval {
            HStack {
                Text("Allow SSnap in System Settings → Login Items.").font(.callout).foregroundStyle(.secondary)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
            }
        }
        if let error = model.error {
            Text(error).font(.callout).foregroundStyle(.red)
        }
    }
}

struct SettingsView: View {
    let pane: SettingsPane
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Form {
            switch pane {
            case .general:
                Section("Startup") { LoginItemToggle() }
                Section {
                    Picker("Theme", selection: $settings.theme) {
                        ForEach(AppTheme.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("ssnap-settings-theme")
                    LabeledContent("Accent color") { AccentPicker(selection: $settings.accent) }
                } header: {
                    Text("Appearance")
                } footer: {
                    Footnote("The capture overlay and the editors are always dark, so their controls stay readable over any screenshot.")
                }
                Section {
                    Toggle("Preview captures on hover", isOn: $settings.hoverPreview)
                        .accessibilityIdentifier("ssnap-settings-hover-preview")
                    if settings.hoverPreview {
                        Picker("Delay", selection: $settings.hoverPreviewDelay) {
                            ForEach(PreviewDelay.allCases) { Text($0.title).tag($0) }
                        }
                    }
                } header: {
                    Text("Quick preview")
                } footer: {
                    Footnote("Rest the pointer on a thumbnail in the menu bar panel to see it larger. Videos play without sound until the pointer leaves the capture.")
                }
                Section {
                    Toggle("Search the text in screenshots", isOn: $settings.searchText)
                        .accessibilityIdentifier("ssnap-settings-search-text")
                } header: {
                    Text("Search")
                } footer: {
                    Footnote("The text is read on this Mac and stays on it. Turning this off deletes what was read.")
                }
                Section {
                    LabeledContent("Permission, shortcut and startup") {
                        Button("Show Welcome Guide") { WelcomeWindowController.shared.show() }
                    }
                    LabeledContent("All settings and shortcuts") {
                        Button("Restore Defaults") { settings.resetToDefaults() }
                    }
                }
            case .capture:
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
                    Footnote("Example: \(settings.fileNameExample). The clipboard always gets a PNG so it pastes everywhere. AVIF and HEIC files are much smaller than PNG.")
                }
                Section {
                    Picker("Delay before screenshots", selection: $settings.captureDelay) {
                        ForEach(CaptureDelay.allCases) { Text($0.title).tag($0) }
                    }
                } footer: {
                    Footnote("Time to open a menu or show a tooltip. Click the countdown, or press the shortcut again, to cancel.")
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
            case .recording:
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
                    Picker("Countdown", selection: $settings.recordingCountdown) {
                        ForEach(CaptureDelay.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Show floating controls while recording", isOn: $settings.showRecordingBar)
                        .accessibilityIdentifier("ssnap-settings-recording-bar")
                } header: {
                    Text("Screen recording")
                } footer: {
                    Footnote("Defaults for new recordings; the bar shown before recording can change them for one recording. HEVC files are about 30% smaller than H.264 at the same quality; H.264 plays everywhere. 65% keeps text sharp. \"As on screen\" keeps text exactly as readable as you see it, with 4× fewer pixels than Retina.")
                }
                Section {
                    Toggle("Record system sound", isOn: $settings.recordSystemAudio)
                        .accessibilityIdentifier("ssnap-settings-system-sound")
                    Picker("Microphone", selection: $settings.microphone) {
                        ForEach(MicrophoneCapture.choices, id: \.id) { Text($0.title).tag($0.id) }
                        if !MicrophoneCapture.choices.contains(where: { $0.id == settings.microphone }) {
                            Text("Not connected").tag(settings.microphone)
                        }
                    }
                    .accessibilityIdentifier("ssnap-settings-microphone")
                } header: {
                    Text("Sound")
                } footer: {
                    Footnote("Double-clicking or ⌥-clicking the menu bar icon records the screen with both right away, whatever is chosen here. When both are recorded, the video editor can turn each one off or make it quieter. macOS asks for the microphone the first time you record with it. If the chosen microphone isn't connected, the default one is used.")
                }
                Section {
                    Picker("Size", selection: $settings.gifSize) {
                        ForEach(GIFSize.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Frame rate", selection: $settings.gifFrameRate) {
                        ForEach(GIFExporter.frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                    }
                } header: {
                    Text("GIF export")
                } footer: {
                    Footnote("Used by Save as GIF. GIFs get large quickly, so trim the video first and keep clips short.")
                }
            case .optimize:
                Section {
                    Toggle("Compress captures after saving", isOn: $settings.compressCaptures)
                        .accessibilityIdentifier("ssnap-settings-compress")
                } footer: {
                    Footnote(settings.compressCaptures
                        ? "Recording uses the fast hardware encoder. Saved files are compressed later and replaced only if the result is smaller."
                        : "Screenshots and videos stay exactly as they were saved.")
                }
                if settings.compressCaptures {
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
                            if !AV1Support.isPlayable {
                                Label("This Mac can't play AV1. SSnap won't be able to play, edit or make GIFs from these videos. Choose HEVC to keep them working here.",
                                      systemImage: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Picker("Screenshots", selection: $settings.imageReencode) {
                            ForEach(ImageReencode.allCases.filter { $0.format.map(ImageFormat.available.contains) ?? true }) {
                                Text($0.title).tag($0)
                            }
                        }
                        if settings.imageReencode != .off {
                            LabeledContent(settings.imageReencode == .automatic ? "Photo quality" : "Image quality") {
                                HStack {
                                    Slider(value: $settings.imageReencodeQuality, in: 0.5...1)
                                    Text("\(Int((settings.imageReencodeQuality * 100).rounded()))%")
                                        .monospacedDigit()
                                        .frame(width: 40, alignment: .trailing)
                                }
                            }
                        }
                    } footer: {
                        Footnote("Automatic keeps text and interfaces pixel for pixel (WebP) and uses AVIF for photos and games. "
                            + "AV1 plays only on Macs with M3 or later, or in apps such as VLC. HEVC plays everywhere, but rarely makes a recording smaller.")
                    }
                    Section {
                        Toggle("Only when the Mac is idle", isOn: $settings.optimizeWhenIdle)
                        CompressionQueue()
                    } footer: {
                        Footnote("Idle means a minute without keyboard or mouse, little load from other apps and power from the adapter. Compression pauses as soon as you are back.")
                    }
                }
                Section {
                    Picker("Move captures to the Trash", selection: $settings.cleanupAge) {
                        ForEach(CleanupAge.allCases) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("ssnap-settings-cleanup-age")
                    Picker("Keep all captures under", selection: $settings.cleanupSize) {
                        ForEach(CleanupSize.allCases) { Text($0.title).tag($0) }
                    }
                    .accessibilityIdentifier("ssnap-settings-cleanup-size")
                    if settings.cleanupAge != .never || settings.cleanupSize != .unlimited { CleanupStatus() }
                } header: {
                    Text("Automatic cleanup")
                } footer: {
                    Footnote("Checked every hour, oldest captures first. The last 24 hours always stay when space runs over the limit. Only files named “\(settings.fileNamePrefix) date at time” are moved, and the space is free once you empty the Trash.")
                }
            case .shortcuts:
                Section {
                    LabeledContent("Capture area") { ShortcutRecorder(shortcut: $settings.captureAreaShortcut) }
                    LabeledContent("Capture full screen") { ShortcutRecorder(shortcut: $settings.captureScreenShortcut) }
                    LabeledContent("Capture last area") { ShortcutRecorder(shortcut: $settings.captureLastShortcut) }
                    LabeledContent("Record area") { ShortcutRecorder(shortcut: $settings.recordAreaShortcut) }
                    LabeledContent("Record full screen") { ShortcutRecorder(shortcut: $settings.recordScreenShortcut) }
                    LabeledContent("Record screen and all sound") { ShortcutRecorder(shortcut: $settings.recordEverythingShortcut) }
                    if let warning = shortcutWarning {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                            .font(.callout)
                    }
                } header: {
                    Text("Shortcuts")
                } footer: {
                    Footnote("⇧⌘3, ⇧⌘4 and ⇧⌘5 belong to macOS screenshots. To use them here, turn them off in System Settings → Keyboard → Keyboard Shortcuts → Screenshots. A record shortcut pressed again stops the recording.")
                }
            case .updates:
                Section {
                    Toggle("Check for updates automatically", isOn: $settings.checkForUpdates)
                    LabeledContent("Version \(Updater.currentVersion)") { UpdateStatus(updater: updater) }
                } header: {
                    Text("Updates")
                } footer: {
                    Footnote("SSnap checks GitHub once a day. Updates are installed only after you click Install, and only if they are signed with the same certificate as this copy.")
                }
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 540)
        .tint(settings.accent.color)
    }

    private var shortcutWarning: String? {
        let shortcuts = [settings.captureAreaShortcut, settings.captureScreenShortcut, settings.captureLastShortcut,
                         settings.recordAreaShortcut, settings.recordScreenShortcut, settings.recordEverythingShortcut].compactMap { $0 }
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

private struct Footnote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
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

/// What the cleanup settings would move to the Trash now.
private struct CleanupStatus: View {
    // Drawn again when the library or the settings change.
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        let expired = Cleaner.shared.expired()
        let size = ByteCountFormatter.string(fromByteCount: Int64(expired.reduce(0) { $0 + $1.size }), countStyle: .file)
        LabeledContent(expired.isEmpty ? "Nothing to clean up now" : "\(expired.count) \(expired.count == 1 ? "capture" : "captures") (\(size)) to move now") {
            Button("Clean Up Now") { Cleaner.shared.clean() }
                .disabled(expired.isEmpty)
                .accessibilityIdentifier("ssnap-settings-clean-now")
        }
    }
}

/// What is waiting to be compressed, and a way to add captures from before compression was on.
private struct CompressionQueue: View {
    @ObservedObject private var transcoder = Transcoder.shared
    @State private var isSearching = false

    var body: some View {
        LabeledContent(status) {
            HStack {
                if !transcoder.waiting.isEmpty, !transcoder.isForced {
                    Button("Compress Now") { transcoder.compressNow() }
                        .accessibilityIdentifier("ssnap-settings-compress-now")
                }
                Button("Compress Library…") { compressLibrary() }
                    .disabled(isSearching)
                    .accessibilityIdentifier("ssnap-settings-compress-library")
            }
        }
    }

    private var status: String {
        let count = transcoder.waiting.count
        if count == 0 { return "Nothing waiting" }
        if transcoder.isPaused { return "Paused, \(count) left" }
        return transcoder.progress.isEmpty ? "\(count) waiting" : "Compressing, \(count) left"
    }

    private func compressLibrary() {
        isSearching = true
        Task { @MainActor in
            let (urls, bytes) = await transcoder.uncompressed()
            isSearching = false
            let alert = NSAlert()
            guard !urls.isEmpty else {
                alert.messageText = "Everything is already compressed"
                alert.runModal()
                return
            }
            let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            alert.messageText = urls.count == 1 ? "Compress 1 capture (\(size))?" : "Compress \(urls.count) captures (\(size))?"
            alert.informativeText = "The originals are replaced by smaller files, and this can't be undone. "
                + (AppSettings.shared.optimizeWhenIdle ? "The work is done while the Mac is idle." : "The work starts now.")
            alert.addButton(withTitle: "Compress")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { transcoder.enqueue(urls) }
        }
    }
}
