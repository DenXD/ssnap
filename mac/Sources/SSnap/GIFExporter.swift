import AppKit
import AVFoundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Longest side of an exported GIF.
enum GIFSize: String, CaseIterable, Identifiable {
    case small, medium, large

    var id: String { rawValue }
    var pixels: CGFloat {
        switch self {
        case .small: 480
        case .medium: 720
        case .large: 1080
        }
    }
    var title: String { "\(rawValue.capitalized) (\(Int(pixels)) px)" }
}

/// Saves videos as animated GIFs next to the original, one at a time.
final class GIFExporter: ObservableObject {
    static let shared = GIFExporter()
    static let frameRates = [10, 15, 20]

    /// Videos waiting (0) or being converted (0...1).
    @Published private(set) var progress: [URL: Double] = [:]
    private var pending: [URL] = []
    private var isRunning = false

    func export(_ url: URL) {
        guard progress[url] == nil else { return }
        Transcoder.shared.interrupt(url)
        progress[url] = 0
        pending.append(url)
        runNext()
    }

    private func runNext() {
        guard !isRunning, !pending.isEmpty else { return }
        isRunning = true
        let url = pending.removeFirst()
        let settings = AppSettings.shared
        let (maxSide, fps) = (settings.gifSize.pixels, settings.gifFrameRate)
        Task.detached(priority: .userInitiated) { [self] in
            let result: Result<URL, Error>
            do {
                result = .success(try await Self.convert(url, maxSide: maxSide, fps: fps) { value in
                    Task { @MainActor in if self.progress[url] != nil { self.progress[url] = value } }
                })
            } catch {
                result = .failure(error)
            }
            await MainActor.run {
                self.progress[url] = nil
                self.isRunning = false
                self.finished(result)
                self.runNext()
            }
        }
    }

    private func finished(_ result: Result<URL, Error>) {
        switch result {
        case .success(let gif):
            NotificationCenter.default.post(name: .libraryChanged, object: nil)
            let copy = AppSettings.shared.doneAction != .save
            if copy {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([gif as NSURL])
            }
            let size = (try? gif.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            Toast.show("GIF saved\(copy ? " & copied" : "") · \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))", on: nil)
        case .failure(let error):
            Toast.show("GIF failed: \(error.localizedDescription)", on: nil)
        }
    }

    // MARK: - Conversion

    /// Frames are written one by one, so memory use doesn't grow with the length of the video. Recordings only contain
    /// frames where the screen changed: each GIF frame lasts until the next change instead of being repeated.
    static func convert(_ url: URL, maxSide: CGFloat, fps: Int, progress: @escaping (Double) -> Void) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw CocoaError(.fileReadCorruptFile) }
        let duration = try await asset.load(.duration).seconds
        let natural = try await track.load(.naturalSize)
        let scale = min(1, maxSide / max(natural.width, natural.height, 1))
        let width = max(1, Int((natural.width * scale).rounded())), height = max(1, Int((natural.height * scale).rounded()))

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CocoaError(.fileReadUnknown) }

        let folder = url.deletingLastPathComponent()
        let name = url.deletingPathExtension().lastPathComponent
        let temp = folder.appendingPathComponent(".\(name).gif-export")
        defer { try? FileManager.default.removeItem(at: temp) }
        let writer = try GIFWriter(url: temp, width: width, height: height)
        let context = CIContext(options: [.cacheIntermediates: false])
        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        var bitmap = [UInt8](repeating: 0, count: width * height * 4)

        // Each 1/fps slot keeps its last frame, so the state the screen settled in is never lost.
        var last: (slot: Int, buffer: CVPixelBuffer)?
        func write(_ frame: (slot: Int, buffer: CVPixelBuffer)) throws {
            let image = CIImage(cvPixelBuffer: frame.buffer)
                .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / natural.width, y: CGFloat(height) / natural.height), highQualityDownsample: true)
            bitmap.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: width * 4,
                               bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .RGBA8, colorSpace: srgb)
            }
            try writer.add(bitmap, at: Double(frame.slot) / Double(fps))
        }
        while let sample = output.copyNextSampleBuffer() {
            try autoreleasepool {
                guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
                let t = max(0, sample.presentationTimeStamp.seconds)
                let slot = Int(t * Double(fps) + 0.001)
                if let last, last.slot != slot {
                    try write(last)
                    if duration > 0 { progress(min(1, t / duration)) }
                }
                last = (slot, buffer)
            }
        }
        if reader.status == .failed { throw reader.error ?? CocoaError(.fileReadUnknown) }
        guard let last else { throw CocoaError(.fileReadCorruptFile) }
        try write(last)
        try writer.finish(at: max(duration, Double(last.slot + 1) / Double(fps)))

        var target = folder.appendingPathComponent("\(name).gif")
        var n = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name) (\(n)).gif")
            n += 1
        }
        try FileManager.default.moveItem(at: temp, to: target)
        return target
    }
}

