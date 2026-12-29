import Foundation

/// Only connection preferences travel with a profile. Shortcuts, history, guide mode
/// and execution policy remain global. Credentials stay in the endpoint-scoped Vault.
struct ModelProfile: Codable, Equatable, Sendable, Identifiable {
    let name: String
    let providers: [ProviderPreset]
    let activeProviderID: String
    let recognition: SpeechSource
    let bailianSpeechEndpoint: String
    let useWebRTCSpeechChannel: Bool
    let allowWebRTCScreen: Bool?
    let realtimeVoiceTransport: RealtimeVoiceTransport
    let speechModel: String
    let customSpeechProtocol: CustomSpeechProtocol
    let customSpeechEndpoint: String
    let customSpeechModel: String
    let customSpeechRealtimeURL: String
    let customTranscriptionModel: String
    let dualBrainEnabled: Bool
    let directorProviderID: String?
    let directorModel: String
    let directorThinking: ThinkingMode
    let speakWhileExecuting: Bool

    var id: String { name }

    init(_ p: Preferences) {
        name = p.profileTitle
        providers = p.providers
        activeProviderID = p.activeProviderID
        recognition = p.recognition
        bailianSpeechEndpoint = p.bailianSpeechEndpoint
        useWebRTCSpeechChannel = p.useWebRTCSpeechChannel
        allowWebRTCScreen = p.usesWebRTCVoiceSession ? p.allowWebRTCScreen : nil
        realtimeVoiceTransport = p.realtimeVoiceTransport
        speechModel = p.speechModel
        customSpeechProtocol = p.customSpeechProtocol
        customSpeechEndpoint = p.customSpeechEndpoint
        customSpeechModel = p.customSpeechModel
        customSpeechRealtimeURL = p.customSpeechRealtimeURL
        customTranscriptionModel = p.customTranscriptionModel
        dualBrainEnabled = p.dualBrainEnabled
        directorProviderID = p.directorProviderID
        directorModel = p.directorModel
        directorThinking = p.directorThinking
        speakWhileExecuting = p.speakWhileExecuting
    }

    func apply(to p: inout Preferences) {
        p.profileName = name
        p.providers = providers
        p.activeProviderID = activeProviderID
        p.recognition = recognition
        p.bailianSpeechEndpoint = bailianSpeechEndpoint
        p.useWebRTCSpeechChannel = useWebRTCSpeechChannel
        p.speechModel = speechModel
        p.customSpeechProtocol = customSpeechProtocol
        p.customSpeechEndpoint = customSpeechEndpoint
        p.customSpeechModel = customSpeechModel
        p.customSpeechRealtimeURL = customSpeechRealtimeURL
        p.customTranscriptionModel = customTranscriptionModel
        p.dualBrainEnabled = dualBrainEnabled
        p.directorProviderID = directorProviderID
        p.directorModel = directorModel
        p.directorThinking = directorThinking
        p.speakWhileExecuting = speakWhileExecuting
        p.realtimeVoiceTransport = realtimeVoiceTransport
        p.allowWebRTCScreen = p.usesWebRTCVoiceSession ? allowWebRTCScreen : nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        providers = try c.decode([ProviderPreset].self, forKey: .providers)
        activeProviderID = try c.decode(String.self, forKey: .activeProviderID)
        recognition = try c.decode(SpeechSource.self, forKey: .recognition)
        bailianSpeechEndpoint = try c.decode(String.self, forKey: .bailianSpeechEndpoint)
        useWebRTCSpeechChannel = try c.decode(Bool.self, forKey: .useWebRTCSpeechChannel)
        allowWebRTCScreen = try c.decodeIfPresent(Bool.self, forKey: .allowWebRTCScreen)
        realtimeVoiceTransport = try c.decodeIfPresent(RealtimeVoiceTransport.self, forKey: .realtimeVoiceTransport) ?? .auto
        speechModel = try c.decode(String.self, forKey: .speechModel)
        customSpeechProtocol = try c.decode(CustomSpeechProtocol.self, forKey: .customSpeechProtocol)
        customSpeechEndpoint = try c.decode(String.self, forKey: .customSpeechEndpoint)
        customSpeechModel = try c.decode(String.self, forKey: .customSpeechModel)
        customSpeechRealtimeURL = try c.decode(String.self, forKey: .customSpeechRealtimeURL)
        customTranscriptionModel = try c.decode(String.self, forKey: .customTranscriptionModel)
        dualBrainEnabled = try c.decode(Bool.self, forKey: .dualBrainEnabled)
        directorProviderID = try c.decodeIfPresent(String.self, forKey: .directorProviderID)
        directorModel = try c.decode(String.self, forKey: .directorModel)
        directorThinking = try c.decode(ThinkingMode.self, forKey: .directorThinking)
        speakWhileExecuting = try c.decode(Bool.self, forKey: .speakWhileExecuting)
    }
}

