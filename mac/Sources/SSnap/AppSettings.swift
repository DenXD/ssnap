import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers
import VideoToolbox

enum ImageFormat: String, CaseIterable, Identifiable {
    case png, jpeg, heic, avif

    var id: String { rawValue }
    var title: String { rawValue.uppercased() }
    var pickerTitle: String {
        switch self {
        case .heic: "HEIC (hardware)"
        case .avif: "AVIF (software, smallest)"
        default: title
        }
    }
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

enum VideoCodec: String, CaseIterable, Identifiable {
    case hevc, h264

    var id: String { rawValue }
    var avCodec: AVVideoCodecType { self == .hevc ? .hevc : .h264 }
    private var codecType: CMVideoCodecType { self == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264 }

    var title: String {
        let name = self == .hevc ? "HEVC (H.265)" : "H.264"
        return "\(name), \(isHardwareAccelerated ? "hardware" : "software")"
    }

    /// Apple's software H.264 encoder only takes a bitrate, not a quality target.
    var supportsQuality: Bool { isHardwareAccelerated || self == .hevc }

    /// Largest frame the encoder takes, as (longest side, pixel count). Bigger captures are scaled down.
    var maxFrame: (side: CGFloat, pixels: CGFloat) {
        self == .hevc ? (8192, 8192 * 4320) : (4096, 4096 * 2304)
    }

    var isHardwareAccelerated: Bool { Self.hardwareCodecs.contains(codecType) }

    /// AVAssetWriterInput settings for this codec.
    func outputSettings(width: Int, height: Int, quality: Double, frameRate: Int) -> [String: Any] {
        var settings: [String: Any] = [AVVideoCodecKey: avCodec, AVVideoWidthKey: width, AVVideoHeightKey: height]
        // Without asking for the hardware encoder, AVFoundation checks the settings against the software one,
        // which rejects a quality target for H.264.
        if isHardwareAccelerated {
            settings[AVVideoEncoderSpecificationKey] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true]
        }
        if supportsQuality {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoQualityKey: quality, AVVideoExpectedSourceFrameRateKey: frameRate]
        }
        return settings
    }

    private static let hardwareCodecs: Set<CMVideoCodecType> = {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let encoders = list as? [[String: Any]] else { return [] }
        return Set(encoders.compactMap { e in
            (e[kVTVideoEncoderList_IsHardwareAccelerated as String] as? Bool) == true
                ? e[kVTVideoEncoderList_CodecType as String] as? CMVideoCodecType : nil
        })
    }()
}

/// Final size of a recording.
enum VideoResolution: String, CaseIterable, Identifiable {
    case retina, standard, percent75, percent50, percent25, fit2160, fit1440, fit1080, fit720

    var id: String { rawValue }
    var title: String {
        switch self {
        case .retina: "100% (Retina)"
        case .standard: "As on screen (1×)"
        case .percent75: "75%"
        case .percent50: "50%"
        case .percent25: "25%"
        case .fit2160: "Fit 2160p"
        case .fit1440: "Fit 1440p"
        case .fit1080: "Fit 1080p"
        case .fit720: "Fit 720p"
        }
    }
    var shortTitle: String {
        switch self {
        case .retina: "100%"
        case .standard: "1×"
        case .percent75, .percent50, .percent25: title
        case .fit2160: "2160p"
        case .fit1440: "1440p"
        case .fit1080: "1080p"
        case .fit720: "720p"
        }
    }

    /// Pixel size for a region of `points` on a screen with `scale` pixels per point. Never upscales.
    func pixelSize(points: CGSize, scale: CGFloat) -> CGSize {
        let full = CGSize(width: points.width * scale, height: points.height * scale)
        let factor: CGFloat
        switch self {
        case .retina: factor = 1
        case .standard: factor = 1 / scale
        case .percent75: factor = 0.75
        case .percent50: factor = 0.5
        case .percent25: factor = 0.25
        case .fit2160: factor = Self.fit(full, long: 3840, short: 2160)
        case .fit1440: factor = Self.fit(full, long: 2560, short: 1440)
        case .fit1080: factor = Self.fit(full, long: 1920, short: 1080)
        case .fit720: factor = Self.fit(full, long: 1280, short: 720)
        }
        let f = min(1, factor)
        return CGSize(width: full.width * f, height: full.height * f)
    }

