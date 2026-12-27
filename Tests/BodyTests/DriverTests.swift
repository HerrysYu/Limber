import LimberCore
import LimberOperator
import XCTest
@testable import LimberBody

/// 驱动和控制线程一起跑，节奏和快慢都是量出来的。
final class DriverTests: XCTestCase {

    func testClick() async {
        let b = Bench()
        let out = await b.driver.perform(.click(at: Vec(1500, 900), width: 40, button: .left, count: 1), revision: 1)
        guard case .done(let r) = out else { return XCTFail("\(out)") }
        XCTAssertEqual(b.sink.cursor, Vec(1500, 900))
        XCTAssertEqual(r.presses.count, 1)
        XCTAssertEqual(b.sink.stillDown, [])
        XCTAssertFalse(b.driver.isBusy)
    }

    /// 路上换目标：速度变化不超过峰值 40%，也不停顿。
    func testRetargetOnTheWay() async throws {
        let b = Bench()
        b.driver.lean(toward: Vec(2200, 300), width: 40)
        await pause(0.10)
        b.driver.lean(toward: Vec(1200, 1200), width: 40)
        _ = await b.driver.perform(.click(at: Vec(1200, 1200), width: 40, button: .left, count: 1), revision: 1)
        let path = b.sink.sent.compactMap { t, e -> PathPoint? in
            if case .move(let p, _, _) = e { return PathPoint(time: t, position: p) }
            return nil
        }
        let s = try XCTUnwrap(FeelStats.measure(path, step: 1 / b.hz))
        XCTAssertLessThanOrEqual(s.roughness, 0.40)
        XCTAssertEqual(b.sink.cursor, Vec(1200, 1200))
    }

    // MARK: 过期的不做

