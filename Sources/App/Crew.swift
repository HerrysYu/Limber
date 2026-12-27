import Foundation
import LimberCore
import LimberOperator
import LimberVoice

/// 一条桌面会话的生命周期和事件入口。
@MainActor
final class Crew {
    private let model: AppModel
    private let store: AppStore
    private let makeDevices: @MainActor () -> CrewDevices?
    private let hasKey: @Sendable () async -> Bool
    private let readPermissions: @MainActor () -> Set<AppPermission>
    private let display: @MainActor (CrewHands?) -> Void
    private let loudness: @MainActor (Double) -> Void
    private let ledger: CrewLedger

    private var preferences: Preferences
    private var generation: UInt64 = 0
    private var current: CrewSession?
    private var startTask: Task<Void, Never>?
    private var lastCloseTask: Task<Void, Never>?
    private var pendingEvents: [CrewEvent] = []
    private var recoverableNotice: String?
    private var isClosed = false

    init(model: AppModel, store: AppStore,
         devices: @escaping @MainActor () -> CrewDevices?,
         hasKey: @escaping @Sendable () async -> Bool,
         permissions: @escaping @MainActor () -> Set<AppPermission>,
         display: @escaping @MainActor (CrewHands?) -> Void,
         loudness: @escaping @MainActor (Double) -> Void) {
        self.model = model
        self.store = store
        makeDevices = devices
        self.hasKey = hasKey
        readPermissions = permissions
        self.display = display
        self.loudness = loudness
        preferences = model.preferences
        ledger = CrewLedger(store: store, preferences: model.preferences)

        store.save(model.preferences)
        model.start = { [weak self] in self?.requestStart() }
        model.finish = { [weak self] in self?.finish() }
        model.stop = { [weak self] in self?.stop() }
        model.resume = { [weak self] in self?.resume() }
        model.instruct = { [weak self] in self?.instruct($0) }
        model.answer = { [weak self] id, yes in self?.answer(id, yes: yes) }
        model.preferencesChanged = { [weak self] in self?.preferencesChanged($0) }
        refreshDay()
    }

    /// 退出专用：先停本机工作，再等会话收尾，之后永不重开。
    func close() async {
        guard !isClosed else {
            await lastCloseTask?.value
            return
        }
        isClosed = true
        generation &+= 1
        startTask?.cancel()
        startTask = nil
        pendingEvents.removeAll()
        model.isRunning = false
        model.isConnected = false
        stopCurrent(with: Status(.done, "已收工"), reason: "应用退出")
        await lastCloseTask?.value
        await store.flush()
    }

    /// 普通收工和锁屏后仍能再次开启。
    func finish() {
        guard !isClosed else { return }
        generation &+= 1
        startTask?.cancel()
        startTask = nil
        pendingEvents.removeAll()
        model.isRunning = false
        model.isConnected = false
        stopCurrent(with: Status(.done, "收工了"), reason: "用户收工")
    }

    /// 换日清零；每次收费用量时也会先滚到当天。
    func refreshDay() {
        let snapshot = ledger.rollToToday()
        model.today = snapshot.meter
        if snapshot.atLimit { reachLimit() }
    }

    private func requestStart() {
        guard !isClosed else { return }
        if model.isRunning { return }
        generation &+= 1
        let requested = generation
        model.isRunning = true
        model.isConnected = false
        model.status = Status(.thinking, "正在准备会话")
        let previousClose = lastCloseTask
        startTask?.cancel()
        startTask = Task { @MainActor [weak self] in
            await previousClose?.value
            guard let self, self.isCurrentRequest(requested) else { return }
            await self.openSession(requested)
        }
    }

    private func isCurrentRequest(_ id: UInt64) -> Bool {
        !Task.isCancelled && !isClosed && generation == id && model.isRunning
    }

