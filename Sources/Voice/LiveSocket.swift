import Foundation

protocol LiveSocket: AnyObject, Sendable {
    func connect() async throws
    func receive() async throws -> String
    func send(_ text: String) async throws
    func cancel()
}

final class FilteringLiveSocket: LiveSocket, @unchecked Sendable {
    private let transport: any LiveSocket

    init(transport: any LiveSocket) {
        self.transport = transport
    }

    func connect() async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await transport.connect()
        } onCancel: {
            transport.cancel()
        }
    }

    func receive() async throws -> String {
        try await withTaskCancellationHandler {
            while true {
                try Task.checkCancellation()
                let text = try await transport.receive()
                let type = TopLevelJSONType.value(in: text)
                if type != "session.input_audio.append" && type != "session.output_audio.delta" {
                    return text
                }
            }
        } onCancel: {
            transport.cancel()
        }
    }

    func send(_ text: String) async throws {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await transport.send(text)
        } onCancel: {
            transport.cancel()
        }
    }

    func cancel() { transport.cancel() }
}

protocol KeepaliveTimer: Sendable {
    func cancel()
}

private struct TaskKeepaliveTimer: KeepaliveTimer {
    private let task: Task<Void, Never>

    init(after delay: TimeInterval, action: @escaping @Sendable () -> Void) {
        task = Task {
            do {
                try await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            action()
        }
    }

    func cancel() { task.cancel() }
}

final class WebSocketKeepalive: @unchecked Sendable {
    typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> any KeepaliveTimer
    typealias Ping = @Sendable (@escaping @Sendable (Error?) -> Void) -> Void

    private let lock = NSLock()
    private let interval: TimeInterval
    private let timeout: TimeInterval
    private let schedule: Schedule
    private let ping: Ping
    private let onFailure: @Sendable () -> Void
    private var running = false
    private var pinging = false
    private var timer: (any KeepaliveTimer)?

    init(interval: TimeInterval, timeout: TimeInterval, schedule: @escaping Schedule,
         ping: @escaping Ping, onFailure: @escaping @Sendable () -> Void) {
        self.interval = interval
        self.timeout = timeout
        self.schedule = schedule
        self.ping = ping
        self.onFailure = onFailure
    }

    func start() {
        let shouldStart = lock.withLock {
            guard !running else { return false }
            running = true
            return true
        }
        if shouldStart { schedulePing() }
    }

    func stop() {
        let old = lock.withLock { () -> (any KeepaliveTimer)? in
            running = false
            pinging = false
            defer { timer = nil }
            return timer
        }
        old?.cancel()
    }

    private func schedulePing() {
        let timer = schedule(interval) { [weak self] in self?.beginPing() }
        let keep = lock.withLock {
            guard running, !pinging else { return false }
            self.timer = timer
            return true
        }
        if !keep { timer.cancel() }
    }

    private func beginPing() {
        let shouldPing = lock.withLock {
            guard running, !pinging else { return false }
            pinging = true
            timer = nil
            return true
        }
        guard shouldPing else { return }

        let deadline = schedule(timeout) { [weak self] in self?.timedOut() }
        let keep = lock.withLock {
            guard running, pinging else { return false }
            timer = deadline
            return true
        }
        guard keep else {
            deadline.cancel()
            return
        }
        guard lock.withLock({ running && pinging }) else { return }
        ping { [weak self] error in self?.pong(error) }
    }

    private func pong(_ error: Error?) {
        let result = lock.withLock { () -> (Bool, (any KeepaliveTimer)?)? in
            guard running, pinging else { return nil }
            pinging = false
            let old = timer
            timer = nil
            if error != nil { running = false }
            return (error == nil, old)
        }
        guard let result else { return }
        result.1?.cancel()
        if result.0 {
            schedulePing()
        } else {
            onFailure()
        }
    }

    private func timedOut() {
        let result = lock.withLock { () -> (Bool, (any KeepaliveTimer)?) in
            guard running, pinging else { return (false, nil) }
            running = false
            pinging = false
            let old = timer
            timer = nil
            return (true, old)
        }
        guard result.0 else { return }
        result.1?.cancel()
        onFailure()
    }
}

final class URLSessionSocket: NSObject, LiveSocket, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let request: URLRequest?
    private let setupError: LineError?
    private var session: URLSession?
    private var task: URLSessionWebSocketTask?
    private var connectWaiters: [CheckedContinuation<Void, Error>] = []
    private var connected = false
    private var cancelled = false
    private var terminalError: Error?
    private var keepalive: WebSocketKeepalive?

