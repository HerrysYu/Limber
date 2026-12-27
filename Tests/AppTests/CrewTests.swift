import Foundation
import LimberCore
import LimberOperator
import LimberVoice
import XCTest
@testable import Limber

@MainActor
final class CrewTests: XCTestCase {
    private func wait(_ label: String, timeout: TimeInterval = 3,
                      file: StaticString = #filePath, line: UInt = #line,
                      until condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(condition(), "等不到：\(label)", file: file, line: line)
    }

    private func userTexts(_ line: CrewFakeLine) -> [String] {
        line.sent.compactMap { command in
            guard command["type"]?.string == "response.item.create",
                  command["item"]?["type"]?.string == "message",
                  command["item"]?["role"]?.string == "user" else { return nil }
            return command["item"]?["content"]?.array?.first?["text"]?.string
        }
    }

    private func responseCreateCount(_ line: CrewFakeLine) -> Int {
        line.sent.filter { $0["type"]?.string == "response.create" }.count
    }

    private func hasToolOutput(_ line: CrewFakeLine, _ id: String) -> Bool {
        line.sent.contains { $0["item"]?["call_id"]?.string == id }
    }

    private func hasImageMessage(_ line: CrewFakeLine) -> Bool {
        line.sent.contains { command in
            command["item"]?["role"]?.string == "user" &&
                command["item"]?["content"]?.array?.contains { $0["type"]?.string == "input_image" } == true
        }
    }

    private func beginRound(_ line: CrewFakeLine, delegation: String = "d1", response: String = "r1") {
        line.message(.delegated(id: delegation, responseID: nil))
        line.message(.backend(delegationID: delegation, .roundStarted(responseID: response)))
    }

    func testEyesAndLineStartupFailuresReleaseEveryStartedResource() async {
        let eyesPack = CrewFakePack()
        eyesPack.eyes.startFailure = CrewFakeFailure.eyes
        let eyesRig = CrewRig(packs: [eyesPack])
        eyesRig.model.start()
        await wait("眼睛失败后关会话") {
            !eyesRig.model.isRunning && eyesPack.line.closeCount == 1 && eyesPack.eyes.stopCount == 1
        }
        XCTAssertTrue(eyesPack.hands.isStopped)
        XCTAssertEqual(eyesPack.eyes.stopCount, 1)
        XCTAssertEqual(eyesPack.line.openCount, 0)
        XCTAssertEqual(eyesRig.model.status.mood, .unable)
        await eyesRig.close()

        let linePack = CrewFakePack()
        linePack.line.openFailure = CrewFakeFailure.line
        let lineRig = CrewRig(packs: [linePack])
        lineRig.model.start()
        await wait("连接失败后清理设备") {
            !lineRig.model.isRunning && linePack.line.closeCount == 1 && linePack.eyes.stopCount == 1
        }
        XCTAssertTrue(linePack.hands.isStopped)
        XCTAssertEqual(linePack.eyes.stopCount, 1)
        XCTAssertEqual(lineRig.model.status.line, "假语音连接失败")
        await lineRig.close()

        let bodyPack = CrewFakePack(hands: CrewFakeHands(startResult: false))
        let bodyRig = CrewRig(packs: [bodyPack])
        var openedOnboarding = false
        bodyRig.model.openOnboarding = { openedOnboarding = true }
        bodyRig.model.start()
        await wait("身体启动失败后清理") { !bodyRig.model.isRunning && bodyPack.line.closeCount == 1 }
        XCTAssertTrue(openedOnboarding)
        XCTAssertTrue(bodyPack.hands.isStopped)
        XCTAssertEqual(bodyPack.eyes.startCount, 0)
        await bodyRig.close()
    }

