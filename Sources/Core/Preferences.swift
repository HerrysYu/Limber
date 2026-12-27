import Foundation

/// 用户能改的设置。缺字段、多字段都能读，升级不会丢设置。
public struct Preferences: Codable, Equatable, Sendable {
    public enum Voice: String, Codable, CaseIterable, Sendable {
        case bailin, tanyang, marin, cedar
        public var displayName: String {
            switch self {
            case .bailin: return "中文女声 bailin"
            case .tanyang: return "中文男声 tanyang"
            case .marin: return "marin"
            case .cedar: return "cedar"
            }
        }
    }

    public enum Effort: String, Codable, CaseIterable, Sendable {
        case none, low, medium
        public var displayName: String {
            switch self {
            case .none: return "不想，直接做"
            case .low: return "浅"
            case .medium: return "中等"
            }
        }
        /// 连续没进展时往上升一档。
        public var next: Effort? { self == .none ? .low : self == .low ? .medium : nil }
    }

    public enum Hotkey: String, Codable, CaseIterable, Sendable {
        case controlOptionS, controlOptionSpace, optionSpace
        public var displayName: String {
            switch self {
            case .controlOptionS: return "⌃⌥S"
            case .controlOptionSpace: return "⌃⌥空格"
            case .optionSpace: return "⌥空格"
            }
        }
    }

    public var hotkey = Hotkey.controlOptionS
    public var opensAtLogin = false
    /// 平时只记文字和耗时；找毛病时才连截图一起存。
    public var keepsScreenshots = false

    public var voice = Voice.bailin
    /// 0 最钝，1 最灵。
    public var bargeInSensitivity = 0.6
    /// 用户还没说完就先做有把握的部分。
    public var actsWhileListening = false

    public var motion = MotionTuning()
    public var patience = 0.8
    public var showsGhost = true
    public var showsTrail = true

    public var risk = RiskPolicy()

    /// 这些应用在最前面时，不发画面，也不碰键鼠。
    public var blockedApps: [BlockedApp] = [
        BlockedApp(bundleID: "com.apple.Passwords", name: "密码"),
        BlockedApp(bundleID: "com.apple.keychainaccess", name: "钥匙串访问")
    ]

    public var model = BackendModel.luna
    public var effort = Effort.low
    public var usesPriority = true
    /// 每天最多花多少美元，0 表示不限。
    public var dailyLimit = 5.0

    public var hasFinishedOnboarding = false

    public struct BlockedApp: Codable, Equatable, Hashable, Sendable, Identifiable {
        public var bundleID: String
        public var name: String
        public var id: String { bundleID }
        public init(bundleID: String, name: String) {
            self.bundleID = bundleID
            self.name = name
        }
    }

    public init() {}

    public func isBlocked(_ bundleID: String) -> Bool { blockedApps.contains { $0.bundleID == bundleID } }

    public init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func read<T: Decodable>(_ key: CodingKeys, into value: inout T) {
            if let v = try? c.decodeIfPresent(T.self, forKey: key) { value = v }
        }
        read(.hotkey, into: &hotkey)
        read(.opensAtLogin, into: &opensAtLogin)
        read(.keepsScreenshots, into: &keepsScreenshots)
        read(.voice, into: &voice)
        read(.bargeInSensitivity, into: &bargeInSensitivity)
        read(.actsWhileListening, into: &actsWhileListening)
        read(.motion, into: &motion)
        read(.patience, into: &patience)
        read(.showsGhost, into: &showsGhost)
        read(.showsTrail, into: &showsTrail)
        read(.risk, into: &risk)
        read(.blockedApps, into: &blockedApps)
        read(.model, into: &model)
        read(.effort, into: &effort)
        read(.usesPriority, into: &usesPriority)
        read(.dailyLimit, into: &dailyLimit)
        read(.hasFinishedOnboarding, into: &hasFinishedOnboarding)
    }
}
