import Foundation
import LimberCore
import LimberOperator
import XCTest
@testable import LimberBody

// 手感的验收指标，在真的控制线程和真的时钟上量。
//
// 一共 40 次移动、200 次随机打断，大半时间在等真的时钟，顺着跑要两分多钟。
// 所以拆成 20 份，`scripts/test.py` 会同时跑，再把量到的数打出来。

/// 事件间隔 95% 落在一帧 ±1.5 毫秒里，相邻两帧速度变化不超过峰值的 25%，起步不超过两帧，落点不差。
private func move(_ times: Int) async throws {
    let b = Bench()
    // 第一次要建线程、热身，不算。
    _ = await b.driver.perform(.glide(to: Vec(500, 500), width: 40), revision: 1)
    await pause(0.2)
    var rng = SystemRandomNumberGenerator()
    for _ in 0..<times {
        var to = b.sink.cursor
        while to.distance(to: b.sink.cursor) < 120 { to = Vec(.random(in: 40...2500, using: &rng), .random(in: 40...1400, using: &rng)) }
        _ = await b.driver.perform(.click(at: to, width: 40, button: .left, count: 1), revision: 1)
        XCTAssertLessThan(b.sink.cursor.distance(to: to), 1e-6)
        // 有时马上接着做，有时歇一会儿让它睡着。
        await pause([0, 0.02, 0.15].randomElement(using: &rng)!)
    }
    let feel = Feel(b.trace.all, step: 1 / b.hz)
    print("手感：\(feel)")
    XCTAssertGreaterThanOrEqual(feel.steady, 0.95)
    XCTAssertLessThanOrEqual(try XCTUnwrap(feel.roughest), 0.25)
    XCTAssertLessThanOrEqual(try XCTUnwrap(percentile(feel.starts, 0.95)), 2 / b.hz)
}

/// 让开 95% 不超过 10 毫秒；让开到接回之间一个事件都没有；不留按着的键。
private func grab(_ times: Int) async throws {
    let b = Bench(patience: 0.02)
    var rng = SystemRandomNumberGenerator()
    for i in 0..<times {
        let p = Vec(.random(in: 40...2500, using: &rng), .random(in: 40...1400, using: &rng))
        let q = Vec(.random(in: 40...2500, using: &rng), .random(in: 40...1400, using: &rng))
        let action: BodyAction = [
            .click(at: p, width: 30, button: .left, count: 1), .click(at: p, width: 30, button: .left, count: 2),
            .drag(from: p, to: q, width: 40), .scroll(at: p, dx: 0, dy: 700), .type("hello limber 12345"),
            .keys([KeyChord(key: "a", modifiers: .command), KeyChord(key: "delete")])
        ].randomElement(using: &rng)!
        async let out = b.driver.perform(action, revision: 1)
        await pause(.random(in: 0...0.30, using: &rng))
        b.userMoves()
        _ = await out
        XCTAssertEqual(b.sink.stillDown, [], "第 \(i) 次：\(action)")
        XCTAssertFalse(b.driver.holdsSomething)
    }
    let feel = Feel(b.trace.all, step: 1 / b.hz)
    print("让开：\(feel.yields.count) 次，95% 在 \(String(format: "%.2f", (percentile(feel.yields, 0.95) ?? 0) * 1000)) 毫秒内，最慢 \(String(format: "%.2f", (feel.yields.max() ?? 0) * 1000))，抢了 \(feel.intrusions) 次")
    XCTAssertGreaterThan(feel.yields.count, times / 3, "真的打断到了才算数")
    XCTAssertLessThanOrEqual(try XCTUnwrap(percentile(feel.yields, 0.95)), 0.010)
    XCTAssertEqual(feel.intrusions, 0, "让开之后还在动")
}

final class FeelTests: XCTestCase {
    func testMoves1() async throws { try await move(10) }
    func testMoves2() async throws { try await move(10) }
    func testMoves3() async throws { try await move(10) }
    func testMoves4() async throws { try await move(10) }
    func testGrabs01() async throws { try await grab(13) }
    func testGrabs02() async throws { try await grab(13) }
    func testGrabs03() async throws { try await grab(13) }
    func testGrabs04() async throws { try await grab(13) }
    func testGrabs05() async throws { try await grab(13) }
    func testGrabs06() async throws { try await grab(13) }
    func testGrabs07() async throws { try await grab(13) }
    func testGrabs08() async throws { try await grab(13) }
    func testGrabs09() async throws { try await grab(12) }
    func testGrabs10() async throws { try await grab(12) }
    func testGrabs11() async throws { try await grab(12) }
    func testGrabs12() async throws { try await grab(12) }
    func testGrabs13() async throws { try await grab(12) }
    func testGrabs14() async throws { try await grab(12) }
    func testGrabs15() async throws { try await grab(12) }
    func testGrabs16() async throws { try await grab(12) }
}
