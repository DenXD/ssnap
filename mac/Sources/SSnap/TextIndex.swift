import AppKit
import Combine

/// The text in every screenshot, so the library can be searched by it. Read by Vision on this Mac, one screenshot at
/// a time in the background, and kept in Application Support. Use from the main thread.
final class TextIndex: ObservableObject {
    static let shared = TextIndex(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SSnap/text-index.json"))

    @Published private(set) var texts: [String: String] = [:]

    private let file: URL
    private let read: @Sendable (URL) -> String?
    private var isWorking = false
    /// Couldn't be read; tried again after the next start.
    private var unreadable = Set<String>()
    private var queue: [LibraryItem] = []

    /// `read` returns the text in an image, or nil if the file can't be read.
    init(file: URL, read: @escaping @Sendable (URL) -> String? = TextIndex.recognize) {
        self.file = file
        self.read = read
        texts = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// Stays the same when compression changes the file type, and changes when the screenshot is edited.
    static func key(_ item: LibraryItem) -> String { "\(item.title)|\(Int(item.date.timeIntervalSince1970))" }

    func text(for item: LibraryItem) -> String? { texts[Self.key(item)] }

    /// Brings the index in line with the library: forgets what is gone and reads what is new.
    func update(_ items: [LibraryItem], isEnabled: Bool) {
        guard isEnabled else {
            queue = []
            if !texts.isEmpty { texts = [:] }
            try? FileManager.default.removeItem(at: file)
            return
        }
        let screenshots = items.filter { !$0.isVideo && !$0.isGIF }
        let keys = Set(screenshots.map(Self.key))
        if texts.keys.contains(where: { !keys.contains($0) }) {
            texts = texts.filter { keys.contains($0.key) }
            save()
        }
        queue = screenshots.filter { texts[Self.key($0)] == nil && !unreadable.contains(Self.key($0)) }
        readNext()
    }

    private func readNext() {
        // Recording needs the Mac's full attention. The library reloads when it ends, which continues here.
        guard !isWorking, ScreenRecorder.current == nil, !queue.isEmpty else { return }
        isWorking = true
        let item = queue.removeFirst()
        Task.detached(priority: .background) { [read] in
            let text = read(item.url)
            await MainActor.run {
                self.isWorking = false
                if !AppSettings.shared.searchText { return }
                if let text { self.texts[Self.key(item)] = text } else { self.unreadable.insert(Self.key(item)) }
                if self.queue.isEmpty || self.texts.count % 20 == 0 { self.save() }
                self.readNext()
            }
        }
    }

    @Sendable static func recognize(_ url: URL) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return (try? TextRecognizer.recognize(image))?.joined(separator: " ")
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(texts) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Screenshots can hold private things, so only this user may read the file.
        guard (try? data.write(to: file, options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    /// The match with a few words around it, for the list.
    static func snippet(of query: String, in text: String) -> String? {
        guard let match = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: .current) else { return nil }
        let start = text.index(match.lowerBound, offsetBy: -16, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 40, limitedBy: text.endIndex) ?? text.endIndex
        return (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
    }
}
