import Foundation

/// 一段在幕后跑的代码：终端命令，或者 Python。不碰界面，很多事比点来点去快。
public struct Script: Equatable, Sendable {
    public enum Language: String, Sendable { case terminal, python }

    public var language: Language
    public var code: String
    /// 模型用一句短话说在做什么。浮窗和便签上显示它，不显示代码。
    public var doing: String

    public init(_ language: Language, _ code: String, doing: String = "") {
        self.language = language
        self.code = code
        self.doing = doing
    }

    public var title: String {
        if !doing.isEmpty { return doing }
        return language == .python ? "跑一段 Python" : "跑一条命令"
    }
}

public struct ScriptReport: Equatable, Sendable {
    /// 正常输出和报错混在一起，按先后排。
    public var output: String
    /// 0 是成了。被信号打断的，是 128 加上信号的编号。
    public var status: Int32
    public var milliseconds: Int
    /// Python 重新开过，之前的变量都没了。
    public var forgot: Bool

    public init(output: String = "", status: Int32 = 0, milliseconds: Int = 0, forgot: Bool = false) {
        self.output = output
        self.status = status
        self.milliseconds = milliseconds
        self.forgot = forgot
    }
}

public enum ScriptOutcome: Equatable, Sendable {
    /// 自己跑完了，退出码不一定是 0。
    case finished(ScriptReport)
    /// 太久没完，停掉了。
    case timedOut(ScriptReport)
    /// 被撤掉了。可能一行没跑，也可能跑了一半。
    case cancelled
    /// 根本跑不起来，原因会原样回给模型。
    case unavailable(String)
}

public enum ScriptOutput {
    /// 太长就留头留尾。模型要的多半在两头，全给又慢又贵。
    public static func trim(_ text: String, limit: Int = 6000) -> String {
        let clean = text.trimmingCharacters(in: .newlines)
        let count = clean.count
        guard count > limit else { return clean }
        let head = limit * 2 / 3, tail = limit - head
        return "\(clean.prefix(head))\n……中间省掉 \(count - limit) 个字……\n\(clean.suffix(tail))"
    }
}
