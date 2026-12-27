import Combine
import Foundation

@MainActor
protocol OnboardingProgressStore: AnyObject {
    var step: Int? { get set }
}

@MainActor
final class UserDefaultsOnboardingProgressStore: OnboardingProgressStore {
    private static let key = "limber.onboarding.step.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var step: Int? {
        get {
            defaults.object(forKey: Self.key) as? Int
        }
        set {
            defaults.set(newValue, forKey: Self.key)
        }
    }
}

@MainActor
final class OnboardingFlow: ObservableObject {
    @Published private(set) var step: Int
    @Published private(set) var notice: String?

    let model: AppModel
    let keyEntry = KeyEntry()

    private var lastPermissions: Set<AppPermission>
    private var keyEntryObservation: AnyCancellable? = nil
    private let progressStore: OnboardingProgressStore?
    private var didFinish = false
    private static let requiredPermissions = Set(AppPermission.allCases)

    init(model: AppModel, step: Int? = nil, progressStore: OnboardingProgressStore? = nil) {
        self.model = model
        self.step = min(max(step ?? progressStore?.step ?? 0, 0), 4)
        self.progressStore = step == nil ? progressStore : nil
        lastPermissions = model.permissions
        keyEntryObservation = keyEntry.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    var canContinue: Bool {
        step != 2 || !keyEntry.isBusy
    }

    func advance() {
        notice = nil
        switch step {
        case 0, 1:
            move(to: step + 1)
        case 2:
            guard !keyEntry.isBusy else { return }
            let hasReplacement = !keyEntry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard hasReplacement else {
                move(to: 3)
                return
            }
            keyEntry.submit(to: model) { [weak self] in
                guard let self, self.step == 2 else { return }
                self.move(to: 3)
            }
        case 3:
            move(to: 4)
        case 4:
            finish()
        default:
            break
        }
    }

    func goBack() {
        guard step > 0 else { return }
        notice = nil
        move(to: step - 1)
    }

    /// 新给齐权限时保留自动前进；撤权不改当前页。
    func permissionsChanged(_ permissions: Set<AppPermission>) {
        let wereComplete = Self.requiredPermissions.isSubset(of: lastPermissions)
        let areComplete = Self.requiredPermissions.isSubset(of: permissions)
        lastPermissions = permissions

        if step == 1 && !wereComplete && areComplete {
            move(to: 2)
        } else if step == 1 && notice != nil {
            notice = permissionNotice(for: permissions)
        }
    }

    func keyAvailabilityChanged(_ hasKey: Bool) {
        if step == 2 && hasKey { notice = nil }
    }

    func windowDidClose() { keyEntry.cancel() }

    func finish() {
        guard step == 4, !didFinish else { return }
        guard Self.requiredPermissions.isSubset(of: model.permissions) else {
            move(to: 1)
            notice = permissionNotice(for: model.permissions)
            return
        }
        guard model.hasKey else {
            move(to: 2)
            notice = "先填入有效的 API key，验证并保存后就能开始。"
            return
        }

        didFinish = true
        model.change { $0.hasFinishedOnboarding = true }
        progressStore?.step = nil
        model.closeOnboarding()
        if !model.isRunning { model.start() }
    }

    private func move(to next: Int) {
        let target = min(max(next, 0), 4)
        guard target != step else { return }
        if step == 2 { keyEntry.cancel() }
        notice = nil
        step = target
        progressStore?.step = target
    }

    private func permissionNotice(for permissions: Set<AppPermission>) -> String {
        let missing = AppPermission.allCases
            .filter { !permissions.contains($0) }
            .map { permissionName($0) }
            .joined(separator: "、")
        let reopenNote = permissions.contains(.screen)
            ? ""
            : "屏幕录制权限刚给好时，可能需要重新打开顺手才能生效。"
        return "还缺少\(missing)权限。请在这一页打开后再试。\(reopenNote)"
    }

    private func permissionName(_ permission: AppPermission) -> String {
        switch permission {
        case .control: return "辅助功能"
        case .screen: return "屏幕录制"
        case .microphone: return "麦克风"
        }
    }
}
