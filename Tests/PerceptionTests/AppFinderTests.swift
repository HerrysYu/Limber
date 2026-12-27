import Foundation
import LimberOperator
import XCTest
@testable import LimberPerception

final class AppFinderTests: XCTestCase {
    func testMatchesChineseEnglishCaseAndBundleIdentifier() {
        let notes = app("Notes", bundleID: "com.apple.Notes", aliases: ["Notes", "备忘录"])
        for query in ["Notes", "notes", "备忘录", "COM.APPLE.NOTES"] {
            XCTAssertEqual(AppFinder.exactMatch(query, in: [notes]), notes, query)
        }
    }

    func testRunningApplicationWinsAndMustBeFrontmost() async {
        let running = app("当前便笺", bundleID: "com.example.notes", aliases: ["Notes"], pid: 11)
        let installed = app("磁盘便笺", bundleID: "com.example.notes", aliases: ["Notes"], pid: nil)
        let host = FakeAppFinderHost(running: [running], installed: [installed], hasWindow: true, frontmost: true)
        let result = await AppFinder(host: host).openApp("COM.EXAMPLE.NOTES")

        XCTAssertEqual(result, .success("当前便笺"))
        XCTAssertEqual(host.installedCalls, 0)
        XCTAssertEqual(host.launched, [])
        XCTAssertEqual(host.activated, [running])
    }

    func testInstalledApplicationLaunchesAndWaitsForItsWindow() async {
        let installed = app("计算器", bundleID: "com.example.calc", aliases: ["Calculator", "计算器"], pid: nil)
        let launched = app("计算器", bundleID: "com.example.calc", aliases: ["Calculator", "计算器"], pid: 21)
        let host = FakeAppFinderHost(installed: [installed], launched: launched, hasWindow: true, frontmost: true)
        let result = await AppFinder(host: host).openApp("calculator")

        XCTAssertEqual(result, .success("计算器"))
        XCTAssertEqual(host.launched, [installed])
        XCTAssertEqual(host.activated, [launched])
        XCTAssertEqual(host.windowChecks, 1)
    }

    func testBundleLookupFallbackAndMissingNameSuggestions() async {
        let external = app("外部应用", bundleID: "vendor.product", aliases: ["Product"], pid: nil)
        let fallbackHost = FakeAppFinderHost(bundleFallback: external, launched: external.withPID(31), hasWindow: true, frontmost: true)
        let found = await AppFinder(host: fallbackHost).openApp("vendor.product")
        XCTAssertEqual(found, .success("外部应用"))
        XCTAssertEqual(fallbackHost.bundleLookups, ["vendor.product"])

        let safari = app("Safari", bundleID: "com.apple.Safari", aliases: ["Safari"], pid: nil)
        let missingHost = FakeAppFinderHost(installed: [safari])
        let missing = await AppFinder(host: missingHost).openApp("Safrai")
        guard case .failure(let problem) = missing else { return XCTFail("應回找不到") }
        XCTAssertTrue(problem.text.contains("Safari"))
        XCTAssertEqual(missingHost.launched, [])
    }

    func testMissingWindowFailsAfterConfiguredBound() async {
        let installed = app("日历", bundleID: "com.example.calendar", aliases: ["Calendar"], pid: nil)
        let launched = installed.withPID(41)
        let host = FakeAppFinderHost(installed: [installed], launched: launched, hasWindow: false, frontmost: false)
        let result = await AppFinder(host: host, windowTimeout: 0.03).openApp("Calendar")

        guard case .failure(let problem) = result else { return XCTFail("无窗口时应失败") }
        XCTAssertTrue(problem.text.contains("3 秒内没有窗口"))
        XCTAssertEqual(host.launched, [installed])
    }

    func testRunningWindowWaitsForActivationInsteadOfLaunchingAgain() async {
        let running = app("Notes", bundleID: "com.example.notes", aliases: ["Notes"], pid: 51)
        let host = FakeAppFinderHost(running: [running], hasWindow: true, frontmost: false)
        let result = await AppFinder(host: host, windowTimeout: 0.03).openApp("Notes")

        guard case .failure = result else { return XCTFail("前台确认超时应失败") }
        XCTAssertEqual(host.launched, [])
        XCTAssertEqual(host.activated, [running])
    }