    /// “撤掉”先到，旧动作后到：一个事件都不能发。
    func testOldRevisionArrivingLateIsRefused() async {
        let b = Bench()
        b.driver.drop(.halted, before: 5)
        let out = await b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 4)
        guard case .cancelled(.halted, _) = out else { return XCTFail("\(out)") }
        await pause(0.1)
        XCTAssertEqual(b.sink.sent.count, 0)
        guard case .done = await b.driver.perform(.keys([KeyChord(key: "escape")]), revision: 5) else { return XCTFail("新的应该能做") }
    }

    func testDropStopsWhatIsRunning() async {
        let b = Bench()
        async let out = b.driver.perform(.drag(from: Vec(600, 600), to: Vec(2000, 900), width: 40), revision: 1)
        await b.wait("按住") { b.driver.holdsSomething }
        b.driver.drop(.revised, before: 2)
        let got = await out
        guard case .cancelled = got else { return XCTFail("\(got)") }
        let n = b.sink.sent.count
        await pause(0.1)
        XCTAssertEqual(b.sink.sent.count, n, "撤了还在动")
        XCTAssertEqual(b.sink.stillDown, [])
    }

    /// 撤旧的，不能连刚交上来的新活一起撤。
    func testDropLeavesNewerWorkAlone() async {
        let b = Bench()
        async let out = b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 7)
        await b.wait("开始") { b.driver.isBusy }
        b.driver.drop(.revised, before: 7)
        guard case .done = await out else { return XCTFail("新的被撤了") }
    }

    func testDoubleEscStopsAtOnce() async {
        let b = Bench(patience: 0.02)
        let halted = expectation(description: "通知外面")
        b.driver.onHalt = { halted.fulfill() }
        async let out = b.driver.perform(.click(at: Vec(2400, 1300), width: 40, button: .left, count: 1), revision: 3)
        await b.wait("开始动") { b.sink.sent.count > 3 }
        for _ in 0..<2 {
            b.driver.sense.take(.esc, at: HostClock.now())
            b.driver.sense.take(.released("k53"), at: HostClock.now())
        }
        let got = await out
        guard case .cancelled(.halted, _) = got else { return XCTFail("\(got)") }
        await fulfillment(of: [halted], timeout: 1)
        // 停了之后，同一版的动作再来也不做。
        let again = await b.driver.perform(.keys([KeyChord(key: "return")]), revision: 3)
        guard case .cancelled(.halted, _) = again else { return XCTFail("\(again)") }
        await pause(0.05)
        guard case .done = await b.driver.perform(.keys([KeyChord(key: "return")]), revision: 4) else { return XCTFail("新的一版应该能做") }
    }

    // MARK: 让开和接回

    /// 用户的手已经在鼠标上，这时来的活要等，不能硬抢。
    func testWorkWaitsWhileTheUserIsAlreadyBusy() async {
        let b = Bench(patience: 0.15)
        b.userMoves()
        async let out = b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 1)
        await pause(0.08)
        XCTAssertEqual(b.sink.sent.count, 0)
        XCTAssertTrue(b.driver.isYielded)
        guard case .done = await out else { return XCTFail() }
        XCTAssertGreaterThan(b.inspector.asked, 0, "接回来之前要核对目标")
    }

    func testTargetGoneAfterTheGrab() async {
        let b = Bench(patience: 0.05)
        b.inspector.there = false
        async let out = b.driver.perform(.click(at: Vec(2400, 1300), width: 40, button: .left, count: 1), revision: 1)
        await b.wait("开始动") { b.sink.sent.count > 3 }
        b.userMoves()
        let got = await out
        guard case .cancelled(.targetMoved, _) = got else { return XCTFail("\(got)") }
        XCTAssertFalse(b.sink.sent.contains { if case .button = $0.event { return true }; return false })
    }

    func testYieldIsReported() async {
        let b = Bench(patience: 0.05)
        let log = Log()
        b.driver.onYield = { log.add($0 ? "让开" : "接回") }
        async let out = b.driver.perform(.click(at: Vec(2400, 1300), width: 40, button: .left, count: 1), revision: 1)
        await b.wait("开始动") { b.sink.sent.count > 3 }
        b.userMoves()
        _ = await out
        await b.wait("都通知了") { log.all.count == 2 }
        XCTAssertEqual(log.all, ["让开", "接回"])
    }

    /// 按着手不动：说话时停住，再说接着做就接着做。
    func testPauseAndResume() async {
        let b = Bench()
        async let out = b.driver.perform(.click(at: Vec(2400, 1300), width: 40, button: .left, count: 1), revision: 1)
        await b.wait("开始动") { b.sink.sent.count > 3 }
        let said = HostClock.now()
        b.driver.pause()
        await pause(0.2)
        let lastMove = b.sink.sent.last!.time
        XCTAssertLessThanOrEqual(lastMove - said, 0.070, "开口到停稳")
        let n = b.sink.sent.count
        await pause(0.1)
        XCTAssertEqual(b.sink.sent.count, n)
        b.driver.resume()
        guard case .done = await out else { return XCTFail() }
        XCTAssertEqual(b.sink.cursor, Vec(2400, 1300))
    }

    // MARK: 听不见就不动

    func testDeafBodyNeverMoves() async {
        let b = Bench()
        b.ear.isListening = false
        b.driver.lean(toward: Vec(900, 900), width: 40)
        for a in [BodyAction.click(at: Vec(900, 900), width: 40, button: .left, count: 1), .type("abc"), .keys([KeyChord(key: "a")])] {
            guard case .cancelled(.bodyUnavailable, _) = await b.driver.perform(a, revision: 1) else { return XCTFail() }
        }
        guard case .cancelled(.bodyUnavailable, _) = await b.driver.paste("abc", revision: 1) else { return XCTFail() }
        XCTAssertEqual(b.clipboard.log, [], "剪贴板也不能动")
        // 影子光标不碰键鼠，照样能走。
        guard case .done = await b.driver.perform(.glide(to: Vec(900, 900), width: 40), revision: 1) else { return XCTFail() }
        XCTAssertEqual(b.sink.sent.count, 0)
    }

    /// 做到一半监听断了，也要马上停。
    func testGoingDeafMidwayStops() async {
        let b = Bench()
        async let out = b.driver.perform(.drag(from: Vec(600, 600), to: Vec(2000, 900), width: 40), revision: 1)
        await b.wait("按住") { b.driver.holdsSomething }
        b.ear.isListening = false
        _ = await out
        XCTAssertEqual(b.sink.stillDown, [])
    }

    func testUnknownKeyIsRefused() async {
        let b = Bench()
        guard case .cancelled(.noSuchKey, _) = await b.driver.perform(.keys([KeyChord(key: "a"), KeyChord(key: "好", modifiers: .command)]), revision: 1)
        else { return XCTFail() }
        XCTAssertEqual(b.sink.sent.count, 0, "前面的也不按，免得只做一半")
    }

    /// 收工时还有活在等：每一个都要有回音，手上不能留着按住的键。
    func testStoppingAnswersEverybody() async {
        for _ in 0..<20 {
            let b = Bench()
            async let one = b.driver.perform(.drag(from: Vec(600, 600), to: Vec(2000, 900), width: 40), revision: 1)
            async let two = b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 1)
            await pause(.random(in: 0...0.35))
            b.driver.stop()
            _ = await (one, two)
            XCTAssertEqual(b.sink.stillDown, [])
            let n = b.sink.sent.count
            await pause(0.02)
            XCTAssertEqual(b.sink.sent.count, n, "停了之后还在发")
        }
    }

    /// 停止之后来的活要立刻收到回音，迟到的贴字也要还剪贴板。
    func testLateSubmitAfterStopReturnsWithoutEvents() async {
        let b = Bench()
        b.driver.stop()

        let action = await b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 1)
        guard case .cancelled(.bodyUnavailable, _) = action else { return XCTFail("停止后的动作没取消：\(action)") }

        let paste = await b.driver.paste("迟到的字", revision: 2)
        guard case .cancelled(.bodyUnavailable, _) = paste else { return XCTFail("停止后的贴字没取消：\(paste)") }
        XCTAssertEqual(Array(b.clipboard.log.suffix(2)), ["save", "back"])
        XCTAssertEqual(b.sink.sent.count, 0)
    }

    // MARK: 贴

    func testPasteBorrowsAndReturns() async {
        let b = Bench()
        guard case .done = await b.driver.paste("你好\n世界", revision: 1) else { return XCTFail() }
        XCTAssertEqual(b.clipboard.log, ["save", "lend", "back"])
        XCTAssertEqual(b.sink.sent.map(\.event), [.key(KeyChord(key: "v", modifiers: .command), down: true),
                                                  .key(KeyChord(key: "v", modifiers: .command), down: false)])
    }

    /// 粘贴只准备剪贴板，不查询焦点。
    func testPasteDoesNotProbeFocus() async {
        let b = Bench()
        b.inspector.there = false
        guard case .done = await b.driver.paste("你好", revision: 1) else { return XCTFail() }
        XCTAssertEqual(b.inspector.asked, 0)
        XCTAssertEqual(b.clipboard.log, ["save", "lend", "back"])
    }

    /// 刚把剪贴板换好，用户伸手了：先还给他。等他停手，重新放进去再按 ⌘V。
    func testGrabDuringPasteReturnsTheClipboardFirst() async {
        for _ in 0..<2 {
            let b = Bench(patience: 0.10)
            b.clipboard.lendTakes = 0.10
            async let out = b.driver.paste("你好", revision: 1)
            await b.wait("开始") { b.driver.isBusy }
            await b.wait("第一次进入剪贴板借出") { b.clipboard.lendStarts == 1 }
            b.userMoves()
            await b.wait("让开") { b.driver.isYielded }
            let downsAtYield = b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }.count
            XCTAssertEqual(downsAtYield, 0, "借出还没完成，不能按 ⌘V")
            await b.wait("旧借出收尾并还原") { b.clipboard.lendCompletes >= 1 && b.clipboard.ours == nil }
            let downsWhileYielded = b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }.count
            XCTAssertEqual(downsWhileYielded, downsAtYield, "让开期间不能再按键")
            XCTAssertNil(b.clipboard.ours, "⌘V 未按时剪贴板要先还给用户")
            guard case .done = await out else { return XCTFail() }
            let v = b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }
            XCTAssertEqual(v.count, 1, "只贴一次")
            XCTAssertEqual(b.clipboard.lendStarts, 2, "接回后只重新借出一次")
        }
    }

    func testPasteWaitsUntilClipboardLendCompletes() async {
        let b = Bench()
        b.clipboard.lendTakes = 0.08
        async let out = b.driver.paste("你好", revision: 1)
        await b.wait("任务排入") { b.driver.isBusy }
        await pause(0.02)
        XCTAssertFalse(b.sink.sent.contains { if case .key = $0.event { return true }; return false })
        guard case .done = await out else { return XCTFail() }
        XCTAssertEqual(b.clipboard.log.filter { $0 == "lend" }.count, 1)
        XCTAssertEqual(b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }.count, 1)
    }

    func testPasteStartedWhileVoicePausedWaitsForResume() async {
        let b = Bench()
        b.driver.pause()
        await pause(0.03)
        async let out = b.driver.paste("你好", revision: 1)
        await b.wait("任务排入") { b.driver.isBusy }
        await pause(0.05)
        XCTAssertFalse(b.clipboard.log.contains("lend"))
        XCTAssertFalse(b.sink.sent.contains { if case .key = $0.event { return true }; return false })

        b.driver.resume()
        guard case .done = await out else { return XCTFail() }
        XCTAssertEqual(b.clipboard.log.filter { $0 == "lend" }.count, 1)
        XCTAssertEqual(b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }.count, 1)
    }

    func testVoicePauseInvalidatesPendingPastePreparation() async {
        let b = Bench()
        b.clipboard.lendTakes = 0.10
        async let out = b.driver.paste("你好", revision: 1)
        await b.wait("任务排入") { b.driver.isBusy }
        await pause(0.01)
        b.driver.pause()
        await pause(0.04)
        XCTAssertFalse(b.sink.sent.contains { if case .key = $0.event { return true }; return false }, "暂停时不能发 ⌘V")

        b.driver.resume()
        guard case .done = await out else { return XCTFail() }
        XCTAssertEqual(b.sink.sent.filter { if case .key(_, true) = $0.event { return true }; return false }.count, 1)
    }

    func testTypingHasNoFocusProbeAndResumesAtProgress() async {
        let b = Bench(patience: 0.04)
        let text = String(repeating: "limber", count: 20)
        async let out = b.driver.perform(.type(text), revision: 1)
        await b.wait("已经输入一些字") {
            b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count >= 8
        }
        b.userMoves()
        await b.wait("第一次让开") { b.driver.isYielded }
        let first = b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count
        await pause(0.02)
        XCTAssertEqual(b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count, first)
        await b.wait("第一次接回") { b.inspector.asked >= 1 && !b.driver.isYielded }
        await b.wait("继续输入") {
            b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count > first + 5
        }

        b.userMoves()
        await b.wait("第二次让开") { b.driver.isYielded }
        let second = b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count
        await pause(0.02)
        XCTAssertEqual(b.sink.sent.filter { if case .glyph(_, true) = $0.event { return true }; return false }.count, second)
        guard case .done(let report) = await out else { return XCTFail() }
        XCTAssertEqual(report.typed, text.count)
        let typed = b.sink.sent.compactMap { _, event -> Character? in
            if case .glyph(let c, true) = event { return c }
            return nil
        }
        XCTAssertEqual(String(typed), text)
        XCTAssertEqual(b.inspector.asked, 2, "只检查接回时目标还在不在")
    }

    func testWhatCanBeTyped() async {
        let plain = Bench(), chinese = Bench(isComposing: true)
        let ok = await plain.driver.canType("hello 你好"), ime = await chinese.driver.canType("hello")
        let line = await plain.driver.canType("a\nb"), tab = await plain.driver.canType("a\tb")
        let long = await plain.driver.canType(String(repeating: "长", count: 200))
        XCTAssertTrue(ok)
        XCTAssertFalse(ime, "输入法会把字母吃掉")
        XCTAssertFalse(line)
        XCTAssertFalse(tab)
        XCTAssertFalse(long)
    }

    // MARK: 等用户忙完

    func testWaitsForTypingButNotForever() async {
        let b = Bench(patience: 0.1)
        b.driver.sense.take(.pressed("k0"), at: HostClock.now())
        let t = HostClock.now()
        async let done: Void = b.driver.waitWhileUserWorks()
        await pause(0.05)
        b.driver.sense.take(.released("k0"), at: HostClock.now())
        await done
        XCTAssertGreaterThan(HostClock.now() - t, 0.14)

        // 用户一直按着，但任务撤了，就别等了。
        b.driver.sense.take(.pressed("k0"), at: HostClock.now())
        async let gone: Void = b.driver.waitWhileUserWorks()
        await pause(0.03)
        b.driver.drop(.halted, before: 9)
        let s = HostClock.now()
        await gone
        XCTAssertLessThan(HostClock.now() - s, 0.2)
    }

    /// 闲着就睡，不能一直转。
    func testSleepsWhenIdle() async {
        let b = Bench()
        _ = await b.driver.perform(.click(at: Vec(900, 900), width: 40, button: .left, count: 1), revision: 1)
        await b.wait("睡着") { !b.driver.isAwakeForTesting }
    }
}

final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.withLock { lines.append(s) } }
    var all: [String] { lock.withLock { lines } }
}
