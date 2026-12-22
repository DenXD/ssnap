import AppKit
import XCTest
@testable import SSnap

final class CleanerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func capture(_ name: String, days: Double, size: Int = 1) -> Cleaner.Capture {
        Cleaner.Capture(url: URL(fileURLWithPath: "/\(name)"), date: now.addingTimeInterval(-days * 86_400), size: size)
    }
    private func names(_ captures: [Cleaner.Capture]) -> [String] { captures.map(\.url.lastPathComponent) }

    func testOnlyNamesSSnapGives() {
        let isCapture = { (name: String, prefix: String) in Cleaner.isCapture(URL(fileURLWithPath: "/x/\(name)"), prefix: prefix) }
        XCTAssertTrue(isCapture("SSnap 2026-12-22 at 14.05.33.png", "SSnap"))
        XCTAssertTrue(isCapture("SSnap 2026-12-22 at 14.05.33 (2).mp4", " SSnap "))
        XCTAssertTrue(isCapture("2026-12-22 at 14.05.33.png", ""))
        XCTAssertFalse(isCapture("Screenshot 2026-12-22 at 14.05.33.png", "SSnap"))
        XCTAssertFalse(isCapture("Screenshot 2026-12-22 at 14.05.33.png", ""))
        XCTAssertFalse(isCapture("SSnap logo.png", "SSnap"))
        XCTAssertFalse(isCapture("SSnap 2026-12-22 at 14.05.33 final.png", "SSnap"))
    }

    func testAgeAndSize() {
        let captures = [capture("new", days: 0.5, size: 50), capture("week", days: 7.5, size: 30), capture("month", days: 31, size: 40), capture("two", days: 2, size: 10)]
        XCTAssertEqual(names(Cleaner.expired(captures, age: .never, limit: nil, now: now)), [])
        XCTAssertEqual(names(Cleaner.expired(captures, age: .month, limit: nil, now: now)), ["month"])
        XCTAssertEqual(names(Cleaner.expired(captures, age: .never, limit: 95, now: now)), ["month"])
        XCTAssertEqual(names(Cleaner.expired(captures, age: .month, limit: 60, now: now)), ["month", "week"])
        // Today's captures stay even over the limit.
        XCTAssertEqual(names(Cleaner.expired(captures, age: .never, limit: 5, now: now)), ["month", "week", "two"])
    }
}

final class TextIndexTests: XCTestCase {
    func testSnippet() {
        let text = "one two three four five six Invoice 42 seven eight nine ten eleven twelve thirteen fourteen"
        XCTAssertEqual(TextIndex.snippet(of: "invoice", in: text), "…e four five six Invoice 42 seven eight nine ten eleven twelve t…")
        XCTAssertEqual(TextIndex.snippet(of: "one", in: "one"), "one")
        XCTAssertNil(TextIndex.snippet(of: "nope", in: text))
    }

    func testReadsNewScreenshotsAndForgetsDeletedOnes() async throws {
        let folder = try temporaryFolder(self)
        for name in ["a.png", "b.png", "broken.png", "video.mp4"] { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let file = folder.appendingPathComponent("index/text.json")
        let index = TextIndex(file: file) { $0.lastPathComponent == "broken.png" ? nil : "text of \($0.lastPathComponent)" }
        let items = LibraryStore.list(folder)
        XCTAssertEqual(items.count, 4)
        await MainActor.run { index.update(items, isEnabled: true) }
        for _ in 0..<50 where await MainActor.run(body: { index.texts.count }) < 2 || !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        let texts = await MainActor.run { index.texts }
        XCTAssertEqual(texts.values.sorted(), ["text of a.png", "text of b.png"])
        XCTAssertEqual(TextIndex(file: file).texts, texts)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)

        let left = items.filter { $0.title == "b" }
        await MainActor.run { index.update(left, isEnabled: true) }
        let remaining = await MainActor.run { index.texts }
        XCTAssertEqual(Array(remaining.values), ["text of b.png"])
        await MainActor.run { index.update(items, isEnabled: false) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}

/// Slow the first time: macOS prepares the text model for every new program.
final class TextRecognizerTests: XCTestCase {
    func testReadsText() throws {
        let url = try temporaryFolder(self).appendingPathComponent("a.png")
        let image = NSImage(size: CGSize(width: 600, height: 120), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            NSAttributedString(string: "Quarterly invoice 4217", attributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
                .draw(at: CGPoint(x: 20, y: 30))
            return true
        }
        try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation))?.representation(using: .png, properties: [:])).write(to: url)
        XCTAssertEqual(TextIndex.recognize(url), "Quarterly invoice 4217")
    }
}

