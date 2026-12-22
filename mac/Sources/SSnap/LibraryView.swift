import AppKit
import AVFoundation
import Combine
import QuickLookThumbnailing
import SwiftUI

struct LibraryItem: Identifiable, Equatable {
    let url: URL
    let date: Date
    let size: Int
    let isVideo: Bool

    var isGIF: Bool { url.pathExtension.lowercased() == "gif" }

    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
    /// Changes when the file is replaced (re-encoded), so cached thumbnails and info are refreshed.
    var cacheKey: String { "\(url.path)|\(date.timeIntervalSince1970)|\(size)" }
}

struct VideoInfo {
    var duration: Double
    var size: CGSize?
    var codec: String
}

enum LibraryFilter: String, CaseIterable, Identifiable {
    case all, screenshots, videos
    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    func includes(_ item: LibraryItem) -> Bool {
        switch self {
        case .all: true
        case .screenshots: !item.isVideo && !item.isGIF
        case .videos: item.isVideo || item.isGIF
        }
    }
}

/// Captures from one day.
struct LibrarySection: Identifiable {
    let day: Date
    let items: [LibraryItem]
    var id: Date { day }

    var title: String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let sameYear = calendar.isDate(day, equalTo: Date(), toGranularity: .year)
        return day.formatted(sameYear ? .dateTime.weekday(.wide).month(.wide).day() : .dateTime.year().month(.wide).day())
    }
}

