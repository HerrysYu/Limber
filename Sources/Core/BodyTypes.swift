import Foundation

public enum MouseButton: String, Codable, Sendable {
    case left, right
}

public struct Modifiers: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = Modifiers(rawValue: 1)
    public static let shift = Modifiers(rawValue: 2)
    public static let option = Modifiers(rawValue: 4)
    public static let control = Modifiers(rawValue: 8)
    public static let function = Modifiers(rawValue: 16)
}

/// 一次组合键，例如 `cmd+s`。`key` 是规范化后的名字，见 `KeyChord.parse`。
public struct KeyChord: Hashable, Codable, Sendable {
    public var key: String
    public var modifiers: Modifiers

    public init(key: String, modifiers: Modifiers = []) {
        self.key = key
        self.modifiers = modifiers
    }
}

/// 交给身体做的一件事。
public enum BodyAction: Equatable, Sendable {
    /// 只动影子光标，不碰真鼠标。直接按元素时用。
    case glide(to: Vec, width: Double)
    case click(at: Vec, width: Double, button: MouseButton, count: Int)
    case drag(from: Vec, to: Vec, width: Double)
    /// `dx`、`dy` 是内容要滚多少点；`dy` 为正表示往下看。
    case scroll(at: Vec, dx: Double, dy: Double)
    case type(String)
    case keys([KeyChord])
    /// 先借出剪贴板文字，准备完成后再按一次 ⌘V。
    case paste

    /// 会不会动用真的鼠标或键盘。会的话，用户一碰就得让开。
    public var usesRealHands: Bool {
        if case .glide = self { return false }
        return true
    }
}

/// 身体每一帧往外发的东西。真正变成系统事件，在 `Body/EventSink.swift`。
public enum BodyEvent: Equatable, Sendable {
    /// 真鼠标移动。`held` 不为空就是拖拽。
    case move(to: Vec, delta: Vec, held: MouseButton?)
    case button(MouseButton, down: Bool, at: Vec, clicks: Int)
    case wheel(dx: Double, dy: Double, phase: WheelPhase)
    case key(KeyChord, down: Bool)
    case glyph(Character, down: Bool)

    /// 这个事件会不会到系统里去。
    public var isRelease: Bool {
        switch self {
        case .button(_, let down, _, _), .key(_, let down), .glyph(_, let down): return !down
        default: return false
        }
    }
}

public enum WheelPhase: String, Sendable {
    case began, changed, ended, momentumBegan, momentum, momentumEnded
}

/// 影子光标这一帧长什么样。
public struct GhostFrame: Equatable, Sendable {
    public enum Pose: String, Sendable {
        case away, gliding, pressing, carrying, typing
    }

    public var pose: Pose
    public var position: Vec
    public var velocity: Vec

    public init(pose: Pose, position: Vec, velocity: Vec = .zero) {
        self.pose = pose
        self.position = position
        self.velocity = velocity
    }

    public static let away = GhostFrame(pose: .away, position: .zero)

    /// 再过 `dt` 秒会到哪。画面要晚一两帧才亮，照现在的位置画，走得快时会落在真光标后面几十个点。
    public func ahead(by dt: Double) -> GhostFrame {
        guard pose != .away else { return self }
        var f = self
        f.position = position + velocity * min(max(dt, 0), 0.025)
        return f
    }
}

public struct PathPoint: Equatable, Sendable {
    public var time: Double
    public var position: Vec
    public init(time: Double, position: Vec) {
        self.time = time
        self.position = position
    }
}

/// 一件事做完或中断时，身体交的账。
public struct BodyReport: Equatable, Sendable {
    public var startedAt = 0.0
    public var endedAt = 0.0
    /// 光标走过的路，画轨迹用。
    public var path: [PathPoint] = []
    /// 按下的时刻和位置。
    public var presses: [PathPoint] = []
    /// 打出了几个字。
    public var typed = 0
    /// 用户伸手时正按着，只好提前松开。
    public var releasedEarly = false

    public init() {}

    public var milliseconds: Int { Int(((endedAt - startedAt) * 1000).rounded()) }
}

public enum CancelReason: String, Sendable {
    /// 用户改主意了，这个动作过期。
    case revised
    /// 喊停或连按两次 Esc。
    case halted
    /// 用户伸手之后，目标不在原处了。
    case targetMoved
    /// 拖到一半被打断，东西已经放下。
    case dragBroken
    /// 系统进入安全输入，这时听不到用户按键。
    case secureInput
    /// 控制循环停了，比如屏幕睡了或监听失灵。
    case bodyUnavailable
    /// 现在的键盘布局打不出要按的键。
    case noSuchKey
}

public enum BodyOutcome: Equatable, Sendable {
    case done(BodyReport)
    case cancelled(CancelReason, BodyReport)

    public var report: BodyReport {
        switch self {
        case .done(let r), .cancelled(_, let r): return r
        }
    }
}
