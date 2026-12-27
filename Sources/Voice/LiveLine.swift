import CoreVideo
import Foundation
import LimberCore
import LimberOperator

/// 管理 WebRTC 媒体、sideband 和一条会话的重连。
public final class LiveLine: Wire, @unchecked Sendable {
    public enum State: Equatable, Sendable {
        case off, connecting, live, lost, failed(String)
    }

    private enum Phase: Equatable { case opening, live, lost, closing, ended }

    private final class Session: @unchecked Sendable {
        let id: UInt64
        let writer: SidebandWriter
        var phase: Phase = .opening
        var failure: LineError?
        var key: String?
        var sessionID: String?
        var service: (any LiveService)?
        var media: (any MediaPeer)?
        var monitor: (any SpeechMonitor)?
        var socket: (any LiveSocket)?
        var openTask: Task<Void, Error>?
        var receiveTask: Task<Void, Never>?
        var reconnectTask: Task<Void, Never>?
        var lossTask: Task<Void, Never>?
        var closeAttachTask: Task<Void, Never>?
        var closeDeadlineTask: Task<Void, Never>?
        var rtcTask: Task<Void, Never>?
        var closeAttempted = false
        var closeEnqueued = false
        var closedReceived = false
        var rtcConnected = true
        var speechActive = false
        var activeSpeechCallback: (@Sendable (Bool) -> Void)?
        var deduper = Deduper()
        var hasVideo = false
        var reportedTotal = 0.0
        var reportedVideo = 0.0
        var readyWaiters: [CheckedContinuation<Void, Error>] = []
        var closeWaiters: [CheckedContinuation<Void, Never>] = []

        init(id: UInt64, writer: SidebandWriter) {
            self.id = id
            self.writer = writer
        }
    }

    private enum ReconnectResult { case attached, retry, stop }

    private struct Callbacks {
        var message: (@Sendable (LiveMessage) -> Void)?
        var state: (@Sendable (State) -> Void)?
        var speech: (@Sendable (Bool) -> Void)?
        var loudness: (@Sendable (Double) -> Void)?
        var seconds: (@Sendable (Double, Bool) -> Void)?
        var notice: (@Sendable (String) -> Void)?
    }

    private let lock = NSLock()
    private let readKey: @Sendable () throws -> String
    private let makeMedia: @Sendable () -> any MediaPeer
    private let makeMonitor: @Sendable () -> any SpeechMonitor
    private let makeService: @Sendable () -> any LiveService
    private let sleep: @Sendable (Double) async throws -> Void
    private var callbacks = Callbacks()
    private var generation: UInt64 = 0
    private var current: Session?
    private var currentState: State = .off
    private var muted = false
    private var sensitivityValue = 0.9

    public var onMessage: (@Sendable (LiveMessage) -> Void)? {
        get { lock.withLock { callbacks.message } }
        set { lock.withLock { callbacks.message = newValue } }
    }
    public var onState: (@Sendable (State) -> Void)? {
        get { lock.withLock { callbacks.state } }
        set { lock.withLock { callbacks.state = newValue } }
    }
    public var onSpeech: (@Sendable (Bool) -> Void)? {
        get { lock.withLock { callbacks.speech } }
        set { lock.withLock { callbacks.speech = newValue } }
    }
    public var onLoudness: (@Sendable (Double) -> Void)? {
        get { lock.withLock { callbacks.loudness } }
        set { lock.withLock { callbacks.loudness = newValue } }
    }
    public var onSeconds: (@Sendable (_ added: Double, _ withVideo: Bool) -> Void)? {
        get { lock.withLock { callbacks.seconds } }
        set { lock.withLock { callbacks.seconds = newValue } }
    }
    public var onNotice: (@Sendable (String) -> Void)? {
        get { lock.withLock { callbacks.notice } }
        set { lock.withLock { callbacks.notice = newValue } }
    }

