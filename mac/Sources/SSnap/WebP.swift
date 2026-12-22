import Accelerate
import CoreGraphics
import CWebP
import Foundation
import ImageIO

/// Lossless WebP: every pixel is kept, at a third of the PNG size for typical screenshots.
enum WebP {
    static let fileExtension = "webp"

    /// `effort` 0...9: 9 is the smallest and takes seconds, 2 is quick enough to wait for.
    /// nil when the image isn't 8-bit RGB, or if the result doesn't decode to exactly the same pixels.
    static func lossless(_ image: CGImage, scale: CGFloat, effort: Int32) -> Data? {
        guard let source = Pixels(image) else { return nil }

        var config = WebPConfig()
        guard WebPConfigInit(&config) != 0, WebPConfigLosslessPreset(&config, effort) != 0 else { return nil }
        config.exact = 1
        config.thread_level = 1

        var picture = WebPPicture()
        guard WebPPictureInit(&picture) != 0 else { return nil }
        defer { WebPPictureFree(&picture) }
        picture.use_argb = 1
        picture.width = Int32(source.width)
        picture.height = Int32(source.height)
        let imported = source.straightAlpha().withUnsafeBufferPointer { bytes in
            source.isOpaque
                ? WebPPictureImportRGBX(&picture, bytes.baseAddress, Int32(source.width * 4))
                : WebPPictureImportRGBA(&picture, bytes.baseAddress, Int32(source.width * 4))
        }
        guard imported != 0 else { return nil }

        var writer = WebPMemoryWriter()
        WebPMemoryWriterInit(&writer)
        defer { WebPMemoryWriterClear(&writer) }
        let encoded = withUnsafeMutablePointer(to: &writer) { pointer -> Bool in
            picture.writer = WebPMemoryWrite
            picture.custom_ptr = UnsafeMutableRawPointer(pointer)
            return WebPEncode(&config, &picture) != 0
        }
        guard encoded, let data = addMetadata(to: writer, profile: image.colorSpace?.copyICCData() as Data?, scale: scale),
              let decoded = Pixels(data: data), decoded == source else { return nil }
        return data
    }

    /// Adds the color profile and the DPI, so colors and the point size stay as in the original.
    private static func addMetadata(to image: WebPMemoryWriter, profile: Data?, scale: CGFloat) -> Data? {
        guard let mux = WebPMuxNew() else { return nil }
        defer { WebPMuxDelete(mux) }
        var bitstream = WebPData(bytes: UnsafePointer(image.mem), size: image.size)
        guard WebPMuxSetImage(mux, &bitstream, 1) == WEBP_MUX_OK else { return nil }
        for (name, chunk) in [("ICCP", profile), ("EXIF", exif(dpi: UInt32((72 * scale).rounded())))] {
            guard let chunk else { continue }
            let added = chunk.withUnsafeBytes { bytes -> Bool in
                var data = WebPData(bytes: bytes.bindMemory(to: UInt8.self).baseAddress, size: bytes.count)
                return WebPMuxSetChunk(mux, name, &data, 1) == WEBP_MUX_OK
            }
            guard added else { return nil }
        }
        var output = WebPData()
        guard WebPMuxAssemble(mux, &output) == WEBP_MUX_OK, let bytes = output.bytes else { return nil }
        defer { WebPDataClear(&output) }
        return Data(bytes: bytes, count: output.size)
    }

    /// A TIFF header with only the resolution tags.
    private static func exif(dpi: UInt32) -> Data {
        var data = Data("II".utf8)
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        u16(42); u32(8)
        u16(3) // three entries, then the two rationals at offset 50
        u16(0x011A); u16(5); u32(1); u32(50)
        u16(0x011B); u16(5); u32(1); u32(50)
        u16(0x0128); u16(3); u32(1); u16(2); u16(0) // inches
        u32(0)
        u32(dpi); u32(1)
        return data
    }
}

/// An image's 8-bit RGBA pixels, in its own color space.
struct Pixels: Equatable {
    let width: Int, height: Int
    /// Premultiplied.
    private let bytes: [UInt8]
    let isOpaque: Bool

    init?(_ image: CGImage) {
        guard image.bitsPerComponent <= 8, let space = image.colorSpace, space.model == .rgb else { return nil }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.setBlendMode(.copy)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        self.width = width
        self.height = height
        self.bytes = bytes
        isOpaque = bytes.withUnsafeBufferPointer { b in stride(from: 3, to: b.count, by: 4).allSatisfy { b[$0] == 255 } }
    }

    init?(data: Data) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        self.init(image)
    }

    func straightAlpha() -> [UInt8] {
        guard !isOpaque else { return bytes }
        var result = bytes
        result.withUnsafeMutableBytes { buffer in
            var image = vImage_Buffer(data: buffer.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width * 4)
            vImageUnpremultiplyData_RGBA8888(&image, &image, vImage_Flags(kvImageNoFlags))
        }
        return result
    }
}
