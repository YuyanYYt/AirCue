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
        case .webrtcRealtime: return "WebRTC 实时流"
        case .bailianASR: return "百炼流式 ASR"
        case .doubaoASR: return "豆包流式 2.0"
        case .macSystem: return "本机免密钥"
        }
    }
}

enum ConfigChannelTab: String, CaseIterable, Identifiable {
    case brain
    case speech

    var id: String { rawValue }
    var title: String {
        switch self {
        case .brain: return "① 视觉与思考主模型"
        case .speech: return "② 独立语音输入通道"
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
    @Published var speechKeyInput = ""
    @Published var feedback: Feedback? = nil
    @Published var keyRefreshToken = 0
    @Published var isAddingCustom = false
    @Published var customName = ""
    @Published var customURL = "https://api.openai.com/v1"
    @Published var fetchingModels = false
    @Published var catalogStatus = ""
    @Published var discoveredModels: [DiscoveredModel] = []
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
                    form.speechModel = "qwen3.5-omni-plus-realtime"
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

private enum CoLinkPalette {
    static let mint = Color(rgb: 0x64DFD0)
    static let mintDeep = Color(rgb: 0x4CC9BA)
    static let cardFill = Color.adaptive(0xE4E7EC, 0x1F2227, lightAlpha: 0.78, darkAlpha: 0.78)
    static let innerPill = Color.adaptive(0xD6DAE2, 0x2C3037, lightAlpha: 0.85, darkAlpha: 0.85)
    static let segmentTrack = Color.adaptive(0xDADDE4, 0x2B2E35, lightAlpha: 0.88, darkAlpha: 0.88)
}

struct MenuPopoverView: View {
    @ObservedObject var state: Session
    @StateObject private var modelConfigVM = ModelConfigViewModel()
    @ViewState private var selectedTab: PopoverTab = .modelConfig

    private var isHome: Bool {
        state.page == .home
    }

    var body: some View {
        ZStack {
            FrostedGlassBackground(
                material: .popover,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )

            if isHome {
                CoLinkHomeView(
                    state: state,
                    onOpenSettings: {
                        selectedTab = .modelConfig
                        state.page = .settings
                    },
                    onOpenPermissions: {
                        selectedTab = .permissions
                        state.page = .access
                        state.permissions()
                    }
                )
            } else {
                VStack(spacing: 0) {
                    // Subpage Navigation Header
                    HStack(spacing: 8) {
                        Button {
                            state.page = .home
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 11.5, weight: .semibold))
                                Text("主面板")
                                    .font(.system(size: 12.5, weight: .medium))
                            }
                            .foregroundStyle(Color.ink)
                            .padding(.horizontal, 9)
                            .frame(height: 27)
                            .background(CoLinkPalette.innerPill, in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Spacer()

                        // 2-Tab Pill Switcher (ModelConfig | Permissions)
                        HStack(spacing: 3) {
                            ForEach(PopoverTab.allCases) { tab in
                                let active = selectedTab == tab
                                Button {
                                    selectedTab = tab
                                    state.page = tab.sessionPage
                                    if tab == .permissions { state.permissions() }
                                } label: {
                                    Text(tab.title)
                                        .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                        .foregroundStyle(active ? Color(rgb: 0x0E1517) : Color.quiet)
                                        .padding(.horizontal, 11)
                                        .frame(height: 25)
                                        .background(
                                            Group {
                                                if active {
                                                    Capsule().fill(CoLinkPalette.mint)
                                                }
                                            }
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(2.5)
                        .background(CoLinkPalette.segmentTrack, in: Capsule())
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 13)
                    .padding(.bottom, 9)

                    if !state.flash.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.orange)
                            Text(state.flash)
                                .font(.system(size: 11))
                                .lineLimit(2)
                            Spacer()
                            Button { state.flash = "" } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(Color.quiet)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                    }

                    Group {
                        switch selectedTab {
                        case .modelConfig:
                            ModelConfigView(state: state, viewModel: modelConfigVM)
                        case .permissions:
                            PermissionGuideView(state: state)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(width: 376, height: 486)
        .foregroundStyle(Color.ink)
        .tint(CoLinkPalette.mintDeep)
        .onAppear {
            selectedTab = PopoverTab(page: state.page)
            modelConfigVM.loadIfNeeded(from: state)
            state.permissions()
        }
        .onDisappear {
            modelConfigVM.apiKeyInput = ""
            modelConfigVM.speechKeyInput = ""
        }
        .onChange(of: state.page) { _, nextPage in
            let mapped = PopoverTab(page: nextPage)
            if selectedTab != mapped {
                selectedTab = mapped
            }
        }
    }
}

// MARK: - CoLink-Inspired Commercial Main Dashboard

private struct CoLinkHomeView: View {
    @ObservedObject var state: Session
    let onOpenSettings: () -> Void
    let onOpenPermissions: () -> Void

    private enum OperatingMode: String, CaseIterable, Identifiable {
        case autoControl = "自动操控"
        case guideOnly = "引导只标"
        case deepThink = "深度思考"
        var id: String { rawValue }
    }

    private var currentOperatingMode: OperatingMode {
        if state.prefs.guideMode { return .guideOnly }
        if state.prefs.effectiveThinking != .off && state.prefs.effectiveThinking != .providerDefault {
            return .deepThink
        }
        return .autoControl
    }

    private var isRunning: Bool {
        state.listening || state.busy
    }

    private var statusTitle: String {
        if state.busy {
            let tag = state.capsuleIntentTag.trimmed
            return tag.isEmpty ? "思考执行中" : tag
        }
        if state.listening {
            return "正在聆听"
        }
        return "已待机"
    }

    private var primaryBrainTitle: String {
        let m = state.prefs.model.trimmed
        return m.isEmpty ? "未配置视觉主模型" : m
    }

    private var primaryBrainSubtitle: String {
        "\(state.prefs.apiProtocol.shortTitle) · \(state.configuredHost)"
    }

    private var speechSummaryTitle: String {
        if state.prefs.usesWebRTCVoiceSession {
            return "WebRTC · \(state.prefs.effectiveWebRTCModel)"
        }
        return state.prefs.recognition.label
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            // 1. Top Brand Header (CoLink layout)
            HStack(spacing: 12) {
                AirCueMark(size: 42)

                VStack(alignment: .leading, spacing: 2) {
                    Text("AirCue")
                        .font(.system(size: 18.5, weight: .bold, design: .rounded))
                    Text("桌面级智能语音操控")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.quiet)
                }

                Spacer()

                Button(action: onOpenPermissions) {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 15.5, weight: .medium))
                            .foregroundStyle(Color.quiet)
                            .frame(width: 28, height: 28)
                        if state.accessCount < 4 {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 6.5, height: 6.5)
                                .offset(x: 1, y: 1)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help("系统权限引导 (\(state.accessCount)/4)")

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.quiet)
                        .frame(width: 28, height: 28)
                }
                .buttonStyle(.plain)
                .help("模式与双 API 配置")
            }

            // 2. Large Commercial Status Headline
            HStack(spacing: 9) {
                Circle()
                    .fill(isRunning ? CoLinkPalette.mint : Color.ink.opacity(0.85))
                    .frame(width: 8.5, height: 8.5)
                Text(statusTitle)
                    .font(.system(size: 22, weight: .bold))
                    .lineLimit(1)
            }
            .padding(.top, 2)

            // 3. Smoked-Glass Dual-Engine Summary Card
            VStack(alignment: .leading, spacing: 11) {
                Text("双通道模型引擎")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.quiet)

                HStack(spacing: 11) {
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(CoLinkPalette.mint)
                        .frame(width: 30)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(primaryBrainTitle)
                            .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("思考与视觉：\(primaryBrainSubtitle)")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.quiet)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                HStack(spacing: 11) {
                    Image(systemName: "waveform.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(CoLinkPalette.mint)
                        .frame(width: 30)

                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(speechSummaryTitle)
                            .font(.system(size: 12.5, weight: .semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(state.voiceReady ? "语音与回声隔离已就绪" : "点击下方检查语音密钥或权限")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.quiet)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                Button(action: onOpenSettings) {
                    HStack(spacing: 8) {
                        Image(systemName: "key.horizontal")
                            .font(.system(size: 12.5, weight: .medium))
                        Text("配置模式与双通道 API")
                            .font(.system(size: 12.5, weight: .medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.quiet)
                    }
                    .foregroundStyle(Color.ink)
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(CoLinkPalette.innerPill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: onOpenPermissions) {
                    HStack(spacing: 6) {
                        Image(systemName: state.accessCount == 4 ? "checkmark.seal.fill" : "exclamationmark.shield")
                            .font(.system(size: 12, weight: .semibold))
                        Text("系统权限状态（\(state.accessCount)/4 已授权）")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(CoLinkPalette.mint)
                }
                .buttonStyle(.plain)
                .padding(.top, 1)
            }
            .padding(15)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 17, style: .continuous))

            // 4. 3-Segment Commercial Mode Pill (CoLink style)
            HStack(spacing: 4) {
                ForEach(OperatingMode.allCases) { mode in
                    let active = currentOperatingMode == mode
                    Button {
                        applyOperatingMode(mode)
                    } label: {
                        Text(mode.rawValue)
                            .font(.system(size: 12.5, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? Color(rgb: 0x0E1517) : Color.quiet)
                            .frame(maxWidth: .infinity)
                            .frame(height: 32)
                            .background(
                                Group {
                                    if active {
                                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                                            .fill(CoLinkPalette.mint.opacity(0.88))
                                    }
                                }
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3.5)
            .background(CoLinkPalette.segmentTrack, in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            // 5. Dual Big Primary Action Buttons (▶ 启动 | ⏻ 关闭)
            HStack(spacing: 12) {
                Button {
                    if !state.listening {
                        state.startVoice(global: true)
                    } else {
                        state.onHideMain?()
                        state.onHUD?()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: state.listening ? "waveform" : "play.fill")
                            .font(.system(size: 13, weight: .bold))
                        Text(state.listening ? "运行中" : "启动")
                            .font(.system(size: 14, weight: .bold))
                    }
                    .foregroundStyle(Color(rgb: 0x0B1214))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(CoLinkPalette.mint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    state.stop()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "power")
                            .font(.system(size: 13, weight: .semibold))
                        Text("关闭")
                            .font(.system(size: 14, weight: .semibold))
                    }
                    .foregroundStyle(isRunning ? Color.ink : Color.quiet.opacity(0.65))
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(CoLinkPalette.segmentTrack, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!isRunning)
            }

            Spacer(minLength: 0)

            // 6. Clean Commercial Footer
            VStack(spacing: 9) {
                Divider().opacity(0.55)
                HStack {
                    Button {
                        state.onHideMain?()
                        state.toggleComposer?()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("文字指令 (⌥Space)")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(Color.quiet)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button("退出应用") {
                        NSApp.terminate(nil)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 14)
    }

    private func applyOperatingMode(_ mode: OperatingMode) {
        if state.busy || state.listening {
            if mode == .guideOnly {
                state.toggleGuideMode(true)
            } else if state.prefs.guideMode {
                state.toggleGuideMode(false)
            }
            return
        }
        var next = state.prefs
        switch mode {
        case .autoControl:
            next.guideMode = false
            next.activeProvider.thinking = .off
        case .guideOnly:
            next.guideMode = true
        case .deepThink:
            next.guideMode = false
            next.activeProvider.thinking = .on
        }
        try? state.save(next, key: "")
    }
}

// MARK: - Dual-API Model Configuration & Mode Guide

struct ModelConfigView: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel

    private var activeBrainHasKey: Bool {
        _ = viewModel.keyRefreshToken
        return Vault.configured(viewModel.form.activeEndpoint)
    }

    private var activeSpeechEndpoint: String {
        switch viewModel.voiceChoice {
        case .webrtcRealtime:
            return viewModel.form.effectiveWebRTCEndpoint
        case .bailianASR:
            return viewModel.form.endpoint
        case .doubaoASR:
            return ArkSpeech.planURL
        case .macSystem:
            return ""
        }
    }

    private var activeSpeechHasKey: Bool {
        _ = viewModel.keyRefreshToken
        if viewModel.voiceChoice == .macSystem { return true }
        return Vault.speechConfigured(activeSpeechEndpoint)
    }

    private var filteredModels: [DiscoveredModel] {
        ModelCatalogClient.filter(viewModel.modelQuery, capability: viewModel.capabilityFilter, in: viewModel.discoveredModels)
    }

    private var speechImportCandidates: [DiscoveredModel] {
        let source = viewModel.discoveredSpeechModels.isEmpty ? viewModel.discoveredModels : viewModel.discoveredSpeechModels
        return source.filter { $0.capability == .realtime || $0.isSpeechModel }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    protocolGuideCard

                    // Sub-channel switcher: ① 视觉与思考主模型 | ② 独立语音输入通道
                    HStack(spacing: 4) {
                        ForEach(ConfigChannelTab.allCases) { tab in
                            let active = viewModel.channelTab == tab
                            Button {
                                viewModel.channelTab = tab
                            } label: {
                                Text(tab.title)
                                    .font(.system(size: 11.5, weight: active ? .semibold : .medium))
                                    .foregroundStyle(active ? Color(rgb: 0x0E1517) : Color.quiet)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 28)
                                    .background(
                                        Group {
                                            if active {
                                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                    .fill(CoLinkPalette.mint)
                                            }
                                        }
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(CoLinkPalette.segmentTrack, in: RoundedRectangle(cornerRadius: 10.5, style: .continuous))

                    if viewModel.channelTab == .brain {
                        brainAPICard
                    } else {
                        speechAPICard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider().opacity(0.55)

            VStack(alignment: .leading, spacing: 6) {
                if let banner = activeStatusBanner {
                    Text(banner.text)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(banner.isPositive ? CoLinkPalette.mint : Color.orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }

                HStack(spacing: 8) {
                    Button(state.testing ? "检测中…" : "测试定位连接") {
                        viewModel.feedback = nil
                        state.notice = ""
                        state.test(viewModel.form, key: viewModel.apiKeyInput)
                    }
                    .buttonStyle(Soft(emphasis: true))
                    .disabled(state.testing)

                    Spacer()

                    Button("保存配置") {
                        saveAllConfiguration()
                    }
                    .buttonStyle(Filled(color: CoLinkPalette.mintDeep, small: true))
                    .disabled(state.busy || state.listening)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .onAppear {
            viewModel.loadIfNeeded(from: state)
        }
    }

    // Dynamic Mode & API Requirement Guide Card
    private var protocolGuideCard: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                ForEach(APIProtocol.allCases) { proto in
                    let active = viewModel.form.activeProvider.apiProtocol == proto
                    Button {
                        var p = viewModel.form.activeProvider
                        p.apiProtocol = proto
                        if proto.isRealtimeProtocol { p.useToolCalls = true }
                        viewModel.form.activeProvider = p
                        if proto == .webrtc {
                            viewModel.form.useWebRTCSpeechChannel = false
                        }
                        viewModel.feedback = nil
                        state.notice = ""
                    } label: {
                        Text(proto.shortTitle)
                            .font(.system(size: 11, weight: active ? .bold : .medium))
                            .foregroundStyle(active ? Color(rgb: 0x0E1517) : Color.ink)
                            .frame(maxWidth: .infinity)
                            .frame(height: 25)
                            .background(
                                Group {
                                    if active {
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .fill(CoLinkPalette.mint)
                                    }
                                }
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(3)
            .background(CoLinkPalette.segmentTrack, in: RoundedRectangle(cornerRadius: 9.5, style: .continuous))

            VStack(alignment: .leading, spacing: 2.5) {
                Text(modeGuideTitle)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(CoLinkPalette.mint)
                Text(modeGuideDetail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 3)
        }
        .padding(10)
        .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private var modeGuideTitle: String {
        switch viewModel.form.activeProvider.apiProtocol {
        case .webrtc:
            return "WebRTC 实时双工模式 · 可配 1 个或 2 个 API"
        case .realtime:
            return "WS 长连接实时流 · 持久连接免重复握手"
        case .responses:
            return "Responses 高清推理 · 主模型无需语音实时模型"
        case .chat:
            return "Chat 通用多模态 · 支持任意视觉主脑 + 独立语音 API"
        }
    }

    private var modeGuideDetail: String {
        switch viewModel.form.activeProvider.apiProtocol {
        case .webrtc:
            return "主模型需选带 [可导入·实时音视频流] 标记的 *-realtime 模型（1个API全包）；建议在「备选/精定位模型」填高智商视觉模型（如 qwen3.5-omni-plus 或 qwen4-max）兼顾极速收音与精准思考。"
        case .realtime:
            return "适用代理/内网限制 UDP 时替代 WebRTC，通过单条 wss 长连接持续推画面帧。主模型需选 *-realtime；语音输入可在右侧「② 独立语音通道」任选本机听写或豆包/百炼流式 ASR。"
        case .responses:
            return "面向 OpenAI / 火山方舟 / 高清推理模型，不需要实时音视频流模型。仅打字或用本机听写只需 1 个 API；若用云端流式语音或独立 WebRTC 收音，在「② 独立语音通道」填第 2 个 API。"
        case .chat:
            return "最灵活的双 API 组合：在「① 主模型」配高智力视觉模型（如 qwen4-max、qwen3.5-omni-plus、豆包 2.1 Pro），在「② 独立语音通道」单独配另一家的语音 API（或用本机听写免第 2 个 Key）。"
        }
    }

    // Channel 1: Vision & Thinking Main Brain API Card
    private var brainAPICard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("主模型服务商与密钥")
                    .font(.system(size: 12, weight: .bold))
                Spacer()
                Button(viewModel.isAddingCustom ? "收起" : "+ 自定义") {
                    viewModel.isAddingCustom.toggle()
                    if viewModel.isAddingCustom {
                        viewModel.customName = ""
                        viewModel.customURL = "https://api.openai.com/v1"
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(CoLinkPalette.mint)

                if !viewModel.form.activeProvider.builtIn && viewModel.form.providers.count > 1 {
                    Button("删除") { deleteActiveProvider() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.red)
                }
            }

            Picker("", selection: Binding(
                get: { viewModel.form.activeProviderID },
                set: { nextID in
                    viewModel.form.activeProviderID = nextID
                    viewModel.apiKeyInput = ""
                    viewModel.feedback = nil
                    viewModel.discoveredModels = []
                    viewModel.catalogStatus = ""
                    state.notice = ""
                    viewModel.keyRefreshToken += 1
                }
            )) {
                ForEach(viewModel.form.providers) { preset in
                    Text("\(preset.name) (\(preset.apiProtocol.shortTitle))").tag(preset.id)
                }
            }
            .labelsHidden()

            if viewModel.isAddingCustom {
                VStack(alignment: .leading, spacing: 6) {
                    RecessedFieldShell {
                        TextField("名称（如 火山豆包 Pro / 百炼）", text: $viewModel.customName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                    }
                    RecessedFieldShell {
                        TextField("Base URL（如 https://.../v1）", text: $viewModel.customURL)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    HStack {
                        Button("取消") { viewModel.isAddingCustom = false }.buttonStyle(Soft())
                        Spacer()
                        Button("添加") { addCustomProvider() }.buttonStyle(Filled(color: CoLinkPalette.mintDeep, small: true))
                    }
                }
                .padding(8)
                .background(CoLinkPalette.innerPill.opacity(0.6), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            labeledField("Base URL") {
                TextField("https://.../v1", text: Binding(
                    get: { viewModel.form.activeProvider.baseURL },
                    set: {
                        var p = viewModel.form.activeProvider
                        p.baseURL = $0
                        viewModel.form.activeProvider = p
                        viewModel.feedback = nil
                        state.notice = ""
                        viewModel.keyRefreshToken += 1
                    }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
            }

            labeledField("API Key") {
                HStack(spacing: 6) {
                    SecureField(activeBrainHasKey ? "已保存主密钥 (0600)，输入可覆盖" : "粘贴主模型 API Key", text: $viewModel.apiKeyInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                    Text(activeBrainHasKey ? "已存" : "未存")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(activeBrainHasKey ? CoLinkPalette.mint : Color.orange)
                }
            }

            if !viewModel.apiKeyInput.trimmed.isEmpty {
                HStack {
                    Spacer()
                    Button("仅保存主密钥") { saveBrainKeyOnly() }
                        .buttonStyle(Soft(emphasis: true))
                }
            }

            Divider().opacity(0.45)

            HStack {
                Text("模型选择与导入")
                    .font(.system(size: 12, weight: .bold))
                Spacer()
                Button(viewModel.fetchingModels ? "获取中…" : "获取模型列表") {
                    fetchBrainCatalog()
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingModels)
            }

            labeledField("主力模型") {
                TextField("如 qwen3.5-omni-plus / qwen4-max / doubao-seed-2.1-pro", text: Binding(
                    get: { viewModel.form.activeProvider.model },
                    set: {
                        var p = viewModel.form.activeProvider
                        p.model = $0
                        viewModel.form.activeProvider = p
                    }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
            }

            labeledField("精定位/兜底") {
                TextField("WebRTC下强烈建议填高智商视觉模型", text: Binding(
                    get: { viewModel.form.activeProvider.fallbackModel },
                    set: {
                        var p = viewModel.form.activeProvider
                        p.fallbackModel = $0
                        viewModel.form.activeProvider = p
                    }
                ))
                .textFieldStyle(.plain)
                .font(.system(size: 11, design: .monospaced))
            }

            if !viewModel.catalogStatus.isEmpty {
                Text(viewModel.catalogStatus)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .lineLimit(2)
            }

            if !viewModel.discoveredModels.isEmpty {
                HStack(spacing: 6) {
                    RecessedFieldShell {
                        TextField("搜索模型（如 omni / max / doubao / vl）…", text: $viewModel.modelQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11))
                    }
                    Picker("", selection: $viewModel.capabilityFilter) {
                        ForEach(ModelCapabilityFilter.allCases) { f in
                            Text(f.title).tag(f)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 78)
                }

                ScrollView {
                    LazyVStack(spacing: 5) {
                        ForEach(filteredModels) { item in
                            modelImportRow(item)
                        }
                    }
                }
                .frame(maxHeight: 138)
            }
        }
        .padding(13)
        .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // Channel 2: Independent Speech / Realtime Voice API Card
    private var speechAPICard: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("独立语音通道（与主模型 URL / Key 完全隔离）")
                .font(.system(size: 12, weight: .bold))

            Picker("语音方案", selection: Binding(
                get: { viewModel.voiceChoice },
                set: { choice in
                    viewModel.voiceChoice = choice
                    viewModel.speechKeyInput = ""
                    viewModel.keyRefreshToken += 1
                }
            )) {
                ForEach(VoiceChannelChoice.allCases) { c in
                    Text(c.title).tag(c)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            Text(speechChoiceHint)
                .font(.system(size: 10.5))
                .foregroundStyle(Color.quiet)
                .fixedSize(horizontal: false, vertical: true)

            if viewModel.voiceChoice != .macSystem {
                if viewModel.voiceChoice != .doubaoASR {
                    labeledField("语音 URL") {
                        TextField("https://dashscope.aliyuncs.com/compatible-mode/v1", text: $viewModel.form.bailianSpeechEndpoint)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                    }
                } else {
                    labeledField("语音服务") {
                        Text(ArkSpeech.planURL)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Color.quiet)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                labeledField("语音 Key") {
                    HStack(spacing: 6) {
                        SecureField(activeSpeechHasKey ? "独立语音密钥已保存 (0600)，输入可更新" : "粘贴语音通道专属 API Key", text: $viewModel.speechKeyInput)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                        Text(activeSpeechHasKey ? "已存" : "未存")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(activeSpeechHasKey ? CoLinkPalette.mint : Color.orange)
                    }
                }

                if viewModel.voiceChoice == .webrtcRealtime {
                    HStack {
                        Text("实时语音模型")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.quiet)
                        Spacer()
                        Button(viewModel.fetchingSpeechModels ? "获取中…" : "获取可用实时模型") {
                            fetchSpeechCatalog()
                        }
                        .buttonStyle(Soft(emphasis: true))
                        .disabled(viewModel.fetchingSpeechModels)
                    }

                    RecessedFieldShell {
                        TextField("如 qwen3.5-omni-plus-realtime", text: $viewModel.form.speechModel)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11, design: .monospaced))
                    }

                    if !viewModel.speechCatalogStatus.isEmpty {
                        Text(viewModel.speechCatalogStatus)
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.quiet)
                    }

                    if !speechImportCandidates.isEmpty {
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(speechImportCandidates) { item in
                                    HStack(spacing: 6) {
                                        Text(item.id)
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        importStatusBadge(for: item)
                                        Spacer()
                                        Button(viewModel.form.speechModel == item.id ? "已导入" : "导入语音") {
                                            viewModel.form.speechModel = item.id
                                        }
                                        .buttonStyle(.plain)
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color(rgb: 0x0E1517))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(CoLinkPalette.mint, in: Capsule())
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4.5)
                                    .background(CoLinkPalette.innerPill.opacity(0.65), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                            }
                        }
                        .frame(maxHeight: 105)
                    }
                } else if viewModel.voiceChoice == .bailianASR {
                    Picker("百炼语音模型", selection: $viewModel.form.recognition) {
                        Text(SpeechSource.qwen.label).tag(SpeechSource.qwen)
                        Text(SpeechSource.fun.label).tag(SpeechSource.fun)
                    }
                    .font(.system(size: 11.5))
                }
            }
        }
        .padding(13)
        .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var speechChoiceHint: String {
        switch viewModel.voiceChoice {
        case .webrtcRealtime:
            return "通过独立 WebRTC 实时流听你说话并支持边说边做（需支持 WebRTC 的 *-realtime 模型），思考点击交给「① 主模型」执行。"
        case .bailianASR:
            return "使用百炼流式语音转写（千问 Audio 3.1 / Fun-ASR），支持与火山豆包、OpenAI 等任意主模型自由搭配。"
        case .doubaoASR:
            return "使用火山方舟套餐密钥（ark-...）连接豆包流式语音识别 2.0，延迟低、中文断句准。"
        case .macSystem:
            return "直接使用苹果 macOS 本机语音识别，无需填写第 2 个 API Key，也不需要任何语音实时模型。"
        }
    }

    private func modelImportRow(_ item: DiscoveredModel) -> some View {
        let isMain = viewModel.form.model == item.id
        let isFallback = viewModel.form.fallbackModel == item.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(item.id)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                importStatusBadge(for: item)
            }
            HStack(spacing: 6) {
                if item.canImportAsMainBrain {
                    Button(isMain ? "✓ 当前主模型" : "导入为主模型") {
                        selectPrimaryModel(item)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(isMain ? Color(rgb: 0x0E1517) : CoLinkPalette.mint)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background(isMain ? CoLinkPalette.mint : CoLinkPalette.mint.opacity(0.16), in: Capsule())

                    if item.capability == .vision || item.capability == .general {
                        Button(isFallback ? "✓ 已设精定位" : "导入为精定位") {
                            var p = viewModel.form.activeProvider
                            p.fallbackModel = item.id
                            viewModel.form.activeProvider = p
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(isFallback ? CoLinkPalette.mint : Color.quiet)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(CoLinkPalette.innerPill, in: Capsule())
                    }
                }
                if item.capability == .realtime {
                    Button("导入到语音流") {
                        viewModel.form.speechModel = item.id
                        viewModel.voiceChoice = .webrtcRealtime
                        viewModel.feedback = ModelConfigViewModel.Feedback(text: "已导入 \(item.id) 到实时语音通道", isPositive: true)
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Color.lightSea, in: Capsule())
                }
                Spacer()
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(CoLinkPalette.innerPill.opacity(0.62), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
    }

    private func importStatusBadge(for item: DiscoveredModel) -> some View {
        let tint: Color = {
            if item.capability == .realtime { return CoLinkPalette.mint }
            if DiscoveredModel.isSpeechASR(item.id) { return Color.purple }
            switch item.capability {
            case .realtime: return CoLinkPalette.mint
            case .vision: return Color.accentBlue
            case .general: return Color.silver
            case .textOnly: return Color.quiet.opacity(0.75)
            }
        }()
        return Text(item.importBadgeText)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.15), in: Capsule())
    }

    private func labeledField<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.quiet)
                .frame(width: 62, alignment: .leading)
            RecessedFieldShell { content() }
        }
    }

    private var activeStatusBanner: (text: String, isPositive: Bool)? {
        if let feedback = viewModel.feedback {
            return (feedback.text, feedback.isPositive)
        }
        if !state.notice.isEmpty {
            return (state.notice, state.notice.contains("成功"))
        }
        if state.busy || state.listening {
            return ("运行中请先在主面板点击「关闭」后再切换保存配置。", false)
        }
        return nil
    }

    private func selectPrimaryModel(_ item: DiscoveredModel) {
        var p = viewModel.form.activeProvider
        p.model = item.id
        if item.capability == .realtime {
            if !p.apiProtocol.isRealtimeProtocol { p.apiProtocol = .webrtc }
            p.useToolCalls = true
        } else if p.apiProtocol.isRealtimeProtocol {
            let lower = p.baseURL.lowercased()
            p.apiProtocol = (lower.contains("aliyuncs.com") || lower.contains("volces.com") || lower.contains("compatible-mode")) ? .chat : .responses
            p.useToolCalls = true
        }
        viewModel.form.activeProvider = p
    }

    private func addCustomProvider() {
        let trimmedURL = viewModel.customURL.trimmed
        let normalized = (try? Endpoint.normalize(trimmedURL)) ?? trimmedURL
        let name = viewModel.customName.trimmed.isEmpty
            ? (URLComponents(string: normalized)?.host ?? "自定义供应商")
            : viewModel.customName.trimmed
        let custom = ProviderPreset(
            id: "custom-" + UUID().uuidString.prefix(8).lowercased(),
            name: name,
            baseURL: normalized,
            apiProtocol: .chat,
            model: "",
            fallbackModel: "",
            useToolCalls: true,
            thinking: .providerDefault,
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
            try state.save(viewModel.form, key: viewModel.apiKeyInput, speechKey: sKey, arkKey: aKey)
            viewModel.syncSavedForm(from: state)
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已保存双通道配置", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func fetchBrainCatalog() {
        guard !viewModel.fetchingModels else { return }
        viewModel.fetchingModels = true
        let endpoint = viewModel.form.activeEndpoint
        viewModel.catalogStatus = "正在拉取模型列表…"
        let typedKey = viewModel.apiKeyInput.trimmed
        Task {
            defer { viewModel.fetchingModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.key(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredModels = list
                let importable = list.filter { $0.capability.supportsVision }.count
                viewModel.catalogStatus = "已获取 \(list.count) 个模型（\(importable) 个带 ✓ 可导入视觉/实时标记）"
            } catch {
                viewModel.catalogStatus = error.localizedDescription.redacted
            }
        }
    }

    private func fetchSpeechCatalog() {
        guard !viewModel.fetchingSpeechModels else { return }
        viewModel.fetchingSpeechModels = true
        let endpoint = activeSpeechEndpoint
        viewModel.speechCatalogStatus = "正在拉取实时语音模型…"
        let typedKey = viewModel.speechKeyInput.trimmed
        Task {
            defer { viewModel.fetchingSpeechModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.speechKey(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredSpeechModels = list
                let rtcCount = list.filter { $0.capability == .realtime }.count
                viewModel.speechCatalogStatus = "已找到 \(rtcCount) 个可导入的实时音视频模型"
            } catch {
                viewModel.speechCatalogStatus = error.localizedDescription.redacted
            }
        }
    }
}

// MARK: - Permission Guide View

struct PermissionGuideView: View {
    @ObservedObject var state: Session
    @ViewState private var accessibilityGranted = AXIsProcessTrusted()
    @ViewState private var screenCaptureGranted = CGPreflightScreenCaptureAccess()
    @ViewState private var microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    @ViewState private var speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized

    private let refreshTimer = Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()

    private var grantedCount: Int {
        [accessibilityGranted, screenCaptureGranted, microphoneGranted, speechGranted].filter { $0 }.count
    }

    private var allGranted: Bool { grantedCount == 4 }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("系统权限就绪度")
                                .font(.system(size: 12.5, weight: .bold))
                            Spacer()
                            Text("\(grantedCount) / 4 已授权")
                                .font(.system(size: 12, weight: .bold))
                                .foregroundStyle(CoLinkPalette.mint)
                        }
                        HStack(spacing: 5) {
                            ForEach(0..<4, id: \.self) { idx in
                                Capsule()
                                    .fill(idx < grantedCount ? CoLinkPalette.mint : CoLinkPalette.segmentTrack)
                                    .frame(height: 5.5)
                            }
                        }
                    }
                    .padding(13)
                    .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                    VStack(alignment: .leading, spacing: 11) {
                        permissionRow(
                            symbol: "cursorarrow.click.2",
                            title: "辅助功能",
                            detail: "优先读取 AX 无障碍树并驱动常驻指针精准点击",
                            granted: accessibilityGranted,
                            category: "Accessibility"
                        )
                        Divider().opacity(0.5)
                        permissionRow(
                            symbol: "rectangle.dashed.badge.record",
                            title: "屏幕录制",
                            detail: "全桌面画面观察（自动排除自身胶囊）",
                            granted: screenCaptureGranted,
                            category: "ScreenCapture"
                        )
                        Divider().opacity(0.5)
                        permissionRow(
                            symbol: "mic.fill",
                            title: "麦克风",
                            detail: "硬件级扬声器回声消除 + 语音指令对话",
                            granted: microphoneGranted,
                            category: "Microphone"
                        )
                        Divider().opacity(0.5)
                        permissionRow(
                            symbol: "waveform",
                            title: "语音识别",
                            detail: "macOS 本机免密钥听写通道所需",
                            granted: speechGranted,
                            category: "SpeechRecognition"
                        )
                    }
                    .padding(13)
                    .background(CoLinkPalette.cardFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            }

            Divider().opacity(0.55)

            HStack {
                Text(allGranted ? "全部权限已就绪。" : "开启权限后将自动刷新状态。")
                    .font(.system(size: 11))
                    .foregroundStyle(allGranted ? CoLinkPalette.mint : Color.quiet)
                Spacer()
                Button("重新检测") { refreshStatuses() }
                    .buttonStyle(Soft(emphasis: true))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
        }
        .onAppear { refreshStatuses() }
        .onReceive(refreshTimer) { _ in refreshStatuses() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatuses()
        }
    }

    private func permissionRow(symbol: String, title: String, detail: String, granted: Bool, category: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(granted ? CoLinkPalette.mint : Color.quiet)
                .frame(width: 30, height: 30)
                .background(CoLinkPalette.innerPill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 1.5) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(Color.quiet).lineLimit(2)
            }

            Spacer(minLength: 4)

            if granted {
                Text("已授权")
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(Color(rgb: 0x0E1517))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(CoLinkPalette.mint, in: Capsule())
            } else {
                Button("去授权") { state.request(category) }
                    .buttonStyle(Soft(emphasis: true))
            }
        }
    }

    private func refreshStatuses() {
        state.permissions()
        accessibilityGranted = AXIsProcessTrusted()
        screenCaptureGranted = CGPreflightScreenCaptureAccess()
        microphoneGranted = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        speechGranted = SFSpeechRecognizer.authorizationStatus() == .authorized
    }
}
