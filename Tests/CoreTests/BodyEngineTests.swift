import XCTest
@testable import LimberCore

/// 假的系统：按 120 Hz 一帧一帧地推，记下所有事件，也记下光标到了哪。
final class Rig {
    let engine: BodyEngine
    var now = 0.0
    var cursor = Vec(400, 400)
    var events: [(time: Double, event: BodyEvent)] = []
    var results: [UInt64: BodyOutcome] = [:]
    var rechecks: [UInt64] = []
    var recheckCalls: [UInt64] = []
    var pasteCalls: [UInt64] = []
    var pasteDiscards: [UInt64] = []
    private var pendingPasteReady: [UInt64] = []
    /// 核对时自动回答；nil 就不回答。
    var recheckAnswer: Bool? = true
    var autoAnswerPaste = true
    let step: Double

    init(hz: Double = 120, bounds: Box = Box(0, 0, 1512, 982)) {
        step = 1 / hz
        engine = BodyEngine(bounds: bounds)
        engine.whereIsCursor = { [unowned self] in self.cursor }
        engine.onFinish = { [unowned self] in self.results[$0] = $1 }
        engine.onRecheck = { [unowned self] in
            self.rechecks.append($0)
            self.recheckCalls.append($0)
        }
        engine.onPaste = { [unowned self] in
            self.pasteCalls.append($0)
            self.pendingPasteReady.append($0)
        }
        engine.onPasteDiscard = { [unowned self] in self.pasteDiscards.append($0) }
        _ = engine.tick(now: 0)
    }

    func take(_ out: [BodyEvent]) {
        for e in out {
            events.append((now, e))
            if case .move(let to, _, _) = e { cursor = to }
        }
    }

    func tick() {
        now += step
        take(engine.tick(now: now))
        // 外面的核对要花时间，放到这一帧之后再回答。
        let r = rechecks
        rechecks = []
        if let a = recheckAnswer { r.forEach { engine.answerRecheck(id: $0, stillThere: a, now: now) } }
        if autoAnswerPaste {
            let pending = pendingPasteReady
            pendingPasteReady = []
            pending.forEach { _ = engine.answerPasteReady(id: $0, now: now) }
        }
    }

    @discardableResult
    func answerPasteReady(_ id: UInt64) -> Bool {
        if let index = pendingPasteReady.firstIndex(of: id) { pendingPasteReady.remove(at: index) }
        return engine.answerPasteReady(id: id, now: now)
    }

    func run(_ seconds: Double) {
        let end = now + seconds
        while now < end { tick() }
    }

    func runUntilDone(_ id: UInt64, limit: Double = 10) -> BodyOutcome? {
        let end = now + limit
        while results[id] == nil, now < end { tick() }
        return results[id]
    }

    var downs: Int { events.filter { if case .button(_, true, _, _) = $0.event { return true }; return false }.count }
    var ups: Int { events.filter { if case .button(_, false, _, _) = $0.event { return true }; return false }.count }
}

final class BodyEngineTests: XCTestCase {

