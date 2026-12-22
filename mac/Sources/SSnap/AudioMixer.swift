import AVFoundation

/// Turns what one or more sources send into one continuous stereo track. Every sample goes where its capture time puts it, and gaps are silent, so the sound
/// stays in sync with the picture even when a device goes away. Positions are in frames at `sampleRate`.
struct AudioMixer {
    enum Source: String, CaseIterable { case system, microphone }

    static let sampleRate = 48_000
    static let channels = 2
    /// Capture times jitter a little. Below this, a buffer simply follows the one before it, which avoids clicks.
    private static let tolerance: Int64 = 1440 // 30 ms

    /// The next frame to hand out. Anything earlier is already in the file.
    private(set) var position: Int64
    private var pending: [Float] = []
    private var next: [Source: Int64] = [:]

    init(start: Int64) { position = start }

    /// Adds interleaved stereo samples captured at `frame`.
    mutating func add(_ samples: [Float], from source: Source, at frame: Int64) {
        var frame = frame
        if let expected = next[source], abs(frame - expected) <= Self.tolerance { frame = expected }
        let end = frame + Int64(samples.count / Self.channels)
        // What is already in the file, or was already added by this source, isn't added again.
        let first = max(frame, position, next[source] ?? position)
        guard first < end else { return }
        next[source] = end

        let missing = Int(end - position) * Self.channels - pending.count
        if missing > 0 { pending.append(contentsOf: repeatElement(0, count: missing)) }
        let from = Int(first - frame) * Self.channels
        let to = Int(first - position) * Self.channels
        for i in 0..<(samples.count - from) { pending[to + i] += samples[from + i] }
    }

    /// The mix up to `frame`, with silence where no source had sound.
    mutating func take(until frame: Int64) -> [Float] {
        let count = Int(max(0, frame - position)) * Self.channels
        guard count > 0 else { return [] }
        var result = pending.prefix(count).map { min(max($0, -1), 1) }
        result.append(contentsOf: repeatElement(0, count: count - result.count))
        pending.removeFirst(min(count, pending.count))
        position = frame
        return result
    }
}

/// Converts between sample buffers and the mixer's interleaved stereo.
enum AudioSamples {
    /// Takes 32-bit float PCM at the mixer's sample rate, mono or stereo. Mono goes to both sides.
    static func stereo(_ buffer: CMSampleBuffer) -> [Float]? {
        guard let description = buffer.formatDescription, let asbd = description.audioStreamBasicDescription,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mBitsPerChannel == 32, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              Int(asbd.mSampleRate) == AudioMixer.sampleRate, buffer.numSamples > 0 else { return nil }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(buffer.numSamples)) else { return nil }
        pcm.frameLength = AVAudioFrameCount(buffer.numSamples)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(buffer, at: 0, frameCount: Int32(buffer.numSamples),
                                                           into: pcm.mutableAudioBufferList) == noErr,
              let channels = pcm.floatChannelData else { return nil }
        let left = channels[0]
        let right = format.channelCount > 1 ? channels[1] : channels[0]
        let stride = pcm.stride
        var result = [Float](repeating: 0, count: buffer.numSamples * 2)
        for i in 0..<buffer.numSamples {
            result[i * 2] = left[i * stride]
            result[i * 2 + 1] = right[i * stride]
        }
        return result
    }

    private static let format: CMAudioFormatDescription? = {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Double(AudioMixer.sampleRate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8, mFramesPerPacket: 1,
            mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        return format
    }()

    /// A sample buffer with interleaved stereo that starts at `frame`.
    static func buffer(_ samples: [Float], at frame: Int64) -> CMSampleBuffer? {
        let bytes = samples.count * MemoryLayout<Float>.size
        guard bytes > 0, let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil,
                                                 customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
              samples.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                                                      dataLength: bytes) }) == noErr else { return nil }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: samples.count / 2,
            presentationTimeStamp: CMTime(value: frame, timescale: CMTimeScale(AudioMixer.sampleRate)),
            packetDescriptions: nil, sampleBufferOut: &buffer)
        return buffer
    }

    /// AVAssetWriterInput settings for the sound of a video.
    static let encoderSettings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: AudioMixer.sampleRate,
        AVNumberOfChannelsKey: AudioMixer.channels, AVEncoderBitRateKey: 160_000,
    ]
}
