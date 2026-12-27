import XCTest
@testable import LimberCore

final class GhostMotionTests: XCTestCase {
    private let perch = Vec(1115, 1300), step = 1.0 / 120
    private var clock = 0.0

    /// 一帧一帧往下走，记下每一帧的样子。
    private func play(_ m: inout GhostMotion, _ seconds: Double, yielded: Bool = false, _ frame: (Double) -> GhostFrame) -> [GhostMotion.Look?] {
        (0..<Int((seconds / step).rounded())).map { i in
            clock += step
            return m.advance(frame(Double(i) * step), isYielded: yielded, perch: perch, now: clock, dt: step)
        }
    }

    private func still(_ pose: GhostFrame.Pose, _ p: Vec = Vec(400, 400)) -> (Double) -> GhostFrame { { _ in GhostFrame(pose: pose, position: p) } }

    func testNothingToDrawAtRest() {
        var m = GhostMotion()
        XCTAssertTrue(play(&m, 0.1, still(.away)).allSatisfy { $0 == nil })
    }

    func testStaysExactlyWhereTheEngineSays() throws {
        var m = GhostMotion()
        var want: [Vec] = []
        let looks = play(&m, 0.3) { t in
            want.append(Vec(100 + 2000 * t, 300 + 500 * t))
            return GhostFrame(pose: .gliding, position: want.last!, velocity: Vec(2000, 500))
        }
        XCTAssertEqual(looks.map { $0?.position }, want)
        XCTAssertGreaterThan(try XCTUnwrap(looks[15]).opacity, 0.9, "八分之一秒里就该看清了")
        XCTAssertFalse(try XCTUnwrap(looks.last!).trail.isEmpty)
        XCTAssertGreaterThan(try XCTUnwrap(looks.last!).tilt, 15)
    }

    func testPressShrinksThenSpringsBack() throws {
        var m = GhostMotion()
        _ = play(&m, 0.4, still(.gliding))
        let down = try XCTUnwrap(play(&m, 0.05, still(.pressing)).first!)
        XCTAssertEqual(down.scale, 1.3 * 0.8, accuracy: 0.03)
        XCTAssertEqual(down.rings.count, 2)
        let after = try XCTUnwrap(play(&m, 0.4, still(.gliding)).last!)
        XCTAssertEqual(after.scale, 1.3, accuracy: 0.01)
        XCTAssertTrue(after.rings.isEmpty)
        // 连着按两下，每一下都要有圈。
        XCTAssertEqual(try XCTUnwrap(play(&m, 0.02, still(.pressing)).first!).rings.count, 2)
    }

    func testCarryingKeepsItsRing() throws {
        var m = GhostMotion()
        _ = play(&m, 0.3, still(.gliding))
        let looks = play(&m, 1, still(.carrying))
        XCTAssertTrue(looks.allSatisfy { $0?.rings.contains { $0.radius == 11 } ?? false })
        XCTAssertLessThan(try XCTUnwrap(looks.last!).scale, 1.2, "拎着的时候一直缩着")
        XCTAssertTrue(try XCTUnwrap(play(&m, 0.4, still(.gliding)).last!).rings.isEmpty)
    }

    func testTypingBecomesACaretWithAFlag() throws {
        var m = GhostMotion()
        let look = try XCTUnwrap(play(&m, 0.3, still(.typing)).last!)
        XCTAssertTrue(look.isCaret)
        XCTAssertFalse(look.flag.isEmpty)
        XCTAssertTrue(look.trail.isEmpty)
    }

    func testYieldTurnsYellowAndGoesHome() throws {
        var m = GhostMotion()
        _ = play(&m, 0.3, still(.gliding))
        let looks = play(&m, 1, yielded: true, still(.away))
        let seen = looks.prefix { $0 != nil }.compactMap { $0 }
        XCTAssertTrue(seen.allSatisfy(\.isYellow))
        XCTAssertGreaterThan(seen.count, 10, "要看得见它回去")
        XCTAssertLessThan(Double(seen.count) * step, 0.5)
        let far = seen.map { $0.position.distance(to: perch) }
        XCTAssertEqual(far, far.sorted(by: >), "一直往窝里走")
        XCTAssertLessThan(far.last!, 20)
        XCTAssertTrue(looks.suffix(30).allSatisfy { $0 == nil }, "收完就不用再画")
        // 接回来又是红的。
        XCTAssertFalse(try XCTUnwrap(play(&m, 0.1, still(.gliding)).last!).isYellow)
    }

    func testGoesHomeRedWhenTheWorkIsDone() {
        var m = GhostMotion()
        _ = play(&m, 0.3, still(.gliding))
        let seen = play(&m, 1, still(.away)).compactMap { $0 }
        XCTAssertFalse(seen.isEmpty)
        XCTAssertFalse(seen.contains(where: \.isYellow))
    }

    func testReducedMotion() throws {
        var m = GhostMotion()
        m.isStill = true
        let looks = play(&m, 0.2) { GhostFrame(pose: .gliding, position: Vec(100 + 2000 * $0, 300), velocity: Vec(2000, 0)) }
        XCTAssertTrue(looks.allSatisfy { $0?.trail.isEmpty == true && $0?.tilt == 0 && $0?.opacity == 1 })
        XCTAssertTrue(try XCTUnwrap(play(&m, 0.02, still(.pressing)).first!).rings.isEmpty)
        XCTAssertTrue(play(&m, 0.05, still(.away)).allSatisfy { $0 == nil }, "直接没有，不飞回去")
    }

    func testTrailCanBeTurnedOff() {
        var m = GhostMotion()
        m.showsTrail = false
        let looks = play(&m, 0.3) { GhostFrame(pose: .gliding, position: Vec(100 + 2000 * $0, 300), velocity: Vec(2000, 0)) }
        XCTAssertTrue(looks.allSatisfy { $0?.trail.isEmpty == true })
    }
}