    private func openSession(_ id: UInt64) async {
        guard isCurrentRequest(id) else { return }
        guard model.preferences.hasFinishedOnboarding else {
            setRecoverableNotice("先完成第一次设置。")
            model.openOnboarding()
            failStart("先完成第一次设置。")
            return
        }

        let keyExists = await hasKey()
        guard isCurrentRequest(id) else { return }
        model.hasKey = keyExists
        guard keyExists else {
            setRecoverableNotice("先在设置里填入 API key。")
            model.openSettings()
            failStart("没有 API key")
            return
        }

        let granted = readPermissions()
        model.permissions = granted
        let needed: [(AppPermission, String)] = [
            (.control, "辅助功能"), (.screen, "屏幕录制"), (.microphone, "麦克风")
        ]
        let missing = needed.filter { !granted.contains($0.0) }
        guard missing.isEmpty else {
            let names = missing.map(\.1).joined(separator: "、")
            setRecoverableNotice("请在系统设置里开启：\(names)。")
            model.openOnboarding()
            failStart("还缺\(names)权限")
            return
        }

        let meter = ledger.rollToToday()
        model.today = meter.meter
        guard !meter.atLimit else {
            reachLimit()
            return
        }
        guard isCurrentRequest(id) else { return }

        guard let devices = makeDevices() else {
            setRecoverableNotice("建不起键盘、鼠标和屏幕服务。")
            failStart("建不起键盘、鼠标和屏幕服务。")
            return
        }

        let gate = CrewCallbackGate()
        let events = CrewEventQueue()
        let stage = CrewStage(model: model, accepts: { gate.isOpen })
        let wire = CrewWire(line: devices.line, store: store)
        let conductor = Conductor(hands: devices.hands, eyes: devices.eyes, backstage: devices.backstage,
                                  wire: wire, stage: stage, log: store.log, preferences: model.preferences)
        let session = CrewSession(id: id, devices: devices, gate: gate, events: events,
                                  wire: wire, conductor: conductor)
        for event in pendingEvents { events.append(event) }
        pendingEvents.removeAll()
        current = session
        store.log.write(.sessionOpen, "开始桌面会话")
        installCallbacks(for: session)
        devices.hands.set(tuning: model.preferences.motion, patience: model.preferences.patience)
        devices.line.sensitivity = model.preferences.bargeInSensitivity
        devices.line.isMuted = false
        display(devices.hands)

        guard devices.hands.start() else {
            setRecoverableNotice("先在系统设置里给我辅助功能权限。")
            model.openOnboarding()
            failSession(session, "先在系统设置里给我辅助功能权限。", line: "辅助功能权限还没生效")
            return
        }

        do {
            try await devices.eyes.start()
        } catch {
            guard isCurrent(session) else { return }
            let message = error.localizedDescription
            setRecoverableNotice(message)
            model.openOnboarding()
            failSession(session, message, line: message)
            return
        }
        guard isCurrent(session) else { return }

        do {
            try await devices.line.open(SessionConfig.session(model.preferences))
        } catch {
            guard isCurrent(session) else { return }
            let message = error.localizedDescription
            if message.contains("API key") {
                setRecoverableNotice("请检查设置里的 API key。")
                model.openSettings()
            } else {
                setRecoverableNotice(message)
            }
            failSession(session, message, line: message)
            return
        }
        guard isCurrent(session) else { return }

        let ledger = self.ledger
        await conductor.activate { [weak self] usage in
            ledger.add(usage)
            Task { @MainActor [weak self] in self?.accountingChanged() }
        }
        guard isCurrent(session) else { return }
        store.log.write(.sessionReady, "桌面会话已就绪")
        clearRecoverableNotice()

        model.note = TaskNote()
        events.activate { [weak self] event in
            await self?.receive(event, from: id)
        }
    }

