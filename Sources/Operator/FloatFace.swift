import LimberCore

/// 浮窗右边那个按钮。
public enum FloatButton: Equatable, Sendable {
    case stop, carryOn, leave

    public var title: String {
        switch self {
        case .stop: return "停"
        case .carryOn: return "接着做"
        case .leave: return "收工"
        }
    }
}

/// 每种状态在浮窗上写什么、绸带什么样、按钮干什么。
extension Status.Mood {
    public var tag: String {
        switch self {
        case .idle: return "在这儿"
        case .listening: return "在听"
        case .thinking: return "在想"
        case .acting: return "在做"
        case .yielded: return "让给你了"
        case .asking: return "等你点头"
        case .stopped: return "停了"
        case .done: return "好了"
        case .offline: return "断开了"
        case .unable: return "做不了"
        }
    }

    public var ribbon: RibbonMood {
        switch self {
        case .idle: return .idle
        case .listening: return .listening
        case .thinking: return .thinking
        case .acting: return .acting
        case .yielded: return .yielded
        case .asking: return .asking
        case .done: return .done
        case .stopped, .offline, .unable: return .stopped
        }
    }

    public var button: FloatButton {
        switch self {
        case .stopped: return .carryOn
        case .offline: return .leave
        default: return .stop
        }
    }

    /// 绸带会不会自己动。不动的状态不用一帧帧画，省电。
    public var ribbonMoves: Bool { ribbon.drift != 0 || ribbon.roll != 0 }
}
