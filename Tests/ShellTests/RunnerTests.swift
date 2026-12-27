import XCTest
@testable import LimberCore
@testable import LimberOperator
@testable import LimberShell

/// 真的起进程，但只碰自己的临时文件夹。
final class RunnerTests: XCTestCase {

    private func runner(limit: Double = 20, grace: Double = 0.3) -> ScriptRunner {
        var s = ScriptRunner.Setting()
        s.limit = limit
        s.grace = grace
        let r = ScriptRunner(setting: s)
        addTeardownBlock { r.shutDown() }
        return r
    }

    private func folder() throws -> String {
        let f = NSTemporaryDirectory() + "limber-test-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: f, withIntermediateDirectories: true)
        return f
    }

    private func shell(_ r: ScriptRunner, _ code: String, revision: Int = 1) async -> ScriptOutcome {
        await r.run(Script(.terminal, code), revision: revision)
    }

    private func python(_ r: ScriptRunner, _ code: String, revision: Int = 1) async -> ScriptOutcome {
        await r.run(Script(.python, code), revision: revision)
    }

    private func report(_ o: ScriptOutcome, file: StaticString = #filePath, line: UInt = #line) -> ScriptReport {
        if case .finished(let r) = o { return r }
        XCTFail("没跑完：\(o)", file: file, line: line)
        return ScriptReport(status: -99)
    }

    /// 断言宏里不能写 `await`，绕一下。
    private func same<T: Equatable>(_ a: T, _ b: T, _ why: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(a, b, why, file: file, line: line)
    }

