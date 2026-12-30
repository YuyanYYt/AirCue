import Foundation

/// A route belongs to one goal. A preset is an editable configuration, not a
/// provider identity. In particular two presets can share the same endpoint.
struct LiveModelRouting: Sendable {
    enum Reason: String {
        case realtime, http, independent, siteEvidence, deepSelection, visualFallback
    }

    let stages: [Preferences]
    let reason: Reason

    static func sameEndpoint(_ lhs: String, _ rhs: String) -> Bool {
        guard let a = try? Endpoint.normalize(lhs), let b = try? Endpoint.normalize(rhs) else { return false }
        return a == b
    }

    static func sameEndpoint(_ lhs: ProviderPreset, _ rhs: ProviderPreset) -> Bool {
        lhs.authMode == rhs.authMode && sameEndpoint(lhs.baseURL, rhs.baseURL)
    }

    static func sameEndpoint(_ lhs: Preferences, _ rhs: Preferences) -> Bool {
        sameEndpoint(lhs.activeProvider, rhs.activeProvider)
    }

    static func isOpenAILive(_ p: Preferences) -> Bool {
        if LiveWireDialect.infer(
            baseURL: p.activeEndpoint,
            model: p.model,
            realtimeURLOverride: p.activeProvider.realtimeURLOverride
        ) == .openaiLiveV1 {
            return true
        }
        if p.apiProtocol.isRealtimeProtocol || sharedVoice(p) {
            if LiveWireDialect.infer(
                baseURL: p.effectiveWebRTCEndpoint,
                model: p.effectiveWebRTCModel,
                realtimeURLOverride: p.effectiveWebRTCOverride
            ) == .openaiLiveV1 {
                return true
            }
        }
        return false
    }

    static func isOpenAILive(baseURL: String, model: String, realtimeURLOverride: String? = nil) -> Bool {
        LiveWireDialect.infer(baseURL: baseURL, model: model, realtimeURLOverride: realtimeURLOverride) == .openaiLiveV1
    }

    /// A separately configured visual WebSocket is independent of the speech
    /// channel. A shared recipient must additionally have permission to see.
    private static func sharedVoice(_ p: Preferences) -> Bool {
        !p.isChatGPTSubscription &&
            p.usesWebRTCVoiceSession && p.model.trimmed == p.effectiveWebRTCModel.trimmed &&
            sameEndpoint(p.activeEndpoint, p.effectiveWebRTCEndpoint)
    }

    private static func allowsOpenAILiveWarm(_ p: Preferences) -> Bool {
        let primary = LiveWireDialect.infer(
            baseURL: p.activeEndpoint,
            model: p.model,
            realtimeURLOverride: p.activeProvider.realtimeURLOverride
        )
        if primary == .openaiLiveV1 {
            return p.apiProtocol == .webrtc
                && p.realtimeVoiceTransport != .realtimeWS
                && primary.allowsWarmReservation
        }
        if p.apiProtocol.isRealtimeProtocol || sharedVoice(p) {
            let voice = LiveWireDialect.infer(
                baseURL: p.effectiveWebRTCEndpoint,
                model: p.effectiveWebRTCModel,
                realtimeURLOverride: p.effectiveWebRTCOverride
            )
            if voice == .openaiLiveV1 {
                return p.realtimeVoiceTransport != .realtimeWS
                    && voice.allowsWarmReservation
            }
        }
        return true
    }

    static func canWarm(_ p: Preferences) -> Bool {
        !p.isChatGPTSubscription &&
            allowsOpenAILiveWarm(p) &&
            p.apiProtocol.isRealtimeProtocol && p.activeProvider.capabilities.supportsVision &&
            DiscoveredModel.classify(p.model) != .textOnly &&
            !p.model.trimmed.isEmpty && (!sharedVoice(p) || p.allowsWebRTCScreen)
    }

    /// True when the active provider uses a non-realtime HTTP API eligible for
    /// zero-token `HEAD /models` HTTP/2 + TLS keep-alive warming.
    static func canWarmHTTP(_ p: Preferences) -> Bool {
        !p.activeProvider.isChatGPTSubscription &&
            !isOpenAILive(p) &&
            !p.activeProvider.apiProtocol.isRealtimeProtocol &&
            !p.activeProvider.baseURL.trimmed.isEmpty &&
            !p.activeProvider.model.trimmed.isEmpty
    }