    init(id: String, key: String) {
        if key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request = nil
            setupError = .key
        } else if id.isEmpty {
            request = nil
            setupError = .gone
        } else {
            let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
            if let part = id.addingPercentEncoding(withAllowedCharacters: safe),
               let url = URL(string: "wss://api.openai.com/v1/live/sessions/\(part)/attach") {
                var request = URLRequest(url: url)
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                request.cachePolicy = .reloadIgnoringLocalCacheData
                self.request = request
                setupError = nil
            } else {
                request = nil
                setupError = .gone
            }
        }
        super.init()
    }

    deinit { cancel() }

    func connect() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var immediate: Result<Void, Error>?
            var taskToStart: URLSessionWebSocketTask?

            lock.lock()
            if let terminalError {
                immediate = .failure(terminalError)
            } else if cancelled {
                immediate = .failure(CancellationError())
            } else if connected {
                immediate = .success(())
            } else if let setupError {
                terminalError = setupError
                immediate = .failure(setupError)
            } else if let request {
                connectWaiters.append(continuation)
                if task == nil {
                    let configuration = URLSessionConfiguration.ephemeral
                    configuration.urlCache = nil
                    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
                    configuration.urlCredentialStorage = nil
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    let task = session.webSocketTask(with: request)
                    task.maximumMessageSize = 64 * 1024 * 1024
                    self.session = session
                    self.task = task
                    taskToStart = task
                }
            } else {
                immediate = .failure(LineError.invalidReply)
            }
            lock.unlock()

            if let immediate {
                continuation.resume(with: immediate)
            }
            taskToStart?.resume()
        }
    }

    func receive() async throws -> String {
        let task = try activeTask()
        do {
            let message = try await task.receive()
            switch message {
            case .string(let text):
                return text
            case .data(let data):
                guard let text = String(data: data, encoding: .utf8) else { throw LineError.invalidReply }
                return text
            @unknown default:
                throw LineError.invalidReply
            }
        } catch {
            throw currentError(fallback: Self.socketError(error, response: task.response))
        }
    }

    func send(_ text: String) async throws {
        let task = try activeTask()
        do {
            try await task.send(.string(text))
        } catch {
            throw currentError(fallback: Self.socketError(error, response: task.response))
        }
    }

    func cancel() {
        lock.lock()
        guard !cancelled else {
            lock.unlock()
            return
        }
        cancelled = true
        if terminalError == nil { terminalError = CancellationError() }
        let error = terminalError ?? CancellationError()
        let waiters = connectWaiters
        connectWaiters.removeAll()
        let task = self.task
        let session = self.session
        let keepalive = self.keepalive
        self.task = nil
        self.session = nil
        self.keepalive = nil
        connected = false
        lock.unlock()

        keepalive?.stop()
        task?.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        waiters.forEach { $0.resume(throwing: error) }
    }

    private func activeTask() throws -> URLSessionWebSocketTask {
        lock.lock()
        defer { lock.unlock() }
        if let terminalError { throw terminalError }
        if cancelled { throw CancellationError() }
        guard connected, let task else { throw LineError.invalidReply }
        return task
    }

    private func currentError(fallback: Error) -> Error {
        lock.lock()
        defer { lock.unlock() }
        return terminalError ?? fallback
    }

    private func finish(_ error: Error, task finishedTask: URLSessionWebSocketTask) {
        lock.lock()
        guard task === finishedTask, !cancelled else {
            lock.unlock()
            return
        }
        terminalError = error
        connected = false
        let waiters = connectWaiters
        connectWaiters.removeAll()
        let session = self.session
        let keepalive = self.keepalive
        self.session = nil
        self.task = nil
        self.keepalive = nil
        lock.unlock()

        keepalive?.stop()
        waiters.forEach { $0.resume(throwing: error) }
        session?.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) {
        let keepalive = makeKeepalive(for: webSocketTask)
        lock.lock()
        guard task === webSocketTask, !cancelled, terminalError == nil, self.keepalive == nil else {
            lock.unlock()
            return
        }
        connected = true
        self.keepalive = keepalive
        let waiters = connectWaiters
        connectWaiters.removeAll()
        lock.unlock()
        keepalive.start()
        if !lock.withLock({ task === webSocketTask && self.keepalive === keepalive && !cancelled }) {
            keepalive.stop()
        }
        waiters.forEach { $0.resume() }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(Self.socketError(nil, response: webSocketTask.response), task: webSocketTask)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let webSocketTask = task as? URLSessionWebSocketTask else { return }
        finish(Self.socketError(error, response: task.response), task: webSocketTask)
    }

    private func makeKeepalive(for task: URLSessionWebSocketTask) -> WebSocketKeepalive {
        WebSocketKeepalive(
            interval: 20,
            timeout: 8,
            schedule: { delay, action in TaskKeepaliveTimer(after: delay, action: action) },
            ping: { [weak task] completion in
                guard let task else {
                    completion(URLError(.cancelled))
                    return
                }
                task.sendPing { completion($0) }
            },
            onFailure: { [weak self, weak task] in
                guard let task else { return }
                self?.keepaliveFailed(task)
            }
        )
    }

    private func keepaliveFailed(_ task: URLSessionWebSocketTask) {
        lock.lock()
        guard self.task === task, !cancelled else {
            lock.unlock()
            return
        }
        terminalError = LineError.offline
        connected = false
        let waiters = connectWaiters
        connectWaiters.removeAll()
        let session = self.session
        let keepalive = self.keepalive
        self.session = nil
        self.task = nil
        self.keepalive = nil
        lock.unlock()

        keepalive?.stop()
        task.cancel(with: .goingAway, reason: nil)
        session?.invalidateAndCancel()
        waiters.forEach { $0.resume(throwing: LineError.offline) }
    }

    private static func socketError(_ error: Error?, response: URLResponse?) -> Error {
        if let status = (response as? HTTPURLResponse)?.statusCode {
            if status == 404 || status == 410 { return LineError.gone }
            if status == 401 { return LineError.key }
            if status == 101 { return LineError.offline }
            return LineError.http(status)
        }
        if let error = error as? URLError, error.code == .cancelled { return CancellationError() }
        return LineError.offline
    }
}

