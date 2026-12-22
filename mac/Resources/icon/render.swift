// Builds Resources/AppIcon.icns from the SVGs here, with AppKit's own SVG renderer (no tools to install):
//
//     swift Resources/icon/render.swift [graphite|silver] [output.icns]
//
// The drawing goes on Apple's icon grid (an 824 px body in a 1024 px canvas, with a soft shadow). 16 and 32 px use
// the simplified `<name>-small.svg`, because the thin glass disappears at that size.
import AppKit

let args = CommandLine.arguments
let name = args.count > 1 ? args[1] : "graphite"
let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let output = args.count > 2 ? URL(fileURLWithPath: args[2]) : here.deletingLastPathComponent().appendingPathComponent("AppIcon.icns")

func load(_ file: String) -> NSImage {
    guard let image = NSImage(contentsOf: here.appendingPathComponent(file)) else { fatalError("cannot read \(file)") }
    return image
}

let full = load("\(name).svg")
let small = load("\(name)-small.svg")

func png(_ image: NSImage, _ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: px, height: px)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    let s = CGFloat(px) / 1024
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -12 * s)
    shadow.shadowBlurRadius = 24 * s
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.set()
    image.draw(in: NSRect(x: 100 * s, y: 100 * s, width: 824 * s, height: 824 * s))
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("ssnap-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale
        let file = "icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"
        try png(px <= 32 ? small : full, px).write(to: iconset.appendingPathComponent(file))
    }
}
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
exit(iconutil.terminationStatus)
