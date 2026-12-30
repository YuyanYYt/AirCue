import SwiftUI

enum ConfigChannelTab: String {
    case overview = "模型方案", brain = "视觉模型", speech = "语音输入", advanced = "高级设置"
}
enum ModelSlot { case primary, speech, grounding }

enum SpeechQuickPreset: String, CaseIterable, Identifiable {
    case doubaoArk
    case bailianBeijing
    case bailianSingapore
    case customWebSocket

    var id: String { rawValue }

    var title: String {
        switch self {
        case .doubaoArk: return "豆包双向流式 2.0"
        case .bailianBeijing: return "百炼实时语音 · 北京"
        case .bailianSingapore: return "百炼实时语音 · 新加坡"
        case .customWebSocket: return "自定义 WebSocket"
        }
    }
}

extension Notification.Name {
    static let airCueChatGPTAuthDidChange = Notification.Name("AirCueChatGPTAuthDidChange")
}

@MainActor
final class ModelConfigViewModel: ObservableObject {
    struct Feedback: Equatable {
        let text: String
        let isPositive: Bool
    }

    @Published var form = Preferences() {
        didSet {
            if oldValue.activeEndpoint != form.activeEndpoint ||
                oldValue.activeProviderID != form.activeProviderID ||
                oldValue.activeProvider.authMode != form.activeProvider.authMode {
                apiKeyInput = ""
                invalidateCatalog(.primary)
            }
            if oldValue.activeGroundingProvider?.baseURL != form.activeGroundingProvider?.baseURL ||
                oldValue.activeGroundingProvider?.id != form.activeGroundingProvider?.id {
                groundingKeyInput = ""
                invalidateCatalog(.grounding)
            }
            if oldValue.speechService != form.speechService || oldValue.speechRoute != form.speechRoute {
                speechKeyInput = ""
                invalidateCatalog(.speech)
            }
            // Check the recipient that was actually approved, even after an
            // intervening ASR draft or when editing an unsaved copy.
            if form.allowsWebRTCScreen, screenGrant != .initialDraft, screenGrant != .recipient(form) {
                form.allowWebRTCScreen = false
            }
            if oldValue != form { feedback = nil }
        }
    }
    @Published var channelTab: ConfigChannelTab = .overview
    @Published var apiKeyInput = ""
    @Published var groundingKeyInput = ""
    @Published var speechKeyInput = ""
    @Published var feedback: Feedback?
    @Published var keyRefreshToken = 0

    @Published var chatgptStatus: ChatGPTSubscriptionManager.Status = ChatGPTSubscriptionManager.shared.currentStatus
    @Published var chatgptBusy: Bool = false
    @Published var chatgptMessage: String = ""

    @Published private(set) var catalogSlot: ModelSlot?
    @Published private(set) var fetchingModels = false
    @Published var catalogStatus = ""
    @Published var discoveredModels: [DiscoveredModel] = []
    @Published var quickPickModels: [DiscoveredModel] = []
    @Published var modelQuery = ""
    @Published var capabilityFilter: ModelCapabilityFilter = .all
    private var fetchTask: Task<Void, Never>?
    private var catalogGeneration: UInt64 = 0
    private var chatgptLoginTask: Task<Void, Never>?
    private var baseline: Preferences?
    private var activeProfileName: String?
    private var screenGrant: ScreenGrant = .initialDraft
    private var savedSpeech: [SpeechRoute: SpeechDraft] = [:]
    private var previousASR: SpeechRoute = .system
    private var resumeShared = false
    private var sharedProviderID: String?
    private var independentProviderID: String?
    private var stashedAPIKeyState: StashedAPIKeyState?

    private struct StashedAPIKeyState {
        let providerID: String
        let baseURL: String
        let apiProtocol: APIProtocol
        let model: String
        let fallbackModel: String
        let useToolCalls: Bool
        let realtimeURLOverride: String?
        let visionWebSocketURL: String?
        let groundingProviderID: String?
    }

    init() {
        chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
    }

    private enum ScreenGrant: Equatable {
        // The visible default of a blank setup becomes a grant only on Save.
        case initialDraft, off
        case allowed(endpoint: String, model: String, signaling: String)

        static func recipient(_ p: Preferences) -> Self {
            .allowed(endpoint: p.effectiveWebRTCEndpoint.trimmed, model: p.effectiveWebRTCModel.trimmed,
                     signaling: p.effectiveWebRTCOverride?.trimmed ?? "")
        }
    }

    private struct SpeechDraft {
        let endpoint: String
        let model: String
        let override: String
        let transcription: String
        let allowScreen: Bool?
    }

    var hasChanges: Bool {
        (baseline.map { form != $0 } ?? false) ||
            (!form.activeProvider.isChatGPTSubscription && !apiKeyInput.isEmpty) ||
            !speechKeyInput.isEmpty || !groundingKeyInput.isEmpty
    }

    var linked: Bool { form.apiProtocol == .webrtc }

