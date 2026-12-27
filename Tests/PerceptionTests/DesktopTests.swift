import Foundation
import LimberCore
import LimberOperator
import XCTest
@testable import LimberPerception

final class DesktopTests: XCTestCase {
    func testFrontAndWatchUseFakeDesktopServices() async {
        let appA = FrontApp(name: "A", bundleID: "app.a", pid: 11)
        let appB = FrontApp(name: "名单应用", bundleID: "blocked.app", pid: 12)
        let appC = FrontApp(name: "C", bundleID: "app.c", pid: 13)
        let source = FakeActivationSource()
        let finder = AppFinder(host: FakeAppFinderHost())
        let hit = WindowHit(screen: { Box(0, 0, 10, 10) }, windowAtPoint: { _ in nil },
                            applicationForWindow: { _ in nil }, cocoaFrame: { nil })
        let desktop = Desktop(front: { appA }, windowHit: hit, appFinder: finder, activationSource: source)
        XCTAssertEqual(desktop.front(), appA)

        let delivered = AppRecorder()
        desktop.watch { delivered.add($0) }
        XCTAssertEqual(source.registrationCount, 1)
        XCTAssertEqual(delivered.apps, [])
        desktop.watch { delivered.add($0) }
        XCTAssertEqual(source.registrationCount, 1)

        source.fire(appA)
        source.fire(appB)
        source.fire(appC)
        XCTAssertEqual(delivered.apps, [appA, appB, appC])

        desktop.unwatch()
        source.fire(appA)
        XCTAssertEqual(delivered.apps, [appA, appB, appC])
        XCTAssertEqual(source.activeCount, 0)
    }

    func testConcurrentWatchAndUnwatchLeavesNoObserver() {
        let source = FakeActivationSource()
        let finder = AppFinder(host: FakeAppFinderHost())
        let hit = WindowHit(screen: { Box(0, 0, 10, 10) }, windowAtPoint: { _ in nil },
                            applicationForWindow: { _ in nil }, cocoaFrame: { nil })
        let desktop = Desktop(front: { FrontApp(name: "", bundleID: "", pid: 0) },
                              windowHit: hit, appFinder: finder, activationSource: source)
        let recorder = AppRecorder()
        DispatchQueue.concurrentPerform(iterations: 100) { index in
            if index.isMultiple(of: 2) { desktop.watch { recorder.add($0) } }
            else { desktop.unwatch() }
        }
        desktop.unwatch()
        source.fire(FrontApp(name: "late", bundleID: "late", pid: 20))
        XCTAssertEqual(source.activeCount, 0)
        XCTAssertEqual(recorder.apps, [])
    }
}

private final class FakeActivationSource: FrontAppActivationSource, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (FrontApp) -> Void] = [:]
    private var _registrationCount = 0

    var registrationCount: Int { lock.withLock { _registrationCount } }
    var activeCount: Int { lock.withLock { handlers.count } }

    func observe(_ handler: @escaping @Sendable (FrontApp) -> Void) -> UUID {
        lock.withLock {
            _registrationCount += 1
            let id = UUID()
            handlers[id] = handler
            return id
        }
    }

    func remove(_ id: UUID) {
        lock.withLock { handlers[id] = nil }
    }

    func fire(_ app: FrontApp) {
        let active = lock.withLock { Array(handlers.values) }
        active.forEach { $0(app) }
    }
}

private final class AppRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [FrontApp] = []
    var apps: [FrontApp] { lock.withLock { values } }
    func add(_ app: FrontApp) { lock.withLock { values.append(app) } }
}

private struct FakeAppFinderHost: AppFinderHost {
    func runningApps() async -> [AppRecord] { [] }
    func installedApps() async throws -> [AppRecord] { [] }
    func installedApp(bundleID: String) async throws -> AppRecord? { nil }
    func launch(_ app: AppRecord) async throws -> AppRecord { app }
    func activate(_ app: AppRecord) async {}
    func hasWindow(_ app: AppRecord) async -> Bool { false }
    func isFrontmost(_ app: AppRecord) async -> Bool { false }
}
