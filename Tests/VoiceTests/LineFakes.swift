import CoreVideo
import Foundation
import LimberCore
@testable import LimberVoice

final class LineFakeClock: @unchecked Sendable {
    private struct Waiter {
        let deadline: Double
        let delay: Double
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var time = 0.0
    private var nextID = 0
    private var waits: [Int: Waiter] = [:]
    private var cancelled: Set<Int> = []
    private var history: [Double] = []

    var now: Double { lock.withLock { time } }
    var sleeps: [Double] { lock.withLock { history } }

    func sleep(_ delay: Double) async throws {
        let id = lock.withLock { () -> Int in
            nextID += 1
            return nextID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let immediate = lock.withLock { () -> Result<Void, Error>? in
                    history.append(delay)
                    if cancelled.remove(id) != nil { return .failure(CancellationError()) }
                    waits[id] = Waiter(deadline: time + delay, delay: delay, continuation: continuation)
                    return nil
                }
                if let immediate { continuation.resume(with: immediate) }
            }
        } onCancel: {
            self.cancel(id)
        }
    }

    func waitFor(_ delay: Double, file: StaticString = #filePath, line: UInt = #line) async -> Bool {
        for _ in 0..<5_000 {
            if lock.withLock({ waits.values.contains { abs($0.delay - delay) < 0.000_01 } }) { return true }
            await Task.yield()
        }
        return false
    }

    func advance(_ amount: Double) {
        let ready = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            time += amount
            let ids = waits.filter { $0.value.deadline <= time }.map(\.key)
            return ids.compactMap { waits.removeValue(forKey: $0)?.continuation }
        }
        ready.forEach { $0.resume() }
    }

    private func cancel(_ id: Int) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard let waiter = waits.removeValue(forKey: id) else {
                cancelled.insert(id)
                return nil
            }
            return waiter.continuation
        }
        continuation?.resume(throwing: CancellationError())
    }
}

final class LineFakeMediaPeer: MediaPeer, @unchecked Sendable {
    private let lock = NSLock()
    private var connectionHandler: (@Sendable (Bool) -> Void)?
    private var levelsHandler: (@Sendable (Double, Double) -> Void)?
    private var offerWaiter: CheckedContinuation<String, Error>?
    private var _offerStarted = false
    private var _stopped = false
    private var _stopCount = 0
    private var _muteCalls: [Bool] = []
    private var _sensitivityCalls: [(Double, Bool)] = []
    private var _showCount = 0
    var holdsOffer = false
    var failsAnswer = false

    var offerStarted: Bool { lock.withLock { _offerStarted } }
    var stopped: Bool { lock.withLock { _stopped } }
    var stopCount: Int { lock.withLock { _stopCount } }
    var muteCalls: [Bool] { lock.withLock { _muteCalls } }
    var sensitivityCalls: [(Double, Bool)] { lock.withLock { _sensitivityCalls } }
    var showCount: Int { lock.withLock { _showCount } }

    func offer(
        muted: Bool,
        connection: @escaping @Sendable (Bool) -> Void,
        levels: @escaping @Sendable (Double, Double) -> Void
    ) async throws -> String {
        let hold = lock.withLock { () -> Bool in
            _offerStarted = true
            connectionHandler = connection
            levelsHandler = levels
            _muteCalls.append(muted)
            return holdsOffer
        }
        guard hold else { return "fake-offer" }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let stopped = lock.withLock { () -> Bool in
                    guard !_stopped else { return true }
                    offerWaiter = continuation
                    return false
                }
                if stopped { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            self.stop()
        }
    }

    func answer(_ sdp: String) async throws {
        if lock.withLock({ _stopped }) { throw CancellationError() }
        if failsAnswer { throw LineError.media }
    }

    func mute(_ muted: Bool) { lock.withLock { _muteCalls.append(muted) } }
    func show(_ frame: CVPixelBuffer?, at time: Double) { lock.withLock { _showCount += 1 } }
    func stop() {
        let waiter = lock.withLock { () -> CheckedContinuation<String, Error>? in
            guard !_stopped else { return nil }
            _stopped = true
            _stopCount += 1
            defer { offerWaiter = nil }
            return offerWaiter
        }
        waiter?.resume(throwing: CancellationError())
    }

    func emitConnection(_ connected: Bool) { lock.withLock { connectionHandler }?(connected) }
    func emitLevels(_ local: Double, _ remote: Double) { lock.withLock { levelsHandler }?(local, remote) }
}

final class LineFakeSpeechMonitor: SpeechMonitor, @unchecked Sendable {
    private let lock = NSLock()
    private var speechHandler: (@Sendable (Bool) -> Void)?
    private var loudnessHandler: (@Sendable (Double) -> Void)?
    private var _startValues: [(Double, Bool)] = []
    private var _adjustValues: [(Double, Bool)] = []
    private var _stopCount = 0

    var startValues: [(Double, Bool)] { lock.withLock { _startValues } }
    var adjustValues: [(Double, Bool)] { lock.withLock { _adjustValues } }
    var stopCount: Int { lock.withLock { _stopCount } }

    func start(
        sensitivity: Double,
        muted: Bool,
        speech: @escaping @Sendable (Bool) -> Void,
        loudness: @escaping @Sendable (Double) -> Void
    ) {
        lock.withLock {
            _startValues.append((sensitivity, muted))
            speechHandler = speech
            loudnessHandler = loudness
        }
    }

