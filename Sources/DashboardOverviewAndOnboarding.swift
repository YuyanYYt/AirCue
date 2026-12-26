import SwiftUI
import AppKit

// MARK: - 1. Flagship Overview Dashboard

struct DashboardOverviewView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator

    private var capabilities: CapabilityMatrix {
        CapabilityMatrix.evaluate(from: state)
    }

    private var diagnosticStatus: ConnectionDiagnosticStatus {
        setup.currentDiagnosticStatus(for: state)
    }

    private var activeScheme: ModelSchemePreset {
        ModelSchemePreset.detect(from: state.prefs)
    }

    private var completedSteps: Int {
        setup.completedStepCount(for: state)
    }

    private var pendingItems: [PendingActionItem] {
        setup.pendingActions(for: state)
    }

    private var overallHeadline: String {
        if capabilities.canControlDesktop && capabilities.canUseVoiceInput && diagnosticStatus == .connected {
            return "主模型检测通过，权限已就绪"
        }
        if capabilities.canControlDesktop && !capabilities.canUseVoiceInput {
            return "文字操控已就绪，语音能力待开启"
        }
        if capabilities.canControlDesktop && diagnosticStatus != .connected {
            return "核心配置已保存，建议完成连接检测"
        }
        if completedSteps == 0 {
            return "欢迎使用 AirCue，按 4 步完成初始配置"
        }
        return "已完成 \(completedSteps) / 4 步配置"
    }

    private var overallSubheadline: String {
        if let first = pendingItems.first {
            return "下一步建议：\(first.title) — \(first.detail)"
        }
        return "可以用快捷键或菜单栏开始操作。主模型检测不包含语音通话。"
    }

    private var primaryAction: (title: String, icon: String, action: () -> Void) {
        if let first = pendingItems.first {
            return (first.title, "arrow.right", {
                if let step = first.targetOnboardingStep {
                    setup.navigate(to: .quickstart, onboardingStep: step)
                } else {
                    setup.navigate(to: first.targetSection)
                }
            })
        }
        return ("进入快速体验", "play.fill", {
            setup.navigate(to: .quickstart, onboardingStep: .complete)
        })
    }

    var body: some View {
        DashboardPageShell(
            title: "概览",
            subtitle: "实时查看配置进度、当前模型方案与各项功能可用状态"
        ) {
            HStack(spacing: 8) {
                Button {
                    state.permissions()
                } label: {
                    Label("刷新状态", systemImage: "arrow.clockwise")
                }
                .buttonStyle(Soft())

                Button {
                    setup.restartOnboarding(for: state)
                } label: {
                    Label("打开引导向导", systemImage: "sparkles")
                }
                .buttonStyle(Soft(emphasis: true))
            }
        } content: {
            // 1. Hero Readiness Card + 4-Step Pipeline
            DashboardSurface(spacing: 16, padding: 18) {
                HStack(alignment: .center, spacing: 16) {
                    progressRing

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            Text(overallHeadline)
                                .font(.system(size: 17, weight: .semibold))
                            DashboardStatusPill(
                                text: diagnosticStatus.title,
                                icon: diagnosticStatus.icon,
                                tint: diagnosticStatus.tint
                            )
                        }
                        Text(overallSubheadline)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.quiet)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 12)

                    let cta = primaryAction
                    Button(action: cta.action) {
                        HStack(spacing: 6) {
                            Text(cta.title)
                                .lineLimit(1)
                            Image(systemName: cta.icon)
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(Filled(small: true))
                }

                Divider().opacity(0.6)

                // Interactive 4-Step Pipeline
                HStack(spacing: 10) {
                    ForEach(OnboardingStep.allCases) { step in
                        pipelineStepTile(step)
                    }
                }
            }

            // 2. Pending Tasks + Active Plan & Quick Diagnostic (Two-column balanced layout)
            HStack(alignment: .top, spacing: 16) {
                pendingTasksCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                activePlanAndTestCard
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .fixedSize(horizontal: false, vertical: true)

            // 3. Capabilities Matrix (5 Core Abilities)
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("功能可用状态")
                        .font(.system(size: 14, weight: .semibold))
                    Spacer()
                    let readyCount = capabilities.items.filter(\.isAvailable).count
                    Text("已解锁 \(readyCount) / \(capabilities.items.count) 项")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)],
                    spacing: 12
                ) {
                    ForEach(capabilities.items) { item in
                        capabilityCard(item)
                    }
                }
            }
        }
    }

    private var progressRing: some View {
        let ratio = Double(completedSteps) / Double(OnboardingStep.allCases.count)
        let ringColor: Color = completedSteps == 4 ? .readyGreen : .accentBlue
        return ZStack {
            Circle()
                .stroke(Color.pane, lineWidth: 5)
            Circle()
                .trim(from: 0, to: max(0.06, ratio))
                .stroke(ringColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .animation(state.reduceMotion ? nil : .snappy(duration: 0.35), value: completedSteps)
            VStack(spacing: 0) {
                Text("\(completedSteps)/4")
                    .font(.system(size: 13, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                Text("步骤")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.quiet)
            }
        }
        .frame(width: 54, height: 54)
    }

    private func pipelineStepTile(_ step: OnboardingStep) -> some View {
        let stepStatus = setup.stepState(step, for: state)
        let tint: Color = {
            switch stepStatus {
            case .completed: return .readyGreen
            case .partial: return .accentBlue
            case .warning: return .red
            case .pending: return .quiet
            }
        }()
        let icon: String = {
            switch stepStatus {
            case .completed: return "checkmark.circle.fill"
            case .partial: return "circle.lefthalf.filled"
            case .warning: return "exclamationmark.circle.fill"
            case .pending: return "\(step.rawValue).circle"
            }
        }()

        return Button {
            setup.navigate(to: .quickstart, onboardingStep: step)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(tint)
                    Text("第 \(step.rawValue) 步")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(Color.quiet)
                    Spacer(minLength: 0)
                    Text(stepStatus.label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(step.shortTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.ink)
                    .lineLimit(1)
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.pane.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.rule, lineWidth: 0.7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var pendingTasksCard: some View {
        DashboardSurface(spacing: 11, padding: 16) {
            HStack {
                Label("待完成事项", systemImage: "checklist")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                if !pendingItems.isEmpty {
                    Text("\(pendingItems.count) 项")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.orange)
                }
            }

            if pendingItems.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(Color.readyGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("所有关键配置均已完成")
                            .font(.system(size: 13, weight: .semibold))
                        Text("你可以随时通过快捷键 \(state.keys.showLabel) 或菜单栏开始使用。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.quiet)
                    }
                }
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 8) {
                    ForEach(pendingItems.prefix(4)) { item in
                        HStack(spacing: 10) {
                            Image(systemName: item.icon)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.orange)
                                .frame(width: 26, height: 26)
                                .background(Color.orange.opacity(0.11), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.title)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                Text(item.detail)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.quiet)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 6)
                            Button(item.actionTitle) {
                                if let step = item.targetOnboardingStep {
                                    setup.navigate(to: .quickstart, onboardingStep: step)
                                } else {
                                    setup.navigate(to: item.targetSection)
                                }
                            }
                            .buttonStyle(Soft(emphasis: true))
                        }
                        if item.id != pendingItems.prefix(4).last?.id {
                            Divider().opacity(0.55)
                        }
                    }
                }
            }
        }
    }

    private var activePlanAndTestCard: some View {
        let p = state.prefs
        let record = setup.lastVerification
        return DashboardSurface(spacing: 11, padding: 16) {
            HStack {
                Label("当前模型方案", systemImage: "square.stack.3d.up")
                    .font(.system(size: 13.5, weight: .semibold))
                Spacer()
                DashboardStatusPill(text: "\(activeScheme.code) · \(activeScheme.title)", tint: .accentBlue)
            }

            VStack(spacing: 8) {
                overviewKeyValue("方案名称", value: p.hasModelSettings ? p.profileTitle : "尚未保存方案")
                overviewKeyValue(
                    "视觉模型",
                    value: p.visionTitle.isEmpty ? "未配置" : "\(p.visionTitle)（\(p.apiProtocol.shortTitle)）"
                )
                overviewKeyValue(
                    "语音通道",
                    value: p.speechRoute == .system
                        ? "macOS 系统语音识别"
                        : (p.speechTitle.isEmpty ? "\(p.speechRoute.title) · 未填写" : "\(p.speechTitle)（\(p.speechRoute.title)）")
                )
                overviewKeyValue(
                    "验证状态",
                    value: {
                        if let record, record.status == .connected {
                            return "主模型检测通过（\(record.latencyMs) ms）"
                        }
                        return diagnosticStatus.title
                    }(),
                    valueColor: diagnosticStatus.tint
                )
            }

            Divider().opacity(0.55)

            HStack(spacing: 8) {
                Button {
                    setup.navigate(to: .quickstart, onboardingStep: .verification)
                } label: {
                    Label(diagnosticStatus == .connected ? "查看/重测连接" : "快速连接检测", systemImage: "checkmark.shield")
                }
                .buttonStyle(Soft(emphasis: state.configured && diagnosticStatus != .connected))

                Button("管理方案") {
                    setup.navigate(to: .plans)
                }
                .buttonStyle(Soft())

                Spacer(minLength: 0)
            }
        }
    }

    private func overviewKeyValue(_ label: String, value: String, valueColor: Color = .ink) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(Color.quiet)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func capabilityCard(_ item: CapabilityStatus) -> some View {
        let tint: Color = {
            switch item.state {
            case .available: return .readyGreen
            case .optionalNotEnabled: return .quiet
            case .blocked: return .orange
            }
        }()
        return DashboardSurface(spacing: 9, padding: 14) {
            HStack(spacing: 10) {
                Image(systemName: item.capability.icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(item.isAvailable ? Color.accentBlue : Color.quiet)
                    .frame(width: 30, height: 30)
                    .background(
                        (item.isAvailable ? Color.lightSea : Color.pane),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.capability.title)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(item.capability.description)
                        .font(.system(size: 11))
                        .foregroundStyle(Color.quiet)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                DashboardStatusPill(
                    text: item.badgeText,
                    icon: item.isAvailable ? "checkmark.circle.fill" : (item.state == .optionalNotEnabled ? "minus.circle" : "lock.fill"),
                    tint: tint
                )
            }

            Text(item.reason)
                .font(.system(size: 11.5))
                .foregroundStyle(item.isAvailable ? Color.quiet : Color.ink.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)

            if let actionTitle = item.actionTitle {
                HStack {
                    Spacer()
                    Button {
                        setup.navigate(to: item.targetSection, onboardingStep: item.targetOnboardingStep)
                    } label: {
                        HStack(spacing: 4) {
                            Text(actionTitle)
                            Image(systemName: "arrow.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .buttonStyle(Soft(emphasis: item.state == .blocked))
                }
            }
        }
        .opacity(item.state == .optionalNotEnabled ? 0.88 : 1.0)
    }
}

// MARK: - 2. Guided 4-Step First-Run Onboarding Wizard

struct QuickStartWizardView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator
    @ViewState private var practiceTriggered = false

    private var capabilities: CapabilityMatrix {
        CapabilityMatrix.evaluate(from: state)
    }

    var body: some View {
        DashboardPageShell(
            title: "快速开始",
            subtitle: "按步骤完成系统权限、模型服务配置与连通性验证，随时可以跳过并稍后继续"
        ) {
            HStack(spacing: 8) {
                if !setup.persisted.onboardingCompleted {
                    Button("跳过引导，稍后再配") {
                        setup.skipOnboarding()
                    }
                    .buttonStyle(Soft())
                }
                Button("返回概览") {
                    setup.selectedSection = .overview
                }
                .buttonStyle(Soft())
            }
        } content: {
            // Horizontal Stepper
            DashboardSurface(spacing: 0, padding: 10) {
                HStack(spacing: 8) {
                    ForEach(OnboardingStep.allCases) { step in
                        stepSelectorButton(step)
                    }
                }
            }

            // Active Step Content
            Group {
                switch setup.onboardingStep {
                case .permissions:
                    step1Permissions
                case .models:
                    step2Models
                case .verification:
                    step3Verification
                case .complete:
                    step4Complete
                }
            }
            .animation(state.reduceMotion ? nil : .easeInOut(duration: 0.18), value: setup.onboardingStep)

            // Step Navigation Footer
            HStack {
                if let prev = OnboardingStep(rawValue: setup.onboardingStep.rawValue - 1) {
                    Button {
                        setup.setOnboardingStep(prev)
                    } label: {
                        Label("上一步：\(prev.shortTitle)", systemImage: "chevron.left")
                    }
                    .buttonStyle(Soft())
                }

                Spacer()

                if let next = OnboardingStep(rawValue: setup.onboardingStep.rawValue + 1) {
                    Button {
                        if setup.onboardingStep == .models && modelConfigVM.hasChanges {
                            modelConfigVM.apply(to: state)
                            if modelConfigVM.feedback?.isPositive != false && state.configured {
                                setup.setOnboardingStep(next)
                            }
                        } else {
                            setup.setOnboardingStep(next)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(setup.onboardingStep == .models && modelConfigVM.hasChanges ? "保存并进入\(next.shortTitle)" : "下一步：\(next.shortTitle)")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .buttonStyle(Filled(small: true))
                    .disabled(setup.onboardingStep == .models && modelConfigVM.hasChanges &&
                        (state.testing || state.busy || state.listening || modelConfigVM.hasBlockingSetupIssue))
                } else {
                    Button {
                        setup.completeOnboarding()
                    } label: {
                        Label("完成引导，进入概览", systemImage: "checkmark")
                    }
                    .buttonStyle(Filled(small: true))
                }
            }
            .padding(.top, 4)
        }
        .onAppear {
            modelConfigVM.loadIfNeeded(from: state)
            setup.selectedSchemeDraft = ModelSchemePreset.detect(from: modelConfigVM.form)
            state.permissions()
        }
    }

    private func stepSelectorButton(_ step: OnboardingStep) -> some View {
        let selected = setup.onboardingStep == step
        let status = setup.stepState(step, for: state)
        return Button {
            setup.setOnboardingStep(step)
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    Circle()
                        .fill(selected ? Color.accentBlue : (status == .completed ? Color.readyGreen.opacity(0.16) : Color.pane))
                        .frame(width: 24, height: 24)
                    if status == .completed && !selected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color.readyGreen)
                    } else {
                        Text("\(step.rawValue)")
                            .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(selected ? .white : Color.quiet)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(step.shortTitle)
                        .font(.system(size: 12.5, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Color.ink : Color.quiet)
                    Text(status.label)
                        .font(.system(size: 10))
                        .foregroundStyle(status == .warning ? Color.red : (status == .completed ? Color.readyGreen : Color.quiet))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(selected ? Color.lightSea : Color.clear, in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8.5, style: .continuous)
                    .stroke(selected ? Color.accentBlue.opacity(0.35) : Color.clear, lineWidth: 0.9)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Step 1 - System Environment & Permissions

    private var step1Permissions: some View {
        VStack(alignment: .leading, spacing: 14) {
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("第一步：授予 macOS 系统权限")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("在系统设置中授权后，切回配置中心即可刷新。部分权限需要重新打开 AirCue。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.quiet)
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        DashboardStatusPill(text: "返回窗口时刷新", icon: "dot.radiowaves.left.and.right", tint: .accentBlue)
                        Button {
                            state.permissions()
                        } label: {
                            Label("重新检查", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(Soft())
                    }
                }
            }

            PermissionItemsListView(state: state)

            if state.access && state.screen && !state.mic {
                DashboardSurface(spacing: 6, padding: 13) {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentBlue)
                        Text("辅助功能与屏幕录制已开启：即使暂不开启麦克风，下一步配置完视觉模型后也可以直接用文字指令控制电脑。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.ink)
                    }
                }
            }
        }
    }

    // MARK: Step 2 - Model Service Configuration (Schemes A / B / C / D)

    private var step2Models: some View {
        VStack(alignment: .leading, spacing: 14) {
            DashboardSurface(spacing: 12, padding: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("第二步：选择适合你的模型方案")
                        .font(.system(size: 15.5, weight: .semibold))
                    Text("无需一开始就理解所有协议细节。先选使用方式，下方只展示当前方案必需的填写项。")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.quiet)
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
                }
            )
        }
    }

    // MARK: Step 3 - Connection Diagnostic

    private var step3Verification: some View {
        let status = setup.currentDiagnosticStatus(for: state)
        let hasDraft = modelConfigVM.hasChanges
        let canTest = state.configured && !hasDraft && !state.busy && !state.listening && !state.testing

        return DashboardSurface(spacing: 14, padding: 16) {
            Text("第三步：检测已保存的主模型")
                .font(.system(size: 15.5, weight: .semibold))
            HStack(spacing: 12) {
                statusSummaryChip(
                    title: "本机配置",
                    value: state.configured ? "已保存（\(state.prefs.profileTitle)）" : "尚未配置完整",
                    ok: state.configured
                )
                statusSummaryChip(title: "本次启动的检测结果", value: status.title, ok: status == .connected)
            }
            if hasDraft || !state.configured {
                HStack {
                    Label(hasDraft ? "有未保存的修改，请先保存或还原。" : "请先配置主模型和密钥。", systemImage: "info.circle")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.orange)
                    Spacer()
                    Button("返回模型配置") { setup.setOnboardingStep(.models) }
                        .buttonStyle(Soft(emphasis: true))
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                Label("检测范围与费用", systemImage: "shield.lefthalf.filled")
                    .font(.system(size: 12, weight: .semibold))
                Text(state.prefs.apiProtocol == .webrtc
                     ? "使用模拟窗口检查 WebRTC 会话和视频编码。此项不验证语音对话、模型定位或实际桌面操作。"
                     : "向已保存的主模型发送内置模拟窗口画面，检查它能否定位发送按钮。此项不验证语音对话或实际桌面操作。")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.quiet)
                    .fixedSize(horizontal: false, vertical: true)
                Toggle("我已知悉本次检测会访问模型服务，可能产生 API 费用", isOn: $setup.costNoticeAcknowledged)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .disabled(!canTest)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.pane.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))

            HStack(spacing: 10) {
                Button {
                    setup.runDiagnostic(for: state)
                } label: {
                    Label(setup.lastVerification == nil ? "开始连接检测" : "重新检测连接", systemImage: "bolt.shield")
                }
                .buttonStyle(Filled(small: true))
                .disabled(!canTest || !setup.costNoticeAcknowledged)
                if state.testing {
                    ProgressView().controlSize(.small)
                    Text("正在检测主模型…")
                } else if state.busy || state.listening {
                    Text("请先结束任务或停止聆听。")
                }
            }
            if let record = setup.lastVerification, !state.testing {
                Divider()
                HStack {
                    DashboardStatusPill(text: record.status.title, icon: record.status.icon, tint: record.status.tint)
                    Text("\(record.latencyMs) ms")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(Color.quiet)
                    Spacer()
                    if record.status == .failed {
                        Button("修改配置") { setup.setOnboardingStep(.models) }
                            .buttonStyle(Soft(emphasis: true))
                    }
                }
                Text(record.explanation)
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func statusSummaryChip(title: String, value: String, ok: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "clock.fill")
                .font(.system(size: 13))
                .foregroundStyle(ok ? Color.readyGreen : Color.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.quiet)
                Text(value)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.pane.opacity(0.45), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))
    }

    // MARK: Step 4 - Ready & First-Time Experience

    private var step4Complete: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Current 5 Capabilities Summary
            DashboardSurface(spacing: 12, padding: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("第四步：核对可用能力并开始体验")
                            .font(.system(size: 15.5, weight: .semibold))
                        Text("以下是根据你当前真实权限和模型状态计算的功能清单，未解锁的功能可随时点击补全。")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.quiet)
                    }
                    Spacer()
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    ForEach(capabilities.items) { item in
                        HStack(spacing: 9) {
                            Image(systemName: item.capability.icon)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(item.isAvailable ? Color.readyGreen : Color.quiet)
                                .frame(width: 26, height: 26)
                                .background(
                                    (item.isAvailable ? Color.readyGreen.opacity(0.12) : Color.pane),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.capability.title)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(item.badgeText)
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(item.isAvailable ? Color.readyGreen : (item.state == .optionalNotEnabled ? Color.quiet : Color.orange))
                                }
                                Text(item.reason)
                                    .font(.system(size: 11))
                                    .foregroundStyle(Color.quiet)
                                    .lineLimit(2)
                            }
                            Spacer(minLength: 4)
                            if let actionTitle = item.actionTitle {
                                Button(actionTitle) {
                                    setup.navigate(to: item.targetSection, onboardingStep: item.targetOnboardingStep)
                                }
                                .buttonStyle(Soft(emphasis: item.state == .blocked))
                            }
                        }
                        .padding(10)
                        .background(Color.pane.opacity(0.45), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
            }

            // Shortcuts + First-Time Experience
            HStack(alignment: .top, spacing: 14) {
                DashboardSurface(spacing: 10, padding: 16) {
                    Label("常用快捷键", systemImage: "keyboard")
                        .font(.system(size: 13.5, weight: .semibold))
                    shortcutLine("呼出悬浮文字指令条", key: state.keys.showLabel, note: "任意应用中随时输入文字指令")
                    Divider().opacity(0.55)
                    shortcutLine("开始 / 结束语音聆听", key: state.keys.voiceLabel, note: "短按持续聆听，长按松手发送")
                    Divider().opacity(0.55)
                    shortcutLine("紧急停止当前操控", key: "Esc", note: "执行过程中随时交还鼠标键盘控制权")
                }
                .frame(maxWidth: .infinity)

                DashboardSurface(spacing: 10, padding: 16) {
                    Label("首次体验入口", systemImage: "play.circle")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("演练会使用模拟窗口，可能产生 API 费用。也可打开指令条，自己输入一条指令。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.quiet)
                        .fixedSize(horizontal: false, vertical: true)

                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            practiceTriggered = true
                            state.start(simulation: true)
                        } label: {
                            HStack {
                                Label(state.busy && state.practiceMode ? "正在运行安全演练…" : "启动内置安全演练（推荐）", systemImage: "cursorarrow.rays")
                                Spacer()
                                Text("不触碰真实应用")
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(Color.white.opacity(0.85))
                            }
                        }
                        .buttonStyle(Filled(small: true))
                        .disabled(!state.configured || state.busy || state.listening || state.testing || modelConfigVM.hasChanges)
                        .opacity(!state.configured ? 0.55 : 1)

                        Button {
                            state.toggleComposer?()
                        } label: {
                            Label("打开文字指令条", systemImage: "text.bubble")
                        }
                        .buttonStyle(Soft(emphasis: true))

                        if let reason = capabilities.textBlockedReason {
                            Text(reason)
                                .font(.system(size: 11))
                                .foregroundStyle(Color.orange)
                        } else if let voiceReason = capabilities.voiceBlockedReason {
                            Text("提示：\(voiceReason)")
                                .font(.system(size: 11))
                                .foregroundStyle(Color.quiet)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }

            // Embedded Live Practice Sandbox Preview when user triggers First-Time Experience
            if practiceTriggered && state.practiceMode {
                DashboardSurface(spacing: 10, padding: 16) {
                    HStack {
                        Label("安全演练实时画面", systemImage: "macwindow")
                            .font(.system(size: 13.5, weight: .semibold))
                        DashboardStatusPill(text: state.phase.title, tint: state.busy ? .accentBlue : .readyGreen)
                        Spacer()
                        if state.busy {
                            Button("停止演练") { state.stop("已结束演练。") }
                                .buttonStyle(Soft())
                        }
                    }
                    if let card = state.pending, card.localOnly {
                        ReviewView(state: state, card: card, showImage: false)
                            .padding(12)
                            .background(Color.pane.opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    if let preview = state.preview {
                        Viewport(cg: preview)
                            .frame(maxHeight: 280)
                    }
                    if !state.result.trimmed.isEmpty {
                        Text(state.result)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.ink)
                    }
                }
            }
        }
    }

    private func shortcutLine(_ title: String, key: String, note: String) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.quiet)
            }
            Spacer()
            KeyHint(title: key)
        }
    }
}
