import Foundation

/// 影子光标怎么动得好看：出来、回窝、歪头、按下缩一缩、扩开的圈、打字时飘的小旗。
///
/// 去哪儿由引擎说了算，这里只管样子，不会让它晚到。只算不画，数字照设计稿的原型。
public struct GhostMotion: Sendable {

    public struct Ring: Equatable, Sendable {
        public var center: Vec
        public var radius: Double
        public var opacity: Double
    }

    public struct Look: Equatable, Sendable {
        public var position: Vec
        public var opacity: Double
        public var scale: Double
        /// 跟着走的方向歪一点，单位是度。
        public var tilt: Double
        /// 翻成黄面：手让给用户了。
        public var isYellow: Bool
        /// 打字时收成一根竖线。
        public var isCaret: Bool
        public var trail: [Ribbon.Strip]
        public var flag: [Ribbon.Strip]
        public var rings: [Ring]
    }

    public var showsTrail = true
    /// 减弱动态效果：不拖绸带，不扩圈，也不飞回窝。
    public var isStill = false

    private var position = Vec.zero
    private var presence = 0.0
    private var tilt = 0.0
    private var press = 0.0
    private var ringAt: Vec?
    private var ringAge = 0.0
    private var trail = RibbonTrail()
    private var lastPose = GhostFrame.Pose.away
    private var isYellow = false

    public init() {}

    /// 走一帧。返回 nil 就是什么都不用画，界面可以歇着。
    public mutating func advance(_ g: GhostFrame, isYielded: Bool, perch: Vec, now: Double, dt: Double) -> Look? {
        let isOut = g.pose != .away
        if isOut {
            if lastPose == .away, presence < 0.05 { trail.clear() }
            position = g.position
            isYellow = false
        } else if presence > 0 {
            if lastPose != .away { isYellow = isYielded }
            // 回窝：一边缩小变淡，一边往浮窗里收。
            if !isStill { position = position + (perch - position) * (1 - exp(-dt / 0.070)) }
        }

        if isStill {
            presence = isOut ? 1 : 0
        } else {
            presence += ((isOut ? 1 : 0) - presence) * (1 - exp(-dt / (isOut ? 0.040 : 0.090)))
        }
        if !isOut, presence < 0.02 {
            presence = 0
            tilt = 0
            press = 0
            ringAt = nil
            trail.clear()
            lastPose = .away
            return nil
        }

        let isDown = g.pose == .pressing || g.pose == .carrying
        if isDown, lastPose != .pressing, lastPose != .carrying {
            press = 1
            ringAt = position
            ringAge = 0
        }
        // 拎着东西的时候一直缩着，放手才弹回来。
        press = g.pose == .carrying ? max(press * exp(-dt / 0.080), 0.5) : press * exp(-dt / 0.080)
        ringAge += dt
        if ringAge > 0.26 { ringAt = nil }

        let lean = isOut ? min(20, max(-20, g.velocity.x * 0.0117)) : 0
        tilt += (lean - tilt) * (1 - exp(-dt / 0.058))
        trail.add(position, at: now)
        lastPose = g.pose

        var rings: [Ring] = []
        if let c = ringAt, !isStill {
            // 一里一外两个圈，外面那个跑得快、淡一些。
            let u = ringAge / 0.26, out = 1 - pow(1 - u, 3)
            rings.append(Ring(center: c, radius: 6 + 9 * out, opacity: (1 - u) * presence))
            rings.append(Ring(center: c, radius: 6 + 20 * out, opacity: 0.55 * (1 - u) * presence))
        }
        if g.pose == .carrying { rings.append(Ring(center: position + Vec(4, 4), radius: 11, opacity: presence)) }

        let isCaret = g.pose == .typing
        return Look(position: position, opacity: presence, scale: 1.3 * (1 - 0.2 * press) * (0.5 + 0.5 * presence),
                    tilt: isStill ? 0 : tilt, isYellow: isYellow, isCaret: isCaret,
                    trail: isOut && !isCaret && showsTrail && !isStill ? trail.strips(at: now, strength: presence) : [],
                    flag: isCaret ? Self.flag(at: position, now: isStill ? 0 : now) : [], rings: rings)
    }

    /// 竖线顶上飘的一小截绸带。
    static func flag(at p: Vec, now: Double) -> [Ribbon.Strip] {
        Ribbon.strips(count: 26, along: { u in p + Vec(2 + 40 * u, -9 + 6 * sin(u * 5 - now / 0.200) * u) },
                      half: { 5 * (1 - $0 * 0.6) }, angle: { $0 * 4.4 })
    }
}
