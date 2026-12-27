import Foundation
import LimberCore
import LimberOperator

struct Oops: Error, CustomStringConvertible {
    var description: String
    init(_ s: String) { description = s }
}

func say(_ s: String) {
    print(s)
    fflush(stdout)
}

func now() -> Double { ProcessInfo.processInfo.systemUptime }
func ms(_ from: Double, _ to: Double?) -> String { to.map { "\(Int((($0 - from) * 1000).rounded())) 毫秒" } ?? "没等到" }

let outFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("out")

enum Secret {
    /// 用系统自带的 security 读，不弹窗。key 只经过管道进内存，不进参数、环境变量和日志。
    static func apiKey() throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "limber.openai", "-a", "openai", "-w"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("sk-") else { throw Oops("钥匙串里没有 key。先跑：zsh scripts/save-key.sh") }
        return key
    }
}

/// 来往的消息逐条存下来，事后好查。声音和图片只记长短。
final class Recorder: @unchecked Sendable {
    let url: URL
    private let handle: FileHandle
    private let lock = NSLock()
    private let start = now()

    init(_ name: String) throws {
        let f = DateFormatter()
        f.dateFormat = "MMdd-HHmmss"
        url = outFolder.appendingPathComponent("\(name)-\(f.string(from: Date())).jsonl")
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ way: String, _ j: JSON) {
        let line: JSON = ["ms": .number(((now() - start) * 1000).rounded()), "way": .string(way), "message": Self.brief(j)]
        lock.withLock { try? handle.write(contentsOf: Data((line.text + "\n").utf8)) }
    }

    static func brief(_ j: JSON) -> JSON {
        switch j {
        case .string(let s) where s.count > 600: return .string(String(s.prefix(200)) + "…（共 \(s.count) 字）")
        case .array(let a): return .array(a.map(brief))
        case .object(let f): return .object(f.map { .init($0.key, brief($0.value)) })
        default: return j
        }
    }
}

/// 一条 WebSocket。`path` 为空就是主连接，`/{id}/attach` 就是旁路。
final class LiveSocket: @unchecked Sendable {
    struct Incoming: Sendable {
        var at: Double
        var event: LiveEvent
        var id: String?
        var raw: JSON
    }

    let incoming: AsyncStream<Incoming>
    private let feed: AsyncStream<Incoming>.Continuation
    private let task: URLSessionWebSocketTask
    private let record: Recorder

    init(_ path: String = "", key: String, record: Recorder) {
        var r = URLRequest(url: URL(string: "wss://api.openai.com/v1/live/sessions" + path)!)
        r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        task = URLSession(configuration: .ephemeral).webSocketTask(with: r)
        // 默认只收 1 MB，带图的消息会被掐断。
        task.maximumMessageSize = 64 << 20
        self.record = record
        (incoming, feed) = AsyncStream.makeStream()
        task.resume()
        listen()
    }

    func send(_ j: JSON) {
        if j["type"]?.string != "session.input_audio.append" { record.write("发", j) }
        task.send(.string(j.text)) { if let e = $0 { say("  发送失败：\(e.localizedDescription)") } }
    }

    private func listen() {
        task.receive { [self] result in
            switch result {
            case .success(let m):
                var text = ""
                if case .string(let s) = m { text = s }
                if case .data(let d) = m { text = String(decoding: d, as: UTF8.self) }
                if let raw = JSON.parse(text), let parsed = LiveMessage.parse(text) {
                    let type = raw["type"]?.string ?? ""
                    if type != "session.output_audio.delta", type != "session.input_audio.append" { record.write("收", raw) }
                    feed.yield(Incoming(at: now(), event: parsed.event, id: parsed.eventID, raw: raw))
                }
                listen()
            case .failure(let e):
                let why = task.closeReason.map { String(decoding: $0, as: UTF8.self) } ?? e.localizedDescription
                if let r = task.response as? HTTPURLResponse, r.statusCode != 101 { say("  连不上：HTTP \(r.statusCode)") }
                record.write("断", ["code": .number(Double(task.closeCode.rawValue)), "why": .string(why)])
                feed.finish()
            }
        }
    }

    func drop() { task.cancel(with: .normalClosure, reason: nil) }
}