    /// Resolve legacy flags in the draft only. A combined RTC model is edited in
    /// one place. A different voice endpoint or model stays a separate channel.
    private static func editable(_ prefs: Preferences) -> Preferences {
        var p = prefs
        if p.usesWebRTCVoiceSession {
            // Freeze the old scope before changing channels in the editor.
            p.allowWebRTCScreen = prefs.allowsWebRTCScreen
            let service = p.effectiveWebRTCEndpoint
            let model = p.effectiveWebRTCModel
            let override = p.effectiveWebRTCOverride
            p.useWebRTCSpeechChannel = false
            if p.apiProtocol == .webrtc && service == p.activeEndpoint && model == p.model {
                p.activeProvider.realtimeURLOverride = override
                p.recognition = .system
                p.customSpeechProtocol = .openaiAudio
                p.customSpeechEndpoint = ""
                p.customSpeechModel = ""
                p.customSpeechRealtimeURL = ""
            } else {
                if p.apiProtocol == .webrtc {
                    p.activeProvider.apiProtocol = .realtime
                    p.activeProvider.realtimeURLOverride = p.activeProvider.visionWebSocketURL
                }
                p.recognition = .custom
                p.customSpeechProtocol = .webrtcRealtime
                p.customSpeechEndpoint = service
                p.customSpeechModel = model
                p.customSpeechRealtimeURL = override ?? ""
            }
        } else if p.recognition.isBailian || p.recognition == .ark {
            p.customSpeechEndpoint = p.speechService
            p.customSpeechModel = p.recognition == .ark ? ArkSpeech.modelName : p.recognition.rawValue
            p.customSpeechProtocol = .realtimeWS
            p.customSpeechRealtimeURL = ""
            p.customTranscriptionModel = ""
            p.recognition = .custom
        }
        return p
    }

    func loadIfNeeded(from state: Session) {
        if baseline == nil { syncSavedForm(from: state) }
    }

    func syncSavedForm(from state: Session) {
        load(state.prefs, blank: !state.prefs.hasModelSettings && !state.prefs.usesWebRTCVoiceSession)
        if state.prefs.hasModelSettings { activeProfileName = state.prefs.profileTitle }
        baseline = form
    }

    private func load(_ prefs: Preferences, blank: Bool) {
        activeProfileName = nil
        let draft = Self.editable(prefs)
        screenGrant = blank ? .initialDraft : (draft.allowsWebRTCScreen ? .recipient(draft) : .off)
        form = draft
        apiKeyInput = ""
        groundingKeyInput = ""
        speechKeyInput = ""
        feedback = nil
        stashedAPIKeyState = nil
        resetCatalog()
        savedSpeech = [:]
        previousASR = form.usesWebRTCVoiceSession ? .system : form.speechRoute
        resumeShared = linked
        sharedProviderID = linked ? form.activeProviderID : nil
        independentProviderID = linked ? nil : form.activeProviderID
        chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
        if !chatgptBusy { chatgptMessage = "" }
        keyRefreshToken += 1
    }

    func refreshChatGPTStatus() {
        chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
    }

    func beginProfile(from state: Session, copy: Bool) {
        loadIfNeeded(from: state)
        load(state.prefs.newProfile(copy: copy), blank: !copy)
        channelTab = .overview
    }

    func switchProfile(_ name: String, in state: Session) {
        do {
            let next = try state.prefs.switchingProfile(to: name)
            try state.save(next, key: "")
            syncSavedForm(from: state)
            channelTab = .overview
            reportStatus(next, in: state, success: "已切换方案")
            state.flash = ""
        } catch { showError(error) }
    }

    func apply(to state: Session) {
        do {
            // Merge only the draft's model settings, as the user may have toggled
            // guide mode or changed other preferences while the editor was open.
            var next = state.prefs
            ModelProfile(form).apply(to: &next)
            next.realtimeVoiceTransport = form.realtimeVoiceTransport
            next.otherProfiles = form.otherProfiles
            if next.activeProvider.isChatGPTSubscription {
                next.activeProvider.baseURL = ChatGPTSubscriptionManager.resource
                next.activeProvider.apiProtocol = .responses
                next.activeProvider.useToolCalls = true
                next.activeProvider.capabilities.supportsToolCalls = true
                next.activeProvider.capabilities.supportsThinking = true
                next.activeProvider.capabilities.thinkingParameterStyle = .reasoningEffort
                next.activeProvider.realtimeURLOverride = nil
                next.activeProvider.visionWebSocketURL = nil
                next.activeProvider.groundingProviderID = nil
            }
            if next.apiProtocol.isRealtimeProtocol,
               let gid = next.activeProvider.groundingProviderID,
               let gIdx = next.providers.firstIndex(where: { $0.id == gid }),
               next.providers[gIdx].isChatGPTSubscription {
                next.providers[gIdx].baseURL = ChatGPTSubscriptionManager.resource
                next.providers[gIdx].apiProtocol = .responses
                next.providers[gIdx].useToolCalls = true
                next.providers[gIdx].capabilities.supportsToolCalls = true
                next.providers[gIdx].capabilities.supportsThinking = true
                next.providers[gIdx].capabilities.thinkingParameterStyle = .reasoningEffort
                next.providers[gIdx].realtimeURLOverride = nil
                next.providers[gIdx].visionWebSocketURL = nil
                next.activeProvider.fallbackModel = next.providers[gIdx].model
            }
            next = try next.validatedModelSetup()
            let ground = next.apiProtocol.isRealtimeProtocol ? next.activeGroundingProvider : nil
            let primaryKey = next.activeProvider.isChatGPTSubscription ? "" : apiKeyInput
            let effectiveGroundingKey = (ground == nil || ground!.isChatGPTSubscription) ? "" : groundingKeyInput
            if let ground, !ground.isChatGPTSubscription, ground.baseURL == next.activeEndpoint, !effectiveGroundingKey.trimmed.isEmpty,
               !primaryKey.trimmed.isEmpty, effectiveGroundingKey.trimmed != primaryKey.trimmed {
                throw DiveError("同一地址的视觉和定位模型共用一把密钥。")
            }
            try state.save(next, key: primaryKey,
                           speechKey: next.speechRoute == .system ? "" : speechKeyInput,
                           groundingKey: effectiveGroundingKey)
            syncSavedForm(from: state)
            channelTab = .overview
            state.flash = ""
            state.notice = ""
            reportStatus(next, in: state, success: "方案已生效")
        } catch { showError(error) }
    }

