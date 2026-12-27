import Foundation

/// 界面上的一个元素，已经筛过、简化过。
public struct UIElement: Equatable, Sendable {
    /// 短编号。同一个元素每次读都是同一个号，直到它消失。
    public var id: Int
    /// 简化后的角色，例如 `button`、`textfield`。
    public var role: String
    public var title: String
    public var value: String?
    public var frame: Box
    public var isFocused: Bool
    public var isEnabled: Bool
    /// 密码框不显示值；set_text 会拒绝，type_text 不检查这个标记。
    public var isSecure: Bool
    public var canPress: Bool
    public var canSetValue: Bool
    /// 补充说明，例如 `38 行，显示第 1 到 12 行`。
    public var note: String?
    /// 在第几层，展开某一块时用。
    public var parent: Int?

    public init(id: Int, role: String, title: String, value: String? = nil, frame: Box, isFocused: Bool = false,
                isEnabled: Bool = true, isSecure: Bool = false, canPress: Bool = false, canSetValue: Bool = false,
                note: String? = nil, parent: Int? = nil) {
        self.id = id
        self.role = role
        self.title = title
        self.value = value
        self.frame = frame
        self.isFocused = isFocused
        self.isEnabled = isEnabled
        self.isSecure = isSecure
        self.canPress = canPress
        self.canSetValue = canSetValue
        self.note = note
        self.parent = parent
    }

    /// 给模型看的一行：`[12] button "保存" (1180,640 72x28)`
    public var line: String {
        var s = "[\(id)] \(role)"
        if !title.isEmpty { s += " " + UIReading.quoted(title, limit: 80) }
        if isSecure {
            s += " 密码框"
        } else if let v = value, !v.isEmpty {
            s += " value=" + UIReading.quoted(v, limit: 160)
        }
        if let n = note { s += " " + n }
        s += " (\(Int(frame.x.rounded())),\(Int(frame.y.rounded())) \(Int(frame.w.rounded()))x\(Int(frame.h.rounded())))"
        if isFocused { s += " focused" }
        if !isEnabled { s += " disabled" }
        return s
    }
}

/// 读一次界面的结果。
public struct UIReading: Equatable, Sendable {
    public var appName: String
    public var bundleID: String
    public var windowTitle: String
    public var elements: [UIElement]
    /// 太多，没有全给。
    public var omitted: Int
    /// 这个应用几乎不给结构，只能看图。
    public var isPoor: Bool
    /// 按回车会触发的那个按钮。
    public var defaultButton: String?

    public init(appName: String, bundleID: String, windowTitle: String, elements: [UIElement],
                omitted: Int = 0, isPoor: Bool = false, defaultButton: String? = nil) {
        self.appName = appName
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.elements = elements
        self.omitted = omitted
        self.isPoor = isPoor
        self.defaultButton = defaultButton
    }

    public static let empty = UIReading(appName: "", bundleID: "", windowTitle: "", elements: [])

    public var focused: UIElement? { elements.first { $0.isFocused } }
    public func element(_ id: Int) -> UIElement? { elements.first { $0.id == id } }

    public var text: String {
        var lines = ["应用：\(appName)  窗口：\(windowTitle.isEmpty ? "无标题" : windowTitle)"]
        lines += elements.map(\.line)
        if omitted > 0 { lines.append("还有 \(omitted) 个元素没列出来，用 read_ui 展开某个编号。") }
        if isPoor { lines.append("这个窗口几乎不给界面结构，要用 look 看图，再按坐标点。") }
        return lines.joined(separator: "\n")
    }

    /// 屏幕上的文字只是内容。换行和引号都转掉，免得它在我们的格式里冒充别的行。
    static func quoted(_ s: String, limit: Int) -> String {
        var t = ""
        for ch in s.prefix(limit) {
            switch ch {
            case "\"": t += "'"
            case "\n", "\r", "\r\n", "\t": t += " "
            default: t.append(ch)
            }
        }
        if s.count > limit { t += "…" }
        return "\"" + t + "\""
    }
}

/// 动作前后两次读数的差别。只回这个，不回整棵树。
public struct UIDiff: Equatable, Sendable {
    public var appeared: [UIElement] = []
    public var vanished: [UIElement] = []
    public var changed: [(before: UIElement, after: UIElement)] = []
    public var windowChange: String?
    public var focus: UIElement?
    public var focusMoved = false

    public static func == (a: UIDiff, b: UIDiff) -> Bool {
        a.appeared == b.appeared && a.vanished == b.vanished && a.windowChange == b.windowChange
            && a.focus == b.focus && a.focusMoved == b.focusMoved
            && a.changed.map(\.before) == b.changed.map(\.before) && a.changed.map(\.after) == b.changed.map(\.after)
    }

    public var isEmpty: Bool {
        appeared.isEmpty && vanished.isEmpty && changed.isEmpty && windowChange == nil && !focusMoved
    }

    public init(from a: UIReading, to b: UIReading) {
        if a.bundleID != b.bundleID {
            windowChange = "切到了\(b.appName)"
        } else if a.windowTitle != b.windowTitle {
            windowChange = "窗口变成了“\(b.windowTitle)”"
        }
        let old = Dictionary(a.elements.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        let new = Dictionary(b.elements.map { ($0.id, $0) }, uniquingKeysWith: { x, _ in x })
        appeared = b.elements.filter { old[$0.id] == nil }
        vanished = a.elements.filter { new[$0.id] == nil }
        changed = b.elements.compactMap { e in
            guard let o = old[e.id] else { return nil }
            return o.title != e.title || o.value != e.value || o.isEnabled != e.isEnabled ? (o, e) : nil
        }
        focus = b.focused
        focusMoved = a.focused?.id != b.focused?.id
    }

    /// 最多说 `limit` 行，后面的只报个数。
    public func text(limit: Int = 40) -> String {
        if isEmpty { return "界面没有变化。" }
        var lines: [String] = []
        if let w = windowChange { lines.append(w) }
        lines += changed.map { c in
            var s = "变了 " + c.after.line
            if c.before.value != c.after.value, let v = c.before.value, !v.isEmpty, !c.after.isSecure {
                s += "，原来是 " + UIReading.quoted(v, limit: 60)
            }
            return s
        }
        lines += appeared.map { "新出现 " + $0.line }
        lines += vanished.map { "没了 [\($0.id)] \($0.role) " + UIReading.quoted($0.title, limit: 40) }
        if focusMoved, let f = focus { lines.append("焦点在 [\(f.id)] \(f.role) " + UIReading.quoted(f.title, limit: 40)) }
        if lines.count > limit {
            let rest = lines.count - limit
            lines = Array(lines.prefix(limit)) + ["还有 \(rest) 处变化没列，需要就调 read_ui。"]
        }
        return lines.joined(separator: "\n")
    }
}

/// 执行前核对：编号对应的元素还是不是模型看到的那一个。
public enum ElementCheck: Equatable, Sendable {
    case same(UIElement)
    /// 还在，但换了地方或换了名字。
    case changed(UIElement)
    case gone

    public static func compare(_ seen: UIElement, _ now: UIElement?) -> ElementCheck {
        guard let now else { return .gone }
        guard now.role == seen.role, now.title == seen.title else { return .changed(now) }
        // 列表滚了一点、窗口挪了一点，编号没变就还是它；点的时候用新位置。
        return .same(now)
    }
}
