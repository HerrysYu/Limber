import Foundation

/// GPT-Live 会话里来往的消息。
///
/// 字段名以 OpenAI 的 Live API 文档为准（2026 年 12 月）：
/// https://developers.openai.com/api/docs/guides/live-delegation.md?delegation-mode=responses
/// https://developers.openai.com/api/docs/guides/voice-server-controls.md?api=live
/// 没见过的消息一律归到 `other`，不报错，这套接口更新很快。
public struct LiveMessage: Sendable, Equatable {
    /// 断线重连会重放前 3 秒，靠它去重。
    public var eventID: String?
    public var event: LiveEvent
    /// 单独放在消息上，旧的事件消费者不用新增分支。
    public var usageSeconds: Double?
    public var videoSeconds: Double?

    public init(eventID: String?, event: LiveEvent, usageSeconds: Double? = nil, videoSeconds: Double? = nil) {
        self.eventID = eventID
        self.event = event
        self.usageSeconds = usageSeconds
        self.videoSeconds = videoSeconds
    }
}

public enum LiveEvent: Sendable, Equatable {
    case started(sessionID: String)
    case closed(reason: String, seconds: Double?)
    /// GPT-Live 把一件事转交给了后台模型。
    case delegated(id: String, responseID: String?)
    /// 后台模型那边的事件。实测每一轮都带 `delegationID`，打字下指令和本地补发也带；文档说可能为空，所以留着。
    case backend(delegationID: String?, BackendEvent)
    /// 用户说的话，一小段一小段来，没有“说完了”的信号。
    case heard(String)
    /// GPT-Live 说的话。
    case said(String)
    /// 闲太久，云端停了推理；用户一开口就会恢复。
    case dozed
    case woke
    case failure(code: String, message: String, param: String?)
    case other(String)
}

public enum BackendEvent: Sendable, Equatable {
    case roundStarted(responseID: String)
    /// 模型开始写一次工具调用，名字已知，参数还在路上。
    case callOpened(itemID: String, callID: String, name: String)
    case argumentsDelta(itemID: String, delta: String)
    case callReady(FunctionCall)
    case text(String)
    case roundEnded(responseID: String, ok: Bool, usage: TokenUsage?, problem: String?)
    case other(String)
}

public struct FunctionCall: Sendable, Equatable {
    public var callID: String
    public var itemID: String?
    public var name: String
    /// 原样的参数文字。解析失败要告诉模型，不能悄悄丢掉。
    public var arguments: String

    public init(callID: String, itemID: String? = nil, name: String, arguments: String) {
        self.callID = callID
        self.itemID = itemID
        self.name = name
        self.arguments = arguments
    }
}

public struct TokenUsage: Sendable, Equatable {
    public var input: Int
    public var cached: Int
    public var output: Int
    public init(input: Int, cached: Int, output: Int) {
        self.input = input
        self.cached = cached
        self.output = output
    }
}

extension LiveMessage {
    public static func parse(_ text: String) -> LiveMessage? {
        guard let j = JSON.parse(text), let type = j["type"]?.string else { return nil }
        let tracksUsage = type == "session.usage.updated" || type == "session.closed"
        return LiveMessage(eventID: j["event_id"]?.string, event: event(type, j),
                           usageSeconds: tracksUsage ? validatedUsageSeconds(j) : nil,
                           videoSeconds: tracksUsage ? validatedVideoSeconds(j) : nil)
    }

    private static func validatedUsageSeconds(_ j: JSON) -> Double? { validSeconds(j["usage"]?["seconds"]) }

    private static func validatedVideoSeconds(_ j: JSON) -> Double? {
        guard let total = validatedUsageSeconds(j), let video = validSeconds(j["usage"]?["video_seconds"]), video <= total else { return nil }
        return video
    }

    private static func validSeconds(_ value: JSON?) -> Double? {
        guard let seconds = value?.number, seconds.isFinite, seconds >= 0 else { return nil }
        return seconds
    }

    private static func event(_ type: String, _ j: JSON) -> LiveEvent {
        switch type {
        case "session.started":
            return .started(sessionID: j["session"]?["id"]?.string ?? "")
        case "session.closed":
            return .closed(reason: j["reason"]?.string ?? "unknown", seconds: validatedUsageSeconds(j))
        case "session.delegation.created":
            guard let d = j["delegation"], let id = d["id"]?.string else { return .other(type) }
            return .delegated(id: id, responseID: d["response_id"]?.string)
        case "response.event":
            guard let e = j["event"], let inner = e["type"]?.string else { return .other(type) }
            return .backend(delegationID: j["delegation_id"]?.string, backend(inner, e))
        case "session.input_transcript.delta":
            return .heard(j["delta"]?.string ?? "")
        case "session.output_transcript.delta":
            return .said(j["delta"]?.string ?? "")
        case "session.paused":
            return .dozed
        case "session.resumed":
            return .woke
        case "error":
            let e = j["error"]
            return .failure(code: e?["code"]?.string ?? e?["type"]?.string ?? "unknown",
                            message: e?["message"]?.string ?? "", param: e?["param"]?.string)
        default:
            return .other(type)
        }
    }