    private func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }

    private func wait(_ what: String, _ limit: Double = 4, file: StaticString = #filePath, line: UInt = #line, _ ok: () -> Bool) async {
        let end = Date().addingTimeInterval(limit)
        while !ok(), Date() < end { try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(ok(), "等不到：\(what)", file: file, line: line)
    }

    private func isAlive(_ pid: String) -> Bool { Int32(pid.trimmingCharacters(in: .whitespacesAndNewlines)).map { kill($0, 0) == 0 } ?? false }

    // MARK: 终端命令

    func testOutputErrorsAndStatusComeBackInOrder() async {
        let r = runner()
        let a = report(await shell(r, "print 一; print -u2 二; print 三; cat; pwd; exit 3"))
        XCTAssertEqual(a.output, "一\n二\n三\n\(NSHomeDirectory())\n")
        XCTAssertEqual(a.status, 3)
        let quiet = report(await shell(r, "true"))
        XCTAssertEqual(quiet.output, "")
        XCTAssertEqual(quiet.status, 0)
    }

    func testDeadBySignal() async {
        let a = report(await shell(runner(), "kill -SEGV $$"))
        XCTAssertEqual(a.status, 128 + SIGSEGV)
    }

    func testOurEnvironmentStaysHome() async {
        setenv("LIMBER_TEST_ONLY", "别传下去", 1)
        let a = report(await shell(runner(), "env; for i in {3..9} {11..80}; do [[ -e /dev/fd/$i ]] && print 漏了 $i; done; true"))
        XCTAssertFalse(a.output.contains("LIMBER_TEST_ONLY"))
        XCTAssertTrue(a.output.contains("HOME=\(NSHomeDirectory())"))
        // 除了输入、输出、报错，我们打开的文件一个都不传过去。10 号是 zsh 自己开的。
        XCTAssertFalse(a.output.contains("漏了"), a.output)
    }

    func testBackgroundJobDoesNotHoldTheReply() async {
        let t = Date()
        let a = report(await shell(runner(), "unsetopt BGNICE; sleep 3 & print 好了"))
        XCTAssertEqual(a.output, "好了\n")
        XCTAssertLessThan(Date().timeIntervalSince(t), 1.5)
    }

    func testFloodKeepsHeadAndTail() async {
        let a = report(await shell(runner(), "print 开头; yes 刷屏 | head -c 60000000; print; print 结尾"))
        XCTAssertTrue(a.output.hasPrefix("开头\n"))
        XCTAssertTrue(a.output.hasSuffix("结尾\n"))
        XCTAssertTrue(a.output.contains("中间省掉"))
        XCTAssertLessThan(a.output.utf8.count, OutputTank.keep * 3 + 200)
    }

    func testEndlessFloodCanStillBeStopped() async {
        let r = runner()
        async let out = shell(r, "yes")
        try? await Task.sleep(nanoseconds: 200_000_000)
        let t = Date()
        r.drop(before: 2)
        let o = await out
        XCTAssertEqual(o, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.2)
    }

    func testTooLongIsStoppedWithWhatItSaid() async throws {
        let f = try folder(), t = Date()
        let o = await shell(runner(limit: 0.4), "print $$ > \(f)/pid; print 开始了; sleep 20; print 没到这儿")
        guard case .timedOut(let a) = o else { return XCTFail("\(o)") }
        XCTAssertEqual(a.output, "开始了\n")
        XCTAssertLessThan(Date().timeIntervalSince(t), 2)
        let pid = read("\(f)/pid")
        await wait("进程停掉") { !isAlive(pid) }
    }

    // MARK: 打断

    func testDropStopsTheWholeFamilyAtOnce() async throws {
        let r = runner(), f = try folder()
        async let out = shell(r, "(sleep 20; print 晚了 > \(f)/late) & print $! > \(f)/child; print $$ > \(f)/pid; wait")
        await wait("跑起来") { !read("\(f)/pid").isEmpty }
        let pids = [read("\(f)/pid"), read("\(f)/child")]
        XCTAssertTrue(pids.allSatisfy(isAlive))
        let t = Date()
        r.drop(before: 2)
        let o = await out
        XCTAssertEqual(o, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.1)
        await wait("里外都停掉") { !pids.contains(where: isAlive) }
    }

    func testStubbornOneIsKilled() async throws {
        let r = runner(grace: 0.2), f = try folder()
        async let out = shell(r, "trap '' TERM INT; print $$ > \(f)/pid; while true; do sleep 0.05; done")
        await wait("跑起来") { !read("\(f)/pid").isEmpty }
        r.drop(before: 2)
        _ = await out
        let pid = read("\(f)/pid")
        await wait("硬杀掉") { !isAlive(pid) }
    }

    func testPauseFreezesAndResumeGoesOn() async throws {
        let r = runner(), f = try folder()
        async let out = shell(r, "for i in {1..40}; do print x >> \(f)/n; sleep 0.02; done; print 完")
        await wait("跑起来") { read("\(f)/n").count >= 4 }
        r.pause()
        try? await Task.sleep(nanoseconds: 60_000_000)
        let frozen = read("\(f)/n").count
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(read("\(f)/n").count, frozen, "冻住了还在写")
        XCTAssertLessThan(frozen, 80)
        r.resume()
        let a = report(await out)
        XCTAssertEqual(a.output, "完\n")
        XCTAssertEqual(read("\(f)/n").count, 80)
    }

    /// 冻两次，加起来比限时还长，也不算超时。
    func testFrozenTimeDoesNotCount() async {
        let r = runner(limit: 1)
        async let out = shell(r, "for i in {1..8}; do sleep 0.05; done; print 完")
        for _ in 0..<2 {
            try? await Task.sleep(nanoseconds: 120_000_000)
            r.pause()
            try? await Task.sleep(nanoseconds: 800_000_000)
            r.resume()
        }
        let a = report(await out)
        XCTAssertEqual(a.output, "完\n")
    }

    /// 冻着的进程收不到“请停”，要先放开，它才来得及收拾，不然就只能硬杀。
    func testStopWhileFrozenStillLetsItCleanUp() async throws {
        let r = runner(grace: 1), f = try folder()
        async let out = shell(r, "trap 'print 收拾好了 > \(f)/clean; exit' TERM; print $$ > \(f)/pid; sleep 20 & wait")
        await wait("跑起来") { !read("\(f)/pid").isEmpty }
        r.pause()
        r.drop(before: 2)
        let o = await out
        XCTAssertEqual(o, .cancelled)
        let pid = read("\(f)/pid")
        await wait("冻着也停得掉") { !isAlive(pid) }
        XCTAssertEqual(read("\(f)/clean"), "收拾好了\n")
    }

    func testStartsOnlyAfterResume() async throws {
        let r = runner(), f = try folder()
        r.pause()
        async let out = shell(r, "print 跑了 > \(f)/a; print 完")
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(read("\(f)/a"), "")
        r.resume()
        let a = report(await out)
        XCTAssertEqual(a.output, "完\n")
    }

    func testOldRevisionNeverRuns() async throws {
        let r = runner(), f = try folder()
        r.drop(before: 5)
        let old = await shell(r, "print 跑了 > \(f)/a", revision: 4)
        XCTAssertEqual(old, .cancelled)
        XCTAssertEqual(read("\(f)/a"), "")
        same(report(await shell(r, "print 新的", revision: 5)).output, "新的\n")
    }

    // MARK: Python

    func testPythonRemembersAndShowsTheLastValue() async {
        let r = runner()
        let a = report(await python(r, "import math\nx = [1, 2, 3]\nprint('先打印')\nsum(x) + math.floor(2.5)"))
        XCTAssertEqual(a.output, "先打印\n8\n")
        XCTAssertEqual(a.status, 0)
        XCTAssertFalse(a.forgot)
        same(report(await python(r, "x.append(4); len(x)")).output, "4\n")
        same(report(await python(r, "y = 1")).output, "")
        same(report(await python(r, "import subprocess\nprint('一')\nsubprocess.run(['echo', '二'])\nprint('三')")).output, "一\n二\n三\n")
    }

    func testPythonErrorPointsAtTheRightLine() async {
        let r = runner()
        let a = report(await python(r, "a = 1\nb = a / 0"))
        XCTAssertEqual(a.status, 1)
        XCTAssertTrue(a.output.contains("line 2"), a.output)
        XCTAssertTrue(a.output.contains("ZeroDivisionError"), a.output)
        XCTAssertFalse(a.output.contains("in run"), "带出了我们自己的那几层：\(a.output)")
        same(report(await python(r, "这不是代码 (")).status, 1)
        // 出过错，前面的变量还在。
        same(report(await python(r, "a")).output, "1\n")
    }

    func testInterruptedPythonKeepsItsVariables() async {
        let r = runner()
        _ = await python(r, "keep = 42")
        async let out = python(r, "keep = 43\nwhile True: pass")
        try? await Task.sleep(nanoseconds: 150_000_000)
        let t = Date()
        r.drop(before: 2)
        let o = await out
        XCTAssertEqual(o, .cancelled)
        XCTAssertLessThan(Date().timeIntervalSince(t), 0.1)
        // 马上再来一段，也要等上一段收住了再跑。
        let a = report(await python(r, "keep", revision: 2))
        XCTAssertEqual(a.output, "43\n")
        XCTAssertFalse(a.forgot)
    }

    func testPythonThatIgnoresInterruptsIsRestarted() async {
        let r = runner(grace: 0.2)
        _ = await python(r, "keep = 42")
        async let out = python(r, "import signal\nsignal.signal(signal.SIGINT, signal.SIG_IGN)\nwhile True: pass")
        try? await Task.sleep(nanoseconds: 150_000_000)
        r.drop(before: 2)
        let o = await out
        XCTAssertEqual(o, .cancelled)
        let a = report(await python(r, "'keep' in globals()", revision: 2))
        XCTAssertEqual(a.output, "False\n")
        XCTAssertTrue(a.forgot, "变量没了，要说一声")
        same(report(await python(r, "1", revision: 2)).forgot, false, "说一次就够了")
    }

    func testPythonExitDoesNotEndTheSession() async {
        let r = runner()
        _ = await python(r, "keep = 42")
        same(report(await python(r, "import sys\nsys.exit(4)")).status, 4)
        same(report(await python(r, "keep")).output, "42\n")
        // 真把进程退掉了，也要有回音，下次照样能用。
        let dead = report(await python(r, "import os\nprint('走了')\nos._exit(7)"))
        XCTAssertEqual(dead.status, 7)
        XCTAssertEqual(dead.output, "走了\n")
        XCTAssertTrue(dead.forgot)
        same(report(await python(r, "1 + 1")).output, "2\n")
    }

    func testPythonTimeLimit() async {
        let r = runner(limit: 0.4)
        let o = await python(r, "print('开始')\nwhile True: pass")
        guard case .timedOut(let a) = o else { return XCTFail("\(o)") }
        XCTAssertEqual(a.output, "开始\n")
        same(report(await python(r, "5")).output, "5\n")
    }

    func testBigScriptGetsThrough() async {
        let r = runner()
        let long = String(repeating: "字", count: 200_000)
        same(report(await python(r, "s = '\(long)'\nlen(s)")).output, "200000\n")
    }

    /// 随便什么时候打断，都有且只有一个回音，后面的照样能跑。
    func testRandomInterruptions() async {
        let r = runner(grace: 0.15)
        var rng = SystemRandomNumberGenerator()
        for i in 1...40 {
            let isPython = Bool.random(using: &rng)
            async let out = isPython ? python(r, "import time\nfor _ in range(4): time.sleep(0.01)\n'\(i)'", revision: i)
                                     : shell(r, "sleep 0.03; print \(i)", revision: i)
            try? await Task.sleep(nanoseconds: UInt64.random(in: 0...60_000_000, using: &rng))
            if Bool.random(using: &rng) {
                r.pause()
                r.resume()
            }
            r.drop(before: i + 1)
            switch await out {
            case .cancelled: break
            case .finished(let a): XCTAssertTrue(a.output == "\(i)\n" || a.output == "'\(i)'\n", "第 \(i) 次串了：\(a)")
            case let other: XCTFail("第 \(i) 次：\(other)")
            }
        }
        same(report(await python(r, "'还在'", revision: 99)).output, "'还在'\n")
    }

    /// 快不快。
    func testRoundTripIsShort() async {
        let r = runner()
        r.warmUp()
        _ = await python(r, "1")
        var shells: [Double] = [], pythons: [Double] = []
        for _ in 0..<30 {
            var t = DispatchTime.now().uptimeNanoseconds
            _ = await shell(r, "true")
            shells.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
            t = DispatchTime.now().uptimeNanoseconds
            _ = await python(r, "1 + 1")
            pythons.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        let s = shells.sorted()[15], p = pythons.sorted()[15]
        XCTAssertLessThan(s, 60)
        XCTAssertLessThan(p, 15)
        print(String(format: "命令来回：终端中位 %.1f 毫秒，Python 中位 %.2f 毫秒", s, p))
    }
}
