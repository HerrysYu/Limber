import CoreGraphics
import Foundation
import LimberCore
import LimberOperator
import XCTest
@testable import LimberPerception

final class PerceptionTests: XCTestCase {
    func testBlockedFrontReturnsOnlyAppIdentityAndNeverReadsAXOrCaptures() async throws {
        let blocked = FrontApp(name: "密码管理器", bundleID: "private.vault", pid: 77)
        let front = FrontState(blocked)
        let activation = TestActivationSource()
        let finder = AppFinder(host: TestAppFinderHost())
        let hit = WindowHit(screen: { Box(0, 0, 200, 100) }, windowAtPoint: { _ in nil },
                            applicationForWindow: { _ in nil },
                            cocoaFrame: { CGRect(x: 0, y: 0, width: 200, height: 100) })
        let desktop = Desktop(front: { front.value }, windowHit: hit, appFinder: finder, activationSource: activation)
        let axFrontReads = LockedCount()
        let cancelNextPrivacyCheck = CancellationTripwire()
        let isBlocked: @Sendable (String) -> Bool = { bundleID in
            cancelNextPrivacyCheck.cancelCurrentTaskIfArmed()
            return bundleID == blocked.bundleID
        }
        let reader = AXReader(front: {
            axFrontReads.increment()
            return front.value
        }, isBlocked: isBlocked, screen: { Box(0, 0, 200, 100) })
        let capture = FakeCaptureSource()
        let recorder = ScreenRecorder(blocked: {
            let app = front.value
            return app.pid <= 0 || isBlocked(app.bundleID)
        }, source: capture, screen: Box(0, 0, 200, 100), displayID: 1)
        let eyes = EyesOnMac(isBlocked: isBlocked, desktop: desktop, reader: reader, recorder: recorder)

        try await eyes.start()
        try await eyes.start()
        XCTAssertEqual(capture.startCount, 1)

        let reading = await eyes.readUI(expand: nil)
        XCTAssertEqual(reading.appName, blocked.name)
        XCTAssertEqual(reading.bundleID, blocked.bundleID)
        XCTAssertEqual(reading.windowTitle, "")
        XCTAssertEqual(reading.elements, [])
        XCTAssertFalse(reading.isPoor)
        XCTAssertEqual(axFrontReads.value, 0)

        let shot = await eyes.look(Box(1, 1, 20, 20))
        XCTAssertNil(shot)
        let pictures = await eyes.pictures(for: BodyReport())
        XCTAssertEqual(pictures, [])
        XCTAssertEqual(capture.captureCount, 0)

        let cancelledBeforeGate = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await eyes.start()
        }
        do {
            try await cancelledBeforeGate.value
            XCTFail("入 gate 前取消应抛 CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(capture.stopCount, 0)

        cancelNextPrivacyCheck.arm()
        let cancelledAfterGate = Task { try await eyes.start() }
        do {
            try await cancelledAfterGate.value
            XCTFail("gate 后取消应抛 CancellationError")
        } catch is CancellationError {}
        XCTAssertEqual(capture.stopCount, 0)

        await eyes.stop()
        await eyes.stop()
        XCTAssertEqual(capture.stopCount, 1)
        XCTAssertEqual(axFrontReads.value, 0)
    }
}

private final class FrontState: @unchecked Sendable {
    private let lock = NSLock()
    private var current: FrontApp
    var value: FrontApp { lock.withLock { current } }
    init(_ value: FrontApp) { current = value }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

private final class CancellationTripwire: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false

    func arm() { lock.withLock { armed = true } }
    func cancelCurrentTaskIfArmed() {
        let shouldCancel = lock.withLock { () -> Bool in
            guard armed else { return false }
            armed = false
            return true
        }
        if shouldCancel { withUnsafeCurrentTask { $0?.cancel() } }
    }
}

private final class TestActivationSource: FrontAppActivationSource, @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [UUID: @Sendable (FrontApp) -> Void] = [:]
    func observe(_ handler: @escaping @Sendable (FrontApp) -> Void) -> UUID {
        let id = UUID()
        lock.withLock { observers[id] = handler }
        return id
    }
    func remove(_ id: UUID) { lock.withLock { observers[id] = nil } }
}

private struct TestAppFinderHost: AppFinderHost {
    func runningApps() async -> [AppRecord] { [] }
    func installedApps() async throws -> [AppRecord] { [] }
    func installedApp(bundleID: String) async throws -> AppRecord? { nil }
    func launch(_ app: AppRecord) async throws -> AppRecord { app }
    func activate(_ app: AppRecord) async {}
    func hasWindow(_ app: AppRecord) async -> Bool { false }
    func isFrontmost(_ app: AppRecord) async -> Bool { false }
}

private final class FakeCaptureSource: CaptureSource, @unchecked Sendable {
    private let lock = NSLock()
    private var _startCount = 0
    private var _stopCount = 0
    private var _captureCount = 0
    private var frameHandler: (@Sendable (CapturedFrame) -> Void)?
    private var brokenHandler: (@Sendable () -> Void)?

    var startCount: Int { lock.withLock { _startCount } }
    var stopCount: Int { lock.withLock { _stopCount } }
    var captureCount: Int { lock.withLock { _captureCount } }

    func start(configuration: CaptureConfiguration, onFrame: @escaping @Sendable (CapturedFrame) -> Void,
               onBroken: @escaping @Sendable () -> Void) async throws {
        lock.withLock {
            _startCount += 1
            frameHandler = onFrame
            brokenHandler = onBroken
        }
    }
    func stop() async {
        lock.withLock {
            _stopCount += 1
            frameHandler = nil
            brokenHandler = nil
        }
    }
    func capture(region: Box?, configuration: CaptureConfiguration) async throws -> CGImage? {
        lock.withLock { _captureCount += 1 }
        return nil
    }
}
