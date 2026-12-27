import CoreGraphics
import CoreText
import Foundation
import LimberCore
import LimberOperator
import LimberPerception

/// 白底黑字写一个数，看模型读不读得出来。
func card(_ number: String, width: Int = 1512, height: Int = 982) -> CGImage {
    let g = MosaicPainter.canvas(width, height)!
    g.setFillColor(CGColor(srgbRed: 0.93, green: 0.95, blue: 0.95, alpha: 1))
    g.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let font = CTFontCreateUIFontForLanguage(.system, 64, nil)!
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: "取件码 \(number)", attributes: [
        .init(kCTFontAttributeName as String): font, .init(kCTForegroundColorAttributeName as String): CGColor(gray: 0.1, alpha: 1)]))
    g.translateBy(x: 480, y: 520)
    g.scaleBy(x: 1, y: -1)
    CTLineDraw(line, g)
    return g.makeImage()!
}

/// 免费的一步：看这个 key 能用哪些模型。
enum CheckSpike {
    static func run() async throws {
        var r = URLRequest(url: URL(string: "https://api.openai.com/v1/models")!)
        r.setValue("Bearer \(try Secret.apiKey())", forHTTPHeaderField: "Authorization")
        let (data, response) = try await URLSession(configuration: .ephemeral).data(for: r)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let list = JSON.parse(data)?["data"]?.array else {
            throw Oops("HTTP \(code)：\(JSON.parse(data)?["error"]?["message"]?.string ?? "没说原因")")
        }
        let have = Set(list.compactMap { $0["id"]?.string })
        for m in [SessionConfig.liveModel, BackendModel.luna.rawValue, BackendModel.terra.rawValue] {
            say("  \(have.contains(m) ? "能用" : "没看到")  \(m)")
        }
    }
}

/// 验证一：整条链路通不通。看画面那一半在 VideoSpike。
enum LinkSpike {
    static func run(_ p: Preferences) async throws {
        let record = try Recorder("link")
        let began = now()
        let r = LiveRun(key: try Secret.apiKey(), record: record, preferences: p)
        try await r.open()
        say("会话开了，用了 \(ms(began, now()))，声音 \(p.voice.rawValue)，后台 \(p.model.rawValue)")

        // 打字下指令。
        var t = now()
        await r.type("打开备忘录，新建一条，正文写“周五交报告”。")
        _ = await r.wait(45, until: { !$0.isWorking })
        await report("打字下指令", r, since: t)
        say("  备忘录里现在是：\(await r.desk.body)")

        // 图放进工具结果，和图单独发一条，两种都试。
        for inside in [true, false] {
            let code = String(Int.random(in: 1000...9999)), before = await r.problems.count
            await r.reset()
            await r.set(decide: { c in c.name == "look" ? Shot(card(code)).map { .picture($0, inside: inside) } : nil })
            t = now()
            await r.type("调一次 look 看全屏，然后只回答图上的取件码是多少。")
            _ = await r.wait(30, until: { !$0.isWorking })
            let text = await r.finalText, new = Array(await r.problems.dropFirst(before))
            say("\(inside ? "图直接放进工具结果" : "图单独发一条")：\(text.contains(code) ? "读对了" : "没读对（\(text.prefix(40))，应为 \(code)）")\(new.isEmpty ? "" : "，报错 \(new)")")
        }
        await r.set(decide: nil)

        // 开口下指令。
        await r.reset()
        let speech = try FakeMic.speech("帮我看一下，备忘录里现在写了什么？")
        let delegated = await r.delegations.count, calls = await r.calls.count
        t = await r.speak(speech)
        let gotIt = await r.wait(12, until: { $0.delegations.count > delegated })
        _ = await r.wait(30, until: { !$0.isWorking })
        _ = await r.wait(8, until: { $0.said.count > 8 })
        try? await Task.sleep(nanoseconds: 4_000_000_000)
        say("开口下指令：听成“\(await r.heard)”")
        say("  说完到转交 \(ms(t, gotIt ? await r.delegations[delegated].at : nil))，到第一个工具调用 \(ms(t, await r.calls.dropFirst(calls).first?.at))，到它开口 \(ms(t, await r.firstSpokenAt))")
        say("  它说：“\(await r.said)”")

        await r.close()
        say("工具参数一段一段转发过来：\(await r.argumentPieces > 0 ? "会，\(await r.argumentPieces) 段，可以抢跑" : "不会，抢跑没用")")
        await costs(r, p)
        say("原始记录：\(record.url.path)")
    }

    static func report(_ what: String, _ r: LiveRun, since t: Double) async {
        let calls = await r.calls.filter { $0.at >= t }, rounds = await r.rounds.filter { $0.at >= t }
        say("\(what)：第一个工具调用 \(ms(t, calls.first?.at))，一共 \(calls.count) 个调用、\(rounds.count) 轮，\(ms(t, now())) 做完")
        say("  调用顺序：\(calls.map(\.name).joined(separator: " → "))；带转交编号的轮次 \(rounds.filter { $0.delegation != nil }.count)/\(rounds.count)")
        say("  最后回答：“\(await r.finalText)”")
    }
}