    private func reportStatus(_ setup: Preferences, in state: Session, success: String) {
        let groundingIsChatGPT = setup.apiProtocol.isRealtimeProtocol && (setup.activeGroundingProvider?.isChatGPTSubscription == true)
        if setup.activeProvider.isChatGPTSubscription || groundingIsChatGPT {
            let status = ChatGPTSubscriptionManager.shared.reloadFromDisk()
            chatgptStatus = status
            if !status.ready {
                if let halted = status.stoppedReason?.trimmed, !halted.isEmpty {
                    feedback = Feedback(text: halted, isPositive: false)
                } else if status.signedIn && !status.hasDirectScope {
                    feedback = Feedback(text: "已保存，请重新登录并授权 GPT 订阅权限", isPositive: false)
                } else {
                    feedback = Feedback(text: "已保存，请先登录 GPT 订阅账号", isPositive: false)
                }
                return
            }
            if setup.activeProvider.isChatGPTSubscription && setup.model.trimmed.isEmpty {
                feedback = Feedback(text: "已登录 GPT 订阅，请选择模型", isPositive: false)
                return
            }
            if groundingIsChatGPT && setup.effectiveGroundingModel.trimmed.isEmpty {
                feedback = Feedback(text: "已登录 GPT 订阅，请选择定位模型", isPositive: false)
                return
            }
        }
        if setup.activeProvider.isChatGPTSubscription {
            if setup.speechRoute != .system && !Vault.speechConfigured(setup.speechService, allowSharedLLMFallback: setup.allowsSharedSpeechKeyFallback) {
                feedback = Feedback(text: "已保存，请补充语音密钥", isPositive: false)
            } else {
                feedback = Feedback(text: success, isPositive: true)
            }
            return
        }
        if !state.configured {
            let role = setup.activeProvider.isCredentialConfigured ? "定位" : (setup.apiProtocol == .webrtc ? "实时" : "视觉")
            feedback = Feedback(text: "已保存，请补充\(role)密钥", isPositive: false)
        } else if setup.speechRoute != .system && !Vault.speechConfigured(setup.speechService, allowSharedLLMFallback: setup.allowsSharedSpeechKeyFallback) {
            feedback = Feedback(text: "已保存，请补充语音密钥", isPositive: false)
        } else {
            feedback = Feedback(text: success, isPositive: true)
        }
    }

    private func showError(_ error: Error) {
        let safe = ChatGPTSubscriptionManager.shared.redact(error.localizedDescription).redacted
        feedback = Feedback(text: safe, isPositive: false)
    }

    private static func isOpenAIEndpoint(_ raw: String) -> Bool {
        guard let host = URLComponents(string: raw.trimmed)?.host?.lowercased() else { return false }
        return host == "api.openai.com" || host.hasSuffix(".openai.com")
    }

    private static func preferredChatGPTModel(from models: [DiscoveredModel]) -> DiscoveredModel? {
        guard !models.isEmpty else { return nil }
        let candidates = models.filter { $0.canImportAsMainBrain && $0.capability != .realtime }
        let pool = candidates.isEmpty ? models : candidates
        let preferredPrefixes = ["gpt-5.4", "gpt-5.3", "gpt-5.2", "gpt-5.1", "gpt-5", "gpt-4.1", "gpt-4o"]
        for prefix in preferredPrefixes {
            if let exact = pool.first(where: { $0.id.lowercased() == prefix }) {
                return exact
            }
            if let nonMini = pool.first(where: {
                let lower = $0.id.lowercased()
                return lower.hasPrefix(prefix) && !lower.contains("mini") && !lower.contains("nano")
            }) {
                return nonMini
            }
            if let match = pool.first(where: { $0.id.lowercased().hasPrefix(prefix) }) {
                return match
            }
        }
        if let firstVision = pool.first(where: { $0.capability == .vision }) {
            return firstVision
        }
        return pool.first
    }