private struct TopLevelJSONType {
    static func value(in text: String) -> String? {
        // 只扫顶层字段，跳过大音频字符串，不交给 JSON 解析。
        let bytes = text.utf8
        var index = bytes.startIndex
        var depth = 0
        skipWhitespace(in: bytes, index: &index)
        while index < bytes.endIndex {
            let byte = bytes[index]
            if byte == 34 {
                let start = bytes.index(after: index)
                guard let end = closingQuote(in: bytes, from: start) else { return nil }
                var next = bytes.index(after: end)
                skipWhitespace(in: bytes, index: &next)
                if depth == 1, next < bytes.endIndex, bytes[next] == 58,
                   bytes[start..<end].elementsEqual("type".utf8) {
                    next = bytes.index(after: next)
                    skipWhitespace(in: bytes, index: &next)
                    if next < bytes.endIndex, bytes[next] == 34 {
                        let valueStart = bytes.index(after: next)
                        guard let valueEnd = closingQuote(in: bytes, from: valueStart) else { return nil }
                        return String(decoding: bytes[valueStart..<valueEnd], as: UTF8.self)
                    }
                }
                index = bytes.index(after: end)
                continue
            }
            if byte == 123 || byte == 91 { depth += 1 }
            if byte == 125 || byte == 93 { depth -= 1 }
            index = bytes.index(after: index)
        }
        return nil
    }

    private static func closingQuote(in bytes: String.UTF8View, from start: String.Index) -> String.Index? {
        var index = start
        var escaped = false
        while index < bytes.endIndex {
            let byte = bytes[index]
            if escaped {
                escaped = false
            } else if byte == 92 {
                escaped = true
            } else if byte == 34 {
                return index
            }
            index = bytes.index(after: index)
        }
        return nil
    }

    private static func skipWhitespace(in bytes: String.UTF8View, index: inout String.Index) {
        while index < bytes.endIndex {
            let byte = bytes[index]
            guard byte == 9 || byte == 10 || byte == 13 || byte == 32 else { return }
            index = bytes.index(after: index)
        }
    }
}
