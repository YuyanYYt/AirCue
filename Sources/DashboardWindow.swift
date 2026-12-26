import AppKit
import SwiftUI

// MARK: - Independent Native macOS Dashboard Window Controller

@MainActor
final class DashboardWindowController: NSObject, NSWindowDelegate {
    private let state: Session
    private let modelConfig: ModelConfigViewModel
    let setup: SetupCoordinator
    private var window: NSWindow?

    var isVisible: Bool { window?.isVisible == true }

    init(state: Session, modelConfig: ModelConfigViewModel, setup: SetupCoordinator) {
        self.state = state
        self.modelConfig = modelConfig
        self.setup = setup
        super.init()
    }

    func show(section: DashboardSection? = nil, onboardingStep: OnboardingStep? = nil) {
        if let section {
            setup.selectedSection = section
        }
        if let onboardingStep {
            setup.setOnboardingStep(onboardingStep)
        }
        modelConfig.loadIfNeeded(from: state)
        state.permissions()

        let win = ensureWindow()
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    func close() {
        window?.close()
    }

    private func ensureWindow() -> NSWindow {
        if let existing = window {
            return existing
        }
        let rootView = DashboardRootView(state: state, modelConfigVM: modelConfig, setup: setup)
        let hosting = NSHostingController(rootView: rootView)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1060, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "AirCue"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.toolbarStyle = .unified
        win.minSize = NSSize(width: 900, height: 620)
        win.isReleasedWhenClosed = false
        win.contentViewController = hosting
        win.delegate = self
        win.sharingType = .none
        win.center()
        win.setFrameAutosaveName("AirCueDashboardWindow")
        if win.frame.width < 900 || win.frame.height < 620 {
            win.setContentSize(NSSize(width: 1060, height: 700))
            win.center()
        }
        window = win
        return win
    }

    func windowWillClose(_ notification: Notification) {
        setup.costNoticeAcknowledged = false
    }

    func windowDidBecomeKey(_ notification: Notification) {
        state.permissions()
    }
}

// MARK: - Root NavigationSplitView Shell

struct DashboardRootView: View {
    @ObservedObject var state: Session
    @ObservedObject var modelConfigVM: ModelConfigViewModel
    @ObservedObject var setup: SetupCoordinator

    private var capabilities: CapabilityMatrix {
        CapabilityMatrix.evaluate(from: state)
    }

    private var missingRequiredPermissionsCount: Int {
        var count = 0
        if !state.access { count += 1 }
        if !state.screen { count += 1 }
        if !state.mic { count += 1 }
        if !state.prefs.usesWebRTCVoiceSession && state.prefs.speechRoute == .system && !state.speech {
            count += 1
        }
        return count
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 224)
                .background(
                    ZStack {
                        FrostedGlassBackground(
                            material: .sidebar,
                            blendingMode: .behindWindow,
                            reduceTransparency: state.reduceTransparency
                        )
                        Color.pane.opacity(0.42).allowsHitTesting(false)
                    }
                )

            Rectangle()
                .fill(Color.rule)
                .frame(width: 1)
                .ignoresSafeArea()

