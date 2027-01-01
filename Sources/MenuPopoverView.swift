import SwiftUI
import AppKit

extension Color {
    static let menuLink = adaptive(0x005BC5, 0x67B6FF)
}

enum WorkbenchSection: String, CaseIterable, Identifiable {
    case home
    case models
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: return "控制台"
        case .models: return "模型方案"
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
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject private var updater = AutoUpdater.shared
    private let isUpdateEnabled: Bool = AutoUpdater.shared.eligibility.isEnabled
    private let currentVersionString: String = AutoUpdater.shared.currentVersionString
    var onInstallUpdate: (() -> Void)? = nil

    private var chatgptStatus: ChatGPTSubscriptionManager.Status {
        _ = modelConfigVM.chatgptStatus
        return ChatGPTSubscriptionManager.shared.currentStatus
    }

    private var usesChatGPTSubscription: Bool {
        state.prefs.activeProvider.isChatGPTSubscription ||
            (state.prefs.apiProtocol.isRealtimeProtocol && state.prefs.activeGroundingProvider?.isChatGPTSubscription == true)
    }

    private var chatgptNeedsLogin: Bool {
        usesChatGPTSubscription && !chatgptStatus.ready
    }

    private var statusLabel: String {
        if state.busy { return "执行中" }
        if state.listening { return "聆听中" }
        if !state.prefs.hasModelSettings { return "待导入" }
        if chatgptNeedsLogin {
            return chatgptStatus.stoppedReason != nil ? "重新登录 GPT 订阅" : "登录 GPT 订阅"
        }
        if !state.configured { return "待配置" }
        if !state.hasModelPermissions { return "待授权" }
        return state.voiceReady ? "就绪" : "待配置"
    }

    private var activeSection: WorkbenchSection {
        WorkbenchSection(page: state.page)
    }

    private func selectSection(_ section: WorkbenchSection, focusChannel: ConfigChannelTab? = nil) {
        if let focusChannel {
            modelConfigVM.loadIfNeeded(from: state)
            modelConfigVM.channelTab = focusChannel
        }
        state.page = section.page
        switch section {
        case .home: state.refreshApps()
        case .models: if focusChannel == nil { modelConfigVM.channelTab = .overview }
        case .permissions: state.permissions()
        }
    }

