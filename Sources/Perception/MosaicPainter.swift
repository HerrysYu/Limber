import CoreGraphics
import CoreText
import Foundation
import ImageIO
import LimberCore
import UniformTypeIdentifiers

/// 把几帧画面拼成一张大图，画上鼠标走过的路。挑哪几帧、怎么排在 `Core/Mosaic.swift`。
///
/// 轨迹只画在要发给模型的图上，不画在真的屏幕上。
public enum MosaicPainter {
    /// `frames` 和 `times` 一一对应；`path`、`presses` 的时间和 `times` 是同一个钟。
    /// 每一格只画到那一刻为止的路，模型才看得出先后。
    public static func paint(_ plan: MosaicPlan, frames: [CGImage], times: [Double],
                             path: [PathPoint], presses: [PathPoint], screen: Box) -> CGImage? {
        guard let g = canvas(plan.width, plan.height) else { return nil }
        for cell in plan.cells where frames.indices.contains(cell.frame) {
            let b = cell.box, k = b.w / screen.w, until = times[cell.frame]
            g.saveGState()
            g.clip(to: CGRect(b))
            draw(frames[cell.frame], in: b, on: g)
            let place = { (p: Vec) in Vec(b.x + (p.x - screen.x) * k, b.y + (p.y - screen.y) * k) }
            trail(path.filter { $0.time <= until }.map { place($0.position) }, on: g)
            for p in presses where p.time <= until { cross(place(p.position), on: g) }
            label(cell.label, at: b, on: g)
            g.restoreGState()
            g.setStrokeColor(CGColor(gray: 0, alpha: 0.6))
            g.stroke(CGRect(b).insetBy(dx: 0.5, dy: 0.5), width: 1)
        }
        return g.makeImage()
    }

    /// 左上角是原点的画布。
    public static func canvas(_ width: Int, _ height: Int) -> CGContext? {
        guard width > 0, height > 0,
              let g = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        g.translateBy(x: 0, y: CGFloat(height))
        g.scaleBy(x: 1, y: -1)
        g.interpolationQuality = .high
        return g
    }

    /// 画布翻过来了，图要再翻回去，不然是倒的。
    public static func draw(_ image: CGImage, in b: Box, on g: CGContext) {
        g.saveGState()
        g.translateBy(x: b.x, y: b.y + b.h)
        g.scaleBy(x: 1, y: -1)
        g.draw(image, in: CGRect(x: 0, y: 0, width: b.w, height: b.h))
        g.restoreGState()
    }

    static let bright = CGColor(srgbRed: 0.78, green: 1, blue: 0, alpha: 1)
    static let dark = CGColor(srgbRed: 0.05, green: 0.08, blue: 0.10, alpha: 0.9)

    /// 亮色粗线加深色描边，什么底色上都看得清。起点是空心圆。
    private static func trail(_ points: [Vec], on g: CGContext) {
        guard let first = points.first else { return }
        g.setLineCap(.round)
        g.setLineJoin(.round)
        for (color, width) in [(dark, 7.0), (bright, 3.5)] {
            g.setStrokeColor(color)
            g.setLineWidth(width)
            if points.count > 1 {
                g.beginPath()
                g.addLines(between: points.map { CGPoint(x: $0.x, y: $0.y) })
                g.strokePath()
            }
            g.strokeEllipse(in: CGRect(x: first.x - 7, y: first.y - 7, width: 14, height: 14))
        }
    }

    /// 按下去的地方。中间留空，不挡住点到的东西。
    private static func cross(_ p: Vec, on g: CGContext) {
        for (color, width) in [(dark, 6.0), (bright, 2.5)] {
            g.setStrokeColor(color)
            g.setLineWidth(width)
            for d in [Vec(1, 0), Vec(-1, 0), Vec(0, 1), Vec(0, -1)] {
                let a = p + d * 5, b = p + d * 16
                g.strokeLineSegments(between: [CGPoint(x: a.x, y: a.y), CGPoint(x: b.x, y: b.y)])
            }
        }
    }

    private static func label(_ s: String, at b: Box, on g: CGContext) {
        let font = CTFontCreateUIFontForLanguage(.emphasizedSystem, 17, nil)!
        let text = NSAttributedString(string: s, attributes: [
            .init(kCTFontAttributeName as String): font,
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)])
        let line = CTLineCreateWithAttributedString(text), size = CTLineGetBoundsWithOptions(line, [])
        g.setFillColor(CGColor(srgbRed: 0.05, green: 0.08, blue: 0.10, alpha: 0.85))
        g.fill(CGRect(x: b.x, y: b.y, width: size.width + 18, height: 28))
        g.saveGState()
        g.translateBy(x: b.x + 9, y: b.y + 20)
        g.scaleBy(x: 1, y: -1)
        g.textPosition = .zero
        CTLineDraw(line, g)
        g.restoreGState()
    }
}

extension CGRect {
    public init(_ b: Box) { self.init(x: b.x, y: b.y, width: b.w, height: b.h) }
}

extension Shot {
    /// JPEG 比 PNG 小好几倍，传得快；质量 0.85 时小字边缘还是清楚的。
    public init?(_ image: CGImage, quality: Double = 0.85) {
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(out) else { return nil }
        self.init(data: data as Data, mime: "image/jpeg", width: image.width, height: image.height)
    }
}