    func setVisionAuthMode(_ mode: ProviderAuthMode) {
        if mode == .chatgptSubscription && linked {
            setLinked(false)
        }
        guard mode != form.activeProvider.authMode else { return }

        let previousBaseURL = form.activeEndpoint.trimmed
        let pendingAPIKey = apiKeyInput.trimmed
        let pendingSpeechKey = speechKeyInput.trimmed

        if mode == .chatgptSubscription {
            var p = form
            var shouldCarryKeyToSpeech = false
            if p.recognition == .custom && !p.usesArkPlanASR {
                if p.customSpeechEndpoint.trimmed.isEmpty {
                    if !previousBaseURL.isEmpty && !Self.isOpenAIEndpoint(previousBaseURL) {
                        p.customSpeechEndpoint = previousBaseURL
                        shouldCarryKeyToSpeech = true
                    }
                } else if !previousBaseURL.isEmpty && !Self.isOpenAIEndpoint(previousBaseURL),
                          let normPrev = try? Endpoint.normalize(previousBaseURL),
                          let normSpeech = try? Endpoint.normalize(p.customSpeechEndpoint),
                          normPrev == normSpeech {
                    shouldCarryKeyToSpeech = true
                }
            } else if p.recognition.isBailian && p.bailianSpeechEndpoint.trimmed.isEmpty {
                if !previousBaseURL.isEmpty && !Self.isOpenAIEndpoint(previousBaseURL) {
                    p.bailianSpeechEndpoint = previousBaseURL
                    shouldCarryKeyToSpeech = true
                }
            }

            let prev = p.activeProvider
            stashedAPIKeyState = StashedAPIKeyState(
                providerID: prev.id,
                baseURL: prev.baseURL,
                apiProtocol: prev.apiProtocol,
                model: prev.model,
                fallbackModel: prev.fallbackModel,
                useToolCalls: prev.useToolCalls,
                realtimeURLOverride: prev.realtimeURLOverride,
                visionWebSocketURL: prev.visionWebSocketURL,
                groundingProviderID: prev.groundingProviderID
            )

            var preset = prev
            preset.authMode = .chatgptSubscription
            preset.baseURL = ChatGPTSubscriptionManager.resource
            preset.apiProtocol = .responses
            preset.useToolCalls = true
            preset.model = ""
            preset.realtimeURLOverride = nil
            preset.visionWebSocketURL = nil
            preset.groundingProviderID = nil
            preset.fallbackModel = ""
            Self.refreshInferredCapabilities(of: &preset, previousModel: prev.model)
            preset.capabilities.supportsToolCalls = true
            preset.capabilities.supportsThinking = true
            preset.capabilities.thinkingParameterStyle = .reasoningEffort
            p.activeProvider = preset

            form = p
            apiKeyInput = ""
            if !pendingSpeechKey.isEmpty {
                speechKeyInput = pendingSpeechKey
            } else if shouldCarryKeyToSpeech && !pendingAPIKey.isEmpty {
                speechKeyInput = pendingAPIKey
            }

            resetCatalog()
            chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
            if chatgptStatus.ready {
                fetchCatalog(.primary)
            }
        } else {
            var p = form
            var preset = p.activeProvider
            let prevModel = preset.model
            preset.authMode = .apiKey
            if let stashed = stashedAPIKeyState, stashed.providerID == preset.id {
                preset.baseURL = stashed.baseURL
                preset.apiProtocol = stashed.apiProtocol
                preset.model = stashed.model
                preset.fallbackModel = stashed.fallbackModel
                preset.useToolCalls = stashed.useToolCalls
                preset.realtimeURLOverride = stashed.realtimeURLOverride
                preset.visionWebSocketURL = stashed.visionWebSocketURL
                preset.groundingProviderID = stashed.groundingProviderID
                stashedAPIKeyState = nil
            }
            Self.refreshInferredCapabilities(of: &preset, previousModel: prevModel)
            p.activeProvider = preset
            form = p
            resetCatalog()
            if !pendingSpeechKey.isEmpty {
                speechKeyInput = pendingSpeechKey
            }
        }
    }

    func setGroundingAuthMode(_ mode: ProviderAuthMode) {
        guard let gp = form.activeGroundingProvider, mode != gp.authMode else { return }
        if mode == .chatgptSubscription {
            stashedAPIKeyState = StashedAPIKeyState(
                providerID: gp.id,
                baseURL: gp.baseURL,
                apiProtocol: gp.apiProtocol,
                model: gp.model,
                fallbackModel: gp.fallbackModel,
                useToolCalls: gp.useToolCalls,
                realtimeURLOverride: gp.realtimeURLOverride,
                visionWebSocketURL: gp.visionWebSocketURL,
                groundingProviderID: gp.groundingProviderID
            )
            updateProvider(.grounding) { preset in
                let prevModel = preset.model
                preset.authMode = .chatgptSubscription
                preset.baseURL = ChatGPTSubscriptionManager.resource
                preset.apiProtocol = .responses
                preset.useToolCalls = true
                preset.model = ""
                preset.fallbackModel = ""
                preset.realtimeURLOverride = nil
                preset.visionWebSocketURL = nil
                Self.refreshInferredCapabilities(of: &preset, previousModel: prevModel)
                preset.capabilities.supportsToolCalls = true
                preset.capabilities.supportsThinking = true
                preset.capabilities.thinkingParameterStyle = .reasoningEffort
            }
            form.activeProvider.fallbackModel = ""
            groundingKeyInput = ""
            resetCatalog()
            chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
            if chatgptStatus.ready {
                fetchCatalog(.grounding)
            }
        } else {
            updateProvider(.grounding) { preset in
                let prevModel = preset.model
                preset.authMode = .apiKey
                if let stashed = stashedAPIKeyState, stashed.providerID == preset.id {
                    preset.baseURL = stashed.baseURL
                    preset.apiProtocol = stashed.apiProtocol
                    preset.model = stashed.model
                    preset.fallbackModel = stashed.fallbackModel
                    preset.useToolCalls = stashed.useToolCalls
                    stashedAPIKeyState = nil
                }
                Self.refreshInferredCapabilities(of: &preset, previousModel: prevModel)
            }
            form.activeProvider.fallbackModel = form.activeGroundingProvider?.model ?? ""
            resetCatalog()
        }
    }

    func loginChatGPT(fresh: Bool = false) {
        chatgptLoginTask?.cancel()
        ChatGPTSubscriptionManager.shared.cancelLogin()
        chatgptBusy = true
        chatgptMessage = "正在浏览器中登录 ChatGPT..."
        feedback = nil
        chatgptLoginTask = Task { [weak self] in
            guard let self else { return }
            do {
                let status = try await ChatGPTSubscriptionManager.shared.login(fresh: fresh)
                guard !Task.isCancelled else { return }
                self.chatgptStatus = status
                self.chatgptBusy = false
                self.chatgptLoginTask = nil
                let who = status.email.trimmed.isEmpty ? "ChatGPT" : status.email.trimmed
                self.chatgptMessage = "已登录 \(who)"
                NotificationCenter.default.post(name: .airCueChatGPTAuthDidChange, object: nil)
                self.fetchTask?.cancel()
                self.fetchTask = nil
                await self.refreshChatGPTModels(for: self.form.activeProvider.isChatGPTSubscription ? .primary : .grounding)
                if self.form.activeProvider.isChatGPTSubscription {
                    if self.form.model.trimmed.isEmpty {
                        self.feedback = Feedback(text: "已登录 GPT 订阅，请选择模型", isPositive: true)
                    } else {
                        self.feedback = Feedback(text: "已登录 \(who)", isPositive: true)
                    }
                } else if self.form.activeGroundingProvider?.isChatGPTSubscription == true {
                    if self.form.effectiveGroundingModel.trimmed.isEmpty {
                        self.feedback = Feedback(text: "已登录 GPT 订阅，请选择定位模型", isPositive: true)
                    } else {
                        self.feedback = Feedback(text: "已登录 \(who)", isPositive: true)
                    }
                }
            } catch is CancellationError {
                self.chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
                self.chatgptBusy = false
                self.chatgptLoginTask = nil
                self.chatgptMessage = "已取消登录"
            } catch {
                self.chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
                self.chatgptBusy = false
                self.chatgptLoginTask = nil
                let safe = ChatGPTSubscriptionManager.shared.redact(error.localizedDescription).redacted
                self.chatgptMessage = safe.isEmpty ? "ChatGPT 登录失败，请重试。" : safe
            }
        }
    }

