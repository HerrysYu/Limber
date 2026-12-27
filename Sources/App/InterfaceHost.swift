import AppKit
import Combine
import LimberBody
import LimberCore
import LimberOperator

enum InterfaceHostRouting {
    static func shouldShowFloat(isRunning: Bool) -> Bool { isRunning }

    static func shouldShowFloat(isRunning: Bool, status: Status, dismissedUnable: Bool) -> Bool {
        isRunning || (status.mood == .unable && !dismissedUnable)
    }

    static func onboardingStep(isFinished: Bool, hasKey: Bool, permissions: Set<AppPermission>) -> Int? {
        guard isFinished else { return nil }
        if !AppPermission.allCases.allSatisfy({ permissions.contains($0) }) { return 1 }
        if !hasKey { return 2 }
        return nil
    }

    static func staleQuestionID(previous: Int?, next: Int?) -> Int? {
        guard let previous, previous != next else { return nil }
        return previous
    }
}

@MainActor
final class InterfaceHost {
    private let model: AppModel
    private let float: FloatPanel
    private let ghost: GhostWindow
    private var body: BodyDriver?
    private let windows: AppWindows
    private let menuBar: MenuBar
    private let controls: MacControls
    private var subscriptions: [AnyCancellable] = []
    private var latestStatus: Status
    private var currentQuestionID: Int?
    private var isRunning: Bool
    private var bodyAwake = false
    private var isInvalidated = false
    private var didDismissUnable = false
    private var transientNotice: String?
    private var noticeTimer: Timer?

    init(model: AppModel, float: FloatPanel, ghost: GhostWindow, body: BodyDriver?) {
        self.model = model
        self.float = float
        self.ghost = ghost
        self.body = body
        self.windows = AppWindows(model: model)
        self.menuBar = MenuBar(model: model)
        self.controls = MacControls(model: model)
        self.latestStatus = model.status
        self.isRunning = model.isRunning

        connect()
    }

    func showInitialOnboardingIfNeeded() {
        if !model.preferences.hasFinishedOnboarding { showOnboarding() }
    }

    func showOnboarding() {
        menuBar.close()
        let step = InterfaceHostRouting.onboardingStep(isFinished: model.preferences.hasFinishedOnboarding,
                                                       hasKey: model.hasKey, permissions: model.permissions)
        windows.showOnboarding(step: step)
    }

    func cancelMenuInstruction() {
        menuBar.cancelInstruction()
    }

    func setBody(_ body: BodyDriver?) {
        self.body = body
        bodyAwake = false
        if body == nil { ghost.clear() }
    }

    func bodyDidWake(_ awake: Bool) {
        bodyAwake = awake
        if awake {
            syncGhost(model.preferences)
        } else {
            ghost.clear()
        }
    }

    func invalidate() {
        guard !isInvalidated else { return }
        isInvalidated = true
        clearQuestion()
        controls.watchPermissions(false)
        controls.invalidate()
        menuBar.close()
        menuBar.invalidate()
        windows.closeAll()
        subscriptions.removeAll()
        noticeTimer?.invalidate()
        noticeTimer = nil
        transientNotice = nil
        float.hideTemporarily()
        float.close()
        ghost.clear()
    }

