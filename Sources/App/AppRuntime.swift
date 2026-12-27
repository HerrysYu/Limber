import AppKit
import Combine
import Foundation
import LimberBody
import LimberCore
import LimberOperator
import LimberPerception
import LimberShell
import LimberVoice

/// 正常会话的装配和应用级生命周期。
@MainActor
final class AppRuntime {
    let model: AppModel

    private let store: AppStore
    private let float: FloatPanel
    private let ghost: GhostWindow
    private let permissions = PermissionRequests()
    private let blockedApps = BlockedAppSnapshot()
    private let selfBundleID = Bundle.main.bundleIdentifier ?? ""
    private var crew: Crew?
    private var interfaceHost: InterfaceHost?
    private var body: BodyDriver?
    private var bodyGeneration: UInt64 = 0
    private var lastDay = Meter.today()
    private var preferencesObserver: AnyCancellable?
    private var dayTimer: Timer?
    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var loadTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?
    private var isClosing = false
    private var loudness = 0.0

    init() {
        store = AppStore()
        model = AppModel()
        float = FloatPanel()
        ghost = GhostWindow()
        float.view.loudness = { [weak self] in self?.loudness ?? 0 }
        ghost.ask = { [weak self] time in
            guard let self else { return (.away, false, .zero) }
            guard let body = self.body else { return (.away, false, self.float.perch) }
            let frame = self.model.preferences.showsGhost ? body.ghost(at: time) : .away
            return (frame, body.isYielded, self.float.perch)
        }
    }

    func launch() {
        guard loadTask == nil, !isClosing else { return }
        installSystemObservers()
        let store = self.store
        loadTask = Task { @MainActor [weak self] in
            let saved = await Task.detached(priority: .utility) {
                (store.loadPreferences(), store.loadMeter(), KeyStore.hasKey)
            }.value
            guard let self, !self.isClosing else { return }
            self.model.preferences = saved.0
            self.model.today = saved.1
            self.model.hasKey = saved.2
            self.model.permissions = self.permissions.snapshot()
            self.lastDay = Meter.today()
            self.blockedApps.replace(with: saved.0.blockedApps.map(\.bundleID))
            self.observePreferences()
            self.installKeyServices()
            self.installCrew()
            self.interfaceHost = InterfaceHost(model: self.model, float: self.float, ghost: self.ghost, body: nil)
            self.interfaceHost?.setBody(self.body)
            self.interfaceHost?.showInitialOnboardingIfNeeded()
            self.scheduleDayRefresh()
        }
    }

