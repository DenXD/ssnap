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

    var id: URL { url }
    var title: String { url.deletingPathExtension().lastPathComponent }
    /// Changes when the file is replaced (re-encoded), so cached thumbnails and info are refreshed.
    var cacheKey: String { "\(url.path)|\(date.timeIntervalSince1970)|\(size)" }
}

struct VideoInfo {
    var duration: Double
    var codec: String
}

/// Recent captures in the save folder, plus thumbnails, video info and re-encoding progress.
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "avif"]
    static let videoExtensions: Set<String> = ["mp4", "mov"]

    @Published private(set) var items: [LibraryItem] = []
    @Published private(set) var thumbnails: [String: NSImage] = [:]
    @Published private(set) var videoInfo: [String: VideoInfo] = [:]
    @Published var search = ""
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
        Transcoder.shared.objectWillChange
            .sink { [weak self] in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    var visibleItems: [LibraryItem] {
        let query = search.trimmingCharacters(in: .whitespaces)
        return query.isEmpty ? items : items.filter { $0.title.localizedCaseInsensitiveContains(query) }
    }

    func progress(for item: LibraryItem) -> Double? { Transcoder.shared.progress[item.url] }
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
            self?.videoInfo[key] = VideoInfo(duration: duration.seconds, codec: codec)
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

    /// Copies the file itself; images also go on the clipboard as PNG/TIFF so they paste into apps that take pixels.
    func copy(_ item: LibraryItem) {
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(item.url.absoluteString, forType: .fileURL)
        if !item.isVideo, let image = NSImage(contentsOf: item.url), let tiff = image.tiffRepresentation {
            pasteboardItem.setData(tiff, forType: .tiff)
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                pasteboardItem.setData(png, forType: .png)
            }
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([pasteboardItem])
        copied = item.url
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.copied == item.url { self?.copied = nil }
        }
    }

    /// Moves the file, and its editable project if any, to the Trash.
    func delete(_ item: LibraryItem) {
        let projects = item.url.deletingLastPathComponent().appendingPathComponent("Projects", isDirectory: true)
        let name = item.title
        let related = ["\(name).json", "\(name)-source.png", "\(name).video.json", "\(name)-source.mp4", "\(name)-source.mov"]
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
            Divider()
            list
            Divider()
            footer
        }
        .frame(width: 380, height: 580)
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
            ActionTile(title: "Record", symbol: "rectangle.dashed.badge.record", store: store,
                       help: help("Record an area or window", settings.recordAreaShortcut), id: "ssnap-library-record") { perform(.recordArea) }
            ActionTile(title: "Record Screen", symbol: "menubar.dock.rectangle.badge.record", store: store,
                       help: help("Record the full screen", settings.recordScreenShortcut), id: "ssnap-library-record-screen") { perform(.recordScreen) }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func help(_ text: String, _ shortcut: Shortcut?) -> String {
        shortcut.map { "\(text) (\($0.displayString))" } ?? text
    }

    @ViewBuilder
    private var list: some View {
        let items = store.visibleItems
        if items.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: store.search.isEmpty ? "photo.on.rectangle.angled" : "magnifyingglass")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(store.search.isEmpty ? "No captures yet" : "Nothing matches “\(store.search)”")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(items) { LibraryRow(item: $0, store: store) }
                }
                .padding(6)
            }
            .accessibilityIdentifier("ssnap-library-list")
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
                .buttonStyle(.borderless)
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
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.1)))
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
            Spacer(minLength: 4)
            if isHovered && !store.isRecording(item) {
                HStack(spacing: 2) {
                    RowButton(symbol: store.copied == item.url ? "checkmark" : "doc.on.doc", help: "Copy", id: "ssnap-library-row-copy") { store.copy(item) }
                    RowButton(symbol: "folder", help: "Show in Finder", id: "ssnap-library-row-reveal") { store.reveal(item) }
                    RowButton(symbol: "trash", help: "Move to Trash", id: "ssnap-library-row-delete", destructive: true) { store.delete(item) }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(isHovered ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { store.hovered = item.url } else if store.hovered == item.url { store.hovered = nil }
        }
        .onTapGesture { store.open(item) }
        .contextMenu {
            Button("Open") { store.open(item) }
            Button("Edit") { store.edit(item) }
            Button("Copy") { store.copy(item) }
            Button("Show in Finder") { store.reveal(item) }
            Divider()
            Button("Move to Trash") { store.delete(item) }
        }
        .accessibilityIdentifier("ssnap-library-row")
    }

    private var thumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08))
            if let image = store.thumbnails[item.cacheKey] {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: item.isVideo ? "film" : "photo").foregroundStyle(.tertiary)
            }
            if item.isVideo {
                Image(systemName: "play.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.black.opacity(0.55)))
            }
        }
        .frame(width: 64, height: 42)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5))
    }

    @ViewBuilder
    private var status: some View {
        if store.isRecording(item) {
            HStack(spacing: 5) {
                Circle().fill(.red).frame(width: 7, height: 7)
                Text("Recording…").font(.caption).foregroundStyle(.red)
            }
        } else if let progress = store.progress(for: item) {
            VStack(alignment: .leading, spacing: 3) {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .tint(.accentColor)
                Text(progress > 0 ? "Optimizing… \(Int(progress * 100))%" : "Waiting to optimize")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } else {
            HStack(spacing: 5) {
                Text(Self.date(item.date))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let info = store.videoInfo[item.cacheKey] {
                    Chip(text: Self.duration(info.duration))
                    Chip(text: info.codec)
                } else if !item.isVideo {
                    Chip(text: item.url.pathExtension.uppercased())
                }
                Chip(text: ByteCountFormatter.string(fromByteCount: Int64(item.size), countStyle: .file))
            }
        }
    }

    private static func date(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        let sameYear = calendar.isDate(date, equalTo: Date(), toGranularity: .year)
        return date.formatted(sameYear ? .dateTime.month(.abbreviated).day() : .dateTime.year().month(.abbreviated).day())
    }

    private static func duration(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return s < 60 ? "\(s) sec" : String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct Chip: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.08)))
    }
}

private struct RowButton: View {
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
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityIdentifier(id)
    }
}
