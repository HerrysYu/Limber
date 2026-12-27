import AppKit
import LimberCore
import XCTest
@testable import LimberBody

final class KeyMapTests: XCTestCase {
    private func chord(_ s: String) -> KeyChord { KeyChord.parse(s)! }

    func testAmericanLayout() throws {
        let m = try XCTUnwrap(Layouts.named("com.apple.keylayout.US"))
        XCTAssertEqual(m.stroke(for: chord("cmd+s")), KeyStroke(code: 1))
        XCTAssertEqual(m.stroke(for: chord("cmd++")), KeyStroke(code: 24, needs: .shift))
        XCTAssertEqual(m.stroke(for: chord("return")), KeyStroke(code: 36))
        XCTAssertEqual(m.stroke(for: Character("?")), KeyStroke(code: 44, needs: .shift))
        XCTAssertEqual(m.stroke(for: Character("7")), KeyStroke(code: 26), "用大键盘的数字，不用小键盘的")
        XCTAssertNil(m.stroke(for: chord("cmd+好")), "布局上没有的键，不能拿别的顶替")
    }

    /// 法语键盘上 A 和 Q 换了位置，数字要按 Shift。写死美式布局就全错了。
    func testOtherLayoutsMoveTheKeys() throws {
        let fr = try XCTUnwrap(Layouts.named("com.apple.keylayout.French"))
        XCTAssertEqual(fr.stroke(for: chord("cmd+a"))?.code, 12)
        XCTAssertEqual(fr.stroke(for: chord("cmd+q"))?.code, 0)
        XCTAssertEqual(fr.stroke(for: Character("1")), KeyStroke(code: 18, needs: .shift))
    }

    /// 有的布局按住 ⌘ 会临时换回美式。
    func testLayoutThatChangesUnderCommand() throws {
        let m = try XCTUnwrap(Layouts.named("com.apple.keylayout.DVORAK-QWERTYCMD"))
        XCTAssertEqual(m.stroke(for: chord("cmd+s"))?.code, 1)
        XCTAssertEqual(m.stroke(for: Character("s"))?.code, 41)
    }
}

/// 只造事件，不发出去，看系统和应用收到的会是什么。
final class SystemSinkTests: XCTestCase {
    private var sink: SystemSink!

    override func setUpWithError() throws {
        guard CGEventSource(stateID: .privateState) != nil else {
            throw XCTSkip("当前系统环境无法创建私有 CGEventSource；跳过键鼠事件构造测试。")
        }
        let m = try XCTUnwrap(Layouts.named("com.apple.keylayout.US"))
        sink = try XCTUnwrap(SystemSink(keyboard: Keyboard(map: m, isComposing: false)))
    }

    private func app(_ e: BodyEvent) throws -> NSEvent { try XCTUnwrap(NSEvent(cgEvent: XCTUnwrap(sink.make(e)))) }

