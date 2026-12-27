import AppKit
import Foundation
import LimberCore
import LimberOperator
import os

/// 真的手。把任务管家的话翻成信，交给控制线程；把用户的手告诉引擎。
///
/// 判断都在 `BodyEngine` 里，这里只管接线。
public final class BodyDriver: Hands, @unchecked Sendable {

    // MARK: 外面要接的

    /// 让开了（true），或者接回来了（false）。
    public var onYield: @Sendable (Bool) -> Void = { _ in }
    /// 用户一秒内连按两次 Esc。这时手已经停了，外面再去作废任务。
    public var onHalt: @Sendable () -> Void = {}
    /// 身体醒了或者睡了。界面跟着醒，影子光标才赶得上第一帧。
    public var onAwake: @Sendable (Bool) -> Void = { _ in }
    /// 要记流水账就先放一本进来，再 `start`。
    public var trace: BodyTrace?

    private let engine: BodyEngine
    private let loop: ControlLoop
    private let sink: EventSink
    private let ear: Ear
    private let pulse: Pulse
    private let keyboard: Keyboard
    private let clipboard: ClipboardLender
    public let sense: HandSense
    /// 回调出去的事都在这儿跑，不占控制线程。
    private let outside = DispatchQueue(label: "limber.body.outside", qos: .userInitiated)
    private let guardQueue = DispatchQueue(label: "limber.body.guard", qos: .utility)
    private var checkUp: DispatchSourceTimer?

    private struct Shared {
        weak var inspector: Inspector?
        /// 每撤一次就加一，等着的人看到变了就不等了。
        var drops = 0
        var pasteAttempt: UInt64 = 0
        var pasteTask: Task<Void, Never>?
    }
    private let shared = OSAllocatedUnfairLock(uncheckedState: Shared())

    // 下面这些只在控制线程上碰。
    private struct Job {
        var id: UInt64
        var action: BodyAction
        var revision: Int
        var text: String?
        var reply: CheckedContinuation<BodyOutcome, Never>
    }
    private var waiting: [Job] = []
    private var current: Job?
    private var serial: UInt64 = 0
    /// 比它旧的动作一律不做。
    private var oldest = 0
    private var newest = 0
    private var whyDropped = CancelReason.revised

    /// 这台 Mac 上真的身体。没有辅助功能权限时能建起来，但 `start` 会返回 false。
    @MainActor
    public static func onThisMac(tuning: MotionTuning = MotionTuning()) -> BodyDriver? {
        let keyboard = Keyboard()
        guard let sink = SystemSink(keyboard: keyboard) else { return nil }
        return BodyDriver(screen: MainScreen.box, tuning: tuning, sink: sink, ear: HandListener(), pulse: ScreenPulse(),
                          keyboard: keyboard, clipboard: Clipboard())
    }

    public init(screen: Box, tuning: MotionTuning = MotionTuning(), sink: EventSink, ear: Ear, pulse: Pulse,
                keyboard: Keyboard, clipboard: ClipboardLender) {
        engine = BodyEngine(bounds: screen, tuning: tuning)
        sense = HandSense()
        loop = ControlLoop(engine: engine, sink: sink, sense: sense)
        self.sink = sink
        self.ear = ear
        self.pulse = pulse
        self.keyboard = keyboard
        self.clipboard = clipboard
        wire()
    }

    private func wire() {
        sense.onStir = { [weak loop] in loop?.stir() }
        sense.onDoubleEsc = { [weak self] in self?.hardStop() }

        engine.onFinish = { [weak self] id, outcome in self?.finished(id, outcome) }
        engine.onRecheck = { [weak self] id in
            guard let self else { return }
            let who = shared.withLockUnchecked { $0.inspector }
            Task {
                let ok = await who?.targetIsStillThere() ?? true
                self.loop.post { e, now in
                    e.answerRecheck(id: id, stillThere: ok, now: now)
                    return []
                }
            }
        }
        engine.onPaste = { [weak self] id in
            guard let self, let job = current, job.id == id, let text = job.text else { return }
            let (attempt, previous) = shared.withLockUnchecked { s -> (UInt64, Task<Void, Never>?) in
                s.pasteAttempt += 1
                return (s.pasteAttempt, s.pasteTask)
            }
            let shared = self.shared
            let clipboard = self.clipboard
            let task = Task { [weak self] in
                await previous?.value
                guard !Task.isCancelled, shared.withLockUnchecked({ $0.pasteAttempt == attempt }) else { return }
                await clipboard.lend(text)
                guard !Task.isCancelled,
                      shared.withLockUnchecked({ $0.pasteAttempt == attempt }) else {
                    clipboard.giveBack(after: 0)
                    return
                }
                guard let self else { clipboard.giveBack(after: 0); return }
                self.answerPaste(id: id, attempt: attempt)
            }
            shared.withLockUnchecked { s in
                if s.pasteAttempt == attempt { s.pasteTask = task }
                else { task.cancel() }
            }
        }
        engine.onPasteDiscard = { [weak self] id in
            guard let self, current?.id == id else { return }
            discardPaste()
        }

        loop.onSettled = { [weak self] e, now in self?.startNext(e, now) ?? [] }
        loop.onSent = { [weak self] event, t in self?.trace?.add(.sent(event), at: t) }
        loop.onAwake = { [weak self] yes in
            self?.pulse.setRunning(yes)
            self?.onAwake(yes)
        }
        loop.onYield = { [weak self] yes in
            guard let self else { return }
            trace?.add(yes ? .yielded(felt: sense.stirredAt) : .regained, at: HostClock.now())
            // 引擎在 ⌘V 前通过 onPasteDiscard 作废这次准备。
            outside.async { self.onYield(yes) }
        }
    }

