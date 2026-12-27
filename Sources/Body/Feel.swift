import LimberCore

/// 从流水账里算手感。自动测试和用户亲手抢鼠标时用同一份，数字才对得上。
public struct Feel: Sendable, CustomStringConvertible {
    /// 每一段移动里，相邻两帧速度变化占峰值的比例，取最大的一次。
    public var roughness: [Double] = []
    /// 事件间隔和一帧的差，单位秒。
    public var gaps: [Double] = []
    /// 从接到活到第一个移动。
    public var starts: [Double] = []
    /// 从用户伸手到我们的最后一个事件。
    public var yields: [Double] = []
    /// 让开到接回之间还发了几个事件，松手不算。
    public var intrusions = 0
    /// 最后一段移动，画速度曲线用。
    public var lastMove: [PathPoint] = []

    public var roughest: Double? { roughness.max() }
    /// 间隔落在 ±1.5 毫秒里的比例。
    public var steady: Double { gaps.isEmpty ? 0 : Double(gaps.filter { abs($0) <= 0.0015 }.count) / Double(gaps.count) }

    public init(_ lines: [BodyTrace.Line], step: Double) {
        var segment: [PathPoint] = [], askedAt: Double?, isAway = false, awaySince = 0.0, felt = 0.0, lastSent = 0.0

        func close() -> [PathPoint] {
            defer { segment = [] }
            guard segment.count > 4, let s = FeelStats.measure(segment, step: step) else { return [] }
            roughness.append(s.roughness)
            for (a, b) in zip(segment, segment.dropFirst()) { gaps.append(b.time - a.time - step) }
            return segment
        }

        for l in lines {
            switch l.entry {
            case .asked(_, let action):
                askedAt = action.usesRealHands ? l.time : nil
            case .sent(let e):
                lastSent = l.time
                if isAway, !e.isRelease, !e.endsScroll, l.time > awaySince { intrusions += 1 }
                if case .move(let to, _, _) = e {
                    if let t = askedAt {
                        // 等用户停手的那些不算起步慢。
                        if !isAway { starts.append(l.time - t) }
                        askedAt = nil
                    }
                    // 隔了三帧以上就是另一段。
                    if let last = segment.last, l.time - last.time > step * 3 {
                        let done = close()
                        if !done.isEmpty { lastMove = done }
                    }
                    segment.append(PathPoint(time: l.time, position: to))
                } else {
                    let done = close()
                    if !done.isEmpty { lastMove = done }
                }
            case .yielded(let when):
                isAway = true
                awaySince = l.time
                felt = when
                askedAt = nil
                yields.append(max(0, lastSent - felt))
                // 半路被抢走的这一段本来就没走完，不拿来算连贯。
                segment = []
            case .regained:
                isAway = false
            case .finished:
                let done = close()
                if !done.isEmpty { lastMove = done }
            }
        }
        let done = close()
        if !done.isEmpty { lastMove = done }
    }

    public var description: String {
        func ms(_ v: Double?) -> String { v.map { "\(Int(($0 * 1000).rounded()))" } ?? "没测" }
        return "连贯 \(roughest.map { "\(Int($0 * 100))%" } ?? "没测")，间隔合格 \(Int(steady * 100))%（\(gaps.count) 个），"
            + "起步 95% 在 \(ms(percentile(starts, 0.95))) 毫秒内，让开 95% 在 \(ms(percentile(yields, 0.95))) 毫秒内，让开以后又动了 \(intrusions) 次"
    }
}

extension BodyEvent {
    /// 滚动收尾。让开时要补上，不算抢。
    var endsScroll: Bool {
        if case .wheel(let dx, let dy, let p) = self { return dx == 0 && dy == 0 && (p == .ended || p == .momentumEnded) }
        return false
    }
}