    private static func fit(_ size: CGSize, long: CGFloat, short: CGFloat) -> CGFloat {
        let landscape = size.width >= size.height
        return min((landscape ? long : short) / size.width, (landscape ? short : long) / size.height)
    }
}

/// Settings for one recording: defaults come from Settings, the quick-setup bar can change them per recording.
struct RecordingOptions {
    var codec: VideoCodec
    var quality: Double
    var frameRate: Int
    var resolution: VideoResolution

    static let frameRates = [15, 24, 30, 60]

    static var defaults: RecordingOptions {
        let s = AppSettings.shared
        return RecordingOptions(codec: s.videoCodec, quality: s.videoQuality, frameRate: s.videoFrameRate, resolution: s.videoResolution)
    }
}

/// macOS plays AV1 only on Macs that decode it in hardware (M3 and later).
enum AV1Support {
    static let isPlayable = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
    /// The smallest format this Mac can also play.
    static let bestReencode: VideoReencode = isPlayable ? .av1 : .hevc
}

enum VideoReencode: String, CaseIterable, Identifiable {
    case off, av1, hevc
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off"
        case .av1: "AV1 (software, smallest)"
        case .hevc: "HEVC (software)"
        }
    }
}

/// Encoder effort for AV1 re-encoding (SVT-AV1 preset).
enum EncodeSpeed: String, CaseIterable, Identifiable {
    case fast, balanced, small
    var id: String { rawValue }
    var title: String {
        switch self {
        case .fast: "Faster"
        case .balanced: "Balanced"
        case .small: "Smaller files"
        }
    }
    var svtPreset: Int {
        switch self {
        case .fast: 8
        case .balanced: 6
        case .small: 4
        }
    }
}

