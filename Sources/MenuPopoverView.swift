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
    case webrtcRealtime
    case bailianASR
    case doubaoASR
    case macSystem

    var id: String { rawValue }

    var title: String {
        switch self {
        case .webrtcRealtime: return "WebRTC 实时"
        case .bailianASR: return "百炼流式"
        case .doubaoASR: return "豆包 2.0"
        case .macSystem: return "本机听写"
        }
    }

    var guideText: String {
        switch self {
        case .webrtcRealtime:
            return "全双工边说边做（需支持 WebRTC Realtime 的接口与模型，可配置独立密钥）。"
        case .bailianASR:
            return "阿里云百炼流式语音识别（无需主模型支持 Realtime，可配置独立密钥）。"
        case .doubaoASR:
            return "火山引擎豆包流式语音识别 2.0（填入火山 Ark API Key 即可使用）。"
        case .macSystem:
            return "macOS 原生设备端中文听写，免密钥开箱即用。"
        }
    }
}

enum ConfigChannelTab: String, CaseIterable, Identifiable {
    case brain
    case speech

    var id: String { rawValue }
    var title: String {
        switch self {
        case .brain: return "主视觉模型"
        case .speech: return "独立语音通道"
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
    @Published var customURL = "https://api.openai.com/v1"
    @Published var isAddingGroundingCustom = false
    @Published var groundingCustomName = ""
    @Published var groundingCustomURL = "https://api.openai.com/v1"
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

    func loadIfNeeded(from state: Session) {
        guard !hasLoadedFromSession else { return }
        form = state.prefs
        hasLoadedFromSession = true
        keyRefreshToken += 1
    }

    func syncSavedForm(from state: Session) {
        form = state.prefs
        hasLoadedFromSession = true
        apiKeyInput = ""
        groundingKeyInput = ""
        speechKeyInput = ""
        keyRefreshToken += 1
    }

    var voiceChoice: VoiceChannelChoice {
        get {
            if form.apiProtocol == .webrtc || form.useWebRTCSpeechChannel {
                return .webrtcRealtime
            }
            switch form.recognition {
            case .qwen, .fun: return .bailianASR
            case .ark: return .doubaoASR
            case .system: return .macSystem
            }
        }
        set {
            switch newValue {
            case .webrtcRealtime:
                form.useWebRTCSpeechChannel = (form.apiProtocol != .webrtc)
                if form.bailianSpeechEndpoint.trimmed.isEmpty {
                    form.bailianSpeechEndpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1"
                }
                if form.speechModel.trimmed.isEmpty {
                    form.speechModel = "qwen3.8-omni-flash-realtime"
                }
            case .bailianASR:
                form.useWebRTCSpeechChannel = false
                if form.apiProtocol == .webrtc {
                    var p = form.activeProvider
                    p.apiProtocol = .chat
                    form.activeProvider = p
                }
                form.recognition = .qwen
                if form.bailianSpeechEndpoint.trimmed.isEmpty {
                    form.bailianSpeechEndpoint = "https://dashscope.aliyuncs.com/compatible-mode/v1"
                }
            case .doubaoASR:
                form.useWebRTCSpeechChannel = false
                if form.apiProtocol == .webrtc {
                    var p = form.activeProvider
                    p.apiProtocol = .chat
                    form.activeProvider = p
                }
                form.recognition = .ark
            case .macSystem:
                form.useWebRTCSpeechChannel = false
                if form.apiProtocol == .webrtc {
                    var p = form.activeProvider
                    p.apiProtocol = .chat
                    form.activeProvider = p
                }
                form.recognition = .system
            }
        }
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
        case .models: return "模型"
        case .permissions: return "权限"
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

    private func selectSection(_ section: WorkbenchSection) {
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
                // Clean Apple-native Header
                HStack(spacing: 9) {
                    Button {
                        selectSection(.home)
                    } label: {
                        HStack(spacing: 7) {
                            AirCueMark(size: 23)
                            Text("AirCue")
                                .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if state.listening || state.busy {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.accentBlue)
                                .frame(width: 5.5, height: 5.5)
                            Text(state.busy ? "执行中" : "聆听中")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(Color.accentBlue)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.lightSea, in: Capsule())
                    }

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
                            .frame(height: 24)
                            .background(Color.red.opacity(0.88), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            state.toggleComposer?()
                        } label: {
                            Image(systemName: "command")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.quiet)
                                .frame(width: 25, height: 25)
                                .background(Color.tile, in: Circle())
                                .overlay(Circle().stroke(Color.rule, lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                        .help("呼出悬浮指令条 (\(state.keys.showLabel))")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 13)
                .padding(.bottom, 9)

                // Restrained Classic 3-Segment Frosted Navigation Bar
                HStack(spacing: 4) {
                    ForEach(WorkbenchSection.allCases) { item in
                        let selected = activeSection == item
                        Button {
                            selectSection(item)
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: item.icon)
                                    .font(.system(size: 11, weight: .medium))
                                Text(item.title)
                                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            }
                            .foregroundStyle(selected ? Color.accentBlue : Color.quiet)
                            .frame(maxWidth: .infinity)
                            .frame(height: 27)
                            .background(selected ? Color.tile : Color.clear, in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                    .stroke(selected ? Color.rule : Color.clear, lineWidth: 0.7)
                            )
                            .overlay(alignment: .topTrailing) {
                                if item == .permissions && (!state.ready || !state.voiceReady) {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 5, height: 5)
                                        .padding(4)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
                .padding(.horizontal, 16)
                .padding(.bottom, 8)

                if !state.flash.isEmpty {
                    HStack(spacing: 7) {
                        Image(systemName: "info.circle.fill")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.orange)
                        Text(state.flash)
                            .font(.system(size: 11.5))
                            .lineLimit(2)
                        Spacer()
                        Button { state.flash = "" } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.quiet)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).stroke(Color.orange.opacity(0.24), lineWidth: 0.7))
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                }

                Group {
                    switch activeSection {
                    case .home:
                        ClassicConsoleView(
                            state: state,
                            onOpenModels: { selectSection(.models) },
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

// MARK: - Classic Apple-Native Console View (Restored & Refined from Pre-Decompile UI)

private struct ClassicConsoleView: View {
    @ObservedObject var state: Session
    let onOpenModels: () -> Void
    let onOpenPermissions: () -> Void
    @FocusState private var typing: Bool

    private var headlineText: String {
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if state.listening {
            return "正在聆听"
        }
        return state.prefs.guideMode ? "引导模式 · 只标不点" : "点一下，开始说话"
    }

    private var subheadlineText: String {
        if state.listening && !state.heard.trimmed.isEmpty {
            return state.heard.trimmed
        }
        if !state.bubbleReply.trimmed.isEmpty {
            return state.bubbleReply.trimmed
        }
        if !state.result.trimmed.isEmpty {
            return state.result.trimmed
        }
        return "支持边说边执行、多步桌面操作与实时对话"
    }

    private var footerModelLabel: String {
        if state.prefs.apiProtocol.isRealtimeProtocol {
            let grounding = state.prefs.effectiveGroundingModel
            if !grounding.isEmpty && !DiscoveredModel.isRealtimeVision(grounding) {
                if let gp = state.prefs.activeGroundingProvider {
                    return "\(grounding) · \(gp.name)"
                }
                return grounding
            }
        }
        return state.prefs.model.isEmpty ? "未选择模型" : state.prefs.model
    }

    private var voiceSummary: String {
        if state.prefs.usesWebRTCVoiceSession { return "WebRTC 实时语音" }
        switch state.prefs.recognition {
        case .qwen, .fun: return "百炼流式语音"
        case .ark: return "豆包流式 2.0"
        case .system: return "本机中文听写"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 12)

            VoiceOrb(state: state, voice: state.voice)

            Text(headlineText)
                .font(.system(size: 18.5, weight: .semibold, design: .rounded))
                .padding(.top, 14)

            Text(subheadlineText)
                .font(.system(size: 12.5))
                .foregroundStyle((state.listening && !state.heard.trimmed.isEmpty) ? Color.accentBlue : Color.quiet)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(minHeight: 34)
                .padding(.horizontal, 20)
                .padding(.top, 4)

            // Frosted Desktop Command Input Bar
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
                    .padding(.leading, 4)

                TextField(
                    state.busy ? "输入补充或纠偏指令，回车切换…" : "输入桌面指令或问题，回车执行…",
                    text: $state.instruction
                )
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($typing)
                .onSubmit { submit() }

                if !state.instruction.isEmpty {
                    Button { state.instruction = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.quiet)
                    }
                    .buttonStyle(.plain)
                }

                Button { submit() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .foregroundStyle(state.instruction.trimmed.isEmpty ? Color.quiet : Color.white)
                        .background(state.instruction.trimmed.isEmpty ? Color.pane : Color.accentBlue, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(state.instruction.trimmed.isEmpty)
            }
            .padding(.leading, 8)
            .padding(.trailing, 7)
            .frame(height: 44)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(typing ? Color.accentBlue.opacity(0.60) : Color.rule, lineWidth: 0.9)
            )
            .shadow(color: .black.opacity(0.05), radius: 8, y: 2)
            .padding(.horizontal, 18)
            .padding(.top, 12)

            // Subtle Quick Toggles & Shortcut Hints
            HStack(spacing: 8) {
                Button {
                    state.toggleGuideMode()
                } label: {
                    HStack(spacing: 4.5) {
                        Image(systemName: state.prefs.guideMode ? "highlighter" : "hand.point.up.left")
                            .font(.system(size: 11))
                        Text(state.prefs.guideMode ? "引导模式：开" : "引导模式：关")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    .foregroundStyle(state.prefs.guideMode ? Color.accentBlue : Color.ink)
                    .padding(.horizontal, 10)
                    .frame(height: 27)
                    .background(state.prefs.guideMode ? Color.lightSea : Color.tile, in: Capsule())
                    .overlay(
                        Capsule().stroke(state.prefs.guideMode ? Color.accentBlue.opacity(0.32) : Color.rule, lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)

                if !state.annotations.isEmpty {
                    Button {
                        state.clearAnnotations()
                    } label: {
                        HStack(spacing: 3.5) {
                            Image(systemName: "eraser").font(.system(size: 10.5))
                            Text("清标注").font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 9)
                        .frame(height: 27)
                        .background(Color.tile, in: Capsule())
                        .overlay(Capsule().stroke(Color.rule, lineWidth: 0.75))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack(spacing: 5) {
                    Text("语音")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.quiet)
                    KeyHint(title: state.keys.voiceLabel)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)

            if !state.ready || !state.voiceReady || !state.configured {
                Button {
                    if !state.configured {
                        onOpenModels()
                    } else {
                        onOpenPermissions()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: !state.configured ? "key.fill" : "lock.open.fill")
                            .font(.system(size: 11))
                        Text(!state.configured ? "点击配置模型与 API 密钥" : "点击完成系统权限授权")
                            .font(.system(size: 11.5, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(Color.accentBlue)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Color.lightSea, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.accentBlue.opacity(0.25), lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 18)
                .padding(.top, 10)
            }

            Spacer(minLength: 10)

            Divider()
                .padding(.horizontal, 16)

            // Clean Footer Status Bar
            HStack(spacing: 6) {
                Button {
                    onOpenModels()
                } label: {
                    HStack(spacing: 5.5) {
                        Circle()
                            .fill(state.configured ? Color.accentBlue : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(footerModelLabel)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("·")
                            .foregroundStyle(Color.quiet)
                        Text(voiceSummary)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.quiet)
                            .lineLimit(1)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击切换主模型与语音通道")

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
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
        }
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

// MARK: - Dual Independent API Model & Speech Configuration View

struct ModelConfigView: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel

    private var activeHasKey: Bool {
        _ = viewModel.keyRefreshToken
        return Vault.configured(viewModel.form.activeEndpoint)
    }

    private var groundingHasKey: Bool {
        _ = viewModel.keyRefreshToken
        guard let gp = viewModel.form.activeGroundingProvider else { return activeHasKey }
        return Vault.configured(gp.baseURL)
    }

    private var activeSpeechEndpoint: String {
        switch viewModel.voiceChoice {
        case .doubaoASR:
            return ArkSpeech.planURL
        case .webrtcRealtime, .bailianASR:
            let ep = viewModel.form.bailianSpeechEndpoint.trimmed
            return ep.isEmpty ? viewModel.form.activeEndpoint : ep
        case .macSystem:
            return ""
        }
    }

    private var speechHasDedicatedKey: Bool {
        _ = viewModel.keyRefreshToken
        let ep = activeSpeechEndpoint
        guard !ep.isEmpty else { return true }
        return Vault.hasDedicatedSpeechKey(ep)
    }

    private var speechHasEffectiveKey: Bool {
        _ = viewModel.keyRefreshToken
        let ep = activeSpeechEndpoint
        guard !ep.isEmpty else { return true }
        return Vault.speechConfigured(ep)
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
            return "WebRTC 实时主模型需为 *-realtime；下方「定位模型」可选同供应商或跨供应商非 Realtime 视觉模型（如 GPT-6 Luna）。"
        case .realtime:
            return "WS 实时主模型需为 *-realtime；下方「定位模型」可选同供应商或跨供应商高智力视觉模型。"
        case .chat:
            return "通用 Chat 图文多模态接口（无需 Realtime 模型），语音由「独立语音通道」负责。"
        case .responses:
            return "Responses 多模态接口（无需 Realtime 模型），语音由「独立语音通道」负责。"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Sub-channel switcher: Brain vs Independent Speech
            Picker("", selection: $viewModel.channelTab) {
                ForEach(ConfigChannelTab.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            ScrollView {
                VStack(alignment: .leading, spacing: 11) {
                    if viewModel.channelTab == .brain {
                        brainProviderCard
                        brainModelCard
                    } else {
                        speechChannelCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }

            Divider()

            // Sticky Save Bar
            HStack(spacing: 8) {
                if state.busy || state.listening {
                    Text("请先停止当前任务后再保存")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                } else if let fb = viewModel.feedback {
                    Text(fb.text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(fb.isPositive ? Color.accentBlue : Color.orange)
                        .lineLimit(1)
                } else if !state.notice.isEmpty {
                    Text(state.notice)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                } else {
                    Text("密钥仅保存在本机 0600 文件，不弹钥匙串")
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
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .onAppear {
            viewModel.loadIfNeeded(from: state)
        }
    }

    // MARK: - Brain Provider Card

    private var brainProviderCard: some View {
        Card(10) {
            HStack {
                Label("主模型接口", systemImage: "cpu")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                statusBadge(
                    ready: activeHasKey,
                    readyText: Endpoint.isLocal(viewModel.form.activeEndpoint) ? "本地免密钥" : "密钥已就绪",
                    missingText: "未保存密钥"
                )
            }

            HStack(spacing: 6) {
                Picker("预设", selection: Binding(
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
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(Soft())
                .help("新增自定义接口")

                if !viewModel.form.activeProvider.builtIn && viewModel.form.providers.count > 1 {
                    Button {
                        deleteActiveProvider()
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(Soft())
                    .help("删除当前自定义预设")
                }
            }

            if viewModel.isAddingCustom {
                VStack(spacing: 7) {
                    TextField("自定义名称（如：百炼 / DeepSeek）", text: $viewModel.customName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    HStack(spacing: 6) {
                        TextField("https://api.example.com/v1", text: $viewModel.customURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11.5, design: .monospaced))
                        Button("添加") { addCustomProvider() }
                            .buttonStyle(Soft(emphasis: true))
                    }
                }
                .padding(9)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            labeledField("接口地址") {
                TextField("https://.../v1", text: Binding(
                    get: { viewModel.form.activeProvider.baseURL },
                    set: { nextURL in
                        var p = viewModel.form.activeProvider
                        p.baseURL = nextURL
                        viewModel.form.activeProvider = p
                        viewModel.feedback = nil
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
            }

            labeledField("API 密钥") {
                HStack(spacing: 6) {
                    SecureField(
                        activeHasKey ? "已保存在本机，留空不修改" : "粘贴主模型 API Key",
                        text: $viewModel.apiKeyInput
                    )
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))

                    if !viewModel.apiKeyInput.trimmed.isEmpty {
                        Button("暂存") { saveBrainKeyOnly() }
                            .buttonStyle(Soft(emphasis: true))
                    } else if activeHasKey && !Endpoint.isLocal(viewModel.form.activeEndpoint) {
                        Button("清除") {
                            state.clearKey(for: viewModel.form.activeEndpoint)
                            viewModel.apiKeyInput = ""
                            viewModel.keyRefreshToken += 1
                            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除主模型密钥", isPositive: true)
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
                .font(.system(size: 11))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Brain Model & Discovery Card

    private var brainModelCard: some View {
        Card(10) {
            HStack {
                Label("模型选择与获取", systemImage: "sparkles.rectangle.stack")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    fetchBrainCatalog()
                } label: {
                    HStack(spacing: 4) {
                        if viewModel.fetchingModels {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 10.5, weight: .semibold))
                        }
                        Text(viewModel.fetchingModels ? "获取中…" : "获取模型")
                    }
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingModels)
            }

            labeledField(viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol ? "实时主模型" : "主模型") {
                TextField(
                    viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol
                        ? "需 *-realtime，如 qwen3.8-omni-flash-realtime"
                        : "如 qwen3.5-omni-plus / gpt-6-luna",
                    text: Binding(
                        get: { viewModel.form.activeProvider.model },
                        set: { nextModel in
                            var p = viewModel.form.activeProvider
                            p.model = nextModel
                            viewModel.form.activeProvider = p
                        }
                    )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))
            }

            if viewModel.form.activeProvider.apiProtocol.isRealtimeProtocol {
                crossProviderGroundingSection
            }

            if !viewModel.catalogStatus.isEmpty {
                Text(viewModel.catalogStatus)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.quiet)
            }

            if !viewModel.discoveredModels.isEmpty {
                HStack(spacing: 6) {
                    TextField("筛选模型名称…", text: $viewModel.modelQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))

                    Picker("", selection: $viewModel.capabilityFilter) {
                        Text("全部").tag(ModelCapabilityFilter.all)
                        Text("视觉").tag(ModelCapabilityFilter.vision)
                        Text("实时").tag(ModelCapabilityFilter.realtime)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 128)
                    .labelsHidden()
                }

                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(filteredBrainModels) { item in
                            let isCurrent = viewModel.form.activeProvider.model == item.id
                            let canImport = item.capability.supportsVision
                            Button {
                                applyDiscoveredBrainModel(item)
                            } label: {
                                HStack(spacing: 6) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.id)
                                            .font(.system(size: 11.5, weight: isCurrent ? .semibold : .regular, design: .monospaced))
                                            .foregroundStyle(Color.ink)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(item.importBadgeText)
                                            .font(.system(size: 10))
                                            .foregroundStyle(canImport ? Color.accentBlue : Color.quiet)
                                    }
                                    Spacer()
                                    Text(isCurrent ? "当前使用" : (canImport ? "✓ 可导入" : "导入"))
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(isCurrent || canImport ? Color.accentBlue : Color.quiet)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background((isCurrent || canImport) ? Color.lightSea : Color.pane, in: Capsule())
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6)
                                .background(isCurrent ? Color.lightSea.opacity(0.65) : Color.pane.opacity(0.55),
                                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 145)
            }
        }
    }

    // MARK: - Cross-Provider Grounding Section (For WebRTC / WS Realtime)

    @ViewBuilder
    private var crossProviderGroundingSection: some View {
        let otherProviders = viewModel.form.providers.filter { $0.id != viewModel.form.activeProviderID }
        VStack(alignment: .leading, spacing: 7) {
            Divider().padding(.vertical, 2)

            HStack {
                Label("视觉定位模型（支持跨供应商）", systemImage: "viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if let gp = viewModel.form.activeGroundingProvider {
                    statusBadge(
                        ready: groundingHasKey,
                        readyText: Endpoint.isLocal(gp.baseURL) ? "本地免密钥" : "定位密钥就绪",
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
                        Text("同主模型供应商（共用密钥）").tag("")
                        ForEach(otherProviders) { preset in
                            Text("\(preset.name)").tag(preset.id)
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
                    .help("新增独立定位模型供应商（如 OpenAI / GPT-6 Luna）")
                }
            }

            if viewModel.isAddingGroundingCustom {
                VStack(spacing: 6) {
                    TextField("定位供应商名称（如：OpenAI GPT-6）", text: $viewModel.groundingCustomName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    HStack(spacing: 6) {
                        TextField("https://api.openai.com/v1", text: $viewModel.groundingCustomURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button("添加") { addGroundingCustomProvider() }
                            .buttonStyle(Soft(emphasis: true))
                    }
                }
                .padding(8)
                .background(Color.pane, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if let gp = viewModel.form.activeGroundingProvider {
                labeledField("定位地址") {
                    TextField("https://.../v1", text: Binding(
                        get: { gp.baseURL },
                        set: { nextURL in
                            updateGroundingProvider(id: gp.id) { $0.baseURL = nextURL }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                }

                labeledField("定位协议") {
                    Picker("定位协议", selection: Binding(
                        get: { gp.apiProtocol.isRealtimeProtocol ? APIProtocol.chat : gp.apiProtocol },
                        set: { nextProto in
                            updateGroundingProvider(id: gp.id) {
                                $0.apiProtocol = nextProto
                                $0.useToolCalls = true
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
                            groundingHasKey ? "已保存独立密钥，留空不修改" : "粘贴该定位供应商 API Key",
                            text: $viewModel.groundingKeyInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))

                        if !viewModel.groundingKeyInput.trimmed.isEmpty {
                            Button("暂存") { saveGroundingKeyOnly(for: gp.baseURL) }
                                .buttonStyle(Soft(emphasis: true))
                        } else if groundingHasKey && !Endpoint.isLocal(gp.baseURL) {
                            Button("清除") {
                                state.clearKey(for: gp.baseURL)
                                viewModel.groundingKeyInput = ""
                                viewModel.keyRefreshToken += 1
                                viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除定位供应商密钥", isPositive: true)
                            }
                            .buttonStyle(Soft())
                        }
                    }
                }
            }

            labeledField("定位模型") {
                HStack(spacing: 6) {
                    TextField("如 gpt-6-luna / qwen3.5-omni-plus（留空则单跑实时模型）", text: Binding(
                        get: { viewModel.form.activeProvider.fallbackModel },
                        set: { nextFallback in
                            var p = viewModel.form.activeProvider
                            p.fallbackModel = nextFallback
                            viewModel.form.activeProvider = p
                            if let gid = p.groundingProviderID {
                                updateGroundingProvider(id: gid) { $0.model = nextFallback }
                            }
                        }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5, design: .monospaced))

                    if viewModel.form.activeGroundingProvider != nil {
                        Button {
                            fetchGroundingCatalog()
                        } label: {
                            Text(viewModel.fetchingGroundingModels ? "获取中…" : "获取")
                        }
                        .buttonStyle(Soft(emphasis: true))
                        .disabled(viewModel.fetchingGroundingModels)
                    }
                }
            }

            if !viewModel.groundingCatalogStatus.isEmpty {
                Text(viewModel.groundingCatalogStatus)
                    .font(.system(size: 10.5))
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
                                viewModel.feedback = ModelConfigViewModel.Feedback(text: "已选择定位模型 \(item.id)", isPositive: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Text(item.id)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .regular, design: .monospaced))
                                        .foregroundStyle(Color.ink)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(isSelected ? "定位使用中" : (canImport ? "✓ 设为定位" : "选择"))
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(isSelected || canImport ? Color.accentBlue : Color.quiet)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(isSelected ? Color.lightSea.opacity(0.65) : Color.pane.opacity(0.55),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 115)
            }
        }
    }

    // MARK: - Independent Speech Channel Card

    private var speechChannelCard: some View {
        Card(10) {
            HStack {
                Label("独立语音输入通道", systemImage: "waveform.badge.mic")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if viewModel.voiceChoice == .macSystem {
                    statusBadge(ready: true, readyText: "系统内置", missingText: "")
                } else {
                    statusBadge(
                        ready: speechHasEffectiveKey,
                        readyText: speechHasDedicatedKey ? "独立密钥已就绪" : "复用同域密钥",
                        missingText: "需填语音密钥"
                    )
                }
            }

            Picker("语音方案", selection: Binding(
                get: { viewModel.voiceChoice },
                set: { next in
                    viewModel.voiceChoice = next
                    viewModel.speechKeyInput = ""
                    viewModel.feedback = nil
                }
            )) {
                ForEach(VoiceChannelChoice.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(viewModel.voiceChoice.guideText)
                .font(.system(size: 11))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.voiceChoice == .webrtcRealtime || viewModel.voiceChoice == .bailianASR {
                labeledField("语音地址") {
                    TextField("https://dashscope.aliyuncs.com/compatible-mode/v1", text: $viewModel.form.bailianSpeechEndpoint)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                }
            } else if viewModel.voiceChoice == .doubaoASR {
                labeledField("服务地址") {
                    Text(ArkSpeech.planURL)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            if viewModel.voiceChoice != .macSystem {
                labeledField("语音密钥") {
                    HStack(spacing: 6) {
                        SecureField(
                            speechHasDedicatedKey
                                ? "已存独立语音密钥，留空不修改"
                                : (speechHasEffectiveKey ? "留空则自动复用同域名主密钥" : "粘贴独立语音 API Key"),
                            text: $viewModel.speechKeyInput
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))

                        if speechHasDedicatedKey {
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

            if viewModel.voiceChoice == .webrtcRealtime {
                HStack {
                    Text("语音模型")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.quiet)
                        .frame(width: 58, alignment: .leading)
                    TextField("qwen3.8-omni-flash-realtime", text: $viewModel.form.speechModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5, design: .monospaced))
                    Button(viewModel.fetchingSpeechModels ? "…" : "获取") {
                        fetchSpeechCatalog()
                    }
                    .buttonStyle(Soft(emphasis: true))
                    .disabled(viewModel.fetchingSpeechModels)
                }

                if !viewModel.speechCatalogStatus.isEmpty {
                    Text(viewModel.speechCatalogStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.quiet)
                }

                let rtcModels = viewModel.discoveredSpeechModels.filter { $0.capability == .realtime }
                if !rtcModels.isEmpty {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(rtcModels) { item in
                                let selected = viewModel.form.speechModel == item.id
                                Button {
                                    viewModel.form.speechModel = item.id
                                    viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入 \(item.id) 到实时语音通道", isPositive: true)
                                } label: {
                                    HStack {
                                        Text(item.id)
                                            .font(.system(size: 11, weight: selected ? .semibold : .regular, design: .monospaced))
                                            .lineLimit(1)
                                        Spacer()
                                        Text(selected ? "当前使用" : "✓ 可导入")
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(Color.accentBlue)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5.5)
                                    .background(selected ? Color.lightSea : Color.pane.opacity(0.6),
                                                in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: 110)
                }
            } else if viewModel.voiceChoice == .bailianASR {
                labeledField("识别引擎") {
                    Picker("", selection: $viewModel.form.recognition) {
                        Text("千问 ASR 3.1").tag(SpeechSource.qwen)
                        Text("Fun-ASR 实时").tag(SpeechSource.fun)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }
            }
        }
    }

    // MARK: - Helpers & Actions

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Color.quiet)
                .frame(width: 58, alignment: .leading)
            content()
        }
    }

    private func statusBadge(ready: Bool, readyText: String, missingText: String) -> some View {
        Text(ready ? readyText : missingText)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(ready ? Color.accentBlue : Color.orange)
            .padding(.horizontal, 8)
            .padding(.vertical, 2.5)
            .background((ready ? Color.accentBlue : Color.orange).opacity(0.12), in: Capsule())
    }

    private func applyDiscoveredBrainModel(_ item: DiscoveredModel) {
        var p = viewModel.form.activeProvider
        if item.capability == .realtime {
            p.model = item.id
            if !p.apiProtocol.isRealtimeProtocol {
                p.apiProtocol = .webrtc
            }
            p.useToolCalls = true
            if viewModel.form.speechModel.trimmed.isEmpty {
                viewModel.form.speechModel = item.id
            }
            viewModel.form.activeProvider = p
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入实时主模型 \(item.id)", isPositive: true)
        } else if p.apiProtocol.isRealtimeProtocol {
            p.fallbackModel = item.id
            if let gid = p.groundingProviderID {
                updateGroundingProvider(id: gid) { $0.model = item.id }
            }
            viewModel.form.activeProvider = p
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已设为 WebRTC 定位模型 \(item.id)", isPositive: true)
        } else {
            p.model = item.id
            viewModel.form.activeProvider = p
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入模型 \(item.id)", isPositive: true)
        }
    }

    private func updateGroundingProvider(id: String, mutate: (inout ProviderPreset) -> Void) {
        guard let idx = viewModel.form.providers.firstIndex(where: { $0.id == id }) else { return }
        mutate(&viewModel.form.providers[idx])
        viewModel.feedback = nil
    }

    private func addGroundingCustomProvider() {
        let trimmedURL = viewModel.groundingCustomURL.trimmed
        let normalized = (try? Endpoint.normalize(trimmedURL)) ?? trimmedURL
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

    private func fetchGroundingCatalog() {
        guard !viewModel.fetchingGroundingModels, let gp = viewModel.form.activeGroundingProvider else { return }
        viewModel.fetchingGroundingModels = true
        let endpoint = gp.baseURL
        viewModel.groundingCatalogStatus = "正在获取定位供应商模型列表…"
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
        let normalized = (try? Endpoint.normalize(trimmedURL)) ?? trimmedURL
        let name = viewModel.customName.trimmed.isEmpty
            ? (URLComponents(string: normalized)?.host ?? "自定义接口")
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
        guard !viewModel.form.activeProvider.builtIn, viewModel.form.providers.count > 1 else { return }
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
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已安全保存 (0600)", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func saveAllConfiguration() {
        state.notice = ""
        do {
            let sKey = viewModel.voiceChoice == .doubaoASR ? "" : viewModel.speechKeyInput
            let aKey = viewModel.voiceChoice == .doubaoASR ? viewModel.speechKeyInput : ""
            try state.save(
                viewModel.form,
                key: viewModel.apiKeyInput,
                speechKey: sKey,
                arkKey: aKey,
                groundingKey: viewModel.groundingKeyInput
            )
            viewModel.syncSavedForm(from: state)
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "设置已保存", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func fetchBrainCatalog() {
        guard !viewModel.fetchingModels else { return }
        viewModel.fetchingModels = true
        let endpoint = viewModel.form.activeEndpoint
        viewModel.catalogStatus = "正在获取模型列表…"
        let typedKey = viewModel.apiKeyInput.trimmed
        Task {
            defer { viewModel.fetchingModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.key(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredModels = list
                let importable = list.filter { $0.capability.supportsVision }.count
                viewModel.catalogStatus = "共获取 \(list.count) 个模型（\(importable) 个带 ✓ 可导入标记）"
            } catch {
                viewModel.catalogStatus = error.localizedDescription.redacted
            }
        }
    }

    private func fetchSpeechCatalog() {
        guard !viewModel.fetchingSpeechModels else { return }
        viewModel.fetchingSpeechModels = true
        let endpoint = activeSpeechEndpoint
        viewModel.speechCatalogStatus = "正在获取实时语音模型…"
        let typedKey = viewModel.speechKeyInput.trimmed
        Task {
            defer { viewModel.fetchingSpeechModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.speechKey(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredSpeechModels = list
                let rtcCount = list.filter { $0.capability == .realtime }.count
                viewModel.speechCatalogStatus = "共找到 \(rtcCount) 个可导入的实时语音模型"
            } catch {
                viewModel.speechCatalogStatus = error.localizedDescription.redacted
            }
        }
    }
}

// MARK: - Classic Apple-Native Permission Guide View

struct PermissionGuideView: View {
    @ObservedObject var state: Session

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 11) {
                Card(11) {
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
                        subtitle: "截取桌面画面用于视觉定位，自动隐去自身浮窗。",
                        key: "ScreenCapture",
                        granted: state.screen
                    )
                    Divider()
                    permissionRow(
                        symbol: "mic",
                        title: "麦克风",
                        subtitle: "支持点按持续对话与快捷键对讲。",
                        key: "Microphone",
                        granted: state.mic
                    )
                    Divider()
                    permissionRow(
                        symbol: "waveform",
                        title: "系统语音识别",
                        subtitle: state.prefs.recognition != .system || state.prefs.usesWebRTCVoiceSession
                            ? "当前使用云端实时语音通道，此项可选。"
                            : "用于本机免密钥设备端中文听写。",
                        key: "SpeechRecognition",
                        granted: state.speech
                    )
                }

                Card(8) {
                    HStack {
                        Label("全局快捷键", systemImage: "keyboard")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Button("重新检查") { state.permissions() }
                            .buttonStyle(Soft())
                    }
                    shortcutRow("开始 / 结束聆听", key: state.keys.voiceLabel)
                    shortcutRow("呼出悬浮文字指令条", key: state.keys.showLabel)
                    shortcutRow("紧急停止当前操作", key: "Esc")
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 14)
        }
        .onAppear { state.permissions() }
    }

    private func permissionRow(symbol: String, title: String, subtitle: String, key: String, granted: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(Color.accentBlue)
                .frame(width: 30, height: 30)
                .background(Color.lightSea, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer()

            if granted {
                Label("已开启", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
            } else {
                Button("去授权") { state.request(key) }
                    .buttonStyle(Soft(emphasis: true))
            }
        }
    }

    private func shortcutRow(_ label: String, key: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.quiet)
            Spacer()
            KeyHint(title: key)
        }
    }
}
