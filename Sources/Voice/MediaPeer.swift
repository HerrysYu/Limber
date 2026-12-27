import CoreVideo
import Foundation
import WebRTC

protocol MediaPeer: AnyObject, Sendable {
    func offer(
        muted: Bool,
        connection: @escaping @Sendable (Bool) -> Void,
        levels: @escaping @Sendable (Double, Double) -> Void
    ) async throws -> String
    func answer(_ sdp: String) async throws
    func mute(_ muted: Bool)
    func show(_ frame: CVPixelBuffer?, at time: Double)
    func stop()
}

enum MediaPeerError: Error, Equatable {
    case stopped
    case cancelled
    case timeout
    case failed
    case startupFailed
}

private final class Pending<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var result: Result<Value, Error>?
    private var finished = false

    func wait(start: (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if finished {
                let result = self.result ?? .failure(MediaPeerError.stopped)
                lock.unlock()
                continuation.resume(with: result)
                return
            }
            self.continuation = continuation
            lock.unlock()
            start { [weak self] result in self?.resolve(result) }
        }
    }

    func resolve(_ result: Result<Value, Error>) {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let continuation = self.continuation
        self.continuation = nil
        if continuation == nil { self.result = result }
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// 单会话 WebRTC 适配器。WebRTC 回调只完成等待，不在其线程阻塞。
final class WebRTCPeer: NSObject, MediaPeer, @unchecked Sendable {
    private enum State { case idle, offering, offered, answering, ready, stopped }
    private static let sslReady = RTCInitializeSSL()

    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "limber.voice.media-callbacks")
    private let callbackQueueKey = DispatchSpecificKey<Bool>()
    private let pendingVideo = PendingVideoSink()
    private let screenVideo: ScreenVideo
    private var state = State.idle
    private var factory: RTCPeerConnectionFactory?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var microphone: RTCAudioTrack?
    private var connectionHandler: (@Sendable (Bool) -> Void)?
    private var levelsHandler: (@Sendable (Double, Double) -> Void)?
    private var lastConnection: Bool?
    private var handshakeComplete = false
    private var iceCompletion: (@Sendable () -> Void)?
    private var readyCompletion: (@Sendable (Result<Void, Error>) -> Void)?
    private var pending: [UUID: @Sendable () -> Void] = [:]
    private var statsTimer: DispatchSourceTimer?
    private var statsInFlight = false

    override init() {
        screenVideo = ScreenVideo(sink: pendingVideo)
        super.init()
        callbackQueue.setSpecific(key: callbackQueueKey, value: true)
    }

    deinit { stop() }

    func offer(
        muted: Bool,
        connection: @escaping @Sendable (Bool) -> Void,
        levels: @escaping @Sendable (Double, Double) -> Void
    ) async throws -> String {
        try await withTaskCancellationHandler {
            do {
                return try await makeOffer(muted: muted, connection: connection, levels: levels)
            } catch {
                stop()
                throw clean(error)
            }
        } onCancel: {
            self.stop()
        }
    }

    func answer(_ sdp: String) async throws {
        try await withTaskCancellationHandler {
            do {
                try await applyAnswer(sdp)
            } catch {
                stop()
                throw clean(error)
            }
        } onCancel: {
            self.stop()
        }
    }

    func mute(_ muted: Bool) {
        lock.lock()
        let track = microphone
        let canChange = state != .stopped
        lock.unlock()
        if canChange { track?.isEnabled = !muted }
    }

    func show(_ frame: CVPixelBuffer?, at time: Double) {
        screenVideo.show(frame, at: time)
    }

    func stop() {
        let stopped = lock.withLock { () -> (RTCPeerConnection?, RTCPeerConnectionFactory?, RTCDataChannel?, RTCAudioTrack?, [@Sendable () -> Void], (@Sendable (Bool) -> Void)?)? in
            guard state != .stopped else { return nil }
            state = .stopped
            let peer = self.peer
            let factory = self.factory
            let channel = self.channel
            let microphone = self.microphone
            let completions = Array(pending.values)
            pending.removeAll()
            iceCompletion = nil
            readyCompletion = nil
            handshakeComplete = false
            statsTimer?.setEventHandler {}
            statsTimer?.cancel()
            statsTimer = nil
            statsInFlight = false
            let connection = takeConnectionLocked(false)
            connectionHandler = nil
            levelsHandler = nil
            self.microphone = nil
            self.peer = nil
            self.channel = nil
            self.factory = nil
            return (peer, factory, channel, microphone, completions, connection)
        }
        guard let (peer, factory, channel, microphone, completions, connection) = stopped else { return }

        for finish in completions { finish() }
        deliverCallback { connection?(false) }
        screenVideo.stop()
        pendingVideo.stop()
        microphone?.isEnabled = false
        channel?.delegate = nil
        channel?.close()
        peer?.delegate = nil
        peer?.close()
        withExtendedLifetime(factory) {}
    }

    private func makeOffer(
        muted: Bool,
        connection: @escaping @Sendable (Bool) -> Void,
        levels: @escaping @Sendable (Double, Double) -> Void
    ) async throws -> String {
        let started = lock.withLock { () -> Bool in
            guard state == .idle else { return false }
            state = .offering
            connectionHandler = connection
            levelsHandler = levels
            return true
        }
        guard started else { throw MediaPeerError.failed }

        guard Self.sslReady else { throw MediaPeerError.failed }
        let factory = RTCPeerConnectionFactory()
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let peer = factory.peerConnection(with: configuration, constraints: constraints, delegate: self) else {
            throw MediaPeerError.failed
        }
        let accepted = lock.withLock { () -> Bool in
            guard state == .offering else { return false }
            self.factory = factory
            self.peer = peer
            return true
        }
        guard accepted else {
            peer.delegate = nil
            peer.close()
            withExtendedLifetime(factory) {}
            throw MediaPeerError.stopped
        }

        let source = factory.videoSource(forScreenCast: true)
        let capturer = RTCVideoCapturer(delegate: source)
        let videoTrack = factory.videoTrack(with: source, trackId: "limber-screen")
        let transceiverInit = RTCRtpTransceiverInit()
        transceiverInit.direction = .sendOnly
        guard let video = peer.addTransceiver(with: videoTrack, init: transceiverInit) else {
            throw MediaPeerError.failed
        }
        let h264 = factory.rtpSenderCapabilities(forKind: kRTCMediaStreamTrackKindVideo)
            .codecs.filter { $0.name.caseInsensitiveCompare("H264") == .orderedSame }
        guard !h264.isEmpty else { throw MediaPeerError.failed }
        try video.setCodecPreferences(h264, error: ())
        pendingVideo.attach(source: source, capturer: capturer)

        let audioConstraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: [
                "googEchoCancellation": "true",
                "googNoiseSuppression": "true",
                "googAutoGainControl": "true"
            ]
        )
        let audioSource = factory.audioSource(with: audioConstraints)
        let microphone = factory.audioTrack(with: audioSource, trackId: "limber-microphone")
        microphone.isEnabled = !muted
        guard peer.add(microphone, streamIds: ["limber-audio"]) != nil else {
            throw MediaPeerError.failed
        }

        let dataChannelConfig = RTCDataChannelConfiguration()
        guard let channel = peer.dataChannel(forLabel: "oai-events", configuration: dataChannelConfig) else {
            throw MediaPeerError.failed
        }
        channel.delegate = self
        let acceptedTracks = lock.withLock { () -> Bool in
            guard state == .offering else { return false }
            self.microphone = microphone
            self.channel = channel
            return true
        }
        guard acceptedTracks else {
            channel.delegate = nil
            channel.close()
            microphone.isEnabled = false
            throw MediaPeerError.stopped
        }

        let offer: RTCSessionDescription = try await waitForCallback(timeout: 10) { finish in
            peer.offer(for: constraints) { description, error in
                if error != nil { finish(.failure(MediaPeerError.failed)) }
                else if let description { finish(.success(description)) }
                else { finish(.failure(MediaPeerError.failed)) }
            }
        }
        let _: Void = try await waitForCallback(timeout: 10) { finish in
            peer.setLocalDescription(offer) { error in
                finish(error == nil ? .success(()) : .failure(MediaPeerError.failed))
            }
        }
        do { try await waitForICE(peer) } catch MediaPeerError.timeout { }

        let sdp = peer.localDescription?.sdp ?? offer.sdp
        let offered = lock.withLock { () -> Bool in
            guard state == .offering else { return false }
            state = .offered
            return true
        }
        guard offered else { throw MediaPeerError.stopped }
        return sdp
    }

    private func applyAnswer(_ sdp: String) async throws {
        let peer = lock.withLock { () -> RTCPeerConnection? in
            guard state == .offered else { return nil }
            state = .answering
            return self.peer
        }
        guard let peer else { throw MediaPeerError.failed }

        let _: Void = try await waitForCallback(timeout: 20, timeoutError: .startupFailed) { finish in
            let accepted = self.lock.withLock { () -> Bool in
                guard self.state == .answering else { return false }
                self.readyCompletion = finish
                self.handshakeComplete = false
                return true
            }
            guard accepted else { finish(.failure(MediaPeerError.stopped)); return }

            let answer = RTCSessionDescription(type: .answer, sdp: sdp)
            peer.setRemoteDescription(answer) { error in
                if error != nil { self.failReady(.failed) }
            }
        }

        let ready = lock.withLock { () -> Bool in
            guard state == .answering else { return false }
            state = .ready
            return true
        }
        guard ready else { throw MediaPeerError.stopped }
        startStats()
        pendingVideo.start()
    }

    private func waitForCallback<Value>(
        timeout: UInt64,
        timeoutError: MediaPeerError = .timeout,
        start: @escaping (@escaping @Sendable (Result<Value, Error>) -> Void) -> Void
    ) async throws -> Value {
        let waiter = Pending<Value>()
        let id = UUID()
        let accepted = lock.withLock { () -> Bool in
            guard state != .stopped else { return false }
            pending[id] = { waiter.resolve(.failure(MediaPeerError.stopped)) }
            return true
        }
        guard accepted else { throw MediaPeerError.stopped }

        let timer = Task {
            try? await Task.sleep(nanoseconds: timeout * 1_000_000_000)
            if !Task.isCancelled { waiter.resolve(.failure(timeoutError)) }
        }
        defer {
            timer.cancel()
            _ = lock.withLock { pending.removeValue(forKey: id) }
        }
        return try await waiter.wait(start: start)
    }

    private func waitForICE(_ peer: RTCPeerConnection) async throws {
        if peer.iceGatheringState == .complete { return }
        let _: Void = try await waitForCallback(timeout: 2) { finish in
            let accepted = self.lock.withLock { () -> Bool in
                guard self.state != .stopped else { return false }
                self.iceCompletion = { finish(.success(())) }
                return true
            }
            guard accepted else { finish(.failure(MediaPeerError.stopped)); return }
            if peer.iceGatheringState == .complete {
                let completion = self.lock.withLock { () -> (@Sendable () -> Void)? in
                    defer { self.iceCompletion = nil }
                    return self.iceCompletion
                }
                completion?()
            }
        }
    }

    private func startStats() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "limber.voice.media-stats"))
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.requestStats() }
        let accepted = lock.withLock { () -> Bool in
            guard state == .ready else { return false }
            statsTimer = timer
            return true
        }
        guard accepted else {
            timer.resume()
            timer.cancel()
            return
        }
        timer.resume()
    }

    private func requestStats() {
        let peer = lock.withLock { () -> RTCPeerConnection? in
            guard state == .ready, !statsInFlight else { return nil }
            statsInFlight = true
            return self.peer
        }
        guard let peer else { return }
        peer.statistics { [weak self] report in
            guard let self else { return }
            let current = self.lock.withLock { () -> Bool in
                self.statsInFlight = false
                return self.state == .ready
            }
            guard current else { return }
            let (local, remote) = Self.audioLevels(in: report)
            self.deliverLevels(local, remote)
        }
    }

    private static func audioLevels(in report: RTCStatisticsReport) -> (Double, Double) {
        var local = 0.0
        var remote = 0.0
        for stat in report.statistics.values {
            guard let level = stat.values["audioLevel"] as? NSNumber else { continue }
            let value = min(1, max(0, level.doubleValue))
            let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
            guard kind == nil || kind == "audio" else { continue }
            if stat.type == "media-source" || stat.type == "track" {
                local = max(local, value)
            } else if stat.type == "inbound-rtp" {
                remote = max(remote, value)
            }
        }
        return (local, remote)
    }

    private func failReady(_ error: MediaPeerError) {
        let finish = lock.withLock { () -> (@Sendable (Result<Void, Error>) -> Void)? in
            defer { readyCompletion = nil }
            return readyCompletion
        }
        finish?(.failure(error))
    }

    private func takeConnectionLocked(_ connected: Bool) -> (@Sendable (Bool) -> Void)? {
        guard lastConnection != connected else { return nil }
        lastConnection = connected
        return connectionHandler
    }

    private func reportConnection(_ connected: Bool) {
        let handler = lock.withLock { () -> (@Sendable (Bool) -> Void)? in
            guard state != .stopped else { return nil }
            return takeConnectionLocked(connected)
        }
        guard let handler else { return }
        deliverCallback {
            guard self.lock.withLock({ self.state != .stopped }) else { return }
            handler(connected)
        }
    }

    private func deliverLevels(_ local: Double, _ remote: Double) {
        deliverCallback {
            let handler = self.lock.withLock { self.state == .ready ? self.levelsHandler : nil }
            handler?(local, remote)
        }
    }

    private func deliverCallback(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: callbackQueueKey) == true { body() }
        else { callbackQueue.sync(execute: body) }
    }

    private func clean(_ error: Error) -> MediaPeerError {
        if let error = error as? MediaPeerError { return error }
        if error is CancellationError { return .cancelled }
        return .failed
    }
}

