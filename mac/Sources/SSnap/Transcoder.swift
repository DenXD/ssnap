import AppKit
import AVFoundation
import CSvtAv1
import ImageIO
import VideoToolbox

extension Notification.Name {
    /// Posted when files in the captures folder were added, replaced or removed.
    static let libraryChanged = Notification.Name("ssnap.libraryChanged")
}

/// Background re-encoding of saved captures, one file at a time. The result replaces the original only when smaller.
final class Transcoder: ObservableObject {
    static let shared = Transcoder()

    /// Files waiting (0) or being re-encoded (0...1).
    @Published private(set) var progress: [URL: Double] = [:]

    private enum Job {
        case video(URL, VideoReencode, quality: Double, speed: EncodeSpeed)
        case image(URL, ImageFormat, quality: Double)

        var url: URL {
            switch self {
            case .video(let url, _, _, _), .image(let url, _, _): url
            }
        }
    }

    private var pending: [Job] = []
    private var isRunning = false

    func enqueueVideo(_ url: URL) {
        let s = AppSettings.shared
        guard s.videoReencode != .off else { return }
        enqueue(.video(url, s.videoReencode, quality: s.videoReencodeQuality, speed: s.videoReencodeSpeed))
    }

    func enqueueImage(_ url: URL) {
        let s = AppSettings.shared
        guard let format = s.imageReencode.format, format.fileExtension != url.pathExtension.lowercased(),
              ImageFormat.available.contains(format) else { return }
        enqueue(.image(url, format, quality: s.imageReencodeQuality))
    }

    private func enqueue(_ job: Job) {
        progress[job.url] = 0
        pending.append(job)
        runNext()
    }

    private func runNext() {
        guard !isRunning, !pending.isEmpty else { return }
        isRunning = true
        let job = pending.removeFirst()
        Task.detached(priority: .utility) { [self] in
            let url = job.url
            let report: (Double) -> Void = { value in
                Task { @MainActor in if self.progress[url] != nil { self.progress[url] = value } }
            }
            do {
                switch job {
                case .video(let url, let mode, let quality, let speed):
                    try await Self.reencodeVideo(url, mode: mode, quality: quality, speed: speed, progress: report)
                case .image(let url, let format, let quality):
                    try Self.reencodeImage(url, to: format, quality: quality)
                }
            } catch {
                NSLog("SSnap: re-encoding \(url.lastPathComponent) failed: \(error)")
            }
            await MainActor.run {
                self.progress[url] = nil
                self.isRunning = false
                NotificationCenter.default.post(name: .libraryChanged, object: nil)
                self.runNext()
            }
        }
    }

    // MARK: - Images

    private static func reencodeImage(_ url: URL, to format: ImageFormat, quality: Double) throws {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw CocoaError(.fileReadCorruptFile) }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let dpi = props?[kCGImagePropertyDPIWidth] as? CGFloat ?? 72
        guard let data = Exporter.encode(image, as: format.utType, scale: dpi / 72, quality: quality) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let originalSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        guard data.count < originalSize else { return }