    private func installCallbacks(for session: CrewSession) {
        let devices = session.devices
        let events = session.events
        let gate = session.gate

        devices.hands.onYield = { [weak events, weak gate] yielded in
            guard gate?.isOpen == true else { return }
            events?.append(.yielded(yielded))
        }
        devices.hands.onHalt = { [weak events, weak gate] in
            guard gate?.isOpen == true else { return }
            events?.halt("用户连按两次 Esc")
        }

        devices.eyes.onFrame = { [line = devices.line, weak gate] frame, time in
            guard gate?.isOpen == true else { return }
            line.show(frame, at: time)
        }
        devices.eyes.onBroken = { [weak events, weak gate] reason in
            guard gate?.isOpen == true else { return }
            events?.append(.broken(reason))
        }

        devices.line.onMessage = { [weak events, weak gate] message in
            guard gate?.isOpen == true else { return }
            events?.append(.message(message))
        }
        devices.line.onState = { [weak events, weak gate] state in
            guard gate?.isOpen == true else { return }
            events?.append(.state(state))
        }
        devices.line.onSpeech = { [weak events, weak gate, hands = devices.hands, backstage = devices.backstage] talking in
            guard gate?.isOpen == true else { return }
            if talking {
                hands.pause()
                backstage.pause()
            }
            events?.append(.speech(talking))
        }
        devices.line.onLoudness = { [weak events, weak gate] level in
            guard gate?.isOpen == true else { return }
            events?.append(.loudness(level))
        }
        let ledger = self.ledger
        devices.line.onSeconds = { [weak self, ledger] added, withVideo in
            ledger.add(seconds: added, withVideo: withVideo)
            Task { @MainActor [weak self] in self?.accountingChanged() }
        }
        devices.line.onNotice = { [weak events, weak gate] text in
            guard gate?.isOpen == true else { return }
            events?.append(.notice(text))
        }
    }

    private func receive(_ event: CrewEvent, from id: UInt64) async {
        guard let session = current, session.id == id, session.gate.isOpen else { return }
        switch event {
        case .message(let message):
            await session.conductor.receive(message)
            guard isCurrent(session) else { return }
        case .state(let state):
            let wasLost = session.lastState == .lost
            session.lastState = state
            switch state {
            case .off:
                model.isConnected = false
                failSession(session, "语音会话已结束", line: "语音会话意外结束")
            case .connecting:
                model.isConnected = false
            case .live:
                model.isConnected = true
                if wasLost {
                    store.log.write(.reconnect, "语音连接已恢复")
                    await session.conductor.connectionRestored()
                    guard isCurrent(session) else { return }
                }
            case .lost:
                model.isConnected = false
                store.log.write(.socketDown, "语音连接断开，正在重连")
                await session.conductor.connectionLost()
                guard isCurrent(session) else { return }
            case .failed(let text):
                model.isConnected = false
                failSession(session, "语音连接失败", line: text)
            }
        case .speech(let talking):
            if talking { await session.conductor.speechStarted() }
            else { await session.conductor.speechEnded() }
            guard isCurrent(session) else { return }
        case .loudness(let level):
            loudness(level)
        case .notice(let text):
            let notice = text.contains("备用声音") ? "服务端改用了备用声音 marin。" : text
            model.notice = notice
        case .yielded(let yes):
            await session.conductor.handsYielded(yes)
            guard isCurrent(session) else { return }
        case .halt(let reason):
            await session.conductor.halt(because: reason)
            guard isCurrent(session) else { return }
        case .carryOn:
            await session.conductor.carryOn()
            guard isCurrent(session) else { return }
        case .typed(let text):
            await session.conductor.typed(text)
            guard isCurrent(session) else { return }
        case .answer(let questionID, let yes):
            await session.conductor.answer(questionID: questionID, yes: yes)
            guard isCurrent(session) else { return }
        case .preferences(let preferences, let updateBackend):
            await session.conductor.apply(preferences)
            guard isCurrent(session) else { return }
            if updateBackend {
                session.wire.send(LiveCommand.updateBackend([
                    .init("model", .string(preferences.model.rawValue)),
                    .init("reasoning", ["effort": .string(preferences.effort.rawValue)]),
                    .init("service_tier", preferences.usesPriority ? "priority" : "default")
                ]))
            }
        case .broken(let reason):
            failSession(session, "屏幕服务中断", line: reason)
        }
    }

    private func stop() {
        if let session = current {
            session.events.halt("用户按了停止")
        } else if model.isRunning {
            pendingEvents.removeAll { event in
                if case .typed = event { return true }
                return false
            }
            pendingEvents.append(.halt("用户按了停止"))
        }
    }

