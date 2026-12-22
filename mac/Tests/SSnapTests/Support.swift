import AVFoundation
import XCTest
@testable import SSnap

/// A folder that is gone after the test.
func temporaryFolder(_ test: XCTestCase) throws -> URL {
    // FileManager's own answer doesn't follow TMPDIR.
    let root = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
    let folder = root.appendingPathComponent("ssnap-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    return folder
}

func seconds(_ value: Double) -> CMTime { CMTime(seconds: value, preferredTimescale: 48_000) }

/// A clock the test moves by hand.
final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = CMTime.zero
    var now: CMTime {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

enum Sample {
    static let size = CGSize(width: 320, height: 180)

    /// A plain frame whose brightness is `level`.
    static func frame(_ level: UInt8, at time: CMTime) -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, Int(size.width), Int(size.height), kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        CVPixelBufferLockBaseAddress(pixels!, [])
        memset(CVPixelBufferGetBaseAddress(pixels!)!, Int32(level), CVPixelBufferGetDataSize(pixels!))
        CVPixelBufferUnlockBaseAddress(pixels!, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels!, formatDescription: format!,
                                                 sampleTiming: &timing, sampleBufferOut: &buffer)
        return buffer!
    }

    /// A tone, as interleaved stereo.
    static func tone(_ frequency: Double, frames: Int, from start: Int64, level: Float = 0.5) -> [Float] {
        (0..<frames).flatMap { i -> [Float] in
            let value = level * Float(sin(2 * .pi * frequency * Double(start + Int64(i)) / Double(AudioMixer.sampleRate)))
            return [value, value]
        }
    }

    static let videoSettings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180]

    /// Records `length` seconds at 30 fps through the real writer. A tone plays from `tone.lowerBound` to `tone.upperBound`.
    static func record(to url: URL, length: Double, sources: Set<AudioMixer.Source> = [.system], tone: Range<Double>? = nil, voice: Range<Double>? = nil,
                       brightness: (Double) -> UInt8 = { _ in 128 }) async throws {
        let clock = TestClock()
        let writer = try RecordingWriter(url: url, videoSettings: videoSettings, sources: sources, now: { clock.now })
        await feed(writer, clock, from: 0, to: length, tone: tone, voice: voice, brightness: brightness)
        let isSaved = await writer.finish()
        XCTAssertTrue(isSaved)
    }

    static func feed(_ writer: RecordingWriter, _ clock: TestClock, from start: Double, to end: Double, tone: Range<Double>? = nil, voice: Range<Double>? = nil,
                     brightness: (Double) -> UInt8 = { _ in 128 }) async {
        for i in Int((start * 30).rounded())..<Int((end * 30).rounded()) {
            let t = Double(i) / 30
            clock.now = seconds(t)
            let frame = frame(brightness(t), at: seconds(t))
            let first = Int64(i) * 1600
            let samples = tone?.contains(t) == true ? AudioSamples.buffer(Self.tone(440, frames: 1600, from: first), at: first) : nil
            let spoken = voice?.contains(t) == true ? AudioSamples.buffer(Self.tone(660, frames: 1600, from: first, level: 0.25), at: first) : nil
            writer.queue.sync {
                writer.addFrame(frame)
                if let spoken { writer.addSound(spoken, from: .microphone, at: seconds(t)) }
                if let samples { writer.addSound(samples, from: .system, at: seconds(t)) }
            }
            // About ten times faster than real time, so the encoder and the writer's timer keep up.
            try? await Task.sleep(nanoseconds: 3_500_000)
        }
        clock.now = seconds(end)
    }

    /// Loudest sample in each tenth of a second, of one sound track.
    static func loudness(of url: URL, track index: Int = 0) async throws -> [Float] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(index) else { return [] }
        let track = tracks[index]
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        reader.add(output)
        reader.startReading()
        var result: [Float] = []
        while let sample = output.copyNextSampleBuffer() {
            let start = Int((sample.presentationTimeStamp.seconds * 48_000).rounded())
            for (i, value) in (AudioSamples.stereo(sample) ?? []).enumerated() {
                let slot = (start + i / 2) / 4800
                guard slot >= 0 else { continue }
                while result.count <= slot { result.append(0) }
                result[slot] = max(result[slot], abs(value))
            }
        }
        return result
    }

    static func duration(of url: URL) async throws -> Double { try await AVURLAsset(url: url).load(.duration).seconds }

    /// Average brightness (0...255) of the frame at `time`.
    static func brightness(of url: URL, at time: Double) async throws -> Int {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let image = try await generator.image(at: seconds(time)).image
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Int(pixel[1])
    }
}
