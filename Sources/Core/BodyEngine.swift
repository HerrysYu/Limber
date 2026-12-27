import Foundation

/// 身体的大脑：一个跟着屏幕刷新走的状态机。
///
/// 它只算账，不碰系统：每一帧调一次 `tick`，拿回这一帧该发的事件。真正发事件、读光标、听用户的手，
/// 都在 `Body/BodyDriver.swift`。这样同一套逻辑在任何平台都能测，随机打断多少次都能重放。
///
/// 只在控制循环那一个线程上用，自己不加锁。
public final class BodyEngine {

    // MARK: 外面要接的

    /// 一件事有了结果。
    public var onFinish: (UInt64, BodyOutcome) -> Void = { _, _ in }
    /// 用户停手了，请核对目标还在不在，再调 `answerRecheck`。
    public var onRecheck: (UInt64) -> Void = { _ in }
    /// 粘贴前借出剪贴板；成功后调 `answerPasteReady`。
    public var onPaste: (UInt64) -> Void = { _ in }
    /// ⌘V 还没按时放弃准备，剪贴板应还给用户。
    public var onPasteDiscard: (UInt64) -> Void = { _ in }
    /// 真光标现在在哪。只在起步和接回时问一次。
    public var whereIsCursor: () -> Vec = { .zero }

    public var bounds: Box
    public var tuning: MotionTuning
    /// 影子光标的窝，也就是状态浮窗里绸带的位置。
    public var perch: Vec = .zero

    public private(set) var ghost = GhostFrame.away
    /// 正按着的鼠标键和键盘键。打断之后必须是空的。
    public private(set) var heldButton: MouseButton?
    public private(set) var heldKey: KeyChord?

    public var isPaused: Bool { pausedByVoice }
    /// 手上有活，但用户正拿着鼠标或键盘。
    public var isYielded: Bool { userHasHands && (job?.action.usesRealHands ?? false) }
    public var isBusy: Bool { job != nil }
    public var currentJob: UInt64? { job?.id }

    /// 没有东西要一帧一帧地推，心跳可以停。
    public func isStill(at now: Double) -> Bool {
        guard real == nil, shadow == nil, ghostOffset.length < 0.05, now >= tapUntil else { return false }
        guard askedRecheckAt == nil, askedPasteAt == nil else { return false }
        return job == nil || pausedByVoice || isYielded
    }

    public init(bounds: Box, tuning: MotionTuning = MotionTuning()) {
        self.bounds = bounds
        self.tuning = tuning
    }

    // MARK: 里面的状态

    private enum Op {
        /// 真光标滑到一个点。
        case travel(to: Vec, width: Double, straight: Bool)
        /// 只有影子光标滑过去，不碰真鼠标。
        case shadow(to: Vec, width: Double)
        case rest(frames: Int)
        case hold(Double)
        case down(MouseButton, clicks: Int)
        case up(MouseButton, clicks: Int)
        /// 拖拽起步，先慢走几个点，让应用认出这是拖拽。
        case creep(toward: Vec)
        case wheel(dx: Double, dy: Double)
        case chordDown(KeyChord)
        case chordUp(KeyChord)
        case glyphs([Character])
        case pastePrepare
    }

    private struct Job {
        let id: UInt64
        let action: BodyAction
        let ops: [Op]
        var index = 0
        var report = BodyReport()
    }

    /// 一段正在走的路，和走了多久。
    private struct Track {
        var glide: Glide
        var elapsed = 0.0
        var braking = false
        var state: MotionState { glide.at(elapsed) }
        var isFinished: Bool { glide.isFinished(at: elapsed) }
    }

    private struct Wheel {
        enum Stage { case fresh, dragging, coasting }
        var totalX, totalY: Double
        var sentX = 0.0, sentY = 0.0
        var stage = Stage.fresh
        var duration: Double {
            min(0.60, max(0.18, 0.14 + max(abs(totalX), abs(totalY)) / 3200))
        }
    }

    private var job: Job?
    private var pausedByVoice = false
    /// 正按着，等松开了再停。
    private var pauseWanted = false
    private var userHasHands = false
    private var askedRecheckAt: Double?
    private var askedPasteAt: Double?

