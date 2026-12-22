import AVFoundation
import os

/// Maps capture time to video time: starts at the first frame and leaves out pauses.
struct RecordingClock {
    private(set) var start: CMTime?
    private(set) var pausedAt: CMTime?
    private(set) var resumedAt: CMTime?
    private var pausedTotal = CMTime.zero

    var isPaused: Bool { pausedAt != nil }

    mutating func begin(at time: CMTime) { if start == nil { start = time } }
    mutating func pause(at time: CMTime) { if pausedAt == nil { pausedAt = time } }
    mutating func resume(at time: CMTime) {
        guard let pausedAt else { return }
        // Time paused before the first frame isn't part of the video anyway.
        if start != nil { pausedTotal = pausedTotal + (time - pausedAt) }
        self.pausedAt = nil
        resumedAt = time
    }
    /// `time` with the pauses so far taken out.
    func videoTime(_ time: CMTime) -> CMTime { (pausedAt.map { min($0, time) } ?? time) - pausedTotal }
    func elapsed(at time: CMTime) -> Double {
        start.map { max(0, (videoTime(time) - $0).seconds) } ?? 0
    }
    /// Whether something captured at `time` belongs to the video, as far as pauses go.
    func includes(_ time: CMTime) -> Bool {
        pausedAt.map { time < $0 } ?? resumedAt.map { time >= $0 } ?? true
    }
}

/// Writes a recording to an MP4 while it is captured: frames, and the sound of the given sources.
/// The file is written in fragments, so after a crash or a full disk everything but the last seconds can still be played.
final class RecordingWriter: @unchecked Sendable {
    static let fragmentInterval = CMTime(value: 2, timescale: 1)
    /// Sound reaches the app later than it was captured, Bluetooth microphones latest.
    private static let audioDelay = CMTime(value: 1, timescale: 2)
    /// The screen sends no frames while nothing on it changes. The last one is repeated then, so fragments keep closing.
    private static let longestStill = CMTime(value: 1, timescale: 2)

    /// Capture callbacks arrive here. Everything not marked otherwise is used on this queue only.
    let queue = DispatchQueue(label: "ssnap.screen-recorder")
    private let url: URL
    private let now: @Sendable () -> CMTime
    private let writer: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private struct SoundTrack {
        let input: AVAssetWriterInput
        /// nil for the mix of all.
        let source: AudioMixer.Source?
        var mixer: AudioMixer?
    }
    private var sounds: [SoundTrack] = []
    /// Used from any thread.
    private let clock = OSAllocatedUnfairLock(initialState: RecordingClock())
    private let peak = OSAllocatedUnfairLock(initialState: Float(0))

    private var timer: DispatchSourceTimer?
    private var lastTime = CMTime.invalid
    private var lastFrame: CMSampleBuffer?
    /// The newest frame that came while paused.
    private var pausedFrame: CMSampleBuffer?

    var isPaused: Bool { clock.withLock { $0.isPaused } }
    /// Length of the video so far, in seconds.
    var elapsed: Double {
        let now = now()
        return clock.withLock { $0.elapsed(at: now) }
    }
    /// Loudest microphone sample (0...1) since the last call.
    func takeMicrophonePeak() -> Float {
        peak.withLock { value in
            defer { value = 0 }
            return value
        }
    }

    init(url: URL, videoSettings: [String: Any], sources: Set<AudioMixer.Source>,
         now: @escaping @Sendable () -> CMTime = { CMClockGetTime(CMClockGetHostTimeClock()) }) throws {
        self.url = url
        self.now = now
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = Self.fragmentInterval
        // With reordered (B) frames the H.264 writer fails (-16341) when a fragment closes with only a frame or two in it,
        // which happens on a still screen.
        var videoSettings = videoSettings
        var compression = videoSettings[AVVideoCompressionPropertiesKey] as? [String: Any] ?? [:]
        compression[AVVideoAllowFrameReorderingKey] = false
        videoSettings[AVVideoCompressionPropertiesKey] = compression
        videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(videoInput)
        for source in AudioMixer.Source.tracks(for: sources) {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: AudioMixer.Source.encoderSettings(for: source))
            input.expectsMediaDataInRealTime = true
            input.marksOutputTrackAsEnabled = sounds.isEmpty
            if let source { input.metadata = source.metadata }
            guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
            writer.add(input)
            sounds.append(SoundTrack(input: input, source: source))
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        self.timer = timer
    }

    /// Called once, on `queue`, when the file can no longer be written, for example because the disk is full.
    var onFailure: (@Sendable () -> Void)?

    // MARK: - Pausing (from any thread)

    func pause() {
        let now = now()
        clock.withLock { $0.pause(at: now) }
    }

    func resume(then done: @escaping @Sendable () -> Void) {
        let now = now()
        queue.async { [self] in
            clock.withLock { $0.resume(at: now) }
            // The screen may have changed while paused and be still now, which sends no new frame.
            if let frame = pausedFrame { append(frame, at: now) }
            pausedFrame = nil
            done()
        }
    }

    // MARK: - Capture (on `queue`)

    func addFrame(_ frame: CMSampleBuffer) {
        if isPaused {
            pausedFrame = frame
        } else {
            append(frame, at: frame.presentationTimeStamp)
        }
    }