final class ImageTests: XCTestCase {
    private func image() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB)), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(.white)
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for i in 0..<14 {
            NSAttributedString(string: "Line \(i): settings, windows and other text", attributes: [.font: NSFont.systemFont(ofSize: 14)])
                .draw(at: CGPoint(x: 10, y: 10 + i * 20))
        }
        NSGraphicsContext.restoreGraphicsState()
        return try XCTUnwrap(context.makeImage())
    }

    /// Compressed screenshots replace the originals, so not one pixel may change.
    func testAutomaticCompressionIsExactForInterfaces() async throws {
        let folder = try temporaryFolder(self)
        let input = folder.appendingPathComponent("a.png"), output = folder.appendingPathComponent("b")
        let image = try image()
        try XCTUnwrap(Exporter.encode(image, as: .png, scale: 2)).write(to: input)
        let arguments = ImageCompressor.arguments(input: input, output: output, mode: .automatic, quality: 0.8, source: nil,
                                                  sourceOutput: folder.appendingPathComponent("c"), copyOf: nil)
        try await XCTUnwrap(ImageCompressor.work(for: arguments))()
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(output as CFURL, nil))
        let result = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "org.webmproject.webp")
        XCTAssertEqual(try XCTUnwrap(Pixels(result)), try XCTUnwrap(Pixels(image)))
    }

    func testUniqueName() throws {
        let folder = try temporaryFolder(self)
        let name = Exporter.uniqueName(prefix: " a/b ", ext: "png", in: folder)
        XCTAssertTrue(name.hasPrefix("a-b 20"))
        XCTAssertTrue(Cleaner.isCapture(folder.appendingPathComponent("\(name).png"), prefix: " a/b "))
    }
}

final class UpdaterTests: XCTestCase {
    func testVersions() {
        XCTAssertTrue(Updater.isNewer("0.10.0", than: "0.9.1"))
        XCTAssertTrue(Updater.isNewer("1.0.0", than: "0.9.9"))
        XCTAssertFalse(Updater.isNewer("0.5.1", than: "0.5.1"))
        XCTAssertFalse(Updater.isNewer("0.5.0", than: "0.5.1"))
    }

    func testRefusesOtherApps() {
        XCTAssertThrowsError(try Updater.verify(URL(fileURLWithPath: "/System/Applications/Calculator.app")))
    }
}

final class MenuBarClicksTests: XCTestCase {
    private func actions(_ clicks: [(Double, Bool)]) -> [MenuBarClicks.Action] {
        var state = MenuBarClicks(interval: 0.5)
        return clicks.map { state.click(at: Date(timeIntervalSince1970: 1000 + $0.0), isBusy: $0.1) }
    }

    func testClicks() {
        XCTAssertEqual(actions([(0, false), (2, false)]), [.openPanel, .openPanel])
        XCTAssertEqual(actions([(0, false), (0.2, false)]), [.openPanel, .recordEverything])
        // A triple click doesn't stop what it just started, a later click does.
        XCTAssertEqual(actions([(0, false), (0.2, false), (0.4, true), (3, true)]), [.openPanel, .recordEverything, .nothing, .stop])
        // Stopping with a double-click doesn't open the panel or start again.
        XCTAssertEqual(actions([(0, true), (0.2, false), (2, false)]), [.stop, .nothing, .openPanel])
    }

    /// macOS 27 closes the open panel instead of sending the second click.
    func testSecondClickClosesPanel() {
        let at = { Date(timeIntervalSince1970: 1000 + $0) }
        var state = MenuBarClicks(interval: 0.5)
        XCTAssertEqual(state.click(at: at(0), isBusy: false), .openPanel)
        XCTAssertTrue(state.panelClosed(at: at(0.4)))
        // Older systems send the click as well. It must not start a second recording or stop the first.
        XCTAssertFalse(state.panelClosed(at: at(0.41)))
        XCTAssertEqual(state.click(at: at(0.45), isBusy: true), .nothing)
        XCTAssertEqual(state.click(at: at(3), isBusy: true), .stop)
        // Opened and closed with two slow clicks.
        XCTAssertEqual(state.click(at: at(10), isBusy: false), .openPanel)
        XCTAssertFalse(state.panelClosed(at: at(11)))
        // A click that closes the panel is not a double-click by itself.
        XCTAssertEqual(state.click(at: at(11.1), isBusy: false, isPanelShown: true), .closePanel)
        XCTAssertFalse(state.panelClosed(at: at(11.1)))
        XCTAssertEqual(state.click(at: at(11.3), isBusy: false, isPanelShown: true), .recordEverything)
    }

    func testOptionClick() {
        let at = { Date(timeIntervalSince1970: 1000 + $0) }
        var state = MenuBarClicks(interval: 0.5)
        XCTAssertEqual(state.click(at: at(0), isBusy: false, isOptionDown: true), .recordEverything)
        // The second click of an ⌥-double-click doesn't stop it.
        XCTAssertEqual(state.click(at: at(0.2), isBusy: true, isOptionDown: true), .nothing)
        XCTAssertEqual(state.click(at: at(2), isBusy: true, isOptionDown: true), .stop)
    }
}
