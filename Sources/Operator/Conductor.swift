import Foundation
import LimberCore

/// 任务管家：收工具调用、核对版本、交给身体执行、把结果打包回去；也掌管打断。
///
/// 托管模式里，后台模型已经开始的那一轮停不掉。所以停手全靠这里：过期的动作一律不执行，但每个调用都要回一条。
///
/// 是个 actor，但每次 `await` 都可能插进别的事。凡是等过之后要接着用的状态，都重新核对版本号。
public actor Conductor {

    public struct Timing: Sendable {
        /// 用户停嘴后等多久再判断是应一声还是改主意，单位是秒。
        /// 实测转写的最后一个字比说完晚 0.74 到 1.12 秒，等短了会拿半句话去补发。
        public var decide = 1.150
        /// 转写要停这么久没有新字，才算听全了。
        public var quiet = 0.150
        /// 做到一半插的话，GPT-Live 的转交要排队，等手上的事做完 0.2 秒左右才出来。多等一会儿再说做完。
        public var echo = 0.600
        /// 补发时想带上现在的界面，最多等这么久。
        public var glance = 0.250
        public init() {}
    }

    private let hands: Hands
    private let eyes: Eyes
    private let backstage: Backstage
    private let wire: Wire
    private let stage: Stage
    private let log: EventLog
    private var timing: Timing

    private var risk: RiskPolicy
    private var isBlocked: @Sendable (String) -> Bool
    private var effort: Preferences.Effort
    private var onUsage: @Sendable (TokenUsage) -> Void = { _ in }

    private var book = DelegationBook()
    private var events = Deduper()
    private var note = TaskNote()

    private struct Ticket: Sendable {
        var call: FunctionCall
        var revision: Int
    }

    /// 正在做的这一件，核对目标和焦点时要用。
    ///
    /// 往里写之前要先等到值：`running?.focus = await …` 会一边等一边占着它，这时别处一读就崩。
    private struct Running {
        var ticket: Ticket
        var element: UIElement?
        var point: Vec?
        var front: String
        var window: String
        var focus: String?
        var cancellationReason: EventLog.CancellationReason?
        /// 已经在幕后跑起来的代码。停掉它，做过的不会退回去。
        var script: Script?
    }

    private var queue: [Ticket] = []
    private var running: Running?
    private var stopLogReason: EventLog.CancellationReason?
    /// 模型见过的界面，算差异和核对编号都靠它。
    private var seen = UIReading.empty
    private var known: [Int: UIElement] = [:]
    private var pictures: [JSON] = []
    private var pendingWords: String?
    /// 跟着补发的话一起带过去的界面。
    private var pendingScreen: String?
    /// 正在读界面，读完再请后台继续。
    private var isGlancing = false
    private var failedThisRound = false
    private var fruitless = 0
    private var effortRaised = false
    /// 上一件事做完了。下一次转交就算新任务，便签从头写。
    private var taskIsOver = true
    /// 后台模型最后说的话，做完时显示在浮窗上。
    private var lastWords = ""

    private var openCalls: [String: (name: String, partial: PartialArguments, leaned: Bool)] = [:]

    private struct Speech {
        var isTalking = false
        var text = ""
        /// 这段话已经有着落了：转交了、补发了，或者判断过是应一声。
        var isSettled = true
        var decided = false
        /// 判断时听到的是什么。晚到的如果只是标点，不用再判断一遍。
        var judged = ""
        /// 最近一个字是什么时候来的。
        var heardAt = -Double.infinity
        /// 已经由本地补发了。GPT-Live 排着队的那次转交，说的还是这件事。
        var wasForwarded = false
        var serial = 0
    }

    private var speech = Speech()

    private var question: Question?
    private var answer: CheckedContinuation<Bool?, Never>?
    private var questionCount = 0

    public init(hands: Hands, eyes: Eyes, backstage: Backstage, wire: Wire, stage: Stage, log: EventLog, preferences: Preferences,
                timing: Timing = Timing()) {
        self.hands = hands
        self.eyes = eyes
        self.backstage = backstage
        self.wire = wire
        self.stage = stage
        self.log = log
        self.timing = timing
        risk = preferences.risk
        effort = preferences.effort
        let blocked = Set(preferences.blockedApps.map(\.bundleID))
        isBlocked = { blocked.contains($0) }
    }

    public func activate(onUsage: @escaping @Sendable (TokenUsage) -> Void = { _ in }) {
        self.onUsage = onUsage
        hands.setInspector(self)
        stage.show(Status(.idle, "说一声就动手"))
    }

    public func apply(_ p: Preferences) {
        risk = p.risk
        effort = p.effort
        effortRaised = false
        let blocked = Set(p.blockedApps.map(\.bundleID))
        isBlocked = { blocked.contains($0) }
    }

    // MARK: 会话事件

    public func receive(_ message: LiveMessage) {
        guard events.isNew(message.eventID) else { return }
        switch message.event {
        case .delegated(let id, let response):
            delegated(id, response: response)
        case .backend(let delegation, let event):
            backend(event, delegation: delegation)
        case .heard(let delta):
            heard(delta)
        case .failure(let code, let text, let param):
            log.write(.problem, [.init("code", .string(code)), .init("message", .string(text)), .init("param", param.map(JSON.string) ?? .null)])
        case .started, .closed, .said, .dozed, .woke, .other:
            break
        }
    }

    private func delegated(_ id: String, response: String?) {
        // 打字和补发是我们自己请后台开始的，服务器照样会发一个编号过来，不算用户又说了话。
        guard !book.adopts(id, responseID: response) else { return log.write(.note, "认下自己发起的转交") }
        // 停了以后没有新的话，那这次转交说的就是“停”，或者停之前的旧话。不能因为它又动起来。
        if book.isHalted, [.empty, .stop, .backchannel].contains(Utterance.kind(of: speech.text)) {
            book.turnsAway(id, responseID: response)
            return log.write(.note, "停了，这次转交不算")
        }
        let stale = book.delegated(id, responseID: response)
        log.write(.delegated, [.init("id", .string(id)), .init("revision", .number(Double(book.revision)))])
        discard(stale, reason: "用户有新的要求，这个动作作废。")
        let words = speech.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if speech.wasForwarded {
            // 做到一半插的话，它的转交要排队，等手上的事做完才出来。话早就补发过了，
            // 便签和步骤接着用，后台才知道哪些已经做过。
            speech.wasForwarded = false
            taskIsOver = false
            note.wish(words)
        } else {
            startNoteIfNeeded(words)
        }
        speech.isSettled = true
        forgetPending()
        goOn()
        failedThisRound = false
        show(.thinking, words.isEmpty ? "看看怎么做" : "“\(words)”")
    }

    private func forgetPending() {
        pendingWords = nil
        pendingScreen = nil
        isGlancing = false
    }

    /// 上一件事做完了才算新任务，否则算中途的补充。
    private func startNoteIfNeeded(_ words: String) {
        if taskIsOver || note.isEmpty {
            note = TaskNote()
            note.goal = words
            taskIsOver = false
            fruitless = 0
            if effortRaised {
                effortRaised = false
                setEffort(effort)
            }
        } else if !words.isEmpty {
            note.wish(words)
        }
        stage.update(note: note)
    }

    private func setEffort(_ e: Preferences.Effort) {
        wire.send(LiveCommand.updateBackend([.init("reasoning", ["effort": .string(e.rawValue)])]))
    }

    private func backend(_ event: BackendEvent, delegation: String?) {
        switch event {
        case .roundStarted(let id):
            book.roundStarted(delegation: delegation, responseID: id)
        case .callOpened(let item, _, let name):
            if ["click", "drag", "scroll"].contains(name) { openCalls[item] = (name, PartialArguments(), false) }
        case .argumentsDelta(let item, let delta):
            leanEarly(item, delta)
        case .callReady(let call):
            if let item = call.itemID { openCalls[item] = nil }
            ready(call, delegation: delegation)
        case .text(let t):
            log.write(.note, [.init("backendText", .string(t))])
            lastWords = t
        case .roundEnded(let id, let ok, let usage, let problem):
            if let usage {
                onUsage(usage)
                log.write(.usage, [.init("input", .number(Double(usage.input))), .init("cached", .number(Double(usage.cached))),
                                   .init("output", .number(Double(usage.output)))])
            }
            if !ok { log.write(.problem, "后台这一轮没有正常结束：\(problem ?? "没说原因")") }
            book.roundEnded(delegation: delegation, responseID: id)
            continueIfReady()
            finishTaskIfDone(ok: ok, problem: problem)
        case .other:
            break
        }
    }

    /// 坐标一到就让身体先往那边滑。只在前面没有别的动作时才抢，免得鼠标乱跑。
    private func leanEarly(_ item: String, _ delta: String) {
        guard var entry = openCalls[item] else { return }
        entry.partial.add(delta)
        defer { openCalls[item] = entry }
        guard !entry.leaned, queue.isEmpty, running == nil, question == nil, !book.isHalted, !failedThisRound,
              speech.isSettled, let p = entry.partial.point(), eyes.screen.contains(p) else { return }
        entry.leaned = true
        let revision = book.revision
        Task {
            guard await self.mayLean(toward: p, revision: revision) else { return }
            self.hands.lean(toward: p, width: 32)
        }
    }

    private func mayLean(toward p: Vec, revision: Int) async -> Bool {
        let front = await eyes.frontApp()
        let ours = await eyes.isOurs(p)
        return !isBlocked(front.bundleID) && !ours && revision == book.revision && running == nil && question == nil
    }

    private func ready(_ call: FunctionCall, delegation: String?) {
        switch book.callReady(delegation: delegation, callID: call.callID) {
        case .duplicate:
            return
        case .stale:
            let reason = currentCancellationReason()
            log.write(.callCancelled, [.init("call", .string(call.name)), .init("reason", .string(reason.rawValue))])
            reply(call.callID, book.isHalted ? "cancelled：用户叫停了。不要再调工具，用一句话收尾。" : "cancelled：用户有新的要求，这个动作没有执行。")
        case .run(let revision):
            log.write(.callReady, [.init("call", .string(call.name)), .init("revision", .number(Double(revision)))])
            queue.append(Ticket(call: call, revision: revision))
            pump()
        }
    }

    // MARK: 按顺序执行

    private func pump() {
        guard running == nil, !queue.isEmpty else { return }
        let t = queue.removeFirst()
        running = Running(ticket: t, front: seen.bundleID, window: seen.windowTitle)
        Task {
            await self.execute(t)
            self.finished()
        }
    }

    private func finished() {
        running = nil
        pump()
        if queue.isEmpty, running == nil { continueIfReady() }
    }

    private func isFresh(_ t: Ticket) -> Bool { t.revision == book.revision && !book.isHalted }

    private func execute(_ t: Ticket) async {
        guard isFresh(t) else { return cancel(t, t.call.name) }
        guard !failedThisRound else {
            return reply(t.call.callID, "skipped：前一个动作没成，这个没有执行。")
        }
        switch ToolRequest.parse(t.call) {
        case .failure(let p):
            fail(t, p.text, reason: .invalidCall)
        case .success(let request):
            // 便签和切换应用不碰当前窗口，不看名单也能做。
            let front = await eyes.frontApp()
            guard isFresh(t) else { return cancel(t, t.call.name) }
            if isBlocked(front.bundleID), request.touchesFrontWindow {
                show(.unable, "\(front.name)在不看名单里")
                return fail(t, "最前面的\(front.name)在用户的不看名单里，不能看也不能操作。换别的办法，或者请用户自己来。",
                            reason: .blockedApplication)
            }
            running?.front = front.bundleID
            await run(request, t)
        }
    }

    private func run(_ request: ToolRequest, _ t: Ticket) async {
        switch request {
        case .updatePlan(let goal, let now, let next):
            if let goal { note.goal = goal }
            note.now = now
            note.next = next
            stage.update(note: note)
            reply(t.call.callID, "记下了。")

        case .readUI(let expand):
            show(.thinking, "看一眼屏幕")
            let r = await eyes.readUI(expand: expand)
            remember(r, merging: expand != nil)
            reply(t.call.callID, [note.text, r.text].filter { !$0.isEmpty }.joined(separator: "\n\n"))

        case .look(let region):
            show(.thinking, region == nil ? "看一眼屏幕" : "凑近看看")
            guard let p = await eyes.look(region) else { return fail(t, "截不到画面。", reason: .screenshotUnavailable) }
            let about = region.map { "这块区域的放大图，左上角是 (\(Int($0.x)),\(Int($0.y)))，宽 \(Int($0.w)) 高 \(Int($0.h)) 个点，图是 \(p.width)×\(p.height) 像素。" }
                ?? "整个屏幕，图上的位置就是点击要用的坐标。"
            reply(t.call.callID, "图在后面。", pictures: [p], caption: about)

        case .openApp(let name):
            await openApp(name, t)
        case .press(let id, let summary):
            await press(id, summary: summary, t)
        case .setText(let id, let text):
            await setText(id, text, t)
        case .click(let p, let button, let count, let label, let summary):
            await click(at: p, button: button, count: count, label: label, summary: summary, t)
        case .drag(let from, let to):
            await drag(from: from, to: to, t)
        case .scroll(let p, let dx, let dy):
            await scroll(at: p, dx: dx, dy: dy, t)
        case .typeText(let text):
            await type(text, t)
        case .keys(let chords, let summary):
            await keys(chords, summary: summary, t)
        case .run(let script):
            await runScript(script, t)
        }
    }

    // MARK: 幕后跑代码

    /// 拿到就跑，不先问用户。这是用户定的：终端和 Python 的保护以后再做。
    private func runScript(_ script: Script, _ t: Ticket) async {
        guard isFresh(t) else { return cancel(t, script.title) }
        let front = running?.front
        running?.script = script
        show(.acting, script.title)
        let began = eyes.now()
        log.write(.actionStart, [.init("what", .string(script.language.rawValue)), .init("code", .string(String(script.code.prefix(500)))),
                                 .init("revision", .number(Double(t.revision)))])
        let outcome = await backstage.run(script, revision: t.revision)
        running?.script = nil

        func told(_ r: ScriptReport) -> String {
            let text = ScriptOutput.trim(r.output)
            return (r.forgot ? "Python 重新开过，之前的变量没了。" : "") + (text.isEmpty ? "没有输出。" : "输出：\n\(text)")
        }
        switch outcome {
        case .finished(let r) where r.status == 0:
            // 命令可能打开或切换了应用。不说一声，模型会照着旧界面接着点。
            let now = await eyes.frontApp()
            let moved = now.bundleID == front ? "" : "现在最前面的是\(now.name)，要动界面先调 read_ui。"
            fruitless = 0
            record(script.title, since: began, remark: nil, call: t.call.name)
            guard isFresh(t) else {
                return reply(t.call.callID, "cancelled：\(script.title)之后用户有了新的要求。这一步已经做了。")
            }
            reply(t.call.callID, "跑完了，用时 \(r.milliseconds) 毫秒。\(moved)\(told(r))")
        case .finished(let r):
            fail(t, "退出码 \(r.status)。\(told(r))", step: script.title, remark: "退出码 \(r.status)", reason: .scriptFailed)
        case .timedOut(let r):
            fail(t, "跑了 \(r.milliseconds / 1000) 秒还没完，停掉了。做过的不会退回去。\(told(r))",
                 step: script.title, remark: "太久没完，停掉了", reason: .scriptTimedOut)
        case .unavailable(let why):
            fail(t, why, step: script.title, reason: .scriptUnavailable)
        case .cancelled:
            cancel(t, "\(script.title)，跑到一半停下，做过的不会退回去")
        }
    }

    // MARK: 直接按元素

    /// 执行前重新核对角色、标题和位置，对不上就不硬点。
    private func verify(_ id: Int, _ t: Ticket) async -> UIElement? {
        guard let e = known[id] else {
            fail(t, "没有编号 [\(id)] 这个元素，先调 read_ui。", reason: .elementNotFound)
            return nil
        }
        let result = await eyes.check(e)
        guard isFresh(t) else {
            cancel(t, "核对元素")
            return nil
        }
        switch result {
        case .same(let now):
            guard now.isEnabled else {
                fail(t, "[\(id)] 现在是灰的，按不了。", reason: .elementDisabled)
                return nil
            }
            running?.element = now
            return now
        case .changed(let now):
            known[id] = now
            fail(t, "元素已变化，没有执行。现在是：\(now.line)", reason: .elementChanged)
            return nil
        case .gone:
            known[id] = nil
            fail(t, "[\(id)] 不在了，没有执行。先调 read_ui 看看现在的界面。", reason: .elementGone)
            return nil
        }
    }

    private func press(_ id: Int, summary: String?, _ t: Ticket) async {
        guard let e = await verify(id, t) else { return }
        let name = e.title.isEmpty ? e.role : "“\(e.title)”"
        let kind = risk.assess(title: e.title, surroundings: seen.elements.map(\.title))
        guard await allowed(kind, action: "按\(name)，在\(place)", summary: summary, t) else { return }
        // 问过之后隔了一会儿，界面可能变了，再核对一次。
        let target: UIElement
        if kind != nil {
            guard let again = await verify(id, t) else { return }
            target = again
        } else {
            target = e
        }

        await hands.waitWhileUserWorks()
        guard isFresh(t) else { return cancel(t, "按\(name)") }
        guard await usable(target.frame.center, t) else { return }
        show(.acting, "按\(name)")
        let began = eyes.now()
        logStart(t, "press")
        let glide = await act(.glide(to: target.frame.center, width: max(12, min(target.frame.w, target.frame.h))), t)
        guard case .done = glide else { return cancel(t, "按\(name)", glide) }
        guard isFresh(t) else { return cancel(t, "按\(name)", glide) }

        guard await usable(target.frame.center, t) else { return }
        hands.tap()
        let pressedAt = eyes.now()
        let accepted = await eyes.press(id)
        _ = await eyes.settle(since: pressedAt)
        let diff = await refresh()
        let visible = await eyes.changedOnScreen(since: pressedAt)
        if accepted, !diff.isEmpty || visible {
            return succeed(t, "按了\(name)", diff: diff, since: began)
        }
        // 有些应用会报告成功但没反应。发送、付款这类不自动再按一次，免得做两遍。
        guard kind == nil else {
            return fail(t, "按了\(name)，但没看到变化。可能已经生效，先用 look 确认，不要直接再按一次。",
                        reason: .noVisibleEffect)
        }
        guard isFresh(t) else { return cancel(t, "按\(name)") }
        await mouseClick(at: target.frame.center, width: max(12, min(target.frame.w, target.frame.h)), button: .left, count: 1,
                         name: name, note: "直接按没反应，改用鼠标点了一次。", t, began: began)
    }

    private func setText(_ id: Int, _ text: String, _ t: Ticket) async {
        guard let e = await verify(id, t) else { return }
        let name = e.title.isEmpty ? "文本框" : "“\(e.title)”"
        guard !e.isSecure else { return fail(t, "这是密码框，请用户自己输。", reason: .secureField) }
        await hands.waitWhileUserWorks()
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        show(.acting, "填\(name)")
        let began = eyes.now()
        logStart(t, "set_text")
        let glide = await act(.glide(to: e.frame.center, width: max(12, min(e.frame.w, e.frame.h))), t)
        guard case .done = glide else { return cancel(t, "填\(name)", glide) }
        guard isFresh(t) else { return cancel(t, "填\(name)", glide) }
        hands.tap()
        let wrote = await eyes.setText(id, text)
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        if wrote {
            _ = await eyes.settle(since: eyes.now())
            guard isFresh(t) else { return cancel(t, "填\(name)") }
            let diff = await refresh()
            guard isFresh(t) else { return cancel(t, "填\(name)") }
            return succeed(t, "填了\(name)", diff: diff, since: began)
        }
        // 写不进去就聚焦之后全选，再贴。
        let focused = await eyes.focus(id)
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        guard focused else { return fail(t, "\(name)写不进去，也聚焦不了。用 click 点一下，再用 type_text。", reason: .focusUnavailable) }
        let focusNow = await eyes.focusToken()
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        guard let focusNow else { return fail(t, "\(name)写不进去，也读不到目标焦点。没有粘贴。", reason: .focusUnavailable) }
        running?.focus = focusNow
        let select = await act(.keys([KeyChord(key: "a", modifiers: .command)]), t)
        guard case .done = select else { return cancel(t, "填\(name)", select) }
        guard isFresh(t) else { return cancel(t, "填\(name)", select) }
        // 全选后再核对一次目标和当前焦点；焦点若跳到密码框或别处，不盲目粘贴。
        let selectedFocus = await eyes.focusToken()
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        guard selectedFocus == focusNow else { return fail(t, "\(name)全选后焦点变了，没有粘贴。", reason: .targetChanged) }
        let selected = await eyes.check(e)
        guard isFresh(t) else { return cancel(t, "填\(name)") }
        switch selected {
        case .same(let now):
            guard !now.isSecure else { return fail(t, "\(name)全选后焦点变成密码框，没有粘贴。", reason: .secureField) }
            guard now.isFocused else { return fail(t, "\(name)全选后目标焦点已变化，没有粘贴。", reason: .targetChanged) }
            running?.element = now
        case .changed(let now):
            if now.isSecure { return fail(t, "\(name)全选后焦点变成密码框，没有粘贴。", reason: .secureField) }
            return fail(t, "\(name)全选后目标或界面已变化，没有粘贴。", reason: .targetChanged)
        case .gone:
            return fail(t, "\(name)全选后目标已消失，没有粘贴。", reason: .targetChanged)
        }
        let out = text.isEmpty ? await act(.keys([KeyChord(key: "delete")]), t) : await paste(text, t)
        guard case .done = out else { return cancel(t, "填\(name)", out) }
        _ = await eyes.settle(since: out.report.endedAt)
        guard isFresh(t) else { return cancel(t, "填\(name)", out) }
        let diff = await refresh()
        guard isFresh(t) else { return cancel(t, "填\(name)", out) }
        succeed(t, "填了\(name)", diff: diff, since: began)
    }

    // MARK: 动用真的鼠标和键盘

    /// 交给身体只从这两个口子走。等眼睛回话的工夫用户可能已经改了主意，所以交之前再看一眼版本；
    /// 路上才过期的，身体凭版本号拒收。
    private func act(_ action: BodyAction, _ t: Ticket) async -> BodyOutcome {
        guard isFresh(t) else { return .cancelled(.revised, BodyReport()) }
        return await hands.perform(action, revision: t.revision)
    }

    private func paste(_ text: String, _ t: Ticket) async -> BodyOutcome {
        guard isFresh(t) else { return .cancelled(.revised, BodyReport()) }
        return await hands.paste(text, revision: t.revision)
    }

    private func usable(_ p: Vec, _ t: Ticket) async -> Bool {
        guard eyes.screen.contains(p) else {
            let s = eyes.screen
            fail(t, "(\(Int(p.x)),\(Int(p.y))) 不在屏幕上。屏幕是 \(Int(s.w))×\(Int(s.h)) 个点。",
                 reason: .offScreen)
            return false
        }
        // 确认浮窗也是我们自己的窗口：绝不能让模型替用户点“发送”。
        let ours = await eyes.isOurs(p)
        guard isFresh(t) else {
            cancel(t, "鼠标位置核对")
            return false
        }
        guard !ours else {
            fail(t, "那里是助手自己的窗口，不能点。", reason: .ownWindow)
            return false
        }
        return true
    }

    private func click(at p: Vec, button: MouseButton, count: Int, label: String, summary: String?, _ t: Ticket) async {
        guard await usable(p, t) else { return }
        let hit = await eyes.element(at: p)
        guard isFresh(t) else { return cancel(t, "点击位置核对") }
        // 模型自己写的 label 只能让判断更严，不能放宽。
        let titles = [hit?.title ?? "", label].filter { !$0.isEmpty }
        let kind = button == .left ? titles.lazy.compactMap { [seen] in self.risk.assess(title: $0, surroundings: seen.elements.map(\.title)) }.first : nil
        let name = titles.first.map { "“\($0)”" } ?? "(\(Int(p.x)),\(Int(p.y)))"
        guard await allowed(kind, action: "按\(name)，在\(place)", summary: summary, t) else { return }
        guard isFresh(t) else { return cancel(t, "点击位置核对") }
        if let hit {
            let now = await eyes.element(at: p)
            guard isFresh(t) else { return cancel(t, "点击位置核对") }
            if let now, now.id != hit.id {
                return fail(t, "点之前界面变了，那里现在是 \(now.line)。没有执行。", reason: .targetChanged)
            }
        }
        running?.element = hit
        let size = hit.map { max(8, min($0.frame.w, $0.frame.h, 120)) } ?? 24
        await mouseClick(at: p, width: size, button: button, count: count, name: name, note: nil, t, began: eyes.now())
    }

    private func mouseClick(at p: Vec, width: Double, button: MouseButton, count: Int, name: String, note extra: String?,
                            _ t: Ticket, began: Double) async {
        guard await usable(p, t) else { return }
        let verb = button == .right ? "右键点" : count == 2 ? "双击" : "点"
        running?.point = p
        show(.acting, "\(verb)\(name)")
        logStart(t, "click")
        let out = await act(.click(at: p, width: width, button: button, count: count), t)
        guard case .done(let r) = out else { return cancel(t, "\(verb)\(name)", out) }
        _ = await eyes.settle(since: r.presses.first?.time ?? r.endedAt)
        let shots = await eyes.pictures(for: r), diff = await refresh()
        succeed(t, "\(verb)了\(name)", diff: diff, since: began, pictures: shots,
                detail: [extra, "落点 (\(Int(p.x)),\(Int(p.y)))，用时 \(r.milliseconds) 毫秒。"].compactMap { $0 }.joined(separator: ""))
    }

    private func drag(from a: Vec, to b: Vec, _ t: Ticket) async {
        guard await usable(a, t), await usable(b, t) else { return }
        // 拖进废纸篓就是删除。
        let endElement = await eyes.element(at: b)
        guard isFresh(t) else { return cancel(t, "拖动位置核对") }
        let end = endElement?.title ?? ""
        let isTrash = ["废纸篓", "垃圾桶", "trash", "bin"].contains { end.lowercased().contains($0) }
        let kind: RiskKind? = isTrash && risk.enabled.contains(.delete) ? .delete : nil
        guard await allowed(kind, action: "拖到“\(end)”", summary: nil, t) else { return }
        running?.point = a
        let elementNow = await eyes.element(at: a)
        guard isFresh(t) else { return cancel(t, "拖动位置核对") }
        running?.element = elementNow
        guard await usable(a, t), await usable(b, t) else { return }
        show(.acting, "拖过去")
        let began = eyes.now()
        logStart(t, "drag")
        let out = await act(.drag(from: a, to: b, width: 48), t)
        guard case .done(let r) = out else {
            if case .cancelled(.dragBroken, _) = out {
                _ = await eyes.settle(since: out.report.endedAt)
                let diff = await refresh()
                return cancel(t, "拖到一半就松手了，东西可能掉在半路。变化：\(diff.text(limit: 8))", out)
            }
            return cancel(t, "拖动", out)
        }
        _ = await eyes.settle(since: r.endedAt)
        let shots = await eyes.pictures(for: r), diff = await refresh()
        succeed(t, "从 (\(Int(a.x)),\(Int(a.y))) 拖到 (\(Int(b.x)),\(Int(b.y)))", diff: diff, since: began, pictures: shots)
    }

    private func scroll(at p: Vec, dx: Double, dy: Double, _ t: Ticket) async {
        guard await usable(p, t) else { return }
        running?.point = p
        let way = abs(dy) >= abs(dx) ? (dy > 0 ? "往下" : "往上") : (dx > 0 ? "往右" : "往左")
        show(.acting, "\(way)滚一点")
        let began = eyes.now()
        logStart(t, "scroll")
        guard await usable(p, t) else { return }
        let out = await act(.scroll(at: p, dx: dx, dy: dy), t)
        guard case .done(let r) = out else { return cancel(t, "滚动", out) }
        _ = await eyes.settle(since: r.endedAt)
        // 滚动不需要看轨迹，只附结果图。
        let shots = Array(await eyes.pictures(for: r).suffix(1)), diff = await refresh()
        succeed(t, "\(way)滚了 \(Int(max(abs(dx), abs(dy)))) 个点", diff: diff, since: began, pictures: shots)
    }

    private func type(_ text: String, _ t: Ticket) async {
        show(.acting, "打字")
        let began = eyes.now()
        logStart(t, "type_text")
        // 带换行的一律贴进去：在聊天软件里逐字打，换行就成了发送。
        let typed = await hands.canType(text) && !text.contains(where: \.isNewline)
        guard isFresh(t) else { return cancel(t, "输入文字") }
        let before = await eyes.frontApp()
        guard isFresh(t) else { return cancel(t, "输入文字") }
        guard !isBlocked(before.bundleID) else {
            return fail(t, "输入前前台应用在不看名单里，没有发出文字输入。", reason: .blockedApplication)
        }
        running?.front = before.bundleID
        let expectedFront = before.bundleID
        let out = typed ? await act(.type(text), t) : await paste(text, t)
        guard case .done(let report) = out else {
            return cancel(t, typed ? "打到第 \(out.report.typed) 个字停下了，已经打出来的留着" : "输入文字", out)
        }
        guard isFresh(t) else { return cancel(t, "输入文字") }
        _ = await eyes.settle(since: report.endedAt)
        guard isFresh(t) else { return cancel(t, "输入文字") }

        let after = await eyes.frontApp()
        guard isFresh(t) else { return cancel(t, "输入文字") }
        // 字已经发出去了。界面读不全、应用换了都照实说，不算取消，不然模型会以为没打，再打一遍。
        guard !isBlocked(after.bundleID) else { return typedButHidden(t, text: text, typed: typed, began: began) }

        let old = seen
        let reading = await eyes.readUI(expand: nil)
        guard isFresh(t) else { return cancel(t, "输入文字") }
        guard !isBlocked(reading.bundleID) else { return typedButHidden(t, text: text, typed: typed, began: began) }
        remember(reading, merging: false)
        var diff = UIDiff(from: old, to: reading)
        // 不把焦点变化当成 type_text 的安全条件或结果描述。
        diff.focus = nil
        diff.focusMoved = false

        let visible = await eyes.changedOnScreen(since: began)
        guard isFresh(t) else { return cancel(t, "输入文字") }
        let shot = await eyes.look(nil)
        guard isFresh(t) else { return cancel(t, "输入文字") }
        let finalFront = await eyes.frontApp()
        guard isFresh(t) else { return cancel(t, "输入文字") }
        guard !isBlocked(finalFront.bundleID) else { return typedButHidden(t, text: text, typed: typed, began: began) }

        let canReadDiff = !reading.bundleID.isEmpty && !reading.isPoor
        let changes = diff.isEmpty
            ? (canReadDiff ? "无障碍结构未发现变化。" : "无足够的无障碍结构判断界面差异。")
            : diff.text()
        let method = typed ? "逐字按键" : "粘贴"
        let moved = finalFront.bundleID == expectedFront ? "" : "\n现在最前面的是“\(finalFront.name)”。"
        let imageNote = shot == nil ? "没有取到结果图。" : "附上一张操作后的结果图。"
        let output = "只发出了\(method)（\(text.count) 个字符），这不代表应用已经写入。\(moved)\n界面差异：\(changes)\n屏幕：\(visible ? "检测到变化" : "没有检测到变化")。\n\(imageNote)"
        if !diff.isEmpty || visible { fruitless = 0 }
        else if canReadDiff { fruitless += 1 }
        let remark = !canReadDiff ? "界面结构不足，无法判断变化" : (diff.isEmpty && !visible ? "没有观察到变化" : nil)
        let what = "发出\(method) \(text.count) 字"
        record(what, since: began, remark: remark, call: t.call.name)
        guard isFresh(t) else { return reply(t.call.callID, "cancelled：文字输入之后用户有了新的要求。") }
        reply(t.call.callID, output, pictures: shot.map { [$0] } ?? [], caption: "type_text 操作后的结果图")
        raiseEffortIfStuck()
    }

    /// 字发出去以后，最前面换成了不看名单里的应用：照实说发了，但不给看。
    private func typedButHidden(_ t: Ticket, text: String, typed: Bool, began: Double) {
        let method = typed ? "逐字按键" : "粘贴"
        record("发出\(method) \(text.count) 字", since: began, remark: "最前面的应用不能看", call: t.call.name)
        reply(t.call.callID, "只发出了\(method)（\(text.count) 个字符），这不代表应用已经写入。现在最前面的应用在不看名单里，不能看，也没有结果图。")
    }

    private func keys(_ chords: [KeyChord], summary: String?, _ t: Ticket) async {
        let name = chords.map(\.display).joined(separator: " ")
        let reading = seen
        let focusIsText = reading.focused.map { ["textfield", "textarea", "searchfield", "combobox"].contains($0.role) } ?? false
        var kind: RiskKind?
        for c in chords where kind == nil {
            kind = risk.assess(chord: c, bundleID: running?.front ?? reading.bundleID, focusIsText: focusIsText)
            // 回车会按下默认按钮，看看那个按钮叫什么。
            if kind == nil, c.isReturn, c.modifiers.isEmpty, let b = reading.defaultButton {
                kind = risk.assess(title: b, surroundings: reading.elements.map(\.title))
            }
        }
        guard await allowed(kind, action: "按\(name)，在\(place)", summary: summary, t) else { return }
        let focusNow = await eyes.focusToken()
        running?.focus = focusNow
        show(.acting, "按 \(name)")
        let began = eyes.now()
        logStart(t, "keys")
        let out = await act(.keys(chords), t)
        guard case .done(let r) = out else { return cancel(t, "按 \(name)", out) }
        _ = await eyes.settle(since: r.endedAt)
        succeed(t, "按了 \(name)", diff: await refresh(), since: began)
    }

    private func openApp(_ name: String, _ t: Ticket) async {
        await hands.waitWhileUserWorks()
        guard isFresh(t) else { return cancel(t, "打开\(name)") }
        show(.acting, "打开\(name)")
        let began = eyes.now()
        logStart(t, "open_app")
        let result = await eyes.openApp(name)
        guard isFresh(t) else { return cancel(t, "打开\(name)") }
        switch result {
        case .failure(let p):
            fail(t, p.text, reason: .appUnavailable)
        case .success(let real):
            _ = await eyes.settle(since: eyes.now())
            guard isFresh(t) else { return cancel(t, "打开\(real)") }
            let front = await eyes.frontApp()
            guard isFresh(t) else { return cancel(t, "打开\(real)") }
            if isBlocked(front.bundleID) {
                return fail(t, "\(real)在用户的不看名单里，打开了，但不能看也不能操作。", reason: .blockedApplication)
            }
            let r = await eyes.readUI(expand: nil)
            guard isFresh(t) else { return cancel(t, "打开\(real)") }
            remember(r, merging: false)
            record("打开了\(real)", since: began, remark: nil, call: t.call.name)
            reply(t.call.callID, "打开了\(real)。\n\(r.text)")
        }
    }

    // MARK: 先问再做

    /// 高风险动作先拦下，用户点头才放行。返回 false 时已经回过结果了。
    private func allowed(_ kind: RiskKind?, action: String, summary: String?, _ t: Ticket) async -> Bool {
        guard let kind else { return true }
        questionCount += 1
        let q = Question(id: questionCount, kind: kind, action: action, summary: summary)
        question = q
        log.write(.ask, [.init("kind", .string(kind.rawValue)), .init("action", .string(action))])
        show(.asking, kind.question)
        stage.ask(q)
        wire.send(LiveCommand.instruct("现在用一句话问用户：\(summary.map { $0 + "，" } ?? "")\(kind.question)问完就停下来等他回答。"))
        let yes = await withCheckedContinuation { answer = $0 }
        question = nil
        stage.withdraw(questionID: q.id)
        guard isFresh(t) else {
            cancel(t, action)
            return false
        }
        switch yes {
        case true?:
            log.write(.allow, [.init("question", .number(Double(q.id)))])
            return true
        case false?:
            log.write(.deny, [.init("question", .number(Double(q.id)))])
            record(action, state: .denied, since: eyes.now(), remark: nil, call: t.call.name)
            markFailed(t)
            reply(t.call.callID, "denied：用户不同意，没有执行。不要换个办法做同一件事。")
            show(.thinking, "好，先不做")
            return false
        case nil:
            cancel(t, action)
            return false
        }
    }

    /// 用户在浮窗上点了，或者开口答了。
    public func answer(questionID: Int, yes: Bool) {
        guard question?.id == questionID else { return }
        settleQuestion(yes)
    }

    private func settleQuestion(_ yes: Bool?) {
        let a = answer
        answer = nil
        a?.resume(returning: yes)
    }

    // MARK: 回结果

    private var place: String {
        let w = seen.windowTitle, app = seen.appName
        if w.isEmpty { return app.isEmpty ? "当前窗口" : app }
        return "\(app)的“\(w)”窗口"
    }

    private func remember(_ r: UIReading, merging: Bool) {
        if merging {
            r.elements.forEach { known[$0.id] = $0 }
        } else {
            seen = r
            known = Dictionary(r.elements.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        }
    }

    /// 重新读一遍，算出和上次的差别。
    private func refresh() async -> UIDiff {
        let old = seen, new = await eyes.readUI(expand: nil)
        remember(new, merging: false)
        return UIDiff(from: old, to: new)
    }

    private func succeed(_ t: Ticket, _ what: String, diff: UIDiff, since began: Double, pictures: [Shot] = [], detail: String = "") {
        fruitless = diff.isEmpty ? fruitless + 1 : 0
        record(what, since: began, remark: diff.isEmpty ? "界面没变" : nil, call: t.call.name)
        guard isFresh(t) else {
            return reply(t.call.callID, "cancelled：\(what)之后用户有了新的要求。这一步已经做了。")
        }
        reply(t.call.callID, "\(what)。\(detail)\n变化：\(diff.text())", pictures: pictures,
              caption: "\(what)的过程拼图和结果图。")
        raiseEffortIfStuck()
    }

    /// `step` 和 `remark` 写进便签，不填就用工具名和原因。输出很长时要另写短的。
    private func fail(_ t: Ticket, _ why: String, step: String? = nil, remark: String? = nil,
                      reason: EventLog.FailureReason) {
        markFailed(t)
        fruitless += 1
        record(step ?? t.call.name, state: .failed, since: eyes.now(), remark: remark ?? why,
               call: t.call.name, failureReason: reason)
        reply(t.call.callID, "failed：\(why)")
        raiseEffortIfStuck()
    }

    /// 只有当前这一版的失败才拦住后面的动作。旧动作被撤掉时，新的一轮可能已经开始了。
    private func markFailed(_ t: Ticket) {
        if isFresh(t) { failedThisRound = true }
    }

    private func cancel(_ t: Ticket, _ what: String, _ outcome: BodyOutcome? = nil) {
        markFailed(t)
        var logReason = currentCancellationReason()
        if case .cancelled(let reason, _)? = outcome {
            logReason = EventLog.CancellationReason(reason)
        }
        if let running, running.ticket.call.callID == t.call.callID, let reason = running.cancellationReason {
            logReason = reason
        }
        let why = cancellationText(logReason)
        record(what, state: .cancelled, since: eyes.now(), remark: why,
               call: t.call.name, cancellationReason: logReason)
        reply(t.call.callID, "cancelled：\(what)。原因：\(why)。\n\(note.text)")
    }

    private func currentCancellationReason() -> EventLog.CancellationReason {
        book.isHalted ? (stopLogReason ?? .halted) : .revised
    }

    private func cancellationText(_ reason: EventLog.CancellationReason) -> String {
        switch reason {
        case .revised: return "用户有新的要求"
        case .halted: return "用户叫停了"
        case .connectionLost: return "连接断了"
        case .targetMoved: return "接回时目标已变"
        case .dragBroken: return "拖到一半被打断"
        case .secureInput: return "系统正在等用户输密码"
        case .bodyUnavailable: return "现在动不了鼠标键盘"
        case .noSuchKey: return "现在的键盘布局打不出这个键，换个办法"
        }
    }

    private func record(_ what: String, state: TaskNote.Step.State = .done, since began: Double, remark: String?,
                        call: String? = nil, failureReason: EventLog.FailureReason? = nil,
                        cancellationReason: EventLog.CancellationReason? = nil) {
        let ms = Int(((eyes.now() - began) * 1000).rounded())
        note.record(what, state, milliseconds: max(0, ms), remark: remark)
        stage.update(note: note)
        var fields: [JSON.Field] = []
        if state != .failed && state != .cancelled { fields.append(.init("what", .string(what))) }
        fields.append(.init("state", .string(state.rawValue)))
        fields.append(.init("took", .number(Double(ms))))
        if let call { fields.append(.init("call", .string(call))) }
        if let failureReason { fields.append(.init("reason", .string(failureReason.rawValue))) }
        if let cancellationReason { fields.append(.init("reason", .string(cancellationReason.rawValue))) }
        log.write(.actionEnd, fields)
        guard state == .done else { return }
        wire.send(LiveCommand.thinking("进展，用户问起再说：第 \(note.doneCount) 步，\(what)。"))
    }

    private func reply(_ callID: String, _ text: String, pictures shots: [Shot] = [], caption: String = "") {
        guard book.answered(callID) else { return }
        wire.send(LiveCommand.toolOutput(callID: callID, text: text))
        // 图等这一轮的文字结果都回完了再发。
        if !shots.isEmpty { pictures.append(LiveCommand.userMessage(caption, pictures: shots)) }
        log.write(.resultSent, [.init("pictures", .number(Double(shots.count)))])
    }

    /// 这一轮都回完了，就请模型继续。
    private func continueIfReady() {
        guard !isGlancing, book.takeContinuation() else { return }
        pictures.forEach(wire.send)
        pictures = []
        sendPendingWords()
        wire.send(LiveCommand.respond)
        log.write(.continued)
        failedThisRound = false
        if speech.isSettled, !book.isHalted { show(.thinking, note.next.isEmpty ? "看看结果" : note.next) }
    }

    private func sendPendingWords() {
        guard let w = pendingWords else { return }
        let look = pendingScreen.map { "现在的界面在下面，不用再读。\n\($0)" } ?? "先调 read_ui 看看现在的界面。"
        forgetPending()
        wire.send(LiveCommand.userMessage("用户刚刚说：“\(w)”。如果和正在做的事有关，就按新的要求做；如果无关，就照旧。\(look)"))
    }

    /// 看一眼现在的界面，跟着用户的话一起带过去。后台不用先读一遍，能早半秒动手。
    private func glance() {
        isGlancing = true
        let revision = book.revision
        Task {
            let r = await self.screenNow()
            self.glanced(r, revision)
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(self.timing.glance * 1_000_000_000))
            self.glanced(nil, revision)
        }
    }

    private func screenNow() async -> UIReading? {
        guard await !isBlocked(eyes.frontApp().bundleID) else { return nil }
        let r = await eyes.readUI(expand: nil)
        return isBlocked(r.bundleID) ? nil : r
    }

    /// 读完了，或者等不及了。
    private func glanced(_ r: UIReading?, _ revision: Int) {
        guard isGlancing, revision == book.revision else { return }
        isGlancing = false
        if let r {
            remember(r, merging: false)
            pendingScreen = r.text
        }
        continueIfReady()
    }

    private func finishTaskIfDone(ok: Bool, problem: String?) {
        guard !book.isWorking, !book.isHalted, running == nil, queue.isEmpty else { return }
        guard !taskIsOver else { return }
        // 中途补发过话：排队的那次转交马上要来，等一下再说做完，免得浮窗闪一下。
        guard !speech.wasForwarded else {
            Task {
                try? await Task.sleep(nanoseconds: UInt64(self.timing.echo * 1_000_000_000))
                self.stopWaitingForEcho(ok: ok, problem: problem)
            }
            return
        }
        taskIsOver = true
        pictures = []
        hands.rest()
        let line = lastWords.trimmingCharacters(in: .whitespacesAndNewlines)
        lastWords = ""
        guard ok else { return show(.offline, problem ?? "后台出了点问题") }
        show(.done, line.isEmpty ? "好了" : line)
    }

    private func stopWaitingForEcho(ok: Bool, problem: String?) {
        // 等的时候它来了，或者又开始做别的了。
        guard speech.wasForwarded, !book.isWorking else { return }
        speech.wasForwarded = false
        finishTaskIfDone(ok: ok, problem: problem)
    }

    /// 连着两次没进展，让后台想深一点。
    private func raiseEffortIfStuck() {
        guard fruitless >= 2, !effortRaised, let up = effort.next else { return }
        effortRaised = true
        setEffort(up)
        log.write(.note, "连着没进展，推理强度升到 \(up.rawValue)")
    }

    private func show(_ mood: Status.Mood, _ line: String) { stage.show(Status(mood, line)) }

    private func logStart(_ t: Ticket, _ what: String) {
        log.write(.actionStart, [.init("what", .string(what)), .init("revision", .number(Double(t.revision)))])
    }
}

