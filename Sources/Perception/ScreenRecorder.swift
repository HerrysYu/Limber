import AppKit
import CoreImage
import CoreVideo
import Darwin
import Foundation
import LimberCore

/// 眼睛里的短时屏幕录像。所有共享状态只在锁里读写，绘图和回调都在锁外。
final class ScreenRecorder: @unchecked Sendable {
    private struct Shared {
        var running = false
        var sleeping = false
        var generation = 0
        var privacyGeneration = 0
        var eventBlocked = false
        var privacyBlocked = false
        var firstAllowedFrameAt = -Double.infinity
        var screen: Box
        var displayID: CGDirectDisplayID
        var pixelWidth: Int
        var pixelHeight: Int
        var archive = FrameArchive()
        var recoveryID = 0
        var recoveryPending = false
        var failedGeneration: Int?
        var observers: [(NotificationCenter, NSObjectProtocol)] = []

        init(screen: Box, displayID: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int) {
            self.screen = screen
            self.displayID = displayID
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
        }
    }

    private struct ProcessItem: @unchecked Sendable {
        var frame: CapturedFrame
        var generation: Int
    }

    private struct DeliveredFrame: @unchecked Sendable {
        var buffer: CVPixelBuffer?
        var time: Double
        var generation: Int
        var isClear: Bool
    }

    private let lock = NSLock()
    private var shared: Shared
    private var frameCallback: (@Sendable (CVPixelBuffer?, Double) -> Void)?
    private var brokenCallback: (@Sendable (String) -> Void)?
    private let isBlocked: @Sendable () -> Bool
    private let sourceGate: CaptureSourceGate
    private let ownBundleID: String?
    private let observesSystem: Bool
    private let retryDelays: [UInt64]
    private var recoveryTask: Task<Void, Never>?

    private let imageContext = CIContext(options: [.cacheIntermediates: false])
    private let processingQueue = DispatchQueue(label: "limber.perception.frames", qos: .userInitiated)
    private let processLock = NSLock()
    private var pendingFrame: ProcessItem?
    private var processing = false

    private let deliveryQueue = DispatchQueue(label: "limber.perception.callbacks", qos: .userInitiated)
    private let deliveryLock = NSLock()
    private var pendingDelivery: DeliveredFrame?
    private var pendingClearItem: DeliveredFrame?
    private var delivering = false

