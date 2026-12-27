import Combine
import LimberCore
import LimberOperator
import SwiftUI

enum AppPermission: CaseIterable, Hashable {
    case control, screen, microphone
}

@MainActor
final class AppModel: ObservableObject {
    @Published var status = Status(.idle, "说一声就动手")
    @Published var note = TaskNote()
    @Published var today: Meter
    /// 断线时会话仍开着，直到用户收工。
    @Published var isRunning = false {
        didSet { if !isRunning { question = nil } }
    }
    @Published var isConnected = false {
        didSet { if oldValue && !isConnected { question = nil } }
    }
    @Published var hotkeyUnavailable = false
    @Published var permissions: Set<AppPermission> = []
    @Published var hasKey = false
    /// 默认未接线时显示服务状态；接线人赋值后自动标记可用。
    private(set) var isKeyValidationAvailable = false
    @Published var preferences: Preferences
    @Published var notice: String?
    @Published var question: Question? {
        didSet {
            if question != nil && !canAcceptQuestion { question = nil }
        }
    }

    var start: () -> Void = {}
    var stop: () -> Void = {}
    var resume: () -> Void = {}
    var finish: () -> Void = {}
    var openSettings: () -> Void = {}
    var openLog: () -> Void = {}
    var quit: () -> Void = {}
    var openOnboarding: () -> Void = {}
    var closeOnboarding: () -> Void = {}
    var instruct: (String) -> Void = { _ in }
    var requestPermission: (AppPermission) -> Void = { _ in }
    var preferencesChanged: (Preferences) -> Void = { _ in }
    var answer: (Int, Bool) -> Void = { _, _ in }
    /// 主入口可在这里接系统注册；返回实际生效的设置。
    var applyPreferences: (Preferences) -> Preferences = { $0 }
    /// 默认未接线时明确失败，不假装已经验证或保存。
    var testKey: (String) async -> Bool = { _ in false } {
        didSet { isKeyValidationAvailable = true }
    }
    var saveKey: (String) async -> Bool = { _ in false }
    var runningApps: () -> [Preferences.BlockedApp] = { [] }

    private var keyAttemptID: UInt64 = 0
    private var keySaveTail: Task<Void, Never>?

    private var canAcceptQuestion: Bool {
        isRunning && isConnected && status.mood != .offline && status.mood != .stopped
    }

    init(preferences: Preferences = Preferences()) {
        self.preferences = preferences
        var meter = Meter()
        meter.roll(to: Meter.today())
        today = meter
    }

    /// 同步改设置。没变化或系统注册回退时不重复通知。
    func change(_ update: (inout Preferences) -> Void) {
        var proposed = preferences
        update(&proposed)
        guard proposed != preferences else { return }
        let applied = applyPreferences(proposed)
        guard applied != preferences else { return }
        preferences = applied
        preferencesChanged(applied)
    }

    func binding<Value>(_ path: WritableKeyPath<Preferences, Value>) -> Binding<Value> {
        Binding(
            get: { self.preferences[keyPath: path] },
            set: { value in self.change { $0[keyPath: path] = value } }
        )
    }

    /// 菜单栏主按钮：开着就收工，未完成引导先继续引导。
    func toggleSession() {
        if isRunning {
            finish()
        } else if !preferences.hasFinishedOnboarding {
            openOnboarding()
        } else {
            start()
        }
    }

    func withdraw(questionID: Int) {
        guard question?.id == questionID else { return }
        question = nil
    }

    func reply(to questionID: Int, yes: Bool) {
        guard canAcceptQuestion, question?.id == questionID else { return }
        question = nil
        answer(questionID, yes)
    }

    fileprivate func beginKeyAttempt() -> UInt64 {
        keyAttemptID &+= 1
        return keyAttemptID
    }

    fileprivate func isCurrentKeyAttempt(_ id: UInt64) -> Bool {
        keyAttemptID == id
    }

    fileprivate enum KeyAttemptResult {
        case stale, saveFailed, saved
    }

    fileprivate func cancelKeyAttempt(_ id: UInt64) {
        guard keyAttemptID == id else { return }
        keyAttemptID &+= 1
    }

    /// 只串行保存。验证可以并行，新请求不会被旧的慢验证挡住。
    fileprivate func saveKeyForAttempt(_ key: String, attemptID: UInt64) async -> KeyAttemptResult {
        let previous = keySaveTail
        let operation = Task { @MainActor [self] in
            await previous?.value
            guard !Task.isCancelled, isCurrentKeyAttempt(attemptID) else { return KeyAttemptResult.stale }
            let saved = await saveKey(key)
            guard !Task.isCancelled, isCurrentKeyAttempt(attemptID) else { return KeyAttemptResult.stale }
            return saved ? KeyAttemptResult.saved : KeyAttemptResult.saveFailed
        }
        keySaveTail = Task { @MainActor in _ = await operation.value }
        return await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
    }
}

@MainActor
final class KeyEntry: ObservableObject {
    @Published var text = ""
    @Published private(set) var isBusy = false
    @Published var error: String?

    private var generation: UInt64 = 0
    private var pendingAttemptID: UInt64?
    private weak var pendingModel: AppModel?
    private var operation: Task<Void, Never>?

    deinit { operation?.cancel() }

    func submit(to model: AppModel, success: @escaping () -> Void) {
        guard !isBusy else { return }
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            error = "请填入 API key。"
            return
        }

        generation &+= 1
        let localGeneration = generation
        let attemptID = model.beginKeyAttempt()
        pendingAttemptID = attemptID
        pendingModel = model
        isBusy = true
        error = nil

        operation = Task { @MainActor [weak self, weak model] in
            guard let model else { return }
            guard !Task.isCancelled else {
                model.cancelKeyAttempt(attemptID)
                return
            }
            let passed = await withTaskCancellationHandler {
                await model.testKey(key)
            } onCancel: {
                Task { @MainActor [weak model] in model?.cancelKeyAttempt(attemptID) }
            }
            guard !Task.isCancelled else { return }
            guard let self, self.generation == localGeneration else {
                model.cancelKeyAttempt(attemptID)
                return
            }
            guard model.isCurrentKeyAttempt(attemptID) else {
                self.finishAttempt()
                return
            }
            guard passed else {
                self.finishAttempt()
                self.error = model.isKeyValidationAvailable
                    ? "这个 key 没验证通过，请检查后再试。"
                    : "key 验证服务还没有接上。"
                return
            }
            guard !Task.isCancelled else { return }
            let result = await model.saveKeyForAttempt(key, attemptID: attemptID)
            guard self.generation == localGeneration else { return }
            self.finishAttempt()
            guard model.isCurrentKeyAttempt(attemptID) else { return }
            switch result {
            case .stale:
                return
            case .saveFailed:
                self.error = "保存失败，请再试一次。"
            case .saved:
                model.hasKey = true
                self.text = ""
                self.error = nil
                success()
            }
        }
    }

    private func finishAttempt() {
        isBusy = false
        operation = nil
        pendingAttemptID = nil
        pendingModel = nil
    }

    /// 关闭窗口或取消时作废本次结果，并清空输入框。
    func cancel() {
        generation &+= 1
        if let pendingAttemptID { pendingModel?.cancelKeyAttempt(pendingAttemptID) }
        operation?.cancel()
        operation = nil
        pendingAttemptID = nil
        pendingModel = nil
        isBusy = false
        text = ""
        error = nil
    }
}