    public var isMuted: Bool {
        get { lock.withLock { muted } }
        set {
            let values = lock.withLock { () -> ((any MediaPeer)?, (any SpeechMonitor)?, Double) in
                muted = newValue
                return (current?.media, current?.monitor, sensitivityValue)
            }
            values.0?.mute(newValue)
            values.1?.adjust(sensitivity: values.2, muted: newValue)
        }
    }

    public var sensitivity: Double {
        get { lock.withLock { sensitivityValue } }
        set {
            let value = newValue.isFinite ? min(max(newValue, 0), 1) : 0.9
            let values = lock.withLock { () -> ((any SpeechMonitor)?, Bool) in
                sensitivityValue = value
                return (current?.monitor, muted)
            }
            values.0?.adjust(sensitivity: value, muted: values.1)
        }
    }

    public init(readKey: @escaping @Sendable () throws -> String) {
        self.readKey = readKey
        makeMedia = { WebRTCPeer() }
        makeMonitor = { MacSpeechMonitor() }
        makeService = { OpenAIService() }
        sleep = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        }
    }

    /// 假设备和时钟只从测试入口注入。
    init(
        readKey: @escaping @Sendable () throws -> String,
        makeMedia: @escaping @Sendable () -> any MediaPeer,
        makeMonitor: @escaping @Sendable () -> any SpeechMonitor,
        makeService: @escaping @Sendable () -> any LiveService,
        sleep: @escaping @Sendable (Double) async throws -> Void
    ) {
        self.readKey = readKey
        self.makeMedia = makeMedia
        self.makeMonitor = makeMonitor
        self.makeService = makeService
        self.sleep = sleep
    }

    deinit {
        let (old, stopSpeech) = lock.withLock { () -> (Session?, (@Sendable (Bool) -> Void)?) in
            let value = current
            current = nil
            let callback = value.flatMap { $0.speechActive ? $0.activeSpeechCallback : nil }
            value?.speechActive = false
            value?.activeSpeechCallback = nil
            return (value, callback)
        }
        guard let old else { return }
        old.openTask?.cancel()
        old.receiveTask?.cancel()
        old.reconnectTask?.cancel()
        old.lossTask?.cancel()
        old.closeAttachTask?.cancel()
        old.closeDeadlineTask?.cancel()
        old.rtcTask?.cancel()
        old.writer.stop()
        old.monitor?.stop()
        old.media?.stop()
        stopSpeech?(false)
    }

    public func open(_ config: JSON) async throws {
        let (line, old, callback) = lock.withLock { () -> (Session, Session?, (@Sendable (State) -> Void)?) in
            generation &+= 1
            let id = generation
            let writer = SidebandWriter { [weak self] socket in self?.writerFailed(id, socket: socket) }
            let newLine = Session(id: id, writer: writer)
            let previous = current
            current = newLine
            let changed = currentState != .connecting
            currentState = .connecting
            return (newLine, previous, changed ? callbacks.state : nil)
        }
        if let old { cleanup(old, finalState: nil) }
        if let callback, lock.withLock({ current === line && currentState == .connecting }) { callback(.connecting) }

        let task = Task { [weak self, weak line] in
            guard let self, let line else { throw CancellationError() }
            try await self.start(line, with: config)
        }
        let stored = lock.withLock { () -> Bool in
            guard current === line, line.phase == .opening else { return false }
            line.openTask = task
            return true
        }
        if !stored { task.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { [weak self, weak line] in
                task.cancel()
                guard let self, let line else { return }
                Task { self.cancelOpen(line) }
            }
            lock.withLock {
                if current === line { line.openTask = nil }
            }
        } catch {
            if error is CancellationError {
                if let failure = lock.withLock({ line.failure }) { throw failure }
                cancelOpen(line)
                throw CancellationError()
            }
            let safe = asLineError(error, fallback: .offline)
            if isCurrent(line) { fail(line, safe) }
            throw safe
        }
    }

    public func close() async {
        let result = lock.withLock { () -> (Session?, Task<Void, Error>?, [Task<Void, Never>], (@Sendable (State) -> Void)?) in
            guard let line = current else {
                let changed = currentState != .off
                currentState = .off
                return (nil, nil, [], changed ? callbacks.state : nil)
            }
            let entering = line.phase != .closing
            line.phase = .closing
            let open = entering ? line.openTask : nil
            let tasks = entering ? [line.reconnectTask, line.lossTask, line.rtcTask].compactMap { $0 } : []
            line.reconnectTask = nil
            line.lossTask = nil
            line.rtcTask = nil
            return (line, open, tasks, nil)
        }
        if let callback = result.3, lock.withLock({ current == nil && currentState == .off }) { callback(.off) }
        guard let line = result.0 else { return }
        result.1?.cancel()
        result.2.forEach { $0.cancel() }
        guard lock.withLock({ line.sessionID != nil }) else { finishClose(line); return }
        let queueClose = lock.withLock { () -> Bool in
            guard current === line, line.phase == .closing, !line.closeEnqueued else { return false }
            line.closeEnqueued = true
            return true
        }
        if queueClose { line.writer.enqueue(LiveCommand.close) }
        ensureCloseCanSend(line)

        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let alreadyFinished = lock.withLock { () -> Bool in
                    if line.closedReceived || line.phase == .ended { return true }
                    line.closeWaiters.append(continuation)
                    return false
                }
                if alreadyFinished { continuation.resume() }
                let sleeper = sleep
                let owner = WeakBox(self)
                let weakLine = WeakBox(line)
                let timer = Task {
                    do { try await sleeper(3) } catch { return }
                    guard let self = owner.value, let line = weakLine.value else { return }
                    self.finishClose(line)
                }
                let keep = lock.withLock { () -> Bool in
                    guard current === line, line.phase == .closing else { return false }
                    line.closeDeadlineTask = timer
                    return true
                }
                if !keep { timer.cancel() }
            }
        } onCancel: { [weak self, weak line] in
            guard let self, let line else { return }
            Task { self.finishClose(line) }
        }
        finishClose(line)
    }

    public func send(_ command: JSON) {
        let writer = lock.withLock { () -> SidebandWriter? in
            guard let line = current, line.phase != .closing, line.phase != .ended else { return nil }
            return line.writer
        }
        writer?.enqueue(command)
    }

    public func show(_ frame: CVPixelBuffer?, at time: Double) {
        let media = lock.withLock { () -> (any MediaPeer)? in
            guard let line = current, line.phase != .ended else { return nil }
            line.hasVideo = true
            return line.media
        }
        media?.show(frame, at: time)
    }

    private func start(_ line: Session, with config: JSON) async throws {
        try Task.checkCancellation()
        let key: String
        do { key = try readKey() }
        catch { throw LineError.key }
        guard setKey(key, for: line) else { throw CancellationError() }

        let media = makeMedia()
        let monitor = makeMonitor()
        let audio = lock.withLock { (sensitivityValue, muted) }
        monitor.start(sensitivity: audio.0, muted: audio.1,
                      speech: { [weak self, weak line] active in self?.speech(active, from: line) },
                      loudness: { [weak self, weak line] level in self?.loudness(level, from: line) })
        guard install(media, monitor, for: line) else {
            monitor.stop()
            media.stop()
            throw CancellationError()
        }

        let offer: String
        do {
            offer = try await media.offer(
                muted: audio.1,
                connection: { [weak self, weak line] connected in self?.connection(connected, from: line) },
                levels: { [weak self, weak line] local, remote in self?.levels(local, remote, from: line) }
            )
        } catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw LineError.media
        }
        try requireOpening(line)
        let currentAudio = lock.withLock { (sensitivityValue, muted) }
        media.mute(currentAudio.1)
        monitor.adjust(sensitivity: currentAudio.0, muted: currentAudio.1)

        let service = makeService()
        guard setService(service, for: line) else { throw CancellationError() }
        let answer: LiveAnswer
        do { answer = try await service.create(session: config, offer: offer, key: key) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw asLineError(error, fallback: .offline)
        }
        guard setSessionID(answer.id, for: line) else { throw CancellationError() }
        if answer.changedVoice {
            let notice = lock.withLock { callbacks.notice }
            notice?("服务端改用了备用声音。")
        }

        do { try await media.answer(answer.sdp) }
        catch {
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            throw LineError.media
        }
        try requireOpening(line)

        let socket = service.socket(id: answer.id, key: key)
        do { try await socket.connect() }
        catch {
            socket.cancel()
            if Task.isCancelled || error is CancellationError { throw CancellationError() }
            let safe = asLineError(error, fallback: .offline)
            if isPermanent(safe) { throw safe }
            connectionLost(line, socket: nil)
            try await waitUntilLive(line)
            return
        }
        guard attach(socket, to: line, allowClosing: false) else {
            socket.cancel()
            throw CancellationError()
        }
    }

    private func attach(_ socket: any LiveSocket, to line: Session, allowClosing: Bool) -> Bool {
        let accepted = lock.withLock { () -> (Bool, (@Sendable (State) -> Void)?) in
            guard current === line, line.phase != .ended,
                  allowClosing ? line.phase == .closing : (line.phase == .opening || line.phase == .lost) else {
                return (false, nil)
            }
            line.socket = socket
            var callback: (@Sendable (State) -> Void)?
            if !allowClosing {
                line.phase = .live
                if !line.rtcConnected { armRTCLocked(line) }
                if currentState != .live {
                    currentState = .live
                    callback = callbacks.state
                }
            }
            return (true, callback)
        }
        guard accepted.0 else { return false }

        let gate = StartGate()
        let receiver = Task { [weak self, weak line] in
            await gate.wait()
            while !Task.isCancelled {
                let result = await receiveOne(socket)
                guard let self, let line else { return }
                if !self.handle(result, from: line, socket: socket) { return }
            }
        }
        let stored = lock.withLock { () -> Bool in
            guard current === line, line.socket === socket, line.phase != .ended else { return false }
            line.receiveTask?.cancel()
            line.receiveTask = receiver
            return true
        }
        guard stored else {
            gate.open()
            receiver.cancel()
            line.writer.disconnect(socket)
            socket.cancel()
            return false
        }
        line.writer.attach(socket)
        gate.open()
        let ready = lock.withLock { () -> (Bool, [CheckedContinuation<Void, Error>], [Task<Void, Never>]) in
            guard current === line, line.socket === socket, line.phase == .live else { return (false, [], []) }
            let waiters = line.readyWaiters
            line.readyWaiters.removeAll()
            let tasks = [line.reconnectTask, line.lossTask].compactMap { $0 }
            line.reconnectTask = nil
            line.lossTask = nil
            return (true, waiters, tasks)
        }
        if ready.0 {
            ready.1.forEach { $0.resume() }
            ready.2.forEach { $0.cancel() }
            accepted.1?(.live)
        }
        return true
    }

    private func handle(_ result: Result<String, Error>, from line: Session, socket: any LiveSocket) -> Bool {
        switch result {
        case .success(let text):
            guard isReceiving(socket, from: line) else { return false }
            guard let message = LiveMessage.parse(text) else { fail(line, .invalidReply); return false }
            let outcome = deliver(message, from: line, socket: socket)
            if case .failure(let code, _, _) = message.event {
                if code == "session_not_found" || code == "session_expired" { fail(line, .gone); return false }
                if code == "invalid_api_key" || code == "authentication_error" { fail(line, .key); return false }
            }
            if outcome.stop {
                if outcome.unexpected { fail(line, .gone) }
                return false
            }
            return true
        case .failure:
            guard !Task.isCancelled else { return false }
            connectionLost(line, socket: socket)
            return false
        }
    }

    private func deliver(_ raw: LiveMessage, from line: Session, socket: any LiveSocket) -> (unexpected: Bool, stop: Bool) {
        let result = lock.withLock { () -> (LiveMessage?, (@Sendable (LiveMessage) -> Void)?, [(Double, Bool, (@Sendable (Double, Bool) -> Void))], [CheckedContinuation<Void, Never>], Bool) in
            guard current === line, line.socket === socket, line.phase != .ended,
                  line.deduper.isNew(raw.eventID) else { return (nil, nil, [], [], false) }
            let message = sanitized(raw, key: line.key ?? "")
            var reports: [(Double, Bool, (@Sendable (Double, Bool) -> Void))] = []
            let closedSeconds: Double? = if case .closed(_, let seconds) = message.event { seconds } else { nil }
            let totals = [message.usageSeconds, closedSeconds].compactMap { $0 }.filter { $0.isFinite && $0 >= 0 }
            if let total = totals.max() {
                let totalMaximum = max(line.reportedTotal, total)
                let delta = max(0, totalMaximum - line.reportedTotal)
                let videoMaximum: Double
                if let video = message.videoSeconds, video.isFinite, video >= 0 {
                    videoMaximum = max(line.reportedVideo, min(video, totalMaximum))
                } else {
                    videoMaximum = min(totalMaximum, line.reportedVideo + (line.hasVideo ? delta : 0))
                }
                let videoDelta = message.videoSeconds == nil
                    ? (line.hasVideo ? delta : 0)
                    : min(delta, max(0, videoMaximum - line.reportedVideo))
                let audioDelta = max(0, delta - videoDelta)
                line.reportedTotal = totalMaximum
                line.reportedVideo = videoMaximum
                if let callback = callbacks.seconds {
                    if audioDelta > 0 { reports.append((audioDelta, false, callback)) }
                    if videoDelta > 0 { reports.append((videoDelta, true, callback)) }
                }
            }
            var unexpected = false
            var waiters: [CheckedContinuation<Void, Never>] = []
            if case .closed = message.event {
                line.closedReceived = true
                unexpected = line.phase != .closing
                waiters = line.closeWaiters
                line.closeWaiters.removeAll()
            }
            return (message, callbacks.message, reports, waiters, unexpected)
        }
        guard let message = result.0 else { return (false, false) }
        result.1?(message)
        for (added, video, callback) in result.2 { callback(added, video) }
        result.3.forEach { $0.resume() }
        if case .closed = message.event { return (result.4, true) }
        return (false, false)
    }

    private func sanitized(_ message: LiveMessage, key: String) -> LiveMessage {
        guard !key.isEmpty else { return message }
        func clean(_ text: String?) -> String? {
            text?.replacingOccurrences(of: key, with: "[隐藏]", options: .literal)
        }
        let event: LiveEvent
        switch message.event {
        case .failure(let code, let text, let param):
            event = .failure(code: clean(code) ?? code, message: clean(text) ?? text, param: clean(param))
        case .backend(let delegation, .roundEnded(let responseID, let ok, let usage, let problem)):
            event = .backend(delegationID: delegation, .roundEnded(responseID: responseID, ok: ok, usage: usage, problem: clean(problem)))
        default:
            event = message.event
        }
        return LiveMessage(eventID: message.eventID, event: event,
                           usageSeconds: message.usageSeconds, videoSeconds: message.videoSeconds)
    }

    private func connectionLost(_ line: Session, socket: (any LiveSocket)?) {
        var old: (any LiveSocket)?
        var oldReceiver: Task<Void, Never>?
        var callback: (@Sendable (State) -> Void)?
        var reconnect = false
        var closing = false
        lock.withLock {
            guard current === line, line.phase != .ended else { return }
            if let socket, let active = line.socket, active !== socket { return }
            old = line.socket
            line.socket = nil
            oldReceiver = line.receiveTask
            line.receiveTask = nil
            if line.phase == .closing {
                closing = true
                return
            }
            guard line.phase != .lost else { return }
            line.phase = .lost
            currentState = .lost
            callback = callbacks.state
            reconnect = true
            let sleeper = sleep
            let owner = WeakBox(self)
            let weakLine = WeakBox(line)
            line.lossTask = Task {
                do { try await sleeper(60) } catch { return }
                guard let self = owner.value, let line = weakLine.value else { return }
                let expired = self.lock.withLock { self.current === line && line.phase == .lost }
                if expired { self.fail(line, .offline) }
            }
            if !line.rtcConnected { armRTCLocked(line) }
        }
        oldReceiver?.cancel()
        if let old { line.writer.disconnect(old) }
        old?.cancel()
        if let callback, lock.withLock({ current === line && currentState == .lost }) { callback(.lost) }
        if closing { ensureCloseCanSend(line) }
        if reconnect { startReconnect(line) }
    }

    private func startReconnect(_ line: Session) {
        let owner = WeakBox(self)
        let weakLine = WeakBox(line)
        let sleeper = sleep
        let task = Task {
            var delay = 0.3
            var elapsed = 0.0
            while !Task.isCancelled {
                let interval = min(delay, 60 - elapsed)
                do { try await sleeper(interval) } catch { return }
                elapsed += interval
                if elapsed >= 60 { return }
                guard let socket = Self.reconnectSocket(owner: owner, line: weakLine) else { return }
                switch await Self.connectForReconnect(socket, owner: owner, line: weakLine) {
                case .attached, .stop: return
                case .retry: break
                }
                delay *= 2
            }
        }
        let kept = lock.withLock { () -> Bool in
            guard current === line, line.phase == .lost else { return false }
            line.reconnectTask = task
            return true
        }
        if !kept { task.cancel() }
    }

    private func ensureCloseCanSend(_ line: Session) {
        var enqueueClose = false
        let data = lock.withLock { () -> ((any LiveService), String, String)? in
            guard current === line, line.phase == .closing else { return nil }
            if line.writer.isConnected {
                if !line.closeEnqueued { line.closeEnqueued = true; enqueueClose = true }
                return nil
            }
            if line.socket != nil { return nil }
            guard !line.closeAttempted, let service = line.service,
                  let key = line.key, let id = line.sessionID else { return nil }
            line.closeAttempted = true
            return (service, key, id)
        }
        if enqueueClose { line.writer.enqueue(LiveCommand.close) }
        guard let data else { return }
        let owner = WeakBox(self)
        let weakLine = WeakBox(line)
        let task = Task {
            await Self.connectForClose(data.0.socket(id: data.2, key: data.1), owner: owner, line: weakLine)
        }
        let keep = lock.withLock { () -> Bool in
            guard current === line, line.phase == .closing else { return false }
            line.closeAttachTask = task
            return true
        }
        if !keep { task.cancel() }
    }

    private func waitUntilLive(_ line: Session) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let immediate = lock.withLock { () -> Result<Void, Error>? in
                switch line.phase {
                case .live: return .success(())
                case .opening, .lost:
                    line.readyWaiters.append(continuation)
                    return nil
                case .closing, .ended: return .failure(line.failure ?? CancellationError())
                }
            }
            if let immediate { continuation.resume(with: immediate) }
        }
    }

    private func requireOpening(_ line: Session) throws {
        try Task.checkCancellation()
        guard lock.withLock({ current === line && line.phase == .opening }) else { throw CancellationError() }
    }

    private func setKey(_ key: String, for line: Session) -> Bool {
        lock.withLock {
            guard current === line, line.phase == .opening else { return false }
            line.key = key
            return true
        }
    }

    private func setService(_ service: any LiveService, for line: Session) -> Bool {
        lock.withLock {
            guard current === line, line.phase == .opening else { return false }
            line.service = service
            return true
        }
    }

    private func setSessionID(_ id: String, for line: Session) -> Bool {
        lock.withLock {
            guard current === line, line.phase == .opening else { return false }
            line.sessionID = id
            return true
        }
    }

    private func install(_ media: any MediaPeer, _ monitor: any SpeechMonitor, for line: Session) -> Bool {
        lock.withLock {
            guard current === line, line.phase == .opening else { return false }
            line.media = media
            line.monitor = monitor
            return true
        }
    }

    private func isCurrent(_ line: Session) -> Bool {
        lock.withLock { current === line && line.phase != .ended }
    }

    private func isReceiving(_ socket: any LiveSocket, from line: Session) -> Bool {
        lock.withLock { current === line && line.phase != .ended && line.socket === socket }
    }

    private func cancelOpen(_ line: Session) {
        let shouldClose = lock.withLock { current === line && line.phase != .closing && line.phase != .ended }
        if shouldClose { cleanup(line, finalState: .off) }
    }

    private func finishClose(_ line: Session) { cleanup(line, finalState: .off) }

    private func fail(_ line: Session, _ error: LineError) {
        cleanup(line, finalState: .failed(error.line), error: error)
    }

    private func cleanup(_ line: Session, finalState: State?, error: LineError? = nil) {
        let result = lock.withLock { () -> ((any LiveSocket)?, (any MediaPeer)?, (any SpeechMonitor)?, [Task<Void, Never>], Task<Void, Error>?, [CheckedContinuation<Void, Error>], [CheckedContinuation<Void, Never>], (@Sendable (State) -> Void)?, (@Sendable (Bool) -> Void)?)? in
            guard line.phase != .ended else { return nil }
            line.phase = .ended
            line.failure = error
            let socket = line.socket
            line.socket = nil
            let receive = line.receiveTask
            line.receiveTask = nil
            let tasks = [line.reconnectTask, line.lossTask, line.closeAttachTask, line.closeDeadlineTask, line.rtcTask].compactMap { $0 }
            line.reconnectTask = nil
            line.lossTask = nil
            line.closeAttachTask = nil
            line.closeDeadlineTask = nil
            line.rtcTask = nil
            let open = line.openTask
            line.openTask = nil
            let ready = line.readyWaiters
            line.readyWaiters.removeAll()
            let close = line.closeWaiters
            line.closeWaiters.removeAll()
            let media = line.media
            let monitor = line.monitor
            let speechCallback = line.speechActive ? line.activeSpeechCallback : nil
            line.speechActive = false
            line.activeSpeechCallback = nil
            line.key = nil
            line.sessionID = nil
            line.service = nil
            line.media = nil
            line.monitor = nil
            var stateCallback: (@Sendable (State) -> Void)?
            if current === line {
                current = nil
                if let finalState, currentState != finalState {
                    currentState = finalState
                    stateCallback = callbacks.state
                }
            }
            return (socket, media, monitor, ([receive].compactMap { $0 } + tasks), open, ready, close, stateCallback, speechCallback)
        }
        guard let result else { return }
        result.0?.cancel()
        result.3.forEach { $0.cancel() }
        result.4?.cancel()
        line.writer.stop()
        result.2?.stop()
        result.1?.stop()
        result.8?(false)
        for waiter in result.5 {
            if let error { waiter.resume(throwing: error) }
            else { waiter.resume(throwing: CancellationError()) }
        }
        result.6.forEach { $0.resume() }
        if let finalState, let callback = result.7,
           lock.withLock({ current == nil && currentState == finalState }) { callback(finalState) }
    }

    private func connection(_ connected: Bool, from line: Session?) {
        guard let line else { return }
        lock.withLock {
            guard current === line, line.phase != .closing, line.phase != .ended else { return }
            line.rtcConnected = connected
            if connected {
                line.rtcTask?.cancel()
                line.rtcTask = nil
            } else if line.phase == .opening || line.phase == .live || line.phase == .lost {
                armRTCLocked(line)
            }
        }
    }

    private func armRTCLocked(_ line: Session) {
        guard !line.rtcConnected, line.rtcTask == nil,
              line.phase == .opening || line.phase == .live || line.phase == .lost else { return }
        let sleeper = sleep
        let owner = WeakBox(self)
        let weakLine = WeakBox(line)
        line.rtcTask = Task {
            do { try await sleeper(5) } catch { return }
            guard let self = owner.value, let line = weakLine.value else { return }
            let expired = self.lock.withLock {
                self.current === line && !line.rtcConnected
                    && (line.phase == .opening || line.phase == .live || line.phase == .lost)
            }
            if expired { self.fail(line, .media) }
        }
    }

    private func levels(_ local: Double, _ remote: Double, from line: Session?) {
        guard let line else { return }
        let monitor = lock.withLock { current === line && line.phase != .ended ? line.monitor : nil }
        monitor?.levels(local, remote)
    }

    private func speech(_ active: Bool, from line: Session?) {
        guard let line else { return }
        let callback = lock.withLock { () -> (@Sendable (Bool) -> Void)? in
            guard current === line, line.phase != .ended else { return nil }
            if active {
                guard line.phase != .closing, !line.speechActive, let callback = callbacks.speech else { return nil }
                line.speechActive = true
                line.activeSpeechCallback = callback
                return callback
            }
            guard line.speechActive else { return nil }
            line.speechActive = false
            defer { line.activeSpeechCallback = nil }
            return line.activeSpeechCallback
        }
        callback?(active)
    }

    private func loudness(_ value: Double, from line: Session?) {
        guard let line else { return }
        let callback = lock.withLock { current === line && line.phase != .ended ? callbacks.loudness : nil }
        callback?(value)
    }

    private func isPermanent(_ error: LineError) -> Bool {
        switch error {
        case .gone, .key, .media, .invalidReply: return true
        case .http(let status): return (400..<500).contains(status) && status != 408 && status != 429
        case .offline: return false
        }
    }

    private func asLineError(_ error: Error, fallback: LineError) -> LineError {
        (error as? LineError) ?? fallback
    }

    private static func reconnectSocket(owner: WeakBox<LiveLine>, line: WeakBox<Session>) -> (any LiveSocket)? {
        guard let owner = owner.value, let line = line.value else { return nil }
        let data = owner.lock.withLock { () -> ((any LiveService), String, String)? in
            guard owner.current === line, line.phase == .lost,
                  let service = line.service, let key = line.key, let id = line.sessionID else { return nil }
            return (service, key, id)
        }
        guard let data else { return nil }
        return data.0.socket(id: data.2, key: data.1)
    }

    private static func connectForReconnect(
        _ socket: any LiveSocket,
        owner: WeakBox<LiveLine>,
        line: WeakBox<Session>
    ) async -> ReconnectResult {
        do { try await socket.connect() }
        catch {
            socket.cancel()
            guard let owner = owner.value, let line = line.value else { return .stop }
            let safe = owner.asLineError(error, fallback: .offline)
            if owner.isPermanent(safe) { owner.fail(line, safe); return .stop }
            return .retry
        }
        guard let owner = owner.value, let line = line.value else { socket.cancel(); return .stop }
        if owner.attach(socket, to: line, allowClosing: false) { return .attached }
        socket.cancel()
        return .stop
    }

    private static func connectForClose(
        _ socket: any LiveSocket,
        owner: WeakBox<LiveLine>,
        line: WeakBox<Session>
    ) async {
        do { try await socket.connect() }
        catch { socket.cancel(); return }
        guard let owner = owner.value, let line = line.value else { socket.cancel(); return }
        if !owner.attach(socket, to: line, allowClosing: true) { socket.cancel() }
    }

    private func writerFailed(_ id: UInt64, socket: any LiveSocket) {
        let line = lock.withLock { current?.id == id ? current : nil }
        if let line { connectionLost(line, socket: socket) }
    }
}

private final class WeakBox<Value: AnyObject>: @unchecked Sendable {
    weak var value: Value?
    init(_ value: Value) { self.value = value }
}

private final class StartGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            let ready = lock.withLock { () -> Bool in
                guard !opened else { return true }
                waiters.append(continuation)
                return false
            }
            if ready { continuation.resume() }
        }
    }

    func open() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            opened = true
            let result = waiters
            waiters.removeAll()
            return result
        }
        pending.forEach { $0.resume() }
    }
}

private func receiveOne(_ socket: any LiveSocket) async -> Result<String, Error> {
    do { return .success(try await socket.receive()) }
    catch { return .failure(error) }
}
