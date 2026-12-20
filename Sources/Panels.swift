import SwiftUI
import AppKit
import CoreGraphics

struct CapsuleHideReason: OptionSet, Sendable, Hashable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }
    static let webrtcVideoTransmission = CapsuleHideReason(rawValue: 1 << 0)
    static let activeScreenCapture      = CapsuleHideReason(rawValue: 1 << 1)
    static let osScreenSharing          = CapsuleHideReason(rawValue: 1 << 2)
}

@MainActor
final class CapsuleVisibilityController: ObservableObject {
    static let shared = CapsuleVisibilityController()
    @Published private(set) var hideReasons: CapsuleHideReason = []
    var isHidden: Bool { !hideReasons.isEmpty }
    var onVisibilityChanged: ((Bool) -> Void)?

    func setReason(_ reason: CapsuleHideReason, active: Bool) {
        let previousHidden = isHidden
        if active {
            hideReasons.insert(reason)
        } else {
            hideReasons.remove(reason)
        }
        if previousHidden != isHidden {
            onVisibilityChanged?(isHidden)
        }
    }

    func reset() {
        let previousHidden = isHidden
        hideReasons = []
        if previousHidden != isHidden {
            onVisibilityChanged?(false)
        }
    }
}

@MainActor
final class ScreenSharingMonitor {
    private let visibility: CapsuleVisibilityController
    private var timer: Timer?
    private let ownPID: pid_t
    private let pollInterval: TimeInterval

    init(
        visibility: CapsuleVisibilityController? = nil,
        ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        pollInterval: TimeInterval = 1.0
    ) {
        self.visibility = visibility ?? .shared
        self.ownPID = ownPID
        self.pollInterval = pollInterval
    }

    func start() {
        stop()
        pollOnce()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollOnce()
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    func pollOnce() {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let active = Self.detectOSScreenSharing(in: windows, excludingPID: ownPID)
        visibility.setReason(.osScreenSharing, active: active)
    }

    nonisolated static func detectOSScreenSharing(in windows: [[String: Any]], excludingPID: pid_t) -> Bool {
        for info in windows {
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == excludingPID {
                continue
            }
            if let pidNum = info[kCGWindowOwnerPID as String] as? Int32, pidNum == excludingPID {
                continue
            }
            if let pidInt = info[kCGWindowOwnerPID as String] as? Int, pid_t(pidInt) == excludingPID {
                continue
            }

            let owner = (info[kCGWindowOwnerName as String] as? String ?? "").lowercased()
            let title = (info[kCGWindowName as String] as? String ?? "").lowercased()
            let layer = info[kCGWindowLayer as String] as? Int ?? 0

            // 1. macOS Screen Sharing Agent / Screen Sharing app windows
            if owner == "screensharingagent" ||
                owner == "com.apple.screensharing" ||
                owner == "screen sharing" ||
                owner.contains("screensharingagent") ||
                owner.contains("screensharing") {
                return true
            }

            // 2. screencaptureui active sharing/recording bar
            if owner == "screencaptureui" {
                if title.contains("sharing") ||
                    title.contains("recording") ||
                    title.contains("screen") ||
                    title.contains("共享") ||
                    title.contains("录制") ||
                    layer >= 20 {
                    return true
                }
            }

            // 3. ControlCenter active sharing / recording indicator windows (exclude idle menu bar items)
            if owner == "controlcenter" || owner == "control center" {
                let indicatorHints = [
                    "screensharing", "screen sharing",
                    "screenrecording", "screen recording",
                    "sharing", "recording",
                    "屏幕共享", "屏幕录制", "正在共享", "正在录制"
                ]
                if indicatorHints.contains(where: { title.contains($0) }) &&
                    !title.contains("brightness") &&
                    !title.contains("sound") {
                    return true
                }
            }
        }
        return false
    }
}

struct HUD: View {
    @ObservedObject var state: Session
    @ObservedObject var voice: VoiceInput

    static let capsuleWidth: CGFloat = 416