        let dir = url.deletingLastPathComponent()
        var name = url.deletingPathExtension().lastPathComponent
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(name).\(format.fileExtension)").path) {
            name = Exporter.uniqueName(prefix: name, ext: format.fileExtension, in: dir)
        }
        let output = dir.appendingPathComponent("\(name).\(format.fileExtension)")
        try data.write(to: output)
        try FileManager.default.removeItem(at: url)

        // Keep the editable project pointing at the new file.
        let project = dir.appendingPathComponent("Projects/\(url.deletingPathExtension().lastPathComponent).json")
        if let json = try? Data(contentsOf: project), var file = try? decoder.decode(ProjectFile.self, from: json) {
            file.image = output.lastPathComponent
            try? encoder.encode(file).write(to: project)
        }
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    // MARK: - Video

    private static func reencodeVideo(_ url: URL, mode: VideoReencode, quality: Double, speed: EncodeSpeed,
                                      progress: @escaping (Double) -> Void) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let duration = try await asset.load(.duration)
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)

        // Hidden temp file next to the original, so the replace is a same-volume move.
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.deletingPathExtension().lastPathComponent).reencode.mp4")
        try? FileManager.default.removeItem(at: temp)
        defer { try? FileManager.default.removeItem(at: temp) }

        let pixelFormat = mode == .av1 ? kCVPixelFormatType_420YpCbCr8Planar : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let writer = try AVAssetWriter(outputURL: temp, fileType: .mp4)
        let width = Int(size.width), height = Int(size.height)
        let encoder: FrameEncoder = mode == .av1
            ? try AV1Encoder(writer: writer, width: width, height: height, fps: Double(fps), quality: quality, preset: speed.svtPreset)
            : try HEVCSoftwareEncoder(writer: writer, width: width, height: height, fps: Double(fps), quality: quality)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }

        var started = false
        var lastReported = -1.0
        while let sample = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetImageBuffer(sample) != nil else { continue }
            let pts = sample.presentationTimeStamp
            if !started {
                writer.startSession(atSourceTime: pts)
                started = true
            }
            try encoder.encode(sample)
            let fraction = duration.seconds > 0 ? min(1, pts.seconds / duration.seconds) : 0
            if fraction - lastReported >= 0.01 {
                lastReported = fraction
                progress(fraction * 0.98)
            }
        }
        guard reader.status == .completed, started else { throw reader.error ?? CocoaError(.fileReadCorruptFile) }
        try encoder.finish()
        writer.endSession(atSourceTime: duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        progress(1)

        let oldSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        let newSize = (try? temp.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? .max
        if newSize < oldSize {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: temp)
        }
    }
}

private protocol FrameEncoder {
    func encode(_ sample: CMSampleBuffer) throws
    func finish() throws
}

/// Apple's software HEVC encoder: slower than the hardware one but a bit smaller at the same quality.
private final class HEVCSoftwareEncoder: FrameEncoder {
    private let input: AVAssetWriterInput

    init(writer: AVAssetWriter, width: Int, height: Int, fps: Double, quality: Double) throws {
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoEncoderSpecificationKey: [kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: false],
            AVVideoCompressionPropertiesKey: [AVVideoQualityKey: quality, AVVideoExpectedSourceFrameRateKey: max(1, fps)],
        ])
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    func encode(_ sample: CMSampleBuffer) throws {
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard input.append(sample) else { throw CocoaError(.fileWriteUnknown) }
    }

    func finish() throws { input.markAsFinished() }
}

/// SVT-AV1 encoding, with the AV1 samples muxed into MP4 by AVAssetWriter (passthrough).
private final class AV1Encoder: FrameEncoder {
    private let handle: UnsafeMutablePointer<EbComponentType>
    private let input: AVAssetWriterInput
    private let format: CMVideoFormatDescription
    private let width: Int, height: Int
    private var timescale: CMTimeScale = 600

