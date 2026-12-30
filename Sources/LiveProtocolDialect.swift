import Foundation

/// Wire-protocol dialect separating legacy Realtime WebRTC/WS gateways from
/// OpenAI Live API v1 (`gpt-live-*` over `/v1/live/sessions`).
enum LiveWireDialect: String, Codable, Sendable {
    case legacyRealtime
    case openaiLiveV1

    /// Canonical OpenAI Live API v1 wire event type identifiers.
    enum OpenAILiveEventType {
        static let sessionStart = "session.start"
        static let sessionStarted = "session.started"
        static let inputAudioAppend = "session.input_audio.append"
        static let inputAudioMute = "session.input_audio.mute"
        static let inputAudioUnmute = "session.input_audio.unmute"
        static let inputSpeechStarted = "session.input_audio.speech_started"
        static let inputSpeechStopped = "session.input_audio.speech_stopped"
        static let inputTranscriptDelta = "session.input_transcript.delta"
        static let inputTranscriptDone = "session.input_transcript.done"
        static let outputTranscriptDelta = "session.output_transcript.delta"
        static let outputTranscriptDone = "session.output_transcript.done"
        static let delegationCreated = "session.delegation.created"
        static let thinkingAppend = "session.thinking.append"
        static let commentaryAppend = "session.commentary.append"
        static let triggerDecision = "session.trigger.decision"
        static let error = "error"
    }

    /// The ONLY three server-side Decisions trigger names permitted in AirCue.
    /// App-launching decisions are permanently omitted so local app resolution remains authoritative.
    static let allowedDecisionNames: [String] = ["addressed", "actionable", "how"]
    static let allowedExecutionModes: [String] = ["direct_fast", "deep_think", "chat_only"]