    /// 退出期间只运行一份关闭流程，外层可用自己的三秒回复时限。
    func close() async {
        if let closeTask {
            await closeTask.value
            return
        }
        isClosing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.finishClosing()
        }
        closeTask = task
        await task.value
    }

    /// AppKit 已决定退出时的同步清理兜底。
    func willTerminate() {
        isClosing = true
        stopObserving()
        interfaceHost?.cancelMenuInstruction()
        interfaceHost?.invalidate()
        interfaceHost = nil
        body?.stop()
        body = nil
        setLoudness(0)
        ghost.clear()
    }

    private func observePreferences() {
        preferencesObserver = model.$preferences.dropFirst().sink { [weak self] preferences in
            MainActor.assumeIsolated { self?.preferencesChanged(preferences) }
        }
    }

    private func preferencesChanged(_ preferences: Preferences) {
        blockedApps.replace(with: preferences.blockedApps.map(\.bundleID))
    }

    private func installKeyServices() {
        model.testKey = { key in await KeyStore.check(key) == nil }
        model.saveKey = { key in
            await Task.detached(priority: .userInitiated) {
                do { try KeyStore.save(key); return true }
                catch { return false }
            }.value
        }
        model.openLog = { [weak self] in self?.openLogs() }
    }

    private func openLogs() {
        let url = store.logs
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = await MainActor.run { NSWorkspace.shared.open(url) }
        }
    }

    private func installCrew() {
        let permissions = self.permissions
        crew = Crew(
            model: model,
            store: store,
            devices: { [weak self] in self?.makeDevices() },
            hasKey: { await Task.detached(priority: .utility) { KeyStore.hasKey }.value },
            permissions: { permissions.snapshot() },
            display: { [weak self] hands in self?.display(hands) },
            loudness: { [weak self] level in self?.setLoudness(level) }
        )
    }

    /// 每次开会话都新造一套设备，配置只从主线程读取。
    private func makeDevices() -> CrewDevices? {
        guard !isClosing,
              let hands = BodyDriver.onThisMac(tuning: model.preferences.motion) else { return nil }
        hands.sense.patience = model.preferences.patience
        let ownBundleID = self.selfBundleID
        let blockedSnapshot = self.blockedApps
        let eyes = EyesOnMac(isBlocked: { bundleID in
            bundleID.isEmpty || bundleID == ownBundleID || blockedSnapshot.contains(bundleID)
        })
        return CrewDevices(
            hands: hands,
            eyes: eyes,
            backstage: ScriptRunner(),
            line: LiveLine(readKey: { try KeyStore.read() })
        )
    }

    /// Crew 在手启动前回报当前身体；代际号挡住旧设备迟到的回调。
    private func display(_ hands: CrewHands?) {
        bodyGeneration &+= 1
        guard !isClosing, let hands, let nextBody = hands as? BodyDriver else {
            body = nil
            setLoudness(0)
            float.onMove = { _ in }
            interfaceHost?.setBody(nil)
            ghost.clear()
            return
        }
        body = nextBody
        let generation = bodyGeneration
        nextBody.onAwake = { [weak self, weak nextBody] awake in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let nextBody, self.body === nextBody,
                          self.bodyGeneration == generation, !self.isClosing else { return }
                    self.interfaceHost?.bodyDidWake(awake)
                }
            }
        }
        float.onMove = { [weak nextBody] point in nextBody?.set(perch: point) }
        nextBody.set(screen: MainScreen.box)
        nextBody.set(perch: float.perch)
        interfaceHost?.setBody(nextBody)
    }

    private func setLoudness(_ level: Double) {
        loudness = level.isFinite ? min(max(level, 0), 1) : 0
    }

    private func installSystemObservers() {
        let center = NotificationCenter.default
        appObservers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenParametersChanged() }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishForSystemEvent() }
            })
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidBecomeActiveNotification] {
            workspaceObservers.append(workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshDayIfNeeded() }
            })
        }
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishForSystemEvent() }
        })
    }

    private func screenParametersChanged() {
        body?.set(screen: MainScreen.box)
        body?.set(perch: float.perch)
    }

    private func finishForSystemEvent() {
        guard !isClosing else { return }
        interfaceHost?.cancelMenuInstruction()
        crew?.finish()
    }

    private func scheduleDayRefresh() {
        dayTimer?.invalidate()
        dayTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshDayIfNeeded() }
        }
    }

    private func refreshDayIfNeeded() {
        let day = Meter.today()
        guard day != lastDay else { return }
        lastDay = day
        crew?.refreshDay()
    }

    private func stopObserving() {
        dayTimer?.invalidate()
        dayTimer = nil
        preferencesObserver = nil
        loadTask?.cancel()
        loadTask = nil
        for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        appObservers.removeAll()
        workspaceObservers.removeAll()
        distributedObservers.removeAll()
    }

    private func finishClosing() async {
        stopObserving()
        interfaceHost?.cancelMenuInstruction()
        if let crew {
            await crew.close()
        } else {
            await store.flush()
        }
        crew = nil
        display(nil)
        setLoudness(0)
        interfaceHost?.invalidate()
        interfaceHost = nil
    }
}

/// `EyesOnMac` 可从屏幕线程读取，不让它跨线程访问 AppModel。
private final class BlockedAppSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var bundleIDs = Set<String>()

    func replace(with ids: [String]) {
        lock.withLock { bundleIDs = Set(ids.filter { !$0.isEmpty }) }
    }

    func contains(_ bundleID: String) -> Bool {
        lock.withLock { bundleIDs.contains(bundleID) }
    }
}