    private static func backend(_ type: String, _ e: JSON) -> BackendEvent {
        switch type {
        case "response.created":
            return .roundStarted(responseID: e["response"]?["id"]?.string ?? "")
        case "response.output_item.added":
            guard let item = e["item"], item["type"]?.string == "function_call",
                  let id = item["id"]?.string, let call = item["call_id"]?.string, let name = item["name"]?.string
            else { return .other(type) }
            return .callOpened(itemID: id, callID: call, name: name)
        case "response.function_call_arguments.delta":
            guard let id = e["item_id"]?.string else { return .other(type) }
            return .argumentsDelta(itemID: id, delta: e["delta"]?.string ?? "")
        case "response.output_item.done":
            guard let item = e["item"], item["type"]?.string == "function_call",
                  let call = item["call_id"]?.string, let name = item["name"]?.string
            else { return .other(type) }
            return .callReady(FunctionCall(callID: call, itemID: item["id"]?.string, name: name,
                                           arguments: item["arguments"]?.string ?? ""))
        case "response.output_text.done":
            return .text(e["text"]?.string ?? "")
        case "response.completed", "response.incomplete", "response.failed", "response.cancelled":
            let r = e["response"]
            var usage: TokenUsage?
            if let u = r?["usage"], let input = u["input_tokens"]?.int {
                usage = TokenUsage(input: input, cached: u["input_tokens_details"]?["cached_tokens"]?.int ?? 0,
                                   output: u["output_tokens"]?.int ?? 0)
            }
            return .roundEnded(responseID: r?["id"]?.string ?? "", ok: type == "response.completed", usage: usage,
                               problem: r?["error"]?["message"]?.string ?? r?["incomplete_details"]?["reason"]?.string)
        default:
            return .other(type)
        }
    }
}

/// 要附给模型看的一张图。不叫 `Picture`：苹果的老图形库里有同名类型，在 Mac 上会撞。
public struct Shot: Sendable, Equatable {
    public var data: Data
    public var mime: String
    public var width: Int
    public var height: Int
    public init(data: Data, mime: String, width: Int, height: Int) {
        self.data = data
        self.mime = mime
        self.width = width
        self.height = height
    }
}

/// 往会话里发的命令。
public enum LiveCommand {
    /// 一次工具调用的文字结果。每个调用只能回一次，少回一条后面的请求会被拒绝。
    public static func toolOutput(callID: String, text: String) -> JSON {
        ["type": "response.item.create",
         "item": ["type": "function_call_output", "call_id": .string(callID), "output": .string(text)]]
    }

    /// 给后台模型的一条用户消息，可以带图。
    public static func userMessage(_ text: String, pictures: [Shot] = []) -> JSON {
        var content: [JSON] = [["type": "input_text", "text": .string(text)]]
        content += pictures.map { p in
            ["type": "input_image", "image_url": .string("data:\(p.mime);base64," + p.data.base64EncodedString()),
             "detail": "original"]
        }
        return ["type": "response.item.create",
                "item": ["type": "message", "role": "user", "content": .array(content)]]
    }

    public static let respond: JSON = ["type": "response.create"]
    public static let close: JSON = ["type": "session.close"]

    /// 悄悄告诉 GPT-Live 进展，用户问起时它答得上来。一条最多 500 token。
    public static func thinking(_ text: String) -> JSON {
        ["type": "session.thinking.append", "delegation_id": nil, "content": .string(clip(text))]
    }

    /// 让 GPT-Live 现在就按这句话做，比如开口问用户。
    public static func instruct(_ text: String) -> JSON {
        ["type": "session.instructions.append", "delegation_id": nil, "content": .string(clip(text))]
    }

    /// 中途换后台模型或推理强度，会话不用重开。
    public static func updateBackend(_ fields: [JSON.Field]) -> JSON {
        ["type": "session.update",
         "session": ["delegation": ["type": "responses", "responses": .object(fields)]]]
    }

    /// 中文一个字最多约一个半 token，300 字稳稳在 500 token 以内。
    static func clip(_ s: String) -> String { s.count <= 300 ? s : String(s.prefix(299)) + "…" }
}

/// 从还没写完的参数里先读出坐标，让身体抢跑。
///
/// 数字后面跟着逗号、右括号或空白才算写完，免得把 `12` 当成 `1216` 的开头。
public struct PartialArguments: Sendable {
    private var text = ""
    public init() {}

    public mutating func add(_ delta: String) { text += delta }

    public func number(_ key: String) -> Double? {
        guard let at = text.range(of: "\"\(key)\"") else { return nil }
        var rest = text[at.upperBound...].drop(while: \.isWhitespace)
        guard rest.first == ":" else { return nil }
        rest = rest.dropFirst().drop(while: \.isWhitespace)
        let digits = rest.prefix { $0.isNumber || "+-.eE".contains($0) }
        guard !digits.isEmpty, let next = rest.dropFirst(digits.count).first, ",} \n\t".contains(next) else { return nil }
        return Double(digits)
    }

    public func point(_ x: String = "x", _ y: String = "y") -> Vec? {
        guard let a = number(x), let b = number(y) else { return nil }
        return Vec(a, b)
    }
}