    func testClickLandsOnTargetAndReleases() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(1216, 654), width: 72, button: .left, count: 1), now: rig.now)
        let out = try XCTUnwrap(rig.runUntilDone(1))
        guard case .done(let report) = out else { return XCTFail("\(out)") }
        XCTAssertLessThan(rig.cursor.distance(to: Vec(1216, 654)), 1e-6)
        XCTAssertEqual(rig.downs, 1)
        XCTAssertEqual(rig.ups, 1)
        XCTAssertNil(rig.engine.heldButton)
        XCTAssertEqual(report.presses.count, 1)
        // 路上 120 到 350 毫秒，加上停两帧和按住 50 毫秒。
        XCTAssertTrue((190...480).contains(report.milliseconds), "\(report.milliseconds)")
    }

    func testMovementIsSmoothAt120Hz() throws {
        var rng = SystemRandomNumberGenerator()
        var worst = 0.0
        for i in 0..<400 {
            let rig = Rig()
            rig.cursor = Vec(.random(in: 40...1470, using: &rng), .random(in: 40...940, using: &rng))
            let to = Vec(.random(in: 40...1470, using: &rng), .random(in: 40...940, using: &rng))
            guard rig.cursor.distance(to: to) > 40 else { continue }
            rig.engine.lean(toward: to, width: 40)
            let start = PathPoint(time: rig.now, position: rig.cursor)
            rig.run(0.6)
            let path = [start] + rig.events.compactMap { e -> PathPoint? in
                if case .move(let p, _, _) = e.event { return PathPoint(time: e.time, position: p) }
                return nil
            }
            let s = try XCTUnwrap(FeelStats.measure(path, step: rig.step), "第 \(i) 次没动")
            worst = max(worst, s.roughness)
            XCTAssertLessThan(rig.cursor.distance(to: to), 1)
        }
        XCTAssertLessThanOrEqual(worst, 0.25, "相邻两帧速度变化最大 \(worst)")
    }

    /// 光标可能停在另一块屏幕上。要一路走过来，不能一步跳到边上。
    func testComingFromAnotherScreenDoesNotJump() throws {
        for start in [Vec(700, 1900), Vec(-900, 400), Vec(2400, 1500), Vec(0, 0), Vec(1511, 981)] {
            let rig = Rig()
            rig.cursor = start
            rig.engine.start(id: 1, action: .click(at: Vec(600, 300), width: 60, button: .left, count: 1), now: rig.now)
            _ = try XCTUnwrap(rig.runUntilDone(1))
            let path = [PathPoint(time: 0, position: start)] + rig.events.compactMap { e -> PathPoint? in
                if case .move(let p, _, _) = e.event { return PathPoint(time: e.time, position: p) }
                return nil
            }
            let s = try XCTUnwrap(FeelStats.measure(path, step: rig.step))
            XCTAssertLessThanOrEqual(s.roughness, 0.25, "从 \(start) 过来跳了一下")
            XCTAssertLessThan(rig.cursor.distance(to: Vec(600, 300)), 1e-6)
        }
    }

    /// 走到边上的目标，仍然离边 2 个点。
    func testStillKeepsOffTheEdges() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(0, 0), width: 10, button: .left, count: 1), now: rig.now)
        _ = try XCTUnwrap(rig.runUntilDone(1))
        XCTAssertEqual(rig.cursor, Vec(2, 2))
    }

    func testRetargetingKeepsMoving() throws {
        var rng = SystemRandomNumberGenerator()
        var worst = 0.0, slowest = Double.infinity
        for _ in 0..<400 {
            let rig = Rig()
            rig.cursor = Vec(.random(in: 40...1470, using: &rng), .random(in: 40...940, using: &rng))
            let a = Vec(.random(in: 40...1470, using: &rng), .random(in: 40...940, using: &rng))
            let b = Vec(.random(in: 40...1470, using: &rng), .random(in: 40...940, using: &rng))
            guard rig.cursor.distance(to: a) > 200, a.distance(to: b) > 200 else { continue }
            let start = PathPoint(time: rig.now, position: rig.cursor)
            rig.engine.lean(toward: a, width: 40)
            rig.run(.random(in: 0.08...0.16, using: &rng))
            let before = rig.events.count
            rig.engine.lean(toward: b, width: 40)
            rig.run(0.6)
            let points = rig.events.compactMap { e -> PathPoint? in
                if case .move(let p, _, _) = e.event { return PathPoint(time: e.time, position: p) }
                return nil
            }
            worst = max(worst, try XCTUnwrap(FeelStats.measure([start] + points, step: rig.step)).roughness)
            // 换目标的那一刻不能停下来。
            let near = Array(points[max(0, before - 2)..<min(points.count, before + 2)])
            for (p, q) in zip(near, near.dropFirst()) { slowest = min(slowest, p.position.distance(to: q.position)) }
            XCTAssertLessThan(rig.cursor.distance(to: b), 1)
        }
        XCTAssertLessThanOrEqual(worst, 0.40, "换目标时速度变化最大 \(worst)")
        XCTAssertGreaterThan(slowest, 0)
    }

    func testCursorNeverLeavesTheScreen() {
        var rng = SystemRandomNumberGenerator()
        let box = Box(0, 0, 1512, 982)
        for i in 0..<200 {
            let rig = Rig(bounds: box)
            rig.cursor = Vec(.random(in: 2...1510, using: &rng), .random(in: 2...980, using: &rng))
            // 目标故意给到屏幕外面。
            rig.engine.lean(toward: Vec(.random(in: -300...1800, using: &rng), .random(in: -300...1300, using: &rng)), width: 20)
            rig.run(0.1)
            rig.engine.lean(toward: Vec(.random(in: -300...1800, using: &rng), .random(in: -300...1300, using: &rng)), width: 20)
            rig.run(0.5)
            for e in rig.events {
                if case .move(let p, _, _) = e.event {
                    XCTAssertTrue(p.x >= 2 && p.x <= 1510 && p.y >= 2 && p.y <= 980, "第 \(i) 次跑出去了：\(p)")
                }
            }
        }
    }

    func testTakeoverGoesSilentAndPicksUpFromTheUsersSpot() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(1300, 120), width: 40, button: .left, count: 1), now: rig.now)
        rig.run(0.10)
        rig.take(rig.engine.userTookOver(now: rig.now))
        XCTAssertTrue(rig.engine.isYielded)
        let quiet = rig.events.count
        rig.cursor = Vec(80, 900) // 用户把鼠标挪走了
        rig.run(1.0)
        XCTAssertEqual(rig.events.count, quiet, "让开以后还在发事件")

        rig.engine.userLetGo(now: rig.now)
        let out = try XCTUnwrap(rig.runUntilDone(1))
        guard case .done = out else { return XCTFail("\(out)") }
        guard case .move(let first, _, _) = rig.events[quiet].event else { return XCTFail() }
        XCTAssertLessThan(first.distance(to: Vec(80, 900)), 12, "应该从用户放下的地方起步")
        XCTAssertLessThan(rig.cursor.distance(to: Vec(1300, 120)), 1)
        XCTAssertEqual(rig.downs, 1)
    }

    func testTargetGoneAfterTakeoverCancels() throws {
        let rig = Rig()
        rig.recheckAnswer = false
        rig.engine.start(id: 1, action: .click(at: Vec(1300, 120), width: 40, button: .left, count: 1), now: rig.now)
        rig.run(0.05)
        rig.take(rig.engine.userTookOver(now: rig.now))
        rig.engine.userLetGo(now: rig.now + 0.9)
        guard case .cancelled(let why, _)? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(why, .targetMoved)
        XCTAssertEqual(rig.downs, 0)
    }

    func testShadowDoesNotFightForTheMouse() throws {
        let rig = Rig()
        rig.engine.perch = Vec(560, 860)
        rig.engine.start(id: 1, action: .glide(to: Vec(200, 200), width: 60), now: rig.now)
        rig.run(0.05)
        XCTAssertTrue(rig.engine.userTookOver(now: rig.now).isEmpty)
        XCTAssertFalse(rig.engine.isYielded)
        guard case .done? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertTrue(rig.events.isEmpty, "只动影子光标，不该有真的鼠标事件")
        rig.run(0.3)
        XCTAssertLessThan(rig.engine.ghost.position.distance(to: Vec(200, 200)), 1)

        // 用户的手还在鼠标上，这时来一个真的点击：先等着，不抢。
        rig.engine.start(id: 2, action: .click(at: Vec(900, 500), width: 40, button: .left, count: 1), now: rig.now)
        XCTAssertTrue(rig.engine.isYielded)
        rig.run(1)
        XCTAssertTrue(rig.events.isEmpty)
        rig.engine.userLetGo(now: rig.now)
        guard case .done? = rig.runUntilDone(2) else { return XCTFail() }
        XCTAssertEqual(rig.downs, 1)
    }

    func testSpeakingBrakesQuicklyAndResumes() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(1300, 120), width: 40, button: .left, count: 1), now: rig.now)
        rig.run(0.12)
        rig.take(rig.engine.pause(now: rig.now))
        let asked = rig.now
        rig.run(0.5)
        let last = try XCTUnwrap(rig.events.last).time
        XCTAssertLessThanOrEqual(last - asked, 0.060, "刹车用了 \(last - asked) 秒")
        XCTAssertEqual(rig.downs, 0)
        rig.engine.resume(now: rig.now)
        guard case .done? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertLessThan(rig.cursor.distance(to: Vec(1300, 120)), 1)
    }

    func testPauseWhilePressingWaitsForRelease() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(420, 400), width: 40, button: .left, count: 2), now: rig.now)
        while rig.engine.heldButton == nil { rig.tick() }
        rig.take(rig.engine.pause(now: rig.now))
        XCTAssertNotNil(rig.engine.heldButton, "按下和松开之间不停")
        rig.run(0.2)
        XCTAssertNil(rig.engine.heldButton)
        XCTAssertTrue(rig.engine.isPaused)
        XCTAssertEqual(rig.downs, 1)
    }

    func testDragBreaksCleanly() throws {
        for byVoice in [true, false] {
            let rig = Rig()
            rig.engine.start(id: 1, action: .drag(from: Vec(300, 300), to: Vec(1200, 700), width: 60), now: rig.now)
            while rig.engine.heldButton == nil { rig.tick() }
            rig.run(0.25)
            rig.take(byVoice ? rig.engine.pause(now: rig.now) : rig.engine.userTookOver(now: rig.now))
            XCTAssertNil(rig.engine.heldButton)
            XCTAssertEqual(rig.ups, 1)
            guard case .cancelled(let why, let r)? = rig.results[1] else { return XCTFail() }
            XCTAssertEqual(why, .dragBroken)
            XCTAssertTrue(r.releasedEarly)
        }
    }

    func testDragCompletes() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .drag(from: Vec(300, 300), to: Vec(1200, 700), width: 60), now: rig.now)
        guard case .done(let r)? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(rig.downs, 1)
        XCTAssertEqual(rig.ups, 1)
        XCTAssertLessThan(rig.cursor.distance(to: Vec(1200, 700)), 1)
        XCTAssertEqual(r.presses.first?.position, Vec(300, 300))
        let held = rig.events.contains { if case .move(_, _, .left?) = $0.event { return true }; return false }
        XCTAssertTrue(held, "拖拽时的移动要带着按住的键")
    }

    func testPasteWaitsForClipboardReadyBeforeCommandV() throws {
        let rig = Rig()
        rig.autoAnswerPaste = false
        rig.engine.start(id: 1, action: .paste, now: rig.now)
        XCTAssertEqual(rig.pasteCalls, [1])
        rig.run(0.1)
        XCTAssertEqual(rig.events.count, 0)
        XCTAssertTrue(rig.answerPasteReady(1))
        rig.tick()
        let v = KeyChord(key: "v", modifiers: .command)
        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true)])
        let out = try XCTUnwrap(rig.runUntilDone(1))
        guard case .done = out else { return XCTFail("\(out)") }
        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true), .key(v, down: false)])
        XCTAssertEqual(rig.pasteCalls, [1], "剪贴板准备回话之前不能按 ⌘V")
    }

    func testPastePreparationIsRepeatedAfterTakeoverBeforeCommandV() throws {
        let rig = Rig()
        rig.autoAnswerPaste = false
        rig.engine.start(id: 1, action: .paste, now: rig.now)
        XCTAssertTrue(rig.answerPasteReady(1))

        rig.take(rig.engine.userTookOver(now: rig.now))
        XCTAssertEqual(rig.events.count, 0, "⌘V 还没按，接管时不发键盘事件")
        XCTAssertEqual(rig.pasteDiscards, [1], "把已借出的剪贴板还给用户")
        rig.run(0.5)
        XCTAssertEqual(rig.events.count, 0)

        rig.engine.userLetGo(now: rig.now)
        rig.tick()
        XCTAssertEqual(rig.pasteCalls, [1, 1], "接回后重新借出剪贴板")
        XCTAssertEqual(rig.events.count, 0, "新一轮准备完成前仍不按 ⌘V")
        XCTAssertTrue(rig.answerPasteReady(1))
        let out = try XCTUnwrap(rig.runUntilDone(1))
        guard case .done = out else { return XCTFail("\(out)") }

        let v = KeyChord(key: "v", modifiers: .command)
        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true), .key(v, down: false)])
        XCTAssertEqual(rig.pasteCalls, [1, 1])
    }

    func testPasteWithCommandVAlreadyDownOnlyReleasesItAfterTakeover() throws {
        let rig = Rig()
        rig.autoAnswerPaste = false
        rig.engine.start(id: 1, action: .paste, now: rig.now)
        XCTAssertTrue(rig.answerPasteReady(1))
        rig.tick()

        let v = KeyChord(key: "v", modifiers: .command)
        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true)])
        XCTAssertEqual(rig.engine.heldKey, v)
        rig.take(rig.engine.userTookOver(now: rig.now))
        XCTAssertNil(rig.engine.heldKey)
        let out = try XCTUnwrap(rig.results[1])
        guard case .done(let report) = out else { return XCTFail("\(out)") }
        XCTAssertTrue(report.releasedEarly)
        rig.run(0.5)

        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true), .key(v, down: false)])
        XCTAssertEqual(rig.pasteCalls, [1], "已经按过 ⌘V 后不重新粘贴")
        XCTAssertTrue(rig.pasteDiscards.isEmpty)
    }

    func testVoicePauseDuringPastePreparationWaitsAndThenCompletes() throws {
        let rig = Rig()
        rig.autoAnswerPaste = false
        rig.engine.start(id: 1, action: .paste, now: rig.now)
        XCTAssertEqual(rig.pasteCalls, [1])
        rig.take(rig.engine.pause(now: rig.now))
        XCTAssertEqual(rig.pasteDiscards, [1])
        XCTAssertFalse(rig.answerPasteReady(1), "暂停期间到达的旧借用结果不能发 ⌘V")
        XCTAssertTrue(rig.events.isEmpty)

        rig.engine.resume(now: rig.now)
        XCTAssertEqual(rig.pasteCalls, [1, 1], "恢复后重新准备剪贴板")
        XCTAssertTrue(rig.answerPasteReady(1))
        let out = try XCTUnwrap(rig.runUntilDone(1))
        guard case .done = out else { return XCTFail("\(out)") }
        let v = KeyChord(key: "v", modifiers: .command)
        XCTAssertEqual(rig.events.map(\.event), [.key(v, down: true), .key(v, down: false)])
        XCTAssertEqual(rig.pasteCalls, [1, 1])
    }

    /// 没东西在动就该能停心跳；有东西在动就不能停。
    func testStillnessTellsWhenFramesAreNeeded() throws {
        let rig = Rig()
        XCTAssertTrue(rig.engine.isStill(at: rig.now))
        rig.engine.lean(toward: Vec(900, 500), width: 40)
        XCTAssertFalse(rig.engine.isStill(at: rig.now))
        rig.run(1)
        XCTAssertTrue(rig.engine.isStill(at: rig.now))

        rig.engine.start(id: 1, action: .click(at: Vec(300, 300), width: 40, button: .left, count: 1), now: rig.now)
        rig.tick()
        XCTAssertFalse(rig.engine.isStill(at: rig.now))
        rig.take(rig.engine.pause(now: rig.now))
        XCTAssertFalse(rig.engine.isStill(at: rig.now), "还在刹车")
        rig.run(0.5)
        XCTAssertTrue(rig.engine.isStill(at: rig.now), "停稳了，活还在手上")
        rig.engine.resume(now: rig.now)
        XCTAssertFalse(rig.engine.isStill(at: rig.now))
        _ = try XCTUnwrap(rig.runUntilDone(1))
        rig.run(0.3)
        XCTAssertTrue(rig.engine.isStill(at: rig.now))
    }

    func testBrokenDoubleClickStartsOver() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .click(at: Vec(420, 400), width: 40, button: .left, count: 2), now: rig.now)
        while rig.engine.heldButton == nil { rig.tick() }
        rig.take(rig.engine.userTookOver(now: rig.now))
        rig.run(1)
        rig.engine.userLetGo(now: rig.now)
        guard case .done? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(rig.downs, 3, "第一下作废，重新点两下")
        XCTAssertEqual(rig.ups, 3)
    }

    func testTypingSendsFortyFiveCharactersAsPairedGlyphEvents() throws {
        let rig = Rig()
        let text = String(repeating: "abcde", count: 9) // 45 个字
        rig.engine.start(id: 1, action: .type(text), now: rig.now)
        guard case .done(let r)? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(r.typed, 45)
        let glyphEvents = rig.events.compactMap { e -> (Character, Bool)? in
            if case .glyph(let c, let down) = e.event { return (c, down) }
            return nil
        }
        XCTAssertEqual(glyphEvents.count, 90, "每个字各有一次按下和松开")
        for i in stride(from: 0, to: glyphEvents.count, by: 2) {
            XCTAssertEqual(glyphEvents[i].0, glyphEvents[i + 1].0)
            XCTAssertTrue(glyphEvents[i].1)
            XCTAssertFalse(glyphEvents[i + 1].1)
        }
        XCTAssertEqual(String(glyphEvents.filter { $0.1 }.map { $0.0 }), text)
        XCTAssertLessThan(r.milliseconds, 45 * 12 + 120)
    }

    func testTypingPausesForTakeoverAndResumesFromUnsentCharacter() throws {
        let rig = Rig()
        let text = String(repeating: "x", count: 45)
        rig.engine.start(id: 1, action: .type(text), now: rig.now)
        while rig.events.filter({ if case .glyph(_, true) = $0.event { return true }; return false }).count < 15 {
            rig.tick()
        }
        XCTAssertEqual(rig.results[1], nil)
        rig.take(rig.engine.userTookOver(now: rig.now))
        let stoppedAt = rig.events.count
        rig.run(0.5)
        XCTAssertEqual(rig.events.count, stoppedAt, "让开后一个字也不能继续发")

        rig.engine.userLetGo(now: rig.now)
        guard case .done(let report)? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(rig.recheckCalls, [1])
        XCTAssertEqual(report.typed, 45)
        let typed = rig.events.compactMap { event -> Character? in
            if case .glyph(let c, true) = event.event { return c }
            return nil
        }
        XCTAssertEqual(String(typed), text, "接回后从第一个未发出的字开始，不能重打或漏打")
    }

    func testRejectedTypeRecheckKeepsAlreadySentProgress() throws {
        let rig = Rig()
        let text = String(repeating: "x", count: 45)
        rig.engine.start(id: 1, action: .type(text), now: rig.now)
        while rig.events.filter({ if case .glyph(_, true) = $0.event { return true }; return false }).count < 15 {
            rig.tick()
        }
        rig.take(rig.engine.userTookOver(now: rig.now))
        rig.recheckAnswer = false
        rig.engine.userLetGo(now: rig.now)
        guard case .cancelled(.targetMoved, let report)? = rig.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(report.typed, 15)
        let typed = rig.events.compactMap { event -> Character? in
            if case .glyph(let c, true) = event.event { return c }
            return nil
        }
        XCTAssertEqual(String(typed), String(text.prefix(15)), "拒绝接回时保留已发出的字，不再发剩余文字")
    }

    func testScrollSendsExactTotalEvenWhenInterrupted() throws {
        let rig = Rig()
        rig.engine.start(id: 1, action: .scroll(at: Vec(500, 500), dx: 0, dy: 613), now: rig.now)
        while rig.events.filter({ if case .wheel = $0.event { return true }; return false }).count < 6 { rig.tick() }
        rig.take(rig.engine.pause(now: rig.now))
        rig.run(0.3)
        rig.engine.resume(now: rig.now)
        guard case .done? = rig.runUntilDone(1) else { return XCTFail() }
        var total = 0.0, open = false
        for e in rig.events {
            guard case .wheel(_, let dy, let phase) = e.event else { continue }
            total += dy
            switch phase {
            case .began: XCTAssertFalse(open); open = true
            case .ended: XCTAssertTrue(open); open = false
            default: break
            }
        }
        XCTAssertEqual(total, 613)
        XCTAssertFalse(open, "滚动没有收尾")
    }

    func testLeanThenClickKeepsSpeed() throws {
        let rig = Rig()
        let start = PathPoint(time: rig.now, position: rig.cursor)
        rig.engine.lean(toward: Vec(1200, 700), width: 60)
        rig.run(0.10)
        rig.engine.start(id: 1, action: .click(at: Vec(1200, 700), width: 60, button: .left, count: 1), now: rig.now)
        guard case .done? = rig.runUntilDone(1) else { return XCTFail() }
        let path = [start] + rig.events.compactMap { e -> PathPoint? in
            if case .move(let p, _, _) = e.event { return PathPoint(time: e.time, position: p) }
            return nil
        }
        let s = try XCTUnwrap(FeelStats.measure(path, step: rig.step))
        XCTAssertLessThanOrEqual(s.roughness, 0.40)
    }

    /// 随机打断很多次，任何时候都不能留下按住的键，让开之后一个事件都不能发。
    func testRandomInterruptionsNeverLeaveAnythingHeld() {
        var rng = SystemRandomNumberGenerator()
        for round in 0..<2000 {
            let rig = Rig()
            rig.recheckAnswer = Bool.random(using: &rng) ? true : false
            let actions: [BodyAction] = [
                .click(at: Vec(900, 300), width: 40, button: .left, count: Int.random(in: 1...2, using: &rng)),
                .drag(from: Vec(300, 700), to: Vec(1100, 200), width: 60),
                .scroll(at: Vec(700, 500), dx: 0, dy: 480),
                .type("hello world, this is a test"),
                .keys([KeyChord(key: "s", modifiers: .command), KeyChord(key: "return")]),
                .glide(to: Vec(200, 200), width: 40)
            ]
            var id: UInt64 = 0
            var userHere = false
            let end = 3.0
            while rig.now < end {
                if !rig.engine.isBusy, Double.random(in: 0...1, using: &rng) < 0.3 {
                    id += 1
                    rig.engine.start(id: id, action: actions.randomElement(using: &rng)!, now: rig.now)
                }
                let before = rig.events.count
                rig.tick()
                if userHere, rig.events.count > before { XCTFail("第 \(round) 轮：让开之后还在发事件"); return }
                switch Int.random(in: 0..<60, using: &rng) {
                case 0:
                    rig.take(rig.engine.userTookOver(now: rig.now))
                    userHere = true
                    if rig.engine.heldButton != nil || rig.engine.heldKey != nil {
                        XCTFail("第 \(round) 轮：让开时没松手")
                        return
                    }
                case 1 where userHere:
                    userHere = false
                    rig.engine.userLetGo(now: rig.now)
                case 2: rig.take(rig.engine.pause(now: rig.now))
                case 3: rig.engine.resume(now: rig.now)
                case 4:
                    rig.take(rig.engine.cancel(.revised, now: rig.now))
                    if rig.engine.heldButton != nil || rig.engine.heldKey != nil || rig.engine.isBusy {
                        XCTFail("第 \(round) 轮：取消之后还按着")
                        return
                    }
                default: break
                }
            }
            rig.take(rig.engine.cancel(.halted, now: rig.now))
            // 每次按下都有对应的松开。
            var buttons = 0, keys = 0
            for e in rig.events {
                switch e.event {
                case .button(_, let down, _, _): buttons += down ? 1 : -1
                case .key(_, let down): keys += down ? 1 : -1
                default: break
                }
                XCTAssertTrue((0...1).contains(buttons) && (0...1).contains(keys))
            }
            XCTAssertEqual(buttons, 0, "第 \(round) 轮：鼠标键没松")
            XCTAssertEqual(keys, 0, "第 \(round) 轮：键盘键没松")
        }
    }
}