func videoTimestampNanoseconds(_ time: Double) -> Int64 {
    guard time.isFinite else { return 0 }
    let safeSeconds = min(max(0, time), Double(Int64.max / 1_000_000_000))
    return Int64(safeSeconds * 1_000_000_000)
}

extension WebRTCPeer: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        switch newState {
        case .connected, .completed: reportConnection(true)
        case .disconnected, .failed, .closed: reportConnection(false)
        default: break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        guard newState == .complete else { return }
        let finish = lock.withLock { () -> (@Sendable () -> Void)? in
            defer { iceCompletion = nil }
            return iceCompletion
        }
        finish?()
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        guard dataChannel.label == "oai-events" else { return }
        let accepted = lock.withLock { () -> Bool in
            guard state != .stopped else { return false }
            channel = dataChannel
            return true
        }
        if accepted { dataChannel.delegate = self }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        switch newState {
        case .connected: reportConnection(true)
        case .disconnected, .failed, .closed: reportConnection(false)
        default: break
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didStartReceivingOn transceiver: RTCRtpTransceiver) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd receiver: RTCRtpReceiver, streams: [RTCMediaStream]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove receiver: RTCRtpReceiver) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didFailToGather event: RTCIceCandidateErrorEvent) {}
}

extension WebRTCPeer: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.label == "oai-events", dataChannel.readyState == .closed {
            failReady(.startupFailed)
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard dataChannel.label == "oai-events",
              lock.withLock({ state == .answering && !handshakeComplete }) else { return }
        guard !buffer.isBinary,
              let event = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = event["type"] as? String else { return }
        if type == "session.started" {
            let finish = lock.withLock { () -> (@Sendable (Result<Void, Error>) -> Void)? in
                handshakeComplete = true
                defer { readyCompletion = nil }
                return readyCompletion
            }
            finish?(.success(()))
        } else if type == "error" {
            failReady(.startupFailed)
        }
    }
}

