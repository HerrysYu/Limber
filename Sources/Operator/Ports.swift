import Foundation
import LimberCore

/// 手。真的实现在 `Body/BodyDriver.swift`，测试里换成假的。
///
/// 每个动作都带着版本号。交活和撤活走的不是同一条路，“撤掉”可能先到、旧动作后到；
/// 身体只认版本号，低于 `drop` 说的那一版就一律不做。
public protocol Hands: Sendable {
    /// 做一件事，做完、被打断或撤掉才返回。一次只交一件。
    func perform(_ action: BodyAction, revision: Int) async -> BodyOutcome
    /// 用剪贴板贴一段文字，贴完把剪贴板还原。
    func paste(_ text: String, revision: Int) async -> BodyOutcome
    /// 这段文字能不能一个字一个字地打。不能就贴。
    func canType(_ text: String) async -> Bool

    /// 抢跑，只移动，不按。
    func lean(toward point: Vec, width: Double)
    func tap()
    func pause()
    func resume()
    /// 撤掉手上的事，松开所有按住的键。`revision` 之前的动作以后再来也不做。
    func drop(_ reason: CancelReason, before revision: Int)
    /// 影子光标回窝。
    func rest()
    /// 等到用户不在打字或点击。光动鼠标不碍事。
    func waitWhileUserWorks() async
    /// 用户伸手之后核对目标；keys 和 set_text 回退另行核对焦点。
    func setInspector(_ inspector: Inspector)
}

public protocol Inspector: AnyObject, Sendable {
    func targetIsStillThere() async -> Bool
}

/// 眼睛。真的实现在 `Perception/EyesOnMac.swift`。
public protocol Eyes: Sendable {
    var screen: Box { get }
    func frontApp() async -> (name: String, bundleID: String)
    /// 读最前面的窗口。`expand` 不为空就只读那个元素下面的内容。
    func readUI(expand: Int?) async -> UIReading
    func check(_ seen: UIElement) async -> ElementCheck
    func element(at point: Vec) async -> UIElement?
    /// 直接按元素。返回系统说没说成功，成没成要看界面变没变。
    func press(_ id: Int) async -> Bool
    func setText(_ id: Int, _ text: String) async -> Bool
    func focus(_ id: Int) async -> Bool
    /// 当前焦点的记号，用来比较有没有换地方。没有焦点返回 nil。
    func focusToken() async -> String?
    func openApp(_ name: String) async -> Result<String, ToolRequest.Problem>
    /// 等画面稳定下来。
    func settle(since start: Double) async -> StillnessTracker.Verdict
    /// 这段时间里画面变没变过。
    func changedOnScreen(since start: Double) async -> Bool
    /// 过程拼图和结果图。
    func pictures(for report: BodyReport) async -> [Shot]
    func look(_ region: Box?) async -> Shot?
    /// 这个点是不是落在我们自己的窗口上。
    func isOurs(_ point: Vec) async -> Bool
    func now() -> Double
}

/// 幕后：跑终端命令和 Python，不碰界面。真的实现在 `Shell/ScriptRunner.swift`。
///
/// 和手一样认版本号，也一样能停：用户开口先冻住，改主意或喊停就停掉。
public protocol Backstage: Sendable {
    /// 跑完、超时或者被撤掉才返回。一次只交一段。
    func run(_ script: Script, revision: Int) async -> ScriptOutcome
    func pause()
    func resume()
    /// 停掉正在跑的。`revision` 之前的以后再来也不跑。
    func drop(before revision: Int)
}

/// 往会话里发命令，按调用的顺序送达。
public protocol Wire: Sendable {
    func send(_ command: JSON)
}

/// 台前：状态浮窗、确认浮窗、菜单栏。
public protocol Stage: Sendable {
    func show(_ status: Status)
    func update(note: TaskNote)
    func ask(_ question: Question)
    func withdraw(questionID: Int)
}

public struct Status: Equatable, Sendable {
    public enum Mood: String, Sendable {
        case idle, listening, thinking, acting, yielded, asking, stopped, done, offline, unable
    }
    public var mood: Mood
    public var line: String
    public init(_ mood: Mood, _ line: String) {
        self.mood = mood
        self.line = line
    }
}

/// 动手前的确认。
public struct Question: Equatable, Sendable, Identifiable {
    public var id: Int
    public var kind: RiskKind
    /// 本地程序自己看到的：要按哪个按钮，在哪个窗口。
    public var action: String
    /// 后台模型写的说明，可能不准，界面上要和 `action` 分开放。
    public var summary: String?
    public init(id: Int, kind: RiskKind, action: String, summary: String?) {
        self.id = id
        self.kind = kind
        self.action = action
        self.summary = summary
    }
}
