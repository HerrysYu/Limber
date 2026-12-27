import Foundation

/// 用户说的一句话大概是什么意思。只认很短、很明确的说法，其余都交给模型。
public enum UtteranceKind: Equatable, Sendable {
    /// 什么都没听清。
    case empty
    /// 随口应一声，接着做就行。
    case backchannel
    /// 喊停。
    case stop
    /// 先别动，等他想好。
    case hold
    /// 接着做。
    case go
    /// 有内容，可能是补充或改主意。
    case content
}

public enum Utterance {
    static let backchannels: Set<String> = [
        "嗯", "嗯嗯", "嗯哼", "哦", "噢", "喔", "啊", "好", "好的", "好嘞", "好好", "行", "对", "对对", "对对对", "是", "是的", "没错",
        "ok", "okay", "okey", "yeah", "yep", "yes", "right", "uh-huh", "uh huh", "mm-hmm", "mm hmm", "mhm", "hmm", "cool", "good", "nice"
    ]
    static let stops: Set<String> = [
        "停", "停停", "停停停", "停下", "停下来", "快停", "别动", "别动了", "住手", "停手", "不要动", "别做了", "不做了", "够了",
        "stop", "stop it", "stop stop", "halt", "freeze"
    ]
    static let holds: Set<String> = [
        "停一下", "停一停", "先停一下", "等等", "等一下", "等下", "等会", "等会儿", "等一等", "稍等", "慢着", "先别", "先等等", "先别动", "wait", "hold on", "wait a second", "one second", "hang on"
    ]
    static let goes: Set<String> = [
        "继续", "接着", "接着做", "接着来", "继续吧", "继续做", "没事继续", "go on", "continue", "keep going", "carry on", "go ahead"
    ]
    static let yeses: Set<String> = [
        "可以", "可以的", "行", "行吧", "好", "好的", "好吧", "是", "是的", "对", "没问题", "同意", "允许", "确认", "确定", "发", "发吧", "发送", "发出去", "发出去吧",
        "付", "付吧", "付款", "删", "删吧", "删掉", "删掉吧", "盖掉", "盖掉吧", "替换", "替换吧", "按吧", "点吧", "做吧",
        "yes", "yes please", "yeah", "yep", "sure", "ok", "okay", "go ahead", "do it", "send it", "confirm", "please do"
    ]
    static let noes: Set<String> = [
        "不", "不要", "不行", "不可以", "别", "别发", "先不发", "先不", "先不要", "先别", "不发", "不付", "先不付", "别删", "不删", "留着", "先不盖", "别盖", "不用", "不用了", "算了", "取消", "停", "等等", "等一下",
        "no", "nope", "don't", "do not", "cancel", "stop", "wait", "not yet", "no thanks"
    ]

    /// 去掉标点、语气词和多余的空格。
    public static func clean(_ text: String) -> String {
        let marks = CharacterSet.punctuationCharacters.union(.symbols).subtracting(CharacterSet(charactersIn: "'’-"))
        let bare = String(String.UnicodeScalarView(text.lowercased().unicodeScalars.map { marks.contains($0) ? " " : $0 }))
        var s = bare.replacingOccurrences(of: "’", with: "'").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        // 中文之间的空格没有意义。
        if s.unicodeScalars.contains(where: { $0.value >= 0x4E00 && $0.value <= 0x9FFF }) { s = s.filter { $0 != " " } }
        let tails = ["啊", "呀", "哦", "啦", "了啦", "吧啊"], heads = ["呃", "额", "那个", "嗯"]
        for h in heads where s.hasPrefix(h) && s.count > h.count { s.removeFirst(h.count) }
        for t in tails where s.hasSuffix(t) && s.count > t.count { s.removeLast(t.count) }
        return s
    }

    public static func kind(of text: String) -> UtteranceKind {
        let s = clean(text)
        if s.isEmpty { return .empty }
        if stops.contains(s) { return .stop }
        if holds.contains(s) { return .hold }
        if goes.contains(s) { return .go }
        return backchannels.contains(s) ? .backchannel : .content
    }

    /// 正等着点头时，这句话算同意、不同意，还是另有想法。
    ///
    /// 只有整句都是同意的说法才算同意。“可以，但标题先改一下”不算。“嗯”太含糊，也不算。
    public static func consent(_ text: String) -> Bool? {
        let s = clean(text)
        if noes.contains(s) { return false }
        return yeses.contains(s) ? true : nil
    }
}
