import Foundation

/// 双面绸带。红的一面朝外是它在动手，翻成黄的一面是手在用户那儿。
///
/// 状态浮窗、影子光标的拖尾、首次引导的横幅都是它。这里只算形状，颜色和画法在界面层。
public enum Ribbon {
    /// 一小段四边形，和它露的是哪一面。
    public struct Strip: Equatable, Sendable {
        public var corners: [Vec]
        public var isFront: Bool
    }

    /// 沿一条中线铺开。`half` 是半宽，`angle` 是扭转角，都随着 `u` 从 0 走到 1。
    public static func strips(count n: Int, along center: (Double) -> Vec, half: (Double) -> Double,
                              angle: (Double) -> Double) -> [Strip] {
        guard n > 0 else { return [] }
        var out: [Strip] = [], last: (a: Vec, b: Vec, c: Double)?
        out.reserveCapacity(n)
        for i in 0...n {
            let u = Double(i) / Double(n), p = center(u)
            let t = center(min(1, u + 0.02)) - center(max(0, u - 0.02)), l = t.length
            let normal = l > 1e-9 ? t.turned / l : Vec(0, 1)
            let c = cos(angle(u)), h = max(0.7, half(u) * abs(c))
            let now = (a: p + normal * h, b: p - normal * h, c: c)
            if let q = last { out.append(Strip(corners: [q.a, now.a, now.b, q.b], isFront: q.c + now.c >= 0)) }
            last = now
        }
        return out
    }
}

/// 状态浮窗里的绸带现在是什么样子，和它怎么慢慢变成下一个样子。
public struct RibbonMood: Equatable, Sendable {
    public var amplitude: Double
    public var waves: Double
    public var drift: Double
    public var turns: Double
    public var roll: Double
    public var bias: Double
    public var half: Double

    public init(amplitude: Double, waves: Double, drift: Double, turns: Double, roll: Double, bias: Double, half: Double) {
        self.amplitude = amplitude
        self.waves = waves
        self.drift = drift
        self.turns = turns
        self.roll = roll
        self.bias = bias
        self.half = half
    }

    public static let idle = RibbonMood(amplitude: 4, waves: 0.8, drift: 0.22, turns: 0.16, roll: 0, bias: 0, half: 5)
    public static let listening = RibbonMood(amplitude: 13, waves: 1.3, drift: 1.5, turns: 0.12, roll: 0, bias: 0, half: 5)
    public static let thinking = RibbonMood(amplitude: 4, waves: 1, drift: 0.5, turns: 1.4, roll: 0.9, bias: 0, half: 6)
    public static let acting = RibbonMood(amplitude: 2, waves: 1, drift: 2, turns: 0, roll: 0, bias: 0, half: 2)
    public static let yielded = RibbonMood(amplitude: 0, waves: 1, drift: 0, turns: 0, roll: 0, bias: .pi, half: 7)
    public static let asking = RibbonMood(amplitude: 0, waves: 1, drift: 0, turns: 0, roll: 0, bias: 0, half: 7)
    public static let stopped = RibbonMood(amplitude: 0, waves: 1, drift: 0, turns: 0, roll: 0, bias: .pi / 2, half: 7)
    public static let done = RibbonMood(amplitude: 9, waves: 1, drift: 0.7, turns: 1, roll: 0.3, bias: 0, half: 6)
}

/// 随时间走的绸带。界面每一帧调一次 `advance`，再拿 `strips` 去画。
public struct RibbonMotion: Sendable {
    public private(set) var mood: RibbonMood
    private var wave = 0.0
    private var phase = 0.0

    public init(_ mood: RibbonMood = .idle) { self.mood = mood }

    public mutating func advance(toward goal: RibbonMood, dt: Double) {
        let k = 1 - exp(-dt / 0.090), full = 2 * Double.pi
        mood.amplitude += (goal.amplitude - mood.amplitude) * k
        mood.waves += (goal.waves - mood.waves) * k
        mood.drift += (goal.drift - mood.drift) * k
        mood.turns += (goal.turns - mood.turns) * k
        mood.roll += (goal.roll - mood.roll) * k
        mood.bias += (goal.bias - mood.bias) * k
        mood.half += (goal.half - mood.half) * k
        wave = (wave + mood.drift * dt * full).truncatingRemainder(dividingBy: full * 1000)
        if goal.roll != 0 {
            phase += mood.roll * dt * full
        } else {
            // 不滚了就翻回最近的正面，别停在半路。
            phase += ((phase / full).rounded() * full - phase) * k
        }
    }

    /// `loudness` 从 0 到 1，听的时候绸带跟着音量起伏。
    public func strips(in box: Box, loudness: Double = 1, count: Int = 40) -> [Ribbon.Strip] {
        let m = mood, k = box.h / 48, full = 2 * Double.pi, wave = wave, phase = phase
        return Ribbon.strips(count: count, along: { u in
            let envelope = sin(.pi * (0.12 + 0.88 * u))
            return Vec(box.x + box.w * u,
                       box.center.y + m.amplitude * k * loudness * sin(full * m.waves * u - wave) * envelope)
        }, half: { u in m.half * k * (0.55 + 0.45 * sin(.pi * u)) }, angle: { u in m.bias + phase + m.turns * full * u })
    }
}

/// 影子光标的拖尾：最近 260 毫秒走过的路，铺成绸带。
public struct RibbonTrail: Sendable {
    public var memory = 0.260
    private var points: [PathPoint] = []

    public init() {}

    public mutating func add(_ p: Vec, at t: Double) {
        points.append(PathPoint(time: t, position: p))
        points.removeAll { t - $0.time > memory }
    }

    public mutating func clear() { points.removeAll() }

    /// 靠近光标的一头永远是红面。走得太短就不画。
    public func strips(at now: Double, strength: Double = 1) -> [Ribbon.Strip] {
        guard points.count > 3, let first = points.first, let last = points.last else { return [] }
        let far = first.position.distance(to: last.position)
        guard far > 14, strength > 0.2 else { return [] }
        var lengths = [0.0]
        for (a, b) in zip(points, points.dropFirst()) { lengths.append(lengths.last! + a.position.distance(to: b.position)) }
        let all = lengths.last!, normal = (last.position - first.position).turned / far, points = points
        return Ribbon.strips(count: 44, along: { u in
            let want = u * all
            var i = 1
            while i < lengths.count - 1, lengths[i] < want { i += 1 }
            let span = lengths[i] - lengths[i - 1], r = span > 1e-9 ? (want - lengths[i - 1]) / span : 0
            let p = points[i - 1].position + (points[i].position - points[i - 1].position) * r
            let sway = min(18, all * 0.06) * sin(u * 8 - now / 0.070) * u * (1 - u) * 3
            return p + Vec(6, 12) + normal * sway
        }, half: { u in (1.5 + 8.5 * sin(.pi * min(1, u * 0.95 + 0.05) / 1.35)) * strength },
           angle: { u in (1 - u) * 6.6 + sin(now / 0.160) * 0.25 })
    }
}