    private func resume() {
        guard let session = current else {
            if model.isRunning { pendingEvents.append(.carryOn) }
            else { requestStart() }
            return
        }
        session.events.append(.carryOn)
    }

    private func instruct(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let current {
            current.events.append(.typed(text))
            return
        }
        pendingEvents.append(.typed(text))
        if !model.isRunning { requestStart() }
    }

    private func answer(_ questionID: Int, yes: Bool) {
        current?.events.append(.answer(questionID, yes))
    }

    private func preferencesChanged(_ next: Preferences) {
        let previous = preferences
        preferences = next
        store.save(next)
        ledger.updatePreferences(next)
        if let session = current {
            session.devices.hands.set(tuning: next.motion, patience: next.patience)
            session.devices.line.sensitivity = next.bargeInSensitivity
            let updateBackend = previous.model != next.model || previous.effort != next.effort ||
                previous.usesPriority != next.usesPriority
            session.events.append(.preferences(next, updateBackend: updateBackend))
        }
        let snapshot = ledger.snapshot()
        model.today = snapshot.meter
        if snapshot.atLimit { reachLimit() }
    }

    private func accountingChanged() {
        let snapshot = ledger.snapshot()
        model.today = snapshot.meter
        if snapshot.atLimit { reachLimit() }
    }

    private func reachLimit() {
        let line = "今天的费用已到上限，语音会话已收工。可到设置里调整每日上限。"
        setRecoverableNotice(line)
        generation &+= 1
        startTask?.cancel()
        startTask = nil
        pendingEvents.removeAll()
        model.isRunning = false
        model.isConnected = false
        if current != nil { stopCurrent(with: Status(.unable, line), reason: "到达每日上限") }
        else { model.status = Status(.unable, line) }
    }

    private func failStart(_ line: String) {
        generation &+= 1
        model.isRunning = false
        model.isConnected = false
        model.status = Status(.unable, line)
        pendingEvents.removeAll()
    }

    private func failSession(_ session: CrewSession, _ notice: String, line: String) {
        guard isCurrent(session) else { return }
        setRecoverableNotice(notice)
        model.isRunning = false
        model.isConnected = false
        generation &+= 1
        pendingEvents.removeAll()
        stopCurrent(with: Status(.unable, line), reason: notice)
    }

    private func setRecoverableNotice(_ text: String) {
        recoverableNotice = text
        model.notice = text
    }

    private func clearRecoverableNotice() {
        guard let recoverableNotice else { return }
        if model.notice == recoverableNotice { model.notice = nil }
        self.recoverableNotice = nil
    }

    private func stopCurrent(with status: Status, reason: String) {
        guard let session = current else {
            model.status = status
            return
        }
        session.gate.close()
        current = nil
        store.log.write(.sessionClosed, reason)
        model.status = status
        model.isConnected = false

        // 先在本机松手、杀进程，再让网络收尾。
        session.devices.line.isMuted = true
        session.devices.eyes.onFrame = nil
        session.devices.line.show(nil, at: session.devices.eyes.now())
        session.devices.hands.pause()
        session.devices.hands.drop(.halted, before: Int.max)
        session.devices.backstage.pause()
        session.devices.backstage.shutDown()
        session.devices.backstage.drop(before: Int.max)
        session.devices.hands.stop()
        display(nil)

        session.devices.eyes.onBroken = nil
        session.devices.line.onMessage = nil
        session.devices.line.onState = nil
        session.devices.line.onSpeech = nil
        session.devices.line.onLoudness = nil
        session.devices.line.onNotice = nil

        let cleanup = Task { @MainActor in
            async let eyesStop: Void = session.devices.eyes.stop()
            await session.conductor.halt(because: reason)
            await session.devices.line.close()
            await eyesStop
            session.devices.line.onSeconds = nil
        }
        lastCloseTask = cleanup
    }

    private func isCurrent(_ session: CrewSession) -> Bool {
        current === session && session.gate.isOpen && !isClosed
    }
}