    func testEverythingCarriesOurMark() throws {
        let all: [BodyEvent] = [.move(to: Vec(5, 5), delta: Vec(1, 1), held: nil), .button(.left, down: true, at: Vec(5, 5), clicks: 1),
                                .wheel(dx: 0, dy: 9, phase: .changed), .key(KeyChord(key: "a"), down: true), .glyph("你", down: true)]
        for e in all { XCTAssertTrue(Mark.isOurs(try XCTUnwrap(sink.make(e))), "\(e)") }
        XCTAssertFalse(Mark.isOurs(try XCTUnwrap(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))))
    }

    /// 位移只收整数。零头要攒着，走完全程总数才对得上。
    func testFractionsAreCarriedOver() throws {
        var x = 0.0, sum = 0.0
        for _ in 0..<1000 {
            x += 0.37
            sum += try XCTUnwrap(sink.make(.move(to: Vec(x, 0), delta: Vec(0.37, 0), held: nil))).getDoubleValueField(.mouseEventDeltaX)
        }
        XCTAssertEqual(sum, 370, accuracy: 1)
    }

    func testMouse() throws {
        let twice = try app(.button(.left, down: true, at: Vec(5, 5), clicks: 2))
        XCTAssertEqual(twice.type, .leftMouseDown)
        XCTAssertEqual(twice.clickCount, 2)
        XCTAssertTrue(twice.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty)
        XCTAssertEqual(try app(.button(.right, down: false, at: Vec(5, 5), clicks: 1)).type, .rightMouseUp)
        XCTAssertEqual(try app(.move(to: Vec(5, 5), delta: Vec(1, 1), held: .left)).type, .leftMouseDragged)
        XCTAssertEqual(try XCTUnwrap(sink.make(.move(to: Vec(5.5, 6.25), delta: .zero, held: nil))).location, CGPoint(x: 5.5, y: 6.25))
    }

    /// `dy` 为正是往下看。应用里往下看是负的。
    func testWheel() throws {
        let down = try app(.wheel(dx: 0, dy: 30, phase: .began))
        XCTAssertEqual(down.scrollingDeltaY, -30)
        XCTAssertTrue(down.hasPreciseScrollingDeltas)
        XCTAssertEqual(down.phase, .began)
        XCTAssertEqual(try app(.wheel(dx: 12, dy: 0, phase: .changed)).scrollingDeltaX, -12)
        XCTAssertEqual(try app(.wheel(dx: 0, dy: 1, phase: .changed)).phase, .changed)
        XCTAssertEqual(try app(.wheel(dx: 0, dy: 0, phase: .ended)).phase, .ended)
        let coast = try app(.wheel(dx: 0, dy: 5, phase: .momentumBegan))
        XCTAssertEqual(coast.phase, [])
        XCTAssertEqual(coast.momentumPhase, .began)
        XCTAssertEqual(try app(.wheel(dx: 0, dy: 5, phase: .momentum)).momentumPhase, .changed)
        XCTAssertEqual(try app(.wheel(dx: 0, dy: 0, phase: .momentumEnded)).momentumPhase, .ended)
    }

    func testKeys() throws {
        let save = try app(.key(KeyChord(key: "s", modifiers: .command), down: true))
        XCTAssertEqual(save.keyCode, 1)
        XCTAssertEqual(save.charactersIgnoringModifiers, "s")
        XCTAssertEqual(save.modifierFlags.intersection([.command, .shift, .option, .control]), .command)
        // ⌘+ 其实是 ⌘⇧=。
        XCTAssertEqual(try app(.key(KeyChord(key: "+", modifiers: .command), down: true)).modifierFlags
            .intersection([.command, .shift, .option, .control]), [.command, .shift])
        let left = try app(.key(KeyChord(key: "left", modifiers: .shift), down: true))
        XCTAssertTrue(left.modifierFlags.isSuperset(of: [.shift, .numericPad, .function]), "方向键自带的标志不能丢")
        // 松开的时候也写着 ⌘，应用才认得是同一个组合键。
        XCTAssertEqual(try app(.key(KeyChord(key: "s", modifiers: .command), down: false)).type, .keyUp)
        XCTAssertNil(sink.make(.key(KeyChord(key: "好", modifiers: .command), down: true)), "打不出来的键宁可不发")
    }

    func testGlyphs() throws {
        for c in ["a", "A", "?", " ", "你", "é", "👨‍👩‍👧"] {
            XCTAssertEqual(try app(.glyph(Character(c), down: true)).characters, c)
        }
    }
}

final class HandListenerTests: XCTestCase {
    private func key(_ code: Int, down: Bool = true, flags: UInt64 = 0) -> CGEvent {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
        e.flags = CGEventFlags(rawValue: flags)
        return e
    }

    func testReadingKeys() {
        XCTAssertEqual(HandListener.read(.keyDown, key(0)), .pressed("k0"))
        XCTAssertEqual(HandListener.read(.keyUp, key(0, down: false)), .released("k0"))
        XCTAssertEqual(HandListener.read(.keyDown, key(53)), .esc)
        let again = key(53)
        again.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        XCTAssertEqual(HandListener.read(.keyDown, again), .pressed("k53"), "长按 Esc 不算连按两次")
    }

    /// 左右两个 ⌘ 都按着，松开一个，另一个还算按着。
    func testLeftAndRightModifiersAreSeparate() {
        XCTAssertEqual(HandListener.read(.flagsChanged, key(55, flags: 0x100008)), .pressed("k55"))
        XCTAssertEqual(HandListener.read(.flagsChanged, key(54, flags: 0x100018)), .pressed("k54"))
        XCTAssertEqual(HandListener.read(.flagsChanged, key(55, flags: 0x100010)), .released("k55"))
        XCTAssertEqual(HandListener.read(.flagsChanged, key(57, flags: 0x10000)), .scrolled, "大写锁定没有松开这一下，不能当成一直按着")
    }

    func testMouseUsesDeltas() {
        let e = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: 900, y: 900), mouseButton: .left)!
        e.setIntegerValueField(.mouseEventDeltaX, value: 3)
        e.setIntegerValueField(.mouseEventDeltaY, value: 4)
        XCTAssertEqual(HandListener.read(.mouseMoved, e), .moved(distance: 5))
    }

    func testMissedReleaseIsNoticed() {
        let s = HandSense(), t = HostClock.now()
        s.take(.pressed("k55"), at: t - 5)
        XCTAssertFalse(s.isFree(at: t))
        s.reconcile { _ in true }
        XCTAssertFalse(s.isFree(at: t), "真的还按着")
        s.reconcile { _ in false }
        XCTAssertTrue(s.isFree(at: t), "早就松开了，不该一直等")
    }

    func testLosingTrackCountsAsAHand() {
        let s = HandSense(), t = HostClock.now()
        XCTAssertTrue(s.isFree(at: t))
        s.take(.lostTrack, at: t)
        XCTAssertFalse(s.isFree(at: t))
        XCTAssertTrue(s.isFree(at: t + 1))
    }

    func testEventTimestamps() {
        let now = HostClock.now()
        XCTAssertEqual(HostClock.seconds(ofEvent: UInt64(now * 1e9), now: now), now, accuracy: 1e-6)
        XCTAssertEqual(HostClock.seconds(ofEvent: mach_absolute_time(), now: now), now, accuracy: 0.01)
    }
}