    init(writer: AVAssetWriter, width: Int, height: Int, fps: Double, quality: Double, preset: Int) throws {
        self.width = width
        self.height = height
        setenv("SVT_LOG", "1", 0) // errors only

        var handle: UnsafeMutablePointer<EbComponentType>?
        var config = EbSvtAv1EncConfiguration()
        guard svt_av1_enc_init_handle(&handle, &config) == EB_ErrorNone, let handle else { throw CocoaError(.featureUnsupported) }
        self.handle = handle
        config.source_width = UInt32(width)
        config.source_height = UInt32(height)
        config.frame_rate_numerator = UInt32(max(1, fps.rounded()))
        config.frame_rate_denominator = 1
        // 100% → CRF 20, 65% → 34, 40% → 44.
        let crf = Int((60 - 40 * quality).rounded())
        let params = [("preset", "\(preset)"), ("crf", "\(crf)"), ("scm", "2"), ("keyint", "\(Int(max(1, fps.rounded())) * 10)"),
                      ("color-primaries", "bt709"), ("transfer-characteristics", "bt709"),
                      ("matrix-coefficients", "bt709"), ("color-range", "studio")]
        for (key, value) in params where svt_av1_enc_parse_parameter(&config, key, value) != EB_ErrorNone {
            svt_av1_enc_deinit_handle(handle)
            throw CocoaError(.featureUnsupported, userInfo: [NSDebugDescriptionErrorKey: "SVT-AV1 rejected \(key)=\(value)"])
        }
        guard svt_av1_enc_set_parameter(handle, &config) == EB_ErrorNone, svt_av1_enc_init(handle) == EB_ErrorNone else {
            svt_av1_enc_deinit_handle(handle)
            throw CocoaError(.featureUnsupported)
        }

        var header: UnsafeMutablePointer<EbBufferHeaderType>?
        guard svt_av1_enc_stream_header(handle, &header) == EB_ErrorNone, let header else { throw CocoaError(.featureUnsupported) }
        let headerData = Data(bytes: header.pointee.p_buffer, count: Int(header.pointee.n_filled_len))
        svt_av1_enc_stream_header_release(header)
        guard let sequenceHeader = AV1.obus(headerData).first(where: { $0.type == AV1.sequenceHeaderType })?.data,
              let av1C = AV1.configurationRecord(sequenceHeader: sequenceHeader) else { throw CocoaError(.featureUnsupported) }

        var format: CMVideoFormatDescription?
        let extensions: [CFString: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["av1C": av1C],
            kCMFormatDescriptionExtension_ColorPrimaries: kCMFormatDescriptionColorPrimaries_ITU_R_709_2,
            kCMFormatDescriptionExtension_TransferFunction: kCMFormatDescriptionTransferFunction_ITU_R_709_2,
            kCMFormatDescriptionExtension_YCbCrMatrix: kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2,
        ]
        CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_AV1, width: Int32(width), height: Int32(height),
                                       extensions: extensions as CFDictionary, formatDescriptionOut: &format)
        guard let format else { throw CocoaError(.featureUnsupported) }
        self.format = format

        input = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
        guard writer.canAdd(input) else { throw CocoaError(.fileWriteUnknown) }
        writer.add(input)
    }

    deinit {
        svt_av1_enc_deinit(handle)
        svt_av1_enc_deinit_handle(handle)
    }

    func encode(_ sample: CMSampleBuffer) throws {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        timescale = sample.presentationTimeStamp.timescale
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }

        var picture = EbSvtIOFormat()
        let plane = { (i: Int) in CVPixelBufferGetBaseAddressOfPlane(pixels, i)!.assumingMemoryBound(to: UInt8.self) }
        picture.luma = plane(0)
        picture.cb = plane(1)
        picture.cr = plane(2)
        picture.y_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 0))
        picture.cb_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 1))
        picture.cr_stride = UInt32(CVPixelBufferGetBytesPerRowOfPlane(pixels, 2))

        var buffer = EbBufferHeaderType()
        buffer.size = UInt32(MemoryLayout<EbBufferHeaderType>.size)
        buffer.n_filled_len = UInt32(width * height * 3 / 2)
        buffer.n_alloc_len = buffer.n_filled_len
        buffer.pts = sample.presentationTimeStamp.value
        buffer.pic_type = EB_AV1_INVALID_PICTURE
        let status = withUnsafeMutablePointer(to: &picture) { p -> EbErrorType in
            buffer.p_buffer = UnsafeMutableRawPointer(p).assumingMemoryBound(to: UInt8.self)
            return svt_av1_enc_send_picture(handle, &buffer)
        }
        guard status == EB_ErrorNone else { throw CocoaError(.fileWriteUnknown) }
        try drain(final: false)
    }

    func finish() throws {
        var end = EbBufferHeaderType()
        end.flags = UInt32(EB_BUFFERFLAG_EOS)
        svt_av1_enc_send_picture(handle, &end)
        try drain(final: true)
        input.markAsFinished()
    }

    private func drain(final: Bool) throws {
        while true {
            var packet: UnsafeMutablePointer<EbBufferHeaderType>?
            guard svt_av1_enc_get_packet(handle, &packet, final ? 1 : 0) == EB_ErrorNone, let p = packet else { return }
            defer { svt_av1_enc_release_out_buffer(&packet) }
            let isEnd = p.pointee.flags & UInt32(EB_BUFFERFLAG_EOS) != 0
            if p.pointee.n_filled_len > 0 {
                let unit = Data(bytes: p.pointee.p_buffer, count: Int(p.pointee.n_filled_len))
                try append(unit, pts: p.pointee.pts, isKey: p.pointee.pic_type == EB_AV1_KEY_PICTURE)
            }
            if isEnd { return }
        }
    }

    private func append(_ temporalUnit: Data, pts: Int64, isKey: Bool) throws {
        // MP4 samples carry no temporal delimiters.
        var sample = Data()
        for obu in AV1.obus(temporalUnit) where obu.type != AV1.temporalDelimiterType { sample.append(obu.data) }

        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: sample.count, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: sample.count,
                                           flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
        guard let block else { throw CocoaError(.fileWriteUnknown) }
        sample.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: sample.count) }

        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: pts, timescale: timescale), decodeTimeStamp: .invalid)
        var size = sample.count
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                                  sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1,
                                  sampleSizeArray: &size, sampleBufferOut: &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        if !isKey, let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true) as? [NSMutableDictionary] {
            attachments[0][kCMSampleAttachmentKey_NotSync] = true
        }
        while !input.isReadyForMoreMediaData { usleep(2000) }
        guard input.append(buffer) else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// Just enough AV1 bitstream parsing to mux into MP4.
