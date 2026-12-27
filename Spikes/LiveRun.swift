import Foundation
import LimberCore
import LimberOperator

/// 一场会话：一边收事件，一边按正式的账本回工具结果，顺手记下每件事发生的时刻。
actor LiveRun {
    enum Answer { case text(String), picture(Shot, inside: Bool) }

    let socket: LiveSocket
    let mic = FakeMic()
    private let record: Recorder
    private(set) var book = DelegationBook()
    private var dedupe = Deduper()
    var desk = FakeDesk()

    private(set) var sessionID: String?
    private(set) var problems: [String] = []
    private(set) var usage: [(round: String, tokens: TokenUsage)] = []
    private(set) var seconds: Double?
    private(set) var isClosed = false
    private(set) var delegations: [(at: Double, id: String)] = []
    private(set) var rounds: [(at: Double, delegation: String?, id: String)] = []
    private(set) var calls: [(at: Double, name: String, revision: Int?)] = []
    private(set) var held: [FunctionCall] = []
    private(set) var argumentPieces = 0
    private(set) var firstSpokenAt: Double?
    private(set) var heardAt = 0.0
    var heard = "", said = "", finalText = ""

    /// 怎么回这个调用。默认交给假桌面。
    var decide: (@Sendable (FunctionCall) -> Answer?)?
    /// 动手的调用先扣着，等于做到一半。换了新版本才放开，和正式版里“用户说话时手停着”一样。
    private var holdsDoing = false
    private var pictures: [JSON] = []
    private var pendingWords: String?

    init(key: String, record: Recorder, preferences: Preferences) {
        self.record = record
        socket = LiveSocket(key: key, record: record)
        socket.send(["type": "session.start", "session": SessionConfig.session(preferences, pcmRate: 24_000)])
    }

    /// 等会话开起来，再开始送声音。
    func open() async throws {
        Task { for await m in socket.incoming { self.take(m) }; self.ended() }
        guard await wait(20, until: { $0.sessionID != nil || $0.isClosed || !$0.problems.isEmpty }), sessionID != nil else {
            throw Oops("会话没开起来：\(problems.joined(separator: "；"))")
        }
        let s = socket
        mic.start { s.send($0) }
    }

    func close() async {
        mic.stop()
        socket.send(LiveCommand.close)
        _ = await wait(15, until: { $0.isClosed })
        socket.drop()
    }

    private func ended() { isClosed = true }

    func wait(_ limit: Double, until ok: (isolated LiveRun) -> Bool) async -> Bool {
        let end = now() + limit
        while now() < end {
            if ok(self) { return true }
            try? await Task.sleep(nanoseconds: 15_000_000)
        }
        return ok(self)
    }

    func set(decide d: (@Sendable (FunctionCall) -> Answer?)?) { decide = d }
    func holdDoing() { holdsDoing = true }

    /// 对着假麦克风说一句，返回说完的时刻。前后都记进日志，好和服务器的事件对时间。
    func speak(_ pcm: Data) async -> Double {
        record.write("本地", ["type": "开始说"])
        let t = await mic.say(pcm)
        record.write("本地", ["type": "说完"])
        return t
    }
    func reset() {
        desk = FakeDesk()
        (heard, said, finalText) = ("", "", "")
        firstSpokenAt = nil
        held = []
    }

    /// 打字直接交给后台。
    func type(_ text: String) {
        _ = book.directed()
        socket.send(LiveCommand.userMessage(text))
        socket.send(LiveCommand.respond)
    }

    /// 用户说了新要求却没有重新转交时，本地补发。`answers` 为假时故意不回旧调用，看服务器怎么说。
    func amend(_ words: String, withScreen: Bool = false, answers: Bool = true) {
        let (stale, now) = book.amended()
        holdsDoing = false
        pendingWords = words
        screenIsAttached = withScreen
        if answers { cancel(stale, withScreen: withScreen) } else { stale.forEach { _ = book.answered($0) } }
        if now {
            sendWords()
            socket.send(LiveCommand.respond)
        } else {
            goOn()
        }
    }

    /// 只作废，不请后台继续，等 GPT-Live 自己重新转交。
    func dropOnly() {
        let stale = book.halted()
        holdsDoing = false
        cancel(stale, withScreen: true)
    }

    /// 喊停。`drains` 为真时，回完旧调用再请后台走一轮，让它自己收尾，把位置腾出来。
    func stop(drains: Bool) {
        let stale = book.halted()
        holdsDoing = false
        ids(stale, "cancelled：用户叫停了。不要再调工具，用一句话收尾。")
        drainsLeft = drains ? 3 : 0
        if drains { drain() }
    }

    private var drainsLeft = 0
    private var roundIsOpen = false
    private var roundHadCalls = false

    private func drain() {
        guard drainsLeft > 0, !roundIsOpen, roundHadCalls else { return }
        drainsLeft -= 1
        roundHadCalls = false
        socket.send(LiveCommand.respond)
    }

    private func ids(_ ids: [String], _ text: String) { ids.forEach { reply($0, text) } }

    private var screenIsAttached = false

    private func sendWords() {
        guard let w = pendingWords else { return }
        pendingWords = nil
        let how = screenIsAttached ? "现在的界面在上一条结果里，不用再读。" : "先调 read_ui。"
        socket.send(LiveCommand.userMessage("用户刚刚说：“\(w)”。按新的要求做，\(how)"))
    }

    var isWorking: Bool { book.isWorking }

    private func take(_ m: LiveSocket.Incoming) {
        guard dedupe.isNew(m.id) else { return }
        switch m.event {
        case .started(let id):
            sessionID = id
        case .closed(_, let s):
            seconds = s
            isClosed = true
        case .delegated(let id, let response):
            delegations.append((m.at, id))
            let stale = book.delegated(id, responseID: response)
            // 第一次转交时手上还没有扣着的，不算换版本。
            if !held.isEmpty { holdsDoing = false }
            cancel(stale)
        case .heard(let d):
            heard += d
            heardAt = m.at
        case .said(let d):
            if firstSpokenAt == nil { firstSpokenAt = m.at }
            said += d
        case .failure(let code, let message, let param):
            problems.append("\(code)：\(message)\(param.map { "（\($0)）" } ?? "")")
        case .backend(let d, let e):
            backend(e, d, m.at)
        case .dozed, .woke, .other: break
        }
    }

    private func backend(_ e: BackendEvent, _ d: String?, _ at: Double) {
        switch e {
        case .roundStarted(let id):
            rounds.append((at, d, id))
            (roundIsOpen, roundHadCalls) = (true, false)
            book.roundStarted(delegation: d, responseID: id)
        case .argumentsDelta: argumentPieces += 1
        case .callReady(let c):
            roundHadCalls = true
            switch book.callReady(delegation: d, callID: c.callID) {
            case .duplicate: return
            case .stale:
                calls.append((at, c.name, nil))
                cancel([c.callID])
            case .run(let r):
                calls.append((at, c.name, r))
                perform(c)
            }
        case .text(let t): finalText = t
        case .roundEnded(let id, let ok, let u, let why):
            if let u { usage.append((id, u)) }
            if !ok { problems.append("后台这一轮没正常结束：\(why ?? "没说原因")") }
            book.roundEnded(delegation: d, responseID: id)
            roundIsOpen = false
            if book.isHalted { drain() } else { goOn() }
        case .callOpened, .other: break
        }
    }

    private func perform(_ c: FunctionCall) {
        if holdsDoing, FakeDesk.isDoing(c.name) { return held.append(c) }
        switch decide?(c) ?? .text(desk.run(c)) {
        case .text(let t): reply(c.callID, t)
        case .picture(let shot, let inside):
            guard book.answered(c.callID) else { return }
            if inside {
                // 试一试：图直接放进工具结果。
                socket.send(["type": "response.item.create", "item": ["type": "function_call_output", "call_id": .string(c.callID), "output": [
                    ["type": "input_text", "text": "整个屏幕，图在这里。"],
                    ["type": "input_image", "image_url": .string("data:\(shot.mime);base64," + shot.data.base64EncodedString()), "detail": "original"]]]])
            } else {
                socket.send(LiveCommand.toolOutput(callID: c.callID, text: "图在后面。"))
                pictures.append(LiveCommand.userMessage("整个屏幕的截图。", pictures: [shot]))
            }
        }
        goOn()
    }

    private func reply(_ id: String, _ text: String) {
        guard book.answered(id) else { return }
        socket.send(LiveCommand.toolOutput(callID: id, text: text))
    }

    private func cancel(_ ids: [String], withScreen: Bool = false) {
        let more = withScreen ? "\n现在的界面：\n\(desk.screen)" : ""
        ids.forEach { reply($0, "cancelled：用户有新的要求，这个动作没有执行。" + more) }
    }

    private func goOn() {
        guard book.takeContinuation() else { return }
        pictures.forEach(socket.send)
        pictures = []
        sendWords()
        socket.send(LiveCommand.respond)
    }
}
