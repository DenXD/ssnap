import AVFoundation
import XCTest
@testable import SSnap

final class AudioMixerTests: XCTestCase {
    private func constant(_ value: Float, _ frames: Int) -> [Float] { [Float](repeating: value, count: frames * 2) }

    func testAddsSourcesAndFillsGapsWithSilence() {
        var mixer = AudioMixer(start: 1000)
        mixer.add(constant(0.25, 100), from: .system, at: 1000)
        mixer.add(constant(0.5, 100), from: .microphone, at: 1050)
        let mix = mixer.take(until: 1200)
        XCTAssertEqual(mix.count, 400)
        XCTAssertEqual(mix[0], 0.25)
        XCTAssertEqual(mix[60 * 2], 0.75)
        XCTAssertEqual(mix[120 * 2 + 1], 0.5)
        XCTAssertEqual(mix[180 * 2], 0)
        XCTAssertEqual(mixer.position, 1200)
    }

    func testSmallJitterLeavesNoGapAndNoOverlap() {
        var mixer = AudioMixer(start: 0)
        mixer.add(constant(0.5, 480), from: .system, at: 0)
        mixer.add(constant(0.5, 480), from: .system, at: 483)
        mixer.add(constant(0.5, 480), from: .system, at: 955)
        XCTAssertEqual(mixer.take(until: 1440), constant(0.5, 1440))
    }

    func testDropsWhatIsTooLateOrAlreadyThere() {
        var mixer = AudioMixer(start: 0)
        mixer.add(constant(0.5, 5000), from: .system, at: 0)
        // Far behind what this source sent before.
        mixer.add(constant(0.5, 5000), from: .system, at: 1000)
        XCTAssertEqual(mixer.take(until: 6000), constant(0.5, 6000))
        mixer.add(constant(0.5, 100), from: .microphone, at: 5000)
        XCTAssertEqual(mixer.take(until: 6100), constant(0, 100))
    }

    func testNeverClips() {
        var mixer = AudioMixer(start: 0)
        mixer.add(constant(0.9, 10), from: .system, at: 0)
        mixer.add(constant(0.9, 10), from: .microphone, at: 0)
        XCTAssertEqual(mixer.take(until: 10), constant(1, 10))
    }

    func testMonoGoesToBothSides() throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3)!
        pcm.frameLength = 3
        for i in 0..<3 { pcm.floatChannelData![0][i] = Float(i) / 10 }
        var buffer: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: 3, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                             sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &buffer)
        CMSampleBufferSetDataBufferFromAudioBufferList(buffer!, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
                                                       bufferList: pcm.audioBufferList)
        XCTAssertEqual(AudioSamples.stereo(buffer!), [0, 0, 0.1, 0.1, 0.2, 0.2])
    }
}

final class RecordingTests: XCTestCase {
    func testClockLeavesOutPauses() {
        var clock = RecordingClock()
        clock.begin(at: seconds(10))
        clock.pause(at: seconds(12))
        XCTAssertEqual(clock.elapsed(at: seconds(15)), 2, accuracy: 0.001)
        XCTAssertFalse(clock.includes(seconds(13)))
        clock.resume(at: seconds(16))
        XCTAssertFalse(clock.includes(seconds(15)))
        XCTAssertTrue(clock.includes(seconds(17)))
        XCTAssertEqual(clock.elapsed(at: seconds(17)), 3, accuracy: 0.001)
    }

    func testSoundIsInSyncWithThePicture() async throws {
        let url = try temporaryFolder(self).appendingPathComponent("a.mp4")
        try await Sample.record(to: url, length: 6, tone: 2..<4) { (2..<4).contains($0) ? 220 : 30 }
        let duration = try await Sample.duration(of: url)
        XCTAssertEqual(duration, 6, accuracy: 0.1)
        let loudness = try await Sample.loudness(of: url)
        XCTAssertEqual(loudness.firstIndex { $0 > 0.2 }, 20)
        XCTAssertEqual(loudness.lastIndex { $0 > 0.2 }, 39)
        let (before, during, after) = try await (Sample.brightness(of: url, at: 1.9), Sample.brightness(of: url, at: 2.1), Sample.brightness(of: url, at: 4.1))
        XCTAssertLessThan(before, 80)
        XCTAssertGreaterThan(during, 170)
        XCTAssertLessThan(after, 80)
    }