    func testSlowLaunchTimesOutAndLateResultCannotActivate() async {
        let installed = app("迟到应用", bundleID: "com.example.late", aliases: ["Late"])
        let launched = installed.withPID(61)
        let gate = FakeLaunchGate()
        let host = FakeAppFinderHost(installed: [installed], launchGate: gate)
        let finder = AppFinder(host: host, windowTimeout: 0.2)
        let task = Task { await finder.openApp("Late") }
        await gate.waitUntilStarted()

        let result = await task.value
        guard case .failure(let problem) = result else { return XCTFail("慢启动应超时") }
        XCTAssertTrue(problem.text.contains("超时"))
        await gate.finish(launched)
        try? await ContinuousClock().sleep(for: .milliseconds(20))
        XCTAssertEqual(host.activated, [])
    }

    func testCancelledLaunchCannotActivateWhenItReturnsLater() async {
        let installed = app("稍后应用", bundleID: "com.example.later", aliases: ["Later"])
        let launched = installed.withPID(71)
        let gate = FakeLaunchGate()
        let host = FakeAppFinderHost(installed: [installed], launchGate: gate)
        let finder = AppFinder(host: host, windowTimeout: 1)
        let task = Task { await finder.openApp("Later") }
        await gate.waitUntilStarted()
        task.cancel()

        let result = await task.value
        guard case .failure(let problem) = result else { return XCTFail("取消应返回失败") }
        XCTAssertTrue(problem.text.contains("已取消"))
        await gate.finish(launched)
        try? await ContinuousClock().sleep(for: .milliseconds(20))
        XCTAssertEqual(host.activated, [])
    }

    private func app(_ name: String, bundleID: String, aliases: [String], pid: pid_t? = nil) -> AppRecord {
        AppRecord(name: name, bundleID: bundleID, aliases: aliases,
                  url: URL(fileURLWithPath: "/fake/\(name).app"), pid: pid)
    }
}

private extension AppRecord {
    func withPID(_ pid: pid_t) -> AppRecord {
        AppRecord(name: name, bundleID: bundleID, aliases: aliases, url: url, pid: pid)
    }
}

private final class FakeAppFinderHost: AppFinderHost, @unchecked Sendable {
    private let lock = NSLock()
    let running: [AppRecord]
    let installed: [AppRecord]
    let bundleFallback: AppRecord?
    let launchResult: AppRecord?
    let launchGate: FakeLaunchGate?
    let hasWindowResult: Bool
    let frontmostResult: Bool
    private var _installedCalls = 0
    private var _bundleLookups: [String] = []
    private var _launched: [AppRecord] = []
    private var _activated: [AppRecord] = []
    private var _windowChecks = 0

    var installedCalls: Int { lock.withLock { _installedCalls } }
    var bundleLookups: [String] { lock.withLock { _bundleLookups } }
    var launched: [AppRecord] { lock.withLock { _launched } }
    var activated: [AppRecord] { lock.withLock { _activated } }
    var windowChecks: Int { lock.withLock { _windowChecks } }

    init(running: [AppRecord] = [], installed: [AppRecord] = [], bundleFallback: AppRecord? = nil,
         launched: AppRecord? = nil, launchGate: FakeLaunchGate? = nil,
         hasWindow: Bool = false, frontmost: Bool = false) {
        self.running = running
        self.installed = installed
        self.bundleFallback = bundleFallback
        launchResult = launched
        self.launchGate = launchGate
        hasWindowResult = hasWindow
        frontmostResult = frontmost
    }

    func runningApps() async -> [AppRecord] { running }
    func installedApps() async throws -> [AppRecord] {
        lock.withLock { _installedCalls += 1 }
        return installed
    }
    func installedApp(bundleID: String) async throws -> AppRecord? {
        lock.withLock { _bundleLookups.append(bundleID) }
        return bundleFallback
    }
    func launch(_ app: AppRecord) async throws -> AppRecord {
        lock.withLock { _launched.append(app) }
        if let launchGate { return try await launchGate.launch() }
        return launchResult ?? app
    }
    func activate(_ app: AppRecord) async { lock.withLock { _activated.append(app) } }
    func hasWindow(_ app: AppRecord) async -> Bool {
        lock.withLock { _windowChecks += 1 }
        return hasWindowResult
    }
    func isFrontmost(_ app: AppRecord) async -> Bool { frontmostResult }
}

private actor FakeLaunchGate {
    private var started = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var reply: CheckedContinuation<AppRecord, Error>?

    func launch() async throws -> AppRecord {
        try await withCheckedThrowingContinuation { continuation in
            reply = continuation
            started = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func finish(_ app: AppRecord) {
        reply?.resume(returning: app)
        reply = nil
    }
}
