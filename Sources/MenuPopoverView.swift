import SwiftUI
import AppKit
import AVFoundation
import Speech
import Combine

enum PopoverTab: String, CaseIterable, Identifiable, Sendable {
    case modelConfig
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .modelConfig: return "模型配置"
        case .permissions: return "权限引导"
        }
    }

    init(page: Page) {
        self = (page == .access) ? .permissions : .modelConfig
    }

    var sessionPage: Page {
        switch self {
        case .modelConfig: return .settings
        case .permissions: return .access
        }
    }
}

enum VoiceChannelChoice: String, CaseIterable, Identifiable {
    case macSystem
    case customSpeech

    var id: String { rawValue }

    var title: String {
        switch self {
        case .macSystem: return "本机原生听写（开盒即用）"
        case .customSpeech: return "自定义语音接口（手动导入）"
        }
    }

    var guideText: String {
        switch self {
        case .macSystem:
            return "使用 macOS 设备端原生语音识别，免配置、免 API Key，开盒即用。"
        case .customSpeech:
            return "无任何预设厂商或模型；自行填入接口地址与密钥，支持 HTTP 语音转写、WebRTC 实时流与 WebSocket 实时流。"
        }
    }
}

enum ConfigChannelTab: String, CaseIterable, Identifiable {
    case brain
    case speech

    var id: String { rawValue }
    var title: String {
        switch self {
        case .brain: return "主视觉模型 · 模式与思考"
        case .speech: return "语音通道 · 手动导入"
        }
    }
}

@MainActor
final class ModelConfigViewModel: ObservableObject {
    struct Feedback: Equatable {
        let text: String
        let isPositive: Bool
    }

    @Published var form = Preferences()
    @Published var hasLoadedFromSession = false
    @Published var apiKeyInput = ""
    @Published var groundingKeyInput = ""
    @Published var speechKeyInput = ""
    @Published var feedback: Feedback? = nil
    @Published var keyRefreshToken = 0
    @Published var isAddingCustom = false
    @Published var customName = ""
    @Published var customURL = ""
    @Published var isAddingGroundingCustom = false
    @Published var groundingCustomName = ""
    @Published var groundingCustomURL = ""
    @Published var fetchingModels = false
    @Published var catalogStatus = ""
    @Published var discoveredModels: [DiscoveredModel] = []
    @Published var fetchingGroundingModels = false
    @Published var groundingCatalogStatus = ""
    @Published var discoveredGroundingModels: [DiscoveredModel] = []
    @Published var modelQuery = ""
    @Published var capabilityFilter: ModelCapabilityFilter = .all
    @Published var channelTab: ConfigChannelTab = .brain
    @Published var fetchingSpeechModels = false
    @Published var speechCatalogStatus = ""
    @Published var discoveredSpeechModels: [DiscoveredModel] = []

    private static func migrateLegacySpeechToManualIfNeeded(_ prefs: Preferences) -> Preferences {
        var p = prefs
        // Migrate any legacy non-system recognition into vendor-neutral `.custom` speech fields
        if p.useWebRTCSpeechChannel {
            p.recognition = .custom
            p.customSpeechProtocol = .webrtcRealtime
            if p.customSpeechEndpoint.trimmed.isEmpty {
                p.customSpeechEndpoint = p.bailianSpeechEndpoint.trimmed.isEmpty ? p.activeEndpoint : p.bailianSpeechEndpoint.trimmed
            }
            if p.customSpeechModel.trimmed.isEmpty {
                p.customSpeechModel = p.speechModel.trimmed
            }
            p.useWebRTCSpeechChannel = false
        } else if p.recognition == .qwen || p.recognition == .fun {
            let legacyModel = p.recognition.rawValue
            p.recognition = .custom
            p.customSpeechProtocol = .realtimeWS
            if p.customSpeechEndpoint.trimmed.isEmpty {
                p.customSpeechEndpoint = p.bailianSpeechEndpoint.trimmed.isEmpty ? p.activeEndpoint : p.bailianSpeechEndpoint.trimmed
            }
            if p.customSpeechModel.trimmed.isEmpty {
                p.customSpeechModel = legacyModel
            }
        } else if p.recognition == .ark {
            p.recognition = .custom
            p.customSpeechProtocol = .realtimeWS
            if p.customSpeechEndpoint.trimmed.isEmpty {
                p.customSpeechEndpoint = ArkSpeech.planURL
            }
            if p.customSpeechModel.trimmed.isEmpty {
                p.customSpeechModel = "sauc-bigmodel"
            }
        }
        return p
    }

    func loadIfNeeded(from state: Session) {
        guard !hasLoadedFromSession else { return }
        form = Self.migrateLegacySpeechToManualIfNeeded(state.prefs)
        hasLoadedFromSession = true
        keyRefreshToken += 1
    }

    func syncSavedForm(from state: Session) {
        form = Self.migrateLegacySpeechToManualIfNeeded(state.prefs)
        hasLoadedFromSession = true
        apiKeyInput = ""
        groundingKeyInput = ""
        speechKeyInput = ""
        keyRefreshToken += 1
    }

    var voiceChoice: VoiceChannelChoice {
        get {
            if form.recognition == .system && !form.useWebRTCSpeechChannel && form.apiProtocol != .webrtc {
                return .macSystem
            }
            return .customSpeech
        }
        set {
            switch newValue {
            case .macSystem:
                form.useWebRTCSpeechChannel = false
                if form.apiProtocol == .webrtc {
                    var p = form.activeProvider
                    p.apiProtocol = .chat
                    form.activeProvider = p
                }
                form.recognition = .system
            case .customSpeech:
                form.useWebRTCSpeechChannel = false
                form.recognition = .custom
            }
        }
    }

    func setDiscoveredAsMainModel(_ item: DiscoveredModel) {
        var p = form.activeProvider
        p.model = item.id
        if item.capability == .realtime && !p.apiProtocol.isRealtimeProtocol {
            p.apiProtocol = .webrtc
            p.useToolCalls = true
        }
        p.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
            baseURL: p.baseURL, model: item.id, id: p.id
        )
        form.activeProvider = p
        feedback = Feedback(text: "已设为主模型：\(item.id)", isPositive: true)
    }

    func setDiscoveredAsFallbackModel(_ item: DiscoveredModel) {
        var p = form.activeProvider
        p.fallbackModel = item.id
        if p.apiProtocol.isRealtimeProtocol {
            p.groundingProviderID = nil
        }
        form.activeProvider = p
        let roleTitle = p.apiProtocol.isRealtimeProtocol ? "定位模型" : "兜底纠偏模型"
        feedback = Feedback(text: "已设为\(roleTitle)：\(item.id)", isPositive: true)
    }
}

private enum WorkbenchSection: String, CaseIterable, Identifiable {
    case home
    case models
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "控制台"
        case .models: return "模型与语音"
        case .permissions: return "系统权限"
        }
    }

    var icon: String {
        switch self {
        case .home: return "sparkles"
        case .models: return "slider.horizontal.3"
        case .permissions: return "lock.shield"
        }
    }

    init(page: Page) {
        switch page {
        case .access: self = .permissions
        case .settings: self = .models
        default: self = .home
        }
    }

    var page: Page {
        switch self {
        case .home: return .home
        case .models: return .settings
        case .permissions: return .access
        }
    }
}

struct MenuPopoverView: View {
    @ObservedObject var state: Session
    @StateObject private var modelConfigVM = ModelConfigViewModel()
    @ViewState private var selectedTab: PopoverTab = .modelConfig

    private var activeSection: WorkbenchSection {
        WorkbenchSection(page: state.page)
    }

    private func selectSection(_ section: WorkbenchSection, focusChannel: ConfigChannelTab? = nil) {
        if let focusChannel {
            modelConfigVM.loadIfNeeded(from: state)
            modelConfigVM.channelTab = focusChannel
        }
        switch section {
        case .home:
            state.page = .home
            state.refreshApps()
        case .models:
            selectedTab = .modelConfig
            state.page = .settings
        case .permissions:
            selectedTab = .permissions
            state.page = .access
            state.permissions()
        }
    }

