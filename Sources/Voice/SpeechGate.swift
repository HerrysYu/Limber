import Foundation

/// 把系统 VAD 边沿或线性音量变成稳定的开口状态。
struct SpeechGate {
    private(set) var speaking = false
    private(set) var usesSystemVAD = false
    private(set) var sensitivity = 0.6
    private(set) var muted = false
    private var systemSpeaking = false
    private var onsetAt: Double?
    private var quietAt: Double?
    private var noiseFloor = 0.005

    mutating func setSystemVAD(_ available: Bool, at time: Double) -> Bool? {
        guard usesSystemVAD != available else { return nil }
        usesSystemVAD = available
        systemSpeaking = false
        onsetAt = nil
        quietAt = speaking ? time : nil
        return tick(at: time)
    }

    mutating func systemEdge(_ active: Bool, at time: Double) -> Bool? {
        guard usesSystemVAD else { return nil }
        if muted { return closeIfSpeaking() }
        systemSpeaking = active
        if active {
            onsetAt = speaking ? nil : (onsetAt ?? time)
            quietAt = nil
        } else {
            onsetAt = nil
            if speaking, quietAt == nil { quietAt = time }
        }
        return tick(at: time)
    }

    mutating func levels(local: Double, remote: Double, at time: Double) -> Bool? {
        let local = normalized(local)
        let remote = normalized(remote)
        if muted { return closeIfSpeaking() }
        guard !usesSystemVAD else { return tick(at: time) }

        if remote < 0.05, local < 0.05, !speaking {
            noiseFloor = min(0.04, noiseFloor * 0.5 + local * 0.5)
        }
        let threshold = threshold(forRemote: remote)
        let active = local >= threshold
        if active {
            onsetAt = speaking ? nil : (onsetAt ?? time)
            quietAt = nil
        } else {
            onsetAt = nil
            if speaking, quietAt == nil { quietAt = time }
        }
        return tick(at: time)
    }

    mutating func adjust(sensitivity: Double, muted: Bool, at time: Double) -> Bool? {
        self.sensitivity = min(1, max(0, normalized(sensitivity)))
        let becameMuted = !self.muted && muted
        self.muted = muted
        if becameMuted { return closeIfSpeaking() }
        return nil
    }

    mutating func tick(at time: Double) -> Bool? {
        if muted { return closeIfSpeaking() }
        if speaking {
            guard let quietAt, time - quietAt >= 0.3 - 0.000_000_001 else { return nil }
            speaking = false
            self.quietAt = nil
            onsetAt = nil
            systemSpeaking = false
            return false
        }
        guard (usesSystemVAD ? systemSpeaking : onsetAt != nil),
              let onsetAt,
              time - onsetAt >= (1 - sensitivity) * 0.2 - 0.000_000_001 else { return nil }
        speaking = true
        self.onsetAt = nil
        quietAt = nil
        return true
    }

    mutating func reset() {
        speaking = false
        usesSystemVAD = false
        systemSpeaking = false
        onsetAt = nil
        quietAt = nil
        noiseFloor = 0.005
    }

    private func threshold(forRemote remote: Double) -> Double {
        let base = max(0.015, noiseFloor * 2 + (1 - sensitivity) * 0.02)
        return remote >= 0.05 ? base * 2.2 : base
    }

    private mutating func closeIfSpeaking() -> Bool? {
        onsetAt = nil
        quietAt = nil
        systemSpeaking = false
        guard speaking else { return nil }
        speaking = false
        return false
    }

    private func normalized(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1, max(0, value))
    }
}
