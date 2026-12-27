import Foundation
import XCTest
import LimberCore
@testable import LimberVoice

final class LiveLineTests: XCTestCase {
    func testOpenThenSendsFIFOWithoutStartingAgain() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let service = LineFakeLiveService([socket])
        let line = makeLine(clock, [media], [monitor], service)
        line.sensitivity = .nan
        let states = StateLog()
        line.onState = { states.append($0) }

        try await line.open(["instructions": "test"])
        XCTAssertEqual(states.values, [.connecting, .live])
        XCTAssertEqual(service.createCalls.count, 1)
        XCTAssertEqual(service.createCalls.first?.2, "sk-test-secret")
        XCTAssertEqual(monitor.startValues.first?.0, 0.9)

        socket.holdsNextSend = true
        line.send(["type": "first"])
        line.send(["type": "second"])
        let started = await wait { socket.startedSends.count == 1 }
        XCTAssertTrue(started)
        XCTAssertEqual(socket.startedSends.count, 1)
        socket.releaseHeldSend()
        let sent = await wait { socket.sent.count == 2 }
        XCTAssertTrue(sent)
        XCTAssertEqual(socket.sent.compactMap { JSON.parse($0)?["type"]?.string }, ["first", "second"])
        XCTAssertFalse(socket.sent.contains { JSON.parse($0)?["type"]?.string == "session.start" })
    }

    func testReconnectUsesExponentialDelaysAndDrainsQueuedCommands() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let first = LineFakeSocket()
        let failingReconnect = LineFakeSocket()
        failingReconnect.connectFailure = .offline
        let recovered = LineFakeSocket()
        let service = LineFakeLiveService([first, failingReconnect, recovered])
        let line = makeLine(clock, [media], [monitor], service)
        let states = StateLog()
        line.onState = { states.append($0) }

        try await line.open(["instructions": "test"])
        first.disconnect()
        let lost = await wait { states.values.contains(.lost) }
        XCTAssertTrue(lost)
        line.send(["type": "queued"])

        let firstDelay = await clock.waitFor(0.3)
        XCTAssertTrue(firstDelay)
        clock.advance(0.3)
        let secondDelay = await clock.waitFor(0.6)
        XCTAssertTrue(secondDelay)
        clock.advance(0.6)

        let restored = await wait { states.values.last == .live && recovered.sent.count == 1 }
        XCTAssertTrue(restored)
        XCTAssertEqual(recovered.sent.compactMap { JSON.parse($0)?["type"]?.string }, ["queued"])
        XCTAssertEqual(service.socketCalls.map(\.1), ["sk-test-secret", "sk-test-secret", "sk-test-secret"])
        XCTAssertTrue(clock.sleeps.contains(0.3))
        XCTAssertTrue(clock.sleeps.contains(0.6))
    }

    func testUsageReplayIsDedupedAndVideoSecondsAreSplit() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let service = LineFakeLiveService([socket])
        let line = makeLine(clock, [media], [monitor], service)
        let seconds = SecondsLog()
        let messages = MessageLog()
        line.onSeconds = { seconds.append($0, $1) }
        line.onMessage = { messages.append($0) }

        try await line.open(["instructions": "test"])
        line.show(nil, at: 1)
        let first = #"{"type":"session.usage.updated","event_id":"usage-1","usage":{"seconds":10,"video_seconds":4}}"#
        socket.push(first)
        socket.push(first)
        socket.push(#"{"type":"session.usage.updated","event_id":"usage-2","usage":{"seconds":13,"video_seconds":5}}"#)
        socket.push(#"{"type":"session.usage.updated","event_id":"usage-old","usage":{"seconds":12,"video_seconds":4}}"#)
        socket.push(#"{"type":"session.closed","event_id":"closed-1","reason":"done","usage":{"seconds":15}}"#)

        let gotClosed = await wait { messages.values.count == 4 && seconds.values.count == 5 }
        XCTAssertTrue(gotClosed)
        XCTAssertEqual(seconds.values.map(\.added), [6, 4, 2, 1, 2])
        XCTAssertEqual(seconds.values.map(\.video), [false, true, false, true, true])
        XCTAssertEqual(messages.values.count, 4)
        XCTAssertEqual(messages.values.last?.event, .closed(reason: "done", seconds: 15))
    }

    func testUnexpectedClosedFailsAndRedactsErrorMessage() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let service = LineFakeLiveService([socket])
        let line = makeLine(clock, [media], [monitor], service)
        let states = StateLog()
        let messages = MessageLog()
        line.onState = { states.append($0) }
        line.onMessage = { messages.append($0) }

        try await line.open(["instructions": "test"])
        socket.push(#"{"type":"error","event_id":"err","error":{"code":"bad_request","message":"token sk-test-secret rejected","param":"sk-test-secret"}}"#)
        let redacted = await wait { messages.values.count == 1 }
        XCTAssertTrue(redacted)
        guard case .failure(_, let text, let param) = messages.values[0].event else {
            return XCTFail("应保留失败事件")
        }
        XCTAssertFalse(text.contains("sk-test-secret"))
        XCTAssertFalse(param?.contains("sk-test-secret") ?? false)

        socket.push(#"{"type":"session.closed","event_id":"closed","reason":"gone","usage":{"seconds":2}}"#)
        let failed = await wait { states.values.last.map { if case .failed = $0 { return true }; return false } ?? false }
        XCTAssertTrue(failed)
        XCTAssertEqual(states.values.last, .failed(LineError.gone.line))
    }

    func testCloseWaitsForClosedAndPairsSpeechWithFalse() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let service = LineFakeLiveService([socket])
        let line = makeLine(clock, [media], [monitor], service)
        let speech = BoolLog()
        line.onSpeech = { speech.append($0) }

        try await line.open(["instructions": "test"])
        monitor.emitSpeech(true)
        let closing = Task { await line.close() }
        let closeSent = await wait {
            socket.sent.contains { JSON.parse($0)?["type"]?.string == "session.close" }
        }
        XCTAssertTrue(closeSent)
        socket.push(#"{"type":"session.closed","event_id":"closed","reason":"done","usage":{"seconds":3}}"#)
        await closing.value

        XCTAssertEqual(speech.values, [true, false])
        XCTAssertEqual(media.stopCount, 1)
        XCTAssertEqual(monitor.stopCount, 1)
    }

    func testCloseTimeoutAndCancellationDuringOfferReleaseEverything() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let line = makeLine(clock, [media], [monitor], LineFakeLiveService([socket]))
        try await line.open(["instructions": "test"])

        let closing = Task { await line.close() }
        let timerReady = await clock.waitFor(3)
        XCTAssertTrue(timerReady)
        clock.advance(3)
        await closing.value
        XCTAssertEqual(media.stopCount, 1)
        XCTAssertEqual(monitor.stopCount, 1)

        let heldClock = LineFakeClock()
        let heldMedia = LineFakeMediaPeer()
        heldMedia.holdsOffer = true
        let heldMonitor = LineFakeSpeechMonitor()
        let heldSocket = LineFakeSocket()
        let heldLine = makeLine(heldClock, [heldMedia], [heldMonitor], LineFakeLiveService([heldSocket]))
        let opening = Task { try await heldLine.open(["instructions": "test"]) }
        let offerStarted = await wait { heldMedia.offerStarted }
        XCTAssertTrue(offerStarted)
        await heldLine.close()
        do {
            try await opening.value
            XCTFail("关闭中的 open 应取消")
        } catch is CancellationError {
        }
        XCTAssertTrue(heldMedia.stopped)
        XCTAssertEqual(heldMonitor.stopCount, 1)
        XCTAssertFalse(heldSocket.connected)
    }

    func testReopenIgnoresOldSocketAndRTCFailureIsTerminal() async throws {
        let clock = LineFakeClock()
        let oldMedia = LineFakeMediaPeer()
        let newMedia = LineFakeMediaPeer()
        let oldMonitor = LineFakeSpeechMonitor()
        let newMonitor = LineFakeSpeechMonitor()
        let oldSocket = LineFakeSocket()
        let newSocket = LineFakeSocket()
        let service = LineFakeLiveService([oldSocket, newSocket])
        let line = makeLine(clock, [oldMedia, newMedia], [oldMonitor, newMonitor], service)
        let messages = MessageLog()
        let states = StateLog()
        line.onMessage = { messages.append($0) }
        line.onState = { states.append($0) }

        try await line.open(["instructions": "first"])
        try await line.open(["instructions": "second"])
        oldSocket.push(#"{"type":"session.input_transcript.delta","event_id":"old","delta":"stale"}"#)
        let cleanReopen = await wait { oldMedia.stopped && newSocket.connected }
        XCTAssertTrue(cleanReopen)
        XCTAssertTrue(messages.values.isEmpty)

        newMedia.emitConnection(false)
        let rtcTimer = await clock.waitFor(5)
        XCTAssertTrue(rtcTimer)
        clock.advance(5)
        let failed = await wait { states.values.last.map { if case .failed = $0 { return true }; return false } ?? false }
        XCTAssertTrue(failed)
        XCTAssertEqual(states.values.last, .failed(LineError.media.line))
        XCTAssertEqual(newMedia.stopCount, 1)
    }

    func testBackendExceptionDoesNotLeakKey() async {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let service = LineFakeLiveService([socket])
        service.failsCreate = true
        let line = makeLine(clock, [media], [monitor], service)
        do {
            try await line.open(["instructions": "test"])
            XCTFail("create 应失败")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("sk-test-secret"))
            XCTAssertEqual((error as? LineError)?.line, LineError.offline.line)
        }
        XCTAssertEqual(media.stopCount, 1)
        XCTAssertEqual(monitor.stopCount, 1)
    }

    func testRTCDeadlineRunsWhileOfferIsPendingAndRecovers() async {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        media.holdsOffer = true
        let monitor = LineFakeSpeechMonitor()
        let line = makeLine(clock, [media], [monitor], LineFakeLiveService([LineFakeSocket()]))
        let states = StateLog()
        line.onState = { states.append($0) }
        let opening = Task { try await line.open(["instructions": "test"]) }

        let started = await wait { media.offerStarted }
        XCTAssertTrue(started)
        media.emitConnection(false)
        let firstTimer = await clock.waitFor(5)
        XCTAssertTrue(firstTimer)
        media.emitConnection(true)
        clock.advance(5)
        XCTAssertFalse(media.stopped)

        media.emitConnection(false)
        let secondTimer = await clock.waitFor(5)
        XCTAssertTrue(secondTimer)
        clock.advance(5)
        do {
            try await opening.value
            XCTFail("媒体连续断开 5 秒后应失败")
        } catch {
            XCTAssertEqual((error as? LineError)?.line, LineError.media.line)
        }
        XCTAssertEqual(states.values.last, .failed(LineError.media.line))
        XCTAssertTrue(media.stopped)
        XCTAssertEqual(monitor.stopCount, 1)
    }

    func testCloseAfterDisconnectReattachesAndSendsClose() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let first = LineFakeSocket()
        let reattached = LineFakeSocket()
        let service = LineFakeLiveService([first, reattached])
        let line = makeLine(clock, [media], [monitor], service)
        try await line.open(["instructions": "test"])

        first.disconnect()
        let lost = await wait { first.cancelled }
        XCTAssertTrue(lost)
        let closing = Task { await line.close() }
        let sent = await wait {
            reattached.sent.contains { JSON.parse($0)?["type"]?.string == "session.close" }
        }
        XCTAssertTrue(sent)
        reattached.push(#"{"type":"session.closed","event_id":"closed-after-reconnect","reason":"done","usage":{"seconds":1}}"#)
        await closing.value
        XCTAssertEqual(service.socketCalls.count, 2)
        XCTAssertEqual(media.stopCount, 1)
    }

    func testLostSessionFailsAtSixtySeconds() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        let line = makeLine(clock, [media], [monitor], LineFakeLiveService([socket]))
        let states = StateLog()
        line.onState = { states.append($0) }
        try await line.open(["instructions": "test"])

        socket.disconnect()
        let reconnectSleep = await clock.waitFor(0.3)
        let lossDeadline = await clock.waitFor(60)
        XCTAssertTrue(reconnectSleep)
        XCTAssertTrue(lossDeadline)
        clock.advance(60)

        let failed = await wait { states.values.last.map { if case .failed = $0 { return true }; return false } ?? false }
        XCTAssertTrue(failed)
        XCTAssertEqual(states.values.last, .failed(LineError.offline.line))
        XCTAssertEqual(media.stopCount, 1)
    }

    func testReconnectTimersDoNotKeepLineAlive() async throws {
        let clock = LineFakeClock()
        let media = LineFakeMediaPeer()
        let monitor = LineFakeSpeechMonitor()
        let socket = LineFakeSocket()
        var line: LiveLine? = makeLine(clock, [media], [monitor], LineFakeLiveService([socket]))
        let weakLine = LineWeakReference(line!)
        try await line?.open(["instructions": "test"])
        socket.disconnect()
        let lost = await wait { socket.cancelled }
        XCTAssertTrue(lost)

        line = nil
        let released = await wait { weakLine.value == nil }
        XCTAssertTrue(released)
        XCTAssertEqual(media.stopCount, 1)
        XCTAssertEqual(monitor.stopCount, 1)
    }

    private func makeLine(
        _ clock: LineFakeClock,
        _ media: [LineFakeMediaPeer],
        _ monitors: [LineFakeSpeechMonitor],
        _ service: LineFakeLiveService
    ) -> LiveLine {
        let mediaSupply = LineSupply(media)
        let monitorSupply = LineSupply(monitors)
        return LiveLine(
            readKey: { "sk-test-secret" },
            makeMedia: { mediaSupply.next() },
            makeMonitor: { monitorSupply.next() },
            makeService: { service },
            sleep: { try await clock.sleep($0) }
        )
    }

    private func wait(
        file: StaticString = #filePath,
        line: UInt = #line,
        _ predicate: () -> Bool
    ) async -> Bool {
        for _ in 0..<10_000 {
            if predicate() { return true }
            await Task.yield()
        }
        return predicate()
    }
}