private final class PendingVideoSink: VideoFrameSink, @unchecked Sendable {
    private let queue = DispatchQueue(label: "limber.voice.pending-video")
    private let queueKey = DispatchSpecificKey<Bool>()
    private var source: RTCVideoSource?
    private var capturer: RTCVideoCapturer?
    private var latest: CVPixelBuffer?
    private var latestTime: Double = 0
    private var started = false
    private var stopped = false

    init() { queue.setSpecific(key: queueKey, value: true) }

    func attach(source: RTCVideoSource, capturer: RTCVideoCapturer) {
        sync {
            guard !stopped else { return }
            self.source = source
            self.capturer = capturer
        }
    }

    func send(_ frame: CVPixelBuffer, at time: Double) {
        sync {
            guard !stopped else { return }
            latest = frame
            latestTime = time
            pushLatestIfReady()
        }
    }

    func start() {
        sync {
            guard !stopped else { return }
            started = true
            pushLatestIfReady()
        }
    }

    func stop() {
        sync {
            stopped = true
            started = false
            latest = nil
            source = nil
            capturer = nil
        }
    }

    private func sync(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: queueKey) == true { body() }
        else { queue.sync(execute: body) }
    }

    private func pushLatestIfReady() {
        guard started, let frame = latest, let source, let capturer else { return }
        push(frame, at: latestTime, source: source, capturer: capturer)
    }

    private func push(_ buffer: CVPixelBuffer, at time: Double, source: RTCVideoSource, capturer: RTCVideoCapturer) {
        let frame = RTCVideoFrame(
            buffer: RTCCVPixelBuffer(pixelBuffer: buffer),
            rotation: RTCVideoRotation(rawValue: 0)!,
            timeStampNs: videoTimestampNanoseconds(time)
        )
        source.capturer(capturer, didCapture: frame)
    }
}