enum SpeechRoute: CaseIterable, Identifiable {
    case system, http, webSocket, webRTC
    var id: Self { self }
    var title: String {
        switch self {
        case .system: return "系统听写"
        case .http: return "HTTP"
        case .webSocket: return "WebSocket"
        case .webRTC: return "WebRTC"
        }
    }
    var transport: CustomSpeechProtocol {
        switch self {
        case .webSocket: return .realtimeWS
        case .webRTC: return .webrtcRealtime
        case .http, .system: return .openaiAudio
        }
    }
}

extension Preferences {
    var speechRoute: SpeechRoute {
        if usesWebRTCVoiceSession { return .webRTC }
        if recognition == .system { return .system }
        if recognition == .custom && customSpeechProtocol == .openaiAudio { return .http }
        return .webSocket
    }

    var profileTitle: String {
        if !profileName.trimmed.isEmpty { return profileName.trimmed }
        return usesWebRTCVoiceSession ? "WebRTC 实时方案" : "ASR 视觉方案"
    }

    var speechTitle: String {
        if usesWebRTCVoiceSession { return effectiveWebRTCModel }
        if recognition == .custom { return effectiveCustomSpeechModel }
        return recognition.label
    }

    var visionTitle: String {
        if apiProtocol.isRealtimeProtocol, activeGroundingProvider != nil, !effectiveGroundingModel.isEmpty {
            return effectiveGroundingModel
        }
        return model.trimmed
    }

    var speechService: String {
        if usesWebRTCVoiceSession { return effectiveWebRTCEndpoint }
        if recognition == .system { return "" }
        if recognition == .ark { return ArkSpeech.planURL }
        return recognition == .custom ? effectiveCustomSpeechEndpoint : endpoint
    }

    var hasModelSettings: Bool {
        isChatGPTSubscription || !model.trimmed.isEmpty || !activeEndpoint.trimmed.isEmpty ||
            !customSpeechModel.trimmed.isEmpty || !customSpeechEndpoint.trimmed.isEmpty || providers.count > 1
    }

    /// Keep the active profile in the original flat preferences format, so older
    /// builds can still read it. Only inactive profiles need separate snapshots.
    func switchingProfile(to name: String) throws -> Self {
        var next = self
        guard let i = otherProfiles.firstIndex(where: { $0.name == name }) else {
            throw DiveError("找不到这个方案。")
        }
        let target = next.otherProfiles.remove(at: i)
        if hasModelSettings { next.otherProfiles.append(ModelProfile(self)) }
        target.apply(to: &next)
        return try next.validatedModelSetup()
    }

    func newProfile(copy: Bool) -> Self {
        var next = self
        if hasModelSettings { next.otherProfiles.append(ModelProfile(self)) }
        if copy {
            // Credentials are scoped to the endpoint, but screen consent belongs
            // to one profile. An explicit denial also overrides legacy defaults.
            next.allowWebRTCScreen = usesWebRTCVoiceSession ? false : nil
        } else {
            ModelProfile(Preferences()).apply(to: &next)
            next.realtimeVoiceTransport = .auto
        }
        let base = copy ? String(profileTitle.prefix(32)) + " 副本" : "新方案"
        var name = base
        var i = 1
        while next.otherProfiles.contains(where: { $0.name == name }) {
            i += 1
            name = "\(base) \(i)"
        }
        next.profileName = name
        return next
    }

