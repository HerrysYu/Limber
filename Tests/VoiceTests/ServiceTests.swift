import XCTest
import Foundation
@testable import LimberCore
@testable import LimberVoice

private struct StubReply {
    var status: Int = 200
    var body = Data()
    var error: Error?
}

private final class StubRegistry: @unchecked Sendable {
    static let shared = StubRegistry()
    private let lock = NSLock()
    private var handler: ((URLRequest) -> StubReply)?

    func install(_ handler: ((URLRequest) -> StubReply)?) {
        lock.withLock { self.handler = handler }
    }

    func reply(to request: URLRequest) -> StubReply? {
        let handler = lock.withLock { self.handler }
        return handler?(request)
    }
}

private final class StubURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let reply = StubRegistry.shared.reply(to: request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: LineError.invalidReply)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !reply.body.isEmpty { client?.urlProtocol(self, didLoad: reply.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    @discardableResult
    func add(_ request: URLRequest) -> Int {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream,
           let body = Self.read(stream) {
            request.httpBody = body
        }
        return lock.withLock {
            requests.append(request)
            return requests.count
        }
    }

    func all() -> [URLRequest] {
        lock.withLock { requests }
    }

    private static func read(_ stream: InputStream) -> Data? {
        stream.open()
        defer { stream.close() }
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 16_384)
        defer { buffer.deallocate() }
        var data = Data()
        while true {
            let count = stream.read(buffer, maxLength: 16_384)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class FakeKeychain: KeychainAccess, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var reads = 0

    func contains() throws -> Bool {
        lock.withLock { value != nil }
    }

    func read() throws -> String {
        try lock.withLock {
            reads += 1
            guard let value else { throw LineError.key }
            return value
        }
    }

    func save(_ key: String) throws {
        lock.withLock { value = key }
    }

    var readCount: Int { lock.withLock { reads } }
}

private final class FakeLiveSocket: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [String]
    private var waiters: [CheckedContinuation<String, Error>] = []
    private var sent: [String] = []
    private var connected = false
    private var cancelled = false
    private var receives = 0

    init(messages: [String]) { self.messages = messages }

    func connect() async throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            connected = true
        }
    }

    func receive() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            let result: Result<String, Error>? = lock.withLock {
                receives += 1
                if cancelled { return .failure(CancellationError()) }
                if !messages.isEmpty { return .success(messages.removeFirst()) }
                waiters.append(continuation)
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }

    func send(_ text: String) async throws {
        try lock.withLock {
            if cancelled { throw CancellationError() }
            sent.append(text)
        }
    }

    func cancel() {
        let pending = lock.withLock {
            cancelled = true
            let pending = waiters
            waiters.removeAll()
            return pending
        }
        pending.forEach { $0.resume(throwing: CancellationError()) }
    }

    var sentMessages: [String] { lock.withLock { sent } }

    var receiveCount: Int { lock.withLock { receives } }

    var isConnected: Bool { lock.withLock { connected } }
}

private final class ManualTimer: KeepaliveTimer, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func cancel() { lock.withLock { stopped = true } }
    var isStopped: Bool { lock.withLock { stopped } }
}

private final class ManualScheduler: @unchecked Sendable {
    private struct Entry {
        let delay: TimeInterval
        let timer: ManualTimer
        let action: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func schedule(after delay: TimeInterval, action: @escaping @Sendable () -> Void) -> any KeepaliveTimer {
        let timer = ManualTimer()
        lock.withLock { entries.append(Entry(delay: delay, timer: timer, action: action)) }
        return timer
    }

    func fire(after delay: TimeInterval) -> Bool {
        let entry = lock.withLock { () -> Entry? in
            guard let index = entries.firstIndex(where: { $0.delay == delay && !$0.timer.isStopped }) else { return nil }
            return entries.remove(at: index)
        }
        guard let entry else { return false }
        entry.action()
        return true
    }

    var activeDelays: [TimeInterval] {
        lock.withLock { entries.filter { !$0.timer.isStopped }.map(\.delay) }
    }
}

private final class PingProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var completions: [@Sendable (Error?) -> Void] = []
    private var sends = 0

    func send(_ completion: @escaping @Sendable (Error?) -> Void) {
        lock.withLock {
            sends += 1
            completions.append(completion)
        }
    }

    func respond(_ error: Error? = nil) {
        let completion = lock.withLock { completions.isEmpty ? nil : completions.removeFirst() }
        completion?(error)
    }

    var count: Int { lock.withLock { sends } }
}

private final class PingFailureCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func add() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

final class ServiceTests: XCTestCase {
    override func tearDown() {
        StubRegistry.shared.install(nil)
        super.tearDown()
    }

