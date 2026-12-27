import Foundation

/// 管着托管那一头的账：哪次转交是最新的，哪些工具调用还没回，什么时候该让模型继续。
///
/// 三条规矩：
/// 1. 身体只执行最新版本的动作。版本号在用户改主意、重新转交、喊停时加 1。
/// 2. 每个调用回一次，不多不少。过期的也要回，回 `cancelled`。
/// 3. 一轮的调用全部回完、这一轮也收尾了，才发一次 `response.create`。过期的轮次不再继续。
///
/// 喊停是例外：旧调用回完之后还要请后台走一轮，让它自己收尾。实测不这么做，它就一直占着位置，
/// 用户的下一句话永远转交不出来。收尾时它再调什么工具，一律回 `cancelled`。
public struct DelegationBook: Sendable {
    public enum Verdict: Equatable, Sendable {
        case run(revision: Int)
        /// 过期了，不执行，直接回 `cancelled`。
        case stale
        /// 重放或重复，已经处理过，什么都不用做。
        case duplicate
    }

    private struct Round: Sendable {
        var revision: Int
        var open: Set<String> = []
        var hadCalls = false
        var ended = false
        /// 用户有新话要送，虽然这一轮过期了，回完还是要继续。
        var mustContinue = false
        var continued = false
    }

    public private(set) var revision = 0
    public private(set) var isHalted = false

    /// 哪些编号算当前这件事。用户中途补话之后，同一件事可能换成没有编号的轮次接着来。
    private var current: Set<String> = []
    /// 已经请模型继续了，下一轮还没开始。
    private var awaitingRound = false
    /// 下一轮是用户补话之前就要的，来了也不算数。
    private var nextRoundIsStale = false
    /// 我们自己请后台开始了，服务器还没把这次的转交编号发回来。
    private var expectsOwn = false
    /// 喊停之后，最多再请后台走几轮来收尾。它要是一直不肯收，就不再理它。
    private var windDowns = 0
    /// 每次转交最近的那一轮。`output_item.done` 不带轮次编号，只能靠它对应。
    private var latest: [String: String] = [:]
    private var rounds: [String: Round] = [:]
    private var order: [String] = []
    private var owner: [String: String] = [:]
    private var seen: Set<String> = []

    /// 自己发起的事，在服务器给编号之前先用这个记着。事件不带编号时也归到这里。
    private static let direct = "direct"

    public init() {}

    private func key(_ delegation: String?) -> String { delegation ?? Self.direct }

    /// 还没回的调用。
    public var openCalls: [String] { rounds.values.flatMap(\.open).sorted() }

    /// 当前这件事还在不在跑。
    public var isWorking: Bool { !isHalted && (awaitingRound || rounds.values.contains(where: isLive)) }

    /// 这一轮还没走完：没收尾，有调用没回，或者回完了还没请模型继续。
    private func isLive(_ r: Round) -> Bool {
        r.revision == revision && !(r.ended && r.open.isEmpty && (r.continued || !r.hadCalls))
    }

    // MARK: 事件进来

    /// 打字和补发都是我们自己请后台开始的，服务器照样会发一个转交编号过来。
    ///
    /// 返回 true 表示这次就是它：认下编号就行，版本不变。喊停之后才到的也在这里认下，免得它又动起来。
    public mutating func adopts(_ id: String, responseID: String?) -> Bool {
        guard expectsOwn, !current.contains(id) else { return false }
        expectsOwn = false
        if !isHalted { current.insert(id) }
        if let r = responseID { open(r, for: id) }
        return true
    }

    /// GPT-Live 又转交了一次：新编号就是新版本。返回要回 `cancelled` 的旧调用。
    public mutating func delegated(_ id: String, responseID: String?) -> [String] {
        guard !current.contains(id) else { return [] }
        let stale = openCalls
        revision += 1
        isHalted = false
        current = [id]
        nextRoundIsStale = false
        awaitingRound = true
        if let r = responseID { open(r, for: id) }
        return stale
    }

    /// 本地直接发起，比如用户打字。
    public mutating func directed() -> [String] {
        let stale = openCalls
        revision += 1
        isHalted = false
        current = [Self.direct]
        nextRoundIsStale = false
        awaitingRound = true
        expectsOwn = true
        return stale
    }

    public mutating func roundStarted(delegation: String?, responseID: String) {
        open(responseID, for: key(delegation))
    }

    private mutating func open(_ responseID: String, for id: String) {
        guard rounds[responseID] == nil else { return }
        latest[id] = responseID
        order.append(responseID)
        guard current.contains(id), !isHalted else {
            rounds[responseID] = Round(revision: -1)
            return prune()
        }
        awaitingRound = false
        if nextRoundIsStale {
            nextRoundIsStale = false
            rounds[responseID] = Round(revision: -1, mustContinue: true)
        } else {
            rounds[responseID] = Round(revision: revision)
        }
        prune()
    }

