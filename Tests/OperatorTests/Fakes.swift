import Foundation
import XCTest
@testable import LimberCore
@testable import LimberOperator

/// 假的手：记下做过什么，做一件事要花一点时间，中途能被撤掉。
final class FakeHands: Hands, @unchecked Sendable {
    private let lock = NSLock()
    private var _done: [BodyAction] = []
    private var _calls: [String] = []
    private var active: (id: Int, action: BodyAction, reply: CheckedContinuation<BodyOutcome, Never>)?
    private var serial = 0
    private var oldest = 0
    private weak var inspector: Inspector?
    /// 做一件事要多久。
    var pace = 0.01
    /// 为真时做到一半就停住，等测试放行。
    var holds = false
    /// canType 回话前运行，用来制造 await 期间的版本变化。
    var beforeCanType: (@Sendable () async -> Void)?
    /// 动作完成时运行，方便改假前台。
    var onFinish: (@Sendable (BodyAction) -> Void)?

    var done: [BodyAction] { lock.withLock { _done } }
    var calls: [String] { lock.withLock { _calls } }
    var isBusy: Bool { lock.withLock { active != nil } }
    func log(_ s: String) { lock.withLock { _calls.append(s) } }

    func perform(_ action: BodyAction, revision: Int) async -> BodyOutcome {
        guard lock.withLock({ revision >= oldest }) else { return .cancelled(.revised, BodyReport()) }
        return await withCheckedContinuation { k in
            let id: Int = lock.withLock {
                precondition(active == nil, "一次只能交一件")
                serial += 1
                active = (serial, action, k)
                return serial
            }
            if !holds { finishLater(id) }
        }
    }

    private func finishLater(_ id: Int) {
        Task {
            try? await Task.sleep(nanoseconds: UInt64(pace * 1e9))
            self.finish(id)
        }
    }

    private func finish(_ id: Int) {
        let job = lock.withLock { () -> (BodyAction, CheckedContinuation<BodyOutcome, Never>)? in
            guard let a = active, a.id == id else { return nil }
            active = nil
            _done.append(a.action)
            return (a.action, a.reply)
        }
        guard let job else { return }
        var r = BodyReport()
        r.endedAt = 0.2
        if case .click(let p, _, _, _) = job.0 { r.presses = [PathPoint(time: 0.1, position: p)] }
        if case .type(let text) = job.0 { r.typed = text.count }
        onFinish?(job.0)
        job.1.resume(returning: .done(r))
    }

    func release() { if let id = lock.withLock({ active?.id }) { finish(id) } }

    func paste(_ text: String, revision: Int) async -> BodyOutcome {
        guard lock.withLock({ revision >= oldest }) else { return .cancelled(.revised, BodyReport()) }
        log("paste \(text)")
        onFinish?(.paste)
        return .done(BodyReport())
    }
    func canType(_ text: String) async -> Bool {
        await beforeCanType?()
        return text.unicodeScalars.allSatisfy(\.isASCII) && text.count <= 200
    }
    func lean(toward point: Vec, width: Double) { log("lean \(Int(point.x)),\(Int(point.y))") }
    func tap() { log("tap") }
    func pause() { log("pause") }
    func resume() { log("resume") }
    func rest() { log("rest") }
    func waitWhileUserWorks() async {}
    func setInspector(_ inspector: Inspector) { self.inspector = inspector }
    func targetIsStillThere() async -> Bool { await inspector?.targetIsStillThere() ?? true }

    func drop(_ reason: CancelReason, before revision: Int) {
        log("drop \(reason.rawValue)")
        let k = lock.withLock { () -> CheckedContinuation<BodyOutcome, Never>? in
            oldest = max(oldest, revision)
            defer { active = nil }
            return active?.reply
        }
        k?.resume(returning: .cancelled(reason, BodyReport()))
    }
}

/// 假的眼睛：界面由测试摆，按下之后可以变成另一个样子。
final class FakeEyes: Eyes, @unchecked Sendable {
    private let lock = NSLock()
    private var _reading: UIReading
    private var _pressed: [Int] = []
    private var _texts: [Int: String] = [:]
    var afterPress: [Int: UIReading] = [:]
    var ours: Box?
    var setTextSucceeds = true
    private var oursCheckCount = 0
    private var becomeOursAtCheck: Int?
    private var ownWindowAfterPress = false
    var token: String? = "f"
    var readUIOverride: UIReading?
    var lookResult: Shot? = Shot(data: Data([3]), mime: "image/png", width: 10, height: 10)
    private var _focusTokenCalls = 0
    /// 眼睛回话之前先等它。用来试“等眼睛的时候用户改了主意”。
    var beforeAnswering: (@Sendable () async -> Void)?
    let screen = Box(0, 0, 1512, 982)
    private let start = Date()

    init(_ r: UIReading) { _reading = r }
    var reading: UIReading {
        get { lock.withLock { _reading } }
        set { lock.withLock { _reading = newValue } }
    }
    var pressed: [Int] { lock.withLock { _pressed } }
    var texts: [Int: String] { lock.withLock { _texts } }
    var focusTokenCalls: Int { lock.withLock { _focusTokenCalls } }

