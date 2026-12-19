import AppKit

enum Tool: Int, CaseIterable {
    // Raw values are stored in settings (last tool), so new tools get new numbers.
    case select = 0, rect, ellipse, arrow, line, pen, highlighter, text, step, blur, pixelate = 12, crop = 10, eraser = 11

    var symbol: String {
        switch self {
        case .select: "cursorarrow"
        case .rect: "rectangle"
        case .ellipse: "circle"
        case .arrow: "arrow.up.right"
        case .line: "line.diagonal"
        case .pen: "scribble"
        case .highlighter: "highlighter"
        case .text: "textformat"
        case .step: "1.circle"
        case .blur: "drop.halffull"
        case .pixelate: "square.grid.3x3"
        case .crop: "crop"
        case .eraser: "eraser"
        }
    }

    var title: String {
        switch self {
        case .select: "Select"
        case .rect: "Rectangle"
        case .ellipse: "Ellipse"
        case .arrow: "Arrow"
        case .line: "Line"
        case .pen: "Pen"
        case .highlighter: "Highlighter"
        case .text: "Text"
        case .step: "Numbered step"
        case .blur: "Blur"
        case .pixelate: "Pixelate"
        case .crop: "Crop"
        case .eraser: "Eraser"
        }
    }

    var key: String {
        switch self {
        case .select: "v"
        case .rect: "r"
        case .ellipse: "o"
        case .arrow: "a"
        case .line: "l"
        case .pen: "p"
        case .highlighter: "h"
        case .text: "t"
        case .step: "n"
        case .blur: "b"
        case .pixelate: "x"
        case .crop: "c"
        case .eraser: "e"
        }
    }

    var annotationKind: Annotation.Kind? {
        switch self {
        case .rect: .rect
        case .ellipse: .ellipse
        case .arrow: .arrow
        case .line: .line
        case .pen: .pen
        case .highlighter: .highlighter
        case .blur: .blur
        case .pixelate: .pixelate
        default: nil
        }
    }
}

struct RGBA: Codable, Equatable {
    var r, g, b, a: CGFloat

    init(hex: UInt32, alpha: CGFloat = 1) {
        r = CGFloat((hex >> 16) & 0xFF) / 255
        g = CGFloat((hex >> 8) & 0xFF) / 255
        b = CGFloat(hex & 0xFF) / 255
        a = alpha
    }

    var nsColor: NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var isLight: Bool { 0.299 * r + 0.587 * g + 0.114 * b > 0.6 }
}

enum Palette {
    static let colors: [RGBA] = [
        RGBA(hex: 0xFF3B30), RGBA(hex: 0xFFCC00), RGBA(hex: 0x34C759),
        RGBA(hex: 0x0A84FF), RGBA(hex: 0xFFFFFF), RGBA(hex: 0x000000),
    ]
    static let widths: [(title: String, value: CGFloat)] = [("Thin", 2), ("Medium", 4), ("Thick", 8)]
}

/// What the redaction annotations sample from: blurred and pixelated copies of the
/// whole image, drawn into `canvas` and clipped to each annotation's rect.
struct RenderContext {
    var pixelated: CGImage?
    var blurred: CGImage?
    var canvas: CGRect
}