    var body: some View {
        ZStack {
            FrostedGlassBackground(
                material: .popover,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )
            Color.paper.opacity(0.78).allowsHitTesting(false)

            VStack(spacing: 0) {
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

                    let statusBadge = HStack(spacing: 4) {
                        Circle()
                            .fill((state.listening || state.busy) ? Color.menuLink : (state.ready && state.voiceReady && !chatgptNeedsLogin ? Color.green.opacity(0.85) : Color.orange))
                            .frame(width: 5.5, height: 5.5)
                        Text(statusLabel)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle((state.listening || state.busy) ? Color.menuLink : Color.quiet)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background((state.listening || state.busy) ? Color.lightSea : Color.pane.opacity(0.85), in: Capsule())

                    if chatgptNeedsLogin {
                        Button {
                            selectSection(.models, focusChannel: .brain)
                        } label: {
                            statusBadge
                        }
                        .buttonStyle(.plain)
                    } else {
                        statusBadge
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
                .padding(.top, 9)
                .padding(.bottom, 6)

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
                            .foregroundStyle(selected ? Color.menuLink : Color.quiet)
                            .frame(maxWidth: .infinity)
                            .frame(height: 26)
                            .background(selected ? Color.tile : Color.clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .stroke(selected ? Color.rule : Color.clear, lineWidth: 0.7)
                            )
                            .overlay(alignment: .topTrailing) {
                                if item == .permissions && !state.hasModelPermissions {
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
                .padding(.bottom, 6)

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
                        ConsoleView(
                            state: state, modelConfigVM: modelConfigVM,
                            onOpenOverview: { selectSection(.models) },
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

                if isUpdateEnabled && activeSection == .models && modelConfigVM.channelTab == .advanced {
                    autoUpdateAdvancedRow
                }

                Divider()
                    .padding(.horizontal, 15)

                updateFooter
            }
        }
        .frame(width: 400, height: 504)
        .foregroundStyle(Color.ink)
        .tint(Color.accentBlue)
        .onAppear {
            modelConfigVM.loadIfNeeded(from: state)
            modelConfigVM.refreshChatGPTStatus()
            state.permissions()
        }
    }

    private var autoUpdateAdvancedRow: some View {
        Toggle(isOn: Binding(
            get: { state.prefs.autoUpdateAutoInstall },
            set: { newValue in
                guard state.prefs.autoUpdateAutoInstall != newValue else { return }
                state.prefs.autoUpdateAutoInstall = newValue
                state.savePreferences()
            }
        )) {
            Text("空闲时自动下载更新")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.ink)
        }
        .toggleStyle(.switch)
        .controlSize(.mini)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.tile, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
        .padding(.horizontal, 15)
        .padding(.bottom, 5)
    }

    private var updateFooter: some View {
        HStack(spacing: 6) {
            Text("v\(currentVersionString)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(Color.quiet)
                .lineLimit(1)

            if isUpdateEnabled {
                Spacer(minLength: 4)
                updateStateControl
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 3)
        .frame(minHeight: 22)
    }

    @ViewBuilder
    private var updateStateControl: some View {
        switch updater.state {
        case .disabled:
            EmptyView()
        case .idle:
            Button("检查更新") {
                updater.checkForUpdatesManually()
            }
            .buttonStyle(.plain)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Color.quiet)
        case .upToDate:
            HStack(spacing: 6) {
                Text("已是最新")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.quiet)
                Button("检查更新") {
                    updater.checkForUpdatesManually()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.quiet)
            }
        case .checking:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("正在检查更新…")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.quiet)
            }
        case .available(let manifest):
            HStack(spacing: 6) {
                Text("发现 v\(manifest.version)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.menuLink)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.lightSea, in: Capsule())
                Button("下载更新") {
                    updater.downloadAndStage(manifest)
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.menuLink)
            }
        case .downloading(let version, let progress):
            HStack(spacing: 6) {
                Text("下载 v\(version) \(Int(max(0, min(1, progress)) * 100))%")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(Color.quiet)
                    .lineLimit(1)
                Button("取消") {
                    updater.cancelDownload()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Color.quiet)
            }
        case .verifying(let version):
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text("校验 v\(version) 签名…")
                    .font(.system(size: 10))
                    .foregroundStyle(Color.quiet)
                    .lineLimit(1)
            }
        case .readyToInstall(let staged):
            HStack(spacing: 6) {
                Text("v\(staged.candidateVersion) 已就绪")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.menuLink)
                    .lineLimit(1)
                Button("重启更新") {
                    onInstallUpdate?()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.menuLink)
                .disabled(onInstallUpdate == nil)
            }
        case .rolledBackNotice(let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(message)
                Button("知道了") {
                    updater.dismissNotice()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.orange)
            }
        case .failed(let message):
            HStack(spacing: 6) {
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(message)
                Button("重试") {
                    updater.checkForUpdatesManually()
                }
                .buttonStyle(.plain)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.menuLink)
            }
        }
    }
}

