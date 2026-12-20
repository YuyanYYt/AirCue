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

/// Organic multi-petal cloud orb matching Skydive's native top floating voice indicator.
private struct SkydiveCloudOrb: View {
    let active: Bool
    let level: CGFloat
    let reduceMotion: Bool

    var body: some View {
        Canvas { ctx, sz in
            let cx = sz.width / 2
            let cy = sz.height / 2
            let boost = reduceMotion ? 0 : min(1.0, max(0, level)) * 3.2
            let baseR: CGFloat = 11.5 + boost * 0.6

            let offsets: [(CGFloat, CGFloat, CGFloat)] = [
                (0, -4.2, 1.02),
                (-5.0, -1.0, 0.95),
                (5.0, -0.8, 0.96),
                (-3.4, 3.8, 0.92),
                (3.6, 3.6, 0.92)
            ]

            for (dx, dy, scale) in offsets {
                let r = baseR * scale
                let rect = CGRect(x: cx + dx - r, y: cy + dy - r, width: r * 2, height: r * 2)
                let petal = Path(ellipseIn: rect)
                if active {
                    ctx.fill(
                        petal,
                        with: .radialGradient(
                            Gradient(colors: [
                                Color(rgb: 0xBAE6FD).opacity(0.82),
                                Color(rgb: 0x38BDF8).opacity(0.76),
                                Color(rgb: 0x0284C7).opacity(0.28)
                            ]),
                            center: CGPoint(x: rect.midX, y: rect.midY),
                            startRadius: 1,
                            endRadius: r
                        )
                    )
                } else {
                    ctx.fill(
                        petal,
                        with: .radialGradient(
                            Gradient(colors: [
                                Color(rgb: 0xCBD5E1).opacity(0.42),
                                Color(rgb: 0x64748B).opacity(0.32),
                                Color(rgb: 0x334155).opacity(0.14)
                            ]),
                            center: CGPoint(x: rect.midX, y: rect.midY),
                            startRadius: 1,
                            endRadius: r
                        )
                    )
                }
            }

            let coreR: CGFloat = active ? 8.5 : 7.0
            let coreRect = CGRect(x: cx - coreR, y: cy - coreR, width: coreR * 2, height: coreR * 2)
            ctx.fill(
                Path(ellipseIn: coreRect),
                with: .radialGradient(
                    Gradient(colors: [
                        Color.white.opacity(active ? 0.65 : 0.24),
                        (active ? Color(rgb: 0x38BDF8) : Color(rgb: 0x94A3B8)).opacity(0.05)
                    ]),
                    center: CGPoint(x: cx, y: cy),
                    startRadius: 0.5,
                    endRadius: coreR
                )
            )
        }
        .frame(width: 44, height: 42)
        .scaleEffect(reduceMotion ? 1.0 : (1.0 + min(0.12, level * 0.14)))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: level)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: active)
    }
}

struct HUD: View {
    @ObservedObject var state: Session
    @ObservedObject var voice: VoiceInput

    static let canvasWidth: CGFloat = 336

