import SwiftUI
import AppKit

// MARK: - Shared Permission Cards (Used in QuickStart Step 1 & Permissions Page)

struct PermissionItemsListView: View {
    @ObservedObject var state: Session

    private var needsSystemSpeech: Bool {
        !state.prefs.usesWebRTCVoiceSession && state.prefs.speechRoute == .system
    }

    var body: some View {
        VStack(spacing: 10) {
            permissionCard(
                icon: "hand.tap",
                title: "辅助功能",
                requirementLabel: "核心必需",
                purpose: "让 AirCue 可以替你精准点击按钮、输入文字和触发快捷键。",
                impactWhenMissing: "未开启时：将禁止所有自动点击与键盘操控，仅能查看状态或运行内置演练。",
                granted: state.access,
                optional: false,
                settingsKey: "Accessibility"
            )

            permissionCard(
                icon: "macwindow",
                title: "屏幕录制",
                requirementLabel: "核心必需",
                purpose: "读取窗口画面供视觉模型理解。使用云端模型时，画面会发送给所选服务。",
                impactWhenMissing: "未开启时：将禁止所有依赖屏幕画面的理解与桌面定位操作。",
                granted: state.screen,
                optional: false,
                settingsKey: "ScreenCapture"
            )

            permissionCard(
                icon: "mic",
                title: "麦克风",
                requirementLabel: "语音功能必需",
                purpose: "采集你的语音指令，支持持续聆听、快捷键对讲和实时对话。",
                impactWhenMissing: "未开启时：将禁用语音通信，但文字指令和桌面操控仍可正常使用。",
                granted: state.mic,
                optional: false,
                settingsKey: "Microphone"
            )

            permissionCard(
                icon: "waveform",
                title: "系统语音识别",
                requirementLabel: needsSystemSpeech ? "基础模式需要" : "当前方案可选",
                purpose: needsSystemSpeech
                    ? "基础模式使用 macOS 原生中文语音听写，免费且无需额外配置语音 API。"
                    : "你当前启用了独立外部语音服务（\(state.prefs.speechRoute.title)），不强依赖此项系统权限。",
                impactWhenMissing: needsSystemSpeech
                    ? "未开启时：无法使用基础模式的语音输入，但仍可使用文字指令或切换外部 ASR。"
                    : "未开启时：不影响当前已配置的外部语音方案与文字控制。",
                granted: state.speech,
                optional: !needsSystemSpeech,
                settingsKey: "SpeechRecognition"
            )
        }
    }

    private func permissionCard(
        icon: String,
        title: String,
        requirementLabel: String,
        purpose: String,
        impactWhenMissing: String,
        granted: Bool,
        optional: Bool,
        settingsKey: String
    ) -> some View {
        DashboardSurface(
            spacing: 10,
            padding: 15,
            highlightBorder: granted ? Color.readyGreen.opacity(0.28) : nil
        ) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(granted ? Color.readyGreen : Color.accentBlue)
                    .frame(width: 36, height: 36)
                    .background(
                        (granted ? Color.readyGreen.opacity(0.12) : Color.lightSea),
                        in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(title)
                            .font(.system(size: 14, weight: .semibold))
                        Text(requirementLabel)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(optional ? Color.quiet : Color.accentBlue)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background((optional ? Color.pane : Color.lightSea), in: Capsule())
                    }
                    Text(purpose)
                        .font(.system(size: 12))
                        .foregroundStyle(Color.ink.opacity(0.88))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 10)

                if granted {
                    DashboardStatusPill(text: "已授权", icon: "checkmark.circle.fill", tint: .readyGreen)
                } else {
                    HStack(spacing: 8) {
                        DashboardStatusPill(
                            text: optional ? "未开启（可选）" : "未授权",
                            icon: optional ? "minus.circle" : "exclamationmark.circle.fill",
                            tint: optional ? .quiet : .orange
                        )
                        Button("前往系统设置") {
                            state.request(settingsKey)
                        }
                        .buttonStyle(Soft(emphasis: !optional))
                    }
                }
            }

            if !granted {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(optional ? Color.quiet : Color.orange)
                    Text(impactWhenMissing)
                        .font(.system(size: 11.5))
                        .foregroundStyle(optional ? Color.quiet : Color.ink.opacity(0.82))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (optional ? Color.pane.opacity(0.45) : Color.orange.opacity(0.08)),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
            }
        }
    }
}

// MARK: - 5. Dedicated System Permissions Dashboard View

struct PermissionsDashboardView: View {
    @ObservedObject var state: Session
    @ObservedObject var setup: SetupCoordinator

    var body: some View {
        DashboardPageShell(
            title: "系统权限",
            subtitle: "在系统设置中授权，切回配置中心即可查看最新状态"
        ) {
            HStack(spacing: 8) {
                DashboardStatusPill(text: "返回窗口时刷新", icon: "dot.radiowaves.left.and.right", tint: .accentBlue)
                Button {
                    state.permissions()
                } label: {
                    Label("手动重新检查", systemImage: "arrow.clockwise")
                }
                .buttonStyle(Soft(emphasis: true))
            }
        } content: {
            PermissionItemsListView(state: state)

            DashboardSurface(spacing: 8, padding: 14) {
                Label("授权常见问题提示", systemImage: "questionmark.circle")
                    .font(.system(size: 13, weight: .semibold))
                Text("• 如果系统设置里已经勾选了 AirCue 但此处仍显示「未授权」（常见于更新或重新编译应用后），请先取消勾选再重新勾选一次，或点击列表底部的「-」移除旧条目后重新添加。\n• 屏幕录制权限首次开启时，macOS 可能会提示重新打开 AirCue 才能生效。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .lineSpacing(4)
            }
        }
        .onAppear { state.permissions() }
    }
}

// MARK: - Model Scheme Preset Cards (A / B / C / D)

struct ModelSchemePresetGrid: View {
    let selected: ModelSchemePreset
    let onSelect: (ModelSchemePreset) -> Void

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
            spacing: 12
        ) {
            ForEach(ModelSchemePreset.allCases) { scheme in
                let isSelected = selected == scheme
                Button {
                    onSelect(scheme)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Image(systemName: scheme.icon)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(isSelected ? Color.accentBlue : Color.quiet)
                                .frame(width: 28, height: 28)
                                .background(
                                    (isSelected ? Color.lightSea : Color.pane),
                                    in: RoundedRectangle(cornerRadius: 7.5, style: .continuous)
                                )
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text("\(scheme.code) · \(scheme.title)")
                                        .font(.system(size: 13.5, weight: .semibold))
                                        .foregroundStyle(Color.ink)
                                    Text(scheme.badge)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(scheme == .basic ? Color.readyGreen : Color.accentBlue)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background((scheme == .basic ? Color.readyGreen : Color.accentBlue).opacity(0.12), in: Capsule())
                                }
                                Text(scheme.difficulty)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.quiet)
                            }
                            Spacer(minLength: 4)
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(isSelected ? Color.accentBlue : Color.quiet.opacity(0.45))
                        }

                        Divider().opacity(0.5)

                        schemeSpecRow("适用场景", value: scheme.scenario)
                        schemeSpecRow("所需模型", value: scheme.requiredModels)
                        schemeSpecRow("功能差异", value: scheme.capabilitiesDiff)
                        Spacer(minLength: 0)
                    }
                    .padding(13)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(isSelected ? Color.lightSea.opacity(0.45) : Color.pane.opacity(0.35), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(isSelected ? Color.accentBlue.opacity(0.75) : Color.rule, lineWidth: isSelected ? 1.2 : 0.8)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func schemeSpecRow(_ label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Text(label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.quiet)
                .frame(width: 48, alignment: .leading)
            Text(value)
                .font(.system(size: 11))
                .foregroundStyle(Color.ink.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(1.5)
        }
    }
}