/// 假装用户说话：系统朗读成 24 kHz 单声道，再按真实速度一小块一小块地送。没话说时送静音。
final class FakeMic: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mic", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var pending = Data()
    private var waiter: CheckedContinuation<Double, Never>?
    /// 40 毫秒一块。
    private let chunk = 24_000 * 2 * 40 / 1000

    static func speech(_ text: String) throws -> Data {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("limber-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-v", "Tingting", "-o", file.path, "--file-format=WAVE", "--data-format=LEI16@24000", text]
        try p.run()
        p.waitUntilExit()
        let wav = try Data(contentsOf: file)
        guard let at = wav.range(of: Data("data".utf8)) else { throw Oops("朗读出来的声音读不懂") }
        return trimmed(wav.subdata(in: (at.upperBound + 4)..<wav.count))
    }

    /// 朗读的结尾带一截静音，去掉它，“说完”的时刻才准。
    private static func trimmed(_ pcm: Data) -> Data {
        let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        guard let last = samples.lastIndex(where: { abs(Int($0)) > 300 }) else { return pcm }
        return pcm.prefix((last + 1) * 2)
    }

    func start(_ send: @escaping @Sendable (JSON) -> Void) {
        let t = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        t.schedule(deadline: .now(), repeating: .milliseconds(40), leeway: .milliseconds(1))
        t.setEventHandler { [self] in
            var part = pending.prefix(chunk)
            pending.removeFirst(part.count)
            if part.count < chunk { part.append(Data(count: chunk - part.count)) }
            send(["type": "session.input_audio.append", "audio": .string(part.base64EncodedString())])
            if pending.isEmpty, let w = waiter {
                waiter = nil
                w.resume(returning: now())
            }
        }
        t.resume()
        timer = t
    }

    /// 说一句，说完才返回，返回说完的时刻。
    func say(_ pcm: Data) async -> Double {
        await withCheckedContinuation { k in
            queue.async { [self] in
                pending.append(pcm)
                waiter = k
            }
        }
    }

    func stop() { timer?.cancel() }
}

/// 假桌面：一个备忘录窗口。只回文字，不碰真的电脑。
struct FakeDesk {
    var hasNote = false
    var body = ""
    /// 新建过几条。同一件事做了两遍，这里会变成 2。
    var created = 0
    var screen: String { reading.text }

    private var reading: UIReading {
        var e = [UIElement(id: 1, role: "button", title: "新建备忘录", frame: Box(520, 60, 32, 28), canPress: true),
                 UIElement(id: 2, role: "list", title: "所有备忘录", frame: Box(200, 100, 260, 700), note: "2 行")]
        if hasNote {
            e.append(UIElement(id: 3, role: "textarea", title: "备忘录正文", value: body, frame: Box(480, 100, 900, 700),
                               isFocused: true, canSetValue: true))
        }
        return UIReading(appName: "备忘录", bundleID: "com.apple.Notes", windowTitle: "所有备忘录", elements: e)
    }

    /// 会不会改动东西。打断实验要扣住的就是这一类。
    static func isDoing(_ name: String) -> Bool { ["press", "set_text", "type_text", "keys", "click"].contains(name) }

    mutating func run(_ call: FunctionCall) -> String {
        switch ToolRequest.parse(call) {
        case .failure(let p): return "failed：\(p.text)"
        case .success(let r):
            let old = reading
            switch r {
            case .readUI: return reading.text
            case .openApp(let n): return "打开了\(n)。\n\(reading.text)"
            case .updatePlan: return "记下了。"
            case .look: return "图在后面。"
            case .press(1, _): (hasNote, body, created) = (true, "", created + 1)
            case .setText(3, let t): body = t
            case .typeText(let t) where hasNote: body += t
            case .keys(let c, _):
                if c.contains(KeyChord(key: "n", modifiers: .command)) { (hasNote, body, created) = (true, "", created + 1) }
                if c.contains(where: \.isReturn) { body += "\n" }
                if c.contains(where: \.isDelete) { body = "" }
            default: break
            }
            return "做了 \(call.name)。\n变化：\(UIDiff(from: old, to: reading).text())"
        }
    }
}