    func testMissingKeyAndPermissionsStopBeforeCreatingDevices() async {
        let keyPack = CrewFakePack(), keyRig = CrewRig(packs: [keyPack], hasKey: false)
        var openedSettings = false
        keyRig.model.openSettings = { openedSettings = true }
        keyRig.model.start()
        await wait("缺 key 拦在启动前") { !keyRig.model.isRunning }
        XCTAssertTrue(openedSettings)
        XCTAssertFalse(keyRig.model.hasKey)
        XCTAssertTrue(keyRig.model.notice?.contains("API key") == true)
        XCTAssertEqual(keyPack.hands.events, [])
        XCTAssertEqual(keyRig.displaySamples.values, [])
        await keyRig.close()

        let permissionPack = CrewFakePack()
        let permissionRig = CrewRig(packs: [permissionPack], permissions: [.control, .microphone])
        var openedOnboarding = false
        permissionRig.model.openOnboarding = { openedOnboarding = true }
        permissionRig.model.start()
        await wait("缺屏幕权限拦在启动前") { !permissionRig.model.isRunning }
        XCTAssertTrue(openedOnboarding)
        XCTAssertTrue(permissionRig.model.notice?.contains("屏幕录制") == true)
        XCTAssertEqual(permissionPack.hands.events, [])
        XCTAssertEqual(permissionPack.line.openCount, 0)
        await permissionRig.close()
    }

    func testQuickFinishThenStartUsesFreshDevicesAndLatestIntent() async {
        let first = CrewFakePack()
        first.line.openGate = CrewTestGate()
        let second = CrewFakePack()
        let rig = CrewRig(packs: [first, second])

        rig.model.start()
        await first.line.openGate?.waitUntilEntered()
        rig.model.finish()
        XCTAssertFalse(rig.model.isRunning, "收工请求立刻生效")
        rig.model.start()
        await wait("最后一次开启") { rig.model.isConnected && second.line.openCount == 1 }

        XCTAssertTrue(first.hands.isStopped)
        XCTAssertFalse(second.hands.isStopped)
        XCTAssertEqual(rig.displaySamples.values, [1, 0, 1])
        first.hands.halt()
        first.line.state(.failed("旧会话迟到的连接失败"))
        XCTAssertTrue(rig.model.isRunning, "旧会话回调不能关闭新会话")
        await rig.close()
    }

    func testFramesAndLateCallbacksStayWithTheirSession() async {
        let first = CrewFakePack(), second = CrewFakePack()
        let rig = CrewRig(packs: [first, second])
        rig.model.start()
        await wait("第一会话已连接") { rig.model.isConnected }

        XCTAssertEqual(first.line.sensitivity, 0.6)
        let oldFrame = first.eyes.onFrame
        let oldState = first.line.onState
        let oldMessage = first.line.onMessage
        oldFrame?(nil, 123.5)
        XCTAssertEqual(first.line.shownFrames.last?.1, 123.5)
        XCTAssertNil(first.line.shownFrames.last?.0)

        rig.model.finish()
        XCTAssertFalse(rig.model.isRunning)
        XCTAssertNil(first.eyes.onFrame)
        XCTAssertEqual(first.line.shownFrames.last?.1, first.eyes.now())
        XCTAssertNil(first.line.shownFrames.last?.0, "收工时清空浮窗画面")

        rig.model.start()
        await wait("新会话已连接") { rig.model.isConnected && second.line.openCount == 1 }
        let inputTokensBeforeLateMessage = rig.model.today.inputTokens
        oldFrame?(nil, 999)
        oldState?(.failed("旧会话迟到的失败"))
        oldMessage?(LiveMessage(eventID: "late-message", event: .backend(delegationID: nil,
            .roundEnded(responseID: "late-response", ok: false,
                        usage: TokenUsage(input: 100_000, cached: 0, output: 0), problem: "旧会话消息"))))

        XCTAssertEqual(first.line.shownFrames.count, 2, "旧帧回调不能再写入旧会话画面")
        XCTAssertTrue(second.line.shownFrames.isEmpty, "旧帧回调不能串到新会话")
        XCTAssertTrue(rig.model.isRunning)
        XCTAssertTrue(rig.model.isConnected)
        XCTAssertFalse(second.hands.isStopped)
        XCTAssertEqual(second.line.sensitivity, 0.6)
        await rig.close()
        XCTAssertEqual(rig.model.today.inputTokens, inputTokensBeforeLateMessage, "旧消息不能记入新会话账本")
    }

