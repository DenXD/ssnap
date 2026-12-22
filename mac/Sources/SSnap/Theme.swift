import AppKit
import SwiftUI

/// Light or dark look of the menu bar panel and Settings. The capture overlay and the editors are always dark,
/// so their controls stay readable over any screenshot.
enum AppTheme: String, CaseIterable, Identifiable {
    case system, light, dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
    /// nil follows macOS.
    var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

enum AccentTheme: String, CaseIterable, Identifiable {
    case system, blue, purple, pink, orange, green, graphite

    var id: String { rawValue }
    var title: String { self == .system ? "Same as macOS" : rawValue.capitalized }
    var nsColor: NSColor {
        switch self {
        case .system: .controlAccentColor
        case .blue: .systemBlue
        case .purple: .systemPurple
        case .pink: .systemPink
        case .orange: .systemOrange
        case .green: .systemGreen
        case .graphite: .systemGray
        }
    }
    var color: Color { Color(nsColor: nsColor) }
}

extension NSColor {
    /// The accent color chosen in Settings.
    static var ssnapAccent: NSColor { AppSettings.shared.accent.nsColor }
}

/// A row of color dots for choosing the accent.
struct AccentPicker: View {
    @Binding var selection: AccentTheme

    var body: some View {
        HStack(spacing: 8) {
            ForEach(AccentTheme.allCases) { accent in
                Button { selection = accent } label: {
                    Circle()
                        .fill(accent == .system
                              ? AnyShapeStyle(AngularGradient(colors: [.blue, .purple, .pink, .orange, .green, .blue], center: .center))
                              : AnyShapeStyle(accent.color))
                        .frame(width: 16, height: 16)
                        .padding(3)
                        .overlay(Circle().strokeBorder(Color.primary.opacity(selection == accent ? 0.7 : 0), lineWidth: 1.5))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(accent.title)
                .accessibilityLabel(accent.title)
                .accessibilityAddTraits(selection == accent ? .isSelected : [])
                .accessibilityIdentifier("ssnap-accent-\(accent.rawValue)")
            }
        }
    }
}
