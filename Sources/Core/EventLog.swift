import Foundation

/// 每个事件记一行，带毫秒时间。没有这份日志，后面没法知道慢在哪。
///
/// 一行一个 JSON。只记动作和耗时，不记 API key，也不记打进密码框的字；截图默认不存。
public final class EventLog: @unchecked Sendable {
    /// 失败和取消只记本地选定的类别，不把服务端或用户提供的文字写进生产日志。
    public enum FailureReason: String, Sendable {
        case invalidCall = "工具调用无效"
        case blockedApplication = "应用被排除"
        case screenshotUnavailable = "截图失败"
        case elementNotFound = "元素不存在"
        case elementDisabled = "元素不可用"
        case elementChanged = "元素已变化"
        case elementGone = "元素消失"
        case secureField = "密码框"
        case focusUnavailable = "无法聚焦"
        case offScreen = "坐标越界"
        case ownWindow = "目标在助手窗口"
        case targetChanged = "目标变化"
        case noVisibleEffect = "操作无可见效果"
        case appUnavailable = "应用无法打开"
        case scriptFailed = "脚本退出异常"
        case scriptTimedOut = "脚本超时"
        case scriptUnavailable = "脚本无法运行"
    }

    /// 取消原因单独建枚举，避免把失败类别误记到取消事件里。
    public enum CancellationReason: String, Sendable {
        case revised = "用户改主意"
        case halted = "用户喊停"
        case connectionLost = "连接断开"
        case targetMoved = "接回时目标已变"
        case dragBroken = "拖动中断"
        case secureInput = "安全输入"
        case bodyUnavailable = "身体不可用"
        case noSuchKey = "键盘布局不支持"

        public init(_ reason: CancelReason) {
            switch reason {
            case .revised: self = .revised
            case .halted: self = .halted
            case .targetMoved: self = .targetMoved
            case .dragBroken: self = .dragBroken
            case .secureInput: self = .secureInput
            case .bodyUnavailable: self = .bodyUnavailable
            case .noSuchKey: self = .noSuchKey
            }
        }
    }

    public enum Kind: String, Sendable {
        case sessionOpen, sessionReady, sessionClosed, reconnect, socketDown
        case speechStart, speechEnd, heard, said
        case pause, resume, halt, yield, regain
        case delegated, firstCall, callReady, callCancelled, continued
        case actionStart, actionEnd, still, resultSent
        case ask, allow, deny
        case usage, problem, note
    }

    public struct Entry: Sendable, Equatable {
        public var time: Date
        public var kind: Kind
        public var fields: [JSON.Field]
    }

    public typealias Filter = @Sendable (Kind, [JSON.Field]) -> [JSON.Field]
    public typealias Sink = @Sendable (Entry) -> Void

    private let queue = DispatchQueue(label: "limber.log", qos: .utility)
    private var handle: FileHandle?
    private var recent: [Entry] = []
    private let clock: @Sendable () -> Date
    private let filter: Filter?
    private let sink: Sink?
    public let url: URL?

    /// `url` 为空就只留在内存里，测试用。
    public init(url: URL?, clock: @escaping @Sendable () -> Date = { Date() },
                filter: Filter? = nil, sink: Sink? = nil) {
        self.url = url
        self.clock = clock
        self.filter = filter
        self.sink = sink
        guard let url else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            // 日志里有用户说过的话，只给本人看。
            _ = fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    deinit { try? handle?.close() }

    public func write(_ kind: Kind, _ fields: [JSON.Field] = []) {
        let raw = Entry(time: clock(), kind: kind, fields: fields)
        queue.async { [self] in
            let entry = Entry(time: raw.time, kind: raw.kind, fields: filter?(raw.kind, raw.fields) ?? raw.fields)
            recent.append(entry)
            if recent.count > 1500 { recent.removeFirst(500) }
            if let handle { try? handle.write(contentsOf: Data((Self.line(entry) + "\n").utf8)) }
            sink?(entry)
        }
    }

    public func write(_ kind: Kind, _ text: String) { write(kind, [JSON.Field("text", .string(text))]) }

    /// 等前面的都写完，再给出最近的记录。
    public func snapshot() -> [Entry] { queue.sync { recent } }

    /// 等待已经提交的日志和 sink 回调完成。
    public func flush() { queue.sync {} }

    static func line(_ e: Entry) -> String {
        let ms = (e.time.timeIntervalSince1970 * 1000).rounded()
        return JSON.object([JSON.Field("ms", .number(ms)), JSON.Field("kind", .string(e.kind.rawValue))] + e.fields).text
    }
}
