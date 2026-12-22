import AppKit
import Combine
import Security

/// Checks GitHub Releases for a newer SSnap, then downloads, verifies and installs it in place.
final class Updater: ObservableObject {
    static let shared = Updater()

    struct Release: Equatable {
        let version: String
        let page: URL
        let download: URL
    }

    enum State: Equatable {
        case idle, checking, upToDate, available, downloading, installing
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// The newer release, once one is found.
    @Published private(set) var release: Release?

    static let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    private static let latestURL = URL(string: "https://api.github.com/repos/DenXD/ssnap/releases/latest")!
    private var timer: Timer?

    var isBusy: Bool { [.checking, .downloading, .installing].contains(state) }

    /// Checks now and then once a day, while automatic checks are on.
    func start() {
        if AppSettings.shared.checkForUpdates { check() }
        timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { [weak self] _ in
            if AppSettings.shared.checkForUpdates { self?.check() }
        }
    }

    /// Background checks fail silently; checks the user asked for report the error.
    func check(userInitiated: Bool = false) {
        guard !isBusy else { return }
        state = .checking
        Task {
            do {
                let latest = try await Self.fetchLatest()
                await MainActor.run {
                    if let latest, Self.isNewer(latest.version, than: Self.currentVersion) {
                        self.release = latest
                        self.state = .available
                    } else {
                        self.release = nil
                        self.state = .upToDate
                    }
                }
            } catch {
                await MainActor.run {
                    self.state = userInitiated ? .failed(error.localizedDescription) : (self.release == nil ? .idle : .available)
                }
            }
        }
    }

    func install() {
        guard let release, !isBusy else { return }
        if let reason = Self.busyReason {
            state = .failed(reason)
            return
        }
        state = .downloading
        Task {
            do {
                let app = try await Self.download(release)
                try await MainActor.run {
                    // A recording may have started while the update was downloading.
                    if let reason = Self.busyReason { throw UpdateError.busy(reason) }
                    self.state = .installing
                    try Self.replaceRunningApp(with: app)
                    Self.relaunch()
                }
            } catch {
                await MainActor.run { self.state = .failed(error.localizedDescription) }
            }
        }
    }

    // MARK: - Steps

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadUrl: URL
        }
        let tagName: String
        let htmlUrl: URL
        let assets: [Asset]
    }

    private static func fetchLatest() async throws -> Release? {
        var request = URLRequest(url: latestURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.server }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let latest = try decoder.decode(GitHubRelease.self, from: data)
        guard let asset = latest.assets.first(where: { $0.name.hasSuffix(".zip") }) else { return nil }
        let version = latest.tagName.hasPrefix("v") ? String(latest.tagName.dropFirst()) : latest.tagName
        return Release(version: version, page: latest.htmlUrl, download: asset.browserDownloadUrl)
    }

    static func isNewer(_ version: String, than current: String) -> Bool {
        version.compare(current, options: .numeric) == .orderedDescending
    }

    /// Downloads and unpacks the release next to the running app (same volume, so it can be swapped in), then verifies it.
    private static func download(_ release: Release) async throws -> URL {
        let (zip, response) = try await URLSession.shared.download(from: release.download)
        defer { try? FileManager.default.removeItem(at: zip) }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw UpdateError.server }

        let dir = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                              appropriateFor: Bundle.main.bundleURL, create: true)
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        unzip.arguments = ["-x", "-k", zip.path, dir.path]
        try unzip.run()
        unzip.waitUntilExit()
        guard unzip.terminationStatus == 0,
              let app = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .first(where: { $0.pathExtension == "app" }) else { throw UpdateError.invalidArchive }
        try verify(app)
        return app
    }

    /// The update must be a newer SSnap that satisfies this copy's code signing requirement (same certificate),
    /// so macOS keeps the Screen Recording permission and nobody else can ship an update.
    private static func verify(_ app: URL) throws {
        guard let bundle = Bundle(url: app), bundle.bundleIdentifier == Bundle.main.bundleIdentifier,
              let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              isNewer(version, than: currentVersion) else { throw UpdateError.invalidArchive }

        var running: SecCode?
        var runningStatic: SecStaticCode?
        var requirement: SecRequirement?
        var update: SecStaticCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCopyStaticCode(running, [], &runningStatic) == errSecSuccess, let runningStatic,
              SecCodeCopyDesignatedRequirement(runningStatic, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &update) == errSecSuccess, let update,
              SecStaticCodeCheckValidity(update, [], requirement) == errSecSuccess else { throw UpdateError.signature }
    }

    private static func replaceRunningApp(with app: URL) throws {
        let current = Bundle.main.bundleURL
        // Gatekeeper runs quarantined apps from a read-only copy.
        guard !current.path.contains("/AppTranslocation/") else { throw UpdateError.translocated }
        _ = try FileManager.default.replaceItemAt(current, withItemAt: app)
    }

    /// Opens the new version once this process has exited.
    private static func relaunch() {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done; /usr/bin/open \"$0\"",
                           Bundle.main.bundlePath]
        try? shell.run()
        NSApp.terminate(nil)
    }

    private static var busyReason: String? {
        if ScreenRecorder.current != nil { return "Stop the recording first, then install the update." }
        if CaptureSession.current != nil { return "Finish the current capture first, then install the update." }
        if !GIFExporter.shared.progress.isEmpty { return "Wait for the GIF export to finish, then install the update." }
        if !Transcoder.shared.progress.isEmpty { return "Wait for background re-encoding to finish, then install the update." }
        return nil
    }

    private enum UpdateError: LocalizedError {
        case server, invalidArchive, signature, translocated
        case busy(String)

        var errorDescription: String? {
            switch self {
            case .server: "Couldn't reach GitHub. Try again later."
            case .invalidArchive: "The download isn't a newer version of SSnap."
            case .signature: "The update isn't signed with the same certificate as this copy of SSnap."
            case .translocated: "Move SSnap to the Applications folder, open it from there and try again."
            case .busy(let reason): reason
            }
        }
    }
}