    func cancelChatGPTLogin() {
        ChatGPTSubscriptionManager.shared.cancelLogin()
        chatgptLoginTask?.cancel()
        chatgptLoginTask = nil
        chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
        chatgptBusy = false
        chatgptMessage = "已取消登录"
    }

    func logoutChatGPT() {
        chatgptLoginTask?.cancel()
        chatgptLoginTask = nil
        chatgptBusy = true
        chatgptMessage = "正在退出 ChatGPT 账号..."
        Task { [weak self] in
            guard let self else { return }
            _ = await ChatGPTSubscriptionManager.shared.logout()
            self.chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
            self.chatgptBusy = false
            self.chatgptMessage = "已退出 ChatGPT 账号"
            if self.form.activeProvider.isChatGPTSubscription && self.catalogSlot == .primary {
                self.resetCatalog()
            }
            NotificationCenter.default.post(name: .airCueChatGPTAuthDidChange, object: nil)
        }
    }

    func refreshChatGPTModels(for slot: ModelSlot = .primary) async {
        catalogGeneration &+= 1
        let generation = catalogGeneration
        let targetSlot: ModelSlot = (slot == .grounding && form.activeGroundingProvider?.isChatGPTSubscription == true) ? .grounding : .primary
        catalogSlot = targetSlot
        fetchingModels = true
        quickPickModels = []
        catalogStatus = "正在获取 GPT 订阅模型…"
        do {
            let models = try await ChatGPTSubscriptionManager.shared.fetchModels()
            let isValidSlot = (targetSlot == .primary && form.activeProvider.isChatGPTSubscription)
                || (targetSlot == .grounding && form.activeGroundingProvider?.isChatGPTSubscription == true)
            guard !Task.isCancelled, generation == catalogGeneration, isValidSlot else {
                if generation == catalogGeneration { fetchingModels = false }
                return
            }
            chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
            discoveredModels = models
            catalogStatus = models.isEmpty ? "服务未返回模型，可手动填写模型 ID。" : "共 \(models.count) 个订阅模型"
            if targetSlot == .grounding {
                let current = (form.activeGroundingProvider?.model ?? "").trimmed
                if current.isEmpty, let picked = Self.preferredChatGPTModel(from: models) {
                    applyQuickPickModel(picked, for: .grounding)
                }
            } else {
                let current = form.model.trimmed
                if current.isEmpty, let picked = Self.preferredChatGPTModel(from: models) {
                    setDiscoveredAsMainModel(picked)
                }
            }
            fetchingModels = false
        } catch {
            guard !Task.isCancelled, generation == catalogGeneration else {
                if generation == catalogGeneration { fetchingModels = false }
                return
            }
            chatgptStatus = ChatGPTSubscriptionManager.shared.currentStatus
            catalogStatus = ChatGPTSubscriptionManager.shared.redact(error.localizedDescription).redacted
            fetchingModels = false
        }
    }

    func applySpeechPreset(_ preset: SpeechQuickPreset) {
        if linked { setLinked(false) }
        var p = form
        p.useWebRTCSpeechChannel = false
        p.allowWebRTCScreen = nil
        p.recognition = .custom
        p.customSpeechProtocol = .realtimeWS
        p.customSpeechRealtimeURL = ""
        p.customTranscriptionModel = ""
        switch preset {
        case .doubaoArk:
            p.customSpeechEndpoint = ArkSpeech.planURL
            p.customSpeechModel = ArkSpeech.modelName
        case .bailianBeijing:
            p.customSpeechEndpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1"
            p.customSpeechModel = SpeechSource.fun.rawValue
        case .bailianSingapore:
            p.customSpeechEndpoint = "https://dashscope-intl.aliyuncs.com/compatible-mode/v1"
            p.customSpeechModel = SpeechSource.fun.rawValue
        case .customWebSocket:
            p.customSpeechEndpoint = ""
            p.customSpeechModel = ""
        }
        form = p
    }

    func chooseMode(realtime: Bool) {
        selectSpeech(realtime ? .webRTC : previousASR)
    }

    func editsCurrentWebRTC(_ state: Session) -> Bool {
        activeProfileName == state.prefs.profileTitle && state.prefs.usesWebRTCVoiceSession &&
            form.usesWebRTCVoiceSession && ScreenGrant.recipient(form) == .recipient(state.prefs)
    }