    static func preferredSize(for state: Session) -> NSSize {
        var height: CGFloat = 48 // Top capsule bar (46pt) + shadow breathing room
        if !state.hudBanner.isEmpty {
            height += 30
        }
        let userText = activeUserText(for: state)
        if !userText.isEmpty {
            let lines = estimatedLines(for: userText, charsPerLine: 22, maxLines: 2)
            height += 6 + 20 + CGFloat(lines) * 17
        }
        let replyText = activeReplyText(for: state)
        if !replyText.isEmpty {
            let lines = estimatedLines(for: replyText, charsPerLine: 23, maxLines: 5)
            height += 6 + 34 + CGFloat(lines) * 18
        }
        return NSSize(width: capsuleWidth, height: ceil(height + 6))
    }

    private static func estimatedLines(for text: String, charsPerLine: Int, maxLines: Int) -> Int {
        let compact = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !compact.isEmpty else { return 0 }
        var units = 0
        for scalar in compact.unicodeScalars {
            units += scalar.value > 0x2E7F ? 2 : 1
        }
        let perLineUnits = max(12, charsPerLine * 2)
        let lines = max(1, Int(ceil(Double(units) / Double(perLineUnits))))
        return min(maxLines, lines)
    }

    private static func activeUserText(for state: Session) -> String {
        let live = state.heard.trimmed
        if !live.isEmpty && (state.listening || state.heardAt >= state.finishedAt) {
            return live
        }
        return state.lastUserUtterance.trimmed
    }

    private static func activeReplyText(for state: Session) -> String {
        let bubble = state.bubbleReply.trimmed
        if !bubble.isEmpty { return bubble }
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        let res = state.result.trimmed
        if !res.isEmpty, res != "已停止" {
            return res
        }
        return ""
    }

    private var liveLevel: CGFloat {
        state.prefs.apiProtocol == .webrtc ? state.webrtcLevel : voice.level
    }

    private var isActivelySpeaking: Bool {
        state.listening && (!state.heard.trimmed.isEmpty && state.heardAt > state.finishedAt || liveLevel > 0.08)
    }

    private var userBubbleText: String {
        Self.activeUserText(for: state)
    }

    private var replyBubbleText: String {
        Self.activeReplyText(for: state)
    }

    var body: some View {
        VStack(spacing: 6) {
            if !state.hudBanner.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: 6, height: 6)
                    Text(state.hudBanner)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 4.5)
                .background(Color(rgb: 0x0F1117).opacity(0.94), in: Capsule())
                .overlay(Capsule().stroke(Color.cyan.opacity(0.45), lineWidth: 0.85))
            }

