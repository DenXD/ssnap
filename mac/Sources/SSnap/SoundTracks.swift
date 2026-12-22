import AVFoundation

/// How recordings keep system sound and microphone apart. With both, the first track is their mix, because many players
/// and websites play only that one. After it each source has a track of its own, switched off so players ignore it, that
/// the editor uses to turn the sources on and off. Tracks are told apart by their names.
extension AudioMixer.Source {
    var title: String {
        switch self {
        case .system: "System sound"
        case .microphone: "Microphone"
        }
    }

    /// What to write for these sources, in the order of the tracks. nil is the mix.
    static func tracks(for sources: Set<AudioMixer.Source>) -> [AudioMixer.Source?] {
        let all = allCases.filter(sources.contains)
        return all.count > 1 ? [nil] + all : all
    }

    /// Voice needs less than what a computer plays. It stays stereo: folding to mono would change its volume.
    static func encoderSettings(for source: AudioMixer.Source?) -> [String: Any] {
        var settings = AudioSamples.encoderSettings
        if source == .microphone { settings[AVEncoderBitRateKey] = 96_000 }
        return settings
    }

    var metadata: [AVMetadataItem] {
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierTitle
        item.value = title as NSString
        item.dataType = kCMMetadataBaseDataType_UTF8 as String
        item.extendedLanguageTag = "und"
        return [item]
    }
}

/// A sound of a video that the editor can turn off or make quieter.
struct SoundChannel {
    /// nil for a video whose sound isn't separated, such as one from before 0.6 or from another app.
    let source: AudioMixer.Source?
    let track: AVAssetTrack

    /// Key in the project file.
    var id: String { source?.rawValue ?? "sound" }
    var title: String { source?.title ?? "Sound" }

    static func load(from asset: AVAsset) async throws -> [SoundChannel] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        var channels: [SoundChannel] = []
        for track in tracks {
            let title = try await track.load(.metadata).first { $0.identifier?.rawValue == "uiso/titl" }?.load(.stringValue)
            guard let source = AudioMixer.Source.allCases.first(where: { $0.title == title }),
                  !channels.contains(where: { $0.source == source }) else { continue }
            channels.append(SoundChannel(source: source, track: track))
        }
        return channels.isEmpty ? tracks.prefix(1).map { SoundChannel(source: nil, track: $0) } : channels
    }
}

/// What the editor does with a sound. Its volume is remembered while it's off.
struct SoundLevel: Codable, Equatable {
    var isOn = true
    /// 0...1
    var volume = 1.0

    var isAudible: Bool { isOn && volume > 0 }
}