    func setWebRTCScreenAllowed(_ allowed: Bool, in state: Session) {
        guard form.usesWebRTCVoiceSession else { return }
        // Grants take effect with Save. Revoking consent on the running profile
        // stops sharing now, without applying unrelated settings or draft keys.
        if !allowed, editsCurrentWebRTC(state), state.prefs.allowsWebRTCScreen {
            if state.listening || state.busy || state.webrtc.isConnected {
                state.stop("已停止实时画面共享。")
            }
            var next = state.prefs
            next.allowWebRTCScreen = false
            do {
                try state.save(next, key: "")
                baseline?.allowWebRTCScreen = false
            } catch {
                showError(error)
                return
            }
        }
        screenGrant = allowed ? .recipient(form) : .off
        form.allowWebRTCScreen = allowed
    }

    func selectSpeech(_ route: SpeechRoute) {
        let current = form.speechRoute
        guard route != current else { return }
        if current != .webRTC { previousASR = current }
        else { resumeShared = linked }
        if current != .system {
            savedSpeech[current] = SpeechDraft(endpoint: linked ? form.activeEndpoint : form.customSpeechEndpoint,
                                               model: form.speechTitle,
                                               override: linked ? (form.effectiveWebRTCOverride ?? "") : form.customSpeechRealtimeURL,
                                               transcription: form.customTranscriptionModel,
                                               allowScreen: form.allowWebRTCScreen)
        }
        if linked { setLinked(false) }
        var p = form
        p.useWebRTCSpeechChannel = false
        p.recognition = route == .system ? .system : .custom
        p.customSpeechProtocol = route.transport
        let draft = savedSpeech[route]
        p.allowWebRTCScreen = route == .webRTC ? (draft?.allowScreen ?? (screenGrant == .initialDraft)) : nil
        p.customSpeechEndpoint = draft?.endpoint ?? ""
        p.customSpeechModel = draft?.model ?? ""
        p.customSpeechRealtimeURL = draft?.override ?? ""
        p.customTranscriptionModel = draft?.transcription ?? ""
        form = p
        if route == .webRTC && (resumeShared || (sharedProviderID == nil && p.activeEndpoint.isEmpty && p.model.isEmpty)) {
            setLinked(true)
        }
    }

    /// A WebRTC primary always takes over the microphone. Keep a distinct visual
    /// preset for ASR so selecting ASR never mutates the original RTC service.
    func setLinked(_ enabled: Bool) {
        guard enabled != linked else { return }
        var p = form
        let wasChatGPT = p.activeProvider.isChatGPTSubscription
        let pendingSpeechKey = speechKeyInput
        let pendingPrimaryKey = wasChatGPT ? "" : apiKeyInput
        let pendingGroundingKey = groundingKeyInput
        let previousGrounding = p.activeGroundingProvider
        if enabled {
            independentProviderID = p.activeProviderID
            var shared = p.providers.first { $0.id == sharedProviderID } ??
                ProviderPreset(name: "实时音视频", baseURL: "", apiProtocol: .webrtc, useToolCalls: true)
            let service = p.effectiveCustomSpeechEndpoint
            if p.activeProviderID == "manual-default" && !p.activeProvider.isChatGPTSubscription &&
                p.activeEndpoint.isEmpty && p.model.isEmpty &&
                p.activeProvider.capabilities.coordinateSpace == .norm1000 &&
                !p.activeProvider.capabilities.coordinateSpaceOverridden {
                p.providers.removeAll { $0.id == "manual-default" }
                independentProviderID = nil
            }
            shared.baseURL = service
            shared.model = p.customSpeechModel
            shared.realtimeURLOverride = p.customSpeechRealtimeURL.trimmed.isEmpty ? nil : p.customSpeechRealtimeURL
            p.activeProvider = shared
            sharedProviderID = shared.id
            p.recognition = .system
            p.customSpeechProtocol = .openaiAudio
            p.customSpeechEndpoint = ""
            p.customSpeechModel = ""
            p.customSpeechRealtimeURL = ""
        } else {
            let savedCoordinateSpace = p.activeProvider.capabilities.coordinateSpace
            let savedCoordinateSpaceOverridden = p.activeProvider.capabilities.coordinateSpaceOverridden
            sharedProviderID = p.activeProviderID
            p.recognition = .custom
            p.customSpeechProtocol = .webrtcRealtime
            p.customSpeechEndpoint = p.activeEndpoint
            p.customSpeechModel = p.model
            p.customSpeechRealtimeURL = p.activeProvider.realtimeURLOverride ?? ""
            if let earlier = p.providers.first(where: {
                $0.id == independentProviderID && $0.apiProtocol != .webrtc &&
                ($0.isChatGPTSubscription || !$0.baseURL.isEmpty || !$0.model.isEmpty ||
                 $0.capabilities.coordinateSpace != .norm1000 || $0.capabilities.coordinateSpaceOverridden)
            }) {
                p.activeProvider = earlier
            } else if let ground = p.activeGroundingProvider, !ground.apiProtocol.isRealtimeProtocol {
                let model = p.effectiveGroundingModel
                p.activeProvider = ground
                let previousModel = p.activeProvider.model
                if !model.isEmpty {
                    p.activeProvider.model = model
                    if model.trimmed.caseInsensitiveCompare(previousModel.trimmed) != .orderedSame {
                        p.activeProvider.capabilities.coordinateSpaceOverridden = false
                    }
                }
                Self.refreshInferredCapabilities(of: &p.activeProvider, previousModel: previousModel)
            } else if !p.fallbackModel.trimmed.isEmpty && !DiscoveredModel.isRealtimeVision(p.fallbackModel) {
                var vision = p.groundingPreferences(overrideModel: p.fallbackModel).activeProvider
                vision.id = UUID().uuidString
                vision.name = "视觉定位"
                vision.fallbackModel = ""
                vision.realtimeURLOverride = nil
                p.activeProvider = vision
            } else {
                var vision = p.providers.first { $0.apiProtocol == .chat && $0.baseURL.isEmpty && $0.model.isEmpty }
                    ?? ProviderPreset(name: "独立视觉", baseURL: "", useToolCalls: true)
                if !vision.capabilities.coordinateSpaceOverridden &&
                    (savedCoordinateSpaceOverridden || (vision.capabilities.coordinateSpace == .norm1000 && savedCoordinateSpace != .norm1000)) {
                    vision.capabilities.coordinateSpace = savedCoordinateSpace
                    if savedCoordinateSpaceOverridden {
                        vision.capabilities.coordinateSpaceOverridden = true
                    }
                }
                p.activeProvider = vision
            }
            independentProviderID = p.activeProviderID
        }
        form = p
        if enabled {
            if !p.activeProvider.isChatGPTSubscription &&
                !Vault.configured(p.activeEndpoint) && !Vault.hasDedicatedSpeechKey(p.activeEndpoint) {
                apiKeyInput = pendingSpeechKey
                speechKeyInput = ""
            } else {
                speechKeyInput = pendingSpeechKey
            }
        } else {
            speechKeyInput = (pendingSpeechKey.isEmpty && !wasChatGPT) ? pendingPrimaryKey : pendingSpeechKey
            if !p.activeProvider.isChatGPTSubscription, previousGrounding?.id == p.activeProviderID {
                apiKeyInput = pendingGroundingKey
            }
        }
    }

