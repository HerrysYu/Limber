import Darwin

/// 全程只用这一个时钟：开机以来的秒数。和 `CACurrentMediaTime`、屏幕刷新的时间戳是同一个。
public enum HostClock {
    private static let ticksPerSecond: Double = {
        var t = mach_timebase_info_data_t()
        mach_timebase_info(&t)
        return 1e9 * Double(t.denom) / Double(t.numer)
    }()

    public static func now() -> Double { Double(mach_absolute_time()) / ticksPerSecond }

    /// 睡到这一刻。比普通的睡准得多，只给控制线程用。
    static func sleep(until t: Double) { mach_wait_until(UInt64(max(0, t) * ticksPerSecond)) }

    /// 系统事件上的时间戳换成秒。
    ///
    /// 文档说是纳秒，有的机器上给的是时钟滴答。离现在近的那个才对。
    static func seconds(ofEvent stamp: UInt64, now: Double) -> Double {
        let asNanos = Double(stamp) / 1e9, asTicks = Double(stamp) / ticksPerSecond
        return abs(asNanos - now) <= abs(asTicks - now) ? asNanos : asTicks
    }
}

/// 把当前线程变成掐得准表的那种。失败也能用，只是没那么准。
enum RealTime {
    @discardableResult
    static func adopt(period: Double) -> Bool {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let perMilli = 1e6 * Double(info.denom) / Double(info.numer)
        var policy = thread_time_constraint_policy_data_t(period: UInt32(period * 1000 * perMilli),
                                                          computation: UInt32(0.5 * perMilli),
                                                          constraint: UInt32(2 * perMilli), preemptible: 1)
        let count = mach_msg_type_number_t(MemoryLayout<thread_time_constraint_policy_data_t>.size / MemoryLayout<integer_t>.size)
        let port = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, port) }
        return withUnsafeMutablePointer(to: &policy) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_policy_set(port, thread_policy_flavor_t(THREAD_TIME_CONSTRAINT_POLICY), $0, count) == KERN_SUCCESS
            }
        }
    }
}