    static func preferredSize(for state: Session) -> NSSize {
        let reply = state.bubbleReply.trimmed
        let isIdleBar = !state.listening && !state.busy && reply.isEmpty && state.hudBanner.isEmpty
        if isIdleBar {
            return NSSize(width: 212, height: 38)
        }
        var height: CGFloat = 66 // Cloud orb (42) + overlapping 24pt micro-pill
        if !state.hudBanner.isEmpty || state.slowConnection {
            height += 25
        }
        if !reply.isEmpty {
            let lines = estimatedLines(for: reply, charsPerLine: 20, maxLines: 4)
            height += 8 + 20 + CGFloat(lines) * 18
        }
        return NSSize(width: canvasWidth, height: ceil(height + 8))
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

    private var liveLevel: CGFloat {
        state.prefs.usesWebRTCVoiceSession ? state.webrtcLevel : voice.level
    }

    private var isShowingLiveTranscript: Bool {
        state.listening && !state.heard.trimmed.isEmpty && state.heardAt >= state.finishedAt
    }

    private var orbActive: Bool {
        state.busy || isShowingLiveTranscript || liveLevel > 0.07 || !state.bubbleReply.trimmed.isEmpty
    }

    private var microPillLabel: String {
        if state.phase == .opening {
            return "Connecting..."
        }
        if isShowingLiveTranscript {
            return state.heard.trimmed
        }
        if state.busy {
            let tag = state.capsuleIntentTag.trimmed
            return tag.isEmpty ? "Working" : tag
        }
        if state.listening {
            return "Listening"
        }
        return "Control computer"
    }

    private var secondaryMicroPillText: String? {
        if !state.hudBanner.trimmed.isEmpty {
            return state.hudBanner.trimmed
        }
        if state.slowConnection && (state.busy || state.listening) {
            return "Slow connection"
        }
        return nil
    }

    var body: some View {
        let replyText = state.bubbleReply.trimmed
        let showIdleLauncherPill = !state.listening && !state.busy && replyText.isEmpty && state.hudBanner.isEmpty

        VStack(spacing: 5) {
            if showIdleLauncherPill {
                // Native Skydive idle micro-pill ("Control computer   🎤")
                HStack(spacing: 10) {
                    Button {
                        state.toggleComposer?()
                    } label: {
                        Text("Control computer")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.86))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Button {
                        state.startVoice(global: true)
                    } label: {
                        Image(systemName: "mic")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.86))
                    }
                    .buttonStyle(.plain)
                    .help("开启语音")
                }
                .padding(.horizontal, 13)
                .frame(width: 196, height: 30)
                .background(Color(rgb: 0x16181D).opacity(state.reduceTransparency ? 1.0 : 0.88), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.75))
            } else {
                // 1. Organic Cloud Orb + Overlapping Auto-Width Tiny Micro-Capsule
                VStack(spacing: -7) {
                    Button {
                        if state.busy {
                            state.toggleComposer?()
                        } else {
                            state.startVoice(global: true)
                        }
                    } label: {
                        SkydiveCloudOrb(active: orbActive, level: liveLevel, reduceMotion: state.reduceMotion)
                    }
                    .buttonStyle(.plain)
                    .help("点击说话或输入文字指令")

                    HStack(spacing: 6) {
                        Button {
                            state.toggleComposer?()
                        } label: {
                            Text(microPillLabel)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .truncationMode(isShowingLiveTranscript ? .head : .tail)
                                .frame(maxWidth: 168)
                        }
                        .buttonStyle(.plain)
                        .help("点击打字输入指令 (⌥Space)")

                        Button {
                            if state.busy || state.listening {
                                state.stop()
                            } else {
                                state.onCloseHUD?()
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(Color.white)
                                    .frame(width: 15, height: 15)
                                RoundedRectangle(cornerRadius: 1.4, style: .continuous)
                                    .fill(Color(rgb: 0x14161B))
                                    .frame(width: 5.5, height: 5.5)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("停止")
                    }
                    .padding(.leading, 10)
                    .padding(.trailing, 5.5)
                    .frame(height: 24)
                    .background(Color(rgb: 0x15171C).opacity(state.reduceTransparency ? 1.0 : 0.92), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 0.75))
                }

                // 2. Independent Tiny Status Micro-Pill (e.g. "Slow connection" or transient notice)
                if let subPill = secondaryMicroPillText {
                    HStack(spacing: 4.5) {
                        Image(systemName: state.slowConnection ? "wifi.exclamationmark" : "sparkles")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.75))
                        Text(subPill)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.85))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .frame(height: 20)
                    .background(Color(rgb: 0x15171C).opacity(state.reduceTransparency ? 1.0 : 0.84), in: Capsule())
                    .overlay(Capsule().stroke(Color.white.opacity(0.13), lineWidth: 0.65))
                }

                // 3. Pure Headerless Skydive Conversational Reply Bubble
                if !replyText.isEmpty {
                    HStack(spacing: 0) {
                        (Text(replyText)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundColor(Color(rgb: 0x111318))
                        + Text(state.busy ? " ●" : "")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Color(rgb: 0x111318)))
                        .lineSpacing(2.5)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(
                        Color.white.opacity(state.reduceTransparency ? 1.0 : 0.96),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.black.opacity(0.08), lineWidth: 0.7)
                    )
                    .shadow(color: Color.black.opacity(0.18), radius: 8, y: 3)
                    .frame(maxWidth: 316)
                    .onTapGesture {
                        if !state.busy {
                            state.bubbleReply = ""
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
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
