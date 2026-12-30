import SwiftUI
import AppKit

struct ModelConfigView: View {
    @ObservedObject var state: Session
    @ObservedObject var viewModel: ModelConfigViewModel
    @ViewState private var clearSlot: ModelSlot?
    @ViewState private var confirmDiscard = false
    @ViewState private var nextAction: (() -> Void)?
    @ViewState private var newMemoryText = ""
    @ViewState private var newMemoryCategory: LongTermMemoryCategory = .workflowStyle

    private var form: Preferences { viewModel.form }
    private var rtc: Bool { form.usesWebRTCVoiceSession }
    private var usesRealtimeWS: Bool { rtc && form.realtimeVoiceTransport == .realtimeWS }
    private var activeRealtimeModelID: String {
        let speech = form.customSpeechModel.trimmed
        if (rtc && !viewModel.linked && !speech.isEmpty) ||
            (!speech.isEmpty && (rtc || form.speechRoute != .system) && DiscoveredModel.isOpenAILive(speech)) {
            return speech
        }
        return form.model
    }
    private var isOpenAILiveActive: Bool {
        let speechActive = rtc || form.speechRoute != .system
        return DiscoveredModel.isOpenAILive(activeRealtimeModelID) ||
            DiscoveredModel.isOpenAILive(form.model) ||
            (speechActive && DiscoveredModel.isOpenAILive(form.customSpeechModel))
    }
    private var blocked: Bool { state.busy || state.listening || state.testing }
    private var webRTCStatus: String? {
        guard rtc, let status = state.webRTCStatusText else { return nil }
        if !viewModel.editsCurrentWebRTC(state) {
            return "当前仍使用原方案 · \(status)。草稿尚未生效。"
        }
        return "当前连接 · \(status)"
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.channelTab != .overview { detailHeader }
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    switch viewModel.channelTab {
                    case .overview: overview
                    case .speech: speechEditor
                    case .brain: visionEditor
                    case .advanced: advancedEditor
                    }
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 4)
                .padding(.bottom, 8)
            }
            .id(viewModel.channelTab)
            Divider()
            saveBar
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            viewModel.loadIfNeeded(from: state)
            viewModel.refreshChatGPTStatus()
        }
        .alert("放弃未保存的修改？", isPresented: $confirmDiscard) {
            Button("取消", role: .cancel) { nextAction = nil }
            Button("放弃修改", role: .destructive) { nextAction?(); nextAction = nil }
        } message: {
            Text("已保存的方案与密钥都会保留。")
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
                viewModel.feedback = .init(text: "已清除密钥", isPositive: true)
            }
        } message: { slot in
            Text("其他使用此地址的方案也会受影响。\n\(viewModel.endpoint(slot))")
        }
    }

    private func replacingDraft(_ action: @escaping () -> Void) {
        if viewModel.hasChanges {
            nextAction = action
            confirmDiscard = true
        } else { action() }
    }

    private var detailHeader: some View {
        HStack(spacing: 8) {
            Button { viewModel.channelTab = .overview } label: {
                Label("方案", systemImage: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.menuLink)
            }
            .buttonStyle(.plain)
            Spacer()
            Text(form.profileTitle).font(.system(size: 11)).foregroundStyle(Color.quiet)
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 110, alignment: .trailing)
        }
        .overlay {
            Text(viewModel.channelTab == .speech && rtc ? "实时音视频" : viewModel.channelTab.rawValue)
                .font(.system(size: 13, weight: .semibold))
        }
        .padding(.horizontal, 17)
        .frame(height: 27)
    }

    private var saveBar: some View {
        HStack(spacing: 7) {
            Group {
                if blocked {
                    Text("停止聆听或任务后可应用").foregroundStyle(Color.orange)
                } else if let feedback = viewModel.feedback {
                    Text(feedback.text).foregroundStyle(feedback.isPositive ? Color.menuLink : Color.orange)
                        .help(feedback.text)
                } else if viewModel.hasChanges {
                    Label("有未保存的修改", systemImage: "pencil").foregroundStyle(Color.quiet)
                } else {
                    Label("密钥仅存于本机", systemImage: "lock").foregroundStyle(Color.quiet)
                }
            }
            .font(.system(size: 11, weight: .medium)).lineLimit(2)
            Spacer(minLength: 0)
            Button("还原") { viewModel.syncSavedForm(from: state) }
                .buttonStyle(Soft()).disabled(!viewModel.hasChanges).opacity(viewModel.hasChanges ? 1 : 0.5)
            Button("保存并启用") { viewModel.apply(to: state) }
                .buttonStyle(Filled(small: true)).disabled(blocked).opacity(blocked ? 0.5 : 1)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 8)
    }

    // MARK: - Profile overview

    @ViewBuilder private var overview: some View {
        HStack(spacing: 8) {
            Menu {
                Text(state.prefs.hasModelSettings ? "已保存的方案" : "还没有保存方案")
                if state.prefs.hasModelSettings {
                    Button { replacingDraft { viewModel.syncSavedForm(from: state) } } label: {
                        Label(state.prefs.profileTitle, systemImage: "checkmark")
                    }
                }
                ForEach(state.prefs.otherProfiles) { profile in
                    Button(profile.name) {
                        replacingDraft { viewModel.switchProfile(profile.name, in: state) }
                    }.disabled(blocked)
                }
                if !form.otherProfiles.isEmpty {
                    Divider()
                    Menu("移除其他方案") {
                        ForEach(form.otherProfiles) { profile in
                            Button(profile.name, role: .destructive) {
                                viewModel.form.otherProfiles.removeAll { $0.id == profile.id }
                                viewModel.feedback = .init(text: "保存后移除，密钥保留", isPositive: false)
                            }
                        }
                    }
                }
            } label: { Label("我的方案", systemImage: "folder") }
            .fixedSize()
            .help("切换或移除已保存的方案")
            Spacer(minLength: 0)
            if state.prefs.hasModelSettings {
                Button {
                    replacingDraft { viewModel.beginProfile(from: state, copy: true) }
                } label: { Label("复制", systemImage: "doc.on.doc") }
                    .buttonStyle(Soft()).help("复制已启用方案，分别调整语音或视觉")
            }
            Button {
                replacingDraft { viewModel.beginProfile(from: state, copy: false) }
            } label: {
                Label("空白导入", systemImage: "plus")
            }.buttonStyle(Soft(emphasis: true))
        }
        RecessedFieldShell {
            HStack(spacing: 10) {
                Text("方案名称").font(.system(size: 11.5)).foregroundStyle(Color.quiet)
                TextField("方案名称", text: $viewModel.form.profileName,
                          prompt: Text(form.profileTitle).foregroundColor(.quiet))
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .accessibilityLabel("方案名称")
                Image(systemName: "pencil").font(.system(size: 11)).foregroundStyle(Color.quiet)
            }
        }
        HStack(spacing: 8) {
            modeButton(true, title: "WebRTC", subtitle: "实时音视频", icon: "waveform")
            modeButton(false, title: "ASR + 视觉", subtitle: "语音转文字", icon: "text.bubble")
        }
        if isOpenAILiveActive {
            openAILiveBillingPill
        }
        if rtc {
            hint(webRTCStatus ?? (form.allowsWebRTCScreen
                ? "已允许实时模型看画面，连接后根据模型能力自动启用 Live。"
                : "WebRTC 仅接收语音。可在实时模型中允许共享画面。"))
        } else {
            hint("用系统听写、HTTP 或 WebSocket 识别语音，再交给视觉模型。")
        }
        Card(0, padding: 0) {
            detailRow(.speech, icon: "waveform", title: rtc ? "实时模型" : "语音识别",
                      value: form.speechTitle, badge: usesRealtimeWS ? "Realtime WS" : form.speechRoute.title)
            Divider().padding(.leading, 48)
            detailRow(.brain, icon: "viewfinder", title: "视觉模型",
                      value: form.visionTitle.isEmpty && form.activeProvider.isChatGPTSubscription
                        ? (viewModel.chatgptStatus.ready ? "选择模型" : "待登录 GPT 订阅")
                        : form.visionTitle,
                      badge: visionBadge)
            Divider().padding(.leading, 48)
            detailRow(.advanced, icon: "slider.horizontal.3", title: "高级设置",
                      value: "动作输出、思考等级与任务规划", badge: form.effectiveOutputMode.shortBadge)
        }
    }

    private var visionBadge: String {
        if isOpenAILiveActive && form.activeGroundingProvider == nil && viewModel.linked { return "API Key" }
        if viewModel.linked && form.activeGroundingProvider == nil { return "共用模型" }
        if !viewModel.linked && form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider?.isChatGPTSubscription == true {
            return "GPT 订阅"
        }
        if DiscoveredModel.isOpenAILive(form.model) { return "API Key" }
        if form.activeProvider.isChatGPTSubscription { return "GPT 订阅" }
        if form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider?.isChatGPTSubscription == true {
            return "GPT 订阅"
        }
        let proto = form.apiProtocol.isRealtimeProtocol ? (form.activeGroundingProvider?.apiProtocol ?? form.apiProtocol) : form.apiProtocol
        return proto.isRealtimeProtocol ? "WebSocket" : proto.shortTitle
    }

    private var openAILiveBillingPill: some View {
        Label("API Key · 按分钟计费", systemImage: "dollarsign.circle.fill")
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 7.5)
            .padding(.vertical, 2.5)
            .background(Color.orange.opacity(0.14), in: Capsule())
            .overlay(Capsule().stroke(Color.orange.opacity(0.32), lineWidth: 0.7))
            .help("OpenAI Live API 使用 API Key 按分钟计费，不属于 GPT 订阅额度。")
    }

    private func modeButton(_ isRTC: Bool, title: String, subtitle: String, icon: String) -> some View {
        let selected = isRTC == rtc
        return Button { viewModel.chooseMode(realtime: isRTC) } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(selected ? Color.menuLink : Color.quiet)
                    .frame(width: 23)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 13, weight: .semibold))
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(Color.quiet)
                }
                Spacer(minLength: 1)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.menuLink : Color.quiet.opacity(0.5))
            }
            .padding(.horizontal, 12).frame(height: 60)
            .background(selected ? Color.lightSea : Color.tile, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(selected ? Color.menuLink.opacity(0.7) : Color.rule, lineWidth: 1))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func detailRow(_ tab: ConfigChannelTab, icon: String, title: String, value: String, badge: String) -> some View {
        Button { viewModel.channelTab = tab } label: {
            HStack(spacing: 9) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 28, height: 28).foregroundStyle(Color.menuLink)
                    .background(Color.lightSea, in: RoundedRectangle(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 12.5, weight: .semibold))
                    Text(value.isEmpty ? "添加模型与接口" : value)
                        .foregroundStyle(value.isEmpty ? Color.menuLink : Color.quiet)
                        .font(.system(size: 11.5)).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Text(badge).foregroundStyle(Color.quiet).font(.system(size: 11)).fixedSize()
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color.quiet)
            }.padding(.horizontal, 11).frame(height: 54).contentShape(Rectangle())
        }.buttonStyle(.plain).help(value.isEmpty ? title : value)
    }

    // MARK: - Channels

    private var sharingHint: String {
        if !form.allowsWebRTCScreen {
            return "此方案的实时通道只接收语音。执行操作时，视觉模型仍会收到画面。"
        }
        if viewModel.editsCurrentWebRTC(state), state.prefs.allowsWebRTCScreen, state.busy || state.listening {
            return "关闭会立即停止当前聆听和任务，其他修改仍需保存。"
        }
        let prefix = viewModel.hasChanges ? "保存后，" : ""
        return prefix + "支持看屏时自动启用 Live，按需发送画面。接口未声明视觉能力时，首次连接会用一张测试图验证，可能计费。"
    }

    @ViewBuilder private var speechEditor: some View {
        if rtc {
            Card(9, padding: 12) {
                HStack {
                    SectionTitleBadge(
                        icon: "waveform",
                        title: usesRealtimeWS
                            ? (viewModel.linked ? "Realtime WS · 共用实时模型" : "Realtime WS · 独立语音")
                            : (viewModel.linked ? "WebRTC · 共用实时模型" : "WebRTC · 独立语音")
                    )
                    Spacer(minLength: 1)
                    let saved = form.providers.filter { $0.apiProtocol == .webrtc }
                    if saved.count > (viewModel.linked ? 1 : 0) {
                        Menu("已有接口") {
                            ForEach(saved) { provider in
                                Button(provider.name + " · " + provider.model) {
                                    viewModel.useRealtimeProvider(provider)
                                }
                            }
                        }.fixedSize().controlSize(.small)
                    }
                }
                if isOpenAILiveActive {
                    openAILiveBillingPill
                }
                Toggle("允许实时模型看画面", isOn: Binding(
                    get: { form.allowsWebRTCScreen },
                    set: { viewModel.setWebRTCScreenAllowed($0, in: state) }
                ))
                .toggleStyle(.switch).controlSize(.small)
                .font(.system(size: 12, weight: .medium))
                hint(sharingHint)
                if let webRTCStatus { hint(webRTCStatus) }
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text("全双工传输方式")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                    Picker("全双工传输方式", selection: $viewModel.form.realtimeVoiceTransport) {
                        Text("自动").tag(RealtimeVoiceTransport.auto)
                        Text("WebRTC").tag(RealtimeVoiceTransport.webrtc)
                        Text("WS").tag(RealtimeVoiceTransport.realtimeWS)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .accessibilityLabel("全双工传输方式")
                    hint("若 WebRTC 出现静默卡顿可切 WS")
                }
                Divider()
                if viewModel.linked {
                    serviceFields(.primary)
                    if Vault.hasDedicatedSpeechKey(form.activeEndpoint) || !viewModel.speechKeyInput.isEmpty {
                        keyField(.speech, label: "语音密钥")
                    }
                } else {
                    serviceFields(.speech)
                }
                hint(usesRealtimeWS
                     ? "通过 Realtime WebSocket 直连全双工语音；地址留空时自动推导。"
                     : "需要支持 SDP 协商和实时转写事件。信令地址留空时自动推导。")
            }
            Button("选择视觉模型与连接方式", systemImage: "viewfinder") { viewModel.channelTab = .brain }
                .buttonStyle(Soft(emphasis: true))
        } else {
            Card(10, padding: 12) {
                HStack {
                    SectionTitleBadge(icon: "waveform", title: "语音识别")
                    Spacer(minLength: 1)
                    Menu("常用语音预设") {
                        ForEach(SpeechQuickPreset.allCases) { preset in
                            if preset == .customWebSocket { Divider() }
                            Button(preset.title) {
                                viewModel.applySpeechPreset(preset)
                            }
                        }
                    }
                    .fixedSize()
                    .controlSize(.small)
                }
                Picker("识别方式", selection: Binding(get: { form.speechRoute }, set: { viewModel.selectSpeech($0) })) {
                    ForEach(SpeechRoute.allCases.filter { $0 != .webRTC }) { route in
                        Text(route.title).tag(route)
                    }
                }.labelsHidden().pickerStyle(.segmented)
                if form.speechRoute == .system {
                    SectionTitleBadge(icon: "mic", title: "macOS 系统听写")
                    hint("使用系统中文语音识别，无需填写模型和密钥。请在系统权限中开启麦克风和语音识别。")
                    Button("查看系统权限") { state.page = .access }.buttonStyle(Soft())
                } else {
                    serviceFields(.speech)
                    if form.usesArkPlanASR {
                        hint("豆包双向流式识别使用固定模型，无需获取模型列表。说话时实时转写，停顿后自动校正。")
                    } else if form.speechRoute == .webSocket {
                        labeledField("转写模型") {
                            input("选填，服务另需转写模型时填写", text: $viewModel.form.customTranscriptionModel)
                        }
                        hint("使用实时事件流接收转写。直连地址留空时自动推导 WebSocket 路径。")
                    } else {
                        hint("语音按停顿分段，发送至兼容 /audio/transcriptions 的接口。")
                    }
                }
            }
            Button("改用 WebRTC 实时音视频") { viewModel.chooseMode(realtime: true) }
                .buttonStyle(Soft(emphasis: true))
        }
    }

    @ViewBuilder private var visionEditor: some View {
        if rtc {
            Picker("视觉来源", selection: Binding(get: { viewModel.linked }, set: { viewModel.setLinked($0) })) {
                Text("共用实时模型").tag(true)
                Text("独立视觉模型").tag(false)
            }.labelsHidden().pickerStyle(.segmented)
        }
        if viewModel.linked {
            Card(8, padding: 12) {
                SectionTitleBadge(icon: "waveform", title: form.model.isEmpty ? "待导入实时模型" : form.model)
                if DiscoveredModel.isOpenAILive(form.model) {
                    openAILiveBillingPill
                }
                hint("视觉规划使用同一模型的 WebSocket 接口。如果实时服务仅支持语音，请选择独立视觉模型。")
                labeledField("视觉直连") {
                    input("选填，wss://…", text: Binding(
                        get: { form.activeProvider.visionWebSocketURL ?? "" },
                        set: { viewModel.form.activeProvider.visionWebSocketURL = $0.isEmpty ? nil : $0 }
                    ))
                }
                if !form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider == nil {
                    coordinateSpaceFields(coordinateSpaceBinding(for: .primary))
                }
                Button("编辑实时模型") { viewModel.channelTab = .speech }.buttonStyle(Soft(emphasis: true))
            }
        } else {
            Card(9, padding: 12) {
                Picker("认证方式", selection: Binding(
                    get: { form.activeProvider.authMode },
                    set: { viewModel.setVisionAuthMode($0) }
                )) {
                    Text("API 接口").tag(ProviderAuthMode.apiKey)
                    Text("GPT 订阅").tag(ProviderAuthMode.chatgptSubscription)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("视觉认证方式")

                if form.activeProvider.isChatGPTSubscription {
                    chatgptSubscriptionSection(for: .primary)
                } else {
                    providerPicker
                    Picker("视觉协议", selection: Binding(get: { form.apiProtocol }, set: { viewModel.setVisualProtocol($0) })) {
                        Text("Chat").tag(APIProtocol.chat)
                        Text("Responses").tag(APIProtocol.responses)
                        Text("WebSocket").tag(APIProtocol.realtime)
                    }.labelsHidden().pickerStyle(.segmented)
                    serviceFields(.primary)
                    if !form.apiProtocol.isRealtimeProtocol {
                        labeledField("备用模型") { input("选填，同一接口的模型 ID", text: $viewModel.form.activeProvider.fallbackModel) }
                        coordinateSpaceFields(coordinateSpaceBinding(for: .primary))
                    }
                    hint(form.apiProtocol.isRealtimeProtocol
                         ? "需要支持实时图像输入与工具调用的 WebSocket 服务。"
                         : "使用支持图片输入的 \(form.apiProtocol.pathSuffix) 接口。")
                }
            }
        }
        if form.apiProtocol.isRealtimeProtocol && !form.activeProvider.isChatGPTSubscription { groundingEditor }
    }

    @ViewBuilder private func chatgptSubscriptionSection(for slot: ModelSlot) -> some View {
        let isGrounding = slot == .grounding
        let currentModel = isGrounding ? (form.activeGroundingProvider?.model ?? form.activeProvider.fallbackModel) : form.model
        VStack(alignment: .leading, spacing: 9) {
            if viewModel.chatgptBusy {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(viewModel.chatgptMessage.isEmpty ? "正在处理 GPT 订阅登录…" : viewModel.chatgptMessage)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                    Button("取消") {
                        viewModel.cancelChatGPTLogin()
                    }
                    .buttonStyle(Soft())
                }
            } else if viewModel.chatgptStatus.signedIn {
                HStack(spacing: 6) {
                    Circle()
                        .fill(viewModel.chatgptStatus.ready ? Color.green.opacity(0.85) : Color.orange)
                        .frame(width: 6.5, height: 6.5)
                    Text(viewModel.chatgptStatus.email.trimmed.isEmpty ? "已登录" : viewModel.chatgptStatus.email.trimmed)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    Button("查看额度") {
                        if let url = URL(string: ChatGPTSubscriptionManager.usageURL) {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(Soft())
                    Button("切换账号") {
                        viewModel.loginChatGPT(fresh: true)
                    }
                    .buttonStyle(Soft())
                    .disabled(blocked)
                    Button("退出登录") {
                        viewModel.logoutChatGPT()
                    }
                    .buttonStyle(Soft())
                    .disabled(blocked)
                }
            } else {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("GPT 订阅账号")
                            .font(.system(size: 12, weight: .semibold))
                        Text("通过官方浏览器授权登录")
                            .font(.system(size: 10.5))
                            .foregroundStyle(Color.quiet)
                    }
                    Spacer(minLength: 4)
                    Button("登录 GPT 订阅") {
                        viewModel.loginChatGPT(fresh: false)
                    }
                    .buttonStyle(Filled(small: true))
                    .disabled(blocked)
                }
            }

            if !viewModel.chatgptBusy {
                if let halted = viewModel.chatgptStatus.stoppedReason?.trimmed, !halted.isEmpty {
                    HStack(spacing: 6) {
                        Text(halted)
                            .font(.system(size: 11))
                            .foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("重新登录") {
                            viewModel.loginChatGPT(fresh: false)
                        }
                        .controlSize(.small)
                        .disabled(blocked)
                        Button("切换账号") {
                            viewModel.loginChatGPT(fresh: true)
                        }
                        .controlSize(.small)
                        .disabled(blocked)
                    }
                } else if viewModel.chatgptStatus.signedIn && !viewModel.chatgptStatus.hasDirectScope {
                    HStack(spacing: 6) {
                        Text("登录未授权 GPT 订阅调用权限，请重新登录并同意授权。")
                            .font(.system(size: 11))
                            .foregroundStyle(Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button("重新授权") {
                            viewModel.loginChatGPT(fresh: false)
                        }
                        .controlSize(.small)
                        .disabled(blocked)
                    }
                } else if !viewModel.chatgptMessage.trimmed.isEmpty {
                    Text(viewModel.chatgptMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider()

            let fetchedModels = viewModel.catalogSlot == slot ? viewModel.discoveredModels : []
            let modelBinding = providerText(slot, \.model)
            let isFetching = viewModel.catalogSlot == slot && viewModel.fetchingModels
            let modelLabel = isGrounding ? "定位模型" : "视觉模型"
            labeledField(modelLabel) {
                HStack(spacing: 6) {
                    if !fetchedModels.isEmpty {
                        let matchedCanonical = fetchedModels.first(where: { $0.id.caseInsensitiveCompare(currentModel) == .orderedSame })?.id
                        Picker(modelLabel, selection: Binding(
                            get: { matchedCanonical ?? currentModel },
                            set: { modelBinding.wrappedValue = $0 }
                        )) {
                            if currentModel.trimmed.isEmpty {
                                Text("选择模型").tag(currentModel)
                            } else if !fetchedModels.contains(where: { $0.id.caseInsensitiveCompare(currentModel) == .orderedSame }) {
                                Text(currentModel).tag(currentModel)
                            }
                            ForEach(fetchedModels) { item in
                                Text(item.id).tag(item.id)
                            }
                        }
                        .labelsHidden()
                        .accessibilityLabel(modelLabel)
                    } else {
                        input("登录后自动获取或输入模型 ID", text: modelBinding)
                            .accessibilityLabel(modelLabel)
                    }
                    Button(isFetching ? "刷新中" : "刷新") {
                        viewModel.fetchCatalog(slot)
                    }
                    .disabled(!viewModel.chatgptStatus.ready || isFetching || viewModel.chatgptBusy)
                    .help("刷新 GPT 订阅可用模型列表")
                }
            }

            if viewModel.catalogSlot == slot && !isFetching && fetchedModels.isEmpty && !viewModel.catalogStatus.trimmed.isEmpty {
                hint(viewModel.catalogStatus)
            }

            hint(isGrounding
                 ? "视觉定位使用 GPT 订阅，与实时语音通道独立鉴权。"
                 : "视觉推理使用 GPT 订阅；语音识别独立使用下方所选服务。")
        }
        .onAppear {
            viewModel.refreshChatGPTStatus()
            if viewModel.chatgptStatus.ready &&
                (viewModel.catalogSlot != slot || viewModel.discoveredModels.isEmpty) &&
                !viewModel.fetchingModels {
                viewModel.fetchCatalog(slot)
            }
        }
    }

    private var providerPicker: some View {
        let providers = form.providers.filter { $0.apiProtocol != .webrtc }
        return HStack(spacing: 7) {
            Menu {
                ForEach(providers) { item in
                    Button(item.name + (item.id == form.activeProviderID ? " ✓" : "")) {
                        viewModel.selectProvider(item.id, for: .primary)
                    }
                }
                Divider()
                Button("新增空白接口") { viewModel.addProvider(for: .primary) }
                Button("移除当前接口", role: .destructive) {
                    viewModel.removeProvider(form.activeProviderID)
                }.disabled(providers.count < 2)
            } label: { Label("接口", systemImage: "server.rack") }.fixedSize()
            input("接口名称", text: $viewModel.form.activeProvider.name)
            Button { viewModel.addProvider(for: .primary) } label: { Image(systemName: "plus") }
                .help("新增空白视觉接口")
        }
    }

    private var groundingEditor: some View {
        Card(9, padding: 12) {
            HStack {
                SectionTitleBadge(icon: "scope", title: "视觉定位")
                Spacer()
                Menu {
                    Button("使用主接口") {
                        viewModel.form.activeProvider.groundingProviderID = nil
                        viewModel.form.activeProvider.fallbackModel = ""
                    }
                    ForEach(form.providers.filter { !$0.apiProtocol.isRealtimeProtocol }) { provider in
                        Button(provider.name) { viewModel.selectProvider(provider.id, for: .grounding) }
                    }
                    Divider()
                    Button("新增独立定位接口") { viewModel.addProvider(for: .grounding) }
                } label: { Text(form.activeGroundingProvider?.name ?? "使用主接口").lineLimit(1) }
                    .frame(maxWidth: 185)
            }
            if let gp = form.activeGroundingProvider {
                Picker("定位认证", selection: Binding(
                    get: { gp.authMode },
                    set: { viewModel.setGroundingAuthMode($0) }
                )) {
                    Text("API 接口").tag(ProviderAuthMode.apiKey)
                    Text("GPT 订阅").tag(ProviderAuthMode.chatgptSubscription)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .accessibilityLabel("定位认证方式")

                if gp.isChatGPTSubscription {
                    chatgptSubscriptionSection(for: .grounding)
                    coordinateSpaceFields(coordinateSpaceBinding(for: .grounding))
                } else {
                    labeledField("接口名称") { input("名称", text: providerText(.grounding, \.name)) }
                    Picker("定位协议", selection: Binding(get: { gp.apiProtocol }, set: { proto in
                        viewModel.updateProvider(.grounding) { $0.apiProtocol = proto }
                    })) {
                        Text("Chat").tag(APIProtocol.chat)
                        Text("Responses").tag(APIProtocol.responses)
                    }.labelsHidden().pickerStyle(.segmented)
                    serviceFields(.grounding)
                    coordinateSpaceFields(coordinateSpaceBinding(for: .grounding))
                }
            } else {
                labeledField("定位模型") {
                    input("选填，留空由实时模型定位", text: Binding(
                        get: { form.activeProvider.fallbackModel },
                        set: { text in
                            viewModel.form.activeProvider.fallbackModel = text
                            if !viewModel.form.activeProvider.capabilities.coordinateSpaceOverridden {
                                let clean = text.trimmed
                                if !clean.isEmpty && !DiscoveredModel.isRealtimeVision(clean) {
                                    viewModel.form.activeProvider.capabilities.coordinateSpace = ProviderCapabilities.inferredCoordinateSpace(model: clean)
                                } else {
                                    viewModel.form.activeProvider.capabilities.coordinateSpace = .norm1000
                                }
                            }
                        }
                    ))
                }
                if !form.activeProvider.fallbackModel.trimmed.isEmpty &&
                    !DiscoveredModel.isRealtimeVision(form.activeProvider.fallbackModel) {
                    coordinateSpaceFields(coordinateSpaceBinding(for: .primary))
                }
                hint("可用同一接口的非实时模型辅助定位，也可另选服务。")
            }
        }
    }

    private func coordinateSpaceBinding(for slot: ModelSlot) -> Binding<ProviderCapabilities.CoordinateSpace> {
        Binding(
            get: {
                let provider = slot == .grounding ? (form.activeGroundingProvider ?? form.activeProvider) : form.activeProvider
                return provider.capabilities.coordinateSpace
            },
            set: { space in
                viewModel.updateProvider(slot) {
                    $0.capabilities.coordinateSpace = space
                    $0.capabilities.coordinateSpaceOverridden = true
                }
            }
        )
    }

    @ViewBuilder private func coordinateSpaceFields(_ selection: Binding<ProviderCapabilities.CoordinateSpace>) -> some View {
        labeledField("坐标系") {
            Picker("坐标系", selection: selection) {
                Text("0..1000 归一化（默认）").tag(ProviderCapabilities.CoordinateSpace.norm1000)
                Text("原图像素 W×H（适配像素坐标模型）").tag(ProviderCapabilities.CoordinateSpace.imagePixels)
            }
            .labelsHidden()
            .accessibilityLabel("坐标系")
        }
        hint("0..1000 适用于归一化坐标模型（如豆包/千问）；原图像素 W×H 让像素坐标模型（如 DeepSeek/GLM/OpenAI）输出精确图像像素，零纵横比畸变。")
    }

    // MARK: - Reusable endpoint and catalog editor

    private func providerText(_ slot: ModelSlot, _ path: WritableKeyPath<ProviderPreset, String>) -> Binding<String> {
        Binding(get: {
            if slot == .grounding, let gp = form.activeGroundingProvider {
                let value = gp[keyPath: path]
                if path == \.model && value.isEmpty {
                    return form.activeProvider.fallbackModel
                }
                return value
            }
            return form.activeProvider[keyPath: path]
        }, set: { text in
            viewModel.updateProvider(slot) { provider in
                let previousModel = provider.model
                provider[keyPath: path] = text
                if path == \.model {
                    ModelConfigViewModel.refreshInferredCapabilities(of: &provider, previousModel: previousModel)
                }
            }
            if slot == .grounding && path == \.model && form.activeGroundingProvider != nil {
                viewModel.form.activeProvider.fallbackModel = text
            }
        })
    }

    @ViewBuilder private func serviceFields(_ slot: ModelSlot) -> some View {
        let speech = slot == .speech
        let address = Binding<String>(
            get: { speech ? form.customSpeechEndpoint : viewModel.endpoint(slot) },
            set: { viewModel.editAddress($0, for: slot) }
        )
        let live = speech ? form.speechRoute != .http : slot == .primary && form.apiProtocol.isRealtimeProtocol
        let sdp = rtc && !usesRealtimeWS && (speech || viewModel.linked)
        let model = speech ? $viewModel.form.customSpeechModel : (
            slot == .grounding
                ? (form.activeGroundingProvider != nil ? providerText(.grounding, \.model) : $viewModel.form.activeProvider.fallbackModel)
                : providerText(.primary, \.model)
        )
        let addressPrompt: String = {
            if speech {
                if form.activeProvider.isChatGPTSubscription {
                    return "请输入语音服务 WebSocket / HTTP 地址（独立于 GPT 订阅）"
                }
                if !form.activeEndpoint.trimmed.isEmpty {
                    return "留空复用视觉服务地址"
                }
            }
            return "https://…/v1"
        }()
        labeledField("服务地址") {
            input(addressPrompt, text: address)
                .accessibilityLabel("服务地址")
        }
        if speech && form.usesArkPlanASR {
            labeledField("直连地址") {
                Text(ArkSpeech.endpoint)
                    .font(.system(size: 10.5, design: .monospaced))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        } else if live {
            labeledField(sdp ? "信令地址" : "直连地址") {
                input(sdp ? "选填，https://…" : "选填，wss://…", text: speech ? $viewModel.form.customSpeechRealtimeURL : Binding(
                    get: { form.activeProvider.realtimeURLOverride ?? "" },
                    set: { viewModel.form.activeProvider.realtimeURLOverride = $0.isEmpty ? nil : $0 }
                )).accessibilityLabel(sdp ? "信令地址" : "直连地址")
            }
        }
        keyField(slot, label: "API 密钥")
        if speech && form.usesArkPlanASR {
            labeledField("模型 ID") {
                Text(ArkSpeech.modelName).font(.system(size: 12, weight: .medium, design: .monospaced))
                    .textSelection(.enabled)
                Spacer()
                Label("豆包双向流式", systemImage: "waveform")
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(Color.menuLink)
            }
        } else {
            labeledField("模型 ID") {
                HStack(spacing: 6) {
                    input("手动输入或从列表选择", text: model).accessibilityLabel("模型 ID")
                    Button(viewModel.catalogSlot == slot && viewModel.fetchingModels ? "获取中" : "获取") {
                        viewModel.fetchCatalog(slot)
                    }
                    .disabled(viewModel.endpoint(slot).trimmed.isEmpty || (viewModel.catalogSlot == slot && viewModel.fetchingModels))
                    .help("从当前接口获取 /models 列表")
                }
            }
            if viewModel.catalogSlot == slot { catalog(slot, model: model) }
        }
    }

    private func keyField(_ slot: ModelSlot, label: String) -> some View {
        let endpoint = viewModel.endpoint(slot)
        let speech = slot == .speech
        let isChatGPTVision = form.activeProvider.isChatGPTSubscription
        let usesChatGPTSub = isChatGPTVision || (form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider?.isChatGPTSubscription == true)
        let hasKey = speech ? Vault.hasDedicatedSpeechKey(endpoint) : Vault.hasSavedKey(endpoint)
        let shares = speech && !usesChatGPTSub && (Vault.speechConfigured(endpoint, allowSharedLLMFallback: true) ||
            (!viewModel.apiKeyInput.isEmpty && endpoint == form.activeEndpoint))
        let prompt = hasKey ? "已在本机保存，留空保留" : (Endpoint.isLocal(endpoint) ? "本地服务可留空" : (shares ? "留空复用同地址密钥" : "粘贴 API Key"))
        let key = speech ? $viewModel.speechKeyInput : (slot == .grounding ? $viewModel.groundingKeyInput : $viewModel.apiKeyInput)
        return VStack(alignment: .leading, spacing: 5) {
            labeledField(label) {
                HStack(spacing: 5) {
                    SecureField(prompt, text: key)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11.5))
                        .accessibilityLabel(label)
                        .help(speech
                              ? (usesChatGPTSub ? "语音服务 API 密钥（独立于 GPT 订阅）" : "独立语音密钥优先，留空可复用相同地址的模型密钥")
                              : "使用相同服务地址的方案共用密钥")
                        .onChange(of: key.wrappedValue) { _, _ in viewModel.feedback = nil }
                    if hasKey && key.wrappedValue.isEmpty {
                        Button("清除") { clearSlot = slot }
                            .disabled(blocked)
                    }
                }
            }
            if speech && !usesChatGPTSub && Vault.hasDedicatedSpeechKey(endpoint) && Vault.hasSavedKey(endpoint) {
                HStack(spacing: 6) {
                    Label("独立语音密钥生效中", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.orange)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .help("当前地址同时保存了主密钥与独立语音密钥；若语音鉴权 401，可点击右侧复用主密钥。")
                    Spacer(minLength: 4)
                    Button("复用主密钥") {
                        viewModel.reusePrimaryKeyForSpeech(endpoint: endpoint, in: state)
                    }
                    .controlSize(.small)
                    .disabled(blocked)
                }
                .padding(.leading, 62)
            }
        }
    }

    private func catalog(_ slot: ModelSlot, model: Binding<String>) -> some View {
        let results = ModelCatalogClient.filter(viewModel.modelQuery, capability: viewModel.capabilityFilter,
                                                in: viewModel.discoveredModels)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Text(viewModel.fetchingModels ? "正在获取模型…" : viewModel.catalogStatus)
                    .font(.system(size: 11)).foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button { viewModel.resetCatalog() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help("收起模型列表")
            }
            if !viewModel.quickPickModels.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("常用模型快捷选择")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 135), spacing: 6)], alignment: .leading, spacing: 6) {
                        ForEach(viewModel.quickPickModels) { item in
                            let selected = item.id == model.wrappedValue
                            Button {
                                viewModel.applyQuickPickModel(item, for: slot)
                            } label: {
                                HStack(spacing: 4) {
                                    Text(item.id)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 2)
                                    Text(selected ? "已选" : item.capability.badge)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(selected ? Color.menuLink : Color.quiet)
                                }
                                .padding(.horizontal, 8)
                                .frame(height: 25)
                                .background(selected ? Color.lightSea : Color.pane.opacity(0.65),
                                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(selected ? Color.menuLink.opacity(0.7) : Color.rule, lineWidth: 0.8)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help(item.id)
                        }
                    }
                }
            }
            if !viewModel.discoveredModels.isEmpty {
                HStack {
                    input("搜索模型", text: $viewModel.modelQuery)
                    Picker("类型", selection: $viewModel.capabilityFilter) {
                        ForEach(ModelCapabilityFilter.allCases) { filter in Text(filter.title).tag(filter) }
                    }.labelsHidden().frame(width: 90)
                }
                if results.isEmpty { hint("没有符合条件的模型。") }
                else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(results) { item in
                                HStack {
                                    Button {
                                        viewModel.applyQuickPickModel(item, for: slot)
                                    } label: {
                                        HStack {
                                            Text(item.id).lineLimit(1).truncationMode(.middle)
                                                .font(.system(size: 11, design: .monospaced))
                                            Spacer(minLength: 2)
                                            Text(item.id == model.wrappedValue ? "已选" : (DiscoveredModel.isSpeechASR(item.id) ? "ASR" : item.capability.badge))
                                                .font(.system(size: 10)).foregroundStyle(Color.menuLink)
                                        }.contentShape(Rectangle())
                                    }.buttonStyle(.plain).help(item.id)
                                    if slot == .primary && item.canImportAsMainBrain && item.capability != .realtime {
                                        Button(form.apiProtocol.isRealtimeProtocol ? "定位" : "备用") {
                                            viewModel.setDiscoveredAsFallbackModel(item)
                                        }.controlSize(.small)
                                    }
                                }
                                .padding(.horizontal, 7).frame(height: 26)
                                .background(item.id == model.wrappedValue ? Color.lightSea : Color.pane.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                            }
                        }
                    }.frame(height: min(116, CGFloat(results.count) * 29))
                }
            }
        }
    }

    private func labeledField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.quiet).frame(width: 56, alignment: .leading)
            content()
        }
    }

    private func input(_ prompt: String, text: Binding<String>) -> some View {
        TextField(prompt, text: text)
            .font(.system(size: 11.5)).textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(Color.quiet)
            .fixedSize(horizontal: false, vertical: true).lineSpacing(2)
    }

    // MARK: - Optional model behavior

    private var advancedEditor: some View {
        let hasTarget = form.apiProtocol.isRealtimeProtocol && form.activeGroundingProvider != nil
        let slot: ModelSlot = hasTarget ? .grounding : .primary
        let target = hasTarget ? (form.activeGroundingProvider ?? form.activeProvider) : form.activeProvider
        let info = DiscoveredModel.thinkingSupport(for: form.activeProvider,
                                                  groundingPreset: form.activeGroundingProvider,
                                                  groundingModel: form.effectiveGroundingModel)
        let director = form.directorPreferences()
        let liveOnly = form.apiProtocol.isRealtimeProtocol && (form.effectiveGroundingModel.isEmpty ||
                                                               DiscoveredModel.isRealtimeVision(form.effectiveGroundingModel))
        let isChatGPT = target.isChatGPTSubscription
        let eligibleDirectors = form.providers.filter { !$0.isChatGPTSubscription && $0.apiProtocol != .webrtc }
        return VStack(spacing: 10) {
            Card(9, padding: 12) {
                SectionTitleBadge(icon: "curlybraces", title: "动作输出与思考")
                if liveOnly {
                    hint("实时模型通过工具调用输出动作。配置独立定位模型后可以调整输出格式和思考等级。")
                } else {
                    if !isChatGPT {
                        labeledField("输出格式") {
                            Picker("输出格式", selection: Binding(get: {
                                target.useToolCalls && target.capabilities.supportsToolCalls
                            }, set: { useTools in
                                viewModel.updateProvider(slot) {
                                    $0.useToolCalls = useTools
                                    if useTools { $0.capabilities.supportsToolCalls = true }
                                }
                            })) {
                                Text("工具调用").tag(true)
                                Text("JSON").tag(false)
                            }.pickerStyle(.segmented).labelsHidden()
                        }
                    }
                    labeledField("思考等级") {
                        thinkingPicker(Binding(get: { target.thinking }, set: { mode in
                            viewModel.updateProvider(slot) { $0.thinking = mode }
                        })).disabled(!isChatGPT && !info.supported)
                    }
                    if isChatGPT {
                        hint("GPT 订阅模式自动使用 Responses 工具调用与 reasoning.effort 参数。")
                    } else {
                        labeledField("参数字段") {
                            Picker("参数字段", selection: Binding(get: { target.capabilities.thinkingParameterStyle }, set: { style in
                                viewModel.updateProvider(slot) {
                                    $0.capabilities.thinkingParameterStyle = style
                                    $0.capabilities.supportsThinking = style != .none
                                }
                            })) {
                                ForEach(ProviderCapabilities.ThinkingStyle.allCases) { style in Text(style.shortLabel).tag(style) }
                            }.labelsHidden()
                        }
                    }
                }
            }
            Card(9, padding: 12) {
                Toggle(isOn: $viewModel.form.dualBrainEnabled) {
                    SectionTitleBadge(icon: "point.3.connected.trianglepath.dotted", title: "复杂任务规划").frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("多步任务可交给另一个模型拆解，并在执行后检查结果。")
                if form.dualBrainEnabled {
                    labeledField("规划接口") {
                        Picker("规划接口", selection: Binding(
                            get: { eligibleDirectors.contains(where: { $0.id == form.directorProviderID }) ? (form.directorProviderID ?? "") : "" },
                            set: { viewModel.form.directorProviderID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("自动选择").tag("")
                            ForEach(eligibleDirectors) { preset in Text(preset.name).tag(preset.id) }
                        }.labelsHidden()
                    }
                    labeledField("规划模型") {
                        input(director.map { "自动 · \($0.model)" } ?? "填写非实时模型 ID", text: $viewModel.form.directorModel)
                    }
                    labeledField("思考等级") { thinkingPicker($viewModel.form.directorThinking) }
                    if director == nil { hint("尚未找到可用的非实时规划模型。") }
                }
            }
            Card(8, padding: 12) {
                Toggle(isOn: $viewModel.form.speakWhileExecuting) {
                    Text("执行时显示对话气泡").font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
            }
            Card(9, padding: 12) {
                Toggle(isOn: $viewModel.form.longTermMemoryEnabled) {
                    SectionTitleBadge(icon: "brain.head.profile", title: "按需长期偏好记忆").frame(maxWidth: .infinity, alignment: .leading)
                }.toggleStyle(.switch).controlSize(.small)
                hint("仅在本地保存稳定的风格与工具偏好，执行任务时按相关性按需召回，不堆积上下文。")
                HStack(spacing: 8) {
                    Button("清空本次对话记忆") {
                        state.clearWorkingMemory()
                    }
                    .buttonStyle(Soft())
                    .disabled(!state.workingMemory.hasMemory)
                    Spacer()
                    if !state.longTermMemories.isEmpty {
                        Button("清空长期记忆") {
                            state.clearLongTermMemories()
                        }
                        .buttonStyle(Soft())
                    }
                }
                if form.longTermMemoryEnabled {
                    HStack(spacing: 6) {
                        Picker("类别", selection: $newMemoryCategory) {
                            ForEach(LongTermMemoryCategory.allCases) { cat in
                                Text(cat.title).tag(cat)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 112)
                        input("添加偏好（如：剪辑偏爱蒙太奇节奏）", text: $newMemoryText)
                        Button("添加") {
                            let ok = state.addLongTermMemory(category: newMemoryCategory, content: newMemoryText)
                            if ok {
                                newMemoryText = ""
                            } else {
                                state.flash = "偏好内容需为 3–240 字，且不可包含网址、路径、密钥或跳过确认指令。"
                            }
                        }
                        .buttonStyle(Soft(emphasis: true))
                        .disabled(newMemoryText.trimmed.count < 3)
                    }
                    if state.longTermMemories.isEmpty {
                        hint("暂无已保存的长期偏好。你可在对话中说明习惯，或在此手动添加。")
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(state.longTermMemories) { item in
                                HStack(alignment: .center, spacing: 6) {
                                    Text(item.category.title)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(Color.menuLink)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.lightSea, in: Capsule())
                                    Text(item.content)
                                        .font(.system(size: 11))
                                        .foregroundStyle(Color.ink)
                                        .lineLimit(2)
                                    Spacer(minLength: 4)
                                    Button {
                                        state.deleteLongTermMemory(id: item.id)
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Color.quiet)
                                    }
                                    .buttonStyle(.plain)
                                    .help("删除该条偏好")
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                }
            }
        }
    }

    private func thinkingPicker(_ binding: Binding<ThinkingMode>) -> some View {
        Picker("思考等级", selection: Binding(get: {
            binding.wrappedValue == .on ? ThinkingMode.medium : binding.wrappedValue
        }, set: { binding.wrappedValue = $0 })) {
            ForEach(ThinkingMode.standardChoices) { level in Text(level.shortTitle).tag(level) }
        }.pickerStyle(.segmented).labelsHidden()
    }
}