final class HandWatchTests: XCTestCase {
    func testJitterIsIgnoredButRealMovementIsNot() {
        var w = HandWatch()
        XCTAssertFalse(w.moved(distance: 1, at: 0))
        XCTAssertFalse(w.moved(distance: 1, at: 0.02))
        XCTAssertFalse(w.moved(distance: 1, at: 0.09), "隔得太久，不累计")
        XCTAssertTrue(w.moved(distance: 2.5, at: 0.10))
    }

    func testNotFreeWhileHoldingAKey() {
        var w = HandWatch()
        w.pressed("key:56", at: 0)
        XCTAssertFalse(w.isFree(at: 5))
        w.released("key:56", at: 5)
        XCTAssertFalse(w.isFree(at: 5.5))
        XCTAssertTrue(w.isFree(at: 5.81))
    }

    func testMovingTheMouseIsNotWorking() {
        var w = HandWatch()
        XCTAssertTrue(w.moved(distance: 40, at: 1))
        XCTAssertFalse(w.isWorking(at: 1.1))
        w.pressed("mouse:0", at: 2)
        XCTAssertTrue(w.isWorking(at: 2.1))
    }

    func testDoubleEsc() {
        var e = EscWatch()
        XCTAssertFalse(e.pressed(at: 0))
        XCTAssertFalse(e.pressed(at: 1.2))
        XCTAssertTrue(e.pressed(at: 1.9))
        XCTAssertFalse(e.pressed(at: 2.0), "停过一次之后重新数")
    }
}

