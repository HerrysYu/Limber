import LimberCore
import LimberOperator
import XCTest
@testable import Limber

private actor DeferredBool {
    private var valueContinuation: CheckedContinuation<Bool, Never>?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var didStart = false

    func value() async -> Bool {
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

    func hasStarted() -> Bool { didStart }

    func resolve(_ value: Bool) {
        valueContinuation?.resume(returning: value)
        valueContinuation = nil
    }
}

private actor KeySink {
    private var keys: [String] = []
    func append(_ key: String) { keys.append(key) }
    func values() -> [String] { keys }
}

@MainActor
final class AppModelTests: XCTestCase {
    func testPreferenceChangeAndBindingNotifyOnlyForAppliedChanges() {
        let model = AppModel()
        var notifications: [Preferences] = []
        model.preferencesChanged = { notifications.append($0) }

        model.change { $0.opensAtLogin = true }
        model.change { $0.opensAtLogin = true }
        XCTAssertEqual(notifications.count, 1)

        let binding = model.binding(\.opensAtLogin)
        binding.wrappedValue = false
        XCTAssertFalse(model.preferences.opensAtLogin)
        XCTAssertEqual(notifications.count, 2)

        let unchanged = model.preferences
        model.applyPreferences = { _ in unchanged }
        model.change { $0.opensAtLogin = true }
        XCTAssertFalse(model.preferences.opensAtLogin, "系统拒绝注册时保留当前设置")
        XCTAssertEqual(notifications.count, 2)
    }

    func testSessionRoutingAndQuestionIDs() {
        let model = AppModel()
        var calls: [String] = []
        model.openOnboarding = { calls.append("guide") }
        model.start = { calls.append("start") }
        model.finish = { calls.append("finish") }
        model.answer = { calls.append("\($0):\($1)") }

        model.toggleSession()
        model.change { $0.hasFinishedOnboarding = true }
        model.toggleSession()
        model.isRunning = true
        model.toggleSession()
        XCTAssertEqual(calls, ["guide", "start", "finish"])

        model.isConnected = true
        model.question = Question(id: 8, kind: .send, action: "发送邮件", summary: nil)
        model.withdraw(questionID: 7)
        model.reply(to: 7, yes: true)
        XCTAssertEqual(model.question?.id, 8)
        model.reply(to: 8, yes: false)
        XCTAssertNil(model.question)
        XCTAssertEqual(calls.last, "8:false")

        model.question = Question(id: 9, kind: .delete, action: "删除文件", summary: nil)
        model.isConnected = true
        model.isConnected = false
        XCTAssertNil(model.question, "断线时撤掉旧确认")
        model.question = Question(id: 10, kind: .pay, action: "付款", summary: nil)
        model.isRunning = false
        XCTAssertNil(model.question, "收工时撤掉旧确认")
    }

    func testQuestionsAreRejectedOfflineAndReusedIDsSurviveReconnect() {
        let model = AppModel()
        var answers: [Int] = []
        model.answer = { id, _ in answers.append(id) }

        model.isRunning = true
        model.question = Question(id: 31, kind: .send, action: "离线时的旧题", summary: nil)
        XCTAssertNil(model.question, "断线或未连接时不能挂出确认")

        model.isConnected = true
        model.status = Status(.listening, "正在听")
        model.question = Question(id: 31, kind: .send, action: "第一题", summary: nil)
        XCTAssertEqual(model.question?.id, 31)

        model.isConnected = false
        XCTAssertNil(model.question, "断线同步清题")
        model.isConnected = true
        model.question = Question(id: 31, kind: .send, action: "新会话同号题", summary: nil)
        XCTAssertEqual(model.question?.action, "新会话同号题", "重连后复用编号不能被旧清理撤掉")

        model.status = Status(.offline, "已断开")
        model.question = Question(id: 32, kind: .delete, action: "离线新题", summary: nil)
        XCTAssertNil(model.question, "离线状态拒收迟到的问题")
        model.reply(to: 31, yes: true)
        XCTAssertTrue(answers.isEmpty, "离线题不能触发回答")

        model.status = Status(.listening, "重新连接")
        model.question = Question(id: 31, kind: .send, action: "再次复用", summary: nil)
        model.reply(to: 31, yes: false)
        XCTAssertEqual(answers, [31])

        model.question = Question(id: 33, kind: .pay, action: "收工前题目", summary: nil)
        model.isRunning = false
        XCTAssertNil(model.question, "停止会话同步清题")
        model.reply(to: 33, yes: true)
        XCTAssertEqual(answers, [31], "停止后不回调旧题")
    }

    func testKeyEntryTrimsTestsBeforeSavingAndReportsFailures() async {
        let unconnectedModel = AppModel(), unconnectedEntry = KeyEntry()
        unconnectedEntry.text = "sample-key"
        unconnectedEntry.submit(to: unconnectedModel) {}
        await waitUntil { !unconnectedEntry.isBusy && unconnectedEntry.error != nil }
        XCTAssertEqual(unconnectedEntry.error, "key 验证服务还没有接上。")
        XCTAssertFalse(unconnectedModel.hasKey)

        let model = AppModel(), entry = KeyEntry()
        var events: [String] = []
        model.testKey = { events.append("试:\($0)"); return true }
        model.saveKey = { events.append("存:\($0)"); return true }
        entry.text = "  sample-key\n"
        var succeeded = 0
        entry.submit(to: model) { succeeded += 1 }
        await waitUntil { !entry.isBusy }

        XCTAssertEqual(events, ["试:sample-key", "存:sample-key"])
        XCTAssertTrue(model.hasKey)
        XCTAssertEqual(entry.text, "")
        XCTAssertEqual(succeeded, 1)

        let failedModel = AppModel(), failedEntry = KeyEntry()
        var saveCalled = false
        failedModel.testKey = { _ in false }
        failedModel.saveKey = { _ in saveCalled = true; return true }
        failedEntry.text = "bad-key"
        failedEntry.submit(to: failedModel) {}
        await waitUntil { !failedEntry.isBusy && failedEntry.error != nil }
        XCTAssertFalse(saveCalled, "验证失败不能保存")
        XCTAssertFalse(failedModel.hasKey)
        XCTAssertEqual(failedEntry.error, "这个 key 没验证通过，请检查后再试。")

        let saveFailureModel = AppModel(), saveFailureEntry = KeyEntry()
        saveFailureModel.testKey = { _ in true }
        saveFailureModel.saveKey = { _ in false }
        saveFailureEntry.text = "valid-key"
        saveFailureEntry.submit(to: saveFailureModel) {}
        await waitUntil { !saveFailureEntry.isBusy && saveFailureEntry.error != nil }
        XCTAssertFalse(saveFailureModel.hasKey)
        XCTAssertEqual(saveFailureEntry.error, "保存失败，请再试一次。")
    }

    func testCancelledKeyAttemptCannotSaveWhenValidationReturns() async {
        let model = AppModel(), entry = KeyEntry(), gate = DeferredBool(), sink = KeySink()
        model.testKey = { _ in await gate.value() }
        model.saveKey = { key in await sink.append(key); return true }
        entry.text = "cancel-me"
        entry.submit(to: model) { XCTFail("取消后不能报成功") }
        await gate.waitUntilStarted()

        entry.cancel()
        await gate.resolve(true)
        try? await Task.sleep(nanoseconds: 20_000_000)

        let saved = await sink.values()
        XCTAssertTrue(saved.isEmpty)
        XCTAssertFalse(model.hasKey)
        XCTAssertFalse(entry.isBusy)
        XCTAssertEqual(entry.text, "")
    }

    func testCancelledKeyAttemptCancelsSuspendedSaveAndCannotReportSuccess() async {
        let model = AppModel(), entry = KeyEntry(), gate = DeferredBool()
        model.testKey = { _ in true }
        model.saveKey = { _ in
            let result = await gate.value()
            return result && !Task.isCancelled
        }
        entry.text = "cancel-during-save"
        entry.submit(to: model) { XCTFail("保存取消后不能报成功") }
        await gate.waitUntilStarted()

        entry.cancel()
        await gate.resolve(true)
        try? await Task.sleep(nanoseconds: 20_000_000)

        XCTAssertFalse(model.hasKey)
        XCTAssertFalse(entry.isBusy)
        XCTAssertEqual(entry.text, "")
    }

    func testNewValidationRunsBesideOldAndOldResultDoesNotSave() async {
        let model = AppModel(), oldEntry = KeyEntry(), newEntry = KeyEntry()
        let oldGate = DeferredBool(), newGate = DeferredBool(), sink = KeySink()
        model.testKey = { key in
            if key == "old" { return await oldGate.value() }
            return await newGate.value()
        }
        model.saveKey = { key in await sink.append(key); return true }

        oldEntry.text = "old"
        oldEntry.submit(to: model) {}
        await oldGate.waitUntilStarted()
        newEntry.text = "new"
        newEntry.submit(to: model) {}
        await newGate.waitUntilStarted()
        XCTAssertTrue(oldEntry.isBusy)
        XCTAssertTrue(newEntry.isBusy, "新验证不应排在旧验证后面")

        await newGate.resolve(true)
        await waitUntil { model.hasKey && !newEntry.isBusy }
        await oldGate.resolve(true)
        await waitUntil { !oldEntry.isBusy }

        let saved = await sink.values()
        XCTAssertEqual(saved, ["new"])
        XCTAssertFalse(oldEntry.isBusy, "旧窗口结束后要解除忙碌状态")
    }

    func testKeySavesAreSerializedAndNewestKeyWins() async {
        let model = AppModel(), oldEntry = KeyEntry(), newEntry = KeyEntry()
        let oldSave = DeferredBool(), newSave = DeferredBool(), sink = KeySink()
        model.testKey = { _ in true }
        model.saveKey = { key in
            let saved: Bool
            if key == "old" {
                saved = await oldSave.value()
            } else {
                saved = await newSave.value()
            }
            if saved { await sink.append(key) }
            return saved
        }

        oldEntry.text = "old"
        oldEntry.submit(to: model) {}
        await oldSave.waitUntilStarted()
        newEntry.text = "new"
        newEntry.submit(to: model) {}
        try? await Task.sleep(nanoseconds: 20_000_000)
        let newSaveStartedEarly = await newSave.hasStarted()
        XCTAssertFalse(newSaveStartedEarly, "新 key 要等正在进行的保存结束")

        await oldSave.resolve(true)
        await newSave.waitUntilStarted()
        await newSave.resolve(true)
        await waitUntil { model.hasKey && !newEntry.isBusy }

        let saved = await sink.values()
        XCTAssertEqual(saved, ["old", "new"])
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("等异步操作超时")
    }
}
