import Foundation

/// 手感指标。
public struct FeelStats: Equatable, Sendable {
    /// 相邻两帧的速度变化，占这一段峰值速度的比例，取最大的一次。
    public var roughness: Double
    /// 这一段的峰值速度，点每秒。
    public var peak: Double
    /// 事件间隔落在 `step ± 1.5` 毫秒里的比例。
    public var steadiness: Double

    /// `path` 是一次移动里光标的位置和时间。
    public static func measure(_ path: [PathPoint], step: Double) -> FeelStats? {
        guard path.count >= 3 else { return nil }
        var speeds = [0.0], gaps: [Double] = []
        for (a, b) in zip(path, path.dropFirst()) {
            let dt = b.time - a.time
            guard dt > 0 else { continue }
            gaps.append(dt)
            speeds.append(a.position.distance(to: b.position) / dt)
        }
        speeds.append(0)
        let peak = speeds.max() ?? 0
        guard peak > 0, !gaps.isEmpty else { return nil }
        let jump = zip(speeds, speeds.dropFirst()).map { abs($1 - $0) }.max() ?? 0
        let ok = gaps.filter { abs($0 - step) <= 0.0015 }.count
        return FeelStats(roughness: jump / peak, peak: peak, steadiness: Double(ok) / Double(gaps.count))
    }
}

/// 一组数里第 p 分位的值，`p` 从 0 到 1。
public func percentile(_ values: [Double], _ p: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let sorted = values.sorted()
    let i = Int((Double(sorted.count) * p).rounded(.up)) - 1
    return sorted[min(max(i, 0), sorted.count - 1)]
}
