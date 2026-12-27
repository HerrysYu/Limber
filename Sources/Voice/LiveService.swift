import Foundation
import LimberCore

protocol LiveService: Sendable {
    func create(session: JSON, offer: String, key: String) async throws -> LiveAnswer
    func socket(id: String, key: String) -> any LiveSocket
}

struct LiveAnswer: Sendable, Equatable {
    var id: String
    var sdp: String
    var changedVoice: Bool

    init(id: String, sdp: String, changedVoice: Bool = false) {
        self.id = id
        self.sdp = sdp
        self.changedVoice = changedVoice
    }
}

enum LineError: Error, LocalizedError, Equatable, Sendable {
    case http(Int)
    case offline
    case gone
    case key
    case media
    case invalidReply

    var line: String {
        switch self {
        case .http(401), .key: return "API key 无效"
        case .http(403), .http(404): return "没有 GPT-Live 模型权限"
        case .http(429): return "额度不足或请求过快"
        case .http(let status): return "服务暂时不可用（HTTP \(status)）"
        case .offline: return "连不上 OpenAI，请检查网络"
        case .gone: return "会话已失效"
        case .media: return "媒体连接失败"
        case .invalidReply: return "服务返回内容无法识别"
        }
    }

    var errorDescription: String? { line }
}

final class OpenAIService: LiveService, @unchecked Sendable {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration)
    }

    init(session: URLSession) {
        self.session = session
    }

    func create(session configuration: JSON, offer: String, key: String) async throws -> LiveAnswer {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw LineError.key }
        let clean = Self.withoutAudioFormat(configuration)
        let first = try await post(session: clean, offer: offer, key: key)
        if (200..<300).contains(first.status) {
            return try Self.answer(first.body, changedVoice: false)
        }

        guard Self.isVoiceRejection(first), let voice = Self.voice(in: clean), voice != "marin" else {
            throw Self.httpError(first.status)
        }
        let fallback = try await post(session: Self.withVoice("marin", in: clean), offer: offer, key: key)
        guard (200..<300).contains(fallback.status) else { throw Self.httpError(fallback.status) }
        return try Self.answer(fallback.body, changedVoice: true)
    }

    func socket(id: String, key: String) -> any LiveSocket {
        FilteringLiveSocket(transport: URLSessionSocket(id: id, key: key))
    }

    func check(_ key: String) async -> String? {
        guard !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return LineError.key.line }
        guard let url = URL(string: "https://api.openai.com/v1/models/gpt-live-1.2") else {
            return LineError.invalidReply.line
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { return LineError.invalidReply.line }
            return (200..<300).contains(response.statusCode) ? nil : Self.httpError(response.statusCode).line
        } catch {
            return Self.transportError(error).line
        }
    }

    private func post(session configuration: JSON, offer: String, key: String) async throws -> HTTPReply {
        guard let url = URL(string: "https://api.openai.com/v1/live/sessions") else { throw LineError.invalidReply }
        let body: JSON = [
            "session": configuration,
            "transport": ["type": "webrtc", "sdp": .string(offer)]
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data(body.text.utf8)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw LineError.invalidReply }
            return HTTPReply(status: response.statusCode, body: data)
        } catch let error as LineError {
            throw error
        } catch {
            throw Self.transportError(error)
        }
    }

    private struct HTTPReply {
        var status: Int
        var body: Data
    }

    private static func answer(_ data: Data, changedVoice: Bool) throws -> LiveAnswer {
        guard let json = JSON.parse(data),
              let id = json["session"]?["id"]?.string, !id.isEmpty,
              let sdp = json["transport"]?["sdp"]?.string, !sdp.isEmpty else {
            throw LineError.invalidReply
        }
        return LiveAnswer(id: id, sdp: sdp, changedVoice: changedVoice)
    }

    private static func isVoiceRejection(_ reply: HTTPReply) -> Bool {
        guard reply.status == 400 || reply.status == 422,
              let error = JSON.parse(reply.body)?["error"] else { return false }
        let param = error["param"]?.string
        let code = error["code"]?.string
        return ["session.audio.output.voice", "session.audio.voice", "audio.output.voice"].contains(param ?? "")
            || code == "invalid_voice"
    }

    private static func httpError(_ status: Int) -> LineError {
        status == 401 ? .key : .http(status)
    }

    private static func transportError(_: Error) -> LineError { .offline }

    private static func withoutAudioFormat(_ session: JSON) -> JSON {
        guard case .object(let fields) = session else { return session }
        return .object(fields.map { field in
            guard field.key == "audio", case .object(let audioFields) = field.value else { return field }
            return JSON.Field("audio", .object(audioFields.filter { $0.key != "format" }))
        })
    }

    private static func voice(in session: JSON) -> String? {
        session["audio"]?["output"]?["voice"]?.string
    }

    private static func withVoice(_ voice: String, in session: JSON) -> JSON {
        guard case .object(let fields) = session else { return session }
        return .object(fields.map { field in
            guard field.key == "audio", case .object(let audioFields) = field.value else { return field }
            let updatedAudio = audioFields.map { audioField -> JSON.Field in
                guard audioField.key == "output", case .object(let outputFields) = audioField.value else { return audioField }
                return JSON.Field("output", .object(outputFields.map {
                    $0.key == "voice" ? JSON.Field("voice", .string(voice)) : $0
                }))
            }
            return JSON.Field("audio", .object(updatedAudio))
        })
    }
}
