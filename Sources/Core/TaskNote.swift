import Foundation

/// 任务便签。几行字，跟着每个工具结果一起回给后台模型；改思路时只改这几行。
public struct TaskNote: Equatable, Sendable {
    public var goal = ""
    public var now = ""
    public var next = ""
    /// 用户中途说过的要求，最近的在后面。
    public private(set) var wishes: [String] = []

    public struct Step: Equatable, Sendable, Identifiable {
        public enum State: String, Sendable { case done, failed, cancelled, denied }
        public var id: Int
        public var text: String
        public var state: State
        public var milliseconds: Int
        public var remark: String?
    }

    public private(set) var steps: [Step] = []
    private var counter = 0

    public init() {}

    public var isEmpty: Bool { goal.isEmpty && now.isEmpty && next.isEmpty && wishes.isEmpty && steps.isEmpty }
    /// 做到第几步。只数真的做成的。
    public var doneCount: Int { steps.filter { $0.state == .done }.count }

    public mutating func wish(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, wishes.last != t else { return }
        wishes.append(t)
        if wishes.count > 4 { wishes.removeFirst(wishes.count - 4) }
    }

    public mutating func record(_ text: String, _ state: Step.State, milliseconds: Int, remark: String? = nil) {
        counter += 1
        steps.append(Step(id: counter, text: text, state: state, milliseconds: milliseconds, remark: remark))
        if steps.count > 60 { steps.removeFirst(steps.count - 60) }
    }

    /// 给模型看的样子，便签加最近的操作记录不超过 10 行。
    public var text: String {
        var lines: [String] = []
        if !goal.isEmpty { lines.append("目标：\(goal)") }
        if !now.isEmpty { lines.append("现在：\(now)") }
        if !next.isEmpty { lines.append("下一步：\(next)") }
        if !wishes.isEmpty { lines.append("用户说过：" + wishes.map { "“\($0)”" }.joined(separator: "；")) }
        lines += steps.suffix(max(0, 10 - lines.count)).map { s in
            let mark: String
            switch s.state {
            case .done: mark = ""
            case .failed: mark = "（没成）"
            case .cancelled: mark = "（取消了）"
            case .denied: mark = "（用户不同意）"
            }
            return "第 \(s.id) 步：\(s.text)\(mark)" + (s.remark.map { "，\($0)" } ?? "")
        }
        return lines.joined(separator: "\n")
    }
}
