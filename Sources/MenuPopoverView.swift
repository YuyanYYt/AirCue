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

    var symbol: String {
        switch self {
        case .modelConfig: return "slider.horizontal.2.square"
        case .permissions: return "checkmark.shield"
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

@MainActor
final class ModelConfigViewModel: ObservableObject {
    struct Feedback: Equatable {
        let text: String
        let isPositive: Bool
    }

    @Published var form = Preferences()
    @Published var hasLoadedFromSession = false
    @Published var apiKeyInput = ""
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
        keyRefreshToken += 1
    }
}

struct MenuPopoverView: View {
    @ObservedObject var state: Session
    @StateObject private var modelConfigVM = ModelConfigViewModel()
    @ViewState private var selectedTab: PopoverTab = .modelConfig
    @ViewState private var quickPrompt = ""

    private var needsPermissionsAttention: Bool {
        !AXIsProcessTrusted() || !CGPreflightScreenCaptureAccess()
    }

    private var heroHeadline: String {
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if state.listening {
            return "顶置对话胶囊 · 正在聆听"
        }
        return "顶置对话胶囊已就绪"
    }

    private var heroSubtitle: String {
        let live = state.heard.trimmed
        if state.listening && !live.isEmpty && state.heardAt >= state.finishedAt {
            return "“\(live)”"
        }
        let reply = state.bubbleReply.trimmed
        if !reply.isEmpty {
            return reply
        }
        return "随时开口对话问答，或跨应用操控整个桌面 (⌥S)"
    }

    private var liveAudioLevel: CGFloat {
        state.prefs.apiProtocol == .webrtc ? state.webrtcLevel : state.voice.level
    }

    var body: some View {
        ZStack {
            FrostedGlassBackground(
                material: .popover,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )

            // Subtle ambient top aurora sheen (restrained & refined)
            if !state.reduceTransparency {
                VStack(spacing: 0) {
                    RadialGradient(
                        colors: [
                            Color.accentBlue.opacity(0.16),
                            Color(rgb: 0x38BDF8).opacity(0.06),
                            Color.clear
                        ],
                        center: .topLeading,
                        startRadius: 10,
                        endRadius: 260
                    )
                    .frame(height: 170)
                    Spacer()
                }
                .allowsHitTesting(false)
            }

            VStack(spacing: 0) {
                // 1. Brand & Sculpted Glass Tab Bar
                HStack(spacing: 10) {
                    HStack(spacing: 7) {
                        AirCueMark(size: 24)
                        Text("AirCue")
                            .font(.system(size: 13.5, weight: .bold, design: .rounded))
                        Text(state.prefs.apiProtocol.shortTitle)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.accentBlue)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.lightSea, in: Capsule())
                    }

                    Spacer(minLength: 6)

                    // Sculpted 2-Tab Glass Pill Switcher
                    HStack(spacing: 3) {
                        ForEach(PopoverTab.allCases) { tab in
                            let isSelected = selectedTab == tab
                            Button {
                                selectTab(tab)
                            } label: {
                                HStack(spacing: 4.5) {
                                    Image(systemName: tab.symbol)
                                        .font(.system(size: 10.5, weight: .semibold))
                                    Text(tab.title)
                                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                    if tab == .permissions && needsPermissionsAttention {
                                        Circle()
                                            .fill(Color.orange)
                                            .frame(width: 5.5, height: 5.5)
                                    }
                                }
                                .foregroundStyle(isSelected ? Color.ink : Color.quiet)
                                .padding(.horizontal, 10)
                                .frame(height: 25)
                                .background(
                                    Group {
                                        if isSelected {
                                            Capsule()
                                                .fill(Color.tile)
                                                .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                                        }
                                    }
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(3)
                    .background(Color.pane.opacity(0.75), in: Capsule())
                    .overlay(Capsule().stroke(Color.rule, lineWidth: 0.75))
                }
                .padding(.horizontal, 14)
                .padding(.top, 11)
                .padding(.bottom, 9)

                // 2. Conversational Capsule Companion Hero Stage
                VStack(spacing: 9) {
                    HStack(spacing: 10) {
                        Button {
                            state.startVoice(global: true)
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(
                                        state.listening
                                        ? LinearGradient(colors: [Color(rgb: 0x38BDF8), Color.accentBlue], startPoint: .topLeading, endPoint: .bottomTrailing)
                                        : LinearGradient(colors: [Color.white.opacity(0.16), Color.white.opacity(0.06)], startPoint: .topLeading, endPoint: .bottomTrailing)
                                    )
                                    .frame(width: 38, height: 38)
                                    .overlay(
                                        Circle().stroke(Color.white.opacity(state.listening ? 0.38 : 0.16), lineWidth: 0.85)
                                    )
                                    .shadow(color: (state.listening ? Color(rgb: 0x38BDF8) : Color.black).opacity(0.28), radius: 7, y: 2)

                                if state.listening {
                                    HStack(spacing: 2.1) {
                                        ForEach(0..<4, id: \.self) { idx in
                                            let ratio = [0.48, 0.90, 1.0, 0.62][idx]
                                            Capsule()
                                                .fill(Color.white)
                                                .frame(width: 2.3, height: 5 + (5 + 11 * liveAudioLevel) * ratio)
                                        }
                                    }
                                    .animation(state.reduceMotion ? nil : .linear(duration: 0.09), value: liveAudioLevel)
                                } else {
                                    Image(systemName: "mic.fill")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .help(state.listening ? "暂停语音聆听" : "开启顶置对话胶囊")

                        VStack(alignment: .leading, spacing: 2.5) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(state.busy ? Color(rgb: 0x38BDF8) : (state.listening ? Color(rgb: 0x34D399) : Color.white.opacity(0.45)))
                                    .frame(width: 6, height: 6)
                                Text(heroHeadline)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            Text(heroSubtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.white.opacity(0.72))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            if state.listening || state.busy {
                                state.stop()
                            } else {
                                state.startVoice(global: true)
                            }
                        } label: {
                            HStack(spacing: 4.5) {
                                Image(systemName: (state.listening || state.busy) ? "stop.fill" : "waveform")
                                    .font(.system(size: 10, weight: .bold))
                                Text((state.listening || state.busy) ? "停止" : "开启胶囊")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 11)
                            .frame(height: 28)
                            .background {
                                if state.listening || state.busy {
                                    Capsule().fill(LinearGradient(colors: [Color(rgb: 0xEF4444), Color(rgb: 0xDC2626)], startPoint: .top, endPoint: .bottom))
                                } else {
                                    Capsule().fill(LinearGradient(colors: [Color(rgb: 0x38BDF8), Color.accentBlue], startPoint: .topLeading, endPoint: .bottomTrailing))
                                }
                            }
                            .overlay(Capsule().stroke(Color.white.opacity(0.24), lineWidth: 0.7))
                        }
                        .buttonStyle(.plain)
                    }

                    // Quick inline dialogue / desktop command input pill
                    HStack(spacing: 7) {
                        Image(systemName: "bubble.left.and.sparkles.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(rgb: 0x7DD3FC))

                        TextField("直接打字与对话胶囊交流，或下达桌面指令…", text: $quickPrompt)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white)
                            .onSubmit { submitQuickPrompt() }

                        if !quickPrompt.trimmed.isEmpty {
                            Button {
                                submitQuickPrompt()
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color(rgb: 0x38BDF8))
                            }
                            .buttonStyle(.plain)
                        } else {
                            Text("⌥Space")
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(Color.white.opacity(0.42))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1.5)
                                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 29)
                    .background(Color.white.opacity(0.08), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.7))
                }
                .padding(11)
                .background {
                    ZStack {
                        LinearGradient(
                            colors: [Color(rgb: 0x151923), Color(rgb: 0x0E1016)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                        RadialGradient(
                            colors: [
                                Color.accentBlue.opacity(state.listening ? 0.28 : 0.14),
                                Color.clear
                            ],
                            center: .topTrailing,
                            startRadius: 4,
                            endRadius: 160
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 15, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0.07)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                )
                .shadow(color: Color.black.opacity(0.14), radius: 8, y: 3)
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                if !state.flash.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.orange)
                        Text(state.flash)
                            .font(.system(size: 11))
                            .lineLimit(2)
                        Spacer()
                        Button {
                            state.flash = ""
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.quiet)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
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
        .frame(width: 408, height: 512)
        .foregroundStyle(Color.ink)
        .tint(Color.accentBlue)
        .onAppear {
            selectedTab = PopoverTab(page: state.page)
            modelConfigVM.loadIfNeeded(from: state)
            state.permissions()
        }
        .onDisappear {
            modelConfigVM.apiKeyInput = ""
        }
        .onChange(of: state.page) { _, nextPage in
            let mapped = PopoverTab(page: nextPage)
            if selectedTab != mapped {
                selectedTab = mapped
            }
        }
    }

    private func selectTab(_ next: PopoverTab) {
        selectedTab = next
        if state.page != next.sessionPage {
            state.page = next.sessionPage
        }
        if next == .permissions {
            state.permissions()
        }
    }

    private func submitQuickPrompt() {
        let text = quickPrompt.trimmed
        guard !text.isEmpty else { return }
        quickPrompt = ""
        state.onHideMain?()
        state.onHUD?()
        if state.busy || state.pending != nil {
            state.steerFromLauncher(text)
        } else {
            state.instruction = text
            state.start()
        }
    }
}

struct ModelConfigView: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel

    private var activeHasKey: Bool {
        _ = viewModel.keyRefreshToken
        return Vault.configured(viewModel.form.activeEndpoint)
    }

    private var isLocalEndpoint: Bool {
        Endpoint.isLocal(viewModel.form.activeEndpoint)
    }

    private var filteredModels: [DiscoveredModel] {
        ModelCatalogClient.filter(viewModel.modelQuery, capability: viewModel.capabilityFilter, in: viewModel.discoveredModels)
    }

    private var protocolSubtitle: String {
        switch viewModel.form.activeProvider.apiProtocol {
        case .webrtc:
            return "LiveKit H.264 低延迟视频流 + 实时语音双通道"
        case .realtime:
            return "WebSocket 持久双向流式会话（低延迟事件帧）"
        case .responses:
            return "OpenAI Responses 高清多模态视觉与工具调用"
        case .chat:
            return "通用 Chat Completions 高清视觉坐标定位"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    providerSection
                    apiKeySection
                    modelCatalogSection
                    behaviorSection
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 10)
            }

            Divider().opacity(0.6)

            VStack(alignment: .leading, spacing: 7) {
                if let banner = activeStatusBanner {
                    HStack(spacing: 5) {
                        Image(systemName: banner.isPositive ? "checkmark.circle.fill" : "info.circle.fill")
                            .font(.system(size: 11))
                        Text(banner.text)
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(2)
                            .textSelection(.enabled)
                    }
                    .foregroundStyle(banner.isPositive ? Color.accentBlue : Color.orange)
                }

                HStack(spacing: 8) {
                    Button(state.testing ? "测试中…" : "测试连接") {
                        viewModel.feedback = nil
                        state.notice = ""
                        state.test(viewModel.form, key: viewModel.apiKeyInput)
                    }
                    .buttonStyle(Soft(emphasis: true))
                    .disabled(state.testing)

                    Spacer()

                    Button("保存配置") {
                        saveConfiguration()
                    }
                    .buttonStyle(Filled(small: true))
                    .disabled(state.busy || state.listening)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
        .onAppear {
            viewModel.loadIfNeeded(from: state)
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
            return ("对话或任务运行中，停止后可切换并保存主配置。", false)
        }
        return nil
    }

    private var providerSection: some View {
        Card(9, padding: 12) {
            HStack(spacing: 6) {
                SectionTitleBadge(icon: "network", title: "服务商与传输协议")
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
                .foregroundStyle(Color.accentBlue)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.lightSea, in: Capsule())

                if !viewModel.form.activeProvider.builtIn && viewModel.form.providers.count > 1 {
                    Button("删除") {
                        deleteActiveProvider()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.red)
                }
            }

            Picker("供应商", selection: Binding(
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
                    Text("\(preset.name) · \(preset.apiProtocol.shortTitle)").tag(preset.id)
                }
            }
            .labelsHidden()

            if viewModel.isAddingCustom {
                VStack(alignment: .leading, spacing: 6) {
                    RecessedFieldShell {
                        TextField("自定义名称（如 阿里云百炼 / OpenAI）", text: $viewModel.customName)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5))
                    }
                    RecessedFieldShell {
                        TextField("Base URL（如 https://api.openai.com/v1）", text: $viewModel.customURL)
                            .textFieldStyle(.plain)
                            .font(.system(size: 11.5, design: .monospaced))
                    }
                    HStack {
                        Button("取消") { viewModel.isAddingCustom = false }
                            .buttonStyle(Soft())
                        Spacer()
                        Button("添加服务商") { addCustomProvider() }
                            .buttonStyle(Filled(small: true))
                    }
                }
                .padding(9)
                .background(Color.pane.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !viewModel.form.activeProvider.builtIn {
                HStack(spacing: 8) {
                    Text("名称")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                        .frame(width: 54, alignment: .leading)
                    RecessedFieldShell {
                        TextField("服务商名称", text: Binding(
                            get: { viewModel.form.activeProvider.name },
                            set: { var p = viewModel.form.activeProvider; p.name = $0; viewModel.form.activeProvider = p }
                        ))
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5))
                    }
                }
            }

            HStack(spacing: 8) {
                Text("接口地址")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 54, alignment: .leading)
                RecessedFieldShell {
                    TextField("https://.../v1", text: Binding(
                        get: { viewModel.form.activeProvider.baseURL },
                        set: {
                            var p = viewModel.form.activeProvider
                            p.baseURL = $0
                            if $0.lowercased().contains("aliyuncs.com"),
                               viewModel.form.bailianSpeechEndpoint.trimmed.isEmpty || viewModel.form.bailianSpeechEndpoint.lowercased().contains("aliyuncs.com") {
                                viewModel.form.bailianSpeechEndpoint = $0
                            }
                            viewModel.form.activeProvider = p
                            viewModel.feedback = nil
                            state.notice = ""
                            viewModel.keyRefreshToken += 1
                        }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                }
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    ForEach(APIProtocol.allCases) { proto in
                        let active = viewModel.form.activeProvider.apiProtocol == proto
                        Button {
                            var p = viewModel.form.activeProvider
                            p.apiProtocol = proto
                            if proto.isRealtimeProtocol { p.useToolCalls = true }
                            viewModel.form.activeProvider = p
                            viewModel.feedback = nil
                            state.notice = ""
                        } label: {
                            Text(proto.shortTitle)
                                .font(.system(size: 11, weight: active ? .semibold : .medium))
                                .foregroundStyle(active ? .white : Color.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: 25)
                                .background(
                                    Group {
                                        if active {
                                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                                .fill(Color.accentBlue)
                                        }
                                    }
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(Color.pane.opacity(0.72), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.rule, lineWidth: 0.7))

                Text(protocolSubtitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .lineLimit(1)
            }
        }
    }

    private var apiKeySection: some View {
        Card(8, padding: 12) {
            HStack(spacing: 6) {
                SectionTitleBadge(icon: "key.fill", title: "API 密钥")
                Spacer()
                Text(keyBadgeText)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(activeHasKey ? Color.accentBlue : Color.orange)
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 2.5)
                    .background((activeHasKey ? Color.accentBlue : Color.orange).opacity(0.13), in: Capsule())
            }

            RecessedFieldShell {
                SecureField(activeHasKey ? "已保存在本机 (0600 免弹窗)，输入新密钥可覆盖…" : "粘贴当前服务商 API Key…", text: $viewModel.apiKeyInput)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11.5))
            }

            HStack(spacing: 8) {
                Button("保存密钥") {
                    saveKeyOnly()
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.apiKeyInput.trimmed.isEmpty)

                if activeHasKey && !isLocalEndpoint {
                    Button("清除密钥") {
                        state.notice = ""
                        state.clearKey(for: viewModel.form.activeEndpoint)
                        viewModel.apiKeyInput = ""
                        viewModel.keyRefreshToken += 1
                        viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除当前服务商密钥", isPositive: true)
                    }
                    .buttonStyle(Soft())
                }

                Spacer()
            }
        }
    }

    private var keyBadgeText: String {
        if isLocalEndpoint && !Vault.configured(viewModel.form.activeEndpoint) {
            return "本地免密钥"
        }
        return activeHasKey ? "已安全保存 · 0600" : "未配置密钥"
    }

    private var modelCatalogSection: some View {
        Card(8, padding: 12) {
            HStack(spacing: 6) {
                SectionTitleBadge(icon: "cpu.fill", title: "模型路由与搜索")
                Spacer()
                Button(viewModel.fetchingModels ? "拉取中…" : "拉取模型目录") {
                    fetchCatalog()
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingModels)
            }

            HStack(spacing: 8) {
                Text("主力模型")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 54, alignment: .leading)

                RecessedFieldShell {
                    HStack(spacing: 4) {
                        TextField("输入或从下方目录一键选用", text: Binding(
                            get: { viewModel.form.activeProvider.model },
                            set: {
                                var p = viewModel.form.activeProvider
                                p.model = $0
                                viewModel.form.activeProvider = p
                                viewModel.feedback = nil
                                state.notice = ""
                            }
                        ))
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))

                        if !viewModel.discoveredModels.isEmpty {
                            Menu {
                                ForEach(viewModel.discoveredModels) { item in
                                    Button("\(item.id) [\(item.capability.badge)]") {
                                        selectPrimaryModel(item)
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color.accentBlue)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Text("备选模型")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 54, alignment: .leading)

                RecessedFieldShell {
                    HStack(spacing: 4) {
                        TextField("可选（精细定位或兜底模型）", text: Binding(
                            get: { viewModel.form.activeProvider.fallbackModel },
                            set: { var p = viewModel.form.activeProvider; p.fallbackModel = $0; viewModel.form.activeProvider = p }
                        ))
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, design: .monospaced))

                        if !viewModel.discoveredModels.isEmpty {
                            Menu {
                                Button("不设置备选") {
                                    var p = viewModel.form.activeProvider
                                    p.fallbackModel = ""
                                    viewModel.form.activeProvider = p
                                }
                                Divider()
                                ForEach(viewModel.discoveredModels) { item in
                                    Button("\(item.id) [\(item.capability.badge)]") {
                                        var p = viewModel.form.activeProvider
                                        p.fallbackModel = item.id
                                        viewModel.form.activeProvider = p
                                    }
                                }
                            } label: {
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(Color.quiet)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    }
                }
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
                        HStack(spacing: 5) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 10.5))
                                .foregroundStyle(Color.quiet)
                            TextField("筛选模型名称…", text: $viewModel.modelQuery)
                                .textFieldStyle(.plain)
                                .font(.system(size: 11))
                        }
                    }

                    Picker("", selection: $viewModel.capabilityFilter) {
                        ForEach(ModelCapabilityFilter.allCases) { f in
                            Text(f.title).tag(f)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 84)
                }

                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(filteredModels) { item in
                            let isPrimary = viewModel.form.model == item.id
                            let isFallback = viewModel.form.fallbackModel == item.id
                            HStack(spacing: 6) {
                                Text(item.id)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                capabilityBadge(item.capability)
                                Spacer(minLength: 4)
                                Button(isPrimary ? "主力中" : "设为主力") {
                                    selectPrimaryModel(item)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(isPrimary ? .white : Color.accentBlue)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2.5)
                                .background(isPrimary ? Color.accentBlue : Color.lightSea, in: Capsule())

                                Button(isFallback ? "已备选" : "备选") {
                                    var p = viewModel.form.activeProvider
                                    p.fallbackModel = item.id
                                    viewModel.form.activeProvider = p
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(isFallback ? Color.accentBlue : Color.quiet)
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 2)
                                .background(Color.pane.opacity(0.7), in: Capsule())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(Color.pane.opacity(0.55), in: RoundedRectangle(cornerRadius: 7.5, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 126)
            }
        }
    }

    private var behaviorSection: some View {
        Card(9, padding: 12) {
            SectionTitleBadge(icon: "waveform.badge.magnifyingglass", title: "对话与执行偏好")

            HStack {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("边说边执行（流式抢跑）")
                        .font(.system(size: 12, weight: .medium))
                    Text("语音停顿前即可提前热启动动作，全程静默气泡反馈")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                }
                Spacer()
                Toggle("", isOn: $viewModel.form.speakWhileExecuting)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            HStack {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text("引导模式（只标不点）")
                        .font(.system(size: 12, weight: .medium))
                    Text("在屏幕目标位置高亮框选指引，不自动代点鼠标")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                }
                Spacer()
                Toggle("", isOn: $viewModel.form.guideMode)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            HStack(spacing: 8) {
                Text("推理思考档位")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Picker("思考档位", selection: Binding(
                    get: { viewModel.form.activeProvider.thinking },
                    set: { mode in
                        var p = viewModel.form.activeProvider
                        p.thinking = mode
                        viewModel.form.activeProvider = p
                    }
                )) {
                    ForEach(ThinkingMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 126)
            }
        }
    }

    private func capabilityBadge(_ cap: DiscoveredModel.Capability) -> some View {
        let label: String = {
            switch cap {
            case .realtime: return "实时流"
            case .vision: return "视觉"
            case .general: return "通用"
            case .textOnly: return "文本"
            }
        }()
        let tint: Color = {
            switch cap {
            case .realtime: return Color(rgb: 0x0EA5E9)
            case .vision: return .accentBlue
            case .general: return .silver
            case .textOnly: return .quiet
            }
        }()
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.15), in: Capsule())
    }

    private func selectPrimaryModel(_ item: DiscoveredModel) {
        var p = viewModel.form.activeProvider
        p.model = item.id
        if item.capability == .realtime {
            if !p.apiProtocol.isRealtimeProtocol { p.apiProtocol = .webrtc }
            p.useToolCalls = true
        } else if p.apiProtocol.isRealtimeProtocol {
            p.apiProtocol = .responses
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

    private func saveKeyOnly() {
        let trimmed = viewModel.apiKeyInput.trimmed
        guard !trimmed.isEmpty else { return }
        state.notice = ""
        do {
            let normalized = try Endpoint.normalize(viewModel.form.activeEndpoint)
            try Vault.put(trimmed, for: normalized)
            if !state.busy && !state.listening {
                var p = viewModel.form.activeProvider
                p.baseURL = normalized
                viewModel.form.activeProvider = p
                try? state.save(viewModel.form, key: "")
            }
            viewModel.apiKeyInput = ""
            viewModel.keyRefreshToken += 1
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已安全保存 (0600)", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func saveConfiguration() {
        state.notice = ""
        do {
            try state.save(viewModel.form, key: viewModel.apiKeyInput)
            viewModel.syncSavedForm(from: state)
            viewModel.feedback = ModelConfigViewModel.Feedback(text: "已保存配置", isPositive: true)
        } catch {
            viewModel.feedback = ModelConfigViewModel.Feedback(text: error.localizedDescription.redacted, isPositive: false)
        }
    }

    private func fetchCatalog() {
        guard !viewModel.fetchingModels else { return }
        viewModel.fetchingModels = true
        let endpoint = viewModel.form.activeEndpoint
        let normalized = (try? Endpoint.normalize(endpoint)) ?? endpoint
        viewModel.catalogStatus = "正在拉取 \(normalized)/models …"
        let typedKey = viewModel.apiKeyInput.trimmed
        Task {
            defer { viewModel.fetchingModels = false }
            do {
                let effectiveKey = typedKey.isEmpty ? ((try? Vault.key(for: endpoint)) ?? "") : typedKey
                let list = try await ModelCatalogClient.fetch(baseURL: endpoint, key: effectiveKey)
                viewModel.discoveredModels = list
                let visionCount = list.filter { $0.capability.supportsVision }.count
                viewModel.catalogStatus = "已获取 \(list.count) 个模型（含 \(visionCount) 个视觉/实时流模型）"
            } catch {
                viewModel.catalogStatus = error.localizedDescription.redacted
            }
        }
    }
}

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

    private var allGranted: Bool {
        grantedCount == 4
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    // Readiness Progress Banner
                    Card(8, padding: 12) {
                        HStack {
                            SectionTitleBadge(
                                icon: allGranted ? "checkmark.seal.fill" : "shield.lefthalf.filled",
                                title: "桌面级权限就绪度",
                                tint: allGranted ? Color(rgb: 0x10B981) : .accentBlue
                            )
                            Spacer()
                            Text("\(grantedCount) / 4 已就绪")
                                .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(allGranted ? Color(rgb: 0x10B981) : Color.accentBlue)
                        }

                        HStack(spacing: 5) {
                            ForEach(0..<4, id: \.self) { idx in
                                Capsule()
                                    .fill(idx < grantedCount ? (allGranted ? Color(rgb: 0x10B981) : Color.accentBlue) : Color.pane)
                                    .frame(height: 5)
                            }
                        }
                    }

                    Card(10, padding: 12) {
                        permissionRow(
                            symbol: "cursorarrow.click.2",
                            title: "辅助功能",
                            detail: "驱动桌面级黑圆润常驻指针点击、滚动与键盘快捷键",
                            granted: accessibilityGranted,
                            category: "Accessibility"
                        )
                        Divider().opacity(0.6)
                        permissionRow(
                            symbol: "rectangle.dashed.badge.record",
                            title: "屏幕录制",
                            detail: "全桌面实时视觉流采集（自动隐去自身胶囊与面板）",
                            granted: screenCaptureGranted,
                            category: "ScreenCapture"
                        )
                        Divider().opacity(0.6)
                        permissionRow(
                            symbol: "mic.fill",
                            title: "麦克风",
                            detail: "开启顶置对话胶囊实时语音交流与随时打断",
                            granted: microphoneGranted,
                            category: "Microphone"
                        )
                        Divider().opacity(0.6)
                        permissionRow(
                            symbol: "waveform.badge.mic",
                            title: "语音识别",
                            detail: "本机低延迟流式语音转写辅助",
                            granted: speechGranted,
                            category: "SpeechRecognition"
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 2)
                .padding(.bottom, 10)
            }

            Divider().opacity(0.6)

            HStack(spacing: 8) {
                Text(allGranted ? "全部核心权限已就绪，可自由对话与操控。" : "系统设置开启权限后将自动同步状态。")
                    .font(.system(size: 11))
                    .foregroundStyle(allGranted ? Color(rgb: 0x10B981) : Color.quiet)
                    .lineLimit(1)
                Spacer()
                Button("重新检测") {
                    refreshStatuses()
                }
                .buttonStyle(Soft(emphasis: true))
            }
            .padding(.horizontal, 14)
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
                .foregroundStyle(granted ? Color(rgb: 0x10B981) : Color.accentBlue)
                .frame(width: 32, height: 32)
                .background((granted ? Color(rgb: 0x10B981) : Color.accentBlue).opacity(0.13), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            if granted {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 11.5))
                    Text("已就绪")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(Color(rgb: 0x10B981))
                .padding(.horizontal, 8)
                .padding(.vertical, 3.5)
                .background(Color(rgb: 0x10B981).opacity(0.12), in: Capsule())
            } else {
                Button("去授权") {
                    state.request(category)
                }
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
