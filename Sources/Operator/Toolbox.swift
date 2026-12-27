import Foundation
import LimberCore

/// 后台模型要做的一件事，已经读懂、查过格式。
public enum ToolRequest: Equatable, Sendable {
    case readUI(expand: Int?)
    case press(id: Int, summary: String?)
    case setText(id: Int, text: String)
    case click(at: Vec, button: MouseButton, count: Int, label: String, summary: String?)
    case drag(from: Vec, to: Vec)
    case scroll(at: Vec, dx: Double, dy: Double)
    case typeText(String)
    case keys([KeyChord], summary: String?)
    case openApp(String)
    case look(Box?)
    case updatePlan(goal: String?, now: String, next: String)
    case run(Script)

    /// 读不懂时的原因，会原样回给模型。
    public struct Problem: Error, Equatable {
        public var text: String
        public init(text: String) { self.text = text }
    }

    public static func parse(_ call: FunctionCall) -> Result<ToolRequest, Problem> {
        let raw = call.arguments.isEmpty ? "{}" : call.arguments
        guard let a = JSON.parse(raw), case .object = a else { return .failure(Problem(text: "参数不是合法的 JSON。")) }
        func missing(_ what: String) -> Result<ToolRequest, Problem> { .failure(Problem(text: "\(call.name) 缺少参数：\(what)。")) }
        func point(_ x: String, _ y: String) -> Vec? {
            guard let px = a[x]?.number, let py = a[y]?.number, px.isFinite, py.isFinite else { return nil }
            return Vec(px, py)
        }
        func text(_ key: String) -> String? {
            guard let s = a[key]?.string, !s.isEmpty else { return nil }
            return s
        }
        switch call.name {
        case "read_ui":
            return .success(.readUI(expand: a["expand"]?.int))
        case "press":
            guard let id = a["id"]?.int else { return missing("id") }
            return .success(.press(id: id, summary: text("summary")))
        case "set_text":
            guard let id = a["id"]?.int, let t = a["text"]?.string else { return missing("id、text") }
            return .success(.setText(id: id, text: t))
        case "click":
            guard let p = point("x", "y") else { return missing("x、y") }
            let button = a["button"]?.string.flatMap(MouseButton.init(rawValue:)) ?? .left
            return .success(.click(at: p, button: button, count: min(max(a["count"]?.int ?? 1, 1), 3),
                                   label: a["label"]?.string ?? "", summary: text("summary")))
        case "drag":
            guard let p = point("x", "y"), let q = point("to_x", "to_y") else { return missing("x、y、to_x、to_y") }
            return .success(.drag(from: p, to: q))
        case "scroll":
            guard let p = point("x", "y") else { return missing("x、y") }
            let dx = a["dx"]?.number ?? 0, dy = a["dy"]?.number ?? 0
            guard dx != 0 || dy != 0 else { return missing("dx 或 dy") }
            return .success(.scroll(at: p, dx: min(max(dx, -4000), 4000), dy: min(max(dy, -4000), 4000)))
        case "type_text":
            guard let t = text("text") else { return missing("text") }
            return .success(.typeText(t))
        case "keys":
            guard let list = a["keys"]?.array?.compactMap(\.string), !list.isEmpty else { return missing("keys") }
            var chords: [KeyChord] = []
            for s in list {
                guard let c = KeyChord.parse(s) else { return .failure(Problem(text: "不认识这个组合键：\(s)。写法像 cmd+s、return、down。")) }
                chords.append(c)
            }
            guard chords.count <= 20 else { return .failure(Problem(text: "一次最多按 20 下。")) }
            return .success(.keys(chords, summary: text("summary")))
        case "open_app":
            guard let n = text("name") else { return missing("name") }
            return .success(.openApp(n))
        case "look":
            let v = ["x", "y", "w", "h"].map { a[$0]?.number }
            if v.allSatisfy({ $0 == nil }) { return .success(.look(nil)) }
            guard let x = v[0], let y = v[1], let w = v[2], let h = v[3], w >= 8, h >= 8 else {
                return .failure(Problem(text: "look 的区域要同时给 x、y、w、h，宽高至少 8；看全屏就都填 null。"))
            }
            return .success(.look(Box(x, y, w, h)))
        case "terminal":
            guard let c = text("command") else { return missing("command") }
            return .success(.run(Script(.terminal, c, doing: text("doing") ?? "")))
        case "python":
            guard let c = text("code") else { return missing("code") }
            return .success(.run(Script(.python, c, doing: text("doing") ?? "")))
        case "update_plan":
            return .success(.updatePlan(goal: text("goal"), now: a["now"]?.string ?? "", next: a["next"]?.string ?? ""))
        default:
            return .failure(Problem(text: "没有 \(call.name) 这个工具。"))
        }
    }
}

