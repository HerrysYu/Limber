import AppKit
import Foundation
import LimberBody
import LimberCore
import LimberOperator

/// `--grab` 的独立试验路径，不构造 Crew 或读取钥匙串。
@MainActor
final class GrabSession {
    private let store = AppStore()
    private let model = AppModel()
    private let float = FloatPanel()
    private let ghost = GhostWindow()
    private var interfaceHost: InterfaceHost?
    private var body: BodyDriver?
    private var trial: GrabTrial?
    private var loadTask: Task<Void, Never>?
    private var permissionTimer: Timer?
    private var appObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var isStopped = false

    func launch() {
        guard loadTask == nil, !isStopped else { return }
        installSystemObservers()
        let store = self.store
        loadTask = Task { @MainActor [weak self] in
            let preferences = await Task.detached(priority: .utility) { store.loadPreferences() }.value
            guard let self, !self.isStopped else { return }
            self.model.preferences = preferences
            self.configureModel()
            self.interfaceHost = InterfaceHost(model: self.model, float: self.float, ghost: self.ghost, body: nil)
            self.startTrial()
        }
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        loadTask?.cancel()
        loadTask = nil
        permissionTimer?.invalidate()
        permissionTimer = nil
        trial?.stop()
        body?.stop()
        body = nil
        ghost.clear()
        interfaceHost?.cancelMenuInstruction()
        interfaceHost?.invalidate()
        interfaceHost = nil
        for observer in appObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        appObservers.removeAll()
        workspaceObservers.removeAll()
        distributedObservers.removeAll()
    }

    func close() async {
        stop()
        await store.flush()
    }

    private func configureModel() {
        let model = self.model
        let store = self.store
        model.preferencesChanged = { [store] preferences in store.save(preferences) }
        model.start = { [weak model] in model?.notice = "试验运行时不能开始语音会话。" }
        model.stop = { [weak model] in model?.notice = "试验运行时不能开始语音会话。" }
        model.resume = { [weak model] in model?.notice = "试验运行时不能开始语音会话。" }
        model.finish = { [weak model] in model?.notice = "试验运行时不能开始语音会话。" }
        model.openLog = { [weak self] in self?.openLogs() }
    }

    private func openLogs() {
        let url = store.logs
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            _ = await MainActor.run { NSWorkspace.shared.open(url) }
        }
    }

    private func startTrial() {
        guard !isStopped else { return }
        float.view.onPress = { [weak self] button in
            guard let self else { return }
            switch button {
            case .stop, .carryOn:
                if self.permissionTimer != nil || self.trial == nil {
                    self.stop()
                    Leaving.now()
                } else {
                    self.trial?.stop()
                }
            case .leave: Leaving.now()
            }
        }
        let driver = BodyDriver.onThisMac(tuning: model.preferences.motion)
        body = driver
        if let driver { driver.sense.patience = model.preferences.patience }
        wire(driver)
        float.showAfterTemporaryHide()
        guard let driver else {
            float.show(Status(.unable, "建不起键盘和鼠标"))
            return
        }
        let trial = GrabTrial(body: driver, float: float)
        self.trial = trial
        if driver.start() {
            runTrial()
        } else {
            waitForPermission(driver)
        }
    }

    private func wire(_ driver: BodyDriver?) {
        ghost.ask = { [weak self, weak driver] time in
            guard let self else { return (.away, false, .zero) }
            guard let driver else { return (.away, false, self.float.perch) }
            let frame = self.model.preferences.showsGhost ? driver.ghost(at: time) : .away
            return (frame, driver.isYielded, self.float.perch)
        }
        guard let driver else { return }
        driver.onAwake = { [weak self] awake in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.interfaceHost?.bodyDidWake(awake) }
            }
        }
        driver.onYield = { [weak self] yielded in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.trial?.yielded(yielded) }
            }
        }
        driver.onHalt = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.trial?.stop() }
            }
        }
        float.onMove = { [weak driver] point in driver?.set(perch: point) }
        driver.set(screen: MainScreen.box)
        driver.set(perch: float.perch)
        interfaceHost?.setBody(driver)
    }

    private func runTrial() {
        guard let trial, !isStopped else { return }
        float.show(Status(.idle, "说一声就动手"))
        Task { @MainActor [weak self, weak trial] in
            guard let trial else { return }
            await trial.run()
            guard let self, !self.isStopped else { return }
            Leaving.now()
        }
    }

    /// 这个提示只用于用户明确启动的 `--grab` 试验。
    private func waitForPermission(_ driver: BodyDriver) {
        float.show(Status(.unable, "先在系统设置里给我“辅助功能”"))
        Permissions.askForControl()
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak driver] timer in
            MainActor.assumeIsolated {
                guard let self, let driver, !self.isStopped else { timer.invalidate(); return }
                guard Permissions.canControl, driver.listenAgain() else { return }
                timer.invalidate()
                self.permissionTimer = nil
                self.runTrial()
            }
        }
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
                MainActor.assumeIsolated { self?.stopForSystemEvent() }
            })
        }
        distributedObservers.append(DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopForSystemEvent() }
        })
    }

    private func screenParametersChanged() {
        body?.set(screen: MainScreen.box)
        body?.set(perch: float.perch)
    }

    private func stopForSystemEvent() {
        guard !isStopped else { return }
        stop()
        Leaving.now()
    }
}