    /// `time` is on the host clock.
    func addSound(_ buffer: CMSampleBuffer, from source: AudioMixer.Source, at time: CMTime) {
        guard !sounds.isEmpty, let samples = AudioSamples.stereo(buffer) else { return }
        if source == .microphone {
            let loudest = samples.reduce(0) { max($0, abs($1)) }
            peak.withLock { $0 = max($0, loudest) }
        }
        let videoTime = clock.withLock { $0.start != nil && $0.includes(time) ? $0.videoTime(time) : nil }
        guard let videoTime else { return }
        for i in sounds.indices where sounds[i].source == nil || sounds[i].source == source {
            sounds[i].mixer?.add(samples, from: source, at: Self.frame(videoTime))
        }
    }

    private static func frame(_ time: CMTime) -> Int64 {
        time.convertScale(CMTimeScale(AudioMixer.sampleRate), method: .roundHalfAwayFromZero).value
    }

    /// Writes a frame captured at `time`, moved earlier by the pauses so far.
    private func append(_ frame: CMSampleBuffer, at time: CMTime) {
        guard writer.status == .writing else { return }
        let isFirst = clock.withLock { $0.start == nil }
        let videoTime = clock.withLock { clock -> CMTime in
            clock.begin(at: time)
            return clock.videoTime(time)
        }
        if isFirst {
            writer.startSession(atSourceTime: videoTime)
            for i in sounds.indices { sounds[i].mixer = AudioMixer(start: Self.frame(videoTime)) }
        }
        lastFrame = frame
        guard videoInput.isReadyForMoreMediaData, !lastTime.isValid || videoTime > lastTime else { return }
        var timing = CMSampleTimingInfo(duration: frame.duration, presentationTimeStamp: videoTime, decodeTimeStamp: .invalid)
        var retimed: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: frame, sampleTimingEntryCount: 1,
                                              sampleTimingArray: &timing, sampleBufferOut: &retimed)
        if let retimed, videoInput.append(retimed) { lastTime = videoTime }
    }

    private func tick() {
        if writer.status == .failed {
            onFailure?()
            onFailure = nil
        }
        guard writer.status == .writing, lastTime.isValid else { return }
        let now = now()
        let videoTime = clock.withLock { $0.videoTime(now) }
        if !isPaused, let lastFrame, videoTime - lastTime > Self.longestStill { append(lastFrame, at: now) }
        writeSound(until: videoTime - Self.audioDelay)
    }

    private func writeSound(until time: CMTime) {
        for i in sounds.indices {
            guard sounds[i].input.isReadyForMoreMediaData, writer.status == .writing, let position = sounds[i].mixer?.position,
                  let samples = sounds[i].mixer?.take(until: Self.frame(time)),
                  let buffer = AudioSamples.buffer(samples, at: position) else { continue }
            sounds[i].input.append(buffer)
        }
    }

    // MARK: - Finishing

    /// Whether there is a video that can be played. An unusable file is removed.
    func finish() async -> Bool {
        let end = now()
        let isComplete = await withCheckedContinuation { continuation in
            queue.async { [self] in
                timer?.cancel()
                timer = nil
                lastFrame = nil
                pausedFrame = nil
                guard writer.status == .writing, lastTime.isValid else {
                    if writer.status == .writing { writer.cancelWriting() }
                    continuation.resume(returning: false)
                    return
                }
                // Frames only arrive when the screen changes, so end at "now" rather than at the last frame.
                let videoEnd = max(clock.withLock { $0.videoTime(end) }, lastTime)
                // Normally ready at once; a second is plenty if the disk is busy.
                for _ in 0..<100 where !sounds.allSatisfy(\.input.isReadyForMoreMediaData) && writer.status == .writing { usleep(10_000) }
                writeSound(until: videoEnd)
                videoInput.markAsFinished()
                sounds.forEach { $0.input.markAsFinished() }
                writer.endSession(atSourceTime: videoEnd)
                writer.finishWriting { [self] in continuation.resume(returning: writer.status == .completed) }
            }
        }
        if isComplete { return true }
        // The disk filled up or the encoder failed: keep what was written until then.
        if await RecordingRecovery.repair(url) { return true }
        try? FileManager.default.removeItem(at: url)
        return false
    }
}

/// Saves recordings that were cut off by a crash or a power failure.
enum RecordingRecovery {
    private static let key = "activeRecording"

    static func began(_ url: URL) { UserDefaults.standard.set(url.path, forKey: key) }
    static func ended() { UserDefaults.standard.removeObject(forKey: key) }

    /// The recording that was running when SSnap last quit unexpectedly, made whole again.
    static func recover() async -> URL? {
        guard let path = UserDefaults.standard.string(forKey: key) else { return nil }
        let url = URL(fileURLWithPath: path)
        let isSaved = await repair(url)
        ended()
        return isSaved ? url : nil
    }

    /// Rewrites a file that ends in the middle as a normal MP4. False when nothing in it can be played.
    static func repair(_ url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard FileManager.default.fileExists(atPath: url.path), let duration = try? await asset.load(.duration), duration.seconds > 0,
              (try? await asset.loadTracks(withMediaType: .video).first) != nil else { return false }
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).repair.mp4")
        try? FileManager.default.removeItem(at: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        // Without room for the copy the file stays as it is, which plays too.
        guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return true }
        export.outputURL = temp
        export.outputFileType = .mp4
        await export.export()
        if export.status == .completed, let copy = try? await AVURLAsset(url: temp).load(.duration), abs(copy.seconds - duration.seconds) < 0.5 {
            let date = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate]
            _ = try? FileManager.default.replaceItemAt(url, withItemAt: temp)
            if let date { try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
        }
        return true
    }
}