private enum AV1 {
    static let sequenceHeaderType = 1
    static let temporalDelimiterType = 2

    static func obus(_ data: Data) -> [(type: Int, data: Data)] {
        let bytes = [UInt8](data)
        var result: [(Int, Data)] = []
        var i = 0
        while i < bytes.count {
            let start = i
            let header = bytes[i]
            let type = Int(header >> 3) & 0xF
            i += header & 0x04 != 0 ? 2 : 1
            guard header & 0x02 != 0 else { break } // SVT always writes obu_size
            i += leb128(bytes, &i)
            guard i <= bytes.count else { break }
            result.append((type, Data(bytes[start..<i])))
        }
        return result
    }

    private static func leb128(_ bytes: [UInt8], _ i: inout Int) -> Int {
        var value = 0
        for k in 0..<8 where i < bytes.count {
            let b = bytes[i]
            i += 1
            value |= Int(b & 0x7F) << (7 * k)
            if b & 0x80 == 0 { break }
        }
        return value
    }

    /// av1C box payload (AV1-ISOBMFF §2.3) for 8-bit 4:2:0 main profile, from the sequence header OBU.
    static func configurationRecord(sequenceHeader obu: Data) -> Data? {
        let bytes = [UInt8](obu)
        var i = bytes[0] & 0x04 != 0 ? 2 : 1
        _ = leb128(bytes, &i)
        var reader = BitReader(bytes: Array(bytes[i...]))
        let profile = reader.read(3)
        _ = reader.read(1) // still_picture
        var level = 0, tier = 0
        if reader.read(1) == 1 { // reduced_still_picture_header
            level = reader.read(5)
        } else {
            guard reader.read(1) == 0 else { return nil } // timing_info_present_flag: SVT leaves it off
            _ = reader.read(1) // initial_display_delay_present_flag
            _ = reader.read(5) // operating_points_cnt_minus_1
            _ = reader.read(12) // operating_point_idc[0]
            level = reader.read(5)
            if level > 7 { tier = reader.read(1) }
        }
        var record = Data([0x81, UInt8(profile << 5 | level), UInt8(tier << 7 | 1 << 3 | 1 << 2), 0])
        record.append(obu)
        return record
    }

    private struct BitReader {
        let bytes: [UInt8]
        var position = 0
        mutating func read(_ count: Int) -> Int {
            var value = 0
            for _ in 0..<count {
                let byte = position / 8 < bytes.count ? bytes[position / 8] : 0
                value = value << 1 | Int(byte >> (7 - position % 8) & 1)
                position += 1
            }
            return value
        }
    }
}
