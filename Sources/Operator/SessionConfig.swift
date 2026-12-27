import Foundation
import LimberCore

/// 建会话时要交的配置。应用和第 0 阶段的验证用同一份，验证的结论才算数。
public enum SessionConfig {
    public static let liveModel = "gpt-live-1.2"

    /// `pcmRate` 只在用 WebSocket 当主连接时填。走 WebRTC 时声音格式由 SDP 商量，写了会被拒。
    public static func session(_ p: Preferences, pcmRate: Int? = nil) -> JSON {
        var audio: [JSON.Field] = []
        if let pcmRate { audio.append(.init("format", ["type": "audio/pcm", "rate": .number(Double(pcmRate))])) }
        audio.append(.init("output", ["voice": .string(p.voice.rawValue)]))
        return ["model": .string(liveModel),
                "instructions": .string(Prompts.voice(actsWhileListening: p.actsWhileListening)),
                "speech_eagerness": p.actsWhileListening ? "high" : "medium",
                "audio": .object(audio),
                "delegation": ["type": "responses", "responses": backend(p)]]
    }

    /// 后台模型那一半。工具表和提示词固定不变，才能命中缓存。
    public static func backend(_ p: Preferences) -> JSON {
        ["model": .string(p.model.rawValue),
         "instructions": .string(Prompts.backend),
         "reasoning": ["effort": .string(p.effort.rawValue)],
         "service_tier": p.usesPriority ? "priority" : "default",
         "parallel_tool_calls": true,
         "tool_choice": "auto",
         "tools": .array(Toolbox.definitions)]
    }
}