    private func answerPaste(id: UInt64, attempt: UInt64) {
        let accepted = loop.post { [weak self] e, now in
            guard let self, shared.withLockUnchecked({ $0.pasteAttempt == attempt }) else { return [] }
            _ = e.answerPasteReady(id: id, now: now)
            return []
        }
        if !accepted, shared.withLockUnchecked({ $0.pasteAttempt == attempt }) {
            clipboard.giveBack(after: 0)
        }
    }

    /// 作废剪贴板准备。新一轮会等旧 Task 收尾后才借出。
    private func discardPaste() {
        let old = shared.withLockUnchecked { s -> Task<Void, Never>? in
            s.pasteAttempt += 1
            return s.pasteTask
        }
        old?.cancel()
        clipboard.giveBack(after: 0)
    }

    // MARK: 开工收工

    /// 返回 false 表示听不到用户的手，多半是没给辅助功能权限。这时一律不动键鼠。
    @discardableResult
    public func start() -> Bool {
        pulse.start { [weak loop] in loop?.beat($0) }
        loop.start()
        let t = DispatchSource.makeTimerSource(queue: guardQueue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        t.setEventHandler { [weak self] in self?.lookAfter() }
        t.resume()
        checkUp = t
        return ear.start(feeding: sense)
    }

    /// 刚给了权限，再听一次。听得到就返回 true。
    public func listenAgain() -> Bool { ear.start(feeding: sense) }

    /// 松开手，停下控制线程，把剪贴板还回去。还在等结果的都会收到“动不了”。
    public func stop() {
        checkUp?.cancel()
        checkUp = nil
        ear.stop()
        loop.stop()
        pulse.stop()
        for j in waiting { j.reply.resume(returning: .cancelled(.bodyUnavailable, BodyReport())) }
        waiting = []
        discardPaste()
    }

    deinit { stop() }

    /// 每 100 毫秒看一眼：监听还活着没有，系统是不是在等密码。这些调用不能放进控制循环。
    private func lookAfter() {
        let now = loop.snapshot
        guard now.isAwake || now.isBusy else { return }
        ear.checkUp()
        if let why = whyNot() {
            loop.post { [weak self] e, now in
                guard self?.current?.action.usesRealHands ?? true else { return [] }
                return e.cancel(why, now: now)
            }
        }
    }

    /// 现在能不能动真的键鼠。
    private func whyNot() -> CancelReason? {
        if !ear.isListening { return .bodyUnavailable }
        return SecureInput.isOn ? .secureInput : nil
    }

    // MARK: Hands

    public func perform(_ action: BodyAction, revision: Int) async -> BodyOutcome {
        if action.usesRealHands, let why = whyNot() { return .cancelled(why, BodyReport()) }
        if case .keys(let chords) = action, chords.contains(where: { keyboard.map.stroke(for: $0) == nil }) {
            return .cancelled(.noSuchKey, BodyReport())
        }
        return await submit(action, text: nil, revision: revision)
    }

    public func paste(_ text: String, revision: Int) async -> BodyOutcome {
        if let why = whyNot() { return .cancelled(why, BodyReport()) }
        await clipboard.save()
        let out = await submit(.paste, text: text, revision: revision)
        guard case .done = out else {
            clipboard.giveBack(after: 0)
            return out
        }
        let wasRead = await clipboard.waitUntilRead(within: 0.8)
        // 有的剪贴板工具会抢先来读，对方可能还没读到，所以多留一会儿。
        clipboard.giveBack(after: wasRead ? 0.25 : 0)
        return out
    }

    public func canType(_ text: String) async -> Bool {
        // 太长的贴更快；制表符和换行会变成按键，跳到别的框里去。
        !keyboard.isComposing && text.count <= 60 && !text.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    public func lean(toward point: Vec, width: Double) {
        guard whyNot() == nil else { return }
        loop.post { e, _ in
            e.lean(toward: point, width: width)
            return []
        }
    }

    public func tap() {
        loop.post { e, now in
            e.tap(now: now)
            return []
        }
    }

    public func pause() { loop.post { e, now in e.pause(now: now) } }

    public func resume() {
        loop.post { e, now in
            e.resume(now: now)
            return []
        }
    }

    public func rest() {
        loop.post { e, _ in
            e.sendGhostHome()
            return []
        }
    }

    public func drop(_ reason: CancelReason, before revision: Int) {
        shared.withLockUnchecked { $0.drops += 1 }
        loop.post { [weak self] e, now in
            guard let self else { return [] }
            oldest = max(oldest, revision)
            whyDropped = reason
            return dropOld(reason, e, now)
        }
    }

    public func waitWhileUserWorks() async {
        let mine = shared.withLockUnchecked { $0.drops }
        while sense.isWorking(at: HostClock.now()), shared.withLockUnchecked({ $0.drops }) == mine {
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    public func setInspector(_ inspector: Inspector) { shared.withLockUnchecked { $0.inspector = inspector } }

    // MARK: 设置和界面

    /// 影子光标在 `t` 这一刻的样子。界面每一帧来取，`t` 填这一帧什么时候亮。
    public func ghost(at t: Double) -> GhostFrame {
        let s = loop.snapshot
        return s.ghost.ahead(by: t - s.ghostAt)
    }
    public var isYielded: Bool { loop.snapshot.isYielded }
    public var isBusy: Bool { loop.snapshot.isBusy }
    var isAwakeForTesting: Bool { loop.snapshot.isAwake }
    /// 手上按着东西没有。打断之后必须是 false。
    public var holdsSomething: Bool { loop.snapshot.holdsSomething }

    public func set(tuning: MotionTuning, patience: Double) {
        sense.patience = patience
        loop.post { e, _ in
            e.tuning = tuning
            return []
        }
    }

    public func set(perch: Vec) {
        loop.post { e, _ in
            e.perch = perch
            return []
        }
    }

    public func set(screen: Box) {
        loop.post { e, _ in
            e.bounds = screen
            return []
        }
    }

    // MARK: 控制线程上的

    private func submit(_ action: BodyAction, text: String?, revision: Int) async -> BodyOutcome {
        await withCheckedContinuation { k in
            let accepted = loop.post { [self] _, now in
                // 版本太旧：撤掉的话先到了，这个动作才到。不做。
                guard revision >= oldest else {
                    k.resume(returning: .cancelled(whyDropped, BodyReport()))
                    return []
                }
                serial += 1
                newest = max(newest, revision)
                waiting.append(Job(id: serial, action: action, revision: revision, text: text, reply: k))
                trace?.add(.asked(serial, action), at: now)
                return []
            }
            if !accepted { k.resume(returning: .cancelled(.bodyUnavailable, BodyReport())) }
        }
    }

    private func startNext(_ e: BodyEngine, _ now: Double) -> [BodyEvent] {
        guard current == nil, !waiting.isEmpty else { return [] }
        let j = waiting.removeFirst()
        current = j
        e.start(id: j.id, action: j.action, now: now)
        return []
    }

    private func finished(_ id: UInt64, _ outcome: BodyOutcome) {
        guard let j = current, j.id == id else { return }
        current = nil
        trace?.add(.finished(id, outcome), at: HostClock.now())
        j.reply.resume(returning: outcome)
    }

    private func dropOld(_ reason: CancelReason, _ e: BodyEngine, _ now: Double) -> [BodyEvent] {
        let gone = waiting.filter { $0.revision < oldest }
        waiting.removeAll { $0.revision < oldest }
        for j in gone { j.reply.resume(returning: .cancelled(reason, BodyReport())) }
        // 手上的已经是新的，就别动它。
        if let c = current, c.revision >= oldest { return [] }
        return e.cancel(reason, now: now)
    }

    /// 连按两次 Esc：不等任务管家，当场停。
    private func hardStop() {
        shared.withLockUnchecked { $0.drops += 1 }
        loop.post { [weak self] e, now in
            guard let self else { return [] }
            oldest = max(oldest, newest + 1)
            whyDropped = .halted
            return dropOld(.halted, e, now)
        }
        outside.async { self.onHalt() }
    }
}