enum ImageReencode: String, CaseIterable, Identifiable {
    case off, automatic, avif, heic
    var id: String { rawValue }
    var title: String {
        switch self {
        case .off: "Off"
        case .automatic: "Automatic (WebP or AVIF, smallest)"
        case .avif: "AVIF (software)"
        case .heic: "HEIC (hardware)"
        }
    }
    var format: ImageFormat? {
        switch self {
        case .off, .automatic: nil
        case .avif: .avif
        case .heic: .heic
        }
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

/// What appears after a screenshot is saved and copied.
enum AfterCapture: String, CaseIterable, Identifiable {
    case preview, editor, nothing
    var id: String { rawValue }
    var title: String {
        switch self {
        case .preview: "Show preview in the corner"
        case .editor: "Open the editor"
        case .nothing: "Nothing"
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
    @Published var afterCapture: AfterCapture { didSet { defaults.set(afterCapture.rawValue, forKey: "afterCapture") } }
    @Published var playSound: Bool { didSet { defaults.set(playSound, forKey: "playSound") } }
    @Published var showConfirmation: Bool { didSet { defaults.set(showConfirmation, forKey: "showConfirmation") } }
    @Published var showsCursor: Bool { didSet { defaults.set(showsCursor, forKey: "showsCursor") } }
    @Published var checkForUpdates: Bool { didSet { defaults.set(checkForUpdates, forKey: "checkForUpdates") } }
    @Published var videoCodec: VideoCodec { didSet { defaults.set(videoCodec.rawValue, forKey: "videoCodec") } }
    @Published var videoQuality: Double { didSet { defaults.set(videoQuality, forKey: "videoQuality") } }
    @Published var videoFrameRate: Int { didSet { defaults.set(videoFrameRate, forKey: "videoFrameRate") } }
    @Published var videoResolution: VideoResolution { didSet { defaults.set(videoResolution.rawValue, forKey: "videoResolution") } }
    @Published var videoReencode: VideoReencode { didSet { defaults.set(videoReencode.rawValue, forKey: "videoReencode") } }
    @Published var videoReencodeQuality: Double { didSet { defaults.set(videoReencodeQuality, forKey: "videoReencodeQuality") } }
    @Published var videoReencodeSpeed: EncodeSpeed { didSet { defaults.set(videoReencodeSpeed.rawValue, forKey: "videoReencodeSpeed") } }
    @Published var imageReencode: ImageReencode { didSet { defaults.set(imageReencode.rawValue, forKey: "imageReencode") } }
    @Published var imageReencodeQuality: Double { didSet { defaults.set(imageReencodeQuality, forKey: "imageReencodeQuality") } }
    @Published var compressCaptures: Bool { didSet { defaults.set(compressCaptures, forKey: "compressCaptures") } }
    @Published var optimizeWhenIdle: Bool { didSet { defaults.set(optimizeWhenIdle, forKey: "optimizeWhenIdle") } }
    @Published var showRecordingBar: Bool { didSet { defaults.set(showRecordingBar, forKey: "showRecordingBar") } }
    @Published var gifSize: GIFSize { didSet { defaults.set(gifSize.rawValue, forKey: "gifSize") } }
    @Published var gifFrameRate: Int { didSet { defaults.set(gifFrameRate, forKey: "gifFrameRate") } }
    @Published var theme: AppTheme { didSet { defaults.set(theme.rawValue, forKey: "theme") } }
    @Published var accent: AccentTheme { didSet { defaults.set(accent.rawValue, forKey: "accent") } }
    @Published var hoverPreview: Bool { didSet { defaults.set(hoverPreview, forKey: "hoverPreview") } }
    @Published var hoverPreviewDelay: PreviewDelay { didSet { defaults.set(hoverPreviewDelay.rawValue, forKey: "hoverPreviewDelay") } }
    @Published var captureAreaShortcut: Shortcut? { didSet { store(captureAreaShortcut, "captureAreaShortcut") } }
    @Published var captureScreenShortcut: Shortcut? { didSet { store(captureScreenShortcut, "captureScreenShortcut") } }
    @Published var recordAreaShortcut: Shortcut? { didSet { store(recordAreaShortcut, "recordAreaShortcut") } }
    @Published var recordScreenShortcut: Shortcut? { didSet { store(recordScreenShortcut, "recordScreenShortcut") } }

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
            "doneAction": DoneAction.saveAndCopy.rawValue, "afterCapture": AfterCapture.preview.rawValue, "playSound": true, "showConfirmation": true,
            "showsCursor": false, "checkForUpdates": true, "videoCodec": VideoCodec.hevc.rawValue, "videoQuality": 0.65, "videoFrameRate": 30,
            "videoResolution": VideoResolution.standard.rawValue, "videoReencode": AV1Support.bestReencode.rawValue,
            "videoReencodeQuality": 0.65, "videoReencodeSpeed": EncodeSpeed.small.rawValue,
            "imageReencode": ImageReencode.automatic.rawValue, "imageReencodeQuality": 0.8, "compressCaptures": true, "optimizeWhenIdle": true,
            "theme": AppTheme.system.rawValue, "accent": AccentTheme.system.rawValue,
            "showRecordingBar": true, "gifSize": GIFSize.medium.rawValue, "gifFrameRate": 15,
            "hoverPreview": true, "hoverPreviewDelay": PreviewDelay.medium.rawValue,
            "lastTool": Tool.arrow.rawValue, "lastColorIndex": 0, "lastLineWidth": 4,
        ])
        saveDirectory = defaults.string(forKey: "saveDirectory").map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.defaultDirectory
        fileNamePrefix = defaults.string(forKey: "fileNamePrefix") ?? "SSnap"
        imageFormat = ImageFormat(rawValue: defaults.string(forKey: "imageFormat") ?? "") ?? .png
        quality = defaults.double(forKey: "quality")
        retinaScaling = RetinaScaling(rawValue: defaults.string(forKey: "retinaScaling") ?? "") ?? .original
        saveProject = defaults.bool(forKey: "saveProject")
        doneAction = DoneAction(rawValue: defaults.string(forKey: "doneAction") ?? "") ?? .saveAndCopy
        afterCapture = AfterCapture(rawValue: defaults.string(forKey: "afterCapture") ?? "") ?? .preview
        playSound = defaults.bool(forKey: "playSound")
        showConfirmation = defaults.bool(forKey: "showConfirmation")
        showsCursor = defaults.bool(forKey: "showsCursor")
        checkForUpdates = defaults.bool(forKey: "checkForUpdates")
        videoCodec = VideoCodec(rawValue: defaults.string(forKey: "videoCodec") ?? "") ?? .hevc
        videoQuality = defaults.double(forKey: "videoQuality")
        videoFrameRate = defaults.integer(forKey: "videoFrameRate")
        videoResolution = VideoResolution(rawValue: defaults.string(forKey: "videoResolution") ?? "") ?? .standard
        videoReencode = VideoReencode(rawValue: defaults.string(forKey: "videoReencode") ?? "") ?? AV1Support.bestReencode
        videoReencodeQuality = defaults.double(forKey: "videoReencodeQuality")
        videoReencodeSpeed = EncodeSpeed(rawValue: defaults.string(forKey: "videoReencodeSpeed") ?? "") ?? .small
        imageReencode = ImageReencode(rawValue: defaults.string(forKey: "imageReencode") ?? "") ?? .automatic
        imageReencodeQuality = defaults.double(forKey: "imageReencodeQuality")
        compressCaptures = defaults.bool(forKey: "compressCaptures")
        optimizeWhenIdle = defaults.bool(forKey: "optimizeWhenIdle")
        showRecordingBar = defaults.bool(forKey: "showRecordingBar")
        gifSize = GIFSize(rawValue: defaults.string(forKey: "gifSize") ?? "") ?? .medium
        gifFrameRate = defaults.integer(forKey: "gifFrameRate")
        theme = AppTheme(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system
        accent = AccentTheme(rawValue: defaults.string(forKey: "accent") ?? "") ?? .system
        hoverPreview = defaults.bool(forKey: "hoverPreview")
        hoverPreviewDelay = PreviewDelay(rawValue: defaults.string(forKey: "hoverPreviewDelay") ?? "") ?? .medium
        captureAreaShortcut = defaults.object(forKey: "captureAreaShortcut") == nil
            ? .defaultCaptureArea : Self.loadShortcut("captureAreaShortcut")
        captureScreenShortcut = Self.loadShortcut("captureScreenShortcut")
        recordAreaShortcut = Self.loadShortcut("recordAreaShortcut")
        recordScreenShortcut = Self.loadShortcut("recordScreenShortcut")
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
        afterCapture = .preview
        playSound = true
        showConfirmation = true
        showsCursor = false
        checkForUpdates = true
        videoCodec = .hevc
        videoQuality = 0.65
        videoFrameRate = 30
        videoResolution = .standard
        videoReencode = AV1Support.bestReencode
        videoReencodeQuality = 0.65
        videoReencodeSpeed = .small
        imageReencode = .automatic
        imageReencodeQuality = 0.8
        compressCaptures = true
        optimizeWhenIdle = true
        showRecordingBar = true
        gifSize = .medium
        gifFrameRate = 15
        theme = .system
        accent = .system
        hoverPreview = true
        hoverPreviewDelay = .medium
        captureAreaShortcut = .defaultCaptureArea
        captureScreenShortcut = nil
        recordAreaShortcut = nil
        recordScreenShortcut = nil
    }

    // A cleared shortcut is stored as empty data so it isn't replaced by the default on next launch.
    private func store(_ shortcut: Shortcut?, _ key: String) {
        defaults.set(shortcut.flatMap { try? JSONEncoder().encode($0) } ?? Data(), forKey: key)
    }

    private static func loadShortcut(_ key: String) -> Shortcut? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(Shortcut.self, from: $0) }
    }
}
