import Foundation
import LimberCore
import os

/// 身体的流水账。量手感时靠它算指标，平时不开。
public final class BodyTrace: @unchecked Sendable {
    public enum Entry: Equatable, Sendable {
        /// 接到一件事。
        case asked(UInt64, BodyAction)
        case finished(UInt64, BodyOutcome)
        case sent(BodyEvent)
        /// 用户伸手了。`felt` 是那个键鼠事件本身的时间。
        case yielded(felt: Double)
        case regained
    }

    public struct Line: Equatable, Sendable {
        public var time: Double
        public var entry: Entry
    }

    private let lines = OSAllocatedUnfairLock(initialState: [Line]())
    private let limit: Int

    public init(limit: Int = 60_000) {
        self.limit = limit
        // 先占好地方，免得控制线程上临时扩容卡一下。
        lines.withLock { $0.reserveCapacity(limit) }
    }

    func add(_ e: Entry, at t: Double) {
        lines.withLock { if $0.count < limit { $0.append(Line(time: t, entry: e)) } }
    }

    /// 取走到目前为止的，账本清空。
    public func take() -> [Line] {
        lines.withLock { l in
            defer { l.removeAll(keepingCapacity: true) }
            return l
        }
    }

    public var all: [Line] { lines.withLock { $0 } }
}
