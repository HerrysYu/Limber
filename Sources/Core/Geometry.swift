import Foundation

/// 屏幕上的一个点，或者一段位移。
///
/// 全程只用一种坐标：单位是点，原点在主屏左上角，y 向下。无障碍接口和鼠标事件本来就是这样。
/// 像素和 `NSScreen` 的左下角原点只在 `Perception/ScreenSpace.swift` 里换算，别处不做。
public struct Vec: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double

    public init(_ x: Double, _ y: Double) {
        self.x = x
        self.y = y
    }

    public static let zero = Vec(0, 0)

    public var length: Double { (x * x + y * y).squareRoot() }
    public var isFinite: Bool { x.isFinite && y.isFinite }

    /// 转 90 度，长度不变。
    public var turned: Vec { Vec(-y, x) }

    public func distance(to other: Vec) -> Double { (self - other).length }

    public static func + (a: Vec, b: Vec) -> Vec { Vec(a.x + b.x, a.y + b.y) }
    public static func - (a: Vec, b: Vec) -> Vec { Vec(a.x - b.x, a.y - b.y) }
    public static func * (a: Vec, k: Double) -> Vec { Vec(a.x * k, a.y * k) }
    public static func / (a: Vec, k: Double) -> Vec { Vec(a.x / k, a.y / k) }
}

/// 一块矩形，坐标规则同 `Vec`。
public struct Box: Hashable, Codable, Sendable {
    public var x: Double
    public var y: Double
    public var w: Double
    public var h: Double

    public init(_ x: Double, _ y: Double, _ w: Double, _ h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public var center: Vec { Vec(x + w / 2, y + h / 2) }
    public var origin: Vec { Vec(x, y) }
    public var maxX: Double { x + w }
    public var maxY: Double { y + h }
    public var area: Double { max(0, w) * max(0, h) }
    public var isEmpty: Bool { w <= 0 || h <= 0 }

    public func contains(_ p: Vec) -> Bool {
        p.x >= x && p.x < maxX && p.y >= y && p.y < maxY
    }

    public func inset(by d: Double) -> Box {
        Box(x + d, y + d, max(0, w - 2 * d), max(0, h - 2 * d))
    }

    public func intersection(_ o: Box) -> Box? {
        let l = max(x, o.x), t = max(y, o.y), r = min(maxX, o.maxX), b = min(maxY, o.maxY)
        return r > l && b > t ? Box(l, t, r - l, b - t) : nil
    }

    /// 把点夹进来，离边至少留 `margin`，免得碰到触发角。
    public func clamp(_ p: Vec, margin: Double = 0) -> Vec {
        let lowX = x + margin, highX = Swift.max(lowX, maxX - margin)
        let lowY = y + margin, highY = Swift.max(lowY, maxY - margin)
        return Vec(min(Swift.max(p.x, lowX), highX), min(Swift.max(p.y, lowY), highY))
    }
}