final class KeyChordTests: XCTestCase {
    func testParsing() {
        XCTAssertEqual(KeyChord.parse("cmd+s"), KeyChord(key: "s", modifiers: .command))
        XCTAssertEqual(KeyChord.parse("Cmd+Shift+Return"), KeyChord(key: "return", modifiers: [.command, .shift]))
        XCTAssertEqual(KeyChord.parse("cmd++"), KeyChord(key: "+", modifiers: .command))
        XCTAssertEqual(KeyChord.parse("esc"), KeyChord(key: "escape"))
        XCTAssertEqual(KeyChord.parse("A"), KeyChord(key: "a", modifiers: .shift))
        XCTAssertNil(KeyChord.parse("cmd+"))
        XCTAssertNil(KeyChord.parse("hyper+x"))
        XCTAssertNil(KeyChord.parse("hello"))
    }

    // MARK: 给界面看的

    /// 界面照着速度往前估一两帧。停了还留着旧速度，影子光标就会停偏。
    func testStoppedGhostHasNoSpeed() {
        for stop in ["撤掉", "伸手", "开口"] {
            for action in [BodyAction.click(at: Vec(1200, 700), width: 40, button: .left, count: 1), .glide(to: Vec(1200, 700), width: 40)] {
                let r = Rig()
                r.engine.start(id: 1, action: action, now: r.now)
                r.run(0.08)
                XCTAssertGreaterThan(r.engine.ghost.velocity.length, 200)
                switch stop {
                case "撤掉": r.take(r.engine.cancel(.revised, now: r.now))
                case "伸手":
                    // 只动影子光标的活，用户用自己的手也不碍事。
                    if !action.usesRealHands { continue }
                    r.take(r.engine.userTookOver(now: r.now))
                default:
                    r.take(r.engine.pause(now: r.now))
                    r.run(0.1)
                }
                XCTAssertEqual(r.engine.ghost.velocity, .zero, "\(stop) \(action)")
            }
        }
        let r = Rig()
        r.engine.lean(toward: Vec(1200, 700), width: 40)
        r.run(0.08)
        r.take(r.engine.userTookOver(now: r.now))
        XCTAssertEqual(r.engine.ghost.velocity, .zero)
    }