    private var cursor = MotionState.resting(at: .zero)
    private var real: Track? { didSet { settleGhost() } }
    private var shadow: Track? { didSet { settleGhost() } }
    /// 当前这一小步走了多久。
    private var elapsed = 0.0
    private var framesLeft = 0
    private var creepStart: Vec?
    private var wheel: Wheel?
    private var glyphIndex = 0
    private var glyphDebt = 0.0
    private var lastTick: Double?
    private var ghostOffset = Vec.zero
    private var tapUntil = -Double.infinity

    /// 一个字 10 毫秒。
    private let glyphPace = 0.010
    private let creepDistance = 6.0
    private let creepTime = 0.060
    private let answerTimeout = 2.0
    /// 影子光标走到这个份上就算到了，剩下的路它自己收尾。直接按元素时不用干等。
    private let shadowArrives = 0.75

    // MARK: 接活

    /// 开始做一件事。上一件没做完时不能调，排队由外面负责。
    public func start(id: UInt64, action: BodyAction, now: Double) {
        precondition(job == nil, "上一件事还没做完")
        var j = Job(id: id, action: action, ops: Self.plan(action))
        j.report.startedAt = now
        j.report.endedAt = now
        job = j
        elapsed = 0
        askedPasteAt = nil
        // 用户的手还在上面：先记下，等他停手、核对过目标再动。
        guard !isYielded else { return }
        if action.usesRealHands, real == nil { adoptCursor() }
        prepareOp(now: now)
    }

    /// 抢跑：坐标一到就先往那边滑，不按。工具调用收完之后 `start` 会接着这个速度走。
    public func lean(toward target: Vec, width: Double) {
        guard job == nil, !pausedByVoice, !userHasHands, target.isFinite else { return }
        if real == nil { adoptCursor() }
        steer(to: bounds.clamp(target, margin: tuning.edge), width: width, straight: false)
        ghost.pose = .gliding
    }

    /// 影子光标缩一下，表示按了。
    public func tap(now: Double) {
        tapUntil = now + 0.090
    }

    /// 收工，影子光标回窝。
    public func sendGhostHome() {
        guard job == nil else { return }
        real = nil
        shadow = nil
        ghost = GhostFrame(pose: .away, position: perch)
    }

    // MARK: 打断

    /// 用户开口了：停在最近的安全点。按下和松开之间不停，拖拽先放手再停。
    public func pause(now: Double) -> [BodyEvent] {
        guard !pausedByVoice, !pauseWanted else { return [] }
        discardPasteBeforeKey()
        if case .drag = job?.action, heldButton != nil {
            pausedByVoice = true
            return breakDrag(now: now)
        }
        if heldButton != nil || heldKey != nil {
            pauseWanted = true
            return []
        }
        pausedByVoice = true
        brake()
        return stopWheel()
    }

    /// 只是应了一声，接着做。
    public func resume(now: Double) {
        pauseWanted = false
        guard pausedByVoice else { return }
        pausedByVoice = false
        guard let j = job, !isYielded, askedRecheckAt == nil else { return }
        guard askedPasteAt == nil else { return }
        if j.action.usesRealHands, real == nil { adoptCursor() }
        prepareOp(now: now)
    }

    /// 用户伸手了：当帧松开自己按住的，之后一个事件都不发。
    public func userTookOver(now: Double) -> [BodyEvent] {
        guard !userHasHands else { return [] }
        userHasHands = true
        // 只动影子光标的活不抢鼠标，用户用自己的手就行。
        if let j = job, !j.action.usesRealHands { return [] }
        askedRecheckAt = nil
        discardPasteBeforeKey()
        real = nil
        cursor.velocity = .zero
        cursor.acceleration = .zero
        guard let j = job else { return [] }
        ghost.pose = .away
        if case .drag = j.action, heldButton != nil { return breakDrag(now: now) }
        let wasHolding = heldButton != nil || heldKey != nil
        let out = releaseAll() + stopWheel()
        if wasHolding { settleAfterEarlyRelease(now: now) }
        return out
    }

    /// 用户停手够久了，光标留在他放下的地方。
    public func userLetGo(now: Double) {
        guard userHasHands else { return }
        userHasHands = false
        guard let j = job, j.action.usesRealHands else { return }
        askedRecheckAt = now
        onRecheck(j.id)
    }