    private static let ticksPerSecond: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return 1e9 * Double(info.denom) / Double(info.numer)
    }()

    /// 供总接线创建真实录制器。
    init(blocked: @escaping @Sendable () -> Bool) {
        let display = Self.currentDisplay()
        isBlocked = blocked
        shared = Shared(screen: display.screen, displayID: display.id,
                        pixelWidth: display.pixelWidth, pixelHeight: display.pixelHeight)
        sourceGate = CaptureSourceGate(MacCaptureSource())
        ownBundleID = Bundle.main.bundleIdentifier
        observesSystem = true
        retryDelays = [200_000_000, 500_000_000, 1_000_000_000, 2_000_000_000, 3_000_000_000]
    }

    /// 假出口和小屏坐标只用于纯逻辑测试。
    init(blocked: @escaping @Sendable () -> Bool, source: CaptureSource, screen: Box,
         displayID: CGDirectDisplayID = 1, ownBundleID: String? = nil,
         retryDelays: [UInt64] = [200_000_000, 500_000_000, 1_000_000_000, 2_000_000_000, 3_000_000_000]) {
        isBlocked = blocked
        shared = Shared(screen: screen, displayID: displayID, pixelWidth: 0, pixelHeight: 0)
        sourceGate = CaptureSourceGate(source)
        self.ownBundleID = ownBundleID
        observesSystem = false
        self.retryDelays = retryDelays
    }

    deinit {
        let observers = lock.withLock { () -> [(NotificationCenter, NSObjectProtocol)] in
            recoveryTask?.cancel()
            recoveryTask = nil
            return shared.observers
        }
        observers.forEach { $0.0.removeObserver($0.1) }
        let gate = sourceGate
        Task { await gate.stop() }
    }

    var onFrame: (@Sendable (CVPixelBuffer?, Double) -> Void)? {
        get { lock.withLock { frameCallback } }
        set { lock.withLock { frameCallback = newValue } }
    }

    var onBroken: (@Sendable (String) -> Void)? {
        get { lock.withLock { brokenCallback } }
        set { lock.withLock { brokenCallback = newValue } }
    }

    static func now() -> Double { Double(mach_absolute_time()) / ticksPerSecond }

    static func seconds(ofDisplayTime ticks: UInt64) -> Double { Double(ticks) / ticksPerSecond }

    func start() async throws {
        guard !Task.isCancelled else { throw CancellationError() }
        let liveBlocked = isBlocked()
        let generation = lock.withLock { () -> Int? in
            guard !shared.running else { return nil }
            shared.running = true
            shared.sleeping = false
            shared.generation += 1
            shared.eventBlocked = false
            shared.privacyBlocked = liveBlocked
            shared.privacyGeneration += 1
            shared.recoveryPending = false
            shared.failedGeneration = nil
            shared.recoveryID += 1
            if observesSystem {
                let display = Self.currentDisplay()
                shared.screen = display.screen
                shared.displayID = display.id
                shared.pixelWidth = display.pixelWidth
                shared.pixelHeight = display.pixelHeight
            }
            shared.firstAllowedFrameAt = Self.now()
            return shared.generation
        }
        guard let generation else { return }
        if liveBlocked { enqueueClear(at: Self.now(), generation: generation) }
        if observesSystem { installObservers(generation: generation) }
        let configuration = configuration()
        do {
            try await sourceGate.start(configuration: configuration,
                                       isCurrent: { [weak self] in self?.isCurrent(generation) ?? false },
                                       onFrame: { [weak self] frame in self?.receive(frame, generation: generation) },
                                       onBroken: { [weak self] in self?.sourceBroke(generation: generation) })
            if Task.isCancelled {
                if isCurrent(generation) { await stop() }
                throw CancellationError()
            }
            if isCurrent(generation), isBlocked() { markPrivacyBlocked(at: Self.now()) }
        } catch {
            let oldObservers = lock.withLock { () -> [(NotificationCenter, NSObjectProtocol)]? in
                if shared.generation == generation {
                    shared.running = false
                    shared.recoveryPending = false
                    recoveryTask?.cancel()
                    recoveryTask = nil
                    let old = shared.observers
                    shared.observers.removeAll()
                    return old
                }
                return nil
            }
            oldObservers?.forEach { $0.0.removeObserver($0.1) }
            throw error
        }
    }

    func stop() async {
        let result = lock.withLock { () -> (Int, [(NotificationCenter, NSObjectProtocol)]) in
            shared.running = false
            shared.sleeping = false
            shared.eventBlocked = false
            shared.privacyBlocked = false
            shared.generation += 1
            shared.recoveryID += 1
            shared.recoveryPending = false
            shared.failedGeneration = nil
            recoveryTask?.cancel()
            recoveryTask = nil
            shared.archive.clear()
            let old = shared.observers
            shared.observers.removeAll()
            return (shared.generation, old)
        }
        result.1.forEach { $0.0.removeObserver($0.1) }
        clearPendingSamples()
        let owner = WeakScreenRecorder(self)
        await sourceGate.stop(isCurrent: { [owner] in owner.value?.shouldStop(generation: result.0) ?? true })
    }

    /// 前台每次变化都设帧时间下界；名单事件还会立刻擦掉缓存。
    func frontChanged(blocked: Bool) {
        let time = Self.now()
        let liveBlocked = isBlocked()
        let mustBlock = blocked || liveBlocked
        let result = lock.withLock { () -> (generation: Int, sendClear: Bool) in
            shared.firstAllowedFrameAt = max(shared.firstAllowedFrameAt, time)
            shared.eventBlocked = blocked
            let wasBlocked = shared.privacyBlocked
            shared.privacyBlocked = mustBlock
            if mustBlock {
                shared.archive.clear()
                shared.privacyGeneration += 1
                return (shared.generation, true)
            }
            // 安全应用间切换仍保留动作过程，等新帧到达再供 look 使用。
            return (shared.generation, wasBlocked)
        }
        if result.sendClear { enqueueClear(at: time, generation: result.generation) }
    }

    func settle(since start: Double) async -> StillnessTracker.Verdict {
        let began = start.isFinite ? min(start, Self.now()) : Self.now()
        var tracker = StillnessTracker(startedAt: began)
        var cursor = began
        while !Task.isCancelled {
            let time = Self.now()
            let snapshot = lock.withLock { () -> (Bool, [FrameArchive.Entry]) in
                shared.archive.age(to: time)
                return (shared.privacyBlocked || shared.eventBlocked,
                        shared.archive.changes(after: cursor, through: time))
            }
            if snapshot.0 { return .gaveUp }
            for frame in snapshot.1 {
                tracker.saw(changed: frame.changed, at: frame.time)
                cursor = max(cursor, frame.time)
            }
            let verdict = tracker.verdict(at: time)
            if verdict != .moving { return verdict }
            do {
                try await Task.sleep(nanoseconds: 20_000_000)
            } catch {
                return .gaveUp
            }
        }
        return .gaveUp
    }

    func changedOnScreen(since start: Double) async -> Bool {
        guard start.isFinite, !isCurrentlyBlocked() else { return false }
        return lock.withLock {
            shared.archive.age(to: Self.now())
            return shared.archive.changed(onOrAfter: start, threshold: 0.002)
        }
    }

    func pictures(for report: BodyReport) async -> [Shot] {
        guard !Task.isCancelled, !isCurrentlyBlocked() else { return [] }
        let snapshot = lock.withLock { () -> (screen: Box, archive: FrameArchive, privacyGeneration: Int,
                                              generation: Int, running: Bool, sleeping: Bool) in
            shared.archive.age(to: Self.now())
            return (shared.screen, shared.archive, shared.privacyGeneration, shared.generation,
                    shared.running, shared.sleeping)
        }
        guard snapshot.running, !snapshot.sleeping,
              let mosaicInput = snapshot.archive.mosaic(for: report, through: Self.now(), screen: snapshot.screen),
              let full = snapshot.archive.latestFull else { return [] }
        guard let mosaic = MosaicPainter.paint(mosaicInput.plan, frames: mosaicInput.frames, times: mosaicInput.times,
                                               path: report.path, presses: report.presses, screen: snapshot.screen),
              !Task.isCancelled,
              let process = Shot(mosaic), let result = Shot(full) else { return [] }
        guard !Task.isCancelled,
              stillAllowed(privacyGeneration: snapshot.privacyGeneration, generation: snapshot.generation) else { return [] }
        return [process, result]
    }

    func look(_ region: Box?) async -> Shot? {
        guard !Task.isCancelled, !isCurrentlyBlocked() else { return nil }
        let snapshot = lock.withLock { () -> (privacyGeneration: Int, generation: Int, running: Bool, sleeping: Bool,
                                              firstAllowedFrameAt: Double, latestTime: Double, latestFull: CGImage?,
                                              configuration: CaptureConfiguration) in
            return (shared.privacyGeneration, shared.generation, shared.running, shared.sleeping,
                    shared.firstAllowedFrameAt, shared.archive.latestTime, shared.archive.latestFull,
                    CaptureConfiguration(screen: shared.screen, displayID: shared.displayID, ownBundleID: ownBundleID))
        }
        guard snapshot.running, !snapshot.sleeping,
              stillAllowed(privacyGeneration: snapshot.privacyGeneration, generation: snapshot.generation) else { return nil }
        let image: CGImage?
        if let region {
            do {
                image = try await sourceGate.capture(region: region, configuration: snapshot.configuration)
            } catch {
                return nil
            }
        } else {
            if snapshot.latestTime >= snapshot.firstAllowedFrameAt, let current = snapshot.latestFull {
                image = current
            } else {
                do { image = try await sourceGate.capture(region: nil, configuration: snapshot.configuration) }
                catch { return nil }
            }
        }
        guard !Task.isCancelled,
              stillAllowed(privacyGeneration: snapshot.privacyGeneration, generation: snapshot.generation),
              let image, let shot = Shot(image), !Task.isCancelled,
              stillAllowed(privacyGeneration: snapshot.privacyGeneration, generation: snapshot.generation) else { return nil }
        return shot
    }

    private func configuration() -> CaptureConfiguration {
        lock.withLock { CaptureConfiguration(screen: shared.screen, displayID: shared.displayID, ownBundleID: ownBundleID) }
    }

    private func isCurrentlyBlocked() -> Bool {
        let live = isBlocked()
        if live { markPrivacyBlocked(at: Self.now()) }
        else {
            lock.withLock {
                if !shared.eventBlocked { shared.privacyBlocked = false }
            }
        }
        return lock.withLock { shared.privacyBlocked || shared.eventBlocked }
    }

    private func markPrivacyBlocked(at time: Double) {
        let result = lock.withLock { () -> (Int, Bool) in
            let first = !shared.privacyBlocked
            shared.privacyBlocked = true
            shared.archive.clear()
            shared.privacyGeneration += 1
            shared.firstAllowedFrameAt = max(shared.firstAllowedFrameAt, time)
            return (shared.generation, first)
        }
        if result.1 { enqueueClear(at: time, generation: result.0) }
    }

    private func stillAllowed(privacyGeneration: Int, generation: Int) -> Bool {
        let live = isBlocked()
        if live { markPrivacyBlocked(at: Self.now()) }
        return lock.withLock {
            shared.running && shared.generation == generation && !shared.privacyBlocked && !shared.eventBlocked
                && shared.privacyGeneration == privacyGeneration
        }
    }

    private func receive(_ frame: CapturedFrame, generation: Int) {
        guard frame.time.isFinite, canAccept(frame.time, generation: generation) else { return }
        guard let copy = Self.copy(pixelBuffer: frame.pixelBuffer) else {
            sourceBroke(generation: generation)
            return
        }
        let owned = CapturedFrame(pixelBuffer: copy, time: frame.time, dirtyRects: frame.dirtyRects)
        enqueueDelivery(DeliveredFrame(buffer: copy, time: frame.time, generation: generation, isClear: false))
        enqueueProcessing(ProcessItem(frame: owned, generation: generation))
    }

    private func canAccept(_ time: Double, generation: Int) -> Bool {
        let live = isBlocked()
        if live { markPrivacyBlocked(at: Self.now()) }
        return lock.withLock {
            if !live && !shared.eventBlocked { shared.privacyBlocked = false }
            return shared.running && !shared.sleeping && !shared.privacyBlocked && !shared.eventBlocked
                && shared.generation == generation && time >= shared.firstAllowedFrameAt
        }
    }

    private func enqueueProcessing(_ item: ProcessItem) {
        let begin = processLock.withLock { () -> Bool in
            pendingFrame = item
            guard !processing else { return false }
            processing = true
            return true
        }
        if begin { processingQueue.async { [weak self] in self?.drainProcessing() } }
    }

    private func drainProcessing() {
        while true {
            guard let item = processLock.withLock({ () -> ProcessItem? in
                guard let pendingFrame else {
                    processing = false
                    return nil
                }
                self.pendingFrame = nil
                return pendingFrame
            }) else { return }
            guard canAccept(item.frame.time, generation: item.generation) else { continue }
            let pixelBuffer = item.frame.pixelBuffer
            guard let full = imageContext.createCGImage(CIImage(cvPixelBuffer: pixelBuffer),
                                                        from: CGRect(x: 0, y: 0,
                                                                     width: CGFloat(CVPixelBufferGetWidth(pixelBuffer)),
                                                                     height: CGFloat(CVPixelBufferGetHeight(pixelBuffer))))
                    ?? Self.imageFromBGRA(pixelBuffer),
                  let half = FrameImage.half(full), canAccept(item.frame.time, generation: item.generation) else { continue }
            let pixelWidth = CVPixelBufferGetWidth(pixelBuffer), pixelHeight = CVPixelBufferGetHeight(pixelBuffer)
            let bounds = CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)
            let area = item.frame.dirtyRects.reduce(0.0) { sum, rect in
                sum + max(0, rect.intersection(bounds).width) * max(0, rect.intersection(bounds).height)
            }
            let changed = lock.withLock { shared.archive.latestTime.isFinite }
                ? (area > 0 && bounds.width * bounds.height > 0 ? min(1, area / (bounds.width * bounds.height)) : 0)
                : 1
            lock.withLock {
                guard shared.running && shared.generation == item.generation && !shared.privacyBlocked
                    && !shared.eventBlocked && item.frame.time >= shared.firstAllowedFrameAt else { return }
                shared.archive.append(full: full, half: half, at: item.frame.time, changed: changed)
            }
        }
    }

    private func enqueueDelivery(_ item: DeliveredFrame) {
        let begin = deliveryLock.withLock { () -> Bool in
            pendingDelivery = item
            guard !delivering else { return false }
            delivering = true
            return true
        }
        if begin { deliveryQueue.async { [weak self] in self?.drainDeliveries() } }
    }

    private func enqueueClear(at time: Double, generation: Int) {
        let begin = deliveryLock.withLock { () -> Bool in
            pendingClearItem = DeliveredFrame(buffer: nil, time: time, generation: generation, isClear: true)
            guard !delivering else { return false }
            delivering = true
            return true
        }
        if begin { deliveryQueue.async { [weak self] in self?.drainDeliveries() } }
    }

    private func drainDeliveries() {
        while true {
            guard let item = deliveryLock.withLock({ () -> DeliveredFrame? in
                if let clear = pendingClearItem {
                    pendingClearItem = nil
                    return clear
                }
                guard let pendingDelivery else {
                    delivering = false
                    return nil
                }
                self.pendingDelivery = nil
                return pendingDelivery
            }) else { return }
            if item.isClear {
                let callback = lock.withLock {
                    let sameGeneration = shared.generation == item.generation
                    let stillBlocked = shared.running && (shared.eventBlocked || shared.privacyBlocked)
                    return (sameGeneration || stillBlocked) ? frameCallback : nil
                }
                callback?(nil, item.time)
            } else if canAccept(item.time, generation: item.generation) {
                let callback = lock.withLock { frameCallback }
                callback?(item.buffer, item.time)
            }
        }
    }

    private func clearPendingSamples() {
        processLock.withLock { pendingFrame = nil }
        deliveryLock.withLock {
            pendingDelivery = nil
            pendingClearItem = nil
        }
    }

    private func sourceBroke(generation: Int) {
        let recovery = lock.withLock { () -> Int? in
            guard shared.running, !shared.sleeping, shared.generation == generation else { return nil }
            if shared.recoveryPending {
                shared.failedGeneration = generation
                return nil
            }
            shared.recoveryPending = true
            shared.failedGeneration = nil
            shared.recoveryID += 1
            shared.archive.clearLatestFull()
            return shared.recoveryID
        }
        guard let recovery else { return }
        let owner = WeakScreenRecorder(self)
        let task = Task { await Self.recover(owner: owner, id: recovery) }
        lock.withLock {
            if shared.recoveryPending && shared.recoveryID == recovery { recoveryTask = task }
            else { task.cancel() }
        }
    }

    private static func recover(owner: WeakScreenRecorder, id: Int) async {
        for delay in owner.value?.retryDelays ?? [] {
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            var recorder: ScreenRecorder? = owner.value
            guard let attempt = recorder?.prepareRecovery(id: id), let gate = recorder?.sourceGate else { return }
            recorder = nil
            let isCurrent: @Sendable () -> Bool = { [owner] in owner.value?.isCurrent(attempt.generation) ?? false }
            do {
                try await gate.restart(configuration: attempt.configuration, isCurrent: isCurrent,
                                       onFrame: { [owner] frame in owner.value?.receive(frame, generation: attempt.generation) },
                                       onBroken: { [owner] in owner.value?.sourceBroke(generation: attempt.generation) })
                guard let recorder = owner.value else { return }
                if recorder.finishRecovery(id: id, generation: attempt.generation) { return }
                if !recorder.isRecoveryCurrent(id: id) { return }
            } catch {
                guard let recorder = owner.value, recorder.isRecoveryCurrent(id: id) else { return }
            }
        }
        guard let failed = owner.value?.finishFailedRecovery(id: id) else { return }
        failed.observers.forEach { $0.0.removeObserver($0.1) }
        await failed.gate.stop(isCurrent: { [owner] in owner.value?.shouldStop(generation: failed.generation) ?? true })
        owner.value?.deliverBroken("屏幕录制多次重试失败，已停止。", generation: failed.generation)
    }

    private func prepareRecovery(id: Int) -> (generation: Int, configuration: CaptureConfiguration)? {
        lock.withLock {
            guard shared.running, !shared.sleeping, shared.recoveryPending, shared.recoveryID == id else { return nil }
            shared.generation += 1
            shared.failedGeneration = nil
            shared.firstAllowedFrameAt = Self.now()
            return (shared.generation,
                    CaptureConfiguration(screen: shared.screen, displayID: shared.displayID, ownBundleID: ownBundleID))
        }
    }

    private func finishRecovery(id: Int, generation: Int) -> Bool {
        lock.withLock {
            guard shared.recoveryPending, shared.recoveryID == id, shared.generation == generation else { return false }
            if shared.failedGeneration == generation {
                shared.failedGeneration = nil
                return false
            }
            shared.recoveryPending = false
            recoveryTask = nil
            return true
        }
    }

    private func isRecoveryCurrent(id: Int) -> Bool {
        lock.withLock { shared.running && shared.recoveryPending && shared.recoveryID == id }
    }

    private func finishFailedRecovery(id: Int) -> (gate: CaptureSourceGate, generation: Int,
                                                    observers: [(NotificationCenter, NSObjectProtocol)])? {
        lock.withLock {
            guard shared.running, shared.recoveryPending, shared.recoveryID == id else { return nil }
            shared.running = false
            shared.generation += 1
            shared.recoveryPending = false
            shared.failedGeneration = nil
            shared.archive.clear()
            recoveryTask = nil
            let old = shared.observers
            shared.observers.removeAll()
            return (sourceGate, shared.generation, old)
        }
    }

    private func shouldStop(generation: Int) -> Bool {
        lock.withLock { shared.generation == generation && (!shared.running || shared.sleeping) }
    }

    private func deliverBroken(_ message: String, generation: Int) {
        deliveryQueue.async { [weak self] in
            guard let self else { return }
            let callback = self.lock.withLock {
                self.shared.generation == generation && !self.shared.running ? self.brokenCallback : nil
            }
            callback?(message)
        }
    }

    private func reopen(generation: Int, configuration: CaptureConfiguration) {
        let owner = WeakScreenRecorder(self)
        let gate = sourceGate
        let current: @Sendable () -> Bool = { [owner] in owner.value?.isCurrent(generation) ?? false }
        Task {
            do {
                try await gate.restart(configuration: configuration, isCurrent: current,
                                       onFrame: { [owner] frame in owner.value?.receive(frame, generation: generation) },
                                       onBroken: { [owner] in owner.value?.sourceBroke(generation: generation) })
            } catch {
                owner.value?.sourceBroke(generation: generation)
            }
        }
    }

    private func screenChanged() {
        guard observesSystem else { return }
        let display = Self.currentDisplay()
        let result = lock.withLock { () -> (Int, CaptureConfiguration)? in
            guard shared.running, !shared.sleeping else { return nil }
            guard display.screen != shared.screen || display.id != shared.displayID
                    || display.pixelWidth != shared.pixelWidth || display.pixelHeight != shared.pixelHeight else { return nil }
            shared.screen = display.screen
            shared.displayID = display.id
            shared.pixelWidth = display.pixelWidth
            shared.pixelHeight = display.pixelHeight
            shared.archive.clear()
            shared.firstAllowedFrameAt = Self.now()
            shared.generation += 1
            shared.recoveryPending = false
            shared.failedGeneration = nil
            shared.recoveryID += 1
            recoveryTask?.cancel()
            recoveryTask = nil
            return (shared.generation, CaptureConfiguration(screen: display.screen, displayID: display.id,
                                                              ownBundleID: ownBundleID))
        }
        guard let (generation, configuration) = result else { return }
        reopen(generation: generation, configuration: configuration)
    }

    private func willSleep() {
        let stopGeneration = lock.withLock { () -> Int? in
            guard shared.running, !shared.sleeping else { return nil }
            shared.sleeping = true
            shared.generation += 1
            shared.recoveryPending = false
            shared.failedGeneration = nil
            shared.recoveryID += 1
            recoveryTask?.cancel()
            recoveryTask = nil
            shared.archive.clear()
            return shared.generation
        }
        guard let stopGeneration else { return }
        clearPendingSamples()
        let owner = WeakScreenRecorder(self)
        Task { [sourceGate] in
            await sourceGate.stop(isCurrent: { [owner] in owner.value?.shouldStop(generation: stopGeneration) ?? true })
        }
    }

    private func didWake() {
        guard observesSystem else { return }
        let display = Self.currentDisplay()
        let result = lock.withLock { () -> (Int, CaptureConfiguration)? in
            guard shared.running, shared.sleeping else { return nil }
            shared.sleeping = false
            shared.screen = display.screen
            shared.displayID = display.id
            shared.pixelWidth = display.pixelWidth
            shared.pixelHeight = display.pixelHeight
            shared.firstAllowedFrameAt = Self.now()
            shared.generation += 1
            return (shared.generation, CaptureConfiguration(screen: shared.screen, displayID: display.id,
                                                              ownBundleID: ownBundleID))
        }
        guard let (generation, configuration) = result else { return }
        reopen(generation: generation, configuration: configuration)
    }

    private func installObservers(generation: Int) {
        guard observesSystem else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let appCenter = NotificationCenter.default
            let workspaceCenter = NSWorkspace.shared.notificationCenter
            let observers: [(NotificationCenter, NSObjectProtocol)] = [
                (appCenter, appCenter.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                  object: nil, queue: .main) { [weak self] _ in self?.screenChanged() }),
                (workspaceCenter, workspaceCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification,
                                                              object: nil, queue: .main) { [weak self] _ in self?.willSleep() }),
                (workspaceCenter, workspaceCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification,
                                                              object: nil, queue: .main) { [weak self] _ in self?.didWake() })
            ]
            let remove = self.lock.withLock { () -> Bool in
                guard self.shared.running && self.shared.generation == generation else { return true }
                self.shared.observers += observers
                return false
            }
            if remove { observers.forEach { $0.0.removeObserver($0.1) } }
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        lock.withLock { shared.running && !shared.sleeping && shared.generation == generation }
    }

    private static func currentDisplay() -> (screen: Box, id: CGDirectDisplayID, pixelWidth: Int, pixelHeight: Int) {
        let id = CGMainDisplayID()
        let mode = CGDisplayCopyDisplayMode(id)
        return (ScreenSpace.main, id, mode?.pixelWidth ?? 0, mode?.pixelHeight ?? 0)
    }

    private static func copy(pixelBuffer: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        var destination: CVPixelBuffer?
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                  nil, &destination) == kCVReturnSuccess,
              let destination else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        guard let src = CVPixelBufferGetBaseAddress(pixelBuffer), let dst = CVPixelBufferGetBaseAddress(destination) else { return nil }
        let sourceStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let destinationStride = CVPixelBufferGetBytesPerRow(destination)
        let rowBytes = min(sourceStride, destinationStride)
        for row in 0..<height {
            memcpy(dst.advanced(by: row * destinationStride), src.advanced(by: row * sourceStride), rowBytes)
        }
        CVBufferPropagateAttachments(pixelBuffer, destination)
        return destination
    }

    private static func imageFromBGRA(_ pixelBuffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer), height = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = Data(bytes: base, count: stride * height)
        CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
        guard let provider = CGDataProvider(data: bytes as CFData) else { return nil }
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue
                                | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                       space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info, provider: provider,
                       decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

private final class WeakScreenRecorder: @unchecked Sendable {
    weak var value: ScreenRecorder?
    init(_ value: ScreenRecorder) { self.value = value }
}