    func levels(_ local: Double, _ remote: Double) {}
    func adjust(sensitivity: Double, muted: Bool) { lock.withLock { _adjustValues.append((sensitivity, muted)) } }
    func stop() { lock.withLock { _stopCount += 1 } }
    func emitSpeech(_ active: Bool) { lock.withLock { speechHandler }?(active) }
    func emitLoudness(_ value: Double) { lock.withLock { loudnessHandler }?(value) }
}

final class LineFakeSocket: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var _connected = false
    private var _cancelled = false
    private var terminalError: Error?
    private var incoming: [String] = []
    private var receiveWaiters: [CheckedContinuation<String, Error>] = []
    private var sendWaiter: (String, CheckedContinuation<Void, Error>)?
    private var _startedSends: [String] = []
    private var _sent: [String] = []
    private var _connectCount = 0
    private var _cancelCount = 0
    var connectFailure: LineError?
    var sendFailure: LineError?
    var holdsNextSend = false

    var connected: Bool { lock.withLock { _connected } }
    var cancelled: Bool { lock.withLock { _cancelled } }
    var sent: [String] { lock.withLock { _sent } }
    var startedSends: [String] { lock.withLock { _startedSends } }
    var connectCount: Int { lock.withLock { _connectCount } }
    var cancelCount: Int { lock.withLock { _cancelCount } }

    func connect() async throws {
        let result = lock.withLock { () -> Result<Void, Error> in
            _connectCount += 1
            if _cancelled { return .failure(CancellationError()) }
            if let connectFailure { return .failure(connectFailure) }
            _connected = true
            return .success(())
        }
        try result.get()
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let result = lock.withLock { () -> Result<String, Error>? in
                if _cancelled { return .failure(CancellationError()) }
                if let terminalError { return .failure(terminalError) }
                if !incoming.isEmpty { return .success(incoming.removeFirst()) }
                receiveWaiters.append(continuation)
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { continuation in
            let result = lock.withLock { () -> Result<Void, Error>? in
                _startedSends.append(text)
                if _cancelled || !_connected { return .failure(CancellationError()) }
                if let sendFailure { return .failure(sendFailure) }
                if holdsNextSend {
                    holdsNextSend = false
                    sendWaiter = (text, continuation)
                    return nil
                }
                _sent.append(text)
                return .success(())
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func push(_ text: String) {
        let waiter = lock.withLock { () -> CheckedContinuation<String, Error>? in
            guard !_cancelled else { return nil }
            if receiveWaiters.isEmpty {
                incoming.append(text)
                return nil
            }
            return receiveWaiters.removeFirst()
        }
        waiter?.resume(returning: text)
    }

    func disconnect(_ error: Error = LineError.offline) {
        let waiters = lock.withLock { () -> ([CheckedContinuation<String, Error>], (String, CheckedContinuation<Void, Error>)?) in
            _connected = false
            terminalError = error
            let receives = receiveWaiters
            receiveWaiters.removeAll()
            let sending = sendWaiter
            sendWaiter = nil
            return (receives, sending)
        }
        waiters.0.forEach { $0.resume(throwing: error) }
        waiters.1?.1.resume(throwing: error)
    }

    func releaseHeldSend(success: Bool = true) {
        let held = lock.withLock { () -> (String, CheckedContinuation<Void, Error>)? in
            let value = sendWaiter
            sendWaiter = nil
            if success, let value { _sent.append(value.0) }
            return value
        }
        guard let held else { return }
        if success { held.1.resume() }
        else { held.1.resume(throwing: LineError.offline) }
    }

    func cancel() {
        let waiters = lock.withLock { () -> ([CheckedContinuation<String, Error>], (String, CheckedContinuation<Void, Error>)?) in
            _cancelled = true
            _connected = false
            _cancelCount += 1
            let receives = receiveWaiters
            receiveWaiters.removeAll()
            let sending = sendWaiter
            sendWaiter = nil
            return (receives, sending)
        }
        waiters.0.forEach { $0.resume(throwing: CancellationError()) }
        waiters.1?.1.resume(throwing: CancellationError())
    }
}

final class LineFakeLiveService: LiveService, @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [LineFakeSocket]
    private var _socketCalls: [(String, String)] = []
    private var _createCalls: [(JSON, String, String)] = []
    private var nextSocket = 0
    var answer = LiveAnswer(id: "live_fake", sdp: "fake-answer")
    var changedVoice = false
    var failsCreate = false

    init(_ sockets: [LineFakeSocket]) { self.sockets = sockets }
    var socketCalls: [(String, String)] { lock.withLock { _socketCalls } }
    var createCalls: [(JSON, String, String)] { lock.withLock { _createCalls } }

    func create(session: JSON, offer: String, key: String) async throws -> LiveAnswer {
        let result = lock.withLock { () -> (Bool, LiveAnswer) in
            _createCalls.append((session, offer, key))
            var answer = self.answer
            answer.changedVoice = changedVoice
            return (failsCreate, answer)
        }
        if result.0 { throw LineFakeBackendError("backend failed with sk-test-secret") }
        return result.1
    }

    func socket(id: String, key: String) -> any LiveSocket {
        lock.withLock {
            _socketCalls.append((id, key))
            guard !sockets.isEmpty else { return LineFakeSocket() }
            let socket = sockets[min(nextSocket, sockets.count - 1)]
            nextSocket += 1
            return socket
        }
    }
}

struct LineFakeBackendError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}