    public func answerRecheck(id: UInt64, stillThere: Bool, now: Double) {
        guard let j = job, j.id == id, askedRecheckAt != nil else { return }
        askedRecheckAt = nil
        guard stillThere else { return finish(.targetMoved, now: now) }
        // 打字保留当前字的位置；粘贴的未完成准备已在让手时重置。
        guard !pausedByVoice else { return }
        adoptCursor()
        prepareOp(now: now)
    }

    /// 剪贴板借出完成后才允许继续按 ⌘V。
    @discardableResult
    public func answerPasteReady(id: UInt64, now: Double) -> Bool {
        guard let j = job, j.id == id, askedPasteAt != nil,
              case .paste = j.action, !pausedByVoice, !userHasHands else { return false }
        askedPasteAt = nil
        nextOp(now: now)
        return true
    }

    /// 撤掉手上的事，松开所有按住的键。
    public func cancel(_ reason: CancelReason, now: Double) -> [BodyEvent] {
        let out = releaseAll() + stopWheel()
        pauseWanted = false
        real = nil
        shadow = nil
        cursor.velocity = .zero
        cursor.acceleration = .zero
        if job != nil { finish(reason, now: now) }
        return out
    }

    // MARK: 每一帧

    /// 走一帧，返回这一帧该发的事件。
    public func tick(now: Double) -> [BodyEvent] {
        // 卡了一下也只当过了 1/30 秒，光标不会跳。
        let dt = min(max(now - (lastTick ?? now), 0), 1.0 / 30)
        lastTick = now
        ghostOffset = ghostOffset * exp(-dt / 0.040)
        moveShadow(dt: dt)
        defer { if now < tapUntil, ghost.pose == .gliding { ghost.pose = .pressing } }
        if ghost.pose == .pressing, heldButton == nil, now >= tapUntil { ghost.pose = .gliding }

        if let t = askedRecheckAt {
            if now - t > answerTimeout { finish(.targetMoved, now: now) }
            return []
        }
        if userHasHands, job?.action.usesRealHands ?? true { return [] }
        if real?.braking == true { return moveReal(dt: dt, now: now) }
        if pausedByVoice { return [] }
        if let t = askedPasteAt {
            if now - t > answerTimeout { finish(.bodyUnavailable, now: now) }
            return []
        }
        elapsed += dt
        guard let j = job else { return moveReal(dt: dt, now: now) }
        return step(j.ops[j.index], dt: dt, now: now)
    }

    private func step(_ op: Op, dt: Double, now: Double) -> [BodyEvent] {
        switch op {
        case .travel:
            let out = moveReal(dt: dt, now: now)
            if real == nil { nextOp(now: now) }
            return out

        case .shadow:
            if (shadow.map { $0.elapsed / $0.glide.duration } ?? 1) >= shadowArrives { nextOp(now: now) }
            return []

        case .creep(let toward):
            let start = creepStart ?? cursor.position
            creepStart = start
            let u = min(elapsed / creepTime, 1), d = toward - start, l = d.length
            guard l > 0.5 else {
                nextOp(now: now)
                return []
            }
            let way = d / l, out = place(start + way * (min(creepDistance, l) * u),
                                         velocity: way * (creepDistance / creepTime), now: now)
            if u >= 1 { nextOp(now: now) }
            return out

        case .rest:
            framesLeft -= 1
            if framesLeft <= 0 { nextOp(now: now) }
            return []

        case .hold(let t):
            if elapsed >= t { nextOp(now: now) }
            return []

        case .down(let b, let clicks):
            heldButton = b
            ghost.pose = isDrag ? .carrying : .pressing
            job?.report.presses.append(PathPoint(time: now, position: cursor.position))
            let e = BodyEvent.button(b, down: true, at: cursor.position, clicks: clicks)
            nextOp(now: now)
            return [e]

        case .up(let b, let clicks):
            heldButton = nil
            ghost.pose = .gliding
            let e = BodyEvent.button(b, down: false, at: cursor.position, clicks: clicks)
            nextOp(now: now)
            settlePause()
            return [e]

        case .chordDown(let c):
            heldKey = c
            nextOp(now: now)
            return [.key(c, down: true)]

        case .chordUp(let c):
            heldKey = nil
            nextOp(now: now)
            settlePause()
            return [.key(c, down: false)]

        case .wheel:
            return wheelStep(now: now)

        case .glyphs(let chars):
            glyphDebt += dt
            var out: [BodyEvent] = []
            while glyphDebt >= glyphPace, glyphIndex < chars.count, out.count < 6 {
                glyphDebt -= glyphPace
                out.append(.glyph(chars[glyphIndex], down: true))
                out.append(.glyph(chars[glyphIndex], down: false))
                glyphIndex += 1
                job?.report.typed += 1
            }
            if glyphIndex >= chars.count { nextOp(now: now) }
            return out

        case .pastePrepare:
            return []
        }
    }