    func testOffTypingStartsAndKeepsCommandsInArrivalOrder() async {
        let pack = CrewFakePack()
        pack.line.openGate = CrewTestGate()
        let rig = CrewRig(packs: [pack])

        rig.model.instruct("先做第一件")
        await pack.line.openGate?.waitUntilEntered()
        rig.model.instruct("再做第二件")
        await pack.line.openGate?.release()
        await wait("首句已发出、第二句已登记") {
            self.userTexts(pack.line).count == 1 && self.responseCreateCount(pack.line) == 1 &&
                rig.model.note.wishes.contains("再做第二件")
        }
        XCTAssertEqual(userTexts(pack.line), ["先做第一件"])
        XCTAssertEqual(responseCreateCount(pack.line), 1, "首轮未结束前不能提前发第二次 response.create")

        pack.line.message(.backend(delegationID: nil, .roundStarted(responseID: "r1")))
        pack.line.message(.backend(delegationID: nil, .roundEnded(responseID: "r1", ok: true, usage: nil, problem: nil)))
        await wait("首轮结束后补发第二句") {
            self.userTexts(pack.line).count == 2 && self.responseCreateCount(pack.line) == 2
        }
        let sent = userTexts(pack.line)
        XCTAssertEqual(sent.first, "先做第一件")
        XCTAssertTrue(sent.dropFirst().first?.contains("再做第二件") == true)
        XCTAssertEqual(responseCreateCount(pack.line), 2)
        XCTAssertEqual(pack.line.config?["model"]?.string, SessionConfig.liveModel)
        await rig.close()
    }

    func testStopAndEscDuringOpenDropUndeliveredInstructions() async {
        for useEsc in [false, true] {
            let pack = CrewFakePack()
            pack.line.openGate = CrewTestGate()
            let rig = CrewRig(packs: [pack])

            rig.model.instruct("不要在停手后执行")
            await pack.line.openGate?.waitUntilEntered()
            rig.model.instruct("第二条也尚未执行")
            if useEsc { pack.hands.halt() } else { rig.model.stop() }
            await pack.line.openGate?.release()
            await wait("启动后立刻停住") { rig.model.isConnected && rig.model.status.mood == .stopped }
            XCTAssertEqual(userTexts(pack.line), [])
            await rig.close()
        }
    }

    func testSpeechCallbackImmediatelyPausesHandsAndBackstageInBothModes() async {
        for actsWhileListening in [false, true] {
            var preferences = Preferences()
            preferences.actsWhileListening = actsWhileListening
            let pack = CrewFakePack(), rig = CrewRig(preferences: preferences, packs: [pack])
            rig.model.start()
            await wait("语音连接") { rig.model.isConnected }

            pack.line.speech(true)
            XCTAssertTrue(pack.hands.events.contains("pause"), "开口回调里先暂停手")
            XCTAssertTrue(pack.backstage.events.contains("pause"), "开口回调里先暂停幕后")
            pack.line.speech(false)
            XCTAssertFalse(pack.backstage.events.contains("resume"), "停嘴只通知管家，不在回调里抢先恢复")
            await rig.close()
        }
    }

    func testLiveEventsStayOrderedAndDuplicateEventIDsRunOnce() async {
        let pack = CrewFakePack(), rig = CrewRig(packs: [pack])
        rig.model.start()
        await wait("语音连接") { rig.model.isConnected }

        pack.line.speech(true)
        pack.line.message(.heard("第一段"), id: "heard-1")
        pack.line.message(.heard("第二段"), id: "heard-2")
        pack.line.message(.heard("重复内容"), id: "heard-1")
        await wait("按序更新转写") { rig.model.status.line == "“第一段第二段”" }
        XCTAssertEqual(rig.model.status.line, "“第一段第二段”")
        await rig.close()
    }

    func testDisconnectRestoresAndFailedConnectionFinishes() async {
        let pack = CrewFakePack(), rig = CrewRig(packs: [pack])
        rig.model.start()
        await wait("连接已就绪") { rig.model.isConnected }

        pack.line.state(.lost)
        await wait("显示断线") { !rig.model.isConnected && rig.model.status.mood == .offline }
        pack.line.state(.live)
        await wait("恢复连接") { rig.model.isConnected && rig.model.status.mood != .offline }
        XCTAssertTrue(rig.store.log.snapshot().contains { $0.kind == .socketDown })
        XCTAssertTrue(rig.store.log.snapshot().contains { $0.kind == .reconnect })

        pack.line.state(.failed("测试连接失败"))
        await wait("失败后收工") { !rig.model.isRunning && rig.model.status.mood == .unable && pack.line.closeCount == 1 }
        await rig.close()
    }

