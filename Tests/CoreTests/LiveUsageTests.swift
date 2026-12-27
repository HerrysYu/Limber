import XCTest
@testable import LimberCore

final class LiveUsageTests: XCTestCase {
    func testParsesCumulativeUsageAndVideoSeconds() {
        let update = LiveMessage.parse(#"{"type":"session.usage.updated","event_id":"usage_1","usage":{"seconds":12.5,"active_seconds":10,"paused_seconds":2.5,"video_seconds":4}}"#)
        XCTAssertEqual(update?.eventID, "usage_1")
        XCTAssertEqual(update?.event, .other("session.usage.updated"))
        XCTAssertEqual(update?.usageSeconds, 12.5)
        XCTAssertEqual(update?.videoSeconds, 4)

        let closed = LiveMessage.parse(#"{"type":"session.closed","reason":"done","usage":{"seconds":13,"video_seconds":5}}"#)
        XCTAssertEqual(closed?.event, .closed(reason: "done", seconds: 13))
        XCTAssertEqual(closed?.usageSeconds, 13)
        XCTAssertEqual(closed?.videoSeconds, 5)
    }

    func testUsageFieldsAreOptionalAndInvalidValuesAreIgnored() {
        let oldInit = LiveMessage(eventID: nil, event: .started(sessionID: "live_1"))
        XCTAssertNil(oldInit.usageSeconds)
        XCTAssertNil(oldInit.videoSeconds)

        for json in [
            #"{"type":"session.usage.updated","usage":{"seconds":-1,"video_seconds":2}}"#,
            #"{"type":"session.usage.updated","usage":{"seconds":"12","video_seconds":true}}"#,
            #"{"type":"session.usage.updated","usage":{"seconds":null,"video_seconds":-0.1}}"#,
            #"{"type":"session.usage.updated","usage":{}}"#
        ] {
            let message = LiveMessage.parse(json)
            XCTAssertEqual(message?.event, .other("session.usage.updated"))
            XCTAssertNil(message?.usageSeconds)
            XCTAssertNil(message?.videoSeconds)
        }

        let videoExceedsTotal = LiveMessage.parse(#"{"type":"session.usage.updated","usage":{"seconds":1,"video_seconds":2}}"#)
        XCTAssertEqual(videoExceedsTotal?.usageSeconds, 1)
        XCTAssertNil(videoExceedsTotal?.videoSeconds)

        let closed = LiveMessage.parse(#"{"type":"session.closed","reason":"done","usage":{"seconds":-1,"video_seconds":"5"}}"#)
        XCTAssertEqual(closed?.event, .closed(reason: "done", seconds: nil))
        XCTAssertNil(closed?.usageSeconds)
        XCTAssertNil(closed?.videoSeconds)
    }

    func testDurationChargesIgnoreInvalidValues() {
        var meter = Meter()
        meter.add(seconds: 60, withVideo: false)
        XCTAssertEqual(meter.seconds, 60)
        XCTAssertEqual(meter.dollars, 0.05, accuracy: 0.0000001)

        meter.add(seconds: 60, withVideo: true)
        XCTAssertEqual(meter.seconds, 120)
        XCTAssertEqual(meter.dollars, 0.12, accuracy: 0.0000001)

        meter.add(seconds: -1, withVideo: true)
        meter.add(seconds: .nan, withVideo: true)
        meter.add(seconds: .infinity, withVideo: true)
        XCTAssertEqual(meter.seconds, 120)
        XCTAssertEqual(meter.dollars, 0.12, accuracy: 0.0000001)
    }

    func testLongInputWeightsFreshCachedAndOutputSeparately() {
        var meter = Meter()
        meter.add(TokenUsage(input: 272_000, cached: 100_000, output: 100_000), model: .luna, priority: false)
        XCTAssertEqual(meter.dollars, 0.0682, accuracy: 0.00000001)

        meter = Meter()
        meter.add(TokenUsage(input: 272_001, cached: 100_000, output: 100_000), model: .luna, priority: false)
        XCTAssertEqual(meter.dollars, 0.1114002, accuracy: 0.00000001)

        meter = Meter()
        meter.add(TokenUsage(input: 300_000, cached: 100_000, output: 100_000), model: .luna, priority: true)
        XCTAssertEqual(meter.dollars, 0.234, accuracy: 0.00000001)
    }

    func testInvalidTokenUsageDoesNotChangeMeter() {
        var meter = Meter()
        meter.add(TokenUsage(input: -1, cached: 0, output: 0), model: .luna, priority: false)
        meter.add(TokenUsage(input: 10, cached: -1, output: 0), model: .luna, priority: false)
        meter.add(TokenUsage(input: 10, cached: 11, output: 0), model: .luna, priority: false)
        meter.add(TokenUsage(input: 10, cached: 0, output: -1), model: .luna, priority: false)
        XCTAssertEqual(meter, Meter())
    }
}