/// Recent captures in the save folder, plus thumbnails, video info and re-encoding progress.
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "avif", "webp", "gif"]
    static let videoExtensions: Set<String> = ["mp4", "mov"]

    @Published private(set) var items: [LibraryItem] = []
    @Published private(set) var thumbnails: [String: NSImage] = [:]
    @Published private(set) var videoInfo: [String: VideoInfo] = [:]
    @Published var search = ""
    @Published var filter = LibraryFilter.all
    @Published var hovered: URL?
    @Published var hoveredAction: String?
    @Published private(set) var copied: URL?

    private var cancellables = Set<AnyCancellable>()
    private var loading = Set<String>()
    /// Called before a capture opens in the media window, so the menu bar popover can close.
    var willOpen: (() -> Void)?

    private init() {
        NotificationCenter.default.publisher(for: .libraryChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reload() }
            .store(in: &cancellables)
        Transcoder.shared.objectWillChange.merge(with: GIFExporter.shared.objectWillChange)
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var visibleItems: [LibraryItem] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return items.filter { filter.includes($0) && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query)) }
    }

    /// Visible captures by day, newest first.
    var sections: [LibrarySection] {
        Dictionary(grouping: visibleItems) { Calendar.current.startOfDay(for: $0.date) }
            .map { LibrarySection(day: $0.key, items: $0.value) }
            .sorted { $0.day > $1.day }
    }

    func clearHover() {
        hovered = nil
        hoveredAction = nil
    }

    func progress(for item: LibraryItem) -> Double? { Transcoder.shared.progress[item.url] }
    func gifProgress(for item: LibraryItem) -> Double? { GIFExporter.shared.progress[item.url] }
    func isRecording(_ item: LibraryItem) -> Bool { ScreenRecorder.current?.url == item.url }

    func reload() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(at: AppSettings.shared.saveDirectory, includingPropertiesForKeys: keys,
                                                                 options: [.skipsHiddenFiles])) ?? []
        items = urls.compactMap { url -> LibraryItem? in
            let ext = url.pathExtension.lowercased()
            let isVideo = Self.videoExtensions.contains(ext)
            guard isVideo || Self.imageExtensions.contains(ext),
                  let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { return nil }
            return LibraryItem(url: url, date: values.contentModificationDate ?? .distantPast, size: values.fileSize ?? 0, isVideo: isVideo)
        }
        .sorted { $0.date > $1.date }
        .prefix(200)
        .map { $0 }
        items.forEach(loadDetails)
    }

    private func loadDetails(_ item: LibraryItem) {
        let key = item.cacheKey
        guard thumbnails[key] == nil, !loading.contains(key), !isRecording(item) else { return }
        loading.insert(key)
        let request = QLThumbnailGenerator.Request(fileAt: item.url, size: CGSize(width: 128, height: 84),
                                                   scale: NSScreen.main?.backingScaleFactor ?? 2, representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] rep, _ in
            let image = rep?.nsImage ?? NSWorkspace.shared.icon(forFile: item.url.path)
            DispatchQueue.main.async { self?.thumbnails[key] = image }
        }
        guard item.isVideo else { return }
        Task { @MainActor [weak self] in
            let asset = AVURLAsset(url: item.url)
            guard let duration = try? await asset.load(.duration),
                  let track = try? await asset.loadTracks(withMediaType: .video).first,
                  let format = try? await track.load(.formatDescriptions).first else { return }
            let codec: String
            switch CMFormatDescriptionGetMediaSubType(format) {
            case kCMVideoCodecType_AV1: codec = "AV1"
            case kCMVideoCodecType_HEVC: codec = "HEVC"
            case kCMVideoCodecType_H264: codec = "H.264"
            default: codec = item.url.pathExtension.uppercased()
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            self?.videoInfo[key] = VideoInfo(duration: duration.seconds, size: CGSize(width: Int(dimensions.width), height: Int(dimensions.height)),
                                             codec: codec)
        }
    }

    // MARK: - Actions

    func open(_ item: LibraryItem) {
        willOpen?()
        MediaWindowController.shared.show(item.url)
    }

    func edit(_ item: LibraryItem) {
        willOpen?()
        MediaWindowController.shared.edit(item.url)
    }

    func reveal(_ item: LibraryItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    /// The file to hand to other apps. Many of them refuse WebP and AVIF or show them as stickers, so those leave as PNG.
    static func shareable(_ url: URL) -> URL {
        guard [WebP.fileExtension, ImageFormat.avif.fileExtension].contains(url.pathExtension.lowercased()),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return url }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SSnap/Shared", isDirectory: true)
        let output = folder.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent).png")
        let modified = { (url: URL) in (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date }
        if let made = modified(output), let changed = modified(url), made > changed { return output }
        let dpi = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyDPIWidth] as? CGFloat ?? 72
        guard let png = Exporter.encode(image, as: .png, scale: dpi / 72),
              (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil,
              (try? png.write(to: output, options: .atomic)) != nil else { return url }
        return output
    }

    private var clipboard: (url: URL, change: Int)?

    /// Whether the clipboard still refers to this file, so it can't be renamed.
    func isOnClipboard(_ url: URL) -> Bool {
        clipboard.map { $0.url == url && $0.change == NSPasteboard.general.changeCount } ?? false
    }

    /// Copies the file itself; images also go on the clipboard as PNG/TIFF so they paste into apps that take pixels.
    func copy(_ item: LibraryItem) {
        let pasteboardItem = NSPasteboardItem()
        let file = Self.shareable(item.url)
        pasteboardItem.setString(file.absoluteString, forType: .fileURL)
        if !item.isVideo, !item.isGIF, let image = NSImage(contentsOf: item.url), let tiff = image.tiffRepresentation {
            pasteboardItem.setData(tiff, forType: .tiff)
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                pasteboardItem.setData(png, forType: .png)
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([pasteboardItem])
        clipboard = file == item.url && !item.isVideo ? (file, NSPasteboard.general.changeCount) : nil
        copied = item.url
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.copied == item.url { self?.copied = nil }
        }
    }

    /// Moves the file, and its editable project if any, to the Trash.
    func delete(_ item: LibraryItem) {
        QuickPreview.shared.rowExited(item)
        Transcoder.shared.interrupt(item.url)
        let projects = item.url.deletingLastPathComponent().appendingPathComponent("Projects", isDirectory: true)
        let name = item.title
        let related = ["\(name).json", "\(name)-source.png", "\(name)-source.webp", "\(name).video.json", "\(name)-source.mp4", "\(name)-source.mov"]
            .map { projects.appendingPathComponent($0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        NSWorkspace.shared.recycle([item.url] + related) { [weak self] _, _ in
            DispatchQueue.main.async { self?.reload() }
        }
    }
}

// MARK: - Views

struct LibraryView: View {
    @ObservedObject private var store = LibraryStore.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updater = Updater.shared
    let perform: (LibraryAction) -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
            if let release = updater.release {
                UpdateBanner(release: release, updater: updater)
            }
            actions
            filterBar
            Divider()
            list
            Divider()
            footer
        }
        .frame(width: 400, height: 600)
        // The popover material alone turns muddy over windows of the opposite brightness.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.8))
        .tint(settings.accent.color)
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search captures", text: $store.search)
                    .textFieldStyle(.plain)
                    .accessibilityIdentifier("ssnap-library-search")
                if !store.search.isEmpty {
                    Button { store.search = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                        .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))

            HeaderButton(symbol: "folder", help: "Open captures folder", id: "ssnap-library-folder") { perform(.openFolder) }
            HeaderButton(symbol: "gearshape", help: "Settings… (⌘,)", id: "ssnap-library-settings") { perform(.settings) }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            ActionTile(title: "Capture", symbol: "rectangle.dashed", store: store,
                       help: help("Capture an area or window", settings.captureAreaShortcut), id: "ssnap-library-capture") { perform(.captureArea) }
            ActionTile(title: "Full Screen", symbol: "display", store: store,
                       help: help("Capture the full screen", settings.captureScreenShortcut), id: "ssnap-library-capture-screen") { perform(.captureScreen) }
            ActionTile(title: "Record", symbol: "rectangle.dashed.badge.record", color: .red, store: store,
                       help: help("Record an area or window", settings.recordAreaShortcut), id: "ssnap-library-record") { perform(.recordArea) }
            ActionTile(title: "Record Screen", symbol: "menubar.dock.rectangle.badge.record", color: .red, store: store,
                       help: help("Record the full screen", settings.recordScreenShortcut), id: "ssnap-library-record-screen") { perform(.recordScreen) }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private var filterBar: some View {
        HStack(spacing: 4) {
            ForEach(LibraryFilter.allCases) { filter in
                let selected = store.filter == filter
                Button { store.filter = filter } label: {
                    Text(filter.title)
                        .font(.system(size: 11, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.primary : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.primary.opacity(selected ? 0.12 : 0)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier("ssnap-library-filter-\(filter.rawValue)")
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    private func help(_ text: String, _ shortcut: Shortcut?) -> String {
        shortcut.map { "\(text) (\($0.displayString))" } ?? text
    }

    @ViewBuilder
    private var list: some View {
        let sections = store.sections
        if sections.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: store.search.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(sections) { section in
                        Text(section.title)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 8)
                            .padding(.top, 8)
                            .padding(.bottom, 2)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(section.items) { LibraryRow(item: $0, store: store) }
                    }
                }
                .padding(6)
            }
            .accessibilityIdentifier("ssnap-library-list")
        }
    }

    private var emptyMessage: String {
        if !store.search.isEmpty { return "Nothing matches “\(store.search)”" }
        switch store.filter {
        case .all: return "No captures yet"
        case .screenshots: return "No screenshots yet"
        case .videos: return "No videos yet"
        }
    }

    private var footer: some View {
        let items = store.visibleItems
        let total = ByteCountFormatter.string(fromByteCount: Int64(items.reduce(0) { $0 + $1.size }), countStyle: .file)
        return HStack {
            Text("\(items.count) \(items.count == 1 ? "item" : "items") · \(total)")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
            Text("v\(Updater.currentVersion)")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .help("SSnap version")
                .accessibilityIdentifier("ssnap-library-version")
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("ssnap-library-quit")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }
}

enum LibraryAction {
    case captureArea, captureScreen, recordArea, recordScreen, openFolder, settings
}

private struct UpdateBanner: View {
    let release: Updater.Release
    @ObservedObject var updater: Updater

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "arrow.down.circle.fill").foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text("SSnap \(release.version) is available").font(.callout.weight(.medium))
                if case .failed(let message) = updater.state {
                    Text(message).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if updater.isBusy {
                ProgressView().controlSize(.small)
            } else {
                Button("Install") { updater.install() }
                    .controlSize(.small)
                    .accessibilityIdentifier("ssnap-library-install-update")
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(.tint.opacity(0.12)))
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
        .accessibilityIdentifier("ssnap-library-update-banner")
    }
}

private struct HeaderButton: View {
    let symbol: String
    let help: String
    let id: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.07)))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier(id)
    }
}

