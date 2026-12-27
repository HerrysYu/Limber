import Foundation

/// 某一刻的位置、速度和加速度。
public struct MotionState: Equatable, Sendable {
    public var position: Vec
    public var velocity: Vec
    public var acceleration: Vec

    public init(position: Vec, velocity: Vec = .zero, acceleration: Vec = .zero) {
        self.position = position
        self.velocity = velocity
        self.acceleration = acceleration
    }

    public static func resting(at p: Vec) -> MotionState { MotionState(position: p) }
}

/// 一根轴上的最小急动度曲线：从任意状态出发，在 `duration` 后停在 `end`，速度和加速度都归零。
public struct Quintic: Sendable {
    let c0, c1, c2, c3, c4, c5: Double
    public let duration: Double

    public init(position p0: Double, velocity v0: Double, acceleration a0: Double, end p1: Double, duration t: Double) {
        let t = max(t, 1e-4), t2 = t * t, d = p1 - p0
        duration = t
        c0 = p0
        c1 = v0
        c2 = a0 / 2
        c3 = (20 * d - 12 * v0 * t - 3 * a0 * t2) / (2 * t2 * t)
        c4 = (-30 * d + 16 * v0 * t + 3 * a0 * t2) / (2 * t2 * t2)
        c5 = (12 * d - 6 * v0 * t - a0 * t2) / (2 * t2 * t2 * t)
    }

    public func at(_ time: Double) -> (p: Double, v: Double, a: Double) {
        let t = min(max(time, 0), duration)
        let p = c0 + t * (c1 + t * (c2 + t * (c3 + t * (c4 + t * c5))))
        let v = c1 + t * (2 * c2 + t * (3 * c3 + t * (4 * c4 + t * 5 * c5)))
        let a = 2 * c2 + t * (6 * c3 + t * (12 * c4 + t * 20 * c5))
        return (p, v, a)
    }
}

/// 手感的旋钮。数字都是起步值，用户亲手试过再调。
public struct MotionTuning: Codable, Equatable, Sendable {
    /// 大于 1 更快，小于 1 更稳。
    public var speed = 1.0
    public var base = 0.080
    public var perBit = 0.070
    public var shortest = 0.120
    public var longest = 0.350
    /// 路线微微带弧，像手腕带出来的。拖拽时不带。
    public var bowRatio = 0.05
    public var bowMax = 26.0
    /// 离屏幕边至少留几个点。
    public var edge = 2.0
    /// 用户开口时，手在这么长时间里刹住。
    public var brake = 0.050

    public init() {}

    /// 远的、小的目标慢一点。
    public func duration(distance: Double, targetWidth: Double) -> Double {
        let bits = log2(max(distance, 0) / max(targetWidth, 1) + 1)
        return min(longest, max(shortest, base + perBit * bits)) / min(max(speed, 0.25), 4)
    }

    /// 弧线往外鼓多少。往右走时朝上鼓，往左走时也朝上鼓。
    public func bow(from a: Vec, to b: Vec) -> Vec {
        let d = b - a, l = d.length
        guard l > 1 else { return .zero }
        let height = min(bowMax, l * bowRatio) * (d.x >= 0 ? -1 : 1)
        return d.turned / l * height
    }
}

/// 从当前状态滑到目标。路上换目标时，用 `at(t)` 的结果当新的起点再建一段，就能拐过去，不停顿。
public struct Glide: Sendable {
    public let target: Vec
    public let duration: Double
    private let x: Quintic
    private let y: Quintic
    private let bow: Vec

    public init(from s: MotionState, to target: Vec, duration: Double, bow: Vec = .zero) {
        self.target = target
        self.duration = max(duration, 1e-4)
        self.bow = bow
        x = Quintic(position: s.position.x, velocity: s.velocity.x, acceleration: s.acceleration.x,
                    end: target.x, duration: self.duration)
        y = Quintic(position: s.position.y, velocity: s.velocity.y, acceleration: s.acceleration.y,
                    end: target.y, duration: self.duration)
    }

    public func at(_ time: Double) -> MotionState {
        let t = min(max(time, 0), duration), a = x.at(t), b = y.at(t)
        var s = MotionState(position: Vec(a.p, b.p), velocity: Vec(a.v, b.v), acceleration: Vec(a.a, b.a))
        if bow != .zero {
            // 64u³(1-u)³：两端的值、速度、加速度都是 0，不会破坏起步和落点。
            let u = t / duration, w = 1 - u
            let q = 64 * u * u * u * w * w * w
            let q1 = 192 * u * u * w * w * (1 - 2 * u) / duration
            let q2 = 384 * u * w * (1 - 5 * u + 5 * u * u) / (duration * duration)
            s.position = s.position + bow * q
            s.velocity = s.velocity + bow * q1
            s.acceleration = s.acceleration + bow * q2
        }
        return s
    }

    public func isFinished(at time: Double) -> Bool { time >= duration }

    /// 顺着现在的方向刹停。
    public static func brake(from s: MotionState, within t: Double) -> Glide {
        Glide(from: MotionState(position: s.position, velocity: s.velocity),
              to: s.position + s.velocity * (t * 0.5), duration: t)
    }
}
