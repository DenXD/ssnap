import AppKit
import Combine
import UniformTypeIdentifiers

enum ImageFormat: String, CaseIterable, Identifiable {
    case png, jpeg, heic, avif

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var fileExtension: String { rawValue == "jpeg" ? "jpg" : rawValue }
    var isLossy: Bool { self != .png }

    var utType: UTType {
        switch self {
        case .png: .png
        case .jpeg: .jpeg
        case .heic: .heic
        case .avif: UTType("public.avif") ?? .heic
        }
    }

    /// Formats ImageIO can actually encode on this Mac.
    static var available: [ImageFormat] {
        let writable = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return allCases.filter { writable.contains($0.utType.identifier) }
    }
}

enum DoneAction: String, CaseIterable, Identifiable {
    case saveAndCopy, copy, save
    var id: String { rawValue }
    var title: String {
        switch self {
        case .saveAndCopy: "Save and copy"
        case .copy: "Copy only"
        case .save: "Save only"
        }
    }
}

enum RetinaScaling: String, CaseIterable, Identifiable {
    case original, downscale
    var id: String { rawValue }
    var title: String { self == .original ? "Full resolution" : "Downscale to 1×" }
}

/// User preferences, persisted in UserDefaults.
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    static let defaultDirectory = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SSnap", isDirectory: true)

    private let defaults = UserDefaults.standard

    @Published var saveDirectory: URL { didSet { defaults.set(saveDirectory.path, forKey: "saveDirectory") } }
    @Published var fileNamePrefix: String { didSet { defaults.set(fileNamePrefix, forKey: "fileNamePrefix") } }
    @Published var imageFormat: ImageFormat { didSet { defaults.set(imageFormat.rawValue, forKey: "imageFormat") } }
    @Published var quality: Double { didSet { defaults.set(quality, forKey: "quality") } }
    @Published var retinaScaling: RetinaScaling { didSet { defaults.set(retinaScaling.rawValue, forKey: "retinaScaling") } }
    @Published var saveProject: Bool { didSet { defaults.set(saveProject, forKey: "saveProject") } }
    @Published var doneAction: DoneAction { didSet { defaults.set(doneAction.rawValue, forKey: "doneAction") } }
    @Published var playSound: Bool { didSet { defaults.set(playSound, forKey: "playSound") } }
    @Published var showConfirmation: Bool { didSet { defaults.set(showConfirmation, forKey: "showConfirmation") } }
    @Published var showsCursor: Bool { didSet { defaults.set(showsCursor, forKey: "showsCursor") } }
    @Published var captureAreaShortcut: Shortcut? { didSet { store(captureAreaShortcut, "captureAreaShortcut") } }
    @Published var captureScreenShortcut: Shortcut? { didSet { store(captureScreenShortcut, "captureScreenShortcut") } }

    // Editor tool state, remembered between captures.
    @Published var lastTool: Tool { didSet { defaults.set(lastTool.rawValue, forKey: "lastTool") } }
    @Published var lastColorIndex: Int { didSet { defaults.set(lastColorIndex, forKey: "lastColorIndex") } }
    @Published var lastLineWidth: Double { didSet { defaults.set(lastLineWidth, forKey: "lastLineWidth") } }

    // Runtime only.
    @Published var isRecordingShortcut = false
    @Published var unavailableShortcuts: [Shortcut] = []

    var fileNameExample: String { "\(fileNamePrefix) 2026-10-20 at 14.05.33.\(imageFormat.fileExtension)" }

    private init() {
        defaults.register(defaults: [
            "fileNamePrefix": "SSnap", "imageFormat": ImageFormat.png.rawValue, "quality": 0.9,
            "retinaScaling": RetinaScaling.original.rawValue, "saveProject": true,
            "doneAction": DoneAction.saveAndCopy.rawValue, "playSound": true, "showConfirmation": true,
            "showsCursor": false, "lastTool": Tool.arrow.rawValue, "lastColorIndex": 0, "lastLineWidth": 4,
        ])
        saveDirectory = defaults.string(forKey: "saveDirectory").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultDirectory
        fileNamePrefix = defaults.string(forKey: "fileNamePrefix") ?? "SSnap"
        imageFormat = ImageFormat(rawValue: defaults.string(forKey: "imageFormat") ?? "") ?? .png
        quality = defaults.double(forKey: "quality")
        retinaScaling = RetinaScaling(rawValue: defaults.string(forKey: "retinaScaling") ?? "") ?? .original
        saveProject = defaults.bool(forKey: "saveProject")
        doneAction = DoneAction(rawValue: defaults.string(forKey: "doneAction") ?? "") ?? .saveAndCopy
        playSound = defaults.bool(forKey: "playSound")
        showConfirmation = defaults.bool(forKey: "showConfirmation")
        showsCursor = defaults.bool(forKey: "showsCursor")
        captureAreaShortcut = defaults.object(forKey: "captureAreaShortcut") == nil
            ? .defaultCaptureArea : Self.loadShortcut("captureAreaShortcut")
        captureScreenShortcut = Self.loadShortcut("captureScreenShortcut")
        lastTool = Tool(rawValue: defaults.integer(forKey: "lastTool")) ?? .arrow
        lastColorIndex = defaults.integer(forKey: "lastColorIndex")
        lastLineWidth = defaults.double(forKey: "lastLineWidth")
    }

    func resetToDefaults() {
        saveDirectory = Self.defaultDirectory
        fileNamePrefix = "SSnap"
        imageFormat = .png
        quality = 0.9
        retinaScaling = .original
        saveProject = true
        doneAction = .saveAndCopy
        playSound = true
        showConfirmation = true
        showsCursor = false
        captureAreaShortcut = .defaultCaptureArea
        captureScreenShortcut = nil
    }

    // A cleared shortcut is stored as empty data so it isn't replaced by the default on next launch.
    private func store(_ shortcut: Shortcut?, _ key: String) {
        defaults.set(shortcut.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: key)
    }

    private static func loadShortcut(_ key: String) -> Shortcut? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
    }
}