// MARK: - 打断

extension Conductor {

    /// 本地听到用户开口。手先停住，停手不等模型。
    public func speechStarted() {
        guard !speech.isTalking else { return }
        speech.isTalking = true
        speech.serial += 1
        if speech.isSettled || speech.decided {
            speech.text = ""
            speech.decided = false
        }
        speech.isSettled = false
        holdStill()
        log.write(.speechStart)
        if question == nil { show(.listening, "在听") }
    }

    /// 用户停嘴。等一小会儿，看是转交、应一声，还是改主意。
    public func speechEnded() {
        guard speech.isTalking else { return }
        speech.isTalking = false
        log.write(.speechEnd)
        judgeLater(after: timing.decide)
    }

    private func heard(_ delta: String) {
        speech.text += delta
        speech.heardAt = eyes.now()
        log.write(.heard, delta)
        let words = speech.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !words.isEmpty, question == nil, !speech.isSettled { show(.listening, "“\(words)”") }
        // “停”不等说完。
        if Utterance.kind(of: words) == .stop, question == nil { return halt(because: "用户喊停") }
        if speech.decided, !speech.isTalking, Utterance.clean(words) != speech.judged {
            // 转写来晚了，前面按没听清处理的，重新判断一次。晚到的只是标点就算了。
            speech.isSettled = false
            judgeLater(after: timing.quiet)
        }
    }