    func testIncrementalMeteringDeduplicatesUsageAndKeepsFinalCloseSeconds() async {
        var preferences = Preferences()
        preferences.dailyLimit = 100
        let pack = CrewFakePack()
        pack.line.closeSeconds = [(3, false)]
        let rig = CrewRig(preferences: preferences, packs: [pack])
        rig.model.start()
        await wait("会话可计费") { rig.model.isConnected }

        pack.line.seconds(10, video: true)
        pack.line.message(.other("session.usage.updated"), id: "cumulative", usageSeconds: 10, videoSeconds: 10)
        let usage = TokenUsage(input: 100_000, cached: 10_000, output: 20)
        pack.line.message(.backend(delegationID: nil, .roundEnded(responseID: "usage-r1", ok: true, usage: usage, problem: nil)), id: "usage-event")
        pack.line.message(.backend(delegationID: nil, .roundEnded(responseID: "usage-r1", ok: true, usage: usage, problem: nil)), id: "usage-event")
        await wait("语音和后台用量落账") { rig.model.today.seconds == 10 && rig.model.today.inputTokens == 100_000 }
        XCTAssertEqual(rig.model.today.outputTokens, 20)

        rig.model.finish()
        await rig.crew.close()
        let saved = rig.store.loadMeter()
        XCTAssertEqual(saved.seconds, 13)
        XCTAssertEqual(saved.inputTokens, 100_000, "重放同一 event_id 不重复计后台用量")
        try? FileManager.default.removeItem(at: rig.root)
    }

    func testDailyLimitStopsSessionAndOffersSettingsRecovery() async {
        var preferences = Preferences()
        preferences.dailyLimit = 0.01
        let pack = CrewFakePack(), rig = CrewRig(preferences: preferences, packs: [pack])
        rig.model.start()
        await wait("连接已就绪") { rig.model.isConnected }
        pack.line.seconds(20, video: true)
        await wait("达到每日上限收工") {
            !rig.model.isRunning && rig.model.status.mood == .unable && pack.line.closeCount == 1 && pack.eyes.stopCount == 1
        }
        XCTAssertTrue(rig.model.notice?.contains("设置") == true)
        XCTAssertGreaterThanOrEqual(rig.model.today.dollars, preferences.dailyLimit)
        XCTAssertEqual(pack.line.closeCount, 1)
        await rig.close()
    }