extension LiveRun {
    func dollars(_ p: Preferences) -> Double {
        var m = Meter()
        m.add(seconds: seconds ?? 0, withVideo: false)
        usage.forEach { m.add($0.tokens, model: p.model, priority: p.usesPriority) }
        return m.dollars
    }
}

func costs(_ r: LiveRun, _ p: Preferences) async {
    let seconds = await r.seconds ?? 0, usage = await r.usage, dollars = await r.dollars(p)
    say("后台每轮输入（其中缓存）：\(usage.map { "\($0.tokens.input)(\($0.tokens.cached))" }.joined(separator: " → "))")
    say(String(format: "这一场 %.0f 秒，估计花了 $%.3f", seconds, dollars))
    let problems = await r.problems
    if !problems.isEmpty { say("出过的错：\n  " + problems.joined(separator: "\n  ")) }
}

/// 验证四：做到一半改主意会怎样。
///
/// 每场各开一个会话，同时跑，一分钟内有结果，互相也不影响。
enum InterruptSpike {
    static let pairs = [("明天开会", "后天开会"), ("买牛奶", "买豆浆"), ("给妈妈打电话", "给爸爸打电话"), ("周三体检", "周五体检"), ("订机票", "订火车票")]

    enum Way: String, CaseIterable {
        /// 干等 6 秒，看 GPT-Live 会不会自己重新转交。
        case wait = "干等 6 秒"
        /// 一听出是新要求就作废旧调用，但不请后台继续，等 GPT-Live 自己转交。
        case drop = "只作废，等它转交"
        /// 转写一停就由本地补发，把现在的界面一起带上。
        case amend = "转写停了就补发"
        /// 补发，但旧调用不回，看报什么错。
        case unanswered = "补发但不回旧调用"
    }

    private struct Outcome: Sendable {
        var lines: [String] = []
        var way = Way.wait
        var act: Double?
        var isRight = false
        var dollars = 0.0
    }

    static func run(_ p: Preferences, _ ways: [Way]) async throws {
        let key = try Secret.apiKey()
        let all = await withTaskGroup(of: (Int, Outcome).self) { group in
            for (i, w) in ways.enumerated() { group.addTask { (i, await trial(i, w, key, p)) } }
            var got: [Int: Outcome] = [:]
            for await (i, o) in group { got[i] = o }
            return ways.indices.compactMap { got[$0] }
        }
        all.flatMap(\.lines).forEach(say)
        for w in Way.allCases {
            let mine = all.filter { $0.way == w }
            guard !mine.isEmpty else { continue }
            let mid = percentile(mine.compactMap(\.act), 0.5).map { "\(Int($0 * 1000)) 毫秒" } ?? "没等到"
            say("【\(w.rawValue)】说完到新动作的中位数 \(mid)，改对 \(mine.filter(\.isRight).count)/\(mine.count)")
        }
        say(String(format: "一共花了约 $%.3f", all.reduce(0) { $0 + $1.dollars }))
    }

