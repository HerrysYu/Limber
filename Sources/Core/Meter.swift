import Foundation

/// 后台用哪个模型。两个能随时换。
public enum BackendModel: String, Codable, CaseIterable, Sendable {
    case luna = "gpt-6-luna"
    case terra = "gpt-6.1-terra"

    public var displayName: String { self == .luna ? "GPT-6 Luna" : "GPT-6.1 Terra" }

    /// 每百万 token 的美元价：输入、缓存、输出。`priority` 档按两倍算。
    var prices: (input: Double, cached: Double, output: Double) {
        self == .luna ? (0.10, 0.01, 0.50) : (1.00, 0.05, 5.00)
    }
}

/// 估算花了多少钱。只是估算，以 OpenAI 的账单为准。
public struct Meter: Codable, Equatable, Sendable {
    /// 哪一天的账，形如 `2026-12-27`。换了一天就清零。
    public var day = ""
    public var seconds = 0.0
    public var dollars = 0.0
    public var inputTokens = 0
    public var outputTokens = 0

    public init() {}

    /// GPT-Live-1.2 每分钟的价钱：带画面、只有声音。
    static let perMinute = (video: 0.07, audio: 0.05)

    public mutating func roll(to today: String) {
        guard today != day else { return }
        self = Meter()
        day = today
    }

    public mutating func add(seconds s: Double, withVideo: Bool) {
        guard s.isFinite, s >= 0 else { return }
        seconds += s
        dollars += s / 60 * (withVideo ? Self.perMinute.video : Self.perMinute.audio)
    }

    public mutating func add(_ u: TokenUsage, model: BackendModel, priority: Bool) {
        guard u.input >= 0, u.cached >= 0, u.cached <= u.input, u.output >= 0 else { return }
        let p = model.prices
        let fresh = Double(u.input - u.cached)
        let longInput = u.input > 272_000
        let inputCost = (fresh * p.input + Double(u.cached) * p.cached) * (longInput ? 2 : 1)
        let outputCost = Double(u.output) * p.output * (longInput ? 1.5 : 1)
        dollars += (inputCost + outputCost) / 1_000_000 * (priority ? 2 : 1)
        inputTokens += u.input
        outputTokens += u.output
    }

    public static func today(_ date: Date = Date(), calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
