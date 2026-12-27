import Foundation
import LimberCore
import os

/// 用户的手的一个动静。
public enum HandEvent: Equatable, Sendable {
    case moved(distance: Double)
    case pressed(String)
    case released(String)
    case scrolled
    case esc
    /// 监听断了一下。
    case lostTrack
}

/// 记着用户的手在不在键鼠上。监听线程往里喂，控制线程来问。
public final class HandSense: @unchecked Sendable {
    private struct State {
        var watch = HandWatch()
        var esc = EscWatch()
        /// 最近一次真的伸手，事件本身的时间。量“让开”要多久用。
        var stirredAt = -Double.infinity
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    /// 用户伸手了，叫醒控制线程。在监听线程上调。
    var onStir: @Sendable () -> Void = {}
    /// 一秒内连按了两次 Esc。
    var onDoubleEsc: @Sendable () -> Void = {}

    public init() {}

    public var patience: Double {
        get { lock.withLock { $0.watch.patience } }
        set { lock.withLock { $0.watch.patience = newValue } }
    }

    public func take(_ event: HandEvent, at t: Double) {
        let (stirred, twice) = lock.withLock { s -> (Bool, Bool) in
            var twice = false, stirred = true
            switch event {
            case .moved(let d): stirred = s.watch.moved(distance: d, at: t)
            case .pressed(let name): s.watch.pressed(name, at: t)
            case .released(let name): s.watch.released(name, at: t)
            case .scrolled: s.watch.scrolled(at: t)
            case .lostTrack: s.watch.lostTrack(at: t)
            case .esc:
                s.watch.pressed(Self.escName, at: t)
                twice = s.esc.pressed(at: t)
            }
            if stirred { s.stirredAt = t }
            return (stirred, twice)
        }
        if stirred { onStir() }
        if twice { onDoubleEsc() }
    }

    static let escName = "k53"

    public func isFree(at t: Double) -> Bool { lock.withLock { $0.watch.isFree(at: t) } }
    public func isWorking(at t: Double) -> Bool { lock.withLock { $0.watch.isWorking(at: t) } }
    var stirredAt: Double { lock.withLock { $0.stirredAt } }

    /// 拿记着的键和系统核对一遍，早就松开的划掉。漏听一次松开，不该让助手一直等下去。
    func reconcile(isDown: (String) -> Bool) {
        let names = lock.withLock { $0.watch.holding }
        for n in names where !isDown(n) { lock.withLock { $0.watch.wasReleased(n) } }
    }
}