private struct ConsoleView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    let onOpenOverview: () -> Void
    let onOpenBrainConfig: () -> Void
    let onOpenSpeechConfig: () -> Void
    let onOpenPermissions: () -> Void
    @FocusState private var typing: Bool
    // Keep the read-only entry separate from the ordinary command field.
    // Editing its contents can never change how Return dispatches this draft.
    // Use the property wrapper also available in the command-line SDK.
    private typealias DraftState = SwiftUI.State<String?>
    @DraftState private var circleDraft: String?
    private var entry: Binding<String> {
        if circleDraft != nil {
            return Binding(get: { circleDraft ?? "" }, set: { if circleDraft != nil { circleDraft = $0 } })
        }
        return $state.instruction
    }

    private var headlineText: String {
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if state.listening {
            return "正在聆听"
        }
        if !state.prefs.hasModelSettings { return "先添加一个模型方案" }
        return state.prefs.guideMode ? "安全引导 · 只标不点" : "点按说话"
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
        if !state.prefs.hasModelSettings { return "选择 WebRTC 实时音视频，或将语音识别与视觉模型组合。" }
        return "说出桌面操作指令，或在下方输入文字。"
    }

    private var chatgptStatus: ChatGPTSubscriptionManager.Status {
        _ = modelConfigVM.chatgptStatus
        return ChatGPTSubscriptionManager.shared.currentStatus
    }

    private var chatgptReady: Bool {
        chatgptStatus.ready
    }

    private var usesChatGPTSubscription: Bool {
        state.prefs.activeProvider.isChatGPTSubscription ||
            (state.prefs.apiProtocol.isRealtimeProtocol && state.prefs.activeGroundingProvider?.isChatGPTSubscription == true)
    }

    private var chatgptNeedsLogin: Bool {
        usesChatGPTSubscription && !chatgptReady
    }

    private var chatgptActionTitle: String {
        chatgptStatus.stoppedReason != nil ? "重新登录 GPT 订阅" : "登录 GPT 订阅"
    }

    private func realtimeTransportCaption(for p: Preferences) -> String {
        if p.realtimeVoiceTransport == .realtimeWS {
            return "实时协同 · WS"
        }
        if let status = state.webRTCStatusText?.lowercased(),
           status.contains("ws") || status.contains("websocket") {
            return "实时协同 · WS"
        }
        return "实时协同"
    }

    private var profileCard: some View {
        let p = state.prefs
        let isChatGPTPrimary = p.activeProvider.isChatGPTSubscription
        let isChatGPTGrounding = p.apiProtocol.isRealtimeProtocol && p.activeGroundingProvider?.isChatGPTSubscription == true
        let isChatGPT = isChatGPTPrimary || isChatGPTGrounding
        let proto = p.apiProtocol.isRealtimeProtocol ? p.activeGroundingProvider?.apiProtocol ?? p.apiProtocol : p.apiProtocol
        let visionCaption = isChatGPTPrimary
            ? "GPT 订阅"
            : (isChatGPTGrounding ? "GPT 定位" : "视觉 · \(proto.isRealtimeProtocol ? "WebSocket" : proto.shortTitle)")
        let visionValue: String = {
            if isChatGPT && !chatgptReady {
                return chatgptActionTitle
            }
            return p.visionTitle.isEmpty ? (isChatGPT ? "选择视觉模型" : "添加视觉模型") : p.visionTitle
        }()
        let visionHighlighted = isChatGPT ? (state.configured && chatgptReady) : state.configured
        return Card(6, padding: 8) {
            HStack(spacing: 6) {
                Button(action: onOpenOverview) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up").foregroundStyle(Color.menuLink)
                        Text(p.hasModelSettings ? p.profileTitle : "配置模型方案")
                            .lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Color.quiet)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).font(.system(size: 12.5, weight: .semibold))
                Spacer(minLength: 0)
                if !p.otherProfiles.isEmpty {
                    Menu("切换方案") {
                        ForEach(p.otherProfiles) { other in
                            Button(other.name) {
                                modelConfigVM.switchProfile(other.name, in: state)
                                if modelConfigVM.feedback?.isPositive == false { onOpenOverview() }
                            }
                        }
                    }
                    .fixedSize().controlSize(.small)
                    .disabled(state.busy || state.listening || state.testing || modelConfigVM.hasChanges)
                    .help(modelConfigVM.hasChanges ? "请先保存或还原方案修改" : "切换到已保存的方案")
                } else {
                    Button(p.hasModelSettings ? "编辑" : "空白导入", action: onOpenOverview)
                        .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Color.menuLink)
                }
            }
            Divider()
            HStack(spacing: 11) {
                consoleSpecCell(icon: "waveform", caption: p.usesWebRTCVoiceSession ? realtimeTransportCaption(for: p) : "ASR · \(p.speechRoute.title)",
                                value: p.speechTitle.isEmpty ? "添加语音模型" : p.speechTitle, highlighted: state.voiceReady,
                                action: onOpenSpeechConfig)
                Divider().frame(height: 26)
                consoleSpecCell(icon: "viewfinder", caption: visionCaption,
                                value: visionValue, highlighted: visionHighlighted,
                                action: onOpenBrainConfig)
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 2)

            if state.prefs.hasModelSettings || state.listening {
                VoiceOrb(state: state, voice: state.voice, compact: true)
            } else {
                Button(action: onOpenOverview) {
                    Image(systemName: "plus")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(Color.white).frame(width: 54, height: 54)
                        .background(Color.accentBlue.gradient, in: Circle())
                        .padding(9).background(Color.lightSea, in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("添加模型方案")
            }

            Text(headlineText)
                .font(.system(size: 17, weight: .semibold, design: .rounded))
                .padding(.top, 6)

            Text(subheadlineText)
                .font(.system(size: 11.5))
                .foregroundStyle((state.listening && !state.heard.trimmed.isEmpty) ? Color.menuLink : Color.quiet)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(minHeight: 26)
                .padding(.horizontal, 18)
                .padding(.top, 2)

            // Frosted Desktop Command Input Bar
            HStack(spacing: 7) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.menuLink)
                    .padding(.leading, 4)

                TextField(
                    circleDraft != nil ? "想圈出什么？输入问题或目标…" :
                        (state.busy ? "输入补充或纠偏指令，回车热切换…" : "输入桌面指令或问题，回车执行…"),
                    text: entry
                )
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($typing)
                .onSubmit { submit() }

                if circleDraft != nil || !state.instruction.isEmpty {
                    Button {
                        if circleDraft != nil { circleDraft = nil } else { state.instruction = "" }
                    } label: {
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
                        .foregroundStyle(entry.wrappedValue.trimmed.isEmpty ? Color.quiet : Color.white)
                        .background(entry.wrappedValue.trimmed.isEmpty ? Color.pane : Color.accentBlue, in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(entry.wrappedValue.trimmed.isEmpty)
            }
            .padding(.leading, 7)
            .padding(.trailing, 6)
            .frame(height: 36)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(typing ? Color.menuLink.opacity(0.60) : Color.rule, lineWidth: 0.85)
            )
            .padding(.horizontal, 15)
            .padding(.top, 6)

            profileCard.padding(.horizontal, 15).padding(.top, 6)

            // Quick Action Bar
            HStack(spacing: 7) {
                Button {
                    state.toggleGuideMode()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: state.prefs.guideMode ? "highlighter" : "hand.point.up.left")
                            .font(.system(size: 10.5))
                        Text(state.prefs.guideMode ? "只标不点：开" : "只标不点：关")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(state.prefs.guideMode ? Color.menuLink : Color.ink)
                    .padding(.horizontal, 9)
                    .frame(height: 25)
                    .background(state.prefs.guideMode ? Color.lightSea : Color.tile, in: Capsule())
                    .overlay(
                        Capsule().stroke(state.prefs.guideMode ? Color.menuLink.opacity(0.32) : Color.rule, lineWidth: 0.7)
                    )
                }
                .buttonStyle(.plain)
                .help(state.prefs.guideMode
                      ? "安全引导 · 只标不点：仅在屏幕上高亮指引"
                      : "默认模式：既可点击操作，也可直接说“圈出…”")

                Button {
                    if circleDraft == nil {
                        let prior = state.instruction == state.lastUserUtterance || state.instruction == state.activeGoal
                        circleDraft = prior ? "" : state.instruction
                    }
                    typing = true
                } label: {
                    Label("自动圈选", systemImage: "scope")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.ink)
                        .padding(.horizontal, 8)
                        .frame(height: 25)
                        .background(Color.tile, in: Capsule())
                        .overlay(Capsule().stroke(Color.rule, lineWidth: 0.7))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("手动画圈") { state.onCircleRequest?() }
                }
                .disabled(!state.canCircle)

                if !state.annotations.isEmpty || state.hasManualCircles {
                    Button {
                        state.clearAnnotations()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "eraser").font(.system(size: 10))
                            Text(state.annotations.count > 1 ? "清标注 (\(state.annotations.count))" : "清标注").font(.system(size: 11, weight: .medium))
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
            .padding(.top, 6)

            // Bubble Tone Preference Pill
            HStack(spacing: 6) {
                Label("气泡配色", systemImage: "bubble.left")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Color.quiet)
                Spacer()
                HStack(spacing: 2) {
                    ForEach([(ReplyTone.automatic, "自动"), (.white, "白"), (.black, "黑"), (.blue, "蓝")], id: \.0) { tone, title in
                        let selected = state.prefs.preferredReplyTone == tone
                        Button {
                            state.updateReplyPreferences(size: state.prefs.preferredReplySize, tone: tone)
                        } label: {
                            Text(title)
                                .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.menuLink : Color.quiet)
                                .padding(.horizontal, 8)
                                .frame(height: 20)
                                .background(selected ? Color.lightSea : Color.clear, in: Capsule())
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(2)
                .background(Color.tile, in: Capsule())
                .overlay(Capsule().stroke(Color.rule, lineWidth: 0.7))
            }
            .padding(.horizontal, 15)
            .padding(.top, 5)

            // Berserk Mode Runtime Toggle
            Toggle(isOn: Binding(
                get: { state.prefs.isBerserkMode },
                set: { newValue in
                    if state.prefs.isBerserkMode != newValue {
                        state.prefs.berserkMode = newValue
                        state.savePreferences()
                    }
                }
            )) {
                VStack(alignment: .leading, spacing: 0.5) {
                    HStack(spacing: 4) {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(state.prefs.isBerserkMode ? Color.orange : Color.quiet)
                        Text("狂暴极速模式")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.ink)
                    }
                    Text("0ms 三路并发 · 精简提示词 · 4 槽滚雪球 · 锁定 1568px 精度")
                        .font(.system(size: 8.5))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Color.tile, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(state.prefs.isBerserkMode ? Color.orange.opacity(0.32) : Color.rule, lineWidth: 0.7)
            )
            .padding(.horizontal, 15)
            .padding(.top, 5)

            Spacer(minLength: 2)

            Divider()
                .padding(.horizontal, 15)

            // Compact Footer Bar
            HStack(spacing: 6) {
                if chatgptNeedsLogin {
                    Button(action: onOpenBrainConfig) {
                        Label(chatgptActionTitle, systemImage: "person.crop.circle.badge.exclamationmark")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.orange)
                    }.buttonStyle(.plain)
                } else if !state.configured || !state.hasModelPermissions || !state.voiceReady {
                    let needsAccess = state.configured && !state.hasModelPermissions
                    let needsChatGPTModel = state.prefs.activeProvider.isChatGPTSubscription && state.prefs.model.trimmed.isEmpty
                    let needsVoiceOnly = state.prefs.activeProvider.isChatGPTSubscription && state.configured && state.hasModelPermissions && !state.voiceReady
                    Button(action: needsAccess ? onOpenPermissions : (needsChatGPTModel ? onOpenBrainConfig : (needsVoiceOnly ? onOpenSpeechConfig : onOpenOverview))) {
                        Label(
                            needsAccess ? "检查系统权限" : (needsChatGPTModel ? "选择 GPT 模型" : (needsVoiceOnly ? "配置语音服务" : "配置模型与密钥")),
                            systemImage: needsAccess ? "lock.shield" : (needsChatGPTModel ? "viewfinder" : (needsVoiceOnly ? "waveform" : "key"))
                        )
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.orange)
                    }.buttonStyle(.plain)
                } else {
                    Button(action: { modelConfigVM.channelTab = .advanced; state.page = .settings }) {
                        Label("\(state.prefs.effectiveOutputMode.shortBadge) · 高级设置", systemImage: "slider.horizontal.3")
                            .font(.system(size: 11)).foregroundStyle(Color.quiet)
                    }.buttonStyle(.plain)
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
            .padding(.vertical, 4)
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
                    .foregroundStyle(highlighted ? Color.menuLink : Color.quiet)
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(value)
    }

    private func submit() {
        let text = entry.wrappedValue.trimmed
        guard !text.isEmpty else { return }
        typing = false
        if circleDraft != nil {
            circleDraft = nil
            if state.instruction.trimmed == text { state.instruction = "" }
            state.submitCircle(text)
            return
        }
        if state.busy || state.pending != nil {
            state.instruction = ""
            state.steerFromLauncher(text)
        } else {
            state.start()
        }
    }
}

// MARK: - Apple-Native Permission Guide View

struct PermissionGuideView: View {
    @ObservedObject var state: Session

    private var isWebRTCMode: Bool {
        state.prefs.usesWebRTCVoiceSession
    }

    private var requiresSystemSpeechPermission: Bool {
        !isWebRTCMode && state.prefs.recognition == .system
    }

    private var systemSpeechSubtitle: String {
        if isWebRTCMode {
            return "可选：开启 macOS 语音识别可解锁 0ms 离线「边说边动」实时预判。"
        }
        return requiresSystemSpeechPermission
            ? "使用 macOS 系统听写时需要此权限。"
            : "当前使用手动导入的语音接口，此项可选。"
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
                        subtitle: systemSpeechSubtitle,
                        key: "SpeechRecognition",
                        granted: state.speech,
                        optionalWhenDisabled: !requiresSystemSpeechPermission,
                        showOptionalGrantButton: isWebRTCMode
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
        optionalWhenDisabled: Bool = false,
        showOptionalGrantButton: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.menuLink)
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
                    .foregroundStyle(Color.menuLink)
            } else if optionalWhenDisabled {
                HStack(spacing: 6) {
                    Text("可选")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.pane, in: Capsule())
                    if showOptionalGrantButton {
                        Button("去授权") { state.request(key) }
                            .buttonStyle(Soft())
                    }
                }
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