private final class LineSupply<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [Value]
    private var index = 0
    init(_ values: [Value]) { self.values = values }
    func next() -> Value {
        lock.withLock {
            guard !values.isEmpty else { fatalError("需要至少一个假值") }
            let value = values[min(index, values.count - 1)]
            index += 1
            return value
        }
    }
}

private final class LineWeakReference: @unchecked Sendable {
    weak var value: LiveLine?
    init(_ value: LiveLine) { self.value = value }
}

private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [LiveLine.State] = []
    var values: [LiveLine.State] { lock.withLock { storage } }
    func append(_ value: LiveLine.State) { lock.withLock { storage.append(value) } }
}

private final class MessageLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [LiveMessage] = []
    var values: [LiveMessage] { lock.withLock { storage } }
    func append(_ value: LiveMessage) { lock.withLock { storage.append(value) } }
}

private final class SecondsLog: @unchecked Sendable {
    struct Value { let added: Double; let video: Bool }
    private let lock = NSLock()
    private var storage: [Value] = []
    var values: [Value] { lock.withLock { storage } }
    func append(_ added: Double, _ video: Bool) { lock.withLock { storage.append(Value(added: added, video: video)) } }
}

private final class BoolLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Bool] = []
    var values: [Bool] { lock.withLock { storage } }
    func append(_ value: Bool) { lock.withLock { storage.append(value) } }
}