    // MARK: 小步之间

    /// 准备好当前这一小步。打断之后接着做，也从这里进。
    private func prepareOp(now: Double) {
        guard let j = job else { return }
        guard j.index < j.ops.count else { return finishDone(now: now) }
        elapsed = 0
        switch j.ops[j.index] {
        case .travel(let to, let width, let straight):
            ghost.pose = heldButton == nil ? .gliding : .carrying
            let goal = bounds.clamp(to, margin: tuning.edge), from = real?.state ?? cursor
            if from.position.distance(to: goal) < 0.5, from.velocity.length < 1 {
                real = nil
            } else {
                steer(to: goal, width: width, straight: straight)
            }
        case .shadow(let to, let width):
            steerShadow(to: to, width: width)
        case .rest(let n):
            framesLeft = n
        case .wheel(let dx, let dy):
            if wheel == nil { wheel = Wheel(totalX: dx, totalY: dy) }
        case .pastePrepare:
            guard !pausedByVoice else { return }
            askedPasteAt = now
            onPaste(j.id)
        case .glyphs:
            ghost.pose = .typing
        case .creep:
            creepStart = nil
        default:
            break
        }
    }

    private func nextOp(now: Double) {
        guard job != nil else { return }
        job!.index += 1
        glyphIndex = 0
        glyphDebt = 0
        wheel = nil
        prepareOp(now: now)
    }

    /// 刚松开，之前等着要停的现在停。
    private func settlePause() {
        guard pauseWanted else { return }
        pauseWanted = false
        pausedByVoice = true
        brake()
    }

    private func finishDone(now: Double) {
        guard var j = job else { return }
        j.report.endedAt = now
        clearJob()
        onFinish(j.id, .done(j.report))
    }

    private func finish(_ reason: CancelReason, now: Double) {
        guard var j = job else { return }
        discardPasteBeforeKey()
        j.report.endedAt = now
        clearJob()
        onFinish(j.id, .cancelled(reason, j.report))
    }

    private func clearJob() {
        job = nil
        real = nil
        wheel = nil
        creepStart = nil
        askedPasteAt = nil
        askedRecheckAt = nil
        glyphIndex = 0
        glyphDebt = 0
        elapsed = 0
        cursor.velocity = .zero
        cursor.acceleration = .zero
        if ghost.pose != .away { ghost.pose = .gliding }
    }

    // MARK: 移动

    private var isDrag: Bool {
        if case .drag = job?.action { return true }
        return false
    }

    /// 从现在的位置、速度、加速度重新规划，路上换目标也能拐过去，不停顿。
    private func steer(to goal: Vec, width: Double, straight: Bool) {
        real = Track(glide: replan(from: real?.state ?? cursor, to: goal, width: width, straight: straight))
    }

    private func steerShadow(to goal: Vec, width: Double) {
        let from: MotionState
        if let s = shadow {
            from = s.state
        } else {
            from = .resting(at: ghost.pose == .away ? perch : ghost.position)
        }
        ghostOffset = .zero
        ghost.pose = .gliding
        shadow = Track(glide: replan(from: from, to: goal, width: width, straight: false))
    }

    private func replan(from s: MotionState, to goal: Vec, width: Double, straight: Bool) -> Glide {
        // 正在动的时候已经有自己的弯了，不再加弧。
        let bow = straight || s.velocity.length > 1 ? .zero : tuning.bow(from: s.position, to: goal)
        let d = s.position.distance(to: goal)
        return Glide(from: s, to: goal, duration: tuning.duration(distance: d, targetWidth: width), bow: bow)
    }