    /// Matches 2/3-part JWS and 5-part RFC 7516 JWE (including empty `dir`-alg encrypted key slot).
    private static let jwtTokenRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"^eyJ[A-Za-z0-9_-]{8,}\.(?:[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?|[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)$"#,
            options: []
        )
    }()

    /// Substring detector catching embedded JWS/JWE tokens inside prefixed/wrapped strings without
    /// rejecting valid OpenAI API keys (`sk-...`, `sk-proj-...`, `sk-svcacct-...`).
    private static let embeddedJWTRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"eyJ[A-Za-z0-9_-]{8,}\.(?:[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]*)?|[A-Za-z0-9_-]*\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)"#,
            options: []
        )
    }()

    private static let leadingBearerRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^(?i)bearer[\s\r\n]+"#, options: [])
    }()

    static func isOpenAILiveModel(_ model: String) -> Bool {
        model.trimmed.lowercased().hasPrefix("gpt-live")
    }

    static func infer(baseURL: String, model: String, realtimeURLOverride: String? = nil) -> Self {
        let lowerModel = model.trimmed.lowercased()
        let lowerURL = baseURL.trimmed.lowercased()
        let lowerOverride = realtimeURLOverride?.trimmed.lowercased() ?? ""
        if lowerModel.hasPrefix("gpt-live")
            || lowerURL.contains("/live/sessions")
            || lowerOverride.contains("/live/sessions") {
            return .openaiLiveV1
        }
        return .legacyRealtime
    }

    /// Normalizes a base URL into `https://<host>/.../live/sessions` (or `http://` for local hosts only).
    static func openAILiveHTTPURL(baseURL: String) -> URL? {
        normalizedOpenAIURL(baseURL: baseURL, targetSuffix: "/live/sessions", webSocket: false)
    }

    /// Throwing variant returning a non-optional `URL` for callers preferring `try`.
    static func resolveOpenAILiveHTTPURL(baseURL: String) throws -> URL {
        guard let url = openAILiveHTTPURL(baseURL: baseURL) else {
            throw DiveError("OpenAI Live HTTP 服务地址无效。")
        }
        return url
    }

    /// Normalizes a base URL into `wss://<host>/.../live/sessions` (or `ws://` for local hosts only).
    static func openAILiveWSURL(baseURL: String) -> URL? {
        normalizedOpenAIURL(baseURL: baseURL, targetSuffix: "/live/sessions", webSocket: true)
    }

    /// Throwing variant returning a non-optional `URL` for callers preferring `try`.
    static func resolveOpenAILiveWSURL(baseURL: String) throws -> URL {
        guard let url = openAILiveWSURL(baseURL: baseURL) else {
            throw DiveError("OpenAI Live WebSocket 服务地址无效。")
        }
        return url
    }

    /// Normalizes a base URL into `wss://<host>/.../responses` (or `ws://` for local hosts only).
    static func openAIResponsesWSURL(baseURL: String) -> URL? {
        normalizedOpenAIURL(baseURL: baseURL, targetSuffix: "/responses", webSocket: true)
    }

    private static func normalizedOpenAIURL(
        baseURL: String,
        targetSuffix: String,
        webSocket: Bool
    ) -> URL? {
        let trimmed = baseURL.trimmed
        guard !trimmed.isEmpty,
              trimmed == trimmed.redacted,
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            return nil
        }
        guard var comps = URLComponents(string: trimmed),
              let host = comps.host, !host.isEmpty,
              comps.user == nil, comps.password == nil, comps.fragment == nil,
              let scheme = comps.scheme?.lowercased(),
              !comps.path.contains(".."),
              !comps.path.contains("//"),
              !comps.path.contains("\\") else {
            return nil
        }
        let isLocal = Endpoint.isLocalHost(host)
        let isSecureScheme = (scheme == "https" || scheme == "wss")
        let isPlainScheme = (scheme == "http" || scheme == "ws")
        guard isSecureScheme || (isPlainScheme && isLocal) else {
            return nil
        }

        comps.host = host.lowercased()
        comps.queryItems = nil
        comps.scheme = webSocket ? (isPlainScheme ? "ws" : "wss") : (isPlainScheme ? "http" : "https")

        var path = comps.path
        while path.hasSuffix("/") { path.removeLast() }
        let originalPathWasEmpty = path.isEmpty

        let knownSuffixes = [
            "/live/sessions",
            "/realtime/calls",
            "/realtime",
            "/chat/completions",
            "/responses",
            "/models",
            "/audio/transcriptions"
        ]
        var stripped = true
        while stripped {
            stripped = false
            let lowerPath = path.lowercased()
            for suffix in knownSuffixes where lowerPath.hasSuffix(suffix) {
                path = String(path.dropLast(suffix.count))
                while path.hasSuffix("/") { path.removeLast() }
                stripped = true
                break
            }
        }

        if path.isEmpty && originalPathWasEmpty {
            path = "/v1"
        }
        comps.path = path + targetSuffix
        return comps.url
    }

    /// Detects JWS/JWE-shaped OAuth tokens (such as ChatGPT subscription SIWC access tokens),
    /// including tokens prefixed with `"Bearer ..."` or embedded in a header value, while never
    /// rejecting valid OpenAI `sk-...` / `sk-proj-...` / `sk-svcacct-...` API keys.
    static func looksLikeSIWCOAuthToken(_ token: String) -> Bool {
        var clean = token.trimmed
        guard !clean.isEmpty else { return false }
        let fullRange = NSRange(location: 0, length: (clean as NSString).length)
        if let match = leadingBearerRegex.firstMatch(in: clean, options: [], range: fullRange),
           let swiftRange = Range(match.range, in: clean) {
            clean = String(clean[swiftRange.upperBound...]).trimmed
        }
        guard !clean.isEmpty else { return false }
        let range = NSRange(location: 0, length: (clean as NSString).length)
        if jwtTokenRegex.firstMatch(in: clean, options: [], range: range) != nil {
            return true
        }
        return embeddedJWTRegex.firstMatch(in: clean, options: [], range: range) != nil
    }

    /// Enforces strict API-key Bearer authentication for OpenAI Live & Responses WebSocket transports.
    /// Hard-rejects ChatGPT subscription (SIWC) mode, JWS/JWE OAuth tokens, and embedded whitespace/CRLF.
    static func validateOpenAIAPIKey(
        _ apiKey: String,
        isChatGPTSubscription: Bool = false,
        endpoint: String = "https://api.openai.com/v1"
    ) throws -> String {
        guard !isChatGPTSubscription else {
            throw DiveError("OpenAI Live/Responses WebSocket 仅支持 API Key 鉴权，不支持 ChatGPT 订阅账号（SIWC）。")
        }
        let clean = apiKey.trimmed
        if looksLikeSIWCOAuthToken(clean) {
            throw DiveError("检测到订阅 OAuth 令牌，OpenAI Live/Responses WebSocket 仅允许使用 API Key。")
        }
        guard !clean.contains(where: { $0.isWhitespace || $0.isNewline }) else {
            throw DiveError("实时流连接密钥无效。")
        }
        if !Endpoint.isLocal(endpoint) {
            guard !clean.isEmpty else {
                throw DiveError("实时流连接密钥无效。")
            }
        }
        return clean
    }

    /// Target PCM16 mono sample rate (16 kHz for legacy Realtime, 24 kHz for OpenAI Live v1).
    var targetAudioSampleRate: Double {
        switch self {
        case .legacyRealtime: return 16000
        case .openaiLiveV1: return 24000
        }
    }

    /// Exact byte length of one 40 ms mono PCM16LE audio chunk (`sampleRate * 0.04 * 2`).
    var pcm40msChunkBytes: Int {
        switch self {
        case .legacyRealtime: return 1280
        case .openaiLiveV1: return 1920
        }
    }

    /// OpenAI Live v1 permits background warm reservations under `.ultraFast` when bounded
    /// by the 120s idle billing circuit breaker (`SkydiveRealtimeCoordinator.openAIIdleDisconnectSeconds`).
    var allowsWarmReservation: Bool {
        allowsWarmReservation(idleDisconnectSeconds: 120, speedProfile: SpeedProfile.current)
    }

    func allowsWarmReservation(
        idleDisconnectSeconds: TimeInterval,
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> Bool {
        switch self {
        case .legacyRealtime:
            return true
        case .openaiLiveV1:
            return speedProfile == .ultraFast && idleDisconnectSeconds > 0 && idleDisconnectSeconds <= 120
        }
    }

    /// OpenAI Live v1 unconditionally supports audio-only WebSocket fallback; legacy preserves
    /// endpoint-specific fallback behavior via `supportsWSFallback(endpoint:overrideURL:)`.
    var supportsWSFallback: Bool {
        switch self {
        case .legacyRealtime: return false
        case .openaiLiveV1: return true
        }
    }

    func supportsWSFallback(endpoint: String, overrideURL: String? = nil) -> Bool {
        switch self {
        case .openaiLiveV1:
            return true
        case .legacyRealtime:
            if endpoint.lowercased().contains("aliyuncs.com") { return true }
            if let override = overrideURL?.trimmed, !override.isEmpty { return true }
            return false
        }
    }

    /// OpenAI Live WebSocket (`/v1/live/sessions`) is strictly audio-only; video is WebRTC-only.
    var supportsVideoOnWebSocket: Bool {
        switch self {
        case .legacyRealtime: return true
        case .openaiLiveV1: return false
        }
    }

    static func defaultSpeechEagerness(for speedProfile: SpeedProfile = SpeedProfile.current) -> String {
        speedProfile == .ultraFast ? "high" : "low"
    }

    /// Builds the OpenAI Live v1 session configuration dictionary shared by WebRTC POST `/v1/live/sessions`
    /// and WebSocket `session.start`.
    /// - Parameter includeAudioFormat: Must be `false` for WebRTC (SDP negotiates Opus) and `true` for WS (`audio/pcm` 24 kHz).
    static func buildOpenAILiveSessionPayload(
        model: String,
        instructions: String = "",
        speechEagerness: String? = nil,
        includeAudioFormat: Bool = false,
        includeWakePolicy: Bool = true,
        idleTimeoutS: Int = 20,
        includeTriggers: Bool = true,
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> [String: Any] {
        let cleanModel = model.trimmed
        let fallbackEagerness = defaultSpeechEagerness(for: speedProfile)
        let explicitEagerness = speechEagerness?.trimmed ?? ""
        let cleanEagerness = explicitEagerness.isEmpty ? fallbackEagerness : explicitEagerness
        var payload: [String: Any] = [
            "model": cleanModel,
            "instructions": instructions,
            "delegation": [
                "type": "client"
            ],
            "speech_eagerness": cleanEagerness,
            "idle_timeout_s": max(5, idleTimeoutS)
        ]

        if includeAudioFormat {
            payload["audio"] = [
                "input": [
                    "format": [
                        "type": "audio/pcm",
                        "rate": 24000
                    ]
                ]
            ]
        }

        if includeWakePolicy {
            payload["wake_policy"] = [
                "type": "speech"
            ]
        }

        if includeTriggers {
            payload["triggers"] = [
                [
                    "type": "decisions",
                    "event_type": OpenAILiveEventType.inputTranscriptDelta,
                    "decisions": [
                        [
                            "name": "addressed",
                            "type": "predicate",
                            "description": "True only when the user is directly addressing the desktop assistant rather than background media, another person, or standalone filler."
                        ],
                        [
                            "name": "actionable",
                            "type": "predicate",
                            "description": "True when the user requests a desktop operation, UI manipulation, screen inspection, or application task; false for pure conversation needing no screen action."
                        ],
                        [
                            "name": "how",
                            "type": "choice",
                            "options": allowedExecutionModes,
                            "description": "Choose direct_fast for routine single-step or direct UI actions, deep_think for multi-step, analytical, dense, or high-risk tasks, and chat_only for verbal-only replies."
                        ]
                    ]
                ]
            ]
        }

        return payload
    }

    /// Wraps an OpenAI Live session payload into the WebSocket `session.start` client event.
    static func buildOpenAILiveSessionStartEvent(sessionPayload: [String: Any]) -> [String: Any] {
        [
            "type": OpenAILiveEventType.sessionStart,
            "session": sessionPayload
        ]
    }
}