/// Geometry is stored in the screen overlay's point space (origin bottom-left).
struct Annotation: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case rect, ellipse, arrow, line, pen, highlighter, text, step, blur, pixelate

        var isRedaction: Bool { self == .blur || self == .pixelate }
    }

    var id = UUID()
    var kind: Kind
    var points: [CGPoint]
    var color: RGBA
    var lineWidth: CGFloat
    var text = ""
    var number = 0

    static func textFont(_ lineWidth: CGFloat) -> NSFont { .systemFont(ofSize: 12 + lineWidth * 2.5, weight: .bold) }
    static let bubbleFont = NSFont.systemFont(ofSize: 14, weight: .medium)

    var rect: CGRect {
        guard let a = points.first, let b = points.last else { return .zero }
        return CGRect(from: a, to: b)
    }

    var stepRadius: CGFloat { 10 + lineWidth * 1.5 }

    private var textString: NSAttributedString {
        let shadow = NSShadow()
        shadow.shadowColor = (color.isLight ? NSColor.black : NSColor.white).withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        return NSAttributedString(string: text, attributes: [
            .font: Self.textFont(lineWidth), .foregroundColor: color.nsColor, .shadow: shadow,
        ])
    }

    private var bubbleString: NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: Self.bubbleFont, .foregroundColor: NSColor.white])
    }

    private var bubbleRect: CGRect? {
        guard kind == .step, !text.isEmpty, let c = points.first else { return nil }
        let size = bubbleString.size()
        return CGRect(x: c.x + stepRadius + 6, y: c.y - size.height / 2 - 6, width: ceil(size.width) + 20, height: ceil(size.height) + 12)
    }

    var bounds: CGRect {
        guard let p = points.first else { return .zero }
        switch kind {
        case .rect, .ellipse, .blur, .pixelate:
            return rect
        case .line, .arrow, .pen, .highlighter:
            let xs = points.map(\.x), ys = points.map(\.y)
            let pad = kind == .highlighter ? highlighterWidth / 2 : lineWidth / 2
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
                .insetBy(dx: -pad, dy: -pad)
        case .text:
            let size = textString.size()
            return CGRect(x: p.x, y: p.y - size.height, width: size.width, height: size.height)
        case .step:
            let circle = CGRect(x: p.x - stepRadius, y: p.y - stepRadius, width: stepRadius * 2, height: stepRadius * 2)
            return bubbleRect.map { circle.union($0) } ?? circle
        }
    }

    private var highlighterWidth: CGFloat { lineWidth * 4 + 6 }

    var isDegenerate: Bool {
        switch kind {
        case .rect, .ellipse, .blur, .pixelate: rect.width < 3 || rect.height < 3
        case .line, .arrow: points[0].distance(to: points[1]) < 3
        case .pen, .highlighter: points.count < 2
        case .text: text.isEmpty
        case .step: false
        }
    }

    func hitTest(_ p: CGPoint) -> Bool {
        let tolerance = max(6, lineWidth)
        switch kind {
        case .line, .arrow:
            return p.distance(toSegment: points[0], points[1]) <= tolerance
        case .pen, .highlighter:
            let extra = kind == .highlighter ? highlighterWidth / 2 : 0
            return zip(points, points.dropFirst()).contains { p.distance(toSegment: $0, $1) <= tolerance + extra }
        default:
            return bounds.insetBy(dx: -4, dy: -4).contains(p)
        }
    }

    // Box kinds: corners bl, br, tr, tl (opposite corner = (i + 2) % 4). Lines: endpoints.
    var handles: [CGPoint] {
        switch kind {
        case .rect, .ellipse, .blur, .pixelate:
            let r = rect
            return [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY),
                    CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.minX, y: r.maxY)]
        case .line, .arrow:
            return points
        default:
            return []
        }
    }

    mutating func moveHandle(_ index: Int, to p: CGPoint) {
        switch kind {
        case .rect, .ellipse, .blur, .pixelate: points = [handles[(index + 2) % 4], p]
        case .line, .arrow: points[index] = p
        default: break
        }
    }

    mutating func offset(by d: CGPoint) {
        points = points.map { $0 + d }
    }

    func draw(_ rc: RenderContext) {
        let c = color.nsColor
        switch kind {
        case .rect:
            let path = NSBezierPath(roundedRect: rect, xRadius: lineWidth, yRadius: lineWidth)
            path.lineWidth = lineWidth
            c.setStroke()
            path.stroke()
        case .ellipse:
            let path = NSBezierPath(ovalIn: rect)
            path.lineWidth = lineWidth
            c.setStroke()
            path.stroke()
        case .line, .pen:
            strokePolyline(points, width: lineWidth, color: c, cap: .round)
        case .highlighter:
            strokePolyline(points, width: highlighterWidth, color: c.withAlphaComponent(0.4), cap: .square)
        case .arrow:
            drawArrow(c)
        case .text:
            textString.draw(at: bounds.origin)
        case .step:
            drawStep(c)
        case .blur, .pixelate:
            guard let image = kind == .blur ? rc.blurred : rc.pixelated, let ctx = NSGraphicsContext.current?.cgContext else { return }
            ctx.saveGState()
            ctx.clip(to: rect)
            ctx.draw(image, in: rc.canvas)
            ctx.restoreGState()
        }
    }

    private func strokePolyline(_ pts: [CGPoint], width: CGFloat, color: NSColor, cap: NSBezierPath.LineCapStyle) {
        guard let first = pts.first else { return }
        let path = NSBezierPath()
        path.move(to: first)
        pts.dropFirst().forEach { path.line(to: $0) }
        path.lineWidth = width
        path.lineCapStyle = cap
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    private func drawArrow(_ c: NSColor) {
        let a = points[0], b = points[1]
        let length = a.distance(to: b)
        guard length > 1 else { return }
        let head = min(length, max(14, lineWidth * 4))
        let angle = atan2(b.y - a.y, b.x - a.x)
        let spread: CGFloat = 0.45
        let left = CGPoint(x: b.x - head * cos(angle - spread), y: b.y - head * sin(angle - spread))
        let right = CGPoint(x: b.x - head * cos(angle + spread), y: b.y - head * sin(angle + spread))
        let shaftEnd = CGPoint(x: b.x - head * 0.8 * cos(angle), y: b.y - head * 0.8 * sin(angle))

        strokePolyline([a, shaftEnd], width: lineWidth, color: c, cap: .round)
        let tip = NSBezierPath()
        tip.move(to: b)
        tip.line(to: left)
        tip.line(to: right)
        tip.close()
        tip.lineJoinStyle = .round
        tip.lineWidth = 1
        c.set()
        tip.fill()
        tip.stroke()
    }

    private func drawStep(_ c: NSColor) {
        let center = points[0], r = stepRadius
        let circle = NSBezierPath(ovalIn: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        c.setFill()
        circle.fill()
        circle.lineWidth = 2
        NSColor.white.withAlphaComponent(0.9).setStroke()
        circle.stroke()

        let label = NSAttributedString(string: "\(number)", attributes: [
            .font: NSFont.systemFont(ofSize: r, weight: .bold),
            .foregroundColor: color.isLight ? NSColor.black : NSColor.white,
        ])
        let size = label.size()
        label.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))

        if let bubble = bubbleRect {
            NSColor(white: 0.1, alpha: 0.9).setFill()
            NSBezierPath(roundedRect: bubble, xRadius: 8, yRadius: 8).fill()
            bubbleString.draw(at: CGPoint(x: bubble.minX + 10, y: bubble.minY + 6))
        }
    }
}