    func becomeOurs(afterCheck count: Int) {
        lock.withLock { becomeOursAtCheck = count }
    }

    func becomeOursAfterPress() {
        lock.withLock { ownWindowAfterPress = true }
    }

    func frontApp() async -> (name: String, bundleID: String) { (reading.appName, reading.bundleID) }
    func readUI(expand: Int?) async -> UIReading { readUIOverride ?? reading }
    func check(_ seen: UIElement) async -> ElementCheck { ElementCheck.compare(seen, reading.element(seen.id)) }
    func element(at point: Vec) async -> UIElement? {
        await beforeAnswering?()
        return reading.elements.last { $0.frame.contains(point) }
    }
    func press(_ id: Int) async -> Bool {
        lock.withLock {
            _pressed.append(id)
            if let r = afterPress[id] { _reading = r }
            if ownWindowAfterPress { ours = screen }
        }
        return true
    }
    func setText(_ id: Int, _ text: String) async -> Bool {
        guard setTextSucceeds else { return false }
        lock.withLock {
            _texts[id] = text
            if let i = _reading.elements.firstIndex(where: { $0.id == id }) { _reading.elements[i].value = text }
        }
        return true
    }
    func focus(_ id: Int) async -> Bool { true }
    func focusToken() async -> String? {
        lock.withLock { _focusTokenCalls += 1 }
        await beforeAnswering?()
        return token
    }
    func openApp(_ name: String) async -> Result<String, ToolRequest.Problem> { .success(name) }
    func settle(since start: Double) async -> StillnessTracker.Verdict { .still }
    func changedOnScreen(since start: Double) async -> Bool { false }
    func pictures(for report: BodyReport) async -> [Shot] {
        [Shot(data: Data([1]), mime: "image/png", width: 10, height: 10), Shot(data: Data([2]), mime: "image/png", width: 10, height: 10)]
    }
    func look(_ region: Box?) async -> Shot? { lookResult }
    func isOurs(_ point: Vec) async -> Bool {
        lock.withLock {
            oursCheckCount += 1
            if let becomeOursAtCheck, oursCheckCount >= becomeOursAtCheck { ours = screen }
            return ours?.contains(point) ?? false
        }
    }
    func now() -> Double { Date().timeIntervalSince(start) }
}

/// 假的幕后：记下跑过什么。可以让它跑到一半停住，等测试放行。
final class FakeBackstage: Backstage, @unchecked Sendable {
    private let lock = NSLock()
    private var _started: [Script] = []
    private var _finished: [Script] = []
    private var _calls: [String] = []
    private var oldest = 0
    private var active: (script: Script, reply: CheckedContinuation<ScriptOutcome, Never>)?
    var holds = false
    /// 跑完给什么结果。
    var answer: (Script) -> ScriptOutcome = { _ in .finished(ScriptReport(output: "好\n", milliseconds: 5)) }

    var started: [Script] { lock.withLock { _started } }
    var finished: [Script] { lock.withLock { _finished } }
    var calls: [String] { lock.withLock { _calls } }
    var isBusy: Bool { lock.withLock { active != nil } }

    func run(_ script: Script, revision: Int) async -> ScriptOutcome {
        guard lock.withLock({ revision >= oldest }) else { return .cancelled }
        return await withCheckedContinuation { k in
            lock.withLock {
                precondition(active == nil, "一次只能交一段")
                _started.append(script)
                active = (script, k)
            }
            if !holds { release() }
        }
    }

    func release() {
        let job = lock.withLock { () -> (script: Script, reply: CheckedContinuation<ScriptOutcome, Never>)? in
            defer { active = nil }
            if let active { _finished.append(active.script) }
            return active
        }
        if let job { job.reply.resume(returning: answer(job.script)) }
    }

    func pause() { lock.withLock { _calls.append("pause") } }
    func resume() { lock.withLock { _calls.append("resume") } }
    func drop(before revision: Int) {
        let job = lock.withLock { () -> CheckedContinuation<ScriptOutcome, Never>? in
            _calls.append("drop")
            oldest = max(oldest, revision)
            defer { active = nil }
            return active?.reply
        }
        job?.resume(returning: .cancelled)
    }
}