private struct ActionTile: View {
    let title: String
    let symbol: String
    /// nil uses the accent color.
    var color: Color?
    @ObservedObject var store: LibraryStore
    let help: String
    let id: String
    let action: () -> Void

    var body: some View {
        let hovered = store.hoveredAction == id
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 15, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(color.map(AnyShapeStyle.init) ?? AnyShapeStyle(.tint))
                    .frame(height: 18)
                Text(title)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(hovered ? Color.primary : Color.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(hovered ? 0.1 : 0.05)))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { store.hoveredAction = id } else if store.hoveredAction == id { store.hoveredAction = nil }
        }
        .help(help)
        .accessibilityIdentifier(id)
    }
}

private struct LibraryRow: View {
    let item: LibraryItem
    @ObservedObject var store: LibraryStore

    private var isHovered: Bool { store.hovered == item.url }

    /// AV1 on a Mac without an AV1 decoder can only be copied or moved.
    private var isPlayable: Bool { AV1Support.isPlayable || store.videoInfo[item.cacheKey]?.codec != "AV1" }
    private var buttonCount: CGFloat { item.isGIF || !isPlayable ? 3 : 4 }
    private var showsActions: Bool { isHovered && !store.isRecording(item) }

    // Hovering must never change the layout: the height is fixed and the buttons lie on top of the text, which fades out under them.
    var body: some View {
        HStack(spacing: 10) {
            thumbnail
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                status
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    if showsActions {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 24)
                        Color.clear.frame(width: RowButton.size * buttonCount + 2 * (buttonCount - 1))
                    }
                }
            }
        }
        .frame(height: 46)
        .overlay(alignment: .trailing) {
            if showsActions {
                HStack(spacing: 2) {
                    RowButton(symbol: store.copied == item.url ? "checkmark" : "doc.on.doc", help: "Copy", id: "ssnap-library-row-copy") { store.copy(item) }
                    if item.isVideo {
                        if isPlayable { RowButton(symbol: "photo.stack", help: "Save as GIF", id: "ssnap-library-row-gif") { GIFExporter.shared.export(item.url) } }
                    } else if !item.isGIF {
                        RowButton(symbol: "text.viewfinder", help: "Copy Text", id: "ssnap-library-row-text") { TextRecognizer.copyText(from: item.url) }
                    }
                    RowButton(symbol: "folder", help: "Show in Finder", id: "ssnap-library-row-reveal") { store.reveal(item) }
                    RowButton(symbol: "trash", help: "Move to Trash", id: "ssnap-library-row-delete", destructive: true) { store.delete(item) }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 10).fill(isHovered ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside {
                store.hovered = item.url
            } else {
                if store.hovered == item.url { store.hovered = nil }
                QuickPreview.shared.rowExited(item)
            }
        }
        .onTapGesture { store.open(item) }
        .onDrag {
            QuickPreview.shared.close()
            guard !store.isRecording(item) else { return NSItemProvider() }
            return NSItemProvider(contentsOf: LibraryStore.shareable(item.url)) ?? NSItemProvider()
        } preview: {
            thumbnailImage.frame(width: 96, height: 62).clipShape(RoundedRectangle(cornerRadius: 7))
        }
        .contextMenu {
            Button("Open") { store.open(item) }
            if !item.isGIF, isPlayable { Button("Edit") { store.edit(item) } }
            Button("Copy") { store.copy(item) }
            if item.isVideo {
                if isPlayable { Button("Save as GIF") { GIFExporter.shared.export(item.url) } }
            } else if !item.isGIF {
                Button("Copy Text") { TextRecognizer.copyText(from: item.url) }
            }
            Button("Show in Finder") { store.reveal(item) }
            Divider()
            Button("Move to Trash") { store.delete(item) }
        }
        .accessibilityIdentifier("ssnap-library-row")
    }

    @ViewBuilder
    private var thumbnailImage: some View {
        if let image = store.thumbnails[item.cacheKey] {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
        } else {
            Image(systemName: item.isVideo ? "film" : "photo").foregroundStyle(.tertiary)
        }
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08))
            thumbnailImage
        }
        .frame(width: 72, height: 46)
        .overlay(alignment: .bottomTrailing) {
            if item.isVideo {
                HStack(spacing: 3) {
                    Image(systemName: "play.fill").font(.system(size: 6.5, weight: .bold))
                    if let info = store.videoInfo[item.cacheKey] {
                        Text(Self.duration(info.duration)).font(.system(size: 9, weight: .semibold)).monospacedDigit()
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 4).fill(.black.opacity(0.65)))
                .padding(3)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { QuickPreview.shared.thumbnailEntered(item) } else { QuickPreview.shared.thumbnailExited() }
        }
    }

    @ViewBuilder
    private var status: some View {
        if store.isRecording(item) {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text("Recording…").font(.caption).foregroundStyle(.red)
            }
        } else if let progress = store.gifProgress(for: item) {
            VStack(alignment: .leading, spacing: 3) {
                RowProgress(value: progress)
                Text(progress > 0 ? "Making GIF…" : "Waiting to make GIF").font(.caption).foregroundStyle(.secondary)
            }
        } else if let progress = store.progress(for: item) {
            VStack(alignment: .leading, spacing: 3) {
                RowProgress(value: progress)
                Text(Transcoder.shared.isPaused ? "Compression paused while you work" : progress > 0 ? "Compressing… \(Int(progress * 100))%" : "Compressing…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            Text(details)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    /// The section header already says which day it was.
    private var details: String {
        let format = item.isVideo ? store.videoInfo[item.cacheKey]?.codec : item.url.pathExtension.uppercased()
        return [item.date.formatted(date: .omitted, time: .shortened), format,
                ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file)]
            .compactMap { $0 }
            .joined(separator: "  ·  ")
    }

    private static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }
}

/// The macOS 27 linear ProgressView ignores the tint and draws red.
private struct RowProgress: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.12))
                Capsule().fill(.tint).frame(width: geometry.size.width * min(1, max(0, value)))
            }
        }
        .frame(height: 4)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(value * 100))%")
    }
}

private struct RowButton: View {
    static let size: CGFloat = 26
    let symbol: String
    let help: String
    let id: String
    var destructive = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(destructive ? Color.red : Color.primary)
                .frame(width: Self.size, height: Self.size)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier(id)
    }
}