    private func moveReal(dt: Double, now: Double) -> [BodyEvent] {
        guard var t = real else { return [] }
        t.elapsed += dt
        let done = t.isFinished
        // 最后一步直接落在目标上，不留浮点误差。
        let s = done ? MotionState.resting(at: t.glide.target) : t.state
        real = done ? nil : t
        return place(s.position, velocity: s.velocity, acceleration: s.acceleration, now: now)
    }

    /// 把真光标放到一个点上，影子光标跟着。
    private func place(_ p: Vec, velocity: Vec, acceleration: Vec = .zero, now: Double) -> [BodyEvent] {
        let old = cursor.position, to = keepInside(p)
        cursor = MotionState(position: to, velocity: velocity, acceleration: acceleration)
        ghost.position = to + ghostOffset
        ghost.velocity = velocity
        job?.report.path.append(PathPoint(time: now, position: to))
        guard to != old else { return [] }
        return [.move(to: to, delta: to - old, held: heldButton)]
    }

    /// 走在路上的点夹在屏幕里。光标从别的屏幕过来时，把它现在的位置也算进去，免得一步跳到边上。
    private func keepInside(_ p: Vec) -> Vec {
        let b = bounds.inset(by: tuning.edge), c = cursor.position
        return Vec(min(max(p.x, min(b.x, c.x)), max(b.maxX, c.x)), min(max(p.y, min(b.y, c.y)), max(b.maxY, c.y)))
    }

    private func moveShadow(dt: Double) {
        guard var t = shadow else { return }
        if pausedByVoice, !t.braking { return }
        t.elapsed += dt
        let s = t.state
        ghost.position = s.position
        ghost.velocity = t.isFinished ? .zero : s.velocity
        shadow = t.isFinished ? nil : t
    }

    /// 顺着现在的方向很快刹住，不是硬停。
    private func brake() {
        if let t = real, !t.braking {
            real = Track(glide: .brake(from: t.state, within: tuning.brake), braking: true)
        }
        if let t = shadow, !t.braking {
            shadow = Track(glide: .brake(from: t.state, within: tuning.brake), braking: true)
        }
    }

    /// 从真光标现在的位置重新起步。影子光标先贴过去，再一起走：差的那一截在几十毫秒里收掉。
    private func adoptCursor() {
        let p = whereIsCursor()
        ghostOffset = ghost.pose == .away ? .zero : ghost.position - p
        shadow = nil
        cursor = .resting(at: p)
        ghost.position = p + ghostOffset
    }

    /// 哪边都不走了，速度就是零。不清掉的话，界面照着旧速度往前估，影子光标会停偏。
    private func settleGhost() {
        if real == nil, shadow == nil { ghost.velocity = .zero }
    }

    // MARK: 滚动

    private func wheelStep(now: Double) -> [BodyEvent] {
        guard var w = wheel else {
            nextOp(now: now)
            return []
        }
        let u = min(elapsed / w.duration, 1), k = u * u * u * (10 - 15 * u + 6 * u * u)
        // 系统只收整数像素，差的零头留到下一帧，总量不会少。
        let wantX = (w.totalX * k).rounded(), wantY = (w.totalY * k).rounded()
        let dx = wantX - w.sentX, dy = wantY - w.sentY, moved = dx != 0 || dy != 0
        w.sentX = wantX
        w.sentY = wantY

        var out: [BodyEvent] = []
        switch w.stage {
        case .fresh:
            out.append(.wheel(dx: dx, dy: dy, phase: .began))
            w.stage = .dragging
            if u >= 1 { out.append(.wheel(dx: 0, dy: 0, phase: .ended)) }
        case .dragging where u >= 1:
            if moved { out.append(.wheel(dx: dx, dy: dy, phase: .changed)) }
            out.append(.wheel(dx: 0, dy: 0, phase: .ended))
        case .dragging where u >= 0.6:
            out.append(.wheel(dx: 0, dy: 0, phase: .ended))
            out.append(.wheel(dx: dx, dy: dy, phase: .momentumBegan))
            w.stage = .coasting
        case .dragging:
            if moved { out.append(.wheel(dx: dx, dy: dy, phase: .changed)) }
        case .coasting:
            if moved { out.append(.wheel(dx: dx, dy: dy, phase: .momentum)) }
            if u >= 1 { out.append(.wheel(dx: 0, dy: 0, phase: .momentumEnded)) }
        }
        wheel = w
        if u >= 1 { nextOp(now: now) }
        return out
    }

