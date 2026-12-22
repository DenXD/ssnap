import AppKit
import UniformTypeIdentifiers

/// Editable project saved next to each capture so it can be re-opened and edited later.
struct ProjectFile: Codable {
    var schemaVersion = 1
    var createdAt: Date
    var image: String
    var source: String
    /// Pixels per point of the source image.
    var scale: CGFloat
    /// Point space of `crop` and annotation geometry (origin bottom-left).
    var canvasSize: CGSize
    var crop: CGRect
    var annotations: [Annotation]
}

enum Exporter {
    private static let nameFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return f
    }()

    /// Flattens the selection plus annotations at full pixel resolution.
    static func render(base: CGImage, context rc: RenderContext, scale: CGFloat,
                       selection: CGRect, annotations: [Annotation]) -> CGImage? {
        let full = CGRect(x: 0, y: 0, width: base.width, height: base.height)
        let px = CGRect(x: selection.minX * scale, y: selection.minY * scale,
                        width: selection.width * scale, height: selection.height * scale).integral.intersection(full)
        guard px.width >= 1, px.height >= 1 else { return nil }

        let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: nil, width: Int(px.width), height: Int(px.height), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: base.colorSpace ?? srgb, bitmapInfo: info)
                ?? CGContext(data: nil, width: Int(px.width), height: Int(px.height), bitsPerComponent: 8,
                             bytesPerRow: 0, space: srgb, bitmapInfo: info) else { return nil }

        ctx.translateBy(x: -px.minX, y: -px.minY)
        ctx.draw(base, in: full)
        ctx.scaleBy(x: scale, y: scale)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        annotations.forEach { $0.draw(rc) }
        NSGraphicsContext.restoreGraphicsState()

        return ctx.makeImage()
    }

    /// Saves and/or copies a new capture, then shows what `afterCapture` asks for. A copy-only capture is still
    /// written to a temporary folder so the preview and the editor can open it.
    static func deliver(image: CGImage, scale: CGFloat, save: Bool, copy: Bool, screen: NSScreen?) {
        let settings = AppSettings.shared
        let after = settings.afterCapture
        let visibleFrame = screen?.visibleFrame
        let notify = { (text: String) in if settings.showConfirmation && after == .nothing { Toast.show(text, on: visibleFrame) } }

        let downscale = settings.retinaScaling == .downscale && scale > 1
        let output = downscale ? downscaled(image, by: scale) : image
        let outputScale = downscale ? 1 : scale
        if settings.playSound { playCaptureSound() }

        if copy {
            guard let png = encode(output, as: .png, scale: outputScale) else {
                Toast.show("Could not encode image", on: visibleFrame)
                return
            }
            copyToClipboard(png: png, image: output)
        }

        let format = save ? settings.imageFormat : .png
        let quality = format.isLossy ? settings.quality : nil
        let root = save ? settings.saveDirectory : FileManager.default.temporaryDirectory.appendingPathComponent("SSnap", isDirectory: true)
        let projects = root.appendingPathComponent("Projects", isDirectory: true)
        let name = uniqueName(prefix: settings.fileNamePrefix, ext: format.fileExtension, in: root)
        // The source is the captured area at full resolution, without annotations: the editor starts from it.
        let canvas = CGRect(x: 0, y: 0, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        let project = save && settings.saveProject
            ? ProjectFile(createdAt: Date(), image: "\(name).\(format.fileExtension)", source: "Projects/\(name)-source.png",
                          scale: scale, canvasSize: canvas.size, crop: canvas, annotations: [])
            : nil
        let folderName = root.lastPathComponent

        Task.detached(priority: .userInitiated) {
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                guard let data = encode(output, as: format.utType, scale: outputScale, quality: quality) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                let imageURL = root.appendingPathComponent("\(name).\(format.fileExtension)")
                try data.write(to: imageURL)
                if let project {
                    try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                    encoder.dateEncodingStrategy = .iso8601
                    try encoder.encode(project).write(to: projects.appendingPathComponent("\(name).json"))
                    if let sourcePNG = encode(image, as: .png, scale: scale) {
                        try sourcePNG.write(to: root.appendingPathComponent(project.source))
                    }
                }
                await MainActor.run {
                    notify(!save ? "Copied to clipboard" : copy ? "Copied & saved" : "Saved to \(folderName)")
                    if save { NotificationCenter.default.post(name: .libraryChanged, object: nil) }
                    // Re-encoding renames the file, so it waits until the preview or the editor is done with it.
                    switch after {
                    case .preview: CapturePreview.show(imageURL, image: output, in: visibleFrame)
                    case .editor: MediaWindowController.shared.show(imageURL)
                    case .nothing: if save { Transcoder.shared.enqueue(imageURL) }
                    }
                }
            } catch {
                await MainActor.run { Toast.show("Save failed: \(error.localizedDescription)", on: visibleFrame) }
            }
        }
    }

    static func cleanPrefix(_ prefix: String) -> String {
        prefix.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "/", with: "-")
    }

    static func uniqueName(prefix: String, ext: String, in dir: URL) -> String {
        let base = [cleanPrefix(prefix), nameFormatter.string(from: Date())].filter { !$0.isEmpty }.joined(separator: " ")
        var name = base
        var i = 2
        while FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(name).\(ext)").path) {
            name = "\(base) (\(i))"
            i += 1
        }
        return name
    }

    /// Encodes with DPI metadata so Retina captures open at their point size, like macOS screenshots.
    static func encode(_ image: CGImage, as type: UTType, scale: CGFloat, quality: Double? = nil) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [kCGImagePropertyDPIWidth: 72 * scale, kCGImagePropertyDPIHeight: 72 * scale]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func downscaled(_ image: CGImage, by factor: CGFloat) -> CGImage {
        let width = max(1, Int((CGFloat(image.width) / factor).rounded()))
        let height = max(1, Int((CGFloat(image.height) / factor).rounded()))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? image
    }

    static func playCaptureSound() {
        let path = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif"
        (NSSound(contentsOfFile: path, byReference: true) ?? NSSound(named: "Pop"))?.play()
    }

    static func copyToClipboard(png: Data, image: CGImage) {
        let item = NSPasteboardItem()
        item.setData(png, forType: .png)
        if let tiff = NSBitmapImageRep(cgImage: image).tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([item])
    }
}

enum Toast {
    static func show(_ text: String, on visibleFrame: CGRect?, duration: TimeInterval = 1.4) {
        guard let area = visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let size = label.fittingSize
        let frame = CGRect(x: area.midX - (size.width + 36) / 2, y: area.minY + 60,
                           width: size.width + 36, height: size.height + 18)

        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let background = NSView(frame: CGRect(origin: .zero, size: frame.size))
        background.identifier = NSUserInterfaceItemIdentifier("ssnap-toast")
        background.wantsLayer = true
        background.layer?.backgroundColor = NSColor(white: 0.1, alpha: 0.9).cgColor
        background.layer?.cornerRadius = frame.height / 2
        label.frame = CGRect(x: 18, y: 9, width: size.width, height: size.height)
        background.addSubview(label)
        panel.contentView = background
        panel.orderFrontRegardless()

        DispatchQueue.main.asyncAfter(deadline: .now() + duration) {
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 }) {
                panel.close()
            }
        }
    }
}
