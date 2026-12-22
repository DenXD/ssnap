import AVFoundation
import XCTest
@testable import SSnap

/// System sound from 1 to 3 s at 0.5, voice from 2 to 4 s at 0.25, so they overlap from 2 to 3 s.
final class SoundTrackTests: XCTestCase {
    private func record(_ sources: Set<AudioMixer.Source> = [.system, .microphone]) async throws -> URL {
        let url = try temporaryFolder(self).appendingPathComponent("a.mp4")
        try await Sample.record(to: url, length: 5, sources: sources, tone: 1..<3, voice: 2..<4)
        return url
    }

    /// Loudness in the middle of each second.
    private func seconds(of url: URL, track: Int = 0) async throws -> [Float] {
        let loudness = try await Sample.loudness(of: url, track: track)
        return (0..<5).map { loudness.indices.contains($0 * 10 + 5) ? loudness[$0 * 10 + 5] : 0 }
    }

    private func assertEqual(_ a: [Float], _ b: [Float], _ message: String = "", line: UInt = #line) {
        XCTAssertEqual(a.count, b.count, message, line: line)
        for (a, b) in zip(a, b) { XCTAssertEqual(a, b, accuracy: 0.05, message, line: line) }
    }

    private func assertSeparate(_ url: URL, _ message: String = "", line: UInt = #line) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        var enabled: [Bool] = []
        for track in tracks { enabled.append(try await track.load(.isEnabled)) }
        XCTAssertEqual(enabled, [true, false, false], message, line: line)
        let sources = try await SoundChannel.load(from: asset).map(\.source)
        XCTAssertEqual(sources, [.system, .microphone], message, line: line)
        let (system, voice) = try await (seconds(of: url, track: 1), seconds(of: url, track: 2))
        assertEqual(system, [0, 0.5, 0.5, 0, 0], message, line: line)
        assertEqual(voice, [0, 0, 0.25, 0.25, 0], message, line: line)
    }

    private func export(_ url: URL, _ levels: [String: SoundLevel], ranges: [Range<Double>] = [0..<5]) async throws -> URL {
        let output = url.deletingLastPathComponent().appendingPathComponent("b-\(UUID().uuidString).mp4")
        try await VideoEditorView.export(AVURLAsset(url: url), to: output,
                                         ranges: ranges.map { CMTimeRange(start: SSnapTests.seconds($0.lowerBound), end: SSnapTests.seconds($0.upperBound)) },
                                         sound: levels, renderer: VideoAnnotationRenderer(canvasSize: Sample.size), codec: .h264, quality: 0.8, frameRate: 30)
        return output
    }

    func testRecordsTheMixAndEachSource() async throws {
        let url = try await record()
        try await assertSeparate(url)
        let mix = try await Sample.loudness(of: url)
        XCTAssertGreaterThan(mix[25], 0.6)
        XCTAssertEqual(mix[35], 0.25, accuracy: 0.05)
    }

    func testOneSourceIsOneTrack() async throws {
        let url = try await record([.microphone])
        let asset = AVURLAsset(url: url)
        let (count, sources) = try await (asset.loadTracks(withMediaType: .audio).count, SoundChannel.load(from: asset).map(\.source))
        XCTAssertEqual(count, 1)
        XCTAssertEqual(sources, [.microphone])
        let voice = try await seconds(of: url)
        assertEqual(voice, [0, 0, 0.25, 0.25, 0])
    }

    func testCompressionAndRepairKeepTheTracks() async throws {
        let url = try await record()
        let compressed = url.deletingLastPathComponent().appendingPathComponent("c.mp4")
        let arguments = VideoCompressor.arguments(input: url, output: compressed, mode: .hevc, quality: 0.65, speed: .fast)
        try await XCTUnwrap(VideoCompressor.work(for: arguments))()
        try await assertSeparate(compressed, "compressed")
        let isCompressible = await Transcoder.hasCompressibleTracks(url)
        XCTAssertTrue(isCompressible)
        let isRepaired = await RecordingRecovery.repair(url)
        XCTAssertTrue(isRepaired)
        try await assertSeparate(url, "repaired")
    }

    func testEditorTurnsSourcesOffAndDown() async throws {
        let url = try await record()
        let withoutVoice = try await export(url, ["microphone": SoundLevel(isOn: false)])
        let withoutSystem = try await export(url, ["system": SoundLevel(isOn: false)])
        let quiet = try await export(url, ["system": SoundLevel(volume: 0.2), "microphone": SoundLevel(isOn: false)])
        let silent = try await export(url, ["system": SoundLevel(isOn: false), "microphone": SoundLevel(volume: 0)])
        let (a, b, c) = try await (seconds(of: withoutVoice), seconds(of: withoutSystem), seconds(of: quiet))
        assertEqual(a, [0, 0.5, 0.5, 0, 0])
        assertEqual(b, [0, 0, 0.25, 0.25, 0])
        assertEqual(c, [0, 0.1, 0.1, 0, 0])
        // What was turned off must not be hidden in the file.
        let (kept, none) = try await (AVURLAsset(url: withoutVoice).loadTracks(withMediaType: .audio).count, AVURLAsset(url: silent).load(.tracks).map(\.mediaType))
        XCTAssertEqual(kept, 1)
        XCTAssertEqual(none, [.video])
    }

    func testCutsMoveBothSources() async throws {
        let output = try await export(record(), [:], ranges: [0..<1, 2..<5])
        let loudness = try await seconds(of: output)
        XCTAssertGreaterThan(loudness[1], 0.6)
        assertEqual([loudness[0], loudness[2], loudness[3]], [0, 0.25, 0])
    }
}