            ZStack(alignment: .top) {
                Color.mist.ignoresSafeArea()

                Group {
                    switch setup.selectedSection {
                    case .overview:
                        DashboardOverviewView(state: state, modelConfigVM: modelConfigVM, setup: setup)
                    case .quickstart:
                        QuickStartWizardView(state: state, modelConfigVM: modelConfigVM, setup: setup)
                    case .providers:
                        ProvidersDashboardView(state: state, modelConfigVM: modelConfigVM, setup: setup)
                    case .plans:
                        ModelPlansDashboardView(state: state, modelConfigVM: modelConfigVM, setup: setup)
                    case .permissions:
                        PermissionsDashboardView(state: state, setup: setup)
                    case .shortcuts:
                        ShortcutsDashboardView(state: state, setup: setup)
                    case .advanced:
                        AdvancedSettingsDashboardView(state: state, modelConfigVM: modelConfigVM, setup: setup)
                    }
                }
                .id(setup.selectedSection)
                .transition(.opacity)
                .animation(state.reduceMotion ? nil : .easeInOut(duration: 0.16), value: setup.selectedSection)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 900, minHeight: 620)
        .foregroundStyle(Color.ink)
        .tint(Color.accentBlue)
        .onAppear {
            modelConfigVM.loadIfNeeded(from: state)
            state.permissions()
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            // Brand Header (leaves crisp breathing room below macOS traffic lights)
            HStack(spacing: 10) {
                AirCueMark(size: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AirCue")
                        .font(.system(size: 14.5, weight: .semibold, design: .rounded))
                    HStack(spacing: 5) {
                        Circle()
                            .fill(sidebarStatusColor)
                            .frame(width: 6, height: 6)
                        Text(sidebarStatusText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.quiet)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.top, 36)
            .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sidebarGroup("配置中心") {
                        sidebarButton(.overview)
                        sidebarButton(.quickstart, badge: onboardingSidebarBadge)
                    }
                    sidebarGroup("模型与能力") {
                        sidebarButton(.providers)
                        sidebarButton(.plans)
                        sidebarButton(
                            .permissions,
                            badge: missingRequiredPermissionsCount > 0 ? "\(missingRequiredPermissionsCount)" : nil,
                            badgeTint: .orange
                        )
                    }
                    sidebarGroup("偏好") {
                        sidebarButton(.shortcuts)
                        sidebarButton(.advanced)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }

            Divider()
                .opacity(0.6)

            // Compact Bottom Controls
            VStack(spacing: 8) {
                Button {
                    state.toggleComposer?()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "command")
                            .font(.system(size: 11.5, weight: .medium))
                        Text("呼出悬浮指令条")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(state.keys.showLabel)
                            .font(.system(size: 10.5, design: .rounded))
                            .foregroundStyle(Color.quiet)
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Color.tile, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color.rule, lineWidth: 0.75))
                }
                .buttonStyle(.plain)
                .help(capabilities.textBlockedReason ?? "呼出悬浮桌面指令条 (\(state.keys.showLabel))")

                HStack {
                    Text("菜单栏快捷入口常驻可用")
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color.quiet)
                    Spacer()
                }
                .padding(.horizontal, 4)
            }
            .padding(12)
        }
    }

    private func sidebarGroup<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.quiet)
                .padding(.horizontal, 10)
                .padding(.bottom, 2)
            content()
        }
    }

    private func sidebarButton(_ section: DashboardSection, badge: String? = nil, badgeTint: Color = .accentBlue) -> some View {
        let selected = setup.selectedSection == section
        return Button {
            setup.selectedSection = section
        } label: {
            HStack(spacing: 9) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.accentBlue : Color.quiet)
                    .frame(width: 18)
                Text(section.title)
                    .font(.system(size: 13, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.ink : Color.ink.opacity(0.84))
                Spacer(minLength: 4)
                if let badge {
                    Text(badge)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(badgeTint)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 1.5)
                        .background(badgeTint.opacity(0.14), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                selected ? Color.tile.opacity(0.95) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(selected ? Color.rule : Color.clear, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var onboardingSidebarBadge: String? {
        let done = setup.completedStepCount(for: state)
        return done < OnboardingStep.allCases.count ? "\(done)/4" : nil
    }

    private var sidebarStatusColor: Color {
        if state.busy || state.listening { return .accentBlue }
        if capabilities.canControlDesktop && capabilities.canUseVoiceInput { return Color(rgb: 0x1F9D55) }
        if capabilities.canControlDesktop { return .accentBlue }
        return .orange
    }

    private var sidebarStatusText: String {
        if state.busy { return "正在执行任务" }
        if state.listening { return "正在语音聆听" }
        if capabilities.canControlDesktop && capabilities.canUseVoiceInput { return "文字和语音已配置" }
        if capabilities.canControlDesktop { return "文字控制已配置" }
        return "待完成配置"
    }
}

// MARK: - Shared Apple-HIG Dashboard Components

struct DashboardPageShell<HeaderTrailing: View, Content: View>: View {
    let title: String
    let subtitle: String
    let headerTrailing: HeaderTrailing
    let content: Content

    init(
        title: String,
        subtitle: String,
        @ViewBuilder headerTrailing: () -> HeaderTrailing = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.headerTrailing = headerTrailing()
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.system(size: 22, weight: .semibold))
                            .tracking(-0.3)
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.quiet)
                    }
                    Spacer(minLength: 12)
                    headerTrailing
                }
                .padding(.top, 4)

                content
            }
            .padding(.horizontal, 28)
            .padding(.top, 26)
            .padding(.bottom, 28)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

struct DashboardSurface<Content: View>: View {
    var spacing: CGFloat = 12
    var padding: CGFloat = 16
    var highlightBorder: Color? = nil
    let content: Content

    init(
        spacing: CGFloat = 12,
        padding: CGFloat = 16,
        highlightBorder: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.padding = padding
        self.highlightBorder = highlightBorder
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(padding)
        .background(Color.tile, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(highlightBorder ?? Color.rule, lineWidth: highlightBorder != nil ? 1.1 : 0.8)
        )
    }
}

struct DashboardStatusPill: View {
    let text: String
    var icon: String? = nil
    var tint: Color = .accentBlue

    var body: some View {
        HStack(spacing: 4.5) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
            }
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8.5)
        .padding(.vertical, 3.5)
        .background(tint.opacity(0.11), in: Capsule())
        .overlay(Capsule().stroke(tint.opacity(0.22), lineWidth: 0.6))
    }
}

struct CompatibilityIssuesView: View {
    let issues: [ModelCompatibilityIssue]
    let onApplyFix: (ModelCompatibilityIssue.QuickFix) -> Void

    var body: some View {
        if !issues.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(issues) { issue in
                    let tint: Color = {
                        switch issue.severity {
                        case .error: return .red
                        case .warning: return .orange
                        case .info: return .accentBlue
                        }
                    }()
                    let icon: String = {
                        switch issue.severity {
                        case .error: return "xmark.octagon.fill"
                        case .warning: return "exclamationmark.triangle.fill"
                        case .info: return "info.circle.fill"
                        }
                    }()
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: icon)
                            .font(.system(size: 13))
                            .foregroundStyle(tint)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(issue.title)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(Color.ink)
                            Text(issue.detail)
                                .font(.system(size: 11.5))
                                .foregroundStyle(Color.quiet)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        if let fix = issue.fix, let label = issue.fixLabel {
                            Button(label) { onApplyFix(fix) }
                                .buttonStyle(Soft(emphasis: true))
                        }
                    }
                    .padding(11)
                    .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(tint.opacity(0.22), lineWidth: 0.8))
                }
            }
        }
    }
}

extension Color {
    static let readyGreen = adaptive(0x16803C, 0x34D399)
}