/// 假的云端：收下发来的命令，也顺手查规矩——每个调用只能回一次，全回完才能请模型继续。
final class FakeWire: Wire, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [JSON] = []
    private var open: Set<String> = []
    private var _violations: [String] = []

    var sent: [JSON] { lock.withLock { _sent } }
    var violations: [String] { lock.withLock { _violations } }
    var unanswered: Set<String> { lock.withLock { open } }

    func issued(_ call: String) { lock.withLock { _ = open.insert(call) } }

    func send(_ command: JSON) {
        lock.withLock {
            _sent.append(command)
            switch command["type"]?.string {
            case "response.item.create":
                if let id = command["item"]?["call_id"]?.string, open.remove(id) == nil { _violations.append("多回了一次 \(id)") }
            case "response.create":
                if !open.isEmpty { _violations.append("还有 \(open.sorted()) 没回就请模型继续") }
            default: break
            }
        }
    }

    func output(_ call: String) -> String? {
        sent.first { $0["item"]?["call_id"]?.string == call }?["item"]?["output"]?.string
    }
    var continuations: Int { sent.filter { $0["type"]?.string == "response.create" }.count }
    var messages: [String] {
        sent.compactMap { $0["item"]?["role"]?.string == "user" ? $0["item"]?["content"]?.array?.first?["text"]?.string : nil }
    }
    var instructions: [String] {
        sent.compactMap { $0["type"]?.string == "session.instructions.append" ? $0["content"]?.string : nil }
    }
    var imageCount: Int {
        sent.reduce(0) { $0 + ($1["item"]?["content"]?.array?.filter { $0["type"]?.string == "input_image" }.count ?? 0) }
    }
}

final class FakeStage: Stage, @unchecked Sendable {
    private let lock = NSLock()
    private var _statuses: [Status] = []
    private var _questions: [Question] = []
    private var _note = TaskNote()
    var statuses: [Status] { lock.withLock { _statuses } }
    var last: Status? { statuses.last }
    var questions: [Question] { lock.withLock { _questions } }
    var note: TaskNote { lock.withLock { _note } }
    func show(_ status: Status) { lock.withLock { _statuses.append(status) } }
    func update(note: TaskNote) { lock.withLock { _note = note } }
    func ask(_ question: Question) { lock.withLock { _questions.append(question) } }
    func withdraw(questionID: Int) {}
}

/// 一整套，加上一个会按剧本出牌的假模型。
final class Scene {
    let hands = FakeHands()
    let eyes: FakeEyes
    let backstage = FakeBackstage()
    let wire = FakeWire()
    let stage = FakeStage()
    let log = EventLog(url: nil)
    let conductor: Conductor
    private var round = 0
    private var event = 0
    private var delegation: String?
    private var response = ""

    init(_ reading: UIReading = Scene.mail, preferences: Preferences = Preferences()) async {
        eyes = FakeEyes(reading)
        var timing = Conductor.Timing()
        timing.decide = 0.06
        timing.quiet = 0.04
        timing.echo = 0.15
        conductor = Conductor(hands: hands, eyes: eyes, backstage: backstage, wire: wire, stage: stage, log: log, preferences: preferences, timing: timing)
        await conductor.activate()
    }

    static let mail = UIReading(appName: "信笺", bundleID: "app.mail", windowTitle: "新邮件", elements: [
        UIElement(id: 1, role: "button", title: "附件", frame: Box(700, 100, 60, 30), canPress: true),
        UIElement(id: 2, role: "textfield", title: "收件人", value: "", frame: Box(700, 150, 400, 30), canSetValue: true),
        UIElement(id: 3, role: "button", title: "发送", frame: Box(1200, 100, 80, 30), canPress: true),
        UIElement(id: 4, role: "textfield", title: "密码", frame: Box(700, 200, 400, 30), isSecure: true, canSetValue: true)
    ])

    static func changed(_ note: String) -> UIReading {
        var r = mail
        r.elements.append(UIElement(id: 90 + note.count, role: "text", title: note, frame: Box(10, 10, 100, 20)))
        return r
    }

    func emit(_ e: LiveEvent) async {
        event += 1
        await conductor.receive(LiveMessage(eventID: "e\(event)", event: e))
    }

    func delegate(_ id: String, says words: String = "") async {
        if !words.isEmpty { await emit(.heard(words)) }
        delegation = id
        await emit(.delegated(id: id, responseID: nil))
        await startRound()
    }

    func startRound() async {
        round += 1
        response = "r\(round)"
        await emit(.backend(delegationID: delegation, .roundStarted(responseID: response)))
    }

    func call(_ id: String, _ name: String, _ args: JSON) async {
        await issue(id, delegation: delegation, name, args)
    }

    /// 云端发出调用和本地收到它，在这里当成同一瞬间，不然会误报。
    func issue(_ id: String, delegation: String?, _ name: String, _ args: JSON) async {
        event += 1
        let m = LiveMessage(eventID: "e\(event)", event: .backend(delegationID: delegation, .callReady(FunctionCall(callID: id, name: name, arguments: args.text))))
        await conductor.receive(m) { [wire] in wire.issued(id) }
    }

    func endRound(text: String? = nil) async {
        if let text { await emit(.backend(delegationID: delegation, .text(text))) }
        await emit(.backend(delegationID: delegation, .roundEnded(responseID: response, ok: true, usage: nil, problem: nil)))
    }

    func wait(_ what: String, _ limit: Double = 3, file: StaticString = #filePath, line: UInt = #line, _ ok: () -> Bool) async {
        let end = Date().addingTimeInterval(limit)
        while !ok(), Date() < end { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(ok(), "等不到：\(what)", file: file, line: line)
    }

    func check(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(wire.violations, [], file: file, line: line)
    }
}

extension Conductor {
    func receive(_ m: LiveMessage, after mark: @Sendable () -> Void) {
        mark()
        receive(m)
    }
}
