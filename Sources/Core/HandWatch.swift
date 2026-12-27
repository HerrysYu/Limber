import Foundation

/// 看着用户的手。只喂没有标记的事件，也就是用户自己动的。
///
/// 鼠标轻轻一抖不算伸手：50 毫秒内累计不到 3 个点就忽略。按键、点击、滚动立刻算。
public struct HandWatch: Sendable {
    public var jitterWindow = 0.050
    public var jitterDistance = 3.0
    /// 停手多久算真的停了。
    public var patience = 0.800

    private var recent: [(time: Double, distance: Double)] = []
    private var held: Set<String> = []
    private var lastActive = -Double.infinity
    /// 上一次敲键、点击或滚动。只动鼠标不算。
    private var lastWork = -Double.infinity

    public init() {}

    /// 鼠标动了。返回 true 表示这不是抖动，用户真的伸手了。
    public mutating func moved(distance: Double, at t: Double) -> Bool {
        recent.append((t, distance))
        recent.removeAll { t - $0.time > jitterWindow }
        guard recent.reduce(0, { $0 + $1.distance }) >= jitterDistance else { return false }
        lastActive = t
        return true
    }

    /// 键盘或鼠标按钮。`name` 用来记住谁还按着。
    public mutating func pressed(_ name: String, at t: Double) {
        held.insert(name)
        lastActive = t
        lastWork = t
    }

    public mutating func released(_ name: String, at t: Double) {
        held.remove(name)
        lastActive = t
        lastWork = t
    }

    public mutating func scrolled(at t: Double) {
        lastActive = t
        lastWork = t
    }

    /// 停手够久，并且没按着任何键。
    public func isFree(at t: Double) -> Bool { held.isEmpty && t - lastActive >= patience }

    /// 正在打字或点击。这时直接按元素也会抢走焦点，得等一等；光动鼠标不碍事。
    public func isWorking(at t: Double) -> Bool { !held.isEmpty || t - lastWork < patience }

    /// 监听断过，漏掉的松开事件补不回来，只好全当松开。
    public mutating func forgetHeld() { held.removeAll() }

    /// 监听断了：不知道用户在干什么，先当他伸手了，让身体停住。
    public mutating func lostTrack(at t: Double) {
        held.removeAll()
        lastActive = t
        lastWork = t
    }

    /// 记着还按着的键。隔一阵拿它和系统核对，漏听了松开也不会一直等下去。
    public var holding: Set<String> { held }

    /// 核对过，其实早就松开了。时间不更新，免得又多等一轮。
    public mutating func wasReleased(_ name: String) { held.remove(name) }
}

/// 一秒内连按两次 Esc 就是硬停。
public struct EscWatch: Sendable {
    public var window = 1.0
    private var last = -Double.infinity

    public init() {}

    /// 用户按下 Esc 时调，长按重复的不算。返回 true 就硬停。
    public mutating func pressed(at t: Double) -> Bool {
        let twice = t - last <= window
        // 停过一次之后重新数，免得第三下又停一次。
        last = twice ? -Double.infinity : t
        return twice
    }
}
