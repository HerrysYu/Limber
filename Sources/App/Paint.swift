import AppKit
import LimberCore

/// 设计稿里的颜色。红色只用在“它在动手”和“放行”上。
enum Paint {
    /// 浮窗底色、主按钮。
    static let deep = color(0x123C4A)
    /// 绸带红面、影子光标。
    static let red = color(0xFF5C7A)
    /// 绸带黄面：手在用户那儿。
    static let yellow = color(0xFFD84D)
    static let tag = color(0xFFA3B3)
    static let ink = color(0x16262C)
    static let quiet = color(0x55686F)
    static let line = color(0xE1E8EA)
    static let field = color(0xEDF2F3)
    static let edge = color(0x9FB4BA)
    static let base = color(0xC6D5D9)
    static let goal = color(0x2F6473)
    /// 指标没达到。
    static let bad = color(0xA3183A)

    static func color(_ hex: UInt32, _ alpha: Double = 1) -> NSColor {
        NSColor(srgbRed: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255, blue: Double(hex & 0xff) / 255, alpha: alpha)
    }

    /// 影子光标的样子，尖在原点，y 朝下。
    static let pointer: CGPath = {
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 1.9, y: 0.6))
        p.addCurve(to: CGPoint(x: -0.5, y: 1.8), control1: CGPoint(x: 0.9, y: -0.3), control2: CGPoint(x: -0.6, y: 0.4))
        p.addLine(to: CGPoint(x: 0.9, y: 20.6))
        p.addCurve(to: CGPoint(x: 4.0, y: 21.7), control1: CGPoint(x: 1.0, y: 22.2), control2: CGPoint(x: 2.9, y: 22.9))
        p.addLine(to: CGPoint(x: 8.6, y: 16.8))
        p.addCurve(to: CGPoint(x: 10.4, y: 16.0), control1: CGPoint(x: 9.1, y: 16.3), control2: CGPoint(x: 9.7, y: 16.0))
        p.addLine(to: CGPoint(x: 17.1, y: 15.8))
        p.addCurve(to: CGPoint(x: 18.2, y: 12.7), control1: CGPoint(x: 18.7, y: 15.8), control2: CGPoint(x: 19.4, y: 13.8))
        p.closeSubpath()
        return p
    }()

    /// 菜单栏五种状态。模板图由系统按深浅色上色。
    static let menuIcon = makeMenuIcon(.off)
    private static let runningMenuIcon = makeMenuIcon(.running)
    private static let listeningMenuIcon = makeMenuIcon(.listening)
    private static let actingMenuIcon = makeMenuIcon(.acting)
    private static let yieldedMenuIcon = makeMenuIcon(.yielded)

    static func menuIcon(for state: MenuIcon) -> NSImage {
        switch state {
        case .off: return menuIcon
        case .running: return runningMenuIcon
        case .listening: return listeningMenuIcon
        case .acting: return actingMenuIcon
        case .yielded: return yieldedMenuIcon
        }
    }

    private static func makeMenuIcon(_ state: MenuIcon) -> NSImage {
        let image = NSImage(size: NSSize(width: 26, height: 18), flipped: true) { _ in
            let path = NSBezierPath()
            switch state {
            case .off, .running:
                path.move(to: NSPoint(x: 2, y: 11))
                path.curve(to: NSPoint(x: 13, y: 9), controlPoint1: NSPoint(x: 6, y: 2), controlPoint2: NSPoint(x: 10, y: 2))
                path.curve(to: NSPoint(x: 24, y: 7), controlPoint1: NSPoint(x: 16, y: 16), controlPoint2: NSPoint(x: 20, y: 16))
                path.lineWidth = state == .off ? 1.4 : 3.2
                path.lineCapStyle = .round
                NSColor.black.setStroke()
                path.stroke()
            case .listening:
                path.move(to: NSPoint(x: 2, y: 9))
                path.curve(to: NSPoint(x: 8, y: 9), controlPoint1: NSPoint(x: 3.4, y: 1.6), controlPoint2: NSPoint(x: 6.4, y: 1.6))
                path.curve(to: NSPoint(x: 14, y: 9), controlPoint1: NSPoint(x: 9.6, y: 16.4), controlPoint2: NSPoint(x: 12.6, y: 16.4))
                path.curve(to: NSPoint(x: 20, y: 9), controlPoint1: NSPoint(x: 15.6, y: 1.6), controlPoint2: NSPoint(x: 18.6, y: 1.6))
                path.curve(to: NSPoint(x: 24, y: 11), controlPoint1: NSPoint(x: 21.4, y: 13), controlPoint2: NSPoint(x: 23, y: 13))
                path.lineWidth = 3.2
                path.lineCapStyle = .round
                NSColor.black.setStroke()
                path.stroke()
            case .acting:
                path.move(to: NSPoint(x: 5, y: 2))
                path.line(to: NSPoint(x: 7.2, y: 16))
                path.line(to: NSPoint(x: 11.4, y: 11.6))
                path.line(to: NSPoint(x: 17.6, y: 11.4))
                path.close()
                path.lineWidth = 1.6
                path.lineJoinStyle = .round
                NSColor.black.setFill()
                NSColor.black.setStroke()
                path.fill()
                path.stroke()
            case .yielded:
                path.move(to: NSPoint(x: 2, y: 9))
                path.line(to: NSPoint(x: 24, y: 9))
                path.lineWidth = 6
                path.lineCapStyle = .butt
                NSColor.black.setStroke()
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }

    /// 绸带的一面。
    static func path(_ strips: [Ribbon.Strip], front: Bool) -> CGPath {
        let p = CGMutablePath()
        for s in strips where s.isFront == front {
            p.addLines(between: s.corners.map { CGPoint(x: $0.x, y: $0.y) })
            p.closeSubpath()
        }
        return p
    }
}

/// 一条绸带的两层：黄面在下，红面在上。
@MainActor
final class RibbonLayers {
    let back = CAShapeLayer(), front = CAShapeLayer()

    init(in parent: CALayer, seam: Double) {
        for (l, c) in [(back, Paint.yellow), (front, Paint.red)] {
            l.fillColor = c.cgColor
            // 描一圈同色的细边，盖住小段之间的缝。
            l.strokeColor = c.cgColor
            l.lineWidth = seam
            l.lineJoin = .round
            parent.addSublayer(l)
        }
    }

    func show(_ strips: [Ribbon.Strip]) {
        back.path = strips.isEmpty ? nil : Paint.path(strips, front: false)
        front.path = strips.isEmpty ? nil : Paint.path(strips, front: true)
    }
}

extension CALayer {
    /// 改图层时不要系统自带的渐变，每一帧我们自己说了算。
    static func atOnce(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