    public mutating func callReady(delegation: String?, callID: String) -> Verdict {
        guard seen.insert(callID).inserted else { return .duplicate }
        let id = key(delegation)
        if latest[id] == nil {
            // 没见到这一轮开头，多半是重连漏了。按当前转交算。
            open("lost-\(callID)", for: id)
        }
        let r = latest[id]!
        owner[callID] = r
        rounds[r]!.open.insert(callID)
        rounds[r]!.hadCalls = true
        let mine = rounds[r]!.revision
        return mine == revision && !isHalted ? .run(revision: mine) : .stale
    }

    public mutating func roundEnded(delegation: String?, responseID: String) {
        if rounds[responseID] == nil { open(responseID, for: key(delegation)) }
        rounds[responseID]!.ended = true
    }

    // MARK: 本地发生的事

    /// 用户说了新要求，但 GPT-Live 没有重新转交：版本加 1，旧调用作废，回完之后带着他的原话继续。
    ///
    /// 返回要回 `cancelled` 的旧调用；`canSpeakNow` 为真时没有哪一轮在等，消息可以马上发。
    public mutating func amended() -> (stale: [String], canSpeakNow: Bool) {
        let stale = openCalls, live = rounds.filter { isLive($0.value) }.keys
        let waiting = awaitingRound && !isHalted
        revision += 1
        isHalted = false
        current.insert(Self.direct)
        for k in live { rounds[k]!.mustContinue = true }
        if live.isEmpty, waiting { nextRoundIsStale = true }
        let canSpeakNow = live.isEmpty && !waiting
        if canSpeakNow {
            awaitingRound = true
            expectsOwn = true
        }
        return (stale, canSpeakNow)
    }

    /// 喊停之后，GPT-Live 会把“停”这句话也转交一次。不算新任务：调用一律作废，只让它收尾。
    public mutating func turnsAway(_ id: String, responseID: String?) {
        windDowns = 5
        if let r = responseID { open(r, for: id) }
    }

    /// 硬停：全部作废，只让后台收尾。直到有新的转交。
    public mutating func halted() -> [String] {
        let stale = openCalls
        windDowns = 5
        revision += 1
        isHalted = true
        awaitingRound = false
        nextRoundIsStale = false
        for k in rounds.keys { rounds[k]!.mustContinue = false }
        return stale
    }

    /// 回了一个调用。返回 false 表示这个已经回过或者根本没有，别再发。
    public mutating func answered(_ callID: String) -> Bool {
        guard let r = owner.removeValue(forKey: callID), rounds[r]?.open.remove(callID) != nil else { return false }
        return true
    }

    /// 这一轮的结果是不是都回完了，该让模型继续了。每一轮只会说一次“是”。
    ///
    /// 只要还有一个调用没回，不管是哪一轮的，请求都会被拒绝，所以全部回完才算。
    public mutating func takeContinuation() -> Bool {
        guard rounds.values.allSatisfy(\.open.isEmpty) else { return false }
        guard !isHalted else { return windsDown() }
        for (k, r) in rounds where r.ended && r.open.isEmpty && !r.continued {
            guard (r.revision == revision && r.hadCalls) || r.mustContinue else { continue }
            rounds[k]!.continued = true
            rounds[k]!.mustContinue = false
            awaitingRound = true
            return true
        }
        return false
    }

    private mutating func windsDown() -> Bool {
        let waiting = rounds.filter { $0.value.ended && $0.value.hadCalls && !$0.value.continued }.keys
        guard windDowns > 0, !waiting.isEmpty else { return false }
        windDowns -= 1
        for k in waiting { rounds[k]!.continued = true }
        return true
    }

    /// 只留最近的几轮，长会话不会越积越多。没走完的不丢。
    private mutating func prune() {
        guard order.count > 48 else { return }
        let old = order.prefix(order.count - 24).filter { rounds[$0].map { $0.ended && $0.open.isEmpty } ?? true }
        let gone = Set(old)
        order.removeAll(where: gone.contains)
        gone.forEach { rounds[$0] = nil }
        latest = latest.filter { !gone.contains($0.value) }
        if seen.count > 4000 { seen = Set(owner.keys) }
    }
}

/// 按编号去重。重连会重放前 3 秒，记最近两千条足够。
public struct Deduper: Sendable {
    private var order: [String] = []
    private var ids: Set<String> = []
    private let limit: Int

    public init(limit: Int = 2000) { self.limit = limit }

    /// 第一次见返回 true。没有编号的一律放行。
    public mutating func isNew(_ id: String?) -> Bool {
        guard let id else { return true }
        guard ids.insert(id).inserted else { return false }
        order.append(id)
        if order.count > limit {
            let drop = order.count - limit / 2
            order.prefix(drop).forEach { ids.remove($0) }
            order.removeFirst(drop)
        }
        return true
    }
}
