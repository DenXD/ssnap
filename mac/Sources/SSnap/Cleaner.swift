import AppKit

/// Moves old captures to the Trash, when that is turned on in Settings.
final class Cleaner {
    static let shared = Cleaner()

    struct Capture: Equatable {
        var url: URL
        var date: Date
        /// Including its editable project.
        var size: Int
    }

    private static let interval: TimeInterval = 60 * 60
    /// Captures this new always stay, whatever their size.
    static let grace: TimeInterval = 24 * 60 * 60
    private var timer: Timer?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in self?.clean() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.clean() }
    }

    /// What the current settings would move to the Trash now.
    func expired() -> [Capture] {
        let settings = AppSettings.shared
        guard settings.cleanupAge != .never || settings.cleanupSize != .unlimited else { return [] }
        let captures = LibraryStore.list(settings.saveDirectory)
            .filter { Self.isCapture($0.url, prefix: settings.fileNamePrefix) }
            .map { item in
                let related = LibraryStore.projectFiles(of: item.url)
                    .reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) }
                return Capture(url: item.url, date: item.date, size: item.size + related)
            }
        return Self.expired(captures, age: settings.cleanupAge, limit: settings.cleanupSize.bytes, now: Date())
    }

    func clean() {
        let files = expired().map(\.url).filter { url in
            !MediaWindowController.shared.isEditing(url) && ScreenRecorder.current?.url != url
                && Transcoder.shared.progress[url] == nil && GIFExporter.shared.progress[url] == nil
        }
        guard !files.isEmpty else { return }
        NSWorkspace.shared.recycle(files + files.flatMap(LibraryStore.projectFiles)) { _, _ in
            DispatchQueue.main.async { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
        }
    }

    /// The captures folder can hold other files too, for example when it is the Desktop. Only names SSnap gives count.
    static func isCapture(_ url: URL, prefix: String) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent
        let start = Exporter.cleanPrefix(prefix)
        let pattern = "^" + (start.isEmpty ? "" : NSRegularExpression.escapedPattern(for: start) + " ")
            + #"\d{4}-\d{2}-\d{2} at \d{2}\.\d{2}\.\d{2}( \(\d+\))*$"#
        return name.range(of: pattern, options: .regularExpression) != nil
    }

    /// Too old, or the oldest ones over the size limit.
    static func expired(_ captures: [Capture], age: CleanupAge, limit: Int?, now: Date) -> [Capture] {
        let oldEnough = { (capture: Capture, seconds: TimeInterval) in now.timeIntervalSince(capture.date) > seconds }
        var result: [Capture] = [], kept: [Capture] = []
        for capture in captures.sorted(by: { $0.date < $1.date }) {
            if age != .never, oldEnough(capture, TimeInterval(age.rawValue) * 24 * 60 * 60) { result.append(capture) } else { kept.append(capture) }
        }
        guard let limit else { return result }
        var total = kept.reduce(0) { $0 + $1.size }
        for capture in kept where total > limit && oldEnough(capture, grace) {
            result.append(capture)
            total -= capture.size
        }
        return result
    }
}
