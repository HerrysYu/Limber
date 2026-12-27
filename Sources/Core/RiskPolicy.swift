import Foundation

/// 动手前要先问用户的那几类事。
public enum RiskKind: String, Codable, CaseIterable, Sendable {
    case send, pay, delete, overwrite, custom

    /// 浮窗标题。
    public var question: String {
        switch self {
        case .send: return "要发出去吗？"
        case .pay: return "要付这笔钱吗？"
        case .delete: return "要删掉吗？"
        case .overwrite: return "已经有同名文件，要盖掉吗？"
        case .custom: return "要按这个吗？"
        }
    }

    public var yes: String {
        switch self {
        case .send: return "发送"
        case .pay: return "付款"
        case .delete: return "删掉"
        case .overwrite: return "盖掉"
        case .custom: return "按"
        }
    }

    public var no: String {
        switch self {
        case .send: return "先不发"
        case .pay: return "先不付"
        case .delete: return "留着"
        case .overwrite: return "先不盖"
        case .custom: return "先不按"
        }
    }
}

/// 按按钮名称和快捷键认高风险动作。由本地程序拦，不靠模型自觉。
public struct RiskPolicy: Codable, Equatable, Sendable {
    public var enabled: Set<RiskKind> = Set(RiskKind.allCases)
    /// 用户自己加的词。
    public var customWords: [String] = ["提交", "发布"]

    public init() {}

    static let words: [(RiskKind, [String])] = [
        (.pay, ["付款", "支付", "转账", "下单", "购买", "买单", "结账", "提交订单", "订阅", "充值", "打赏", "付錢", "結帳", "購買",
                "pay", "pay now", "buy", "buy now", "purchase", "place order", "place your order", "checkout",
                "check out", "subscribe", "transfer", "send money", "donate"]),
        (.delete, ["删除", "移到废纸篓", "移到垃圾桶", "清倒废纸篓", "清空", "抹掉", "永久删除", "丢弃", "刪除", "移除",
                   "delete", "move to trash", "move to bin", "empty trash", "empty bin", "erase", "remove", "discard"]),
        (.overwrite, ["替换", "覆盖", "取代", "覆寫", "replace", "overwrite"]),
        (.send, ["发送", "发出", "寄出", "传送", "送出", "发表", "发帖", "回复全部", "發送", "傳送",
                 "send", "send now", "send message", "send email", "send mail", "post", "publish", "tweet", "reply all"])
    ]

    /// 回车就等于发送的应用。
    static let returnSends: Set<String> = [
        "com.tencent.xinWeChat", "com.tencent.qq", "com.tencent.WeWorkMac", "com.apple.MobileSMS",
        "com.tinyspeck.slackmacgap", "com.hnc.Discord", "ru.keepcoder.Telegram", "org.telegram.desktop",
        "net.whatsapp.WhatsApp", "com.microsoft.teams2", "com.electron.lark", "com.bytedance.macos.feishu",
        "com.alibaba.DingTalkMac", "jp.naver.line.mac", "org.whispersystems.signal-desktop"
    ]

    /// 开头是这些字的按钮，意思正好相反。
    static let negations = ["取消", "不", "别", "撤销", "停止", "暂不", "cancel", "don't", "don’t", "do not", "undo", "stop"]

    /// 要按的这个东西叫 `title`，算不算高风险。
    ///
    /// `surroundings` 是同一个窗口里的其他文字。“替换”在编辑器里很常见，只有旁边写着文件已存在才算覆盖文件。
    public func assess(title: String, surroundings: [String] = []) -> RiskKind? {
        let t = Self.normalize(title)
        guard !t.isEmpty, !Self.negations.contains(where: t.hasPrefix) else { return nil }
        for (kind, list) in Self.words where enabled.contains(kind) {
            guard list.contains(where: { Self.matches(t, $0) }) else { continue }
            if kind == .overwrite, !Self.saysFileExists(surroundings) { continue }
            return kind
        }
        if enabled.contains(.custom), customWords.contains(where: { Self.matches(t, Self.normalize($0)) }) {
            return .custom
        }
        return nil
    }

    static func saysFileExists(_ texts: [String]) -> Bool {
        let signs = ["已存在", "已经存在", "已有", "要替换", "already exists", "do you want to replace", "replace it"]
        return texts.contains { t in
            let t = normalize(t)
            return signs.contains(where: t.contains)
        }
    }

    /// 组合键算不算高风险。`focusIsText` 表示焦点在文字框里。
    public func assess(chord: KeyChord, bundleID: String, focusIsText: Bool) -> RiskKind? {
        let kind: RiskKind?
        switch (chord.key, chord.modifiers) {
        case ("return", let m) where m.contains(.command):
            kind = .send
        case ("return", []) where focusIsText && Self.returnSends.contains(bundleID):
            kind = .send
        case ("d", [.command, .shift]) where bundleID == "com.apple.mail":
            kind = .send
        case ("delete", let m) where m.contains(.command) && !focusIsText:
            kind = .delete
        case ("delete", []) where bundleID == "com.apple.mail" && !focusIsText:
            kind = .delete
        default:
            kind = nil
        }
        return kind.flatMap { enabled.contains($0) ? $0 : nil }
    }

    static func normalize(_ s: String) -> String {
        let trimmed = s.lowercased().filter { !"…\u{200B}\u{FEFF}".contains($0) }
        return trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// 按钮名通常很短。中文看包不包含，但太长的多半是正文或链接标题，不算；英文要整词。
    static func matches(_ title: String, _ word: String) -> Bool {
        guard !word.isEmpty else { return false }
        if title == word { return true }
        let isLatin = word.unicodeScalars.allSatisfy { $0.isASCII }
        if isLatin {
            guard title.count <= word.count + 24 else { return false }
            return (" " + title.map { $0.isLetter || $0.isNumber ? String($0) : " " }.joined() + " ").contains(" " + word + " ")
        }
        // “发 送”中间有空格的也认。
        let squeezed = title.filter { !$0.isWhitespace }
        return squeezed.count <= word.count + 8 && squeezed.contains(word)
    }
}