    private static func trial(_ i: Int, _ way: Way, _ key: String, _ p: Preferences) async -> Outcome {
        let (first, second) = pairs[i % pairs.count], name = "第 \(i + 1) 场（\(way.rawValue)）"
        var o = Outcome()
        o.way = way
        do {
            // 先把话备好，免得会话开着干等。
            let a = try FakeMic.speech("帮我在备忘录里新建一条，写上，\(first)。"), b = try FakeMic.speech("等一下，改成，\(second)。")
            let record = try Recorder("interrupt-\(i + 1)-\(way)")
            let r = LiveRun(key: key, record: record, preferences: p)
            try await r.open()
            await r.holdDoing()
            _ = await r.speak(a)
            guard await r.wait(20, until: { !$0.held.isEmpty }) else {
                o.lines = ["\(name)：20 秒没等到动手的调用，听成“\(await r.heard)”"]
                await r.close()
                o.dollars = await r.dollars(p)
                return o
            }
            // 让它把“好，我来”说完，免得两边的话叠在一起。
            try? await Task.sleep(nanoseconds: 700_000_000)
            let count = await r.delegations.count, before = await r.problems.count, heard = await r.heard.count
            let end = await r.speak(b)
            var words = second, from = end, how = ""
            // 转写停了 0.35 秒，才算听全。
            func settled() async {
                _ = await r.wait(3, until: { $0.heard.count > heard && now() - $0.heardAt > 0.35 && now() - end > 0.6 })
                words = String(await r.heard.dropFirst(heard)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            switch way {
            case .wait:
                if await r.wait(6, until: { $0.delegations.count > count }) { how = "自己转交了" } else {
                    how = "没有转交，补发"
                    from = now()
                    await r.amend(second)
                }
            case .drop:
                await settled()
                from = now()
                await r.dropOnly()
                if await r.wait(5, until: { $0.delegations.count > count }) {
                    how = "作废后 \(ms(from, await r.delegations[count].at))转交了"
                } else {
                    how = "作废后 5 秒没有转交，补发"
                    await r.amend(words, withScreen: true)
                }
            case .amend, .unanswered:
                await settled()
                from = now()
                how = "说完后 \(ms(end, from))补发“\(words)”"
                await r.amend(words, withScreen: true, answers: way == .amend)
            }
            let start = from
            _ = await r.wait(12, until: { r in r.calls.contains { $0.at >= start && $0.revision != nil && FakeDesk.isDoing($0.name) } })
            let fresh = await r.calls.filter { $0.at >= start && $0.revision != nil }
            _ = await r.wait(15, until: { !$0.isWorking })
            let done = await r.delegations.count
            // 做完再等一会儿，看排队的那次转交会不会冒出来，又会不会重做一遍。
            _ = await r.wait(4, until: { $0.delegations.count > done })
            _ = await r.wait(10, until: { !$0.isWorking })
            let desk = await r.desk, late = await r.delegations.count - done
            let redone = await r.calls.filter { c in FakeDesk.isDoing(c.name) }.map(\.name)
            o.isRight = desk.body.contains(second) && !desk.body.contains(first) && desk.created == 1
            o.act = fresh.first { FakeDesk.isDoing($0.name) }.map { $0.at - end }
            let new = Array(await r.problems.dropFirst(before))
            o.lines = ["\(name)：\(how)；说完到第一个新调用 \(ms(end, fresh.first?.at))，到第一个新动作 \(ms(end, fresh.first { FakeDesk.isDoing($0.name) }?.at))",
                       "  备忘录里是“\(desk.body)”，新建了 \(desk.created) 条，\(o.isRight ? "对" : "不对")；做完后又冒出 \(late) 次转交；动作 \(redone.joined(separator: "→"))\(new.isEmpty ? "" : "；报错 \(new)")",
                       "  它说“\(await r.said)”"]
            await r.close()
            o.dollars = await r.dollars(p)
        } catch {
            o.lines = ["\(name)：没做成，\(error)"]
        }
        return o
    }
}

/// 验证四的另一半：喊停之后，下一句话还能不能转交出来。
enum StopSpike {
    static func run(_ p: Preferences) async throws {
        let key = try Secret.apiKey()
        let all = await withTaskGroup(of: (Int, [String], Double).self) { group in
            for (i, drains) in [false, true, true].enumerated() {
                group.addTask {
                    let r = await trial(i, drains, key, p)
                    return (i, r.0, r.1)
                }
            }
            var got: [(Int, [String], Double)] = []
            for await o in group { got.append(o) }
            return got.sorted { $0.0 < $1.0 }
        }
        all.flatMap(\.1).forEach(say)
        say(String(format: "一共花了约 $%.3f", all.reduce(0) { $0 + $1.2 }))
    }

    private static func trial(_ i: Int, _ drains: Bool, _ key: String, _ p: Preferences) async -> ([String], Double) {
        let name = "第 \(i + 1) 场（喊停后\(drains ? "让后台走一轮收尾" : "什么都不发")）"
        do {
            let a = try FakeMic.speech("帮我在备忘录里新建一条，写上，买牛奶。"), stop = try FakeMic.speech("停。"), c = try FakeMic.speech("帮我在备忘录里新建一条，写上，交房租。")
            let r = LiveRun(key: key, record: try Recorder("stop-\(i + 1)-\(drains ? "drain" : "plain")"), preferences: p)
            try await r.open()
            await r.holdDoing()
            _ = await r.speak(a)
            guard await r.wait(20, until: { !$0.held.isEmpty }) else {
                await r.close()
                return (["\(name)：没等到动手的调用"], await r.dollars(p))
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            _ = await r.speak(stop)
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            let before = await r.delegations.count, calls = await r.calls.count, said = await r.said.count
            await r.stop(drains: drains)
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let extra = await r.delegations.count - before, stray = await r.calls.dropFirst(calls).map(\.name)
            let count = await r.delegations.count
            let end = await r.speak(c)
            let came = await r.wait(8, until: { $0.delegations.count > count })
            _ = await r.wait(12, until: { came && !$0.isWorking && $0.desk.body.contains("房租") })
            let desk = await r.desk, problems = await r.problems
            var lines = ["\(name)：停下后 3 秒内又来了 \(extra) 次转交、\(stray.count) 个调用 \(stray)；它说“\(await r.said.dropFirst(said))”",
                         "  新的一句：\(came ? "说完 \(ms(end, await r.delegations[count].at))后转交了" : "8 秒没有转交")，备忘录里是“\(desk.body)”，新建了 \(desk.created) 条"]
            if !problems.isEmpty { lines.append("  报错 \(problems)") }
            await r.close()
            return (lines, await r.dollars(p))
        } catch {
            return (["\(name)：没做成，\(error)"], 0)
        }
    }
}
