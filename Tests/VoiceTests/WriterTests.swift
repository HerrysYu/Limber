import XCTest
@testable import LimberCore
@testable import LimberVoice

private enum SendFailure: Error { case failed }

private final class ControlledSocket: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var attempts: [String] = []
    private var pending: [CheckedContinuation<Void, Error>] = []
    private var cancelled = false

    func connect() async throws {}
    func receive() async throws -> String { throw CancellationError() }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let fail = lock.withLock { () -> Bool in
                if cancelled { return true }
                attempts.append(text)
                pending.append(continuation)
                return false
            }
            if fail { continuation.resume(throwing: CancellationError()) }
        }
    }

    func cancel() {
        let continuations = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            cancelled = true
            let current = pending
            pending.removeAll()
            return current
        }
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    func finishNext(_ result: Result<Void, Error>) -> Bool {
        guard let continuation = lock.withLock({ pending.isEmpty ? nil : pending.removeFirst() }) else { return false }
        continuation.resume(with: result)
        return true
    }

    func waitForAttempts(_ count: Int) async -> Bool {
        for _ in 0..<1_024 {
            if lock.withLock({ attempts.count >= count }) { return true }
            await Task.yield()
        }
        return lock.withLock { attempts.count >= count }
    }

    var sent: [String] { lock.withLock { attempts } }
}

private final class FailureCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class WriterTests: XCTestCase {
    func testSuccessfulOldSendIsNotRetriedAfterReconnect() async {
        let old = ControlledSocket()
        let fresh = ControlledSocket()
        let writer = SidebandWriter { _ in }
        writer.attach(old)
        writer.enqueue(command("first"))
        guard await old.waitForAttempts(1) else {
            writer.stop()
            XCTFail("旧连接未开始发送")
            return
        }

        writer.disconnect(old)
        writer.attach(fresh)
        writer.enqueue(command("second"))
        XCTAssertTrue(old.finishNext(.success(())))
        guard await fresh.waitForAttempts(1) else {
            writer.stop()
            XCTFail("新连接未继续发送")
            return
        }

        XCTAssertEqual(fresh.sent, [#"{"type":"second"}"#])
        XCTAssertTrue(fresh.finishNext(.success(())))
        writer.stop()
    }

    func testFailedOldSendReplaysQueueInOrderAndStaleDisconnectKeepsNewSocket() async {
        let old = ControlledSocket()
        let fresh = ControlledSocket()
        let failures = FailureCount()
        let writer = SidebandWriter { _ in failures.add() }
        writer.attach(old)
        writer.enqueue(command("first"))
        guard await old.waitForAttempts(1) else {
            writer.stop()
            XCTFail("旧连接未开始发送")
            return
        }

        writer.disconnect(old)
        writer.attach(fresh)
        writer.disconnect(old)
        XCTAssertTrue(writer.isConnected)
        writer.enqueue(command("second"))
        XCTAssertTrue(old.finishNext(.failure(SendFailure.failed)))
        guard await fresh.waitForAttempts(1) else {
            writer.stop()
            XCTFail("新连接未重发队首")
            return
        }

        XCTAssertEqual(fresh.sent, [#"{"type":"first"}"#])
        XCTAssertTrue(fresh.finishNext(.success(())))
        guard await fresh.waitForAttempts(2) else {
            writer.stop()
            XCTFail("新连接未发送下一条")
            return
        }
        XCTAssertEqual(fresh.sent, [#"{"type":"first"}"#, #"{"type":"second"}"#])
        XCTAssertEqual(failures.count, 0)
        XCTAssertTrue(fresh.finishNext(.success(())))
        writer.stop()
    }

    func testStopCancelsPendingSendAndRejectsLaterCommands() async {
        let socket = ControlledSocket()
        let later = ControlledSocket()
        let writer = SidebandWriter { _ in }
        writer.attach(socket)
        writer.enqueue(command("before-stop"))
        guard await socket.waitForAttempts(1) else {
            writer.stop()
            XCTFail("发送未开始")
            return
        }

        writer.stop()
        writer.enqueue(command("after-stop"))
        writer.attach(later)

        XCTAssertFalse(writer.isConnected)
        XCTAssertEqual(socket.sent, [#"{"type":"before-stop"}"#])
        XCTAssertTrue(later.sent.isEmpty)
    }

    private func command(_ type: String) -> JSON { ["type": .string(type)] }
}