    func testCreateDropsAudioFormatAndReturnsSessionAnswer() async throws {
        let log = RequestLog()
        let session = fakeSession { request in
            log.add(request)
            return StubReply(status: 201, body: Self.data(#"{"session":{"id":"live_1"},"transport":{"type":"webrtc","sdp":"answer"}}"#))
        }
        defer { session.invalidateAndCancel() }

        let config: JSON = [
            "model": "gpt-live-1.2",
            "audio": ["format": "pcm16", "output": ["voice": "bailin"]],
            "delegation": ["type": "responses"]
        ]
        let answer = try await OpenAIService(session: session).create(session: config, offer: "offer", key: "test-key")

        XCTAssertEqual(answer, LiveAnswer(id: "live_1", sdp: "answer"))
        let request = try XCTUnwrap(log.all().first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/v1/live/sessions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        let body = try XCTUnwrap(request.httpBody.flatMap(JSON.parse))
        XCTAssertNil(body["session"]?["audio"]?["format"])
        XCTAssertEqual(body["session"]?["audio"]?["output"]?["voice"]?.string, "bailin")
        XCTAssertEqual(body["transport"]?["sdp"]?.string, "offer")
        XCTAssertNil(body["type"]?.string)
    }

    func testVoiceRejectionRetriesOnceWithMarin() async throws {
        let log = RequestLog()
        let session = fakeSession { request in
            if log.add(request) == 1 {
                return StubReply(status: 400, body: Self.data(#"{"error":{"code":"invalid_value","message":"secret response text","param":"session.audio.output.voice"}}"#))
            }
            return StubReply(status: 201, body: Self.data(#"{"session":{"id":"live_2"},"transport":{"sdp":"answer-2"}}"#))
        }
        defer { session.invalidateAndCancel() }
        let config: JSON = ["audio": ["format": "pcm16", "output": ["voice": "tanyang"]]]

        let answer = try await OpenAIService(session: session).create(session: config, offer: "offer", key: "test-key")

        XCTAssertEqual(answer, LiveAnswer(id: "live_2", sdp: "answer-2", changedVoice: true))
        let requests = log.all()
        XCTAssertEqual(requests.count, 2)
        let firstBody = try XCTUnwrap(requests[0].httpBody.flatMap(JSON.parse))
        let secondBody = try XCTUnwrap(requests[1].httpBody.flatMap(JSON.parse))
        XCTAssertEqual(firstBody["session"]?["audio"]?["output"]?["voice"]?.string, "tanyang")
        XCTAssertEqual(secondBody["session"]?["audio"]?["output"]?["voice"]?.string, "marin")
        XCTAssertNil(secondBody["session"]?["audio"]?["format"])
    }

    func testOtherBadRequestDoesNotRetryVoice() async {
        let log = RequestLog()
        let session = fakeSession { request in
            log.add(request)
            return StubReply(status: 400, body: Self.data(#"{"error":{"message":"do not expose this","param":"session.instructions"}}"#))
        }
        defer { session.invalidateAndCancel() }

        do {
            _ = try await OpenAIService(session: session).create(
                session: ["audio": ["output": ["voice": "bailin"]]], offer: "offer", key: "secret-key"
            )
            XCTFail("应拒绝非声音错误")
        } catch let error as LineError {
            XCTAssertEqual(error, .http(400))
            XCTAssertFalse(error.line.contains("do not expose this"))
            XCTAssertFalse(error.line.contains("secret-key"))
        } catch {
            XCTFail("错误类型不符")
        }
        XCTAssertEqual(log.all().count, 1)
    }

    func testSuccessfulHTTPWithMalformedAnswerIsRejected() async {
        let session = fakeSession { _ in StubReply(status: 201, body: Self.data(#"{"session":{},"transport":{}}"#)) }
        defer { session.invalidateAndCancel() }

        do {
            _ = try await OpenAIService(session: session).create(session: [:], offer: "offer", key: "test-key")
            XCTFail("应拒绝缺少会话字段的响应")
        } catch let error as LineError {
            XCTAssertEqual(error, .invalidReply)
        } catch {
            XCTFail("错误类型不符")
        }
    }

    func testHTTPStatusesAndNetworkFailureAreRedacted() async {
        XCTAssertEqual(LineError.http(401).line, "API key 无效")
        for (status, expected, line) in [
            (401, LineError.key, "API key 无效"),
            (403, .http(403), "没有 GPT-Live 模型权限"),
            (404, .http(404), "没有 GPT-Live 模型权限"),
            (429, .http(429), "额度不足或请求过快")
        ] {
            let session = fakeSession { _ in
                StubReply(status: status, body: Self.data(#"{"error":{"message":"private-server-detail"}}"#))
            }
            do {
                _ = try await OpenAIService(session: session).create(session: [:], offer: "offer", key: "secret-key")
                XCTFail("应返回 HTTP 错误")
            } catch let error as LineError {
                XCTAssertEqual(error, expected)
                XCTAssertEqual(error.line, line)
                XCTAssertFalse(error.line.contains("private-server-detail"))
                XCTAssertFalse(error.line.contains("secret-key"))
            } catch {
                XCTFail("错误类型不符")
            }
            session.invalidateAndCancel()
        }

        let session = fakeSession { _ in StubReply(error: URLError(.notConnectedToInternet)) }
        defer { session.invalidateAndCancel() }
        do {
            _ = try await OpenAIService(session: session).create(session: [:], offer: "offer", key: "test-key")
            XCTFail("应报告离线")
        } catch let error as LineError {
            XCTAssertEqual(error, .offline)
            XCTAssertEqual(error.line, "连不上 OpenAI，请检查网络")
        } catch {
            XCTFail("错误类型不符")
        }
    }

    func testCheckUsesOneReadOnlyModelRequest() async {
        let log = RequestLog()
        let session = fakeSession { request in
            log.add(request)
            return StubReply(status: 200, body: Data())
        }
        defer { session.invalidateAndCancel() }

        let result = await OpenAIService(session: session).check("test-key")
        XCTAssertNil(result)
        let requests = log.all()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests[0].httpMethod, "GET")
        XCTAssertEqual(requests[0].url?.path, "/v1/models/gpt-live-1.2")
        XCTAssertEqual(requests[0].value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertNil(requests[0].httpBody)

        let forbidden = fakeSession { _ in StubReply(status: 403, body: Self.data(#"{"error":{"message":"do not leak"}}"#)) }
        defer { forbidden.invalidateAndCancel() }
        let reason = await OpenAIService(session: forbidden).check("test-key")
        XCTAssertEqual(reason, "没有 GPT-Live 模型权限")
    }

    func testHasKeyDoesNotReadSecretAndFakeStorageCanSave() throws {
        let storage = FakeKeychain()
        let adapter = KeyStoreAdapter(storage: storage)
        XCTAssertFalse(adapter.hasKey)
        XCTAssertEqual(storage.readCount, 0)

        try adapter.save("test-key")
        XCTAssertTrue(adapter.hasKey)
        XCTAssertEqual(storage.readCount, 0)
        XCTAssertEqual(try adapter.read(), "test-key")
        XCTAssertEqual(storage.readCount, 1)
    }

    func testSocketSkipsOnlyTopLevelReflectedAudio() async throws {
        let largeAudio = String(repeating: "Q", count: 1_000_000)
        let fake = FakeLiveSocket(messages: [
            "{\"audio\":\"\(largeAudio)\",\"type\":\"session.input_audio.append\"}",
            #"{"type":"session.output_audio.delta","delta":"AAAA"}"#,
            #"{"payload":{"type":"session.input_audio.append"},"note":"fake \"type\"","type":"response.created"}"#
        ])
        let socket = FilteringLiveSocket(transport: fake)

        try await socket.connect()
        try await socket.send("{\"type\":\"session.close\"}")
        let event = try await socket.receive()

        XCTAssertTrue(fake.isConnected)
        XCTAssertEqual(fake.receiveCount, 3)
        XCTAssertEqual(fake.sentMessages, ["{\"type\":\"session.close\"}"])
        XCTAssertTrue(event.contains("response.created"))
        socket.cancel()
    }

    func testCancelUnblocksPendingSocketReceive() async throws {
        let socket = FilteringLiveSocket(transport: FakeLiveSocket(messages: []))
        let waiting = Task { try await socket.receive() }
        await Task.yield()
        socket.cancel()

        do {
            _ = try await waiting.value
            XCTFail("取消后不应继续等待")
        } catch is CancellationError {
        } catch {
            XCTFail("错误类型不符")
        }
    }

    func testWebSocketKeepaliveWaitsForPongThenTimesOut() {
        let scheduler = ManualScheduler()
        let pings = PingProbe()
        let failures = PingFailureCount()
        let keepalive = WebSocketKeepalive(
            interval: 5,
            timeout: 2,
            schedule: { delay, action in scheduler.schedule(after: delay, action: action) },
            ping: { completion in pings.send(completion) },
            onFailure: { failures.add() }
        )
        keepalive.start()

        XCTAssertEqual(scheduler.activeDelays, [5])
        XCTAssertTrue(scheduler.fire(after: 5))
        XCTAssertEqual(pings.count, 1)
        XCTAssertEqual(scheduler.activeDelays, [2])
        pings.respond()
        XCTAssertEqual(failures.count, 0)
        XCTAssertEqual(scheduler.activeDelays, [5])

        XCTAssertTrue(scheduler.fire(after: 5))
        XCTAssertEqual(pings.count, 2)
        XCTAssertTrue(scheduler.fire(after: 2))
        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(scheduler.activeDelays.isEmpty)
        keepalive.stop()
    }

    func testStoppingKeepaliveCancelsDeadlineAndIgnoresLatePong() {
        let scheduler = ManualScheduler()
        let pings = PingProbe()
        let failures = PingFailureCount()
        let keepalive = WebSocketKeepalive(
            interval: 5,
            timeout: 2,
            schedule: { delay, action in scheduler.schedule(after: delay, action: action) },
            ping: { completion in pings.send(completion) },
            onFailure: { failures.add() }
        )
        keepalive.start()
        XCTAssertTrue(scheduler.fire(after: 5))
        XCTAssertEqual(scheduler.activeDelays, [2])

        keepalive.stop()
        XCTAssertTrue(scheduler.activeDelays.isEmpty)
        pings.respond()
        XCTAssertEqual(failures.count, 0)
    }

    private func fakeSession(_ handler: @escaping (URLRequest) -> StubReply) -> URLSession {
        StubRegistry.shared.install(handler)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }

    private static func data(_ text: String) -> Data { Data(text.utf8) }
}