    func testSentPicturesLoudnessAndFallbackNoticeReachTheirDestinations() async throws {
        var preferences = Preferences()
        preferences.keepsScreenshots = true
        let pack = CrewFakePack()
        let png = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x01])
        pack.eyes.screenshot = Shot(data: png, mime: "image/png", width: 1, height: 1)
        let rig = CrewRig(preferences: preferences, packs: [pack])
        rig.model.start()
        await wait("连接已就绪") { rig.model.isConnected }
        pack.line.level(0.42)
        pack.line.notice("服务端改用了备用声音。")
        await wait("音量和备用声音通知") {
            rig.loudnessSamples.values.last == 0.42 && rig.model.notice?.contains("marin") == true
        }

        beginRound(pack.line)
        pack.line.message(.backend(delegationID: "d1", .callReady(FunctionCall(callID: "look-1", name: "look", arguments: "{}"))))
        await wait("截图工具结果") { self.hasToolOutput(pack.line, "look-1") }
        pack.line.message(.backend(delegationID: "d1", .roundEnded(responseID: "r1", ok: true, usage: nil, problem: nil)))
        await wait("图片转发给服务端") { self.hasImageMessage(pack.line) }
        await rig.store.flush()
        let files = try FileManager.default.contentsOfDirectory(at: rig.store.logs, includingPropertiesForKeys: nil)
        let pictures = files.filter { $0.pathExtension == "png" }
        XCTAssertEqual(pictures.count, 1)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(pictures.first)), png)
        await rig.close()
    }

    func testSettingsApplyToBodyAndLiveBackend() async {
        let pack = CrewFakePack(), rig = CrewRig(packs: [pack])
        rig.model.start()
        await wait("连接已就绪") { rig.model.isConnected }

        var next = rig.model.preferences
        next.motion.speed = 2
        next.patience = 0.33
        next.bargeInSensitivity = 0.72
        next.model = .terra
        next.effort = .medium
        next.usesPriority = false
        rig.model.change { $0 = next }
        await wait("后台更新到新模型") {
            pack.line.sent.contains { $0["type"]?.string == "session.update" }
        }
        XCTAssertEqual(pack.hands.motion?.speed, 2)
        XCTAssertEqual(pack.hands.patience, 0.33)
        XCTAssertEqual(pack.line.sensitivity, 0.72)
        let update = pack.line.sent.first { $0["type"]?.string == "session.update" }
        XCTAssertEqual(update?["session"]?["delegation"]?["responses"]?["model"]?.string, "gpt-6.1-terra")
        XCTAssertEqual(update?["session"]?["delegation"]?["responses"]?["reasoning"]?["effort"]?.string, "medium")
        await rig.store.flush()
        XCTAssertEqual(rig.store.loadPreferences(), next)
        await rig.close()
    }

    func testConfirmationAnswerRoutesThroughAppModel() async throws {
        for yes in [true, false] {
            let pack = CrewFakePack()
            pack.eyes.reading = UIReading(appName: "Mail", bundleID: "app.mail", windowTitle: "信件", elements: [
                UIElement(id: 3, role: "button", title: "发送", frame: Box(100, 100, 80, 30), canPress: true)
            ])
            let rig = CrewRig(packs: [pack])
            rig.model.start()
            await wait("会话可确认") { rig.model.isConnected }
            beginRound(pack.line)
            pack.line.message(.backend(delegationID: "d1", .callReady(FunctionCall(callID: "read-1", name: "read_ui", arguments: "{}"))))
            pack.line.message(.backend(delegationID: "d1", .callReady(FunctionCall(callID: "press-1", name: "press", arguments: "{\"id\":3,\"summary\":\"发给老师\"}"))))
            pack.line.message(.backend(delegationID: "d1", .roundEnded(responseID: "r1", ok: true, usage: nil, problem: nil)))
            await wait("出现发送确认") { rig.model.question?.kind == .send }
            let question = try XCTUnwrap(rig.model.question)
            rig.model.reply(to: question.id + 1, yes: true)
            XCTAssertEqual(rig.model.question?.id, question.id, "旧按钮编号不能回答现在的问题")
            rig.model.reply(to: question.id, yes: yes)
            await wait("确认工具收到账") { self.hasToolOutput(pack.line, "press-1") }
            XCTAssertEqual(pack.hands.performed > 0, yes)
            await rig.close()
        }
    }

    func testExitDropsHeldInputAndWaitsForCleanup() async {
        let pack = CrewFakePack(), rig = CrewRig(packs: [pack])
        rig.model.start()
        await wait("会话开启") { rig.model.isConnected }
        _ = await pack.hands.perform(.keys([KeyChord(key: "a")]), revision: 1)
        pack.hands.halt()
        await rig.close()

        XCTAssertTrue(pack.hands.isReleased)
        XCTAssertTrue(pack.hands.isStopped)
        XCTAssertEqual(pack.line.closeCount, 1)
        XCTAssertEqual(pack.eyes.stopCount, 1)
        XCTAssertTrue(pack.backstage.events.contains("shutDown"))
        let shutDown = try? XCTUnwrap(pack.backstage.events.firstIndex(of: "shutDown"))
        let drop = try? XCTUnwrap(pack.backstage.events.firstIndex(of: "drop"))
        XCTAssertNotNil(shutDown)
        XCTAssertNotNil(drop)
        if let shutDown, let drop { XCTAssertLessThan(shutDown, drop) }
        XCTAssertEqual(rig.displaySamples.values.last, 0)
    }
}