    func testPauseIsCutOutOfPictureAndSound() async throws {
        let url = try temporaryFolder(self).appendingPathComponent("a.mp4")
        let clock = TestClock()
        let writer = try RecordingWriter(url: url, videoSettings: Sample.videoSettings, sources: [.system], now: { clock.now })
        await Sample.feed(writer, clock, from: 0, to: 2)
        writer.pause()
        await Sample.feed(writer, clock, from: 2, to: 4, tone: 2..<4)
        await withCheckedContinuation { done in writer.resume { done.resume() } }
        await Sample.feed(writer, clock, from: 4, to: 6, tone: 5..<6)
        let isSaved = await writer.finish()
        XCTAssertTrue(isSaved)
        let duration = try await Sample.duration(of: url)
        XCTAssertEqual(duration, 4, accuracy: 0.1)
        let loudness = try await Sample.loudness(of: url)
        XCTAssertEqual(loudness.firstIndex { $0 > 0.2 }, 30)
    }

    /// A still screen sends one frame. The video must still get its full length, and fragments must keep closing.
    func testStillScreen() async throws {
        let url = try temporaryFolder(self).appendingPathComponent("a.mp4")
        let clock = TestClock()
        let writer = try RecordingWriter(url: url, videoSettings: Sample.videoSettings, sources: [.system], now: { clock.now })
        writer.queue.sync { writer.addFrame(Sample.frame(100, at: .zero)) }
        for i in 1...30 {
            clock.now = seconds(Double(i) / 2)
            try await Task.sleep(nanoseconds: 120_000_000)
        }
        let copy = url.deletingLastPathComponent().appendingPathComponent("interrupted.mp4")
        try FileManager.default.copyItem(at: url, to: copy)
        let interrupted = try await Sample.duration(of: copy)
        XCTAssertGreaterThan(interrupted, 9)
        let isSaved = await writer.finish()
        XCTAssertTrue(isSaved)
        let duration = try await Sample.duration(of: url)
        XCTAssertEqual(duration, 15, accuracy: 0.1)
    }

    func testInterruptedRecordingIsRepaired() async throws {
        let folder = try temporaryFolder(self)
        let url = folder.appendingPathComponent("a.mp4"), copy = folder.appendingPathComponent("interrupted.mp4")
        let clock = TestClock()
        let writer = try RecordingWriter(url: url, videoSettings: Sample.videoSettings, sources: [.system], now: { clock.now })
        await Sample.feed(writer, clock, from: 0, to: 10, tone: 0..<10)
        try await Task.sleep(nanoseconds: 500_000_000)
        try FileManager.default.copyItem(at: url, to: copy) // what a crash would leave
        let isRepaired = await RecordingRecovery.repair(copy)
        XCTAssertTrue(isRepaired)
        let duration = try await Sample.duration(of: copy)
        XCTAssertGreaterThan(duration, 5)
        let loudness = try await Sample.loudness(of: copy)
        XCTAssertGreaterThan(loudness.filter { $0 > 0.2 }.count, 45)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["a.mp4", "interrupted.mp4"])
        _ = await writer.finish()
    }

    func testUnusableFileIsNotRepaired() async throws {
        let url = try temporaryFolder(self).appendingPathComponent("a.mp4")
        try Data("not a video".utf8).write(to: url)
        let isRepaired = await RecordingRecovery.repair(url)
        XCTAssertFalse(isRepaired)
    }
}