    /// Strict checks are for applying a setup, never for opening a partially
    /// configured installation or reading a legacy preferences file.
    func validatedModelSetup() throws -> Self {
        var p = try validated()
        if p.activeProvider.isChatGPTSubscription {
            guard let url = URL(string: p.activeEndpoint),
                  ChatGPTSubscriptionManager.isAllowedInferenceURL(url) else {
                throw DiveError("ChatGPT 订阅模式仅支持官方接口 https://api.openai.com/v1。")
            }
            p.activeProvider.baseURL = ChatGPTSubscriptionManager.resource
            p.activeProvider.apiProtocol = .responses
            p.activeProvider.useToolCalls = true
            p.activeProvider.capabilities.supportsToolCalls = true
            p.activeProvider.capabilities.supportsThinking = true
            p.activeProvider.capabilities.thinkingParameterStyle = .reasoningEffort
            p.activeProvider.realtimeURLOverride = nil
            p.activeProvider.visionWebSocketURL = nil
            p.activeProvider.groundingProviderID = nil
        }
        p.profileName = p.profileTitle
        guard p.profileName.count <= 40, p.profileName == p.profileName.redacted,
              !p.profileName.contains(where: \.isNewline) else {
            throw DiveError("方案名称限 40 个字符，请勿填入密钥。")
        }
        guard !p.otherProfiles.contains(where: { $0.name == p.profileName }) else {
            throw DiveError("已有同名方案，请换个名称。")
        }
        let directURLs = p.providers.flatMap { [$0.realtimeURLOverride, $0.visionWebSocketURL] } + [p.customSpeechRealtimeURL]
        for case let url? in directURLs where !url.isEmpty {
            let query = URLComponents(string: url)?.queryItems ?? []
            let credentialFields = ["api_key", "api-key", "apikey", "key", "access_token", "token", "authorization", "secret"]
            guard !query.contains(where: { credentialFields.contains($0.name.lowercased()) }) else {
                throw DiveError("请移除地址中的密钥，改填 API 密钥栏。")
            }
        }
        let mainRole = p.apiProtocol == .webrtc ? "实时" : "视觉"
        guard !p.activeEndpoint.isEmpty else { throw DiveError("请填写\(mainRole)模型的服务地址。") }
        guard !p.model.isEmpty else { throw DiveError("请填写\(mainRole)模型 ID。") }
        if p.apiProtocol.isRealtimeProtocol {
            _ = try Endpoint.realtimeURL(baseURL: p.activeEndpoint, model: p.model, override: p.visionSocketOverride)
            if let gp = p.activeGroundingProvider {
                guard !gp.baseURL.isEmpty, !p.effectiveGroundingModel.isEmpty else {
                    throw DiveError("请填写定位服务地址和模型 ID。")
                }
            }
        }
        if p.usesWebRTCVoiceSession {
            guard !p.effectiveWebRTCModel.isEmpty else { throw DiveError("请填写 WebRTC 实时模型 ID。") }
            _ = try Endpoint.webrtcURL(baseURL: p.effectiveWebRTCEndpoint, model: p.effectiveWebRTCModel,
                                       override: p.effectiveWebRTCOverride)
        } else if p.usesArkPlanASR {
            // Persist the automatic route so earlier versions also use the binary adapter.
            p.customSpeechModel = ArkSpeech.modelName
            p.customSpeechRealtimeURL = ""
            p.customTranscriptionModel = ""
        } else if p.recognition == .custom {
            if p.activeProvider.isChatGPTSubscription && p.effectiveCustomSpeechEndpoint.isEmpty {
                throw DiveError("ChatGPT 订阅模式不复用视觉服务地址作为语音识别接口，请填写自定义语音服务地址，或切换为豆包、百炼或系统听写。")
            }
            guard !p.customSpeechModel.isEmpty else { throw DiveError("请填写 ASR 模型 ID。") }
            if p.customSpeechProtocol == .realtimeWS {
                _ = try Endpoint.realtimeURL(baseURL: p.effectiveCustomSpeechEndpoint, model: p.customSpeechModel,
                                             override: p.customSpeechRealtimeURL)
            } else {
                _ = try OpenAITranscriptionSpeech.endpointURL(baseURL: p.effectiveCustomSpeechEndpoint)
            }
        }
        return p
    }

    /// The combined preset negotiates SDP over HTTP. The visual planner uses
    /// a separate WebSocket and must never try to open the SDP path as a socket.
    var visionSocketOverride: String? {
        apiProtocol == .webrtc ? activeProvider.visionWebSocketURL : activeProvider.realtimeURLOverride
    }

    /// Consent is independent of the negotiated model capabilities. Older profiles
    /// keep only the sharing scope they had before per-profile consent was added.
    var allowsWebRTCScreen: Bool {
        usesWebRTCVoiceSession && (allowWebRTCScreen ?? sendsScreenOverWebRTC)
    }

    /// Legacy combined-channel policy, never evidence of a live connection.
    var sendsScreenOverWebRTC: Bool {
        !isChatGPTSubscription && allowWebRTCScreen != false && apiProtocol == .webrtc && effectiveWebRTCEndpoint == activeEndpoint &&
            effectiveWebRTCModel == model && (effectiveGroundingModel.isEmpty || DiscoveredModel.isRealtimeVision(effectiveGroundingModel))
    }
}
