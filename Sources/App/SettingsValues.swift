import CoreGraphics
import Foundation
import LimberCore

/// 设置页自己的分类。顺序和设计稿一致。
enum SettingsSection: String, CaseIterable, Identifiable {
    case general
    case voice
    case motion
    case askFirst
    case blockedApps
    case modelsAndCosts

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "通用"
        case .voice: return "声音"
        case .motion: return "手感"
        case .askFirst: return "先问再做"
        case .blockedApps: return "不看名单"
        case .modelsAndCosts: return "模型和费用"
        }
    }
}

/// 设置页中可单独核对的转换规则。
enum SettingsValues {
    static let contentSize = CGSize(width: 880, height: 600)
    static let previewDistance = 440.0
    static let previewTargetWidth = 60.0

    /// 只列当前运行、名称有效且尚未加入名单的应用；同一 bundle 只留第一项。
    static func availableApps(
        _ running: [Preferences.BlockedApp],
        excluding blocked: [Preferences.BlockedApp]
    ) -> [Preferences.BlockedApp] {
        let excludedIDs = Set(blocked.map { $0.bundleID.trimmingCharacters(in: .whitespacesAndNewlines) })
        var seen = Set<String>()
        return running.filter { app in
            let id = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, !name.isEmpty, !excludedIDs.contains(id) else { return false }
            return seen.insert(id).inserted
        }
    }

    /// 把输入框里的中文顿号、逗号或换行分成按钮词，并保留首次出现顺序。
    static func riskWords(from text: String) -> [String] {
        var seen = Set<String>()
        return text
            .split { $0 == "、" || $0 == "," || $0 == "，" || $0.isNewline }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func riskWordsText(_ words: [String]) -> String {
        words.joined(separator: "、")
    }

    static func setRisk(_ kind: RiskKind, enabled: Bool, in policy: inout RiskPolicy) {
        if enabled {
            policy.enabled.insert(kind)
        } else {
            policy.enabled.remove(kind)
        }
    }

    static func motionMilliseconds(_ tuning: MotionTuning) -> Int {
        Int((motionSeconds(tuning) * 1000).rounded())
    }

    static func motionSeconds(_ tuning: MotionTuning) -> Double {
        func safe(_ value: Double, fallback: Double, in range: ClosedRange<Double>) -> Double {
            value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
        }
        let speed = safe(tuning.speed, fallback: 1, in: 0.5...2)
        let base = safe(tuning.base, fallback: 0.080, in: 0...1)
        let perBit = safe(tuning.perBit, fallback: 0.070, in: 0...1)
        let shortest = safe(tuning.shortest, fallback: 0.120, in: 0.02...2)
        let longest = max(shortest, safe(tuning.longest, fallback: 0.350, in: 0.02...3))
        let bits = log2(previewDistance / previewTargetWidth + 1)
        let duration = min(longest, max(shortest, base + perBit * bits)) / speed
        return duration.isFinite ? min(max(duration, 0.01), 6) : 0.35
    }
}
