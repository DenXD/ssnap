import AVFoundation
import XCTest
@testable import SSnap

final class VideoTests: XCTestCase {
    func testKeptRanges() {
        let kept = { (cuts: [VideoCut]) in VideoCut.kept(from: 1, to: 9, cuts: cuts) }
        XCTAssertEqual(kept([]), [VideoCut(start: 1, end: 9)])
        XCTAssertEqual(kept([VideoCut(start: 6, end: 7), VideoCut(start: 2, end: 3)]),
                       [VideoCut(start: 1, end: 2), VideoCut(start: 3, end: 6), VideoCut(start: 7, end: 9)])
        XCTAssertEqual(kept([VideoCut(start: 0, end: 4), VideoCut(start: 3, end: 5), VideoCut(start: 8, end: 12)]), [VideoCut(start: 5, end: 8)])
        XCTAssertEqual(kept([VideoCut(start: 0, end: 10)]), [])
    }

    func testProjectFromBeforeCutsStillOpens() throws {
        let json = #"{"schemaVersion":1,"createdAt":"2026-12-19T10:00:00Z","video":"a.mp4","source":"Projects/a-source.mp4","scale":1,"canvasSize":[320,180],"trimStart":0,"trimEnd":5,"annotations":[]}"#
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let project = try decoder.decode(VideoProjectFile.self, from: Data(json.utf8))
        XCTAssertNil(project.cuts)
        XCTAssertNil(project.sound)
    }

    /// Dark, then bright with a tone, then dark. Cutting out most of the first part moves the rest forward, sound included.
    func testExportLeavesOutCuts() async throws {
        let folder = try temporaryFolder(self)
        let source = folder.appendingPathComponent("a.mp4"), output = folder.appendingPathComponent("b.mp4")
        try await Sample.record(to: source, length: 8, tone: 4..<6) { (4..<6).contains($0) ? 220 : 30 }
        let ranges = VideoCut.kept(from: 0, to: 7, cuts: [VideoCut(start: 1, end: 3)])
            .map { CMTimeRange(start: seconds($0.start), end: seconds($0.end)) }
        try await VideoEditorView.export(AVURLAsset(url: source), to: output, ranges: ranges, renderer: VideoAnnotationRenderer(canvasSize: Sample.size),
                                         codec: .h264, quality: 0.8, frameRate: 30)
        let duration = try await Sample.duration(of: output)
        XCTAssertEqual(duration, 5, accuracy: 0.1)
        let (before, during, after) = try await (Sample.brightness(of: output, at: 1.8), Sample.brightness(of: output, at: 2.2), Sample.brightness(of: output, at: 4.2))
        XCTAssertLessThan(before, 80)
        XCTAssertGreaterThan(during, 170)
        XCTAssertLessThan(after, 80)
        let loudness = try await Sample.loudness(of: output)
        XCTAssertEqual(Double(loudness.firstIndex { $0 > 0.2 } ?? -9), 20, accuracy: 1)
        XCTAssertEqual(Double(loudness.lastIndex { $0 > 0.2 } ?? -9), 39, accuracy: 1)
    }

    func testCompressionKeepsTheSound() async throws {
        for mode in [VideoReencode.av1, .hevc] {
            let folder = try temporaryFolder(self)
            let source = folder.appendingPathComponent("a.mp4"), output = folder.appendingPathComponent("b.mp4")
            try await Sample.record(to: source, length: 4, tone: 1..<2)
            let arguments = VideoCompressor.arguments(input: source, output: output, mode: mode, quality: 0.65, speed: .fast)
            try await XCTUnwrap(VideoCompressor.work(for: arguments))()
            let (before, after) = try await (Sample.loudness(of: source), Sample.loudness(of: output))
            XCTAssertEqual(before.count, after.count, "\(mode)")
            for (a, b) in zip(before, after) { XCTAssertEqual(a, b, accuracy: 0.0001, "\(mode)") }
            XCTAssertEqual(after.firstIndex { $0 > 0.2 }, 10)
            let duration = try await Sample.duration(of: output)
            XCTAssertEqual(duration, 4, accuracy: 0.1)
        }
    }

    func testCompressionWithoutSound() async throws {
        let folder = try temporaryFolder(self)
        let source = folder.appendingPathComponent("a.mp4"), output = folder.appendingPathComponent("b.mp4")
        try await Sample.record(to: source, length: 2, sources: [])
        let arguments = VideoCompressor.arguments(input: source, output: output, mode: .av1, quality: 0.65, speed: .fast)
        try await XCTUnwrap(VideoCompressor.work(for: arguments))()
        let tracks = try await AVURLAsset(url: output).load(.tracks)
        XCTAssertEqual(tracks.map(\.mediaType), [.video])
    }
}
