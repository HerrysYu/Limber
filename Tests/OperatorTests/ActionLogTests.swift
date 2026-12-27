import XCTest
@testable import LimberCore
@testable import LimberOperator

final class ActionLogTests: XCTestCase {
    private func string(_ key: String, in entry: EventLog.Entry) -> String? {
        entry.fields.first(where: { $0.key == key })?.value.string
    }

    private func contains(_ key: String, in entry: EventLog.Entry) -> Bool {
        entry.fields.contains(where: { $0.key == key })
    }

    func testFailureLogsToolAndFixedReasonWithoutCallText() async throws {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("bad", "keys", [
            "keys": ["not-a-key credential-canary"],
            "summary": "private-summary-canary"
        ])
        await s.endRound()
        await s.wait("失败调用已回") { s.wire.output("bad") != nil }

        let entry = s.log.snapshot().first { $0.kind == .actionEnd }
        let failure = try XCTUnwrap(entry)
        XCTAssertEqual(string("call", in: failure), "keys")
        XCTAssertEqual(string("state", in: failure), "failed")
        XCTAssertEqual(string("reason", in: failure), EventLog.FailureReason.invalidCall.rawValue)
        XCTAssertFalse(contains("what", in: failure))
        XCTAssertFalse(contains("why", in: failure))
        XCTAssertFalse(contains("remark", in: failure))

        let failureLog = s.log.snapshot().filter { $0.kind == .actionEnd }
        let text = failureLog.flatMap(\.fields).map(\.value).map(\.text).joined(separator: " ")
        XCTAssertFalse(text.contains("credential-canary"))
        XCTAssertFalse(text.contains("private-summary-canary"))
    }

    func testRevisionLogsRunningQueuedAndLateCallCancellationReasons() async throws {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        await s.call("running", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.call("queued", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("鼠标动作已开始") { s.hands.isBusy }

        await s.conductor.typed("换个目标")
        await s.wait("已作废旧调用") { s.wire.unanswered.isEmpty }
        await s.issue("late", delegation: "d1", "press", ["id": 3, "summary": nil])
        XCTAssertTrue(s.wire.output("late")?.hasPrefix("cancelled") == true)

        await s.wait("运行中的动作已记取消") {
            s.log.snapshot().contains { $0.kind == .actionEnd }
        }
        let entries = s.log.snapshot()
        let cancelledCalls = entries.filter { $0.kind == .callCancelled }
        XCTAssertEqual(cancelledCalls.count, 3)
        XCTAssertEqual(cancelledCalls.compactMap { string("call", in: $0) }.sorted(), ["click", "press", "press"])
        XCTAssertTrue(cancelledCalls.allSatisfy { string("reason", in: $0) == EventLog.CancellationReason.revised.rawValue })

        let actionEnd = try XCTUnwrap(entries.first { $0.kind == .actionEnd })
        XCTAssertEqual(string("call", in: actionEnd), "click")
        XCTAssertEqual(string("state", in: actionEnd), "cancelled")
        XCTAssertEqual(string("reason", in: actionEnd), EventLog.CancellationReason.revised.rawValue)
        XCTAssertFalse(contains("what", in: actionEnd))
        XCTAssertFalse(contains("why", in: actionEnd))
        XCTAssertFalse(contains("remark", in: actionEnd))
        s.check()
    }

    func testConnectionLossReasonSurvivesBodyCancellation() async throws {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("鼠标动作已开始") { s.hands.isBusy }

        await s.conductor.connectionLost()
        await s.wait("断线取消已落日志") {
            s.log.snapshot().contains { $0.kind == .actionEnd }
        }

        let entries = s.log.snapshot()
        let cancelledCall = try XCTUnwrap(entries.first { $0.kind == .callCancelled })
        let cancelledAction = try XCTUnwrap(entries.first { $0.kind == .actionEnd })
        XCTAssertEqual(string("call", in: cancelledCall), "click")
        XCTAssertEqual(string("reason", in: cancelledCall), EventLog.CancellationReason.connectionLost.rawValue)
        XCTAssertEqual(string("call", in: cancelledAction), "click")
        XCTAssertEqual(string("state", in: cancelledAction), "cancelled")
        XCTAssertEqual(string("reason", in: cancelledAction), EventLog.CancellationReason.connectionLost.rawValue)
        XCTAssertFalse(contains("what", in: cancelledAction))
        s.check()
    }

    func testBodyCancellationKeepsItsSpecificReasonWithoutLoggingInput() async throws {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        let sensitiveText = "sensitive-type-text-canary"
        await s.call("c1", "type_text", ["text": .string(sensitiveText)])
        await s.endRound()
        await s.wait("键入动作已开始") { s.hands.isBusy }

        s.hands.drop(.bodyUnavailable, before: 1)
        await s.wait("身体取消已落日志") {
            s.log.snapshot().contains { $0.kind == .actionEnd }
        }

        let action = try XCTUnwrap(s.log.snapshot().first { $0.kind == .actionEnd })
        XCTAssertEqual(string("call", in: action), "type_text")
        XCTAssertEqual(string("state", in: action), "cancelled")
        XCTAssertEqual(string("reason", in: action), EventLog.CancellationReason.bodyUnavailable.rawValue)
        let actionText = action.fields.map(\.value).map(\.text).joined(separator: " ")
        XCTAssertFalse(actionText.contains(sensitiveText))
        XCTAssertFalse(contains("what", in: action))
        s.check()
    }

    func testUserHaltIsRecordedSeparatelyFromRevision() async throws {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("鼠标动作已开始") { s.hands.isBusy }

        await s.conductor.halt(because: "用户喊停")
        await s.wait("喊停原因已落日志") {
            s.log.snapshot().contains { $0.kind == .actionEnd }
        }

        let entries = s.log.snapshot()
        let call = try XCTUnwrap(entries.first { $0.kind == .callCancelled })
        let action = try XCTUnwrap(entries.first { $0.kind == .actionEnd })
        XCTAssertEqual(string("reason", in: call), EventLog.CancellationReason.halted.rawValue)
        XCTAssertEqual(string("reason", in: action), EventLog.CancellationReason.halted.rawValue)
        XCTAssertEqual(string("call", in: call), "click")
        XCTAssertEqual(string("call", in: action), "click")
        s.check()
    }
}
