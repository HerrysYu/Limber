import XCTest
@testable import LimberCore
@testable import LimberOperator

final class ConductorTests: XCTestCase {

    func testOneStepGoesRoundTheLoop() async {
        let s = await Scene()
        s.eyes.afterPress[1] = Scene.changed("选择文件")
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("第一次继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.contains("[3] button \"发送\""))
        XCTAssertTrue(s.wire.output("c1")!.contains("目标：加个附件"))

        await s.startRound()
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("第二次继续") { s.wire.continuations == 2 }
        XCTAssertEqual(s.eyes.pressed, [1])
        XCTAssertTrue(s.wire.output("c2")!.contains("新出现"), s.wire.output("c2")!)
        XCTAssertEqual(s.wire.imageCount, 0, "直接按元素不附图")

        await s.startRound()
        await s.endRound(text: "附件窗口打开了。")
        await s.wait("做完") { s.stage.last?.mood == .done }
        XCTAssertEqual(s.stage.last?.line, "附件窗口打开了。")
        XCTAssertEqual(s.wire.continuations, 2, "没有工具调用就不再继续")
        s.check()
    }

    func testSeveralCallsRunInOrderAndPicturesComeAfterOutputs() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.call("c2", "keys", ["keys": ["cmd+a"], "summary": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        let kinds = s.wire.sent.compactMap { j -> String? in
            if j["type"]?.string == "response.create" { return "go" }
            if let id = j["item"]?["call_id"]?.string { return id }
            return j["item"]?["role"]?.string == "user" ? "pics" : nil
        }
        XCTAssertEqual(kinds, ["c0", "c1", "c2", "pics", "go"])
        XCTAssertEqual(s.wire.imageCount, 2)
        guard case .click(let at, _, .left, 1)? = s.hands.done.first else { return XCTFail() }
        XCTAssertEqual(at, Vec(730, 115))
        s.check()
    }

    func testFailureSkipsTheRest() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "press", ["id": 77, "summary": nil])
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("failed"))
        XCTAssertTrue(s.wire.output("c2")!.hasPrefix("skipped"))
        XCTAssertEqual(s.eyes.pressed, [])
        s.check()
    }

    // MARK: 先问再做

    func testSendAsksFirstAndClickAllows() async {
        let s = await Scene()
        s.eyes.afterPress[3] = Scene.changed("已发送")
        await s.delegate("d1", says: "发出去")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "press", ["id": 3, "summary": "发给王老师"])
        await s.endRound()
        await s.wait("问用户") { !s.stage.questions.isEmpty }
        let q = s.stage.questions[0]
        XCTAssertEqual(q.kind, .send)
        XCTAssertTrue(q.action.contains("发送"))
        XCTAssertEqual(q.summary, "发给王老师")
        XCTAssertEqual(s.eyes.pressed, [], "没点头之前不能按")
        XCTAssertEqual(s.wire.continuations, 0)
        XCTAssertEqual(s.wire.instructions.count, 1)
        await s.conductor.answer(questionID: q.id, yes: true)
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.eyes.pressed, [3])
        s.check()
    }

    func testVoiceConsentIsStrict() async {
        for (words, expected) in [("可以", "按了"), ("不要", "denied"), ("可以，但标题先改一下", "cancelled")] {
            let s = await Scene()
            s.eyes.afterPress[3] = Scene.changed("已发送")
            await s.delegate("d1", says: "发出去")
            await s.call("c0", "read_ui", ["expand": nil])
            await s.call("c1", "press", ["id": 3, "summary": nil])
            await s.endRound()
            await s.wait("问用户") { !s.stage.questions.isEmpty }
            await s.conductor.speechStarted()
            await s.emit(.heard(words))
            await s.conductor.speechEnded()
            await s.wait("回结果：\(words)") { s.wire.output("c1") != nil }
            XCTAssertTrue(s.wire.output("c1")!.contains(expected), "\(words) → \(s.wire.output("c1")!)")
            XCTAssertEqual(s.eyes.pressed, expected == "按了" ? [3] : [], words)
            s.check()
        }
    }

    func testMumblingIsNotConsent() async {
        let s = await Scene()
        await s.delegate("d1", says: "发出去")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "press", ["id": 3, "summary": nil])
        await s.endRound()
        await s.wait("问用户") { !s.stage.questions.isEmpty }
        await s.conductor.speechStarted()
        await s.emit(.heard("嗯"))
        await s.conductor.speechEnded()
        await s.wait("再问一次") { s.wire.instructions.count == 2 }
        XCTAssertNil(s.wire.output("c1"), "还在等，不能当成同意，也不算不同意")
        XCTAssertEqual(s.eyes.pressed, [])
        await s.conductor.answer(questionID: s.stage.questions[0].id, yes: false)
        await s.wait("不同意") { s.wire.output("c1")?.hasPrefix("denied") == true }
        s.check()
    }

    func testModelCannotClickOurOwnWindow() async {
        let s = await Scene()
        s.eyes.ours = Box(500, 800, 500, 150)
        await s.delegate("d1")
        await s.call("c1", "click", ["x": 600, "y": 850, "button": "left", "count": 1, "label": "允许", "summary": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.contains("助手自己的窗口"))
        XCTAssertTrue(s.hands.done.isEmpty)
        s.check()
    }

    func testMouseActionsRecheckOwnershipBeforeDispatch() async {
        for (name, args, check) in [
            ("click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil] as JSON, 2),
            ("drag", ["x": 100, "y": 100, "to_x": 300, "to_y": 300] as JSON, 3),
            ("scroll", ["x": 730, "y": 115, "dx": 0, "dy": 80] as JSON, 2)
        ] {
            let s = await Scene()
            s.eyes.becomeOurs(afterCheck: check)
            await s.delegate("d1")
            await s.call("c1", name, args)
            await s.endRound()
            await s.wait("拦住落在自家窗口的\(name)") { s.wire.continuations == 1 }
            XCTAssertTrue(s.wire.output("c1")?.contains("助手自己的窗口") == true, name)
            XCTAssertFalse(s.hands.done.contains { action in
                if case .click = action { return true }
                if case .drag = action { return true }
                if case .scroll = action { return true }
                return false
            }, name)
            s.check()
        }
    }

    func testApprovedClickRechecksOwnershipBeforeMouseAction() async {
        let s = await Scene()
        s.eyes.becomeOurs(afterCheck: 2)
        await s.delegate("d1", says: "发出去")
        await s.call("c1", "click", ["x": 1240, "y": 115, "button": "left", "count": 1, "label": "发送", "summary": nil])
        await s.endRound()
        await s.wait("确认发送") { !s.stage.questions.isEmpty }
        await s.conductor.answer(questionID: s.stage.questions[0].id, yes: true)
        await s.wait("拦住确认后的鼠标动作") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")?.contains("助手自己的窗口") == true)
        XCTAssertFalse(s.hands.done.contains { if case .click = $0 { true } else { false } })
        s.check()
    }

    func testElementFallbackRechecksOwnershipBeforeMouseAction() async {
        let s = await Scene()
        s.eyes.becomeOursAfterPress()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("拦住元素兜底点击") { s.wire.continuations == 1 }
        XCTAssertEqual(s.eyes.pressed, [1])
        XCTAssertTrue(s.wire.output("c1")?.contains("助手自己的窗口") == true)
        XCTAssertFalse(s.hands.done.contains { if case .click = $0 { true } else { false } })
        s.check()
    }

    func testYieldValidationRejectsOurWindow() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("鼠标动作开始") { s.hands.isBusy }
        s.eyes.ours = s.eyes.screen
        let stillThere = await s.conductor.targetIsStillThere()
        XCTAssertFalse(stillThere)
        await s.conductor.halt(because: "测试")
        s.check()
    }

    func testActsWhileListeningDoesNotKeepHandsMoving() async {
        var preferences = Preferences()
        preferences.actsWhileListening = true
        let s = await Scene(preferences: preferences)
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("鼠标动作开始") { s.hands.isBusy }
        await s.conductor.speechStarted()
        XCTAssertTrue(s.hands.calls.contains("pause"))
        await s.conductor.halt(because: "测试")
        s.check()
    }

    func testActsWhileListeningOnlyChangesVoiceDelegation() {
        let regular = SessionConfig.session(Preferences())
        var preferences = Preferences()
        preferences.actsWhileListening = true
        let eager = SessionConfig.session(preferences)
        XCTAssertEqual(regular["speech_eagerness"]?.string, "medium")
        XCTAssertEqual(eager["speech_eagerness"]?.string, "high")
        XCTAssertFalse(regular["instructions"]?.string?.contains("用户还没说完，但已经能确定第一步") == true)
        XCTAssertTrue(eager["instructions"]?.string?.contains("用户还没说完，但已经能确定第一步") == true)
        XCTAssertEqual(regular["delegation"], eager["delegation"])
    }

    func testModelLabelCannotLoosenTheCheck() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        // 那个位置其实是“发送”，模型却说是“关闭”。
        await s.call("c1", "click", ["x": 1240, "y": 115, "button": "left", "count": 1, "label": "关闭", "summary": nil])
        await s.endRound()
        await s.wait("问用户") { !s.stage.questions.isEmpty }
        XCTAssertEqual(s.stage.questions[0].kind, .send)
        XCTAssertTrue(s.hands.done.isEmpty)
        await s.conductor.halt(because: "测试")
        s.check()
    }

    func testPasswordsAreLeftToTheUser() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "set_text", ["id": 4, "text": "hunter2"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.contains("密码框"))
        XCTAssertTrue(s.eyes.texts.isEmpty)
        s.check()
    }

    func testSetTextFallbackDoesNotPasteAfterSelectionMovesToPasswordField() async {
        let s = await Scene()
        s.eyes.setTextSucceeds = false
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        s.hands.onFinish = { [eyes = s.eyes] action in
            guard case .keys(let chords) = action, chords.first?.key == "a" else { return }
            var password = Scene.mail
            password.elements = [UIElement(id: 9, role: "textfield", title: "密码", frame: Box(10, 10, 100, 20),
                                            isFocused: true, isSecure: true, canSetValue: true)]
            eyes.reading = password
            eyes.token = "password"
        }
        await s.call("c1", "set_text", ["id": 2, "text": "不能粘贴进去"])
        await s.endRound()
        await s.wait("回退焦点变化后拒绝粘贴") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.contains("没有粘贴"))
        XCTAssertFalse(s.hands.calls.contains { $0.hasPrefix("paste ") })
        XCTAssertEqual(s.eyes.texts, [:])
        s.check()
    }

    func testTypeTextRunsWithoutAnyFocusTokenEvenWhenItIsNil() async {
        for (text, expected) in [("hello", "按键"), ("你好\n世界", "粘贴")] {
            let s = await Scene()
            s.eyes.token = nil
            s.eyes.reading = UIReading(appName: "信笺", bundleID: "app.mail", windowTitle: "新邮件", elements: [
                UIElement(id: 9, role: "textfield", title: "密码", frame: Box(700, 200, 400, 30),
                          isFocused: true, isSecure: true, canSetValue: true)
            ])
            await s.delegate("d1")
            await s.call("c0", "read_ui", ["expand": nil])
            await s.call("c1", "type_text", ["text": .string(text)])
            await s.endRound()
            await s.wait("type_text 回结果") { s.wire.continuations == 1 }
            let output = s.wire.output("c1")!
            XCTAssertTrue(output.contains("只发出了"), output)
            XCTAssertTrue(output.contains(expected), output)
            XCTAssertTrue(output.contains("不代表应用已经写入"), output)
            XCTAssertFalse(output.hasPrefix("failed"), output)
            XCTAssertFalse(output.hasPrefix("cancelled"), output)
            XCTAssertEqual(s.eyes.focusTokenCalls, 0, "type_text 不读焦点记号")
            XCTAssertEqual(s.wire.imageCount, 1, "只附一张真正的结果图")
            XCTAssertTrue(s.wire.messages.contains { $0.contains("结果图") })
            if text == "hello" {
                XCTAssertTrue(s.hands.done.contains(.type(text)))
            } else {
                XCTAssertTrue(s.hands.calls.contains("paste \(text)"))
            }
            let kinds = s.wire.sent.compactMap { j -> String? in
                if let id = j["item"]?["call_id"]?.string { return id }
                if j["item"]?["role"]?.string == "user" { return "pics" }
                if j["type"]?.string == "response.create" { return "go" }
                return nil
            }
            XCTAssertEqual(kinds, ["c0", "c1", "pics", "go"])
            s.check()
        }
    }

    func testTypeTextNoChangeAndMissingImageAreReportedWithoutFailure() async {
        let s = await Scene()
        s.eyes.lookResult = nil
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("无变化和无图仍正常回结果") { s.wire.continuations == 1 }
        let output = s.wire.output("c1")!
        XCTAssertTrue(output.contains("无障碍结构未发现变化"), output)
        XCTAssertTrue(output.contains("没有检测到变化"), output)
        XCTAssertTrue(output.contains("没有取到结果图"), output)
        XCTAssertFalse(output.hasPrefix("failed"), output)
        XCTAssertFalse(output.hasPrefix("cancelled"), output)
        XCTAssertEqual(s.wire.imageCount, 0)
        s.check()
    }

    func testTypeTextCanResumeAfterTakeoverWhenForegroundMatchesEvenWithoutFocus() async {
        let s = await Scene()
        s.hands.holds = true
        s.eyes.token = nil
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("等待接管中的输入") { s.hands.isBusy }
        let targetStillMatches = await s.hands.targetIsStillThere()
        XCTAssertTrue(targetStillMatches, "接回只按前台和版本核对，不读焦点")
        s.hands.release()
        await s.wait("接着输入") { s.wire.continuations == 1 }
        let output = s.wire.output("c1")!
        XCTAssertTrue(output.contains("只发出了"), output)
        XCTAssertFalse(output.hasPrefix("cancelled"), output)
        XCTAssertEqual(s.eyes.focusTokenCalls, 0)
        XCTAssertEqual(s.wire.imageCount, 1)
        s.check()
    }

    func testTypeTextCancelsAfterTakeoverWhenForegroundChanges() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("等待接管中的输入") { s.hands.isBusy }
        var other = Scene.mail
        other.bundleID = "app.browser"
        other.appName = "浏览器"
        s.eyes.reading = other
        let targetStillMatches = await s.hands.targetIsStillThere()
        XCTAssertFalse(targetStillMatches, "前台变化时不能接着输入")
        s.hands.drop(.targetMoved, before: 1)
        await s.wait("前台变化后取消") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("cancelled"))
        XCTAssertEqual(s.eyes.focusTokenCalls, 0)
        XCTAssertEqual(s.wire.imageCount, 0)
        s.check()
    }

    func testTypeTextKeepsResultImageWhenAXReadingIsEmpty() async {
        let s = await Scene()
        s.eyes.readUIOverride = .empty
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("AX 空结果仍带结果图") { s.wire.continuations == 1 }
        let output = s.wire.output("c1")!
        XCTAssertTrue(output.contains("不代表应用已经写入"), output)
        XCTAssertTrue(output.contains("无足够的无障碍结构"), output)
        XCTAssertFalse(output.hasPrefix("failed"), output)
        XCTAssertFalse(output.hasPrefix("cancelled"), output)
        XCTAssertEqual(s.wire.imageCount, 1)
        s.check()
    }

    func testTypeTextReportsNewAllowedForegroundAfterInput() async {
        let s = await Scene()
        var other = Scene.mail
        other.appName = "浏览器"
        other.bundleID = "app.browser"
        other.windowTitle = "搜索"
        let otherReading = other
        s.hands.onFinish = { [eyes = s.eyes, otherReading] action in
            if case .type = action { eyes.reading = otherReading }
        }
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("前台变化仍如实报告") { s.wire.continuations == 1 }
        let output = s.wire.output("c1")!
        XCTAssertTrue(output.contains("只发出了"), output)
        XCTAssertTrue(output.contains("浏览器"), output)
        XCTAssertFalse(output.hasPrefix("failed"), output)
        XCTAssertFalse(output.hasPrefix("cancelled"), output)
        XCTAssertEqual(s.wire.imageCount, 1)
        s.check()
    }

    func testTypeTextDoesNotShareResultAfterForegroundBecomesBlocked() async {
        var preferences = Preferences()
        preferences.blockedApps.append(.init(bundleID: "app.private", name: "私密应用"))
        let s = await Scene(Scene.mail, preferences: preferences)
        let protectedReading = UIReading(appName: "私密应用", bundleID: "app.private", windowTitle: "保密页", elements: [
            UIElement(id: 99, role: "text", title: "绝不能传出的内容", frame: Box(10, 10, 100, 20))
        ])
        s.hands.onFinish = { [eyes = s.eyes, protectedReading] (action: BodyAction) in
            if case .type = action { eyes.reading = protectedReading }
        }
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "type_text", ["text": "hello"])
        await s.endRound()
        await s.wait("切到不看名单后完成回话") { s.wire.continuations == 1 }
        let output = s.wire.output("c1")!
        XCTAssertTrue(output.contains("只发出了"), output)
        XCTAssertTrue(output.contains("不看名单"), output)
        XCTAssertFalse(output.contains("绝不能传出的内容"), output)
        XCTAssertEqual(s.wire.imageCount, 0)
        s.check()
    }

    func testBlockedAppIsNeverReadOrTouched() async {
        var r = Scene.mail
        r.bundleID = "com.apple.Passwords"
        r.appName = "密码"
        let s = await Scene(r)
        await s.delegate("d1")
        await s.call("c1", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        let out = s.wire.output("c1")!
        XCTAssertTrue(out.contains("不看名单"))
        XCTAssertFalse(out.contains("收件人"))
        s.check()
    }

    // MARK: 打断

    func testRedelegationDropsTheOldAction() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }

        await s.conductor.speechStarted()
        XCTAssertTrue(s.hands.calls.contains("pause"))
        await s.delegate("d2", says: "不对，先填收件人")
        await s.conductor.speechEnded()
        await s.wait("旧调用都回了") { s.wire.unanswered.isEmpty }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("cancelled"))
        XCTAssertTrue(s.wire.output("c2")!.hasPrefix("cancelled"))
        XCTAssertTrue(s.hands.done.isEmpty, "旧动作一次都不该做成")
        XCTAssertEqual(s.wire.continuations, 0, "旧的那一轮不再继续")

        // 旧的那一轮晚到的调用，也不执行。
        await s.issue("c3", delegation: "d1", "press", ["id": 3, "summary": nil])
        XCTAssertTrue(s.wire.output("c3")!.hasPrefix("cancelled"))

        s.hands.holds = false
        await s.call("c4", "set_text", ["id": 2, "text": "王老师"])
        await s.endRound()
        await s.wait("新的继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.eyes.texts[2], "王老师")
        XCTAssertTrue(s.stage.note.wishes.contains("不对，先填收件人"))
        s.check()
    }

    func testAcknowledgementJustCarriesOn() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("嗯，好的。"))
        await s.conductor.speechEnded()
        let before = s.hands.calls.filter { $0 == "resume" }.count
        await s.wait("接着做") { s.hands.calls.filter { $0 == "resume" }.count > before }
        XCTAssertTrue(s.hands.isBusy)
        XCTAssertFalse(s.hands.calls.contains { $0.hasPrefix("drop") && $0 != "drop revised" })
        s.hands.release()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertFalse(s.wire.output("c1")!.hasPrefix("cancelled"))
        s.check()
    }

    func testChangeOfMindWithoutRedelegationIsForwarded() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("再抄送一份给李老师"))
        await s.conductor.speechEnded()
        await s.wait("带着原话继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("cancelled"))
        XCTAssertTrue(s.wire.messages.contains { $0.contains("再抄送一份给李老师") })
        XCTAssertTrue(s.hands.done.isEmpty)

        // 接着来的那一轮算新的，能执行。
        s.hands.holds = false
        await s.startRound()
        await s.call("c2", "read_ui", ["expand": nil])
        await s.call("c3", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("再继续") { s.wire.continuations == 2 }
        XCTAssertEqual(s.eyes.pressed, [1])
        s.check()
    }

    func testLateTranscriptIsStillHonoured() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.conductor.speechEnded()
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(s.hands.isBusy, "没听清就先接着做")
        await s.emit(.heard("改成发给李老师"))
        await s.wait("补发") { s.wire.messages.contains { $0.contains("改成发给李老师") } }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("cancelled"))
        s.check()
    }

    func testStopIsImmediateAndFinal() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("停"))
        XCTAssertFalse(s.hands.isBusy)
        XCTAssertTrue(s.hands.calls.contains("drop halted"))
        await s.wait("都回了") { s.wire.unanswered.isEmpty }
        XCTAssertEqual(s.wire.continuations, 1, "请后台走一轮收尾，不然下一句话转交不出来")
        XCTAssertEqual(s.stage.last?.mood, .stopped)

        // 停了以后，旧的那一轮再来什么都不执行。
        await s.startRound()
        await s.call("c3", "press", ["id": 1, "summary": nil])
        await s.endRound()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(s.wire.output("c3")!.hasPrefix("cancelled"))
        XCTAssertEqual(s.eyes.pressed, [])
        XCTAssertEqual(s.wire.continuations, 2, "它还想动，回了 cancelled 再让它收一次")
        XCTAssertEqual(s.stage.last?.mood, .stopped)

        // 新的转交来了才恢复。
        s.hands.holds = false
        await s.delegate("d2", says: "加个附件")
        await s.call("c4", "read_ui", ["expand": nil])
        await s.call("c5", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("恢复") { s.eyes.pressed == [1] }
        s.check()
    }

    func testReplayedEventsAreIgnored() async {
        let s = await Scene()
        await s.delegate("d1")
        let e = LiveMessage(eventID: "same", event: .backend(delegationID: "d1", .callReady(FunctionCall(callID: "c1", name: "press", arguments: "{\"id\":1,\"summary\":null}"))))
        s.wire.issued("c1")
        await s.conductor.receive(LiveMessage(eventID: "x", event: .backend(delegationID: "d1", .callReady(FunctionCall(callID: "c0", name: "read_ui", arguments: "{}")))))
        s.wire.issued("c0")
        await s.conductor.receive(e)
        await s.conductor.receive(e)
        // 同一个调用换了事件编号再来，也只做一次。
        await s.conductor.receive(LiveMessage(eventID: "other", event: e.event))
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.eyes.pressed, [1])
    }

    func testTypedRequestNeedsNoDelegation() async {
        let s = await Scene()
        await s.conductor.typed("加个附件")
        XCTAssertEqual(s.wire.messages, ["加个附件"])
        XCTAssertEqual(s.wire.continuations, 1)
        await s.startRound()
        await s.call("c1", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 2 }
        XCTAssertTrue(s.wire.output("c1")!.contains("目标：加个附件"))
        s.check()
    }

    // MARK: 真实会话里看到的（2026 年 12 月 27 日）

    /// 打字下指令时，服务器也会发一个转交编号。那是我们自己请来的，不是用户又说了话。
    func testOwnDelegationIsNotANewRequest() async {
        let s = await Scene()
        await s.delegate("d1", says: "加个附件")
        await s.endRound(text: "加好了。")
        await s.wait("第一件做完") { s.stage.last?.mood == .done }

        await s.conductor.typed("打开日历")
        await s.delegate("d2")
        await s.call("c1", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 2 }
        XCTAssertTrue(s.wire.output("c1")!.contains("目标：打开日历"))
        XCTAssertFalse(s.wire.output("c1")!.contains("加个附件"), "上一件事说过的话不能混进来")
        s.check()
    }

    /// 刚打完字就喊停：那个编号随后才到，不能因为它又动起来。
    func testStopRightAfterTypingStaysStopped() async {
        let s = await Scene()
        await s.conductor.typed("加个附件")
        await s.conductor.halt(because: "用户按了停")
        await s.delegate("d2")
        await s.call("c1", "press", ["id": 1, "summary": nil])
        await s.endRound()
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("cancelled"))
        XCTAssertEqual(s.eyes.pressed, [])
        XCTAssertEqual(s.wire.continuations, 2, "一次是打字下指令，一次是让后台收尾")
        XCTAssertEqual(s.stage.last?.mood, .stopped)
        s.check()
    }

    /// 等眼睛回话的时候用户改了主意：撤掉在先，动作在后，也不能做。
    func testChangeOfMindWhileLookingNeverRunsTheOldAction() async {
        for (name, args) in [("type_text", ["text": "旧的话"] as JSON),
                             ("keys", ["keys": ["escape"], "summary": nil]),
                             ("click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil]),
                             ("drag", ["x": 100, "y": 100, "to_x": 300, "to_y": 300])] {
            let s = await Scene()
            let once = Once()
            if name == "type_text" {
                s.hands.beforeCanType = { [conductor = s.conductor] in
                    guard once.first() else { return }
                    await conductor.halt(because: "用户按了停")
                }
            } else {
                s.eyes.beforeAnswering = { [conductor = s.conductor] in
                    guard once.first() else { return }
                    await conductor.halt(because: "用户按了停")
                }
            }
            await s.delegate("d1", says: "写一句")
            await s.call("c1", name, args)
            await s.endRound()
            await s.wait("回了") { s.wire.unanswered.isEmpty }
            try? await Task.sleep(nanoseconds: 60_000_000)
            XCTAssertEqual(s.hands.done, [], "\(name) 过期了还是做了")
            XCTAssertFalse(s.hands.calls.contains { $0.hasPrefix("paste") }, "\(name) 过期了还是贴了")
            XCTAssertTrue(s.wire.output("c1")?.hasPrefix("cancelled") ?? false, name)
            s.check()
        }
    }

    /// GPT-Live 会把“停”这句话也转交一次。不能因为它又动起来，浮窗也要一直是“停了”。
    func testDelegationOfTheWordStopDoesNotRestart() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("停"))
        await s.emit(.heard("。"))
        await s.conductor.speechEnded()
        await s.startRound()
        await s.endRound(text: "好，停下了。")

        await s.delegate("d2")
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.startRound()
        await s.endRound(text: "已经停了。")
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertTrue(s.wire.output("c2")!.hasPrefix("cancelled"))
        XCTAssertEqual(s.eyes.pressed, [])
        XCTAssertEqual(s.stage.last?.mood, .stopped)

        // 用户又说了新的，才重新开始。
        s.hands.holds = false
        await s.conductor.speechStarted()
        await s.delegate("d3", says: "还是加个附件吧")
        await s.conductor.speechEnded()
        await s.call("c3", "read_ui", ["expand": nil])
        await s.call("c4", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("恢复") { s.eyes.pressed == [1] }
        s.check()
    }

    /// 后台一直不肯收尾，也不能没完没了地陪它转。
    func testWindingDownGivesUpEventually() async {
        let s = await Scene()
        await s.delegate("d1", says: "加个附件")
        await s.conductor.halt(because: "用户按了停")
        for i in 0..<12 {
            await s.call("c\(i)", "press", ["id": 1, "summary": nil])
            await s.endRound()
            await s.startRound()
        }
        XCTAssertLessThanOrEqual(s.wire.continuations, 5)
        XCTAssertEqual(s.eyes.pressed, [])
        XCTAssertTrue(s.wire.unanswered.isEmpty)
        s.check()
    }

    /// 做到一半插的话，GPT-Live 的转交要排队，等手上的事做完才出来。话早就补发过了，算同一件事。
    func testQueuedDelegationContinuesTheSameTask() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "新建一条，写明天开会")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("改成后天开会"))
        await s.conductor.speechEnded()
        await s.wait("补发") { s.wire.continuations == 1 }

        s.hands.holds = false
        await s.startRound()
        await s.call("c2", "set_text", ["id": 2, "text": "后天开会"])
        await s.endRound()
        await s.wait("做了") { s.wire.continuations == 2 }
        await s.startRound()
        await s.endRound(text: "改好了。")
        XCTAssertNotEqual(s.stage.last?.mood, .done, "排队的那次还没来，先别说做完")
        let steps = s.stage.note.steps.count

        await s.delegate("d2")
        await s.call("c3", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("再继续") { s.wire.continuations == 3 }
        XCTAssertTrue(s.wire.output("c3")!.contains("目标：新建一条，写明天开会"), "便签接着用")
        XCTAssertGreaterThanOrEqual(s.stage.note.steps.count, steps, "做过的步骤不能丢，不然会重做")
        await s.startRound()
        await s.endRound(text: "已经是后天了。")
        await s.wait("做完") { s.stage.last?.mood == .done }
        XCTAssertFalse(s.stage.statuses.dropLast().contains { $0.mood == .done }, "中间不该闪一下“好了”")
        s.check()
    }

    /// 排队的那次一直没来，也要正常收尾。
    func testFinishesEvenIfTheQueuedDelegationNeverComes() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("改成发给李老师"))
        await s.conductor.speechEnded()
        await s.wait("补发") { s.wire.continuations == 1 }
        await s.startRound()
        await s.endRound(text: "改好了。")
        await s.wait("做完") { s.stage.last?.mood == .done }
        XCTAssertEqual(s.stage.last?.line, "改好了。")
        s.check()
    }

    /// 补发时带上现在的界面，后台不用先读一遍，能早半秒动手。
    func testForwardedWordsCarryTheScreen() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("先填收件人"))
        await s.conductor.speechEnded()
        await s.wait("补发") { s.wire.continuations == 1 }
        let m = s.wire.messages.last ?? ""
        XCTAssertTrue(m.contains("先填收件人") && m.contains("[2] textfield \"收件人\""), m)

        // 带过去的编号能直接用。
        s.hands.holds = false
        await s.startRound()
        await s.call("c2", "set_text", ["id": 2, "text": "王老师"])
        await s.endRound()
        await s.wait("填好") { s.eyes.texts[2] == "王老师" }
        s.check()
    }

    /// 不看名单里的应用在最前面时，补发的话里也不能带界面。
    func testForwardedWordsNeverLeakABlockedApp() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        var r = Scene.mail
        r.bundleID = "com.apple.Passwords"
        s.eyes.reading = r
        await s.conductor.speechStarted()
        await s.emit(.heard("先填收件人"))
        await s.conductor.speechEnded()
        await s.wait("补发") { s.wire.continuations == 1 }
        XCTAssertFalse(s.wire.messages.contains { $0.contains("[2]") })
        s.check()
    }

    /// 转写比说完晚一秒左右。字还在往外冒就不能下判断，不然补发的是半句话。
    func testWaitsForTheWholeSentence() async {
        let s = await Scene()
        s.hands.holds = true
        await s.delegate("d1", says: "加个附件")
        await s.call("c1", "click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil])
        await s.endRound()
        await s.wait("正在点") { s.hands.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("改成发给"))
        await s.conductor.speechEnded()
        for piece in ["李", "老", "师"] {
            try? await Task.sleep(nanoseconds: 25_000_000)
            await s.emit(.heard(piece))
        }
        await s.wait("补发") { s.wire.continuations == 1 }
        XCTAssertEqual(s.wire.messages.filter { $0.contains("改成发给") }.count, 1)
        XCTAssertTrue(s.wire.messages.last!.contains("“改成发给李老师”"), s.wire.messages.last!)
        s.check()
    }

    func testLeanStartsBeforeTheCallIsComplete() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.emit(.backend(delegationID: "d1", .callOpened(itemID: "i1", callID: "c1", name: "click")))
        await s.emit(.backend(delegationID: "d1", .argumentsDelta(itemID: "i1", delta: "{\"x\": 73")))
        await s.emit(.backend(delegationID: "d1", .argumentsDelta(itemID: "i1", delta: "0, \"y\": 115")))
        XCTAssertFalse(s.hands.calls.contains { $0.hasPrefix("lean") }, "数字还没写完")
        await s.emit(.backend(delegationID: "d1", .argumentsDelta(itemID: "i1", delta: ", \"button\"")))
        await s.wait("抢跑") { s.hands.calls.contains("lean 730,115") }
        XCTAssertTrue(s.hands.done.isEmpty, "只移动，不按")
    }

    func testStuckTaskRaisesEffort() async {
        let s = await Scene()
        await s.delegate("d1")
        await s.call("c0", "read_ui", ["expand": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        for i in 1...2 {
            await s.startRound()
            await s.call("k\(i)", "keys", ["keys": ["down"], "summary": nil])
            await s.endRound()
            await s.wait("继续 \(i)") { s.wire.continuations == i + 1 }
        }
        let update = s.wire.sent.first { $0["type"]?.string == "session.update" }
        XCTAssertEqual(update?["session"]?["delegation"]?["responses"]?["reasoning"]?["effort"]?.string, "medium")
        s.check()
    }

    /// 乱七八糟地打断：不管什么顺序，每个调用都恰好回一次，过期的动作不执行。
    // MARK: 终端和 Python

    func testScriptRunsRightAwayAndItsOutputGoesBack() async {
        let s = await Scene()
        s.backstage.answer = { _ in .finished(ScriptReport(output: "12\n", milliseconds: 8)) }
        await s.delegate("d1", says: "桌面上有几张图")
        await s.call("c1", "terminal", ["command": "ls ~/Desktop/*.png | wc -l", "doing": "数一下桌面上的图"])
        await s.call("c2", "python", ["code": "12 * 3", "doing": "算一下"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.backstage.finished, [Script(.terminal, "ls ~/Desktop/*.png | wc -l", doing: "数一下桌面上的图"),
                                              Script(.python, "12 * 3", doing: "算一下")])
        XCTAssertEqual(s.wire.output("c1"), "跑完了，用时 8 毫秒。输出：\n12")
        XCTAssertTrue(s.stage.statuses.contains(Status(.acting, "数一下桌面上的图")))
        XCTAssertEqual(s.stage.questions, [], "拿到就跑，不先问")
        XCTAssertEqual(s.stage.note.steps.map(\.text), ["数一下桌面上的图", "算一下"])
        XCTAssertEqual(s.hands.done, [], "不动鼠标键盘")
        s.check()
    }

    func testFailedScriptSaysWhyAndSkipsTheRest() async {
        let s = await Scene()
        s.backstage.answer = { _ in .finished(ScriptReport(output: "没有这个文件\n", status: 2, milliseconds: 8)) }
        await s.delegate("d1", says: "把合同发给他")
        await s.call("c1", "terminal", ["command": "cp a b", "doing": "复制合同"])
        await s.call("c2", "press", ["id": 1, "summary": nil])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.wire.output("c1"), "failed：退出码 2。输出：\n没有这个文件")
        XCTAssertTrue(s.wire.output("c2")!.hasPrefix("skipped"))
        XCTAssertEqual(s.eyes.pressed, [])
        // 便签里只记一句短的，不把整段输出抄进去。
        XCTAssertEqual(s.stage.note.steps.first?.remark, "退出码 2")
        s.check()
    }

    func testChangeOfMindStopsTheScript() async {
        let s = await Scene()
        s.backstage.holds = true
        await s.delegate("d1", says: "把下载里的图都转成 jpg")
        await s.call("c1", "terminal", ["command": "sips …", "doing": "转图片"])
        await s.endRound()
        await s.wait("跑起来") { s.backstage.isBusy }
        await s.conductor.speechStarted()
        XCTAssertEqual(s.backstage.calls.last, "pause", "一开口就冻住")
        await s.emit(.heard("只转今天的"))
        await s.conductor.speechEnded()
        await s.wait("补发") { s.wire.messages.contains { $0.contains("只转今天的") } }
        XCTAssertFalse(s.backstage.isBusy)
        XCTAssertEqual(s.backstage.finished, [])
        let said = s.wire.output("c1")!
        XCTAssertTrue(said.hasPrefix("cancelled") && said.contains("跑到一半停下了"), said)
        XCTAssertEqual(s.wire.continuations, 1)
        await s.wait("便签记下停在半路") { s.stage.note.steps.contains { $0.state == .cancelled && $0.text.contains("跑到一半") } }
        s.check()
    }

    func testStopKillsTheScript() async {
        let s = await Scene()
        s.backstage.holds = true
        await s.delegate("d1", says: "把下载里的图都转成 jpg")
        await s.call("c1", "terminal", ["command": "sips …", "doing": "转图片"])
        await s.call("c2", "terminal", ["command": "open .", "doing": "打开文件夹"])
        await s.endRound()
        await s.wait("跑起来") { s.backstage.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("停"))
        XCTAssertFalse(s.backstage.isBusy)
        XCTAssertEqual(s.backstage.started.count, 1, "排在后面的不许再跑")
        XCTAssertEqual(s.stage.last?.mood, .stopped)
        s.check()
    }

    func testAcknowledgementLetsTheScriptGoOn() async {
        let s = await Scene()
        s.backstage.holds = true
        await s.delegate("d1", says: "把下载里的图都转成 jpg")
        await s.call("c1", "terminal", ["command": "sips …", "doing": "转图片"])
        await s.endRound()
        await s.wait("跑起来") { s.backstage.isBusy }
        await s.conductor.speechStarted()
        await s.emit(.heard("嗯，好的。"))
        await s.conductor.speechEnded()
        await s.wait("放开") { s.backstage.calls.last == "resume" }
        XCTAssertTrue(s.backstage.isBusy, "应一声不该停掉它")
        s.backstage.release()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("跑完了"))
        s.check()
    }

    func testLongOutputIsTrimmed() async {
        let s = await Scene()
        s.backstage.answer = { _ in .finished(ScriptReport(output: "头" + String(repeating: "中", count: 50_000) + "尾", milliseconds: 8)) }
        await s.delegate("d1", says: "看看日志")
        await s.call("c1", "terminal", ["command": "cat log", "doing": "看日志"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        let said = s.wire.output("c1")!
        XCTAssertLessThan(said.count, 6200)
        XCTAssertTrue(said.contains("输出：\n头") && said.hasSuffix("尾") && said.contains("中间省掉 44002 个字"), String(said.suffix(40)))
        s.check()
    }

    /// 命令可能打开别的应用。不说一声，模型会照着旧界面接着点。
    func testTellsWhenTheFrontAppChanged() async {
        let s = await Scene()
        s.backstage.answer = { [eyes = s.eyes] _ in
            eyes.reading = UIReading(appName: "预览", bundleID: "com.apple.Preview", windowTitle: "合同.pdf", elements: [])
            return .finished(ScriptReport(milliseconds: 80))
        }
        await s.delegate("d1", says: "打开合同")
        await s.call("c1", "terminal", ["command": "open 合同.pdf", "doing": "打开合同"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.wire.output("c1"), "跑完了，用时 80 毫秒。现在最前面的是预览，要动界面先调 read_ui。没有输出。")
        s.check()
    }

    func testScriptsStillRunWhileABlockedAppIsInFront() async {
        var p = Preferences()
        p.blockedApps = [.init(bundleID: "app.mail", name: "信笺")]
        let s = await Scene(preferences: p)
        await s.delegate("d1", says: "磁盘还剩多少")
        await s.call("c1", "terminal", ["command": "df -h /", "doing": "看看磁盘"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertTrue(s.wire.output("c1")!.hasPrefix("跑完了"))
        s.check()
    }

    func testBadScriptCallsAreExplained() async {
        let s = await Scene()
        await s.delegate("d1", says: "算一下")
        await s.call("c1", "python", ["code": "", "doing": "算"])
        await s.endRound()
        await s.wait("继续") { s.wire.continuations == 1 }
        XCTAssertEqual(s.wire.output("c1"), "failed：python 缺少参数：code。")
        XCTAssertEqual(s.backstage.started, [])
        s.check()
    }

    func testRandomInterruptionsKeepTheBooksBalanced() async {
        var rng = SystemRandomNumberGenerator()
        for round in 0..<60 {
            let s = await Scene()
            s.eyes.afterPress[1] = Scene.changed("变了")
            s.hands.pace = 0.004
            var n = 0, d = 0
            await s.delegate("d0", says: "开始")
            for _ in 0..<14 {
                switch Int.random(in: 0..<9, using: &rng) {
                case 0...3:
                    n += 1
                    let args: [(String, JSON)] = [
                        ("press", ["id": 1, "summary": nil]), ("read_ui", ["expand": nil]), ("press", ["id": 3, "summary": nil]),
                        ("click", ["x": 730, "y": 115, "button": "left", "count": 1, "label": "附件", "summary": nil]),
                        ("keys", ["keys": ["down"], "summary": nil]),
                        ("terminal", ["command": "true", "doing": "跑一下"]), ("python", ["code": "1", "doing": "算一下"])
                    ]
                    let (name, a) = args.randomElement(using: &rng)!
                    await s.call("r\(round)c\(n)", name, a)
                case 4:
                    await s.endRound()
                    await s.startRound()
                case 5:
                    d += 1
                    await s.conductor.speechStarted()
                    await s.delegate("d\(d)", says: "换一个")
                    await s.conductor.speechEnded()
                case 6:
                    await s.conductor.speechStarted()
                    await s.emit(.heard(["嗯", "停", "再改一下标题", "等一下", "可以"].randomElement(using: &rng)!))
                    await s.conductor.speechEnded()
                case 7:
                    if let q = s.stage.questions.last { await s.conductor.answer(questionID: q.id, yes: Bool.random(using: &rng)) }
                default:
                    try? await Task.sleep(nanoseconds: UInt64.random(in: 1_000_000...20_000_000, using: &rng))
                }
            }
            await s.endRound()
            // 还挂着问题的话，喊停收尾。
            await s.conductor.halt(because: "收尾")
            await s.wait("第 \(round) 轮的调用都回了，还差 \(s.wire.unanswered)") { s.wire.unanswered.isEmpty }
            XCTAssertEqual(s.wire.violations, [], "第 \(round) 轮")
            if !s.wire.violations.isEmpty { return }
        }
    }
}

/// 只有第一次返回 true。
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

/// 浮窗上写什么，照设计稿第 3 张。
final class FloatFaceTests: XCTestCase {
    func testWordsMatchTheDesign() {
        let want: [(Status.Mood, String, String, RibbonMood)] = [
            (.idle, "在这儿", "停", .idle), (.listening, "在听", "停", .listening), (.thinking, "在想", "停", .thinking),
            (.acting, "在做", "停", .acting), (.yielded, "让给你了", "停", .yielded), (.asking, "等你点头", "停", .asking),
            (.stopped, "停了", "接着做", .stopped), (.done, "好了", "停", .done), (.offline, "断开了", "收工", .stopped),
            (.unable, "做不了", "停", .stopped)
        ]
        for (mood, tag, button, ribbon) in want {
            XCTAssertEqual(mood.tag, tag)
            XCTAssertEqual(mood.button.title, button)
            XCTAssertEqual(mood.ribbon, ribbon)
        }
    }

    /// 绷直不动的几种，浮窗画完就该歇着，别白白费电。
    func testOnlyLivelyMoodsKeepDrawing() {
        XCTAssertEqual([Status.Mood.idle, .listening, .thinking, .acting, .done].filter { !$0.ribbonMoves }, [])
        XCTAssertEqual([Status.Mood.yielded, .asking, .stopped, .offline, .unable].filter(\.ribbonMoves), [])
    }
}
