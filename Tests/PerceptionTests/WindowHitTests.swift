import AppKit
import LimberCore
import XCTest
@testable import LimberPerception

final class WindowHitTests: XCTestCase {
    func testConvertsMainScreenTopLeftPointToAppKitCoordinates() {
        let p = ScreenSpace.appKitPoint(Vec(35, 60), main: Box(0, 0, 1440, 900),
                                        cocoaFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        XCTAssertEqual(p.x, 35)
        XCTAssertEqual(p.y, 840)
    }

    func testSkipsTransparentShadowAndReturnsWindowBelow() async {
        let app = FrontApp(name: "Browser", bundleID: "app.browser", pid: 42)
        let server = FakeWindowServer(windows: [
            FakeWindow(number: 100, frame: CGRect(x: 0, y: 0, width: 1000, height: 800), ignoresMouseEvents: true),
            FakeWindow(number: 200, frame: CGRect(x: 0, y: 0, width: 1000, height: 800), ignoresMouseEvents: false)
        ], owners: [200: app])
        let hit = WindowHit(screen: { Box(0, 0, 1000, 800) },
                            windowAtPoint: { server.window(at: $0) },
                            applicationForWindow: { server.application(for: $0) },
                            cocoaFrame: { CGRect(x: 0, y: 0, width: 1000, height: 800) })

        let actual = await hit.hit(Vec(100, 100))
        XCTAssertEqual(actual, app)
        XCTAssertEqual(server.lastPoint, CGPoint(x: 100, y: 700))
    }

    func testReturnsOwnInteractiveWindowAndRejectsOutsideOrUnknownHit() async {
        let own = FrontApp(name: "顺手", bundleID: "local.limber", pid: 9)
        let ownHit = WindowHit(screen: { Box(0, 0, 100, 80) },
                               windowAtPoint: { _ in WindowHitResult(windowNumber: nil, application: own) },
                               applicationForWindow: { _ in XCTFail("自家窗口不应再查进程"); return nil },
                               cocoaFrame: { CGRect(x: 0, y: 0, width: 100, height: 80) })
        let ownResult = await ownHit.hit(Vec(50, 40))
        let outsideResult = await ownHit.hit(Vec(100, 40))
        XCTAssertEqual(ownResult, own)
        XCTAssertNil(outsideResult)

        let unknown = WindowHit(screen: { Box(0, 0, 100, 80) },
                                windowAtPoint: { _ in WindowHitResult(windowNumber: 300, application: nil) },
                                applicationForWindow: { _ in nil },
                                cocoaFrame: { CGRect(x: 0, y: 0, width: 100, height: 80) })
        let unknownResult = await unknown.hit(Vec(50, 40))
        XCTAssertNil(unknownResult)
    }
}

private struct FakeWindow {
    let number: Int
    let frame: CGRect
    let ignoresMouseEvents: Bool
}

private final class FakeWindowServer: @unchecked Sendable {
    private let lock = NSLock()
    private let windows: [FakeWindow]
    private let owners: [Int: FrontApp]
    private var _lastPoint: CGPoint?

    var lastPoint: CGPoint? { lock.withLock { _lastPoint } }

    init(windows: [FakeWindow], owners: [Int: FrontApp]) {
        self.windows = windows
        self.owners = owners
    }

    func window(at point: CGPoint) -> WindowHitResult? {
        lock.withLock { _lastPoint = point }
        guard let receiver = windows.first(where: { $0.frame.contains(point) && !$0.ignoresMouseEvents }) else { return nil }
        return WindowHitResult(windowNumber: receiver.number, application: nil)
    }

    func application(for number: Int) -> FrontApp? { owners[number] }
}