    /// nil before a speech session (or during a typed task). A negotiated
    /// audio-only session never authorizes sharing with the combined model.
    static func canStream(_ p: Preferences, voiceCanSee: Bool?) -> Bool {
        !isOpenAILive(p) && canWarm(p) && (!sharedVoice(p) || voiceCanSee != false)
    }

    static func transportInterrupted(_ error: Error) -> Bool {
        transportInterrupted(error, depth: 0)
    }

    private static func transportInterrupted(_ error: Error, depth: Int) -> Bool {
        guard depth <= 4 else { return false }
        if error is CancellationError || error is ModelFormatError { return false }
        if let realtime = error as? RealtimeTransportError {
            guard realtime.httpStatus != 401, realtime.httpStatus != 403 else { return false }
            return realtime.isRetryable
        }
        if let transport = error as? URLError {
            switch transport.code {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
                return true
            case .cancelled, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired,
                 .secureConnectionFailed, .userAuthenticationRequired, .badURL:
                return false
            default:
                break
            }
        }
        if let posix = error as? POSIXError {
            switch posix.code {
            case .ENOTCONN, .ECONNRESET, .EPIPE, .ETIMEDOUT, .ECONNABORTED, .ENETDOWN, .ENETUNREACH:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            switch Int32(nsError.code) {
            case ENOTCONN, ECONNRESET, EPIPE, ETIMEDOUT, ECONNABORTED, ENETDOWN, ENETUNREACH:
                return true
            default:
                return false
            }
        }
        if nsError.domain == NSURLErrorDomain {
            switch URLError.Code(rawValue: nsError.code) {
            case .timedOut, .networkConnectionLost, .cannotConnectToHost,
                 .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
                return true
            case .cancelled, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
                 .clientCertificateRejected, .clientCertificateRequired,
                 .secureConnectionFailed, .userAuthenticationRequired, .badURL:
                return false
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return transportInterrupted(underlying, depth: depth + 1)
        }
        return false
    }

    /// True when the user configured a non-realtime HTTP visual grounding model
    /// distinct from the realtime stream, without forcing a thinking Director serially on Turn 1.
    static func hasDedicatedGroundingVL(_ source: Preferences) -> Bool {
        guard !source.activeProvider.isChatGPTSubscription else { return false }
        let grounding = source.effectiveGroundingModel.trimmed
        guard !grounding.isEmpty,
              !DiscoveredModel.isRealtimeVision(grounding),
              !LiveWireDialect.isOpenAILiveModel(grounding),
              DiscoveredModel.classify(grounding) != .textOnly else { return false }
        let candidate = source.groundingPreferences(
            overrideModel: grounding,
            thinking: source.activeGroundingProvider?.thinking ?? .off
        )
        guard !candidate.apiProtocol.isRealtimeProtocol,
              !isOpenAILive(candidate),
              candidate.activeProvider.capabilities.supportsVision,
              !candidate.activeEndpoint.trimmed.isEmpty else { return false }
        if candidate.model.trimmed == source.model.trimmed &&
            sameEndpoint(candidate, source) {
            return false
        }
        if sameEndpoint(candidate, source),
           let director = source.directorPreferences(),
           director.model.trimmed == candidate.model.trimmed,
           sameEndpoint(director, candidate),
           candidate.activeProvider.thinking != .off {
            return false
        }
        return true
    }

    init(_ source: Preferences, voiceCanSee: Bool? = nil, requireSiteEvidence: Bool = false,
         deepSelection: Bool = false, directorModel: String? = nil, practice: Bool = false) {
        let sourceIsOpenAILive = Self.isOpenAILive(source)
        if source.activeProvider.isChatGPTSubscription {
            reason = .http
            stages = sourceIsOpenAILive ? [] : [source]
            return
        }
        let streaming = source.apiProtocol.isRealtimeProtocol || sourceIsOpenAILive
        let allowStream = !sourceIsOpenAILive && Self.canStream(source, voiceCanSee: voiceCanSee)
        let independent = source.activeGroundingProvider.map {
            !Self.sameEndpoint($0, source.activeProvider)
        } ?? false
        var alternatives = [Preferences]()
        func add(_ p: Preferences) {
            guard !p.apiProtocol.isRealtimeProtocol,
                  !Self.isOpenAILive(p),
                  p.activeProvider.capabilities.supportsVision,
                  DiscoveredModel.classify(p.model) != .textOnly,
                  !p.model.trimmed.isEmpty, !p.activeEndpoint.trimmed.isEmpty else { return }
            let matches: (Preferences) -> Bool = {
                $0.model.trimmed == p.model.trimmed && Self.sameEndpoint($0, p)
            }
            guard !matches(source), !alternatives.contains(where: matches) else { return }
            alternatives.append(p)
        }
        let grounding = source.effectiveGroundingModel
        if !grounding.isEmpty {
            add(source.groundingPreferences(overrideModel: grounding,
                                            thinking: source.activeGroundingProvider?.thinking ?? .off))
        }
        if let backup = source.activeGroundingProvider?.fallbackModel.trimmed, !backup.isEmpty {
            add(source.groundingPreferences(overrideModel: backup, thinking: nil))
        }
        // Never guess a paid model name or pick an unrelated saved profile.
        if (streaming || directorModel != nil),
           directorModel != nil || !source.directorModel.trimmed.isEmpty || source.directorProviderID != nil,
           let director = source.directorPreferences(), directorModel == nil || directorModel == director.model {
            add(director)
        }

        if !streaming {
            reason = .http
        } else if requireSiteEvidence {
            reason = .siteEvidence
        } else if !allowStream {
            reason = .visualFallback
        } else if !practice && independent {
            reason = .independent
        } else if !practice && deepSelection && !alternatives.isEmpty {
            reason = .deepSelection
        } else {
            reason = .realtime
        }
        if !sourceIsOpenAILive && (reason == .realtime || reason == .http) {
            alternatives.insert(source, at: 0)
        }
        stages = Array(alternatives.prefix(3))
    }

    /// A site check may arise *after* an ordinary WS turn. Its structured
    /// evidence is only supported by the HTTP planner. An absent capability
    /// blocks the check rather than silently switching search scope.
    func nextStage(from stage: Int, needsEvidence: Bool, blocked: Bool, madeProgress: Bool,
                   needsDetail: Bool = false) throws -> Int {
        guard stages.indices.contains(stage) else { throw DiveError("没有可用的视觉模型。") }
        if needsEvidence && stages[stage].apiProtocol.isRealtimeProtocol {
            guard let http = stages.firstIndex(where: { !$0.apiProtocol.isRealtimeProtocol }) else {
                throw DiveError("当前模型无法核实目标网站，请确认目标域名或配置支持核实的视觉模型。")
            }
            return http
        }
        if blocked && stages[0].autoEscalate && stages.indices.contains(stage + 1) {
            return stage + 1
        }
        if needsDetail, stages[stage].apiProtocol.isRealtimeProtocol,
           let http = stages.firstIndex(where: { !$0.apiProtocol.isRealtimeProtocol }) {
            return http
        }
        if madeProgress && !needsEvidence && !needsDetail && !blocked { return 0 }
        return stage
    }

    /// A meaningful change can end one detailed subtask inside the same
    /// window. Focus, video motion and loading alone do not warrant a switch.
    static func advancesPhase(_ evidence: ActionFeedback.Evidence, after action: Kind) -> Bool {
        switch evidence {
        case .window, .title, .controls, .content: return true
        case .viewport: return action == .scroll
        case .target, .editor, .focus, .focusReady, .screen, .output, .loading, .background, .unchanged: return false
        }
    }

    /// Keep an already resolved credential only within its exact service
    /// scope. A different endpoint must resolve its own credential.
    func provider(at index: Int, after current: Provider,
                  resolve: @escaping @Sendable (Preferences) throws -> Provider) async throws -> Provider? {
        guard stages.indices.contains(index) else { return nil }
        let next = stages[index]
        if Self.sameEndpoint(current.preferences, next) {
            return try Provider(next, token: next.isChatGPTSubscription ? nil : current.token)
        }
        return try await Task.detached(priority: .userInitiated) { try resolve(next) }.value
    }
}