            // 1. Top Dynamic-Island Conversational Capsule Bar
            HStack(spacing: 9) {
                Button { state.startVoice(global: true) } label: {
                    ZStack {
                        Circle()
                            .fill(
                                state.listening
                                ? LinearGradient(
                                    colors: [Color(rgb: 0x38BDF8), Color.accentBlue],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                                : LinearGradient(
                                    colors: [Color.white.opacity(0.14), Color.white.opacity(0.06)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 30, height: 30)
                            .overlay(
                                Circle().stroke(Color.white.opacity(state.listening ? 0.36 : 0.14), lineWidth: 0.75)
                            )

                        if state.listening {
                            HStack(spacing: 2) {
                                ForEach(0..<5, id: \.self) { i in
                                    let ratio = [0.42, 0.80, 1.0, 0.76, 0.46][i]
                                    Capsule()
                                        .fill(Color.white)
                                        .frame(width: 2.1, height: 4.5 + (4.5 + 11 * liveLevel) * ratio)
                                }
                            }
                            .animation(state.reduceMotion ? nil : .linear(duration: 0.08), value: liveLevel)
                        } else {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                }
                .buttonStyle(.plain)
                .help(state.listening ? "点击暂停语音聆听" : "点击开启对话胶囊聆听")

                Button {
                    state.toggleComposer?()
                } label: {
                    HStack(spacing: 6) {
                        Text(capsuleBadgeTitle)
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(capsuleBadgeTint)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(capsuleBadgeTint.opacity(0.16), in: Capsule())

                        Text(primaryCapsuleText)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.95))
                            .lineLimit(1)
                            .truncationMode(isShowingLiveTranscript ? .head : .tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("点击输入文字与 AirCue 交流或下达指令 (⌥Space)")

                if !state.backlog.isEmpty {
                    Text("+\(state.backlog.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color(rgb: 0x7DD3FC))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentBlue.opacity(0.22), in: Capsule())
                }

                Button {
                    state.toggleComposer?()
                } label: {
                    Image(systemName: "character.bubble.fill")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.78))
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.09), in: Circle())
                }
                .buttonStyle(.plain)
                .help("打字交流 / 纠偏")

                if state.busy || state.listening {
                    Button { state.stop() } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color(rgb: 0x0F1117))
                            .frame(width: 25, height: 25)
                            .background(Color.white, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("停止语音与当前操作")
                } else {
                    Button { state.onCloseHUD?() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.75))
                            .frame(width: 25, height: 25)
                            .background(Color.white.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("收起对话胶囊")
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 9)
            .frame(height: 46)
            .frame(maxWidth: .infinity)
            .background {
                ZStack {
                    Color(rgb: 0x0E1016).opacity(state.reduceTransparency ? 1.0 : 0.91)
                    LinearGradient(
                        colors: [
                            isActivelySpeaking ? Color(rgb: 0x38BDF8).opacity(0.16) : Color.accentBlue.opacity(state.listening ? 0.10 : 0.03),
                            Color.clear
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                }
                .clipShape(Capsule())
            }
            .overlay(
                Capsule().stroke(
                    LinearGradient(
                        colors: capsuleRimColors,
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: isActivelySpeaking || state.busy ? 1.15 : 0.85
                )
            )
            .foregroundStyle(Color.white)

            // 2. Floating User Utterance Bubble (Right-aligned sapphire pill)
            if !userBubbleText.isEmpty {
                HStack {
                    Spacer(minLength: 36)
                    HStack(spacing: 6) {
                        Image(systemName: state.heard.trimmed.isEmpty ? "waveform" : "mic.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color(rgb: 0x7DD3FC))
                        Text(userBubbleText)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7.5)
                    .background {
                        ZStack {
                            Color(rgb: 0x101522).opacity(state.reduceTransparency ? 1.0 : 0.92)
                            LinearGradient(
                                colors: [Color.accentBlue.opacity(0.32), Color(rgb: 0x0284C7).opacity(0.18)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(Color(rgb: 0x38BDF8).opacity(0.42), lineWidth: 0.85)
                    )
                }
                .padding(.horizontal, 4)
            }

            // 3. Skydive-Style Real-Time Conversational Feedback Bubble
            if !replyBubbleText.isEmpty {
                HStack(alignment: .top, spacing: 9) {
                    AirCueMark(size: 20)
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text(state.busy ? "AirCue · 实时执行" : "AirCue · 对话反馈")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Color(rgb: 0x93C5FD))
                            if state.busy {
                                Circle()
                                    .fill(Color(rgb: 0x38BDF8))
                                    .frame(width: 5, height: 5)
                            }
                            Spacer()
                            if !state.busy {
                                Button {
                                    state.bubbleReply = ""
                                    state.lastUserUtterance = ""
                                    state.result = ""
                                } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(Color.white.opacity(0.48))
                                        .frame(width: 16, height: 16)
                                }
                                .buttonStyle(.plain)
                                .help("清空对话气泡")
                            }
                        }

                        Text(replyBubbleText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.96))
                            .lineSpacing(2.5)
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Color(rgb: 0x0E1015).opacity(state.reduceTransparency ? 1.0 : 0.94),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.85
                        )
                )
                .padding(.horizontal, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private var isShowingLiveTranscript: Bool {
        state.listening && !state.heard.trimmed.isEmpty && state.heardAt >= state.finishedAt
    }

    private var capsuleBadgeTitle: String {
        if isShowingLiveTranscript || isActivelySpeaking { return "正在说" }
        if state.busy { return "执行中" }
        if state.listening { return "聆听中" }
        return "待机"
    }

    private var capsuleBadgeTint: Color {
        if isShowingLiveTranscript || isActivelySpeaking { return Color(rgb: 0x38BDF8) }
        if state.busy { return Color(rgb: 0x60A5FA) }
        if state.listening { return Color(rgb: 0x34D399) }
        return Color.white.opacity(0.70)
    }

    private var capsuleRimColors: [Color] {
        if isActivelySpeaking {
            return [Color(rgb: 0x38BDF8).opacity(0.85), Color.accentBlue.opacity(0.55)]
        }
        if state.busy {
            return [Color.accentBlue.opacity(0.78), Color(rgb: 0x818CF8).opacity(0.45)]
        }
        if state.listening {
            return [Color.white.opacity(0.28), Color.accentBlue.opacity(0.32)]
        }
        return [Color.white.opacity(0.20), Color.white.opacity(0.08)]
    }

    private var primaryCapsuleText: String {
        if isShowingLiveTranscript {
            return state.heard.trimmed
        }
        if state.busy {
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if state.listening {
            return "直接开口对话，或下达桌面操作指令"
        }
        return state.result.isEmpty ? "点击麦克风说话，或点此打字交流" : state.result
    }
}

struct ReviewOverlayView: View {
    @ObservedObject var state: Session

    var body: some View {
        Group {
            if let card = state.pending {
                ReviewView(state: state, card: card)
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(
                        FrostedGlassBackground(
                            material: .hudWindow,
                            blendingMode: .behindWindow,
                            reduceTransparency: state.reduceTransparency
                        )
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.rule, lineWidth: 0.9))
                    .foregroundStyle(Color.ink)
                    .tint(Color.accentBlue)
            } else {
                Color.clear
            }
        }
    }
}

struct Launcher: View {
    @ObservedObject var state: Session
    var onCancel: (() -> Void)? = nil
    @FocusState var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            Button { state.startVoice(global: true) } label: {
                Image(systemName: state.listening ? "waveform" : "mic.fill")
                    .font(.system(size: 14.5))
                    .foregroundStyle(Color.accentBlue)
                    .frame(width: 22, height: 25)
            }
            .buttonStyle(.plain)
            .help("持续聆听")

            TextField(state.busy || state.pending != nil ? "输入补充说明或纠偏方向，回车发送…" : "与 AirCue 对话交流，或输入桌面操作指令…", text: $state.newTaskText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .medium))
                .focused($focused)
                .onSubmit { submit() }
                .onExitCommand { cancel() }

            if state.newTaskText.trimmed.isEmpty {
                Button { cancel() } label: {
                    Image(systemName: "xmark").frame(width: 25, height: 25)
                }
                .buttonStyle(.plain)
                .help("关闭 (Esc)")
            } else {
                Button { submit() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 27, height: 27)
                        .background(Color.accentBlue, in: Circle())
                }
                .buttonStyle(.plain)
                .help("执行")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            FrostedGlassBackground(
                material: .hudWindow,
                blendingMode: .behindWindow,
                reduceTransparency: state.reduceTransparency
            )
        )
        .clipShape(Capsule())
        .overlay(Capsule().stroke(Color.rule, lineWidth: 0.9))
        .foregroundStyle(Color.ink)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }

    private func cancel() {
        if let onCancel {
            onCancel()
        } else {
            state.onLauncherClose?()
        }
    }

    private func submit() {
        let text = state.newTaskText.trimmed
        guard !text.isEmpty else { return }
        state.newTaskText = ""
        if state.busy || state.pending != nil {
            state.steerFromLauncher(text)
        } else {
            state.instruction = text
            state.start()
        }
        state.onLauncherClose?()
    }
}
