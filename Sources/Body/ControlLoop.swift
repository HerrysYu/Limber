import Foundation
import LimberCore
import os

/// 往系统里发事件的出口。测试里换成只记账的。
public protocol EventSink: AnyObject, Sendable {
    /// 只在控制线程上调。
    func post(_ event: BodyEvent)
    /// 真光标现在在哪。
    var cursor: Vec { get }
}

/// 控制循环：一根掐表的线程，推着 `BodyEngine` 一帧一帧走。
///
/// 这根线程上只做三件事：拆信、推引擎、发事件。磁盘、网络、截图、无障碍都不许来，它们一卡，鼠标就卡。
final class ControlLoop: @unchecked Sendable {
    /// 在控制线程上做的一件小事，返回要发的事件。
    typealias Work = (BodyEngine, Double) -> [BodyEvent]

    /// 外面能看到的样子，每一帧更新一次。
    struct Snapshot: Equatable, Sendable {
        var ghost = GhostFrame.away
        /// 上面这个位置是哪一刻的。
        var ghostAt = 0.0
        var isYielded = false
        var isBusy = false
        var holdsSomething = false
        /// 现在是醒着一帧一帧走，还是睡着等信。
        var isAwake = false
    }

    private struct Shared {
        var mail: [Work] = []
        var beat = Beat(stamp: 0, period: 1.0 / 60)
        var snapshot = Snapshot()
        var isStopped = false
    }

    private let engine: BodyEngine
    private let sink: EventSink
    private let sense: HandSense
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    private let bell = DispatchSemaphore(value: 0)
    private let ended = DispatchSemaphore(value: 0)
    private let pacer = Pacer()
    private var thread: Thread?

    // 下面几个回调都在控制线程上调，不能慢。
    /// 每次拆完信、每走完一帧。用来接着做下一件。
    var onSettled: Work = { _, _ in [] }
    /// 让开了，或者接回来了。
    var onYield: (Bool) -> Void = { _ in }
    /// 醒了要心跳，睡了就不要了。
    var onAwake: (Bool) -> Void = { _ in }
    /// 发出去一个事件。量手感时用来记账。
    var onSent: ((BodyEvent, Double) -> Void)?

    // 只在控制线程上碰。
    private var userHasHands = false
    private var wasYielded = false
    private var isAwake = false
    private var due = 0.0
    private var stillFrames = 0
    private var ghostAt = 0.0

    init(engine: BodyEngine, sink: EventSink, sense: HandSense) {
        self.engine = engine
        self.sink = sink
        self.sense = sense
        engine.whereIsCursor = { [sink] in sink.cursor }
    }

    // MARK: 外面调的

    func start() {
        guard thread == nil else { return }
        // 线程自己攥着循环，直到 `stop`。
        let t = Thread { self.run() }
        t.name = "limber.body"
        t.qualityOfService = .userInteractive
        thread = t
        t.start()
    }

    /// 等控制线程松开手、真的停下来才返回。之后不会再有任何回调。
    func stop() {
        shared.withLock { $0.isStopped = true }
        guard let t = thread else { return }
        thread = nil
        bell.signal()
        if Thread.current != t { ended.wait() }
    }

    /// 放一封信。按放进来的顺序拆，马上就拆，不等下一帧。
    @discardableResult
    func post(_ work: @escaping Work) -> Bool {
        let accepted = shared.withLockUnchecked { s -> Bool in
            guard !s.isStopped else { return false }
            s.mail.append(work)
            return true
        }
        if accepted { bell.signal() }
        return accepted
    }

    /// 用户伸手了。睡着又没活的时候不用理，下次开工前会先看一眼。
    func stir() {
        if shared.withLock({ $0.snapshot.isAwake || $0.snapshot.isBusy }) { bell.signal() }
    }

    func beat(_ b: Beat) {
        guard b.period > 0.002, b.period < 0.1 else { return }
        shared.withLock { $0.beat = b }
    }

    var snapshot: Snapshot { shared.withLock { $0.snapshot } }

    // MARK: 控制线程

    private func run() {
        RealTime.adopt(period: 1.0 / 120)
        while !shared.withLock({ $0.isStopped }) {
            if isAwake { waitForFrame() } else { waitForMail() }
        }
        // 收工前手上不能还按着东西，没拆的信也要拆完，等结果的人不能一直等下去。
        let now = HostClock.now()
        emit(engine.cancel(.bodyUnavailable, now: now))
        let mail = shared.withLockUnchecked { s -> [Work] in
            defer { s.mail.removeAll(keepingCapacity: true) }
            return s.mail
        }
        for work in mail { emit(work(engine, now)) }
        emit(engine.cancel(.bodyUnavailable, now: now))
        publish()
        ended.signal()
    }

    private func waitForMail() {
        // 让开的时候还有活等着，隔一会儿看看用户停手没有。
        if userHasHands, engine.isBusy {
            _ = bell.wait(timeout: .now() + 0.020)
        } else {
            bell.wait()
        }
        let now = HostClock.now()
        // 先走一步空的，把时钟拨到现在。不然醒来第一帧会当成过了好几十毫秒，光标往前窜一截。
        emit(engine.tick(now: now))
        ghostAt = now
        openMail(now)
        guard !engine.isStill(at: now) else { return publish() }
        isAwake = true
        stillFrames = 0
        due = pacer.first(after: now, beat: shared.withLock { $0.beat })
        publish()
        onAwake(true)
    }

    private func waitForFrame() {
        let left = due - HostClock.now()
        // 离这一帧还早：睡着等，来了信马上拆。让开和撤掉都不等下一帧。
        if left > 0.0007, bell.wait(timeout: .now() + left - 0.0005) == .success {
            openMail(HostClock.now())
            return publish()
        }
        HostClock.sleep(until: due)
        openMail(HostClock.now())
        emit(engine.tick(now: due))
        emit(onSettled(engine, due))
        checkYield()
        ghostAt = due

        stillFrames = engine.isStill(at: due) ? stillFrames + 1 : 0
        if stillFrames > 12 {
            isAwake = false
            onAwake(false)
        }
        publish()
        due = pacer.next(after: due, now: HostClock.now(), beat: shared.withLock { $0.beat })
    }

    private func openMail(_ now: Double) {
        feelHands(now)
        let mail = shared.withLockUnchecked { s -> [Work] in
            defer { s.mail.removeAll(keepingCapacity: true) }
            return s.mail
        }
        for work in mail { emit(work(engine, now)) }
        emit(onSettled(engine, now))
        checkYield()
    }

    /// 用户的手在不在键鼠上。先看这个，再干别的。
    private func feelHands(_ now: Double) {
        let has = !sense.isFree(at: now)
        guard has != userHasHands else { return }
        userHasHands = has
        if has { emit(engine.userTookOver(now: now)) } else { engine.userLetGo(now: now) }
    }

    private func checkYield() {
        guard engine.isYielded != wasYielded else { return }
        wasYielded.toggle()
        onYield(wasYielded)
    }

    private func emit(_ events: [BodyEvent]) {
        for e in events {
            sink.post(e)
            onSent?(e, HostClock.now())
        }
    }

    private func publish() {
        let s = Snapshot(ghost: engine.ghost, ghostAt: ghostAt, isYielded: engine.isYielded, isBusy: engine.isBusy,
                         holdsSomething: engine.heldButton != nil || engine.heldKey != nil, isAwake: isAwake)
        shared.withLock { $0.snapshot = s }
    }
}
