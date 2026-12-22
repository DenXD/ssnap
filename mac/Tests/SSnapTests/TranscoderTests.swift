import AVFoundation
import SwiftUI
import XCTest
@testable import SSnap

final class TranscoderTests: XCTestCase {
    func testSummary() {
        func summary(_ files: [(Int, Int?)]) -> String {
            var results = Transcoder.Results()
            files.forEach { results.add(before: $0.0, after: $0.1) }
            return results.summary
        }
        let size = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        XCTAssertEqual(summary([(100, 100)]), "Already as small as it gets")
        XCTAssertEqual(summary([(100, nil)]), "Couldn't compress this capture")
        XCTAssertEqual(summary([(100, nil), (100, 100)]), "Couldn't compress 1 of 2 captures")
        XCTAssertEqual(summary([(42_000_000, 8_000_000)]), "Compressed: \(size(42_000_000)) → \(size(8_000_000))")
        XCTAssertEqual(summary([(5_000_000, 1_000_000), (3_000_000, 1_000_000), (9, 9), (7, nil)]),
                       "Compressed 2 captures: \(size(8_000_000)) → \(size(2_000_000)), 1 failed")
    }

    func testWhatCanBeCompressed() async throws {
        let folder = try temporaryFolder(self)
        let video = folder.appendingPathComponent("a.mp4"), broken = folder.appendingPathComponent("b.mp4"), mov = folder.appendingPathComponent("c.mov")
        try await Sample.record(to: video, length: 1)
        try Data("no video".utf8).write(to: broken)
        try FileManager.default.copyItem(at: video, to: mov)
        let (good, bad, other) = await (Transcoder.hasCompressibleTracks(video), Transcoder.hasCompressibleTracks(broken), Transcoder.hasCompressibleTracks(mov))
        XCTAssertTrue(good)
        XCTAssertFalse(bad)
        XCTAssertFalse(other)
        XCTAssertFalse(Transcoder.isCompressed(video))
        XCTAssertTrue(Transcoder.canCompressImage(URL(fileURLWithPath: "/x/a.png")))
        XCTAssertFalse(Transcoder.canCompressImage(URL(fileURLWithPath: "/x/a.gif")))
    }

    /// Set SSNAP_SNAPSHOT to a file to see how the thumbnail overlay looks.
    @MainActor
    func testThumbnailProgressDraws() throws {
        let states: [(Double?, Bool, Bool)] = [(nil, false, true), (0.07, false, true), (0.42, false, true), (0.42, true, true), (0.98, false, true), (0, false, false)]
        let view = HStack(spacing: 10) {
            ForEach(states.indices, id: \.self) { i in
                LinearGradient(colors: [.white, .orange, .green], startPoint: .top, endPoint: .bottom)
                    .overlay { ThumbnailProgress(value: states[i].0, isPaused: states[i].1, showsPercent: states[i].2) }
                    .frame(width: 72, height: 46)
                    .clipShape(RoundedRectangle(cornerRadius: 7))
            }
        }
        .padding(12)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        if let path = ProcessInfo.processInfo.environment["SSNAP_SNAPSHOT"] {
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
        }
        XCTAssertEqual(host.bounds.width, 72 * 6 + 10 * 5 + 24, accuracy: 1)
    }
}