    /// 滚到一半停下。剩下的留着，接回来再滚。
    private func stopWheel() -> [BodyEvent] {
        guard let w = wheel, w.stage != .fresh else { return [] }
        wheel = Wheel(totalX: w.totalX - w.sentX, totalY: w.totalY - w.sentY)
        elapsed = 0
        return [.wheel(dx: 0, dy: 0, phase: w.stage == .dragging ? .ended : .momentumEnded)]
    }

    // MARK: 松手

    private func releaseAll() -> [BodyEvent] {
        var out: [BodyEvent] = []
        if let b = heldButton {
            out.append(.button(b, down: false, at: cursor.position, clicks: 1))
            heldButton = nil
        }
        if let k = heldKey {
            out.append(.key(k, down: false))
            heldKey = nil
        }
        if !out.isEmpty { job?.report.releasedEarly = true }
        return out
    }

    /// 暂停或让手之前，若 ⌘V 还没按，撤掉剪贴板准备并从准备步重来。
    private func discardPasteBeforeKey() {
        guard let j = job, case .paste = j.action else { return }
        let waitingForPasteKey: Bool
        if askedPasteAt != nil {
            waitingForPasteKey = true
        } else if j.index < j.ops.count, case .chordDown = j.ops[j.index] {
            waitingForPasteKey = true
        } else {
            waitingForPasteKey = false
        }
        guard waitingForPasteKey else { return }
        askedPasteAt = nil
        job?.index = 0
        elapsed = 0
        onPasteDiscard(j.id)
    }

    private func breakDrag(now: Double) -> [BodyEvent] {
        let out = releaseAll()
        finish(.dragBroken, now: now)
        ghost.pose = .away
        return out
    }

    /// 按着的时候被打断，已经替它松开了，等于这一下按完了。
    ///
    /// 单击和组合键就算做成；双击断在中间不算，接回来从头再点。
    private func settleAfterEarlyRelease(now: Double) {
        guard let j = job else { return }
        if case .click(_, _, _, let count) = j.action, count > 1 {
            job!.index = 0
            return
        }
        for i in j.index..<j.ops.count {
            switch j.ops[i] {
            case .up, .chordUp:
                job!.index = i + 1
                if i + 1 >= j.ops.count { finishDone(now: now) }
                return
            default:
                continue
            }
        }
    }

    // MARK: 把一件事拆成小步

    private static func plan(_ action: BodyAction) -> [Op] {
        switch action {
        case .glide(let to, let width):
            return [.shadow(to: to, width: width)]

        case .click(let at, let width, let button, let count):
            var ops: [Op] = [.travel(to: at, width: width, straight: false), .rest(frames: 2)]
            let n = min(max(count, 1), 3)
            for i in 1...n {
                ops += [.down(button, clicks: i), .hold(0.050), .up(button, clicks: i)]
                if i < n { ops.append(.hold(0.060)) }
            }
            return ops

        case .drag(let from, let to, let width):
            return [.travel(to: from, width: width, straight: false), .rest(frames: 2),
                    .down(.left, clicks: 1), .hold(0.080), .creep(toward: to),
                    .travel(to: to, width: width, straight: true),
                    .hold(0.080), .up(.left, clicks: 1)]

        case .scroll(let at, let dx, let dy):
            return [.travel(to: at, width: 120, straight: false), .rest(frames: 1), .wheel(dx: dx, dy: dy)]

        case .type(let text):
            return text.isEmpty ? [] : [.glyphs(Array(text))]

        case .keys(let chords):
            return chords.flatMap { [.chordDown($0), .hold(0.024), .chordUp($0), .hold(0.030)] }

        case .paste:
            let v = KeyChord(key: "v", modifiers: .command)
            return [.pastePrepare, .chordDown(v), .hold(0.024), .chordUp(v)]
        }
    }
}