    var body: some View {
        ZStack {
            FrostedGlassBackground(
                material: .popover,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )

            VStack(spacing: 0) {
                // Clean Commercial Menu-Bar Header
                HStack(spacing: 8) {
                    Button {
                        selectSection(.home)
                    } label: {
                        HStack(spacing: 7) {
                            AirCueMark(size: 22)
                            Text("AirCue")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    HStack(spacing: 4) {
                        Circle()
                            .fill((state.listening || state.busy) ? Color.accentBlue : (state.ready && state.voiceReady ? Color.green.opacity(0.85) : Color.orange))
                            .frame(width: 5.5, height: 5.5)
                        Text(state.busy ? "执行中" : (state.listening ? "聆听中" : (state.ready && state.voiceReady ? "就绪" : "待导入")))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle((state.listening || state.busy) ? Color.accentBlue : Color.quiet)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((state.listening || state.busy) ? Color.lightSea : Color.pane.opacity(0.85), in: Capsule())

                    Spacer()

                    if state.busy || state.listening {
                        Button {
                            state.stop()
                        } label: {
                            HStack(spacing: 3.5) {
                                Image(systemName: "stop.fill").font(.system(size: 8.5))
                                Text("停止").font(.system(size: 11, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8.5)
                            .frame(height: 23)
                            .background(Color.red.opacity(0.88), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            state.toggleComposer?()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "command")
                                    .font(.system(size: 10, weight: .medium))
                                Text("指令条")
                                    .font(.system(size: 10.5, weight: .medium))
                            }
                            .foregroundStyle(Color.quiet)
                            .padding(.horizontal, 7.5)
                            .frame(height: 23)
                            .background(Color.tile, in: Capsule())
                            .overlay(Capsule().stroke(Color.rule, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .help("呼出悬浮桌面指令条 (\(state.keys.showLabel))")
                    }
                }
                .padding(.horizontal, 15)
                .padding(.top, 11)
                .padding(.bottom, 8)

                // 3-Segment Frosted Navigation Bar
                HStack(spacing: 4) {
                    ForEach(WorkbenchSection.allCases) { item in
                        let selected = activeSection == item
                        Button {
                            selectSection(item)
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 10.5, weight: .medium))
                                Text(item.title)
                                    .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                            }
                            .foregroundStyle(selected ? Color.accentBlue : Color.quiet)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(selected ? Color.tile : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(selected ? Color.rule : Color.clear, lineWidth: 0.7)
                            )
                            .overlay(alignment: .topTrailing) {
                                if item == .permissions && (!state.ready || !state.voiceReady) {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 5, height: 5)
                                        .padding(3.5)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9.5, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
                .padding(.horizontal, 15)
                .padding(.bottom, 7)

                if !state.flash.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.orange)
                        Text(state.flash)
                            .font(.system(size: 11))
                            .lineLimit(2)
                        Spacer()
                        Button { state.flash = "" } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.quiet)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.orange.opacity(0.24), lineWidth: 0.7))
                    .padding(.horizontal, 15)
                    .padding(.bottom, 5)
                }

                Group {
                    switch activeSection {
                    case .home:
                        ClassicConsoleView(
                            state: state,
                            onOpenBrainConfig: { selectSection(.models, focusChannel: .brain) },
                            onOpenSpeechConfig: { selectSection(.models, focusChannel: .speech) },
                            onOpenPermissions: { selectSection(.permissions) }
                        )
                    case .models:
                        ModelConfigView(state: state, viewModel: modelConfigVM)
                    case .permissions:
                        PermissionGuideView(state: state)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 400, height: 504)
        .foregroundStyle(Color.ink)
        .tint(Color.accentBlue)
        .onAppear {
            modelConfigVM.loadIfNeeded(from: state)
            selectedTab = PopoverTab(page: state.page)
            state.permissions()
        }
        .onChange(of: state.page) { _, nextPage in
            let mapped = PopoverTab(page: nextPage)
            if selectedTab != mapped {
                selectedTab = mapped
            }
        }
    }
}

// MARK: - Vendor-Neutral Commercial Compact Console View

private struct ClassicConsoleView: View {
    @ObservedObject var state: Session
    let onOpenBrainConfig: () -> Void
    let onOpenSpeechConfig: () -> Void
    let onOpenPermissions: () -> Void
    @FocusState private var typing: Bool

    private var headlineText: String {
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if state.listening {
            return "正在聆听"
        }
        return state.prefs.guideMode ? "引导模式 · 只标不点" : "点按说话，边说边做"
    }

    private var subheadlineText: String {
        if state.listening && !state.heard.trimmed.isEmpty {
            return state.heard.trimmed
        }
        if !state.lastThought.trimmed.isEmpty && state.busy {
            return state.lastThought.trimmed
        }
        if !state.bubbleReply.trimmed.isEmpty {
            return state.bubbleReply.trimmed
        }
        if !state.result.trimmed.isEmpty {
            return state.result.trimmed
        }
        return "全桌面视觉定位 · 流式语音打断与自主纠偏"
    }

    private var activeBrainSummary: String {
        if state.prefs.apiProtocol.isRealtimeProtocol {
            let grounding = state.prefs.effectiveGroundingModel
            if !grounding.isEmpty && !DiscoveredModel.isRealtimeVision(grounding) {
                return grounding
            }
        }
        let m = state.prefs.model.trimmed
        return m.isEmpty ? "点击导入主模型" : m
    }

    private var outputModeBadgeText: String {
        state.prefs.effectiveOutputMode == .toolCall ? "工具模式 · Tool" : "JSON 模式 · 纯结构"
    }

    private var thinkingStatusSummary: (label: String, active: Bool) {
        let info = DiscoveredModel.thinkingSupport(
            for: state.prefs.activeProvider,
            groundingPreset: state.prefs.activeGroundingProvider,
            groundingModel: state.prefs.effectiveGroundingModel
        )
        guard info.supported else {
            return ("实时直出 · 免思考", false)
        }
        let targetPreset: ProviderPreset = {
            if state.prefs.apiProtocol.isRealtimeProtocol, let gp = state.prefs.activeGroundingProvider {
                return gp
            }
            return state.prefs.activeProvider
        }()
        return ("思考 · \(targetPreset.thinking.shortTitle)", targetPreset.thinking != .off)
    }

    private var voiceSummary: String {
        if state.prefs.recognition == .system && !state.prefs.usesWebRTCVoiceSession {
            return "本机原生听写"
        }
        if state.prefs.usesWebRTCVoiceSession {
            let mod = state.prefs.effectiveWebRTCModel
            return mod.isEmpty ? "WebRTC · 待填模型" : "WebRTC · \(mod)"
        }
        if state.prefs.recognition == .custom {
            let mod = state.prefs.effectiveCustomSpeechModel
            return mod.isEmpty ? "\(state.prefs.customSpeechProtocol.title) · 待导入" : mod
        }
        return state.prefs.recognition.rawValue
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 6)

            VoiceOrb(state: state, voice: state.voice)

            Text(headlineText)
                .font(.system(size: 17.5, weight: .semibold, design: .rounded))
                .padding(.top, 10)

            Text(subheadlineText)
                .font(.system(size: 12))
                .foregroundStyle((state.listening && !state.heard.trimmed.isEmpty) ? Color.accentBlue : Color.quiet)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(minHeight: 31)
                .padding(.horizontal, 18)
                .padding(.top, 3)

            // Frosted Desktop Command Input Bar
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
                    .padding(.leading, 4)

                TextField(
                    state.busy ? "输入补充或纠偏指令，回车热切换…" : "输入桌面指令或问题，回车执行…",
                    text: $state.instruction
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($typing)
                .onSubmit { submit() }

                if !state.instruction.isEmpty {
                    Button { state.instruction = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.quiet)
                    }
                    .buttonStyle(.plain)
                }

                Button { submit() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 11.5, weight: .semibold))
                        .frame(width: 26, height: 26)
                        .foregroundStyle(state.instruction.trimmed.isEmpty ? Color.quiet : Color.white)
                        .background(state.instruction.trimmed.isEmpty ? Color.pane : Color.accentBlue, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(state.instruction.trimmed.isEmpty)
            }
            .padding(.leading, 7)
            .padding(.trailing, 6)
            .frame(height: 40)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(typing ? Color.accentBlue.opacity(0.60) : Color.rule, lineWidth: 0.85)
            )
            .padding(.horizontal, 15)
            .padding(.top, 8)

            // 2x2 At-a-Glance Capability Matrix
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    consoleSpecCell(
                        icon: "cpu",
                        caption: "主模型 · \(state.prefs.apiProtocol.shortTitle)",
                        value: activeBrainSummary,
                        highlighted: state.configured && !state.prefs.model.trimmed.isEmpty,
                        action: onOpenBrainConfig
                    )
                    consoleSpecCell(
                        icon: state.prefs.effectiveOutputMode == .toolCall ? "wrench.and.screwdriver" : "curlybraces",
                        caption: "动作输出格式",
                        value: outputModeBadgeText,
                        highlighted: state.prefs.effectiveOutputMode == .toolCall,
                        action: onOpenBrainConfig
                    )
                }
                HStack(spacing: 6) {
                    let think = thinkingStatusSummary
                    consoleSpecCell(
                        icon: "brain",
                        caption: "推理思考状态",
                        value: think.label,
                        highlighted: think.active,
                        action: onOpenBrainConfig
                    )
                    consoleSpecCell(
                        icon: "waveform.badge.mic",
                        caption: "语音输入通道",
                        value: voiceSummary,
                        highlighted: state.voiceReady,
                        action: onOpenSpeechConfig
                    )
                }
            }
            .padding(.horizontal, 15)
            .padding(.top, 9)

            // Quick Action Bar
            HStack(spacing: 7) {
                Button {
                    state.toggleGuideMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: state.prefs.guideMode ? "highlighter" : "hand.point.up.left")
                            .font(.system(size: 10.5))
                        Text(state.prefs.guideMode ? "引导标注：开" : "引导标注：关")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(state.prefs.guideMode ? Color.accentBlue : Color.ink)
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                    .background(state.prefs.guideMode ? Color.lightSea : Color.tile, in: Capsule())
                    .overlay(
                        Capsule().stroke(state.prefs.guideMode ? Color.accentBlue.opacity(0.32) : Color.rule, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)

                if !state.annotations.isEmpty {
                    Button {
                        state.clearAnnotations()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "eraser").font(.system(size: 10))
                            Text("清标注").font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 25)
                        .background(Color.tile, in: Capsule())
                        .overlay(Capsule().stroke(Color.rule, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack(spacing: 4) {
                    Text("对讲")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                    KeyHint(title: state.keys.voiceLabel)
                }
            }
            .padding(.horizontal, 15)
            .padding(.top, 8)

            Spacer(minLength: 6)

            Divider()
                .padding(.horizontal, 15)

            // Compact Footer Bar
            HStack(spacing: 6) {
                if !state.configured || state.prefs.model.trimmed.isEmpty || !state.ready || !state.voiceReady {
                    Button {
                        if !state.configured || state.prefs.model.trimmed.isEmpty {
                            onOpenBrainConfig()
                        } else if !state.ready {
                            onOpenPermissions()
                        } else {
                            onOpenSpeechConfig()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: (!state.configured || state.prefs.model.trimmed.isEmpty) ? "key.fill" : "exclamationmark.shield.fill")
                                .font(.system(size: 10.5))
                            Text((!state.configured || state.prefs.model.trimmed.isEmpty) ? "点击手动导入模型接口与密钥" : (!state.ready ? "开启屏幕与辅助权限" : "配置语音通道"))
                                .font(.system(size: 11, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .foregroundStyle(Color.orange)
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.accentBlue)
                            .frame(width: 5.5, height: 5.5)
                        Text("点击上方卡片可切换输出模式、思考等级与语音接口")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.quiet)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Text("退出")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.quiet)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 8.5)
        }
    }

    private func consoleSpecCell(
        icon: String,
        caption: String,
        value: String,
        highlighted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(highlighted ? Color.accentBlue : Color.quiet)
                    .frame(width: 22, height: 22)
                    .background(highlighted ? Color.lightSea : Color.pane.opacity(0.8), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

                VStack(alignment: .leading, spacing: 1) {
                    Text(caption)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                    Text(value)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.ink)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8.5)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9.5, style: .continuous)
                    .stroke(Color.rule, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func submit() {
        let text = state.instruction.trimmed
        guard !text.isEmpty else { return }
        typing = false
        if state.busy || state.pending != nil {
            state.instruction = ""
            state.steerFromLauncher(text)
        } else {
            state.start()
        }
    }
}

// MARK: - Vendor-Neutral Manual-Import Model & Speech Configuration View

struct ModelConfigView: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel

    private var activeEndpointTrimmed: String {
        viewModel.form.activeEndpoint.trimmed
    }

    private var activeHasKey: Bool {
        _ = viewModel.keyRefreshToken
        guard !activeEndpointTrimmed.isEmpty else { return false }
        return Endpoint.isLocal(activeEndpointTrimmed) || Vault.configured(activeEndpointTrimmed)
    }

    private var groundingHasKey: Bool {
        _ = viewModel.keyRefreshToken
        guard let gp = viewModel.form.activeGroundingProvider else { return activeHasKey }
        let url = gp.baseURL.trimmed
        guard !url.isEmpty else { return false }
        return Endpoint.isLocal(url) || Vault.configured(url)
    }

    private var activeSpeechEndpoint: String {
        switch viewModel.voiceChoice {
        case .customSpeech:
            return viewModel.form.effectiveCustomSpeechEndpoint.trimmed
        case .macSystem:
            return ""
        }
    }

    private var speechIsLocalEndpoint: Bool {
        let ep = activeSpeechEndpoint
        return !ep.isEmpty && Endpoint.isLocal(ep)
    }

    private var speechHasDedicatedKey: Bool {
        _ = viewModel.keyRefreshToken
        let ep = activeSpeechEndpoint
        guard !ep.isEmpty else { return false }
        return Vault.hasDedicatedSpeechKey(ep)
    }

    private var speechHasEffectiveKey: Bool {
        _ = viewModel.keyRefreshToken
        let ep = activeSpeechEndpoint
        guard !ep.isEmpty else { return false }
        return Endpoint.isLocal(ep) || Vault.speechConfigured(ep)
    }

    private var filteredBrainModels: [DiscoveredModel] {
        let q = viewModel.modelQuery.trimmed.lowercased()
        return viewModel.discoveredModels.filter { m in
            let matchesCap: Bool = {
                switch viewModel.capabilityFilter {
                case .all: return true
                case .visionCapable, .vision: return m.capability == .vision || m.capability == .realtime
                case .realtime: return m.capability == .realtime
                case .general: return m.capability == .general
                case .textOnly: return m.capability == .textOnly
                }
            }()
            let matchesQuery = q.isEmpty || m.id.lowercased().contains(q)
            return matchesCap && matchesQuery
        }
    }

    private var protocolGuideText: String {
        switch viewModel.form.activeProvider.apiProtocol {
        case .webrtc:
            return "WebRTC 实时主模型需支持实时音视频信令；下方「定位模型」可接入任意同源或跨接口高智力视觉模型。"
        case .realtime:
            return "WebSocket 实时流主模型；下方「定位模型」可接入任意跨接口高智力视觉模型。"
        case .chat:
            return "标准 /chat/completions 多模态接口，支持自选「工具模式 / JSON 模式」与「思考等级」。"
        case .responses:
            return "标准 /responses 多模态接口，支持自选「工具模式 / JSON 模式」与「思考等级」。"
        }
    }

    private var thinkingInfo: DiscoveredModel.ThinkingSupportInfo {
        DiscoveredModel.thinkingSupport(
            for: viewModel.form.activeProvider,
            groundingPreset: viewModel.form.activeGroundingProvider,
            groundingModel: viewModel.form.effectiveGroundingModel
        )
    }

    private var reasoningTargetProvider: ProviderPreset {
        if viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol,
           let gp = viewModel.form.activeGroundingProvider,
           !viewModel.form.effectiveGroundingModel.isEmpty,
           !DiscoveredModel.isRealtimeVision(viewModel.form.effectiveGroundingModel) {
            return gp
        }
        return viewModel.form.activeProvider
    }

    private func mutateReasoningTarget(_ mutate: (inout ProviderPreset) -> Void) {
        if viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol,
           let gp = viewModel.form.activeGroundingProvider,
           !viewModel.form.effectiveGroundingModel.isEmpty,
           !DiscoveredModel.isRealtimeVision(viewModel.form.effectiveGroundingModel) {
            updateGroundingProvider(id: gp.id, mutate: mutate)
        } else {
            var p = viewModel.form.activeProvider
            mutate(&p)
            viewModel.form.activeProvider = p
            viewModel.feedback = nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $viewModel.channelTab) {
                ForEach(ConfigChannelTab.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 15)
            .padding(.bottom, 7)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if viewModel.channelTab == .brain {
                        brainProviderCard
                        brainModelCard
                        outputAndThinkingCard
                        dualBrainCard
                    } else {
                        speechChannelCard
                    }
                }
                .padding(.horizontal, 15)
                .padding(.bottom, 10)
            }

            Divider()

            // Sticky Save Bar
            HStack(spacing: 7) {
                if state.busy || state.listening {
                    Text("请先停止当前任务后再保存")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                } else if let fb = viewModel.feedback {
                    Text(fb.text)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(fb.isPositive ? Color.accentBlue : Color.orange)
                        .lineLimit(1)
                } else if !state.notice.isEmpty {
                    Text(state.notice)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                } else {
                    Text("密钥仅存本机 0600 文件，零钥匙串弹窗")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                }

                Spacer()

                Button("还原") {
                    viewModel.syncSavedForm(from: state)
                    viewModel.feedback = nil
                    state.notice = ""
                }
                .buttonStyle(Soft())
                .disabled(state.busy || state.listening)

                Button("保存设置") {
                    saveAllConfiguration()
                }
                .buttonStyle(Filled(small: true))
                .disabled(state.busy || state.listening)
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            viewModel.loadIfNeeded(from: state)
        }
    }

    // MARK: - 1. Brain Provider Card (Zero Built-In Vendor Presets)

    private var brainProviderCard: some View {
        Card(9, padding: 11.5) {
            HStack {
                Label("模型服务接口（手动导入）", systemImage: "cpu")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                statusBadge(
                    ready: activeHasKey,
                    readyText: (!activeEndpointTrimmed.isEmpty && Endpoint.isLocal(activeEndpointTrimmed)) ? "本地免密钥" : "密钥已就绪",
                    missingText: activeEndpointTrimmed.isEmpty ? "待填地址" : "未保存密钥"
                )
            }

            HStack(spacing: 6) {
                Picker("接口列表", selection: Binding(
                    get: { viewModel.form.activeProviderID },
                    set: { nextID in
                        viewModel.form.activeProviderID = nextID
                        viewModel.apiKeyInput = ""
                        viewModel.discoveredModels = []
                        viewModel.catalogStatus = ""
                        viewModel.feedback = nil
                        state.notice = ""
                    }
                )) {
                    ForEach(viewModel.form.providers) { preset in
                        Text("\(preset.name) · \(preset.apiProtocol.shortTitle)").tag(preset.id)
                    }
                }
                .labelsHidden()

                Button {
                    viewModel.isAddingCustom.toggle()
                } label: {
                    Image(systemName: viewModel.isAddingCustom ? "minus" : "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(Soft())
                .help("新增模型服务配置")

                if viewModel.form.providers.count > 1 {
                    Button {
                        deleteActiveProvider()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 10.5))
                    }
                    .buttonStyle(Soft())
                    .help("删除当前接口配置")
                }
            }

            if viewModel.isAddingCustom {
                VStack(spacing: 6) {
                    TextField("自定义备注名称", text: $viewModel.customName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    HStack(spacing: 6) {
                        TextField("https://your-api.example.com/v1", text: $viewModel.customURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button("添加") { addCustomProvider() }
                            .buttonStyle(Soft(emphasis: true))
                    }
                }
                .padding(8)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            }

            labeledField("备注名称") {
                TextField("自定义接口名称", text: Binding(
                    get: { viewModel.form.activeProvider.name },
                    set: { nextName in
                        var p = viewModel.form.activeProvider
                        p.name = nextName
                        viewModel.form.activeProvider = p
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))
            }

            labeledField("接口地址") {
                TextField("https://your-api.example.com/v1", text: Binding(
                    get: { viewModel.form.activeProvider.baseURL },
                    set: { nextURL in
                        var p = viewModel.form.activeProvider
                        p.baseURL = nextURL
                        p.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
                            baseURL: nextURL, model: p.model, id: p.id
                        )
                        viewModel.form.activeProvider = p
                        viewModel.feedback = nil
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            }

            labeledField("API 密钥") {
                HStack(spacing: 6) {
                    SecureField(
                        (!activeEndpointTrimmed.isEmpty && Vault.configured(activeEndpointTrimmed))
                            ? "已保存在本机，留空不修改"
                            : "粘贴模型服务 API Key",
                        text: $viewModel.apiKeyInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))

                    if !viewModel.apiKeyInput.trimmed.isEmpty {
                        Button("暂存") { saveBrainKeyOnly() }
                            .buttonStyle(Soft(emphasis: true))
                    } else if !activeEndpointTrimmed.isEmpty && Vault.configured(activeEndpointTrimmed) && !Endpoint.isLocal(activeEndpointTrimmed) {
                        Button("清除") {
                            state.clearKey(for: activeEndpointTrimmed)
                            viewModel.apiKeyInput = ""
                            viewModel.keyRefreshToken += 1
                            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除当前接口密钥", isPositive: true)
                        }
                        .buttonStyle(Soft())
                    }
                }
            }

            labeledField("传输协议") {
                Picker("协议", selection: Binding(
                    get: { viewModel.form.activeProvider.apiProtocol },
                    set: { proto in
                        var p = viewModel.form.activeProvider
                        p.apiProtocol = proto
                        if proto.isRealtimeProtocol { p.useToolCalls = true }
                        viewModel.form.activeProvider = p
                    }
                )) {
                    ForEach(APIProtocol.allCases) { proto in
                        Text(proto.shortTitle).tag(proto)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }

            Text(protocolGuideText)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 2. Brain Model & Discovery Card

    private var brainModelCard: some View {
        Card(9, padding: 11.5) {
            HStack {
                Label("模型手动导入与拉取", systemImage: "sparkles.rectangle.stack")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    fetchBrainCatalog()
                } label: {
                    HStack(spacing: 4) {
                        if viewModel.fetchingModels {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(viewModel.fetchingModels ? "获取中…" : "获取模型")
                    }
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingModels)
            }

            labeledField(viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol ? "实时主模型" : "主模型") {
                TextField(
                    "手动输入模型 ID 或点击上方「获取模型」导入",
                    text: Binding(
                        get: { viewModel.form.activeProvider.model },
                        set: { nextModel in
                            var p = viewModel.form.activeProvider
                            p.model = nextModel
                            p.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
                                baseURL: p.baseURL, model: nextModel, id: p.id
                            )
                            viewModel.form.activeProvider = p
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
            }

            if viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol {
                crossProviderGroundingSection
            } else {
                labeledField("纠偏模型") {
                    TextField("选填：备选高阶视觉模型 ID（遇阻自动升级）", text: Binding(
                        get: { viewModel.form.activeProvider.fallbackModel },
                        set: { nextFallback in
                            var p = viewModel.form.activeProvider
                            p.fallbackModel = nextFallback
                            viewModel.form.activeProvider = p
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                }
            }

            if !viewModel.catalogStatus.isEmpty {
                Text(viewModel.catalogStatus)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
            }

            if !viewModel.discoveredModels.isEmpty {
                HStack(spacing: 6) {
                    TextField("筛选模型…", text: $viewModel.modelQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))

                    Picker("", selection: $viewModel.capabilityFilter) {
                        Text("全部").tag(ModelCapabilityFilter.all)
                        Text("视觉").tag(ModelCapabilityFilter.vision)
                        Text("实时").tag(ModelCapabilityFilter.realtime)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 124)
                    .labelsHidden()
                }

                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredBrainModels) { item in
                            let isRealtimeProto = viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol
                            let isCurrentMain = viewModel.form.activeProvider.model == item.id
                            let isCurrentFallback = !viewModel.form.activeProvider.fallbackModel.trimmed.isEmpty &&
                                viewModel.form.activeProvider.fallbackModel == item.id &&
                                (!isRealtimeProto || viewModel.form.activeProvider.groundingProviderID == nil)
                            let canImport = item.capability.supportsVision
                            let fallbackLabel = isRealtimeProto ? "设为定位" : "设为兜底"
                            let fallbackActiveLabel = isRealtimeProto ? "定位 ✓" : "兜底 ✓"

                            HStack(spacing: 6) {
                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(item.id)
                                        .font(.system(size: 11, weight: (isCurrentMain || isCurrentFallback) ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(Color.ink)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(item.importBadgeText)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(canImport ? Color.accentBlue : Color.quiet)
                                }
                                Spacer(minLength: 4)

                                Button {
                                    viewModel.setDiscoveredAsMainModel(item)
                                } label: {
                                    Text(isCurrentMain ? "主模型 ✓" : "设为主模")
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(isCurrentMain ? .white : (canImport ? Color.accentBlue : Color.ink))
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 3)
                                        .background(isCurrentMain ? Color.accentBlue : (canImport ? Color.lightSea : Color.pane), in: Capsule())
                                }
                                .buttonStyle(.plain)
                                .help("将 \(item.id) 设为主模型")

                                Button {
                                    viewModel.setDiscoveredAsFallbackModel(item)
                                } label: {
                                    Text(isCurrentFallback ? fallbackActiveLabel : fallbackLabel)
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(isCurrentFallback ? .white : Color.ink)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 3)
                                        .background(isCurrentFallback ? Color.accentBlue.opacity(0.85) : Color.tile, in: Capsule())
                                        .overlay(Capsule().stroke(Color.rule, lineWidth: 0.7))
                                }
                                .buttonStyle(.plain)
                                .help("将 \(item.id) \(fallbackLabel)模型")
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background((isCurrentMain || isCurrentFallback) ? Color.lightSea.opacity(0.55) : Color.pane.opacity(0.55),
                                        in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 142)
            }
        }
    }

    // MARK: - 3. Explicit Output Format (Tool vs JSON) & Thinking Level Card

    private var outputAndThinkingCard: some View {
        let isPureRealtime = viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol &&
            (viewModel.form.effectiveGroundingModel.isEmpty || DiscoveredModel.isRealtimeVision(viewModel.form.effectiveGroundingModel))
        let targetPreset = reasoningTargetProvider
        let currentOutputMode: ActionOutputMode = isPureRealtime
            ? .toolCall
            : ((targetPreset.useToolCalls && targetPreset.capabilities.supportsToolCalls) ? .toolCall : .jsonObject)
        let think = thinkingInfo

        return Card(9, padding: 11.5) {
            HStack {
                Label("输出模式与思考等级", systemImage: "brain")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(currentOutputMode == .toolCall ? "当前：工具模式" : "当前：JSON 模式")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.accentBlue)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(Color.lightSea, in: Capsule())
            }

            labeledField("输出格式") {
                Picker("输出格式", selection: Binding(
                    get: { currentOutputMode },
                    set: { nextMode in
                        mutateReasoningTarget { preset in
                            preset.useToolCalls = (nextMode == .toolCall)
                            if nextMode == .toolCall {
                                preset.capabilities.supportsToolCalls = true
                            }
                        }
                    }
                )) {
                    Text("工具模式 (Tool Call)").tag(ActionOutputMode.toolCall)
                    Text("JSON 模式 (纯对象)").tag(ActionOutputMode.jsonObject)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isPureRealtime)
            }

            Text(
                isPureRealtime
                    ? "实时流协议固定通过内置 operate 工具输出动作；切换至 Chat / Responses 或配置非实时定位模型后可自选 JSON 模式。"
                    : (currentOutputMode == .toolCall
                        ? "工具模式：通过结构化 Function Calling (operate) 输出动作，支持对话气泡短句，定位更稳（推荐）。"
                        : "JSON 模式：通过 response_format: json_object 直接输出纯 JSON 动作对象，兼容不支持 Tool 的接口。")
            )
            .font(.system(size: 10.5))
            .foregroundStyle(Color.quiet)
            .fixedSize(horizontal: false, vertical: true)

            Divider().padding(.vertical, 1)

            HStack {
                Text("思考等级")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.ink)
                Spacer()
                statusBadge(
                    ready: think.supported,
                    readyText: think.parameterBadge,
                    missingText: think.parameterBadge
                )
            }

            Picker("思考等级", selection: Binding(
                get: {
                    let mode = targetPreset.thinking
                    return mode == .on ? .medium : mode
                },
                set: { nextThinking in
                    mutateReasoningTarget { preset in
                        preset.thinking = nextThinking
                    }
                }
            )) {
                ForEach(ThinkingMode.standardChoices) { level in
                    Text(level.shortTitle).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!think.supported)

            if !isPureRealtime {
                labeledField("参数字段") {
                    Picker("参数字段", selection: Binding(
                        get: { targetPreset.capabilities.thinkingParameterStyle },
                        set: { nextStyle in
                            mutateReasoningTarget { preset in
                                preset.capabilities.thinkingParameterStyle = nextStyle
                                preset.capabilities.supportsThinking = (nextStyle != .none)
                            }
                        }
                    )) {
                        ForEach(ProviderCapabilities.ThinkingStyle.allCases) { style in
                            Text(style.shortLabel).tag(style)
                        }
                    }
                    .labelsHidden()
                }
            }

            Text(think.guidance)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - 4. Universal System 2 + System 1 Dual-Brain Card

    private var dualBrainCard: some View {
        let resolvedDirector = viewModel.form.directorPreferences()
        return Card(9, padding: 11.5) {
            HStack {
                Label("快慢双脑分工（通用决策大脑）", systemImage: "brain.head.profile")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Toggle("", isOn: $viewModel.form.dualBrainEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }

            Text("简单指令走实时快脑零延迟直通；遇到跨步决策、创作编排与复杂归纳任务时，自动唤醒高思考「决策大脑」拆解阶段剧本并审片验收，由全双工快脑看实时画面高频执行。")
                .font(.system(size: 10.5))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.form.dualBrainEnabled {
                Divider().padding(.vertical, 1)

                labeledField("大脑来源") {
                    Picker("大脑来源", selection: Binding(
                        get: { viewModel.form.directorProviderID ?? "" },
                        set: { nextID in
                            viewModel.form.directorProviderID = nextID.isEmpty ? nil : nextID
                            viewModel.feedback = nil
                        }
                    )) {
                        Text("自动复用高阶定位/兜底接口").tag("")
                        ForEach(viewModel.form.providers) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                    .labelsHidden()
                }

                labeledField("决策模型") {
                    TextField(
                        resolvedDirector.map { "留空自动复用：\($0.model)" } ?? "填写高智力非实时推理模型 ID",
                        text: $viewModel.form.directorModel
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                }

                labeledField("决策思考") {
                    Picker("决策思考", selection: $viewModel.form.directorThinking) {
                        ForEach(ThinkingMode.standardChoices) { level in
                            Text(level.shortTitle).tag(level)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                HStack {
                    Text("当前生效大脑")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                    Spacer()
                    statusBadge(
                        ready: resolvedDirector != nil,
                        readyText: resolvedDirector.map { "\($0.model) · \($0.effectiveThinking.shortTitle)思考" } ?? "已就绪",
                        missingText: "需配置非实时视觉/推理模型"
                    )
                }
            }
        }
    }

    // MARK: - Cross-Provider Grounding Section (Vendor-Neutral)

    @ViewBuilder
    private var crossProviderGroundingSection: some View {
        let otherProviders = viewModel.form.providers.filter { $0.id != viewModel.form.activeProviderID }
        VStack(alignment: .leading, spacing: 7) {
            Divider().padding(.vertical, 2)

            HStack {
                Label("视觉定位模型（支持跨接口）", systemImage: "viewfinder")
                    .font(.system(size: 11.5, weight: .semibold))
                Spacer()
                if let gp = viewModel.form.activeGroundingProvider {
                    let gpURL = gp.baseURL.trimmed
                    statusBadge(
                        ready: groundingHasKey,
                        readyText: (!gpURL.isEmpty && Endpoint.isLocal(gpURL)) ? "本地免密钥" : "定位密钥就绪",
                        missingText: "需定位密钥"
                    )
                }
            }

            labeledField("定位来源") {
                HStack(spacing: 6) {
                    Picker("定位来源", selection: Binding(
                        get: { viewModel.form.activeProvider.groundingProviderID ?? "" },
                        set: { nextID in
                            var p = viewModel.form.activeProvider
                            p.groundingProviderID = nextID.isEmpty ? nil : nextID
                            if !nextID.isEmpty,
                               let target = viewModel.form.providers.first(where: { $0.id == nextID }),
                               !target.model.trimmed.isEmpty,
                               !DiscoveredModel.isRealtimeVision(target.model) {
                                p.fallbackModel = target.model.trimmed
                            }
                            viewModel.form.activeProvider = p
                            viewModel.groundingKeyInput = ""
                            viewModel.discoveredGroundingModels = []
                            viewModel.groundingCatalogStatus = ""
                            viewModel.feedback = nil
                        }
                    )) {
                        Text("复用当前主接口（共用密钥）").tag("")
                        ForEach(otherProviders) { preset in
                            Text(preset.name).tag(preset.id)
                        }
                    }
                    .labelsHidden()

                    Button {
                        viewModel.isAddingGroundingCustom.toggle()
                    } label: {
                        Image(systemName: viewModel.isAddingGroundingCustom ? "minus" : "plus")
                            .font(.system(size: 10.5, weight: .semibold))
                    }
                    .buttonStyle(Soft())
                    .help("新增独立定位接口")
                }
            }

            if viewModel.isAddingGroundingCustom {
                VStack(spacing: 6) {
                    TextField("定位接口备注名", text: $viewModel.groundingCustomName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                    HStack(spacing: 6) {
                        TextField("https://your-vision-api.example.com/v1", text: $viewModel.groundingCustomURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10.5, design: .monospaced))
                        Button("添加") { addGroundingCustomProvider() }
                            .buttonStyle(Soft(emphasis: true))
                    }
                }
                .padding(8)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let gp = viewModel.form.activeGroundingProvider {
                labeledField("定位地址") {
                    TextField("https://your-vision-api.example.com/v1", text: Binding(
                        get: { gp.baseURL },
                        set: { nextURL in
                            updateGroundingProvider(id: gp.id) {
                                $0.baseURL = nextURL
                                $0.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
                                    baseURL: nextURL, model: $0.model, id: $0.id
                                )
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
                }

                labeledField("定位协议") {
                    Picker("定位协议", selection: Binding(
                        get: { gp.apiProtocol.isRealtimeProtocol ? APIProtocol.chat : gp.apiProtocol },
                        set: { nextProto in
                            updateGroundingProvider(id: gp.id) {
                                $0.apiProtocol = nextProto
                            }
                        }
                    )) {
                        Text("Chat").tag(APIProtocol.chat)
                        Text("Responses").tag(APIProtocol.responses)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                labeledField("定位密钥") {
                    HStack(spacing: 6) {
                        SecureField(
                            (!gp.baseURL.trimmed.isEmpty && Vault.configured(gp.baseURL)) ? "已保存独立密钥，留空不修改" : "粘贴该定位接口 API Key",
                            text: $viewModel.groundingKeyInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 10.5))

                        if !viewModel.groundingKeyInput.trimmed.isEmpty {
                            Button("暂存") { saveGroundingKeyOnly(for: gp.baseURL) }
                                .buttonStyle(Soft(emphasis: true))
                        } else if !gp.baseURL.trimmed.isEmpty && Vault.configured(gp.baseURL) && !Endpoint.isLocal(gp.baseURL) {
                            Button("清除") {
                                state.clearKey(for: gp.baseURL)
                                viewModel.groundingKeyInput = ""
                                viewModel.keyRefreshToken += 1
                                viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除定位接口密钥", isPositive: true)
                            }
                            .buttonStyle(Soft())
                        }
                    }
                }
            }

            labeledField("定位模型") {
                HStack(spacing: 6) {
                    TextField("手动输入定位模型 ID（留空则单跑实时模型）", text: Binding(
                        get: { viewModel.form.activeProvider.fallbackModel },
                        set: { nextFallback in
                            var p = viewModel.form.activeProvider
                            p.fallbackModel = nextFallback
                            viewModel.form.activeProvider = p
                            if let gid = p.groundingProviderID {
                                updateGroundingProvider(id: gid) {
                                    $0.model = nextFallback
                                    $0.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
                                        baseURL: $0.baseURL, model: nextFallback, id: $0.id
                                    )
                                }
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))

                    if viewModel.form.activeGroundingProvider != nil {
                        Button {
                            fetchGroundingCatalog()
                        } label: {
                            Text(viewModel.fetchingGroundingModels ? "…" : "获取")
                        }
                        .buttonStyle(Soft(emphasis: true))
                        .disabled(viewModel.fetchingGroundingModels)
                    }
                }
            }

            if !viewModel.groundingCatalogStatus.isEmpty {
                Text(viewModel.groundingCatalogStatus)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.quiet)
            }

            if !viewModel.discoveredGroundingModels.isEmpty, viewModel.form.activeGroundingProvider != nil {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(viewModel.discoveredGroundingModels) { item in
                            let isSelected = viewModel.form.activeProvider.fallbackModel == item.id
                            let canImport = item.capability.supportsVision || item.capability == .general
                            Button {
                                var p = viewModel.form.activeProvider
                                p.fallbackModel = item.id
                                viewModel.form.activeProvider = p
                                if let gid = p.groundingProviderID {
                                    updateGroundingProvider(id: gid) { $0.model = item.id }
                                }
                                viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入定位模型 \(item.id)", isPositive: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(item.id)
                                        .font(.system(size: 10.5, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(Color.ink)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(isSelected ? "定位使用中" : (canImport ? "✓ 设为定位" : "导入"))
                                        .font(.system(size: 9.5, weight: .semibold))
                                        .foregroundStyle(isSelected || canImport ? Color.accentBlue : Color.quiet)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4.5)
                                .background(isSelected ? Color.lightSea.opacity(0.65) : Color.pane.opacity(0.55),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
    }

    // MARK: - 4. Vendor-Neutral Speech Channel Card (Native Out-of-the-Box + Manual Import ONLY)

    private var speechChannelCard: some View {
        VStack(spacing: 10) {
            Card(9, padding: 11.5) {
                HStack {
                    Label("语音输入通道", systemImage: "waveform.badge.mic")
                        .font(.system(size: 12.5, weight: .semibold))
                    Spacer()
                    if viewModel.voiceChoice == .macSystem {
                        statusBadge(ready: true, readyText: "免密钥开盒即用", missingText: "")
                    } else if speechIsLocalEndpoint {
                        statusBadge(ready: true, readyText: "本地免密钥", missingText: "")
                    } else {
                        statusBadge(
                            ready: speechHasEffectiveKey && !viewModel.form.customSpeechModel.trimmed.isEmpty,
                            readyText: speechHasDedicatedKey ? "独立密钥就绪" : "复用同域密钥",
                            missingText: activeSpeechEndpoint.isEmpty ? "待填语音接口" : (speechHasEffectiveKey ? "待填语音模型" : "需填语音密钥")
                        )
                    }
                }

                // Pure 2-Way Commercial/Open-Source Switcher: Native Dictation vs Manual Import
                Picker("语音来源", selection: Binding(
                    get: { viewModel.voiceChoice },
                    set: { next in
                        viewModel.voiceChoice = next
                        viewModel.speechKeyInput = ""
                        viewModel.discoveredSpeechModels = []
                        viewModel.speechCatalogStatus = ""
                        viewModel.feedback = nil
                    }
                )) {
                    ForEach(VoiceChannelChoice.allCases) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(viewModel.voiceChoice.guideText)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)

                if viewModel.voiceChoice == .customSpeech {
                    customSpeechFieldsSection
                }
            }

            Card(7, padding: 11) {
                Toggle(isOn: $viewModel.form.speakWhileExecuting) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("执行时同步显示顶部对话气泡")
                            .font(.system(size: 12, weight: .medium))
                        Text("以极简胶囊气泡展示实时口头交流与思考进展，全程静音不合成机械电子音。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.quiet)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private var customSpeechFieldsSection: some View {
        Divider().padding(.vertical, 1)

        labeledField("语音协议") {
            Picker("语音协议", selection: Binding(
                get: { viewModel.form.customSpeechProtocol },
                set: { nextProto in
                    viewModel.form.customSpeechProtocol = nextProto
                    viewModel.feedback = nil
                }
            )) {
                ForEach(CustomSpeechProtocol.allCases) { proto in
                    Text(proto.title).tag(proto)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .labelsHidden()
        }

        Text(viewModel.form.customSpeechProtocol.detailGuide)
            .font(.system(size: 10))
            .foregroundStyle(Color.quiet)
            .fixedSize(horizontal: false, vertical: true)

        labeledField("接口地址") {
            TextField("https://your-speech-api.example.com/v1", text: $viewModel.form.customSpeechEndpoint)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11, design: .monospaced))
        }

        if viewModel.form.customSpeechProtocol != .openaiAudio {
            labeledField("信令直连") {
                TextField("选填：自定义 wss:// 或 https:// 实时路径（留空自动推导）", text: $viewModel.form.customSpeechRealtimeURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 10.5, design: .monospaced))
            }
        }

        speechKeyRow

        labeledField("语音模型") {
            HStack(spacing: 6) {
                TextField(viewModel.form.customSpeechProtocol.defaultModelPlaceholder, text: $viewModel.form.customSpeechModel)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                Button(viewModel.fetchingSpeechModels ? "…" : "获取") {
                    fetchSpeechCatalog()
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingSpeechModels || activeSpeechEndpoint.isEmpty)
            }
        }

        if !viewModel.speechCatalogStatus.isEmpty {
            Text(viewModel.speechCatalogStatus)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.quiet)
        }

        let candidates: [DiscoveredModel] = {
            let preferRealtime = viewModel.form.customSpeechProtocol != .openaiAudio
            let matched = viewModel.discoveredSpeechModels.filter { item in
                preferRealtime ? (item.capability == .realtime || item.isSpeechModel) : item.isSpeechModel
            }
            return matched.isEmpty ? Array(viewModel.discoveredSpeechModels.prefix(30)) : matched
        }()

        if !candidates.isEmpty {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(candidates) { item in
                        let selected = viewModel.form.customSpeechModel == item.id
                        let recommended = item.isSpeechModel
                        Button {
                            viewModel.form.customSpeechModel = item.id
                            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入语音模型 \(item.id)", isPositive: true)
                        } label: {
                            HStack {
                                Text(item.id)
                                    .font(.system(size: 10.5, weight: selected ? .semibold : .regular, design: .monospaced))
                                    .lineLimit(1)
                                Spacer()
                                Text(selected ? "当前使用" : (recommended ? "✓ 导入语音模型" : "导入"))
                                    .font(.system(size: 9.5, weight: .semibold))
                                    .foregroundStyle((selected || recommended) ? Color.accentBlue : Color.quiet)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4.5)
                            .background(selected ? Color.lightSea : Color.pane.opacity(0.6),
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 108)
        }
    }

    private var speechKeyRow: some View {
        labeledField("语音密钥") {
            HStack(spacing: 6) {
                SecureField(
                    speechHasDedicatedKey
                        ? "已存独立语音密钥，留空不修改"
                        : (speechIsLocalEndpoint ? "本地服务免填密钥" : (speechHasEffectiveKey ? "留空则复用同域名主密钥" : "粘贴语音服务 API Key")),
                    text: $viewModel.speechKeyInput
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11))

                if !viewModel.speechKeyInput.trimmed.isEmpty {
                    Button("暂存") { saveSpeechKeyOnly() }
                        .buttonStyle(Soft(emphasis: true))
                } else if speechHasDedicatedKey {
                    Button("清除") {
                        Vault.clearSpeechKey(for: activeSpeechEndpoint)
                        viewModel.speechKeyInput = ""
                        viewModel.keyRefreshToken += 1
                        viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除独立语音密钥", isPositive: true)
                    }
                    .buttonStyle(Soft())
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.quiet)
                .frame(width: 56, alignment: .leading)
            content()
        }
    }

    private func statusBadge(ready: Bool, readyText: String, missingText: String) -> some View {
        Text(ready ? readyText : missingText)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(ready ? Color.accentBlue : Color.orange)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 2)
            .background((ready ? Color.accentBlue : Color.orange).opacity(0.12), in: Capsule())
    }

    private func updateGroundingProvider(id: String, mutate: (inout ProviderPreset) -> Void) {
        guard let idx = viewModel.form.providers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&viewModel.form.providers[idx])
        viewModel.feedback = nil
    }

    private func addGroundingCustomProvider() {
        let trimmedURL = viewModel.groundingCustomURL.trimmed
        let normalized = trimmedURL.isEmpty ? "" : ((try? Endpoint.normalize(trimmedURL)) ?? trimmedURL)
        let name = viewModel.groundingCustomName.trimmed.isEmpty
            ? (URLComponents(string: normalized)?.host ?? "自定义定位接口")
            : viewModel.groundingCustomName.trimmed
        let custom = ProviderPreset(
            id: "custom-" + UUID().uuidString.prefix(8).lowercased(),
            name: name,
            baseURL: normalized,
            apiProtocol: .chat,
            model: "",
            fallbackModel: "",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        viewModel.form.providers.append(custom)
        var active = viewModel.form.activeProvider
        active.groundingProviderID = custom.id
        viewModel.form.activeProvider = active
        viewModel.groundingKeyInput = ""
        viewModel.groundingCustomName = ""
        viewModel.groundingCustomURL = ""
        viewModel.discoveredGroundingModels = []
        viewModel.groundingCatalogStatus = ""
        viewModel.isAddingGroundingCustom = false
        viewModel.keyRefreshToken += 1
    }

    private func saveGroundingKeyOnly(for endpoint: String) {
        let trimmed = viewModel.groundingKeyInput.trimmed
        guard !trimmed.isEmpty else { return }
        state.notice = ""
        do {
            let normalized = try Endpoint.normalize(endpoint)
            try Vault.put(trimmed, for: normalized)
            viewModel.groundingKeyInput = ""
            viewModel.keyRefreshToken += 1
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "定位密钥已安全保存 (0600)", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func saveSpeechKeyOnly() {
        let trimmed = viewModel.speechKeyInput.trimmed
        guard !trimmed.isEmpty else { return }
        state.notice = ""
        do {
            let target = try Endpoint.normalize(activeSpeechEndpoint)
            try Vault.putSpeechKey(trimmed, for: target)
            viewModel.speechKeyInput = ""
            viewModel.keyRefreshToken += 1
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "独立语音密钥已保存 (0600)", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func fetchGroundingCatalog() {
        guard !viewModel.fetchingGroundingModels, let gp = viewModel.form.activeGroundingProvider else { return }
        viewModel.fetchingGroundingModels = true
        let endpoint = gp.baseURL
        viewModel.groundingCatalogStatus = "正在获取定位接口模型列表…"
        let typedKey = viewModel.groundingKeyInput.trimmed
        Task {
            defer { viewModel.fetchingGroundingModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.key(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredGroundingModels = list
                let importable = list.filter { $0.capability.supportsVision }.count
                viewModel.groundingCatalogStatus = "共获取 \(list.count) 个模型（\(importable) 个多模态视觉模型）"
            } catch {
                viewModel.groundingCatalogStatus = error.localizedDescription.redacted
            }
        }
    }

    private func addCustomProvider() {
        let trimmedURL = viewModel.customURL.trimmed
        let normalized = trimmedURL.isEmpty ? "" : ((try? Endpoint.normalize(trimmedURL)) ?? trimmedURL)
        let name = viewModel.customName.trimmed.isEmpty
            ? (URLComponents(string: normalized)?.host ?? "自定义模型接口")
            : viewModel.customName.trimmed
        let custom = ProviderPreset(
            id: "custom-" + UUID().uuidString.prefix(8).lowercased(),
            name: name,
            baseURL: normalized,
            apiProtocol: .chat,
            model: "",
            fallbackModel: "",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        viewModel.form.providers.append(custom)
        viewModel.form.activeProviderID = custom.id
        viewModel.customName = ""
        viewModel.customURL = ""
        viewModel.apiKeyInput = ""
        viewModel.feedback = nil
        state.notice = ""
        viewModel.discoveredModels = []
        viewModel.catalogStatus = ""
        viewModel.isAddingCustom = false
        viewModel.keyRefreshToken += 1
    }

    private func deleteActiveProvider() {
        let currentID = viewModel.form.activeProviderID
        guard viewModel.form.providers.count > 1 else { return }
        viewModel.form.providers.removeAll { $0.id == currentID }
        viewModel.form.activeProviderID = viewModel.form.providers[0].id
        viewModel.apiKeyInput = ""
        viewModel.feedback = nil
        state.notice = ""
        viewModel.discoveredModels = []
        viewModel.catalogStatus = ""
        viewModel.keyRefreshToken += 1
    }

    private func saveBrainKeyOnly() {
        let trimmed = viewModel.apiKeyInput.trimmed
        guard !trimmed.isEmpty else { return }
        state.notice = ""
        do {
            let normalized = try Endpoint.normalize(viewModel.form.activeEndpoint)
            try Vault.put(trimmed, for: normalized)
            viewModel.apiKeyInput = ""
            viewModel.keyRefreshToken += 1
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "主密钥已安全保存 (0600)", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func saveAllConfiguration() {
        state.notice = ""
        do {
            try state.save(
                viewModel.form,
                key: viewModel.apiKeyInput,
                speechKey: viewModel.speechKeyInput,
                arkKey: "",
                groundingKey: viewModel.groundingKeyInput
            )
            viewModel.syncSavedForm(from: state)
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "配置已生效并保存", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func fetchBrainCatalog() {
        guard !viewModel.fetchingModels else { return }
        let endpoint = viewModel.form.activeEndpoint.trimmed
        guard !endpoint.isEmpty else {
            viewModel.catalogStatus = "请先填写接口地址后再点击获取模型。"
            return
        }
        viewModel.fetchingModels = true
        viewModel.catalogStatus = "正在获取模型列表…"
        let typedKey = viewModel.apiKeyInput.trimmed
        Task {
            defer { viewModel.fetchingModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.key(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredModels = list
                let importable = list.filter { $0.capability.supportsVision }.count
                viewModel.catalogStatus = "共获取 \(list.count) 个模型（\(importable) 个多模态视觉模型）"
            } catch {
                viewModel.catalogStatus = error.localizedDescription.redacted
            }
        }
    }

    private func fetchSpeechCatalog() {
        guard !viewModel.fetchingSpeechModels else { return }
        let endpoint = activeSpeechEndpoint
        guard !endpoint.isEmpty else {
            viewModel.speechCatalogStatus = "请先填写语音接口地址后再点击获取。"
            return
        }
        viewModel.fetchingSpeechModels = true
        viewModel.speechCatalogStatus = "正在从语音接口获取可用模型…"
        let typedKey = viewModel.speechKeyInput.trimmed
        Task {
            defer { viewModel.fetchingSpeechModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.speechKey(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredSpeechModels = list
                let speechCount = list.filter(\.isSpeechModel).count
                viewModel.speechCatalogStatus = "共获取 \(list.count) 个模型（其中 \(speechCount) 个语音/实时模型）"
            } catch {
                viewModel.speechCatalogStatus = error.localizedDescription.redacted
            }
        }
    }
}

// MARK: - Apple-Native Permission Guide View

struct PermissionGuideView: View {
    @ObservedObject var state: Session

    private var requiresSystemSpeechPermission: Bool {
        !state.prefs.usesWebRTCVoiceSession && state.prefs.recognition == .system
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Card(10, padding: 12) {
                    permissionRow(
                        symbol: "hand.tap",
                        title: "辅助功能",
                        subtitle: "读取控件层级并执行精准点击与键盘输入。",
                        key: "Accessibility",
                        granted: state.access
                    )
                    Divider()
                    permissionRow(
                        symbol: "macwindow",
                        title: "屏幕录制",
                        subtitle: "截取桌面画面用于视觉定位，传输时自动隐去自身胶囊。",
                        key: "ScreenCapture",
                        granted: state.screen
                    )
                    Divider()
                    permissionRow(
                        symbol: "mic",
                        title: "麦克风",
                        subtitle: "支持持续聆听、边说边做与快捷键对讲。",
                        key: "Microphone",
                        granted: state.mic
                    )
                    Divider()
                    permissionRow(
                        symbol: "waveform",
                        title: "系统语音识别",
                        subtitle: requiresSystemSpeechPermission
                            ? "用于本机免密钥设备端原生听写（开盒即用）。"
                            : "当前使用手动导入的语音接口，此项可选。",
                        key: "SpeechRecognition",
                        granted: state.speech,
                        optionalWhenDisabled: !requiresSystemSpeechPermission
                    )
                }

                Card(7, padding: 11.5) {
                    HStack {
                        Label("全局快捷键", systemImage: "keyboard")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Button("重新检查") { state.permissions() }
                            .buttonStyle(Soft())
                    }
                    shortcutRow("开始 / 结束语音聆听", key: state.keys.voiceLabel)
                    shortcutRow("呼出悬浮文字指令条", key: state.keys.showLabel)
                    shortcutRow("紧急停止当前操作", key: "Esc")
                }
            }
            .padding(.horizontal, 15)
            .padding(.bottom, 12)
        }
        .onAppear { state.permissions() }
    }

    private func permissionRow(
        symbol: String,
        title: String,
        subtitle: String,
        key: String,
        granted: Bool,
        optionalWhenDisabled: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.accentBlue)
                .frame(width: 28, height: 28)
                .background(Color.lightSea, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if granted {
                Label("已开启", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
            } else if optionalWhenDisabled {
                Text("可选")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.pane, in: Capsule())
            } else {
                Button("去授权") { state.request(key) }
                    .buttonStyle(Soft(emphasis: true))
            }
        }
    }

    private func shortcutRow(_ label: String, key: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(Color.quiet)
            Spacer()
            KeyHint(title: key)
        }
    }
}