    func setVisualProtocol(_ value: APIProtocol) {
        guard !form.activeProvider.isChatGPTSubscription, value != form.apiProtocol, value != .webrtc else { return }
        var preset = form.activeProvider
        preset.apiProtocol = value
        preset.realtimeURLOverride = nil
        if value.isRealtimeProtocol { preset.useToolCalls = true }
        if preset.groundingProviderID != nil {
            preset.groundingProviderID = nil
            preset.fallbackModel = ""
        }
        form.activeProvider = preset
    }

    func useRealtimeProvider(_ provider: ProviderPreset) {
        guard provider.apiProtocol == .webrtc, form.usesWebRTCVoiceSession else { return }
        if linked {
            form.activeProviderID = provider.id
            sharedProviderID = provider.id
        } else {
            form.customSpeechEndpoint = provider.baseURL
            form.customSpeechModel = provider.model
            form.customSpeechRealtimeURL = provider.realtimeURLOverride ?? ""
        }
    }

    func selectProvider(_ id: String, for slot: ModelSlot) {
        guard let target = form.providers.first(where: { $0.id == id }) else { return }
        if slot == .grounding {
            form.activeProvider.groundingProviderID = id
            form.activeProvider.fallbackModel = target.model
        } else if target.apiProtocol != .webrtc {
            form.activeProviderID = id
            independentProviderID = id
            if target.isChatGPTSubscription {
                chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
            }
        }
    }

    func addProvider(for slot: ModelSlot) {
        let preset = ProviderPreset(name: slot == .grounding ? "独立定位" : "新视觉接口", baseURL: "", useToolCalls: true)
        form.providers.append(preset)
        selectProvider(preset.id, for: slot)
    }

    func removeProvider(_ id: String) {
        guard let next = form.providers.first(where: { $0.id != id && $0.apiProtocol != .webrtc }) else { return }
        if form.activeProviderID == id { form.activeProviderID = next.id }
        form.providers.removeAll { $0.id == id }
        for i in form.providers.indices where form.providers[i].groundingProviderID == id {
            form.providers[i].groundingProviderID = nil
            form.providers[i].fallbackModel = ""
        }
        if form.directorProviderID == id { form.directorProviderID = nil }
    }

    /// Editing a service must not keep sending credentials to the previous
    /// service's hand-written signaling or socket paths.
    func editAddress(_ input: String, for slot: ModelSlot) {
        let isArkSocket = slot == .speech && form.speechRoute == .webSocket && input.trimmed == ArkSpeech.endpoint
        let address = isArkSocket ? ArkSpeech.planURL : input
        let previous = endpoint(slot)
        let changesService = !previous.isEmpty && (try? Endpoint.normalize(previous)) != (try? Endpoint.normalize(address))
        if slot == .speech {
            var p = form
            if changesService || isArkSocket { p.customSpeechRealtimeURL = "" }
            p.customSpeechEndpoint = address
            if p.speechRoute == .webSocket, (try? Endpoint.normalize(address)) == ArkSpeech.planURL,
               p.customSpeechRealtimeURL.trimmed.isEmpty {
                p.customTranscriptionModel = ""
            }
            form = p
        } else {
            if changesService && slot == .primary && form.customSpeechEndpoint.isEmpty && !linked {
                form.customSpeechRealtimeURL = ""
            }
            updateProvider(slot) { provider in
                if changesService {
                    provider.realtimeURLOverride = nil
                    provider.visionWebSocketURL = nil
                }
                provider.baseURL = address
                Self.refreshInferredCapabilities(of: &provider)
            }
        }
    }

    /// Refresh endpoint/model-inferred capability defaults. When `coordinateSpaceOverridden` is false,
    /// always follow the model's inferred coordinate space; preserve explicit user overrides even across
    /// switches through models whose inferred coordinate space happens to match the override.
    nonisolated static func refreshInferredCapabilities(of preset: inout ProviderPreset, previousModel: String? = nil) {
        _ = previousModel
        preset.capabilities.applyInferredDefaults(baseURL: preset.baseURL, model: preset.model, id: preset.id)
        if preset.isChatGPTSubscription {
            preset.capabilities.supportsToolCalls = true
            preset.capabilities.supportsThinking = true
            preset.capabilities.thinkingParameterStyle = .reasoningEffort
        }
    }

