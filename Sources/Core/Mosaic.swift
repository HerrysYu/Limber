import Foundation

/// 过程拼图：挑哪几帧、每格放哪、多大。画图在 `Perception/MosaicPainter.swift`。
public struct MosaicPlan: Equatable, Sendable {
    public struct Cell: Equatable, Sendable {
        /// 第几帧。
        public var frame: Int
        /// 在拼图里的位置，单位是像素。
        public var box: Box
        public var label: String
    }

    public var width: Int
    public var height: Int
    public var cells: [Cell]

    /// 从一串帧里挑最多 `limit` 张：第一帧、最接近按下那一刻的帧、最后一帧一定留着，其余均匀抽。
    public static func pick(times: [Double], press: Double?, limit: Int = 9) -> [Int] {
        guard !times.isEmpty, limit > 0 else { return [] }
        guard times.count > limit else { return Array(times.indices) }
        var keep: Set<Int> = [0, times.count - 1]
        if let press, let nearest = times.indices.min(by: { abs(times[$0] - press) < abs(times[$1] - press) }) {
            keep.insert(nearest)
        }
        for k in 0..<limit where keep.count < limit {
            keep.insert(Int((Double(k) / Double(max(limit - 1, 1)) * Double(times.count - 1)).rounded()))
        }
        // 撞上已经留着的就会少几张，在空得最大的地方补。
        while keep.count < limit {
            let s = keep.sorted()
            guard let gap = zip(s, s.dropFirst()).max(by: { $0.1 - $0.0 < $1.1 - $1.0 }), gap.1 - gap.0 > 1 else { break }
            keep.insert((gap.0 + gap.1) / 2)
        }
        return keep.sorted()
    }

    /// 每一格都是全屏画面，不裁剪。`scale` 是每格缩到屏幕的几分之几。
    public static func layout(frames: [Int], times: [Double], origin: Double, screen: (w: Double, h: Double),
                              scale: Double = 0.5, gap: Double = 0) -> MosaicPlan {
        let n = max(frames.count, 1)
        let columns = min(3, Int(Double(n).squareRoot().rounded(.up)))
        let rows = Int((Double(n) / Double(columns)).rounded(.up))
        let w = (screen.w * scale).rounded(), h = (screen.h * scale).rounded()
        let cells = frames.enumerated().map { i, f -> Cell in
            let c = Double(i % columns), r = Double(i / columns)
            let ms = Int(((times[f] - origin) * 1000).rounded())
            return Cell(frame: f, box: Box(c * (w + gap), r * (h + gap), w, h), label: ms >= 0 ? "+\(ms) ms" : "\(ms) ms")
        }
        return MosaicPlan(width: Int(Double(columns) * w + Double(columns - 1) * gap),
                          height: Int(Double(rows) * h + Double(rows - 1) * gap), cells: cells)
    }

    /// 一张图大约多少 token：每 32×32 像素算一块，再乘 1.2。以接口返回的用量为准。
    public static func estimatedTokens(width: Int, height: Int) -> Int {
        let tiles = ((width + 31) / 32) * ((height + 31) / 32)
        return Int((Double(tiles) * 1.2).rounded())
    }
}

/// 画面稳没稳：连续 200 毫秒几乎没变化就算稳，最长等 1.5 秒。
public struct StillnessTracker: Sendable {
    public var quiet = 0.200
    public var patience = 1.5
    /// 变化面积不到全屏的千分之二不算。闪烁的插入点就在这个范围里。
    public var threshold = 0.002

    private let startedAt: Double
    private var lastChange: Double

    public init(startedAt: Double) {
        self.startedAt = startedAt
        lastChange = startedAt
    }

    /// 来了一帧，`changed` 是变化面积占全屏的比例。
    public mutating func saw(changed: Double, at t: Double) {
        if changed >= threshold, t > lastChange { lastChange = t }
    }

    public enum Verdict: Equatable, Sendable { case moving, still, gaveUp }

    public func verdict(at t: Double) -> Verdict {
        if t - lastChange >= quiet { return .still }
        return t - startedAt >= patience ? .gaveUp : .moving
    }
}