/// Streams an animated GIF to a file. ImageIO compresses each frame; the frames are joined here because ImageIO's own
/// animated GIFs keep every frame in memory until the end. Only the rectangle that changed is stored,
/// with the unchanged pixels in it transparent, which compresses much better.
final class GIFWriter {
    private let file: FileHandle
    private let width: Int
    private let height: Int
    /// What the GIF shows so far, RGBA.
    private var shown: [UInt8] = []
    /// The latest frame waits here until the next one says how long it lasts.
    private var pending: (image: ImageBlock, start: Int)?
    /// Differences up to this are video compression noise.
    private static let tolerance = 6

    init(url: URL, width: Int, height: Int) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        file = try FileHandle(forWritingTo: url)
        self.width = width
        self.height = height
        var header = Data("GIF89a".utf8)
        header += Self.word(width) + Self.word(height) + [0x70, 0, 0]
        header += [0x21, 0xFF, 0x0B] + Array("NETSCAPE2.0".utf8) + [3, 1, 0, 0, 0] // loop forever
        try file.write(contentsOf: header)
    }

    deinit { try? file.close() }

    /// `bitmap` is the whole frame as RGBA, shown from `time` in seconds.
    func add(_ bitmap: [UInt8], at time: Double) throws {
        let start = pending == nil ? 0 : Int((time * 100).rounded())
        guard let rect = shown.isEmpty ? (x: 0, y: 0, width: width, height: height) : changedRect(bitmap) else { return }
        // Most viewers slow down frames shorter than 0.02 s, so a change that quick waits for the next frame.
        if let pending, start - pending.start < 2 { return }
        let isFirst = shown.isEmpty
        if isFirst { shown = bitmap }
        var pixels = [UInt8](repeating: 0, count: rect.width * rect.height * 4)
        bitmap.withUnsafeBufferPointer { new in
            shown.withUnsafeMutableBufferPointer { old in
                for row in 0..<rect.height {
                    for column in 0..<rect.width {
                        let from = ((rect.y + row) * width + rect.x + column) * 4
                        guard isFirst || Self.differs(new.baseAddress! + from, old.baseAddress! + from) else { continue }
                        let to = (row * rect.width + column) * 4
                        for c in 0..<3 {
                            pixels[to + c] = new[from + c]
                            old[from + c] = new[from + c]
                        }
                        pixels[to + 3] = 255
                    }
                }
            }
        }
        let image = try Self.encode(pixels, x: rect.x, y: rect.y, width: rect.width, height: rect.height)
        try flush(until: start)
        pending = (image, start)
    }

    func finish(at time: Double) throws {
        try flush(until: Int((time * 100).rounded()))
        try file.write(contentsOf: Data([0x3B]))
        try file.close()
    }

    private func flush(until end: Int) throws {
        guard let pending else { return }
        // Graphic control: leave the frame in place, its delay in hundredths of a second, the transparent color.
        let transparent = pending.image.transparentIndex
        let control = [0x21, 0xF9, 4, transparent == nil ? 0x04 : 0x05]
            + Self.word(min(65535, max(2, end - pending.start))) + [transparent ?? 0, 0]
        try file.write(contentsOf: Data(control) + pending.image.data)
        self.pending = nil
    }

    private struct ImageBlock {
        var data: Data
        var transparentIndex: UInt8?
    }

    @inline(__always)
    private static func differs(_ a: UnsafePointer<UInt8>, _ b: UnsafePointer<UInt8>) -> Bool {
        abs(Int(a[0]) - Int(b[0])) > tolerance || abs(Int(a[1]) - Int(b[1])) > tolerance || abs(Int(a[2]) - Int(b[2])) > tolerance
    }

    private func changedRect(_ bitmap: [UInt8]) -> (x: Int, y: Int, width: Int, height: Int)? {
        var minX = width, maxX = -1, minY = height, maxY = -1
        let rowBytes = width * 4
        bitmap.withUnsafeBufferPointer { new in
            shown.withUnsafeBufferPointer { old in
                let differs = { (i: Int) in Self.differs(new.baseAddress! + i, old.baseAddress! + i) }
                for y in 0..<height {
                    let row = y * rowBytes
                    if memcmp(new.baseAddress! + row, old.baseAddress! + row, rowBytes) == 0 { continue }
                    guard let first = (0..<width).first(where: { differs(row + $0 * 4) }),
                          let last = (0..<width).last(where: { differs(row + $0 * 4) }) else { continue }
                    minX = min(minX, first)
                    maxX = max(maxX, last)
                    minY = min(minY, y)
                    maxY = y
                }
            }
        }
        return maxX < 0 ? nil : (minX, minY, maxX - minX + 1, maxY - minY + 1)
    }

    /// One GIF image block (descriptor, colors, pixels), placed at x, y.
    private static func encode(_ pixels: [UInt8], x: Int, y: Int, width: Int, height: Int) throws -> ImageBlock {
        let data = NSMutableData()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let destination = CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 1, nil) else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination),
              let block = imageBlock([UInt8](data as Data), x: x, y: y, width: width, height: height) else { throw CocoaError(.fileWriteUnknown) }
        return block
    }

    /// Takes the image out of a one-frame GIF; its global colors become local ones.
    private static func imageBlock(_ gif: [UInt8], x: Int, y: Int, width: Int, height: Int) -> ImageBlock? {
        guard gif.count > 13 else { return nil }
        let tableSize = { (flags: UInt8) in flags & 0x80 == 0 ? 0 : 3 << (Int(flags & 7) + 1) }
        var i = 13 + tableSize(gif[10])
        guard i < gif.count else { return nil }
        var flags = gif[10], colors = gif[13..<i]
        var transparentIndex: UInt8?

        func skipBlocks(_ start: Int) -> Int? {
            var i = start
            while i < gif.count {
                if gif[i] == 0 { return i + 1 }
                i += Int(gif[i]) + 1
            }
            return nil
        }
        while i < gif.count {
            switch gif[i] {
            case 0x21:
                guard let next = skipBlocks(i + 2) else { return nil }
                if gif[i + 1] == 0xF9, i + 6 < gif.count, gif[i + 3] & 1 == 1 { transparentIndex = gif[i + 6] }
                i = next
            case 0x2C:
                guard i + 10 < gif.count else { return nil }
                let local = gif[i + 9]
                let body = i + 10 + tableSize(local)
                guard let end = skipBlocks(body + 1) else { return nil }
                if local & 0x80 != 0 { (flags, colors) = (local, gif[(i + 10)..<body]) }
                guard !colors.isEmpty else { return nil }
                let descriptor = [0x2C] + word(x) + word(y) + word(width) + word(height) + [0x80 | (local & 0x40) | (flags & 7)]
                return ImageBlock(data: Data(descriptor) + Data(colors) + Data(gif[body..<end]), transparentIndex: transparentIndex)
            default:
                return nil
            }
        }
        return nil
    }

    private static func word(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF)] }
}
