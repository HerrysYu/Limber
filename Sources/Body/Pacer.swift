import Foundation

/// 屏幕最近一次刷新的时刻，和多久刷新一次。
public struct Beat: Equatable, Sendable {
    public var stamp: Double
    public var period: Double
    public init(stamp: Double, period: Double) {
        self.stamp = stamp
        self.period = period
    }
}

/// 算下一帧什么时候发。
///
/// 控制线程自己掐表，屏幕的心跳只用来对相位。这台 Mac 上量过：跟着心跳回调发，只有 71% 的间隔
/// 落在 ±1.5 毫秒里；自己掐表是 99% 以上。屏幕睡了、心跳断了，也照样能走下去。
struct Pacer {
    /// 每次发在刷新之后这么久，屏幕每一帧正好拿到一个新位置。
    var lag = 0.001
    /// 相位一帧最多挪这么多，挪的时候手上也感觉不出来。
    var slew = 0.0003

    /// 刚醒来的第一帧：下一次刷新，不等更久。
    func first(after now: Double, beat: Beat) -> Double {
        let want = beat.stamp + lag, n = ((now - want) / beat.period).rounded(.up)
        let t = want + n * beat.period
        return t - now < 0.0004 ? t + beat.period : t
    }

    func next(after due: Double, now: Double, beat: Beat) -> Double {
        var t = due + beat.period
        // 卡住过就从现在接着走，不补发落下的那几帧。
        if t < now { t = now + beat.period - (now - t).truncatingRemainder(dividingBy: beat.period) }
        let off = (t - beat.stamp - lag).remainder(dividingBy: beat.period)
        return t - min(max(off, -slew), slew)
    }
}