final class PacerTests: XCTestCase {
    func testLocksOntoTheScreenWithoutJerks() {
        let p = Pacer(), beat = Beat(stamp: 100, period: 1.0 / 144)
        // 醒来时相位差半帧，慢慢对上，中间每一步都不能差出 1.5 毫秒。
        var t = 100.0 + beat.period * 0.5
        for _ in 0..<40 {
            let n = p.next(after: t, now: t, beat: beat)
            XCTAssertEqual(n - t, beat.period, accuracy: 0.0004)
            t = n
        }
        XCTAssertEqual((t - 100.001).remainder(dividingBy: beat.period), 0, accuracy: 1e-9)
    }

    func testFirstFrameComesWithinOneFrame() {
        let p = Pacer(), beat = Beat(stamp: 3, period: 1.0 / 60)
        for i in 0..<100 {
            let now = 3000 + Double(i) * 0.00137
            let gap = p.first(after: now, beat: beat) - now
            XCTAssertTrue(gap > 0 && gap < beat.period + 0.0005, "\(gap)")
        }
    }

    func testAStallIsNotReplayed() {
        let p = Pacer(), beat = Beat(stamp: 0, period: 0.01)
        let n = p.next(after: 1, now: 1.234, beat: beat)
        XCTAssertGreaterThan(n, 1.234)
        XCTAssertLessThan(n, 1.2445)
    }
}

/// 用一块私有的剪贴板试，不碰用户的。
final class ClipboardTests: XCTestCase {
    private var board: NSPasteboard!
    private var clip: Clipboard!

    override func setUpWithError() throws {
        try super.setUpWithError()
        board = NSPasteboard(name: .init("limber.test.\(UUID().uuidString)"))
        guard let board else {
            throw XCTSkip("当前系统环境无法创建私有剪贴板；跳过剪贴板往返测试。")
        }
        clip = Clipboard(board)
    }

    override func tearDownWithError() throws {
        board?.releaseGlobally()
        try super.tearDownWithError()
    }

    private func putUsersThings() {
        let a = NSPasteboardItem(), b = NSPasteboardItem()
        a.setString("用户的字", forType: .string)
        a.setData(Data([1, 2, 3]), forType: .png)
        b.setString("第二件", forType: .string)
        board.clearContents()
        board.writeObjects([a, b])
    }

    private func checkUsersThings(line: UInt = #line) {
        let items = board.pasteboardItems ?? []
        XCTAssertEqual(items.map { $0.string(forType: .string) }, ["用户的字", "第二件"], line: line)
        XCTAssertEqual(items.first?.data(forType: .png), Data([1, 2, 3]), line: line)
    }

    func testLendAndGiveBack() async {
        putUsersThings()
        await clip.save()
        await clip.lend("要贴的")
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.TransientType")) ?? false)
        let early = await clip.waitUntilRead(within: 0.05)
        XCTAssertFalse(early, "还没人读")
        XCTAssertEqual(board.string(forType: .string), "要贴的")
        let read = await clip.waitUntilRead(within: 1)
        XCTAssertTrue(read)
        clip.giveBack(after: 0)
        await clip.save()
        checkUsersThings()
    }

    /// 连着贴两次，还回去的必须是用户最早的那份，不能是我们自己上一次的字。
    func testTwoPastesInARowKeepTheOriginal() async {
        putUsersThings()
        await clip.lend("第一次")
        clip.giveBack(after: 0.05)
        await clip.save()
        await clip.lend("第二次")
        await pause(0.12)
        XCTAssertEqual(board.string(forType: .string), "第二次", "上一次的归还不能打断这一次")
        clip.giveBack(after: 0)
        await clip.save()
        checkUsersThings()
    }

    func testUsersNewCopyIsNeverOverwritten() async {
        putUsersThings()
        await clip.lend("我们的")
        board.clearContents()
        board.setString("用户刚复制的", forType: .string)
        clip.giveBack(after: 0)
        await pause(0.05)
        XCTAssertEqual(board.string(forType: .string), "用户刚复制的")
        // 下一次借，存的也是新的。
        await clip.lend("再贴")
        clip.giveBack(after: 0)
        await pause(0.05)
        XCTAssertEqual(board.string(forType: .string), "用户刚复制的")
    }

    func testEmptyBoardStaysEmpty() async {
        board.clearContents()
        await clip.lend("我们的")
        clip.giveBack(after: 0)
        await pause(0.05)
        XCTAssertEqual(board.pasteboardItems?.count ?? 0, 0)
    }
}