/// 工具定义。全部用自定义函数工具：内置的 `computer` 工具每次只回一张截图，装不下过程拼图和界面差异。
public enum Toolbox {
    private static func tool(_ name: String, _ about: String, _ fields: [(String, JSON)]) -> JSON {
        ["type": "function", "name": .string(name), "description": .string(about), "strict": true,
         "parameters": ["type": "object",
                        "properties": .object(fields.map { JSON.Field($0.0, $0.1) }),
                        "required": .array(fields.map { .string($0.0) }),
                        "additionalProperties": false]]
    }

    private static func field(_ type: JSON, _ about: String) -> JSON { ["type": type, "description": .string(about)] }
    private static let number: JSON = "number", integer: JSON = "integer", string: JSON = "string"
    private static let maybeInteger: JSON = ["integer", "null"], maybeNumber: JSON = ["number", "null"], maybeString: JSON = ["string", "null"]

    private static let summary = field(maybeString, "如果这一下会发送、付款、删除或覆盖文件，用一句话写清内容，用户确认时会看到，例如“发给王老师，带 1 个附件”。其他情况填 null。")

    private static let doing = field(string, "一句短话说在做什么，用户会在浮窗上看到，例如“数一下桌面上有几张图”")

    /// 坐标排在参数最前面，身体才能抢跑，别调换顺序。
    public static let definitions: [JSON] = [
        tool("read_ui", "读最前面窗口的界面结构、任务便签和最近的操作记录。每个元素一行，方括号里是编号。",
             [("expand", field(maybeInteger, "只展开这个编号下面的内容；读整个窗口填 null"))]),
        tool("press", "按下一个元素：按钮、菜单项、复选框、链接、列表里的一行。不动用户的鼠标，最快，优先用它。",
             [("id", field(integer, "元素编号")), ("summary", summary)]),
        tool("set_text", "把一个文本框的内容整个换成这段文字，不动键盘。",
             [("id", field(integer, "元素编号")), ("text", field(string, "新内容"))]),
        tool("click", "把真的鼠标移到这个点并点击。只在结构里找不到目标，或者 press 没反应时用。坐标是屏幕上的点，和截图上的位置一致。",
             [("x", field(number, "横坐标")), ("y", field(number, "纵坐标")),
              ("button", ["type": "string", "enum": ["left", "right"], "description": "左键或右键"]),
              ("count", field(integer, "点几下，1 或 2")),
              ("label", field(string, "你点的是什么，照着屏幕上的字写")), ("summary", summary)]),
        tool("drag", "按住左键，从一个点拖到另一个点。",
             [("x", field(number, "起点横坐标")), ("y", field(number, "起点纵坐标")),
              ("to_x", field(number, "终点横坐标")), ("to_y", field(number, "终点纵坐标"))]),
        tool("scroll", "在这个点上滚动。",
             [("x", field(number, "横坐标")), ("y", field(number, "纵坐标")),
              ("dy", field(number, "往下看填正数，往上看填负数，单位是点；一屏大约 600")),
              ("dx", field(number, "往右看填正数，不横着滚填 0"))]),
        tool("type_text", "在当前光标处逐字输入或粘贴。换行不会按回车，要按回车用 keys。等待画面稳定后，会返回界面差异和一张结果图；请据此判断文字是否打在正确位置。结果只说明发出了按键或粘贴，不代表应用已经写入。",
             [("text", field(string, "要输入的文字"))]),
        tool("keys", "依次按几个组合键。",
             [("keys", ["type": "array", "items": ["type": "string"], "description": "例如 [\"cmd+a\", \"delete\"]"]), ("summary", summary)]),
        tool("open_app", "打开一个应用，或者把它切到最前面。",
             [("name", field(string, "应用名，例如“备忘录”"))]),
        tool("look", "看屏幕。省略区域就是全屏；字太小时框一块，会给原始分辨率的放大图。",
             [("x", field(maybeNumber, "左上角横坐标，看全屏填 null")), ("y", field(maybeNumber, "左上角纵坐标")),
              ("w", field(maybeNumber, "宽")), ("h", field(maybeNumber, "高"))]),
        tool("terminal", "在后台跑一段 zsh 命令，拿回输出。找文件、整理文件、批量处理、转格式、查系统状态，用 open 打开文件或网址，用 osascript 控制应用，都比点界面快。拿到就跑，不会先问用户。每次从用户的家目录开始，标准输入是空的，最多跑 10 分钟。退出码不是 0 就算没成。",
             [("command", field(string, "要跑的命令，可以有好几行")), ("doing", doing)]),
        tool("python", "在后台跑一段 Python 3，拿回输出。算数、处理表格和文字用它。拿到就跑，不会先问用户。变量和 import 会留到下一次；最后一行是表达式的话，会把它的值也显示出来。",
             [("code", field(string, "要跑的代码，可以有好几行")), ("doing", doing)]),
        tool("update_plan", "更新任务便签。任务有好几步时，开头写一次，换阶段时再写。",
             [("goal", field(maybeString, "目标，没变就填 null")), ("now", field(string, "现在在做什么")), ("next", field(string, "下一步"))])
    ]
}