// MARK: - Progressive Scheme Configuration Editor (Reuses ModelConfigViewModel)

extension ModelConfigViewModel {
    var setupIssues: [ModelCompatibilityIssue] {
        ModelCompatibilityChecker.inspect(
            form: form, linked: linked, apiKeyInput: apiKeyInput,
            speechKeyInput: speechKeyInput, groundingKeyInput: groundingKeyInput
        )
    }

    var hasBlockingSetupIssue: Bool { setupIssues.contains { $0.severity == .error } }
}

struct ModelSchemeConfigEditor: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel
    let scheme: ModelSchemePreset
    var onSaved: (() -> Void)? = nil
    var onGoToTest: (() -> Void)? = nil

    @ViewState private var clearSlot: ModelSlot?

    private var form: Preferences { viewModel.form }
    private var blocked: Bool { state.busy || state.listening || state.testing }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Compatibility warnings & one-click fixes
            CompatibilityIssuesView(issues: viewModel.setupIssues, onApplyFix: applyQuickFix)

            // Tailored Editor per Scheme
            switch scheme {
            case .basic:
                basicEditor
            case .asrVision:
                asrVisionEditor
            case .realtime:
                realtimeEditor
            case .advanced:
                advancedFullEditor
            }

            // Save & Status Action Bar
            DashboardSurface(spacing: 8, padding: 14) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        if blocked {
                            Label("请先停止正在运行的任务或语音聆听后再保存", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.orange)
                        } else if let fb = viewModel.feedback {
                            Label(fb.text, systemImage: fb.isPositive ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(fb.isPositive ? Color.readyGreen : Color.orange)
                        } else if viewModel.hasChanges {
                            Label("有尚未保存的配置改动（保存后需要重新进行连接检测）", systemImage: "pencil.circle")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.ink)
                        } else {
                            Label("密钥保存在本机凭据文件中，用于向所选服务认证。", systemImage: "lock.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.quiet)
                        }
                    }

                    Spacer(minLength: 8)

                    if viewModel.hasChanges {
                        Button("还原改动") {
                            viewModel.syncSavedForm(from: state)
                        }
                        .buttonStyle(Soft())
                    }

                    if let onGoToTest, state.configured && !viewModel.hasChanges {
                        Button {
                            onGoToTest()
                        } label: {
                            Label("去连接检测", systemImage: "checkmark.shield")
                        }
                        .buttonStyle(Soft(emphasis: true))
                    }

                    Button("保存并启用") {
                        viewModel.apply(to: state)
                        if viewModel.feedback?.isPositive != false {
                            onSaved?()
                        }
                    }
                    .buttonStyle(Filled(small: true))
                    .disabled(blocked || viewModel.hasBlockingSetupIssue)
                    .opacity((blocked || viewModel.hasBlockingSetupIssue) ? 0.55 : 1)
                }
            }
        }
        .alert("清除本机密钥？", isPresented: Binding(
            get: { clearSlot != nil }, set: { if !$0 { clearSlot = nil } }
        ), presenting: clearSlot) { slot in
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                let endpoint = viewModel.endpoint(slot)
                if slot == .speech { state.clearSpeechKey(for: endpoint) }
                else { state.clearKey(for: endpoint) }
                viewModel.keyRefreshToken += 1
                viewModel.feedback = .init(text: "已清除本机密钥", isPositive: true)
            }
        } message: { slot in
            Text("其他共用同一服务地址的方案也会受影响。\n\(viewModel.endpoint(slot))")
        }
    }

    private func applyQuickFix(_ fix: ModelCompatibilityIssue.QuickFix) {
        switch fix {
        case .switchToChat:
            viewModel.chooseMode(realtime: false)
            viewModel.setVisualProtocol(.chat)
        case .switchToWebRTC:
            viewModel.chooseMode(realtime: true)
        case .switchSpeechToHTTP:
            viewModel.selectSpeech(.http)
        case .switchSpeechToSystem:
            viewModel.selectSpeech(.system)
        case .useIndependentVision:
            viewModel.setLinked(false)
        }
    }

    // MARK: Scheme A - Basic (Beginner-Friendly, Single Provider)

    private var basicEditor: some View {
        DashboardSurface(spacing: 13, padding: 16) {
            HStack {
                SectionTitleBadge(icon: "sparkle", title: "方案 A：基础视觉模型（只需配置 1 个服务商）")
                Spacer()
                DashboardStatusPill(text: "语音：macOS 系统听写（免配置）", icon: "mic.fill", tint: .readyGreen)
            }

            Text("填写任意兼容 OpenAI 接口的视觉模型地址、密钥和模型 ID 即可。语音自动使用 macOS 系统听写，零额外语音费用。")
                .font(.system(size: 12))
                .foregroundStyle(Color.quiet)

            quickEndpointChips(for: .primary, includeWebRTCOnly: false)

            fieldRow("方案名称") {
                TextField("例如：日常办公视觉方案", text: $viewModel.form.profileName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
            }

            fieldRow("接口协议") {
                Picker("接口协议", selection: Binding(
                    get: { form.apiProtocol.isRealtimeProtocol ? .chat : form.apiProtocol },
                    set: { viewModel.setVisualProtocol($0) }
                )) {
                    Text("Chat Completions（最通用）").tag(APIProtocol.chat)
                    Text("Responses API（OpenAI 新接口）").tag(APIProtocol.responses)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

            serviceEditorFields(.primary, showDirectOverride: false)
        }
    }

    // MARK: Scheme B - ASR + Vision

    private var asrVisionEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    SectionTitleBadge(icon: "waveform", title: "1. 独立语音识别（ASR）服务")
                    Spacer()
                    Picker("传输方式", selection: Binding(
                        get: { form.speechRoute == .http ? SpeechRoute.http : SpeechRoute.webSocket },
                        set: { viewModel.selectSpeech($0) }
                    )) {
                        Text("WebSocket 流式（推荐）").tag(SpeechRoute.webSocket)
                        Text("HTTP 分段转写").tag(SpeechRoute.http)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 260)
                }

                Text(form.usesArkPlanASR
                     ? "已识别火山方舟套餐地址：将自动使用豆包双向流式识别固定通道。"
                     : "若语音与视觉使用同一服务商，服务地址与 API 密钥可留空自动复用视觉配置。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.quiet)

                quickEndpointChips(for: .speech, includeWebRTCOnly: false)

                serviceEditorFields(.speech, showDirectOverride: form.speechRoute == .webSocket && !form.usesArkPlanASR)

                if form.speechRoute == .webSocket && !form.usesArkPlanASR {
                    fieldRow("转写模型") {
                        TextField("选填，仅当服务另需转写模型名时填写", text: $viewModel.form.customTranscriptionModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                    }
                }
            }

            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    SectionTitleBadge(icon: "viewfinder", title: "2. 独立视觉理解模型")
                    Spacer()
                    Picker("视觉协议", selection: Binding(
                        get: { form.apiProtocol.isRealtimeProtocol ? .chat : form.apiProtocol },
                        set: { viewModel.setVisualProtocol($0) }
                    )) {
                        Text("Chat").tag(APIProtocol.chat)
                        Text("Responses").tag(APIProtocol.responses)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 190)
                }

                quickEndpointChips(for: .primary, includeWebRTCOnly: false)
                serviceEditorFields(.primary, showDirectOverride: false)
            }
        }
    }

    // MARK: Scheme C - WebRTC Realtime

    private var realtimeEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    SectionTitleBadge(icon: "waveform.circle", title: "1. WebRTC 实时音视频模型")
                    Spacer()
                    Picker("视觉来源", selection: Binding(get: { viewModel.linked }, set: { viewModel.setLinked($0) })) {
                        Text("共用实时模型看屏").tag(true)
                        Text("搭配独立视觉模型").tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .frame(width: 260)
                }

                Toggle(isOn: Binding(
                    get: { form.allowsWebRTCScreen },
                    set: { viewModel.setWebRTCScreenAllowed($0, in: state) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("允许实时模型在对话时看画面（Live 模式）")
                            .font(.system(size: 12.5, weight: .medium))
                        Text(form.allowsWebRTCScreen
                             ? "开启后支持边说边看屏问答；如仅需实时语音，关闭此项即可。"
                             : "当前实时通道只传语音，执行桌面点击时仍由视觉模型读取画面。")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.quiet)
                    }
                }
                .toggleStyle(.switch)

                quickEndpointChips(for: viewModel.linked ? .primary : .speech, includeWebRTCOnly: true)

                if viewModel.linked {
                    serviceEditorFields(.primary, showDirectOverride: true)
                } else {
                    serviceEditorFields(.speech, showDirectOverride: true)
                }
            }

            if !viewModel.linked {
                DashboardSurface(spacing: 12, padding: 16) {
                    HStack {
                        SectionTitleBadge(icon: "viewfinder", title: "2. 独立高清视觉模型（用于精准桌面操作）")
                        Spacer()
                        Picker("视觉协议", selection: Binding(
                            get: { form.apiProtocol },
                            set: { viewModel.setVisualProtocol($0) }
                        )) {
                            Text("Chat").tag(APIProtocol.chat)
                            Text("Responses").tag(APIProtocol.responses)
                            Text("WebSocket").tag(APIProtocol.realtime)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 240)
                    }
                    quickEndpointChips(for: .primary, includeWebRTCOnly: false)
                    serviceEditorFields(.primary, showDirectOverride: form.apiProtocol.isRealtimeProtocol)
                }
            } else {
                groundingOptionalCard
            }
        }
    }

    // MARK: Scheme D - Advanced Full Customization

    private var advancedFullEditor: some View {
        VStack(alignment: .leading, spacing: 14) {
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    SectionTitleBadge(icon: "slider.horizontal.3", title: "自定义通道架构")
                    Spacer()
                }
                fieldRow("方案名称") {
                    TextField("方案名称", text: $viewModel.form.profileName)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                }
                fieldRow("语音通道") {
                    Picker("语音通道", selection: Binding(get: { form.speechRoute }, set: { viewModel.selectSpeech($0) })) {
                        ForEach(SpeechRoute.allCases) { route in
                            Text(route.title).tag(route)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                if form.usesWebRTCVoiceSession {
                    Toggle("共用同一实时模型处理视觉（关闭则拆分独立视觉接口）", isOn: Binding(
                        get: { viewModel.linked },
                        set: { viewModel.setLinked($0) }
                    ))
                    .toggleStyle(.switch)
                    .font(.system(size: 12))
                }
            }

            if form.speechRoute != .system && !viewModel.linked {
                DashboardSurface(spacing: 12, padding: 16) {
                    SectionTitleBadge(icon: "waveform", title: "语音通道（\(form.speechRoute.title)）")
                    serviceEditorFields(.speech, showDirectOverride: form.speechRoute != .http && !form.usesArkPlanASR)
                    if form.speechRoute == .webSocket && !form.usesArkPlanASR {
                        fieldRow("转写模型") {
                            TextField("选填，额外转写模型 ID", text: $viewModel.form.customTranscriptionModel)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5))
                        }
                    }
                }
            }

            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    SectionTitleBadge(icon: "viewfinder", title: viewModel.linked ? "主实时模型" : "视觉主模型")
                    Spacer()
                    if !viewModel.linked {
                        Picker("协议", selection: Binding(get: { form.apiProtocol }, set: { viewModel.setVisualProtocol($0) })) {
                            Text("Chat").tag(APIProtocol.chat)
                            Text("Responses").tag(APIProtocol.responses)
                            Text("WebSocket").tag(APIProtocol.realtime)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(width: 240)
                    }
                }

                serviceEditorFields(.primary, showDirectOverride: form.apiProtocol.isRealtimeProtocol)

                if !form.apiProtocol.isRealtimeProtocol {
                    fieldRow("备用模型") {
                        TextField("选填，同一接口的备用/升级视觉模型 ID", text: $viewModel.form.activeProvider.fallbackModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                    }
                }
            }

            if form.apiProtocol.isRealtimeProtocol {
                groundingOptionalCard
            }

            // Inline Director Planning + Inference controls for Plan D
            DashboardSurface(spacing: 12, padding: 16) {
                Toggle(isOn: $viewModel.form.dualBrainEnabled) {
                    SectionTitleBadge(icon: "point.3.connected.trianglepath.dotted", title: "独立复杂任务规划模型（System 2）")
                }
                .toggleStyle(.switch)

                if form.dualBrainEnabled {
                    let resolved = form.directorPreferences()
                    fieldRow("规划接口") {
                        Picker("规划接口", selection: Binding(
                            get: { form.directorProviderID ?? "" },
                            set: { viewModel.form.directorProviderID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("自动选择最强非实时接口").tag("")
                            ForEach(form.providers) { preset in
                                Text(preset.name).tag(preset.id)
                            }
                        }
                        .labelsHidden()
                    }
                    fieldRow("规划模型") {
                        TextField(resolved.map { "自动：\($0.model)" } ?? "填写非实时推理模型 ID", text: $viewModel.form.directorModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                    }
                    fieldRow("思考等级") {
                        Picker("思考等级", selection: $viewModel.form.directorThinking) {
                            ForEach(ThinkingMode.standardChoices) { level in
                                Text(level.shortTitle).tag(level)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }
                }
            }
        }
    }

    private var groundingOptionalCard: some View {
        DashboardSurface(spacing: 11, padding: 16) {
            HStack {
                SectionTitleBadge(icon: "scope", title: "可选：独立高清视觉定位模型")
                Spacer()
                Menu {
                    Button("由实时模型直接定位") {
                        viewModel.form.activeProvider.groundingProviderID = nil
                        viewModel.form.activeProvider.fallbackModel = ""
                    }
                    ForEach(form.providers.filter { !$0.apiProtocol.isRealtimeProtocol }) { provider in
                        Button(provider.name) { viewModel.selectProvider(provider.id, for: .grounding) }
                    }
                    Divider()
                    Button("新增独立定位接口") { viewModel.addProvider(for: .grounding) }
                } label: {
                    Text(form.activeGroundingProvider?.name ?? "由实时模型直接定位")
                }
                .fixedSize()
            }

            if let gp = form.activeGroundingProvider {
                fieldRow("定位协议") {
                    Picker("定位协议", selection: Binding(get: { gp.apiProtocol }, set: { proto in
                        viewModel.updateProvider(.grounding) { $0.apiProtocol = proto }
                    })) {
                        Text("Chat").tag(APIProtocol.chat)
                        Text("Responses").tag(APIProtocol.responses)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                }
                serviceEditorFields(.grounding, showDirectOverride: false)
            } else {
                fieldRow("同接口定位") {
                    TextField("选填，留空则由实时模型自身定位", text: $viewModel.form.activeProvider.fallbackModel)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                }
            }
        }
    }

    // MARK: Reusable Endpoint, Key, Model & Catalog Controls

    private func quickEndpointChips(for slot: ModelSlot, includeWebRTCOnly: Bool) -> some View {
        let templates = includeWebRTCOnly
            ? ProviderQuickTemplate.common.filter(\.supportsWebRTC)
            : ProviderQuickTemplate.common
        return VStack(alignment: .leading, spacing: 6) {
            Text("常用兼容服务地址快捷填充（点击自动填入，也可手工输入任意中转或本地地址）")
                .font(.system(size: 11))
                .foregroundStyle(Color.quiet)
            HStack(spacing: 6) {
                ForEach(templates) { tpl in
                    let active = (try? Endpoint.normalize(viewModel.endpoint(slot))) == (try? Endpoint.normalize(tpl.baseURL))
                    Button {
                        viewModel.editAddress(tpl.baseURL, for: slot)
                        if slot == .primary && !viewModel.form.apiProtocol.isRealtimeProtocol {
                            viewModel.setVisualProtocol(tpl.suggestedProtocol)
                            if viewModel.form.activeProvider.name == "自定义模型接口" || viewModel.form.activeProvider.name.isEmpty {
                                viewModel.form.activeProvider.name = tpl.name
                            }
                        }
                    } label: {
                        Text(tpl.name)
                            .font(.system(size: 11, weight: active ? .semibold : .medium))
                            .foregroundStyle(active ? Color.accentBlue : Color.ink)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(active ? Color.lightSea : Color.pane.opacity(0.65), in: Capsule())
                            .overlay(Capsule().stroke(active ? Color.accentBlue.opacity(0.45) : Color.rule, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .help(tpl.note + "\n" + tpl.baseURL)
                }
            }
        }
    }

    private func providerBinding(_ slot: ModelSlot, _ keyPath: WritableKeyPath<ProviderPreset, String>) -> Binding<String> {
        Binding(
            get: {
                let p = slot == .grounding ? (form.activeGroundingProvider ?? form.activeProvider) : form.activeProvider
                return p[keyPath: keyPath]
            },
            set: { text in
                viewModel.updateProvider(slot) { provider in
                    provider[keyPath: keyPath] = text
                    if keyPath == \.model {
                        provider.capabilities.thinkingParameterStyle = ProviderCapabilities.inferredThinkingStyle(
                            baseURL: provider.baseURL, model: provider.model, id: provider.id
                        )
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func serviceEditorFields(_ slot: ModelSlot, showDirectOverride: Bool) -> some View {
        let isSpeech = slot == .speech
        let endpointBinding = Binding<String>(
            get: { isSpeech ? form.customSpeechEndpoint : viewModel.endpoint(slot) },
            set: { viewModel.editAddress($0, for: slot) }
        )
        let modelBinding: Binding<String> = isSpeech
            ? $viewModel.form.customSpeechModel
            : (slot == .grounding ? $viewModel.form.activeProvider.fallbackModel : providerBinding(.primary, \.model))

        fieldRow("服务地址") {
            TextField(
                isSpeech && !form.activeEndpoint.trimmed.isEmpty ? "留空则复用视觉服务地址（\(form.activeEndpoint)）" : "https://api.example.com/v1",
                text: endpointBinding
            )
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12.5))
            .autocorrectionDisabled()
        }

        if showDirectOverride {
            let isSDP = form.usesWebRTCVoiceSession && (isSpeech || viewModel.linked)
            fieldRow(isSDP ? "信令地址" : "直连地址") {
                TextField(
                    isSDP ? "选填，留空自动推导 WebRTC 信令路径" : "选填，留空自动推导 wss:// 路径",
                    text: isSpeech
                        ? $viewModel.form.customSpeechRealtimeURL
                        : Binding(
                            get: { form.activeProvider.realtimeURLOverride ?? "" },
                            set: { viewModel.form.activeProvider.realtimeURLOverride = $0.isEmpty ? nil : $0 }
                        )
                )
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5))
                .autocorrectionDisabled()
            }
        }

        keyRow(slot)

        if isSpeech && form.usesArkPlanASR {
            fieldRow("模型 ID") {
                HStack(spacing: 8) {
                    Text(ArkSpeech.modelName)
                        .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    DashboardStatusPill(text: "豆包双向流式固定模型", icon: "waveform", tint: .accentBlue)
                    Spacer()
                }
            }
        } else {
            fieldRow("模型 ID") {
                HStack(spacing: 8) {
                    TextField("输入模型 ID，或点右侧拉取服务商列表", text: modelBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5))
                        .autocorrectionDisabled()
                    Button(viewModel.catalogSlot == slot && viewModel.fetchingModels ? "获取中…" : "获取模型列表") {
                        viewModel.fetchCatalog(slot)
                    }
                    .buttonStyle(Soft())
                    .disabled(viewModel.endpoint(slot).trimmed.isEmpty || (viewModel.catalogSlot == slot && viewModel.fetchingModels))
                }
            }
            if viewModel.catalogSlot == slot {
                catalogPicker(slot: slot, modelBinding: modelBinding)
            }
        }
    }

    private func keyRow(_ slot: ModelSlot) -> some View {
        let ep = viewModel.endpoint(slot)
        let isSpeech = slot == .speech
        let hasKey = isSpeech ? Vault.hasDedicatedSpeechKey(ep) : Vault.hasSavedKey(ep)
        let sharesVisionKey = isSpeech && (Vault.speechConfigured(ep) || (!viewModel.apiKeyInput.isEmpty && ep == form.activeEndpoint))
        let prompt = hasKey
            ? "已在本机加密保存，留空则继续保留"
            : (Endpoint.isLocal(ep) ? "本地服务可留空" : (sharesVisionKey ? "留空复用同地址的视觉密钥" : "粘贴 API Key（仅存本机）"))
        let binding = isSpeech ? $viewModel.speechKeyInput : (slot == .grounding ? $viewModel.groundingKeyInput : $viewModel.apiKeyInput)

        return fieldRow("API 密钥") {
            HStack(spacing: 8) {
                SecureField(prompt, text: binding)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .onChange(of: binding.wrappedValue) { _, _ in viewModel.feedback = nil }

                if hasKey && binding.wrappedValue.isEmpty {
                    DashboardStatusPill(text: "已保存", icon: "key.fill", tint: .readyGreen)
                    Button("清除") { clearSlot = slot }
                        .buttonStyle(Soft())
                        .disabled(blocked)
                } else if Endpoint.isLocal(ep) {
                    DashboardStatusPill(text: "本地免密钥", tint: .quiet)
                }
            }
        }
    }

    private func catalogPicker(slot: ModelSlot, modelBinding: Binding<String>) -> some View {
        let filtered = ModelCatalogClient.filter(viewModel.modelQuery, capability: viewModel.capabilityFilter, in: viewModel.discoveredModels)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(viewModel.fetchingModels ? "正在请求 /models 接口…" : viewModel.catalogStatus)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                Spacer()
                Button("收起列表") { viewModel.resetCatalog() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentBlue)
            }
            if !viewModel.discoveredModels.isEmpty {
                HStack(spacing: 8) {
                    TextField("搜索模型名或类型…", text: $viewModel.modelQuery)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Picker("筛选", selection: $viewModel.capabilityFilter) {
                        ForEach(ModelCapabilityFilter.allCases) { f in Text(f.title).tag(f) }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                }
                if filtered.isEmpty {
                    Text("没有匹配当前筛选条件的模型。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.quiet)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(filtered) { item in
                                let selected = item.id == modelBinding.wrappedValue
                                Button {
                                    if slot == .primary { viewModel.setDiscoveredAsMainModel(item) }
                                    else { modelBinding.wrappedValue = item.id }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text(item.id)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Text(selected ? "已选中" : item.importBadgeText)
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(item.capability == .textOnly ? Color.orange : Color.accentBlue)
                                    }
                                    .padding(.horizontal, 9)
                                    .frame(height: 28)
                                    .background(selected ? Color.lightSea : Color.pane.opacity(0.45), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(height: min(150, CGFloat(filtered.count) * 32))
                }
            }
        }
        .padding(11)
        .background(Color.pane.opacity(0.35), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func fieldRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.quiet)
                .frame(width: 72, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 3. Providers Dashboard View

struct ProvidersDashboardView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator

    @ViewState private var clearEndpoint: String?

    private var form: Preferences { modelConfigVM.form }
    private var blocked: Bool { state.busy || state.listening || state.testing }

    var body: some View {
        DashboardPageShell(
            title: "模型服务商",
            subtitle: "统一管理模型接口、API 密钥与可用模型目录；同一服务地址自动共享本机 0600 密钥"
        ) {
            HStack(spacing: 8) {
                Button {
                    modelConfigVM.addProvider(for: .primary)
                } label: {
                    Label("新增服务商接口", systemImage: "plus")
                }
                .buttonStyle(Soft(emphasis: true))

                Button("保存改动") {
                    modelConfigVM.apply(to: state)
                }
                .buttonStyle(Filled(small: true))
                .disabled(blocked || !modelConfigVM.hasChanges || modelConfigVM.hasBlockingSetupIssue)
                .opacity((blocked || !modelConfigVM.hasChanges) ? 0.55 : 1)
            }
        } content: {
            if let feedback = modelConfigVM.feedback {
                Text(feedback.text).foregroundStyle(feedback.isPositive ? Color.readyGreen : Color.orange)
            }
            // Provider Cards List
            VStack(spacing: 10) {
                ForEach(form.providers) { provider in
                    let isActive = provider.id == form.activeProviderID
                    let hasKey = Vault.hasSavedKey(provider.baseURL)
                    let isLocal = Endpoint.isLocal(provider.baseURL)

                    DashboardSurface(
                        spacing: 10,
                        padding: 15,
                        highlightBorder: isActive ? Color.accentBlue.opacity(0.5) : nil
                    ) {
                        HStack(spacing: 10) {
                            Image(systemName: provider.apiProtocol.isRealtimeProtocol ? "waveform.circle" : "server.rack")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(isActive ? Color.accentBlue : Color.quiet)
                                .frame(width: 32, height: 32)
                                .background((isActive ? Color.lightSea : Color.pane), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 7) {
                                    Text(provider.name.isEmpty ? "未命名接口" : provider.name)
                                        .font(.system(size: 13.5, weight: .semibold))
                                    if isActive {
                                        DashboardStatusPill(text: "当前主接口", tint: .accentBlue)
                                    }
                                    DashboardStatusPill(text: provider.apiProtocol.shortTitle, tint: .quiet)
                                }
                                Text(provider.baseURL.isEmpty ? "尚未填写服务地址" : provider.baseURL)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(Color.quiet)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer(minLength: 8)

                            if isLocal {
                                DashboardStatusPill(text: "本地免密钥", tint: .readyGreen)
                            } else if hasKey {
                                DashboardStatusPill(text: "密钥已保存", icon: "key.fill", tint: .readyGreen)
                            } else {
                                DashboardStatusPill(text: "未填密钥", icon: "key", tint: .orange)
                            }

                            if !isActive {
                                Button("设为主接口") {
                                    if provider.apiProtocol == .webrtc {
                                        modelConfigVM.chooseMode(realtime: true)
                                        modelConfigVM.useRealtimeProvider(provider)
                                    } else {
                                        if modelConfigVM.linked { modelConfigVM.setLinked(false) }
                                        modelConfigVM.selectProvider(provider.id, for: .primary)
                                    }
                                }
                                .buttonStyle(Soft())
                            }
                            if form.providers.count > 1 && provider.apiProtocol != .webrtc {
                                Button(role: .destructive) {
                                    modelConfigVM.removeProvider(provider.id)
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(Soft())
                                .help("移除该接口")
                            }
                        }

                        if isActive {
                            Divider().opacity(0.55)
                            HStack(spacing: 12) {
                                Text("接口名称")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.quiet)
                                    .frame(width: 68, alignment: .leading)
                                TextField("接口名称", text: $modelConfigVM.form.activeProvider.name)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                            }
                            HStack(spacing: 12) {
                                Text("服务地址")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.quiet)
                                    .frame(width: 68, alignment: .leading)
                                TextField("https://api.example.com/v1", text: Binding(
                                    get: { modelConfigVM.endpoint(.primary) },
                                    set: { modelConfigVM.editAddress($0, for: .primary) }
                                ))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5))
                                .autocorrectionDisabled()
                            }
                            HStack(spacing: 12) {
                                Text("API 密钥")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.quiet)
                                    .frame(width: 68, alignment: .leading)
                                SecureField(hasKey ? "已在本机保存，留空保留" : "粘贴 API Key", text: $modelConfigVM.apiKeyInput)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                if hasKey {
                                    Button("清除密钥") { clearEndpoint = provider.baseURL }
                                        .buttonStyle(Soft())
                                        .disabled(blocked)
                                }
                            }
                            HStack(spacing: 12) {
                                Text("默认模型")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Color.quiet)
                                    .frame(width: 68, alignment: .leading)
                                TextField("视觉或实时模型 ID", text: $modelConfigVM.form.activeProvider.model)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .autocorrectionDisabled()
                                Button("连接检测") {
                                    setup.navigate(to: .quickstart, onboardingStep: .verification)
                                }
                                .buttonStyle(Soft(emphasis: true))
                                .disabled(blocked || modelConfigVM.hasChanges || !state.configured)
                                .help("保存后可检测当前主模型")
                            }
                        }
                    }
                }
            }

            // Supported Compatible Providers Reference Card
            DashboardSurface(spacing: 10, padding: 15) {
                Label("常见 OpenAI 兼容服务参考（点击快速填入当前主接口）", systemImage: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(ProviderQuickTemplate.common) { tpl in
                        Button {
                            modelConfigVM.editAddress(tpl.baseURL, for: .primary)
                            modelConfigVM.form.activeProvider.name = tpl.name
                            if !modelConfigVM.form.apiProtocol.isRealtimeProtocol {
                                modelConfigVM.setVisualProtocol(tpl.suggestedProtocol)
                            }
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(tpl.name)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Spacer()
                                    if tpl.supportsWebRTC {
                                        Text("支持 WebRTC")
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(Color.accentBlue)
                                    }
                                }
                                Text(tpl.baseURL)
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(Color.quiet)
                                    .lineLimit(1)
                                Text(tpl.note)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.quiet)
                                    .lineLimit(2)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.pane.opacity(0.45), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 8.5, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .alert("清除该服务商密钥？", isPresented: Binding(
            get: { clearEndpoint != nil }, set: { if !$0 { clearEndpoint = nil } }
        ), presenting: clearEndpoint) { ep in
            Button("取消", role: .cancel) {}
            Button("清除", role: .destructive) {
                state.clearKey(for: ep)
                modelConfigVM.keyRefreshToken += 1
            }
        } message: { ep in
            Text("将从本机凭据文件移除此服务地址的 API 密钥：\n\(ep)")
        }
    }
}

// MARK: - 4. Model Plans Dashboard View

struct ModelPlansDashboardView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator

    @ViewState private var confirmDiscard = false
    @ViewState private var pendingDraftAction: (() -> Void)?

    private var blocked: Bool { state.busy || state.listening || state.testing }

    private func replacingDraft(_ action: @escaping () -> Void) {
        if modelConfigVM.hasChanges {
            pendingDraftAction = action
            confirmDiscard = true
        } else {
            action()
        }
    }

    var body: some View {
        DashboardPageShell(
            title: "模型方案",
            subtitle: "按场景选择预设组合，或在不同已保存的模型方案之间一键切换"
        ) {
            HStack(spacing: 8) {
                Menu {
                    Text(state.prefs.hasModelSettings ? "已保存的方案" : "暂无已保存方案")
                    if state.prefs.hasModelSettings {
                        Button {
                            replacingDraft {
                                modelConfigVM.syncSavedForm(from: state)
                                setup.selectedSchemeDraft = ModelSchemePreset.detect(from: modelConfigVM.form)
                            }
                        } label: {
                            Label(state.prefs.profileTitle, systemImage: "checkmark")
                        }
                    }
                    ForEach(state.prefs.otherProfiles) { profile in
                        Button(profile.name) {
                            replacingDraft {
                                modelConfigVM.switchProfile(profile.name, in: state)
                                setup.selectedSchemeDraft = ModelSchemePreset.detect(from: state.prefs)
                            }
                        }
                        .disabled(blocked)
                    }
                    if !modelConfigVM.form.otherProfiles.isEmpty {
                        Divider()
                        Menu("移除其他方案") {
                            ForEach(modelConfigVM.form.otherProfiles) { profile in
                                Button(profile.name, role: .destructive) {
                                    modelConfigVM.form.otherProfiles.removeAll { $0.id == profile.id }
                                    modelConfigVM.feedback = .init(text: "点击保存后移除该方案，本机密钥保留", isPositive: false)
                                }
                            }
                        }
                    }
                } label: {
                    Label("切换方案（\(1 + state.prefs.otherProfiles.count)）", systemImage: "folder")
                }
                .fixedSize()

                if state.prefs.hasModelSettings {
                    Button {
                        replacingDraft {
                            modelConfigVM.beginProfile(from: state, copy: true)
                            setup.selectedSchemeDraft = ModelSchemePreset.detect(from: modelConfigVM.form)
                        }
                    } label: {
                        Label("复制方案", systemImage: "doc.on.doc")
                    }
                    .buttonStyle(Soft())
                }

                Button {
                    replacingDraft {
                        modelConfigVM.beginProfile(from: state, copy: false)
                        setup.selectedSchemeDraft = .basic
                    }
                } label: {
                    Label("新建空白方案", systemImage: "plus")
                }
                .buttonStyle(Soft(emphasis: true))
            }
        } content: {
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    Text("选择模式预设")
                        .font(.system(size: 13.5, weight: .semibold))
                    Spacer()
                    let diag = setup.currentDiagnosticStatus(for: state)
                    DashboardStatusPill(text: diag.title, icon: diag.icon, tint: diag.tint)
                }

                ModelSchemePresetGrid(
                    selected: setup.selectedSchemeDraft,
                    onSelect: { scheme in
                        setup.selectedSchemeDraft = scheme
                        scheme.apply(to: modelConfigVM)
                    }
                )
            }

            ModelSchemeConfigEditor(
                state: state,
                viewModel: modelConfigVM,
                scheme: setup.selectedSchemeDraft,
                onSaved: {
                    setup.selectedSchemeDraft = ModelSchemePreset.detect(from: state.prefs)
                },
                onGoToTest: {
                    setup.navigate(to: .quickstart, onboardingStep: .verification)
                }
            )
        }
        .onAppear {
            modelConfigVM.loadIfNeeded(from: state)
            setup.selectedSchemeDraft = ModelSchemePreset.detect(from: modelConfigVM.form)
        }
        .alert("放弃未保存的方案修改？", isPresented: $confirmDiscard) {
            Button("取消", role: .cancel) { pendingDraftAction = nil }
            Button("放弃修改", role: .destructive) { pendingDraftAction?(); pendingDraftAction = nil }
        } message: {
            Text("已保存的方案和本机 API 密钥均不会丢失。")
        }
    }
}

// MARK: - 6. Shortcuts Dashboard View

struct ShortcutsDashboardView: View {
    @ObservedObject var state: Session
    @ObservedObject var setup: SetupCoordinator

    private var capabilities: CapabilityMatrix {
        CapabilityMatrix.evaluate(from: state)
    }

    var body: some View {
        DashboardPageShell(
            title: "快捷键",
            subtitle: "在任意应用中通过全局快捷键随时唤起文字指令条、语音对讲或紧急停止操控"
        ) {
            Button {
                state.toggleComposer?()
            } label: {
                Label("试一下悬浮指令条", systemImage: "command")
            }
            .buttonStyle(Soft(emphasis: true))
            .disabled(!capabilities.canUseTextControl)
            .opacity(capabilities.canUseTextControl ? 1 : 0.5)
        } content: {
            if !state.warnings.isEmpty {
                DashboardSurface(spacing: 8, padding: 14, highlightBorder: Color.orange.opacity(0.4)) {
                    ForEach(state.warnings, id: \.self) { warn in
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.orange)
                            Text(warn)
                                .font(.system(size: 12))
                        }
                    }
                }
            }

            DashboardSurface(spacing: 0, padding: 0) {
                shortcutDetailRow(
                    icon: "mic.fill",
                    title: "开始 / 结束语音聆听",
                    detail: "短按一次进入持续聆听，再按停止；按住超过 0.5 秒松手即可自动结束当前句子并执行。",
                    key: state.keys.voiceLabel,
                    available: capabilities.canUseVoiceInput,
                    blockedReason: capabilities.voiceBlockedReason,
                    fixSection: capabilities.voiceFixSection
                )
                Divider().padding(.leading, 56)
                shortcutDetailRow(
                    icon: "text.bubble.fill",
                    title: "呼出悬浮文字指令条",
                    detail: "在屏幕顶部呼出轻量输入框，输入指令回车执行；任务进行中可随时输入纠偏方向。",
                    key: state.keys.showLabel,
                    available: capabilities.canUseTextControl,
                    blockedReason: capabilities.textBlockedReason,
                    fixSection: capabilities.textFixSection
                )
                Divider().padding(.leading, 56)
                shortcutDetailRow(
                    icon: "hand.raised.fill",
                    title: "紧急停止 AI 操作",
                    detail: "AI 正在执行点击、输入或实时对话时，按 Esc 立即中止操作并交还鼠标和键盘控制权。",
                    key: "Esc",
                    available: true,
                    blockedReason: nil,
                    fixSection: .overview
                )
                Divider().padding(.leading, 56)
                shortcutDetailRow(
                    icon: "gearshape.fill",
                    title: "打开配置中心窗口",
                    detail: "当 AirCue 处于前台时，可使用标准 macOS 快捷键快速打开本配置中心。",
                    key: "⌘ ,",
                    available: true,
                    blockedReason: nil,
                    fixSection: .overview
                )
            }

            DashboardSurface(spacing: 8, padding: 15) {
                Label("菜单栏快捷操作", systemImage: "menubar.rectangle")
                    .font(.system(size: 13, weight: .semibold))
                Text("• 左键点击顶部菜单栏图标：打开紧凑快捷控制台（含语音球、文字指令框与引导模式开关）。\n• 右键（或 Control + 左键）菜单栏图标：直接弹出快捷操作菜单，支持快速开关语音、切换方案或打开配置中心。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.quiet)
                    .lineSpacing(4)
            }
        }
    }

    private func shortcutDetailRow(
        icon: String,
        title: String,
        detail: String,
        key: String,
        available: Bool,
        blockedReason: String?,
        fixSection: DashboardSection
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(available ? Color.accentBlue : Color.quiet)
                .frame(width: 32, height: 32)
                .background((available ? Color.lightSea : Color.pane), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                    if !available {
                        DashboardStatusPill(text: "暂不可用", tint: .orange)
                    }
                }
                Text(detail)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                if let blockedReason {
                    HStack(spacing: 8) {
                        Text(blockedReason)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.orange)
                        Button("前往配置") { setup.navigate(to: fixSection) }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.accentBlue)
                    }
                }
            }

            Spacer(minLength: 10)
            KeyHint(title: key)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

// MARK: - 7. Advanced Settings Dashboard View

struct AdvancedSettingsDashboardView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator

    @ViewState private var saveError: String?
    @ViewState private var newMemoryText = ""
    @ViewState private var newMemoryCategory: LongTermMemoryCategory = .workflowStyle

    private var form: Preferences { modelConfigVM.form }
    private var blocked: Bool { state.busy || state.listening || state.testing }

    private func updateGlobalPref(_ mutate: (inout Preferences) -> Void) {
        var next = state.prefs
        mutate(&next)
        guard !blocked else { return }
        do {
            try state.save(next, key: "")
            saveError = nil
        } catch {
            saveError = error.localizedDescription.redacted
        }
    }

    var body: some View {
        DashboardPageShell(
            title: "高级设置",
            subtitle: "调整动作输出协议、推理思考参数、执行安全策略与本地偏好记忆"
        ) {
            if modelConfigVM.hasChanges {
                HStack(spacing: 8) {
                    Button("还原") { modelConfigVM.syncSavedForm(from: state) }
                        .buttonStyle(Soft())
                    Button("保存模型行为设置") { modelConfigVM.apply(to: state) }
                        .buttonStyle(Filled(small: true))
                        .disabled(blocked)
                }
            }
        } content: {
            if let saveError { Text(saveError).foregroundStyle(Color.orange) }
            if let feedback = modelConfigVM.feedback, !feedback.isPositive {
                Text(feedback.text).foregroundStyle(Color.orange)
            }
            // 1. Model Output & Thinking
            let hasTarget = form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider != nil
            let slot: ModelSlot = hasTarget ? .grounding : .primary
            let target = hasTarget ? (form.activeGroundingProvider ?? form.activeProvider) : form.activeProvider
            let info = DiscoveredModel.thinkingSupport(
                for: form.activeProvider,
                groundingPreset: form.activeGroundingProvider,
                groundingModel: form.effectiveGroundingModel
            )
            let liveOnly = form.apiProtocol.isRealtimeProtocol &&
                (form.effectiveGroundingModel.isEmpty || DiscoveredModel.isRealtimeVision(form.effectiveGroundingModel))

            DashboardSurface(spacing: 12, padding: 16) {
                SectionTitleBadge(icon: "curlybraces", title: "动作输出与推理思考")
                if liveOnly {
                    Text("当前纯实时模型直接通过工具调用输出动作；若配置独立定位模型，可在此调整思考等级与输出格式。")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.quiet)
                } else {
                    settingRow("输出格式") {
                        Picker("输出格式", selection: Binding(get: {
                            target.useToolCalls && target.capabilities.supportsToolCalls
                        }, set: { useTools in
                            modelConfigVM.updateProvider(slot) {
                                $0.useToolCalls = useTools
                                if useTools { $0.capabilities.supportsToolCalls = true }
                            }
                        })) {
                            Text("工具调用（Tool Calls）").tag(true)
                            Text("纯 JSON 对象").tag(false)
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 320)
                    }
                    settingRow("思考等级") {
                        Picker("思考等级", selection: Binding(get: {
                            target.thinking == .on ? ThinkingMode.medium : target.thinking
                        }, set: { mode in
                            modelConfigVM.updateProvider(slot) { $0.thinking = mode }
                        })) {
                            ForEach(ThinkingMode.standardChoices) { level in
                                Text(level.shortTitle).tag(level)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                        .disabled(!info.supported)
                        .frame(maxWidth: 320)
                    }
                    settingRow("思考参数字段") {
                        Picker("思考参数字段", selection: Binding(get: { target.capabilities.thinkingParameterStyle }, set: { style in
                            modelConfigVM.updateProvider(slot) {
                                $0.capabilities.thinkingParameterStyle = style
                                $0.capabilities.supportsThinking = style != .none
                            }
                        })) {
                            ForEach(ProviderCapabilities.ThinkingStyle.allCases) { style in
                                Text(style.shortLabel).tag(style)
                            }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 220)
                    }
                    Text(info.guidance)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.quiet)
                }
            }

            // 2. Execution & Safety Controls
            DashboardSurface(spacing: 12, padding: 16) {
                SectionTitleBadge(icon: "shield.checkered", title: "执行节奏与安全保护")

                settingRow("画面清晰度") {
                    Picker("画面清晰度", selection: Binding(
                        get: { state.prefs.pace },
                        set: { state.pace($0) }
                    )) {
                        ForEach(Pace.allCases) { mode in
                            Text("\(mode.title)（\(mode.imageLimit)px）").tag(mode)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(blocked)
                    .frame(maxWidth: 360)
                }

                Toggle("引导模式（只标不点）：仅在画面上画框指引，不自动执行点击和输入", isOn: Binding(
                    get: { state.prefs.guideMode },
                    set: { state.toggleGuideMode($0) }
                ))
                .toggleStyle(.switch)
                .font(.system(size: 12.5))

                Toggle("高风险操作前弹窗确认（删除、退出、发送前二次把关）", isOn: Binding(
                    get: { state.prefs.highRiskConfirm },
                    set: { val in updateGlobalPref { $0.highRiskConfirm = val } }
                ))
                .toggleStyle(.switch)
                .font(.system(size: 12.5))
                .disabled(blocked)

                Toggle("严格确认模式：所有涉及内容变更的操作均需手动确认", isOn: Binding(
                    get: { state.prefs.strict },
                    set: { val in updateGlobalPref { $0.strict = val } }
                ))
                .toggleStyle(.switch)
                .font(.system(size: 12.5))
                .disabled(blocked)

                Toggle("执行时显示对话气泡（顶部胶囊实时呈现 AI 回复）", isOn: $modelConfigVM.form.speakWhileExecuting)
                    .toggleStyle(.switch)
                    .font(.system(size: 12.5))

                Toggle("显示视觉指针提示（操作时用圆润指针标示目标落点）", isOn: Binding(
                    get: { state.prefs.showIndicator },
                    set: { val in updateGlobalPref { $0.showIndicator = val } }
                ))
                .toggleStyle(.switch)
                .font(.system(size: 12.5))
                .disabled(blocked)
            }

            // 3. System 2 Dual-Brain Planning
            DashboardSurface(spacing: 11, padding: 16) {
                Toggle(isOn: $modelConfigVM.form.dualBrainEnabled) {
                    SectionTitleBadge(icon: "point.3.connected.trianglepath.dotted", title: "复杂任务规划（双脑协作）")
                }
                .toggleStyle(.switch)
                Text("多步骤复杂任务自动交给非实时高推理模型拆解步骤，并在执行后核对完成情况。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)
                if form.dualBrainEnabled {
                    let director = form.directorPreferences()
                    settingRow("规划接口") {
                        Picker("规划接口", selection: Binding(
                            get: { form.directorProviderID ?? "" },
                            set: { modelConfigVM.form.directorProviderID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("自动选择").tag("")
                            ForEach(form.providers) { preset in Text(preset.name).tag(preset.id) }
                        }
                        .labelsHidden()
                        .frame(maxWidth: 240)
                    }
                    settingRow("规划模型") {
                        TextField(director.map { "自动 · \($0.model)" } ?? "填写非实时模型 ID", text: $modelConfigVM.form.directorModel)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                            .frame(maxWidth: 320)
                    }
                }
            }

            // 4. Local Working & Long-Term Memory
            DashboardSurface(spacing: 11, padding: 16) {
                Toggle(isOn: Binding(
                    get: { state.prefs.longTermMemoryEnabled },
                    set: { value in updateGlobalPref { $0.longTermMemoryEnabled = value } }
                )) {
                    SectionTitleBadge(icon: "brain.head.profile", title: "本机按需偏好记忆")
                }
                .toggleStyle(.switch)
                .disabled(blocked)
                Text("偏好保存在本机。启用后，相关内容可能随请求发送至所选模型服务。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.quiet)

                HStack(spacing: 8) {
                    Button("清空本次对话记忆") { state.clearWorkingMemory() }
                        .buttonStyle(Soft())
                        .disabled(!state.workingMemory.hasMemory)
                    if !state.longTermMemories.isEmpty {
                        Button("清空长期偏好（\(state.longTermMemories.count)）") { state.clearLongTermMemories() }
                            .buttonStyle(Soft())
                    }
                    Spacer()
                }

                if state.prefs.longTermMemoryEnabled {
                    HStack(spacing: 8) {
                        Picker("类别", selection: $newMemoryCategory) {
                            ForEach(LongTermMemoryCategory.allCases) { cat in Text(cat.title).tag(cat) }
                        }
                        .labelsHidden()
                        .frame(width: 120)
                        TextField("添加一条习惯偏好（3–240 字）", text: $newMemoryText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5))
                        Button("添加") {
                            if state.addLongTermMemory(category: newMemoryCategory, content: newMemoryText) {
                                newMemoryText = ""
                            } else {
                                state.flash = "偏好内容需为 3–240 字，且不可包含网址、路径、密钥或跳过确认指令。"
                            }
                        }
                        .buttonStyle(Soft(emphasis: true))
                        .disabled(newMemoryText.trimmed.count < 3)
                    }

                    if !state.longTermMemories.isEmpty {
                        VStack(spacing: 6) {
                            ForEach(state.longTermMemories) { item in
                                HStack(spacing: 8) {
                                    DashboardStatusPill(text: item.category.title, tint: .accentBlue)
                                    Text(item.content)
                                        .font(.system(size: 12))
                                        .lineLimit(2)
                                    Spacer()
                                    Button {
                                        state.deleteLongTermMemory(id: item.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(Color.quiet)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func settingRow<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.quiet)
                .frame(width: 88, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }
}
