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

    private var statusLabel: String {
        if state.busy { return "执行中" }
        if state.listening { return "聆听中" }
        return "待机"
    }

    private var statusColor: Color {
        if state.busy { return .accentBlue }
        if state.listening { return .green }
        return .silver
    }

    var body: some View {
        ZStack {
            FrostedGlassBackground(
                material: .popover,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )

            VStack(spacing: 0) {
                // Compact Header (~48pt)
                HStack(spacing: 8) {
                    AirCueMark(size: 22)

                    Picker("", selection: Binding(
                        get: { selectedTab },
                        set: { next in
                            selectedTab = next
                            if state.page != next.sessionPage {
                                state.page = next.sessionPage
                            }
                            if next == .permissions {
                                state.permissions()
                            }
                        }
                    )) {
                        ForEach(PopoverTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 158)

                    Spacer(minLength: 4)

                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 6, height: 6)
                        Text(statusLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.quiet)
                    }
                    .help("当前运行状态")

                    Button {
                        state.startVoice(global: true)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: state.listening ? "stop.fill" : "mic.fill")
                                .font(.system(size: 10, weight: .semibold))
                            Text(state.listening ? "停止语音" : "开启语音")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .frame(height: 26)
                        .background(state.listening ? Color.red.opacity(0.9) : Color.accentBlue, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help(state.listening ? "停止语音聆听" : "开启全局语音聆听")
                }
                .padding(.horizontal, 12)
                .frame(height: 46)

                Divider()

                if !state.flash.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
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
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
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
        .frame(width: 380, height: 470)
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

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    providerSection
                    apiKeySection
                    modelCatalogSection
                    behaviorSection
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if let banner = activeStatusBanner {
                    Text(banner.text)
                        .font(.system(size: 11))
                        .foregroundStyle(banner.isPositive ? Color.accentBlue : Color.orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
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
            .padding(.horizontal, 12)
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
            return ("任务或语音运行中，部分配置需停止后保存。", false)
        }
        return nil
    }

    private var providerSection: some View {
        Card(8, padding: 11) {
            HStack(spacing: 6) {
                Text("供应商").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("+ 新增自定义") {
                    viewModel.isAddingCustom.toggle()
                    if viewModel.isAddingCustom {
                        viewModel.customName = ""
                        viewModel.customURL = "https://api.openai.com/v1"
                    }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.accentBlue)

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
                    Text("\(preset.name) (\(preset.apiProtocol.shortTitle))").tag(preset.id)
                }
            }
            .labelsHidden()

            if viewModel.isAddingCustom {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("自定义名称（如 My OpenAI）", text: $viewModel.customName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    TextField("Base URL（如 https://api.openai.com/v1）", text: $viewModel.customURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                    HStack {
                        Button("取消") { viewModel.isAddingCustom = false }
                            .buttonStyle(Soft())
                        Spacer()
                        Button("添加") { addCustomProvider() }
                            .buttonStyle(Filled(small: true))
                    }
                }
                .padding(8)
                .background(Color.pane.opacity(0.65), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            if !viewModel.form.activeProvider.builtIn {
                HStack(spacing: 6) {
                    Text("名称")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.quiet)
                        .frame(width: 56, alignment: .leading)
                    TextField("供应商名称", text: Binding(
                        get: { viewModel.form.activeProvider.name },
                        set: { var p = viewModel.form.activeProvider; p.name = $0; viewModel.form.activeProvider = p }
                    ))
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
                }
            }

            HStack(spacing: 6) {
                Text("Base URL")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 56, alignment: .leading)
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
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))
            }

            HStack(spacing: 6) {
                Text("协议")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 56, alignment: .leading)
                Picker("接口协议", selection: Binding(
                    get: { viewModel.form.activeProvider.apiProtocol },
                    set: { proto in
                        var p = viewModel.form.activeProvider
                        p.apiProtocol = proto
                        if proto.isRealtimeProtocol { p.useToolCalls = true }
                        viewModel.form.activeProvider = p
                        viewModel.feedback = nil
                        state.notice = ""
                    }
                )) {
                    ForEach(APIProtocol.allCases) { proto in
                        Text(proto.shortTitle).tag(proto)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
        }
    }

    private var apiKeySection: some View {
        Card(8, padding: 11) {
            HStack(spacing: 6) {
                Text("API Key").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(keyBadgeText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(activeHasKey ? Color.accentBlue : Color.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((activeHasKey ? Color.accentBlue : Color.orange).opacity(0.12), in: Capsule())
            }

            SecureField(activeHasKey ? "已保存在本机 (0600)，输入新密钥可覆盖" : "输入当前供应商 API Key", text: $viewModel.apiKeyInput)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5))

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
                        viewModel.feedback = ModelConfigViewModel.Feedback(text: "已清除当前供应商密钥", isPositive: true)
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
        return activeHasKey ? "已安全保存 (0600)" : "未保存密钥"
    }

    private var modelCatalogSection: some View {
        Card(8, padding: 11) {
            HStack(spacing: 6) {
                Text("模型选择").font(.system(size: 12, weight: .semibold))
                Spacer()
                Button(viewModel.fetchingModels ? "刷新中…" : "刷新模型列表") {
                    fetchCatalog()
                }
                .buttonStyle(Soft(emphasis: true))
                .disabled(viewModel.fetchingModels)
            }

            HStack(spacing: 6) {
                Text("主模型")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 56, alignment: .leading)
                TextField("输入或从下方目录选择", text: Binding(
                    get: { viewModel.form.activeProvider.model },
                    set: {
                        var p = viewModel.form.activeProvider
                        p.model = $0
                        viewModel.form.activeProvider = p
                        viewModel.feedback = nil
                        state.notice = ""
                    }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))

                if !viewModel.discoveredModels.isEmpty {
                    Menu {
                        ForEach(viewModel.discoveredModels) { item in
                            Button("\(item.id) [\(item.capability.badge)]") {
                                selectPrimaryModel(item)
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.accentBlue)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            HStack(spacing: 6) {
                Text("备选模型")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 56, alignment: .leading)
                TextField("可选（失败/卡住时升级）", text: Binding(
                    get: { viewModel.form.activeProvider.fallbackModel },
                    set: { var p = viewModel.form.activeProvider; p.fallbackModel = $0; viewModel.form.activeProvider = p }
                ))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 11.5, design: .monospaced))

                if !viewModel.discoveredModels.isEmpty {
                    Menu {
                        Button("无") {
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
                        Image(systemName: "chevron.down.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.quiet)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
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
                    TextField("搜索模型名称…", text: $viewModel.modelQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))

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
                            HStack(spacing: 6) {
                                Text(item.id)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                capabilityBadge(item.capability)
                                Spacer(minLength: 4)
                                Button(viewModel.form.model == item.id ? "当前" : "选用") {
                                    selectPrimaryModel(item)
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(viewModel.form.model == item.id ? Color.accentBlue : Color.ink)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(viewModel.form.model == item.id ? Color.lightSea : Color.tile, in: Capsule())

                                Button("备选") {
                                    var p = viewModel.form.activeProvider
                                    p.fallbackModel = item.id
                                    viewModel.form.activeProvider = p
                                }
                                .buttonStyle(.plain)
                                .font(.system(size: 10.5))
                                .foregroundStyle(viewModel.form.fallbackModel == item.id ? Color.accentBlue : Color.quiet)
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(Color.pane.opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
    }

    private var behaviorSection: some View {
        Card(8, padding: 11) {
            Text("执行与语音").font(.system(size: 12, weight: .semibold))

            Toggle("一边说一边执行", isOn: $viewModel.form.speakWhileExecuting)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))

            HStack(spacing: 6) {
                Text("思考档位")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .frame(width: 56, alignment: .leading)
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
            }

            Toggle("引导模式（只标不点）", isOn: $viewModel.form.guideMode)
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12))
        }
    }

    private func capabilityBadge(_ cap: DiscoveredModel.Capability) -> some View {
        let label: String = {
            switch cap {
            case .realtime: return "实时"
            case .vision: return "视觉"
            case .general: return "通用"
            case .textOnly: return "文本"
            }
        }()
        let tint: Color = {
            switch cap {
            case .realtime, .vision: return .accentBlue
            case .general: return .silver
            case .textOnly: return .quiet
            }
        }()
        return Text(label)
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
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
                viewModel.catalogStatus = "已获取 \(list.count) 个模型（含 \(visionCount) 个视觉/实时）"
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

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Card(10, padding: 12) {
                        permissionRow(
                            symbol: "hand.tap",
                            title: "辅助功能",
                            detail: "控制鼠标点击、输入与读取界面元素",
                            granted: accessibilityGranted,
                            category: "Accessibility"
                        )
                        Divider()
                        permissionRow(
                            symbol: "macwindow",
                            title: "屏幕录制",
                            detail: "获取桌面画面以进行视觉定位与理解",
                            granted: screenCaptureGranted,
                            category: "ScreenCapture"
                        )
                        Divider()
                        permissionRow(
                            symbol: "mic",
                            title: "麦克风",
                            detail: "开启全局语音指令与实时语音交互",
                            granted: microphoneGranted,
                            category: "Microphone"
                        )
                        Divider()
                        permissionRow(
                            symbol: "waveform",
                            title: "语音识别",
                            detail: "本机/系统语音识别权限",
                            granted: speechGranted,
                            category: "SpeechRecognition"
                        )
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }

            Divider()

            HStack(spacing: 8) {
                Text(allGranted ? "全部核心权限已就绪。" : "授权后如系统提示，请重启 AirCue 生效。")
                    .font(.system(size: 11))
                    .foregroundStyle(allGranted ? Color.accentBlue : Color.quiet)
                    .lineLimit(1)
                Spacer()
                Button("重新检测全部权限") {
                    refreshStatuses()
                }
                .buttonStyle(Soft(emphasis: true))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .onAppear { refreshStatuses() }
        .onReceive(refreshTimer) { _ in refreshStatuses() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshStatuses()
        }
    }

    private var allGranted: Bool {
        accessibilityGranted && screenCaptureGranted && microphoneGranted && speechGranted
    }

    private func permissionRow(symbol: String, title: String, detail: String, granted: Bool, category: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 15))
                .foregroundStyle(Color.accentBlue)
                .frame(width: 30, height: 30)
                .background(Color.lightSea, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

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
                Label("已授权", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
            } else {
                Button("授权 / 打开系统设置") {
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