    func updateProvider(_ slot: ModelSlot, _ change: (inout ProviderPreset) -> Void) {
        if slot == .grounding, let index = form.providers.firstIndex(where: { $0.id == form.activeProvider.groundingProviderID }) {
            change(&form.providers[index])
        } else {
            var item = form.activeProvider
            change(&item)
            form.activeProvider = item
        }
    }

    func setDiscoveredAsMainModel(_ item: DiscoveredModel) {
        updateProvider(.primary) { preset in
            let previousModel = preset.model
            preset.model = item.id
            Self.refreshInferredCapabilities(of: &preset, previousModel: previousModel)
        }
    }

    func applyQuickPickModel(_ item: DiscoveredModel, for slot: ModelSlot) {
        switch slot {
        case .primary:
            setDiscoveredAsMainModel(item)
        case .grounding:
            form.activeProvider.fallbackModel = item.id
            if form.activeGroundingProvider != nil {
                updateProvider(.grounding) { preset in
                    let previousModel = preset.model
                    preset.model = item.id
                    Self.refreshInferredCapabilities(of: &preset, previousModel: previousModel)
                }
            } else if form.apiProtocol.isRealtimeProtocol && !form.activeProvider.capabilities.coordinateSpaceOverridden {
                form.activeProvider.capabilities.coordinateSpace = ProviderCapabilities.inferredCoordinateSpace(model: item.id)
            }
        case .speech:
            form.customSpeechModel = item.id
        }
    }

    func reusePrimaryKeyForSpeech(endpoint: String, in state: Session) {
        state.clearSpeechKey(for: endpoint)
        speechKeyInput = ""
        keyRefreshToken += 1
        feedback = Feedback(text: "已清除独立语音密钥，将复用同地址主密钥", isPositive: true)
    }

    func setDiscoveredAsFallbackModel(_ item: DiscoveredModel) {
        form.activeProvider.fallbackModel = item.id
        form.activeProvider.groundingProviderID = nil
        if form.apiProtocol.isRealtimeProtocol && !form.activeProvider.capabilities.coordinateSpaceOverridden {
            form.activeProvider.capabilities.coordinateSpace = ProviderCapabilities.inferredCoordinateSpace(model: item.id)
        }
    }

    func endpoint(_ slot: ModelSlot) -> String {
        switch slot {
        case .primary: return form.activeEndpoint
        case .speech:
            if form.activeProvider.isChatGPTSubscription &&
                form.recognition == .custom &&
                !form.usesArkPlanASR &&
                form.customSpeechEndpoint.trimmed.isEmpty {
                return ""
            }
            return form.speechService
        case .grounding: return form.activeGroundingProvider?.baseURL ?? ""
        }
    }

    private func invalidateCatalog(_ slot: ModelSlot) {
        if catalogSlot == slot { resetCatalog() }
    }

    func resetCatalog() {
        catalogGeneration &+= 1
        fetchTask?.cancel()
        fetchTask = nil
        catalogSlot = nil
        fetchingModels = false
        catalogStatus = ""
        discoveredModels = []
        quickPickModels = []
        modelQuery = ""
        capabilityFilter = .all
    }

    func fetchCatalog(_ slot: ModelSlot) {
        if (slot == .primary && form.activeProvider.isChatGPTSubscription)
            || (slot == .grounding && form.activeGroundingProvider?.isChatGPTSubscription == true) {
            resetCatalog()
            catalogSlot = slot
            fetchingModels = true
            fetchTask = Task { [weak self] in
                await self?.refreshChatGPTModels(for: slot)
            }
            return
        }
        resetCatalog()
        guard slot != .speech || !form.usesArkPlanASR else { return }
        catalogSlot = slot
        let service = endpoint(slot).trimmed
        let isChatGPTVision = form.activeProvider.isChatGPTSubscription
        let allowSharedSpeechFallback = form.allowsSharedSpeechKeyFallback
        if slot == .speech && isChatGPTVision && service.isEmpty {
            catalogStatus = "请先填写语音服务地址（独立于 GPT 订阅）。"
            fetchingModels = false
            return
        }
        let input = (slot == .primary ? apiKeyInput : (slot == .speech ? speechKeyInput : groundingKeyInput)).trimmed
        fetchingModels = true
        fetchTask = Task { [weak self] in
            do {
                var key = input
                if key.isEmpty {
                    if slot == .speech {
                        if !isChatGPTVision,
                           !Vault.hasDedicatedSpeechKey(service),
                           let primary = self?.form.activeEndpoint, !primary.isEmpty,
                           try Endpoint.normalize(primary) == Endpoint.normalize(service),
                           let typed = self?.apiKeyInput.trimmed, !typed.isEmpty {
                            key = typed
                        } else { key = (try? Vault.speechKey(for: service, allowSharedLLMFallback: allowSharedSpeechFallback)) ?? "" }
                    } else { key = (try? Vault.key(for: service)) ?? "" }
                }
                let models = try await ModelCatalogClient.fetch(baseURL: service, key: key)
                guard !Task.isCancelled, let self, self.catalogSlot == slot else { return }
                self.discoveredModels = models
                self.catalogStatus = models.isEmpty ? "服务未返回模型，可手动填写 ID。" : "共 \(models.count) 个模型"
                self.fetchingModels = false
            } catch let error as ModelCatalogClient.CatalogError {
                guard !Task.isCancelled, let self, self.catalogSlot == slot else { return }
                self.catalogStatus = error.localizedDescription.redacted
                if case .authRejected(_, volcesPlan: true) = error {
                    self.quickPickModels = ModelCatalogClient.volcesPlanQuickPickModels
                }
                self.fetchingModels = false
            } catch {
                guard !Task.isCancelled, let self, self.catalogSlot == slot else { return }
                self.catalogStatus = error.localizedDescription.redacted
                self.fetchingModels = false
            }
        }
    }
}
