import LimberCore
import XCTest
@testable import Limber

private actor OnboardingGate {
    private var valueContinuation: CheckedContinuation<Bool, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false

    func waitForValue() async -> Bool {
        await withCheckedContinuation { continuation in
            valueContinuation = continuation
            didStart = true
            startContinuation?.resume()
            startContinuation = nil
        }
    }

    func waitUntilStarted() async {
        if didStart { return }
        await withCheckedContinuation { startContinuation = $0 }
    }

    func resolve(_ value: Bool) {
        valueContinuation?.resume(returning: value)
        valueContinuation = nil
    }
}

private actor SaveCounter {
    private(set) var count = 0
    func saved() { count += 1 }
}

@MainActor
private final class MemoryOnboardingProgressStore: OnboardingProgressStore {
    private var storedStep: Int?
    private(set) var readCount = 0
    private(set) var writes: [Int] = []
    private(set) var clearCount = 0

    init(step: Int? = nil) { storedStep = step }

    var step: Int? {
        get {
            readCount += 1
            return storedStep
        }
        set {
            storedStep = newValue
            if let newValue {
                writes.append(newValue)
            } else {
                clearCount += 1
            }
        }
    }
}

@MainActor
final class OnboardingTests: XCTestCase {
    func testPermissionsAdvanceWhenNewlyCompleteButNotWhenReturning() {
        let model = AppModel(), flow = OnboardingFlow(model: model)
        flow.advance()
        XCTAssertEqual(flow.step, 1)
        XCTAssertTrue(flow.canContinue)

        model.permissions = [.control]
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 1)
        model.permissions = [.control, .screen]
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 1)
        model.permissions = Set(AppPermission.allCases)
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 2)

        flow.goBack()
        XCTAssertEqual(flow.step, 1)
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 1, "带着已给权限主动返回时要留在这一页")
        XCTAssertTrue(flow.canContinue)
        flow.advance()
        XCTAssertEqual(flow.step, 2)
    }

    func testRevokedPermissionAndKeyRemovalDoNotMoveFlowBackward() {
        let permissions = Set(AppPermission.allCases)
        let model = AppModel(), flow = OnboardingFlow(model: model, step: 4)
        model.permissions = permissions
        model.hasKey = true
        flow.permissionsChanged(permissions)
        XCTAssertEqual(flow.step, 4)

        model.permissions.remove(.screen)
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 4)
        XCTAssertTrue(flow.canContinue)

        model.hasKey = false
        flow.keyAvailabilityChanged(false)
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 4)

        var starts = 0
        model.start = { starts += 1 }
        flow.finish()
        XCTAssertEqual(flow.step, 1)
        XCTAssertTrue(flow.notice?.contains("屏幕录制") == true)
        XCTAssertTrue(flow.notice?.contains("重新打开顺手") == true)
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(model.preferences.hasFinishedOnboarding)

        model.permissions = permissions
        flow.permissionsChanged(permissions)
        XCTAssertEqual(flow.step, 2)
        XCTAssertTrue(flow.canContinue)
        flow.advance()
        XCTAssertEqual(flow.step, 3)
        flow.advance()
        XCTAssertEqual(flow.step, 4)
        flow.finish()
        XCTAssertEqual(flow.step, 2)
        XCTAssertTrue(flow.notice?.contains("API key") == true)
        XCTAssertEqual(starts, 0)
        XCTAssertFalse(model.preferences.hasFinishedOnboarding)
        model.hasKey = true
        flow.keyAvailabilityChanged(true)
        XCTAssertEqual(flow.step, 2)
        XCTAssertNil(flow.notice)
    }

    func testExistingKeyCanSkipEntryAndFinishRunsOnce() {
        let model = AppModel(), progress = MemoryOnboardingProgressStore(step: 2)
        model.permissions = Set(AppPermission.allCases)
        model.hasKey = true
        let flow = OnboardingFlow(model: model, progressStore: progress)
        XCTAssertEqual(flow.step, 2)
        flow.advance()
        XCTAssertEqual(flow.step, 3)
        flow.advance()
        XCTAssertEqual(flow.step, 4)

        var starts = 0, closes = 0
        model.start = { starts += 1 }
        model.closeOnboarding = { closes += 1 }
        flow.finish()
        flow.finish()
        XCTAssertTrue(model.preferences.hasFinishedOnboarding)
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(closes, 1)
        XCTAssertNil(progress.step)
        XCTAssertEqual(progress.clearCount, 1)

        let runningModel = AppModel(), runningFlow = OnboardingFlow(model: runningModel, step: 4)
        runningModel.permissions = Set(AppPermission.allCases)
        runningModel.hasKey = true
        runningModel.isRunning = true
        var runningStarts = 0
        runningModel.start = { runningStarts += 1 }
        runningFlow.finish()
        XCTAssertEqual(runningStarts, 0)
        XCTAssertTrue(runningModel.preferences.hasFinishedOnboarding)
    }

    func testBlankKeyCanAdvanceAndProgressRestoresAtTheSamePage() {
        let model = AppModel()
        let progress = MemoryOnboardingProgressStore()
        let flow = OnboardingFlow(model: model, progressStore: progress)

        XCTAssertTrue(flow.canContinue)
        flow.advance()
        XCTAssertEqual(flow.step, 1)
        flow.advance()
        XCTAssertEqual(flow.step, 2)
        flow.keyEntry.text = " \n\t "
        XCTAssertTrue(flow.canContinue)
        flow.advance()
        XCTAssertEqual(flow.step, 3)
        flow.advance()
        XCTAssertEqual(flow.step, 4)
        flow.goBack()
        XCTAssertEqual(flow.step, 3)
        flow.advance()
        XCTAssertEqual(flow.step, 4)
        XCTAssertEqual(progress.writes, [1, 2, 3, 4, 3, 4])

        model.permissions = Set(AppPermission.allCases)
        let restored = OnboardingFlow(model: model, progressStore: progress)
        XCTAssertEqual(restored.step, 4)
        restored.permissionsChanged(model.permissions)
        XCTAssertEqual(restored.step, 4, "重开时不应因已齐权限跳过恢复页")
    }

    func testExplicitStepDoesNotReadOrWriteInjectedProgress() {
        let progress = MemoryOnboardingProgressStore(step: 2)
        let flow = OnboardingFlow(model: AppModel(), step: 4, progressStore: progress)

        XCTAssertEqual(flow.step, 4)
        flow.goBack()
        XCTAssertEqual(flow.step, 3)
        XCTAssertEqual(progress.readCount, 0)
        XCTAssertTrue(progress.writes.isEmpty)
        XCTAssertEqual(progress.clearCount, 0)
    }

    func testRestoredPermissionPageStaysWhenPermissionsAreAlreadyComplete() {
        let model = AppModel()
        model.permissions = Set(AppPermission.allCases)
        let flow = OnboardingFlow(model: model, progressStore: MemoryOnboardingProgressStore(step: 1))

        XCTAssertEqual(flow.step, 1)
        XCTAssertTrue(flow.canContinue)
        flow.permissionsChanged(model.permissions)
        XCTAssertEqual(flow.step, 1)
    }

    func testFailedKeyStaysOnEntryPage() async {
        let model = AppModel()
        model.testKey = { _ in false }
        model.hasKey = false
        let actual = OnboardingFlow(model: model, step: 2)
        actual.keyEntry.text = "bad-key"
        actual.advance()
        await waitUntil { actual.keyEntry.error != nil }
        XCTAssertEqual(actual.step, 2)
        XCTAssertFalse(model.hasKey)
        XCTAssertNotNil(actual.keyEntry.error)
    }

    func testLeavingKeyPageCancelsLateValidation() async {
        let model = AppModel(), gate = OnboardingGate(), saves = SaveCounter()
        let flow = OnboardingFlow(model: model, step: 2)
        model.testKey = { _ in await gate.waitForValue() }
        model.saveKey = { _ in await saves.saved(); return true }
        flow.keyEntry.text = "stale-key"
        flow.advance()
        await gate.waitUntilStarted()

        flow.goBack()
        XCTAssertEqual(flow.step, 1)
        XCTAssertEqual(flow.keyEntry.text, "")
        await gate.resolve(true)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertFalse(model.hasKey)
        let saveCount = await saves.count
        XCTAssertEqual(saveCount, 0)
        XCTAssertEqual(flow.step, 1, "旧验证不能把用户带离权限页")
    }

    func testClosingWindowCancelsAndClearsKeyEntry() async {
        let model = AppModel(), gate = OnboardingGate(), saves = SaveCounter()
        let flow = OnboardingFlow(model: model, step: 2)
        model.testKey = { _ in await gate.waitForValue() }
        model.saveKey = { _ in await saves.saved(); return true }
        flow.keyEntry.text = "window-key"
        flow.advance()
        await gate.waitUntilStarted()

        flow.windowDidClose()
        await gate.resolve(true)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertEqual(flow.keyEntry.text, "")
        XCTAssertFalse(flow.keyEntry.isBusy)
        XCTAssertFalse(model.hasKey)
        let saveCount = await saves.count
        XCTAssertEqual(saveCount, 0)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("等异步操作超时")
    }
}