    private func connect() {
        let model = self.model
        let controls = self.controls
        windows.onOnboardingVisibilityChanged = { [weak controls] visible in
            controls?.watchPermissions(visible)
        }
        controls.install()

        model.openSettings = { [weak self] in
            guard let self else { return }
            self.menuBar.close()
            self.windows.showSettings()
        }
        model.openOnboarding = { [weak self] in self?.showOnboarding() }
        model.closeOnboarding = { [weak self] in self?.windows.closeOnboarding() }
        model.quit = { [weak self] in
            self?.clearQuestion()
            Leaving.now()
        }

        float.view.onPress = { [weak self, weak model] button in
            guard let model, let self else { return }
            switch button {
            case .stop:
                if !model.isRunning, self.latestStatus.mood == .unable {
                    self.didDismissUnable = true
                    self.updateFloatVisibility()
                } else if !model.isRunning, self.transientNotice != nil {
                    self.dismissTransientNotice()
                    self.updateFloatVisibility()
                } else {
                    model.stop()
                }
            case .carryOn: model.resume()
            case .leave: model.finish()
            }
        }

        subscriptions.append(model.$status.sink { [weak self] status in
            self?.statusChanged(status)
        })
        subscriptions.append(model.$isRunning.sink { [weak self] isRunning in
            self?.runningChanged(isRunning)
        })
        subscriptions.append(model.$question.sink { [weak self] question in
            self?.questionChanged(question)
        })
        subscriptions.append(model.$notice.sink { [weak self] notice in
            self?.noticeChanged(notice)
        })
        subscriptions.append(model.$preferences.dropFirst().sink { [weak self] preferences in
            self?.preferencesChanged(preferences)
        })

        syncGhost(model.preferences)
    }

    private func statusChanged(_ status: Status) {
        latestStatus = status
        didDismissUnable = false
        if ![.idle, .thinking].contains(status.mood) { dismissTransientNotice() }
        updateFloatVisibility()
        if status.mood == .offline || status.mood == .stopped { clearQuestion() }
    }

    private func runningChanged(_ isRunning: Bool) {
        self.isRunning = isRunning
        if !isRunning { dismissTransientNotice() }
        updateFloatVisibility(isRunning: isRunning)
        if !isRunning && latestStatus.mood != .unable { clearQuestion() }
    }

    private func questionChanged(_ question: Question?) {
        if let staleID = InterfaceHostRouting.staleQuestionID(previous: currentQuestionID, next: question?.id) {
            float.withdraw(questionID: staleID)
        }
        guard let question else {
            currentQuestionID = nil
            updateFloatVisibility()
            return
        }
        dismissTransientNotice()
        guard isRunning && model.isConnected,
              model.status.mood != .offline && model.status.mood != .stopped else {
            currentQuestionID = nil
            updateFloatVisibility()
            return
        }
        currentQuestionID = question.id
        float.ask(question) { [weak model] yes in
            model?.reply(to: question.id, yes: yes)
        }
    }

    private func clearQuestion() {
        guard let question = model.question else {
            if let currentQuestionID {
                float.withdraw(questionID: currentQuestionID)
                self.currentQuestionID = nil
            }
            return
        }
        model.withdraw(questionID: question.id)
        if currentQuestionID == question.id { currentQuestionID = nil }
        float.withdraw(questionID: question.id)
    }

    private func preferencesChanged(_ preferences: Preferences) {
        syncGhost(preferences)
    }

    private func syncGhost(_ preferences: Preferences) {
        ghost.setShowsTrail(preferences.showsTrail)
        guard preferences.showsGhost else {
            ghost.clear()
            return
        }
        guard bodyAwake else { return }
        ghost.wake()
        ghost.orderFrontRegardless()
    }

    private func noticeChanged(_ notice: String?) {
        guard let notice, notice.contains("备用声音 marin"), currentQuestionID == nil,
              [.idle, .thinking].contains(latestStatus.mood) else { return }
        transientNotice = notice
        updateFloatVisibility()
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.transientNotice = nil
                self?.updateFloatVisibility()
            }
        }
    }

    private func dismissTransientNotice() {
        noticeTimer?.invalidate()
        noticeTimer = nil
        transientNotice = nil
    }

    private func updateFloatVisibility(isRunning: Bool? = nil) {
        guard !isInvalidated else { return }
        let running = isRunning ?? self.isRunning
        if let transientNotice, currentQuestionID == nil,
           [.idle, .thinking].contains(latestStatus.mood) {
            float.showAfterTemporaryHide()
            float.show(Status(.idle, transientNotice))
            return
        }
        guard InterfaceHostRouting.shouldShowFloat(isRunning: running, status: latestStatus,
                                                   dismissedUnable: didDismissUnable) else {
            float.hideTemporarily()
            return
        }
        float.showAfterTemporaryHide()
        float.show(latestStatus)
    }
}