    private func judgeLater(after seconds: Double) {
        speech.serial += 1
        let serial = speech.serial
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            self.judge(serial)
        }
    }

    private func judge(_ serial: Int) {
        guard serial == speech.serial, !speech.isTalking, !speech.isSettled else { return }
        // 字还在往外冒，等它停。
        let quiet = eyes.now() - speech.heardAt
        guard quiet >= timing.quiet else { return judgeLater(after: timing.quiet - quiet + 0.005) }
        speech.decided = true
        let words = speech.text.trimmingCharacters(in: .whitespacesAndNewlines)
        speech.judged = Utterance.clean(words)

        if question != nil {
            if let yes = Utterance.consent(words) {
                settle()
                return settleQuestion(yes)
            }
            settle()
            switch Utterance.kind(of: words) {
            case .empty:
                return
            case .backchannel, .go, .hold:
                // “嗯”太含糊，这种事不能猜。
                return wire.send(LiveCommand.instruct("用户没说清楚。再问一次：可以，还是不要？"))
            case .stop, .content:
                // 没说行也没说不行，那就是另有想法：不执行，把他的话带给模型。
                return amend(words)
            }
        }

        switch Utterance.kind(of: words) {
        case .empty, .backchannel, .go:
            settle()
        case .stop:
            halt(because: "用户喊停")
        case .hold:
            // 他还在想，手先停着。
            show(.listening, "好，等你说")
        case .content:
            if book.isWorking { amend(words) } else { settle() }
        }
    }

    /// 手和幕后一起停，一起接着来。
    private func holdStill() {
        hands.pause()
        backstage.pause()
    }

    private func goOn() {
        hands.resume()
        backstage.resume()
    }

    /// 不用改主意，接着做。
    private func settle() {
        speech.isSettled = true
        goOn()
        log.write(.resume)
        if question != nil || book.isHalted { return }
        if running != nil || !queue.isEmpty || book.isWorking {
            show(.thinking, note.now.isEmpty ? "接着做" : note.now)
        } else {
            show(.idle, "说一声就动手")
        }
    }

    /// 做到一半有了新要求：把原话补发给后台。
    ///
    /// 这是中途改主意的主路，不是备用。实测只要还有工具调用没回，GPT-Live 的新转交就一直排队，等不来。
    private func amend(_ words: String, spoken: Bool = true) {
        let (stale, canSpeakNow) = book.amended()
        log.write(.note, [.init("amend", .string(words))])
        note.wish(words)
        taskIsOver = false
        stage.update(note: note)
        // 上一句还没送出去，就并在一起；同一句听全了，就换成全的。
        if let old = pendingWords, !words.hasPrefix(old) { pendingWords = "\(old)；\(words)" } else { pendingWords = words }
        pendingScreen = nil
        discard(stale, reason: "用户刚刚说：“\(words)”。")
        if spoken {
            speech.isSettled = true
            speech.wasForwarded = true
        }
        goOn()
        failedThisRound = false
        show(.thinking, "“\(words)”")
        guard canSpeakNow else { return glance() }
        sendPendingWords()
        wire.send(LiveCommand.respond)
    }

    /// 喊停，或者一秒内连按两次 Esc。立刻生效，不等网络和模型。
    public func halt(because why: String) {
        stopLogReason = .halted
        let stale = book.halted(), did = note.doneCount
        discard(stale, reason: "用户叫停了。不要再调工具，用一句话收尾。", as: .halted, logReason: .halted)
        speech.isSettled = true
        speech.decided = true
        // 从这里重新记：停了以后又说了什么，才看得出要不要重新开始。
        speech.text = ""
        speech.judged = ""
        speech.wasForwarded = false
        forgetPending()
        pictures = []
        goOn()
        hands.rest()
        taskIsOver = true
        log.write(.halt, why)
        wire.send(LiveCommand.thinking("用户按了停止，做到第 \(did) 步。没有新的要求就别再动手，也别追问。"))
        show(.stopped, did == 0 ? "还没动手，什么都没变" : "做到第 \(did) 步，按住的都松开了")
        continueIfReady()
    }

    /// 浮窗上的“接着做”。
    public func carryOn() {
        guard book.isHalted else { return }
        let goal = note.goal
        typed(goal.isEmpty ? "接着刚才的做。" : "接着刚才的做：\(goal)")
    }

    /// 用户打字下指令。
    public func typed(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        log.write(.heard, [.init("typed", .string(words))])
        if Utterance.kind(of: words) == .stop { return halt(because: "用户打字叫停") }
        if let q = question, let yes = Utterance.consent(words) { return answer(questionID: q.id, yes: yes) }
        if book.isWorking { return amend(words, spoken: false) }
        let stale = book.directed()
        discard(stale, reason: "用户有新的要求。")
        startNoteIfNeeded(words)
        wire.send(LiveCommand.userMessage(words))
        wire.send(LiveCommand.respond)
        failedThisRound = false
        show(.thinking, "“\(words)”")
    }

    /// 作废旧调用：队列清空，手上的事撤掉，每个都回一条。
    private func discard(_ stale: [String], reason: String, as why: CancelReason = .revised,
                         logReason: EventLog.CancellationReason? = nil) {
        let queued = queue
        var toolNames = Dictionary(uniqueKeysWithValues: queued.map { ($0.call.callID, $0.call.name) })
        if let current = running { toolNames[current.ticket.call.callID] = current.ticket.call.name }
        let eventReason = logReason ?? EventLog.CancellationReason(why)
        if let current = running, stale.contains(current.ticket.call.callID) {
            running?.cancellationReason = eventReason
        }
        queue.removeAll()
        openCalls.removeAll()
        pictures = []
        if question != nil { settleQuestion(nil) }
        hands.drop(why, before: book.revision)
        backstage.drop(before: book.revision)
        for id in stale {
            // 命令停在半路，界面上看不出来，得告诉模型。
            let half = running?.ticket.call.callID == id && running?.script != nil ? "这段跑到一半停下了，做过的不会退回去，接着做之前先查清楚做到哪了。" : ""
            reply(id, "cancelled：\(reason)\(half)" + (note.isEmpty ? "" : "\n\(note.text)"))
            var fields = [JSON.Field("reason", .string(eventReason.rawValue))]
            if let call = toolNames[id] { fields.insert(.init("call", .string(call)), at: 0) }
            log.write(.callCancelled, fields)
        }
    }

    /// 用户的手来了或走了。只管显示，停不停手由身体当场决定。
    public func handsYielded(_ yes: Bool) {
        log.write(yes ? .yield : .regain)
        if question != nil { return }
        if yes {
            show(.yielded, "你先用，停手我再接着做")
        } else if running != nil {
            show(.acting, "接着做")
        }
    }

    /// 连接断了：手停着，等连上再说。
    public func connectionLost() {
        stopLogReason = .connectionLost
        discard(book.halted(), reason: "连接断了。", logReason: .connectionLost)
        show(.offline, "连不上 OpenAI，正在重连")
    }

    public func connectionRestored() {
        guard book.isHalted else { return }
        show(.idle, taskIsOver ? "连上了，说一声就动手" : "连上了，刚才的事要接着做吗？")
    }

    /// 界面和测试要看。
    public var snapshot: (note: TaskNote, isWorking: Bool, revision: Int) { (note, book.isWorking, book.revision) }
}

// MARK: - 核对

extension Conductor: Inspector {
    /// 用户停手之后：目标还在不在原处。
    public func targetIsStillThere() async -> Bool {
        guard let r = running, isFresh(r.ticket) else { return false }
        let front = await eyes.frontApp()
        guard isFresh(r.ticket), front.bundleID == r.front, !isBlocked(front.bundleID) else { return false }
        if let token = r.focus {
            let current = await eyes.focusToken()
            return isFresh(r.ticket) && current == token
        }
        if let e = r.element, r.point == nil {
            let status = await eyes.check(e)
            guard isFresh(r.ticket) else { return false }
            if case .same = status { return true }
            return false
        }
        if let p = r.point {
            let ours = await eyes.isOurs(p)
            guard isFresh(r.ticket), !ours else { return false }
            guard let e = r.element else { return true }
            let now = await eyes.element(at: p)
            guard isFresh(r.ticket), let now else { return false }
            return now.role == e.role && now.title == e.title
        }
        return isFresh(r.ticket)
    }

}

extension ToolRequest {
    /// 会不会看或碰最前面的窗口。
    var touchesFrontWindow: Bool {
        switch self {
        case .updatePlan, .openApp, .run: return false
        default: return true
        }
    }
}