    func testGhostIsDrawnWhereItWillBe() {
        let r = Rig()
        r.engine.start(id: 1, action: .click(at: Vec(1300, 800), width: 40, button: .left, count: 1), now: r.now)
        var lag = 0.0, off = 0.0
        while r.engine.ghost.position.distance(to: Vec(1300, 800)) > 1e-6, r.now < 1 {
            let guess = r.engine.ghost.ahead(by: r.step), was = r.engine.ghost.position
            r.tick()
            guard r.engine.ghost.pose == .gliding else { break }
            lag = max(lag, was.distance(to: r.engine.ghost.position))
            off = max(off, guess.position.distance(to: r.engine.ghost.position))
        }
        XCTAssertGreaterThan(lag, 40, "不往前估，走得最快时会落后几十个点")
        XCTAssertLessThan(off, lag / 5)
    }

    /// 请用户抢鼠标时靠它：真鼠标走过去，到了什么都不按。
    func testScrollingNothingOnlyMoves() {
        let r = Rig()
        r.engine.start(id: 1, action: .scroll(at: Vec(1000, 600), dx: 0, dy: 0), now: r.now)
        guard case .done = r.runUntilDone(1) else { return XCTFail() }
        XCTAssertEqual(r.cursor, Vec(1000, 600))
        for (_, e) in r.events {
            switch e {
            case .move(_, _, nil): break
            case .wheel(0, 0, _): break
            default: XCTFail("多做了 \(e)")
            }
        }
    }
}
