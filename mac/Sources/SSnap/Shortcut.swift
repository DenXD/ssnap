import AppKit
import Carbon.HIToolbox
import SwiftUI

struct Shortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt
    var key: String

    static let defaultCaptureArea = Shortcut(keyCode: UInt32(kVK_ANSI_2), modifiers: NSEvent.ModifierFlags([.command, .shift]).rawValue, key: "2")

    private static let specialKeys: [Int: String] = [
        kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    init(keyCode: UInt32, modifiers: UInt, key: String) {
        self.keyCode = keyCode
        self.modifiers = modifiers
        self.key = key
    }

    /// Nil when the event isn't a usable global shortcut (needs ⌘, ⌃ or ⌥, or an F-key).
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let name = Self.specialKeys[Int(event.keyCode)]
            ?? event.characters(byApplyingModifiers: [])?.uppercased() ?? ""
        let isFunctionKey = name.count > 1 && name.hasPrefix("F")
        guard !name.isEmpty, isFunctionKey || !flags.intersection([.command, .option, .control]).isEmpty else { return nil }
        self.init(keyCode: UInt32(event.keyCode), modifiers: flags.rawValue, key: name)
    }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    var carbonModifiers: UInt32 {
        var result = 0
        if flags.contains(.command) { result |= cmdKey }
        if flags.contains(.shift) { result |= shiftKey }
        if flags.contains(.option) { result |= optionKey }
        if flags.contains(.control) { result |= controlKey }
        return UInt32(result)
    }

    var displayString: String {
        var s = ""
        if flags.contains(.control) { s += "⌃" }
        if flags.contains(.option) { s += "⌥" }
        if flags.contains(.shift) { s += "⇧" }
        if flags.contains(.command) { s += "⌘" }
        return s + key
    }

    /// For showing the shortcut next to a menu item; empty for keys menus can't display.
    var menuKeyEquivalent: String { key.count == 1 ? key.lowercased() : "" }
}

// Local view state lives in ObservableObjects: the Command Line Tools ship without
// the SwiftUI macro plugin that @State needs.
final class ShortcutRecorderModel: ObservableObject {
    @Published var isRecording = false
    private var monitor: Any?

    func start(onRecord: @escaping (Shortcut) -> Void) {
        isRecording = true
        AppSettings.shared.isRecordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                self?.stop()
            } else if let recorded = Shortcut(event: event) {
                onRecord(recorded)
                self?.stop()
            } else {
                NSSound.beep()
            }
            return nil
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if isRecording {
            isRecording = false
            AppSettings.shared.isRecordingShortcut = false
        }
    }
}

struct ShortcutRecorder: View {
    @Binding var shortcut: Shortcut?
    var alignment = Alignment.center
    @StateObject private var model = ShortcutRecorderModel()

    var body: some View {
        HStack(spacing: 6) {
            Button(model.isRecording ? "Type shortcut…" : (shortcut?.displayString ?? "Record Shortcut")) {
                if model.isRecording {
                    model.stop()
                } else {
                    model.start { shortcut = $0 }
                }
            }
            .frame(minWidth: 130, alignment: alignment)
            if shortcut != nil && !model.isRecording {
                Button {
                    shortcut = nil
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Clear shortcut")
            }
        }
        .onDisappear { model.stop() }
    }
}
