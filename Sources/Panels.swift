import SwiftUI
import AppKit
import CoreGraphics

struct CapsuleHideReason: OptionSet, Sendable, Hashable {
    let rawValue: Int
    init(rawValue: Int) { self.rawValue = rawValue }
    static let webrtcVideoTransmission = CapsuleHideReason(rawValue: 1 << 0)
    static let activeScreenCapture      = CapsuleHideReason(rawValue: 1 << 1)
    static let osScreenSharing          = CapsuleHideReason(rawValue: 1 << 2)
    static let liveSampling            = CapsuleHideReason(rawValue: 1 << 3)
    static let plannerCapture          = CapsuleHideReason(rawValue: 1 << 4)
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

            if owner == "screensharingagent" ||
                owner == "com.apple.screensharing" ||
                owner == "screen sharing" ||
                owner.contains("screensharingagent") ||
                owner.contains("screensharing") {
                return true
            }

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

/// Sleek, Apple-native dark-obsidian frosted top capsule restored from the classic AirCue design,
/// paired with a compact conversational reply pill underneath when chatting or answering questions.
struct HUD: View {
    @ObservedObject var state: Session
    @ObservedObject var voice: VoiceInput

    static let activeWidth: CGFloat = 328
    static let idleWidth: CGFloat = 224

    static func preferredSize(for state: Session) -> NSSize {
        let reply = state.bubbleReply.trimmed
        let banner = state.hudBanner.trimmed
        let isIdle = !state.listening && !state.busy && reply.isEmpty && banner.isEmpty
        if isIdle {
            return NSSize(width: idleWidth, height: 42)
        }
        var height: CGFloat = 42
        if !banner.isEmpty || (state.slowConnection && state.busy) {
            height += 26
        }
        if !reply.isEmpty {
            let lines = estimatedLines(for: reply, charsPerLine: 20, maxLines: 4)
            height += 6 + 18 + CGFloat(lines) * 18
        }
        return NSSize(width: activeWidth, height: ceil(height + 4))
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

    private var bannerText: String? {
        if !state.hudBanner.trimmed.isEmpty {
            return state.hudBanner.trimmed
        }
        if state.slowConnection && state.busy {
            return "网络响应较慢，正在等待模型…"
        }
        return nil
    }

    private var capsuleMessage: String {
        if isShowingLiveTranscript {
            return state.heard.trimmed
        }
        if state.busy {
            let tag = state.capsuleIntentTag.trimmed
            if !tag.isEmpty {
                return state.currentApp.isEmpty ? tag : "\(tag) · \(state.currentApp)"
            }
            return state.currentApp.isEmpty ? state.phase.title : "\(state.phase.title) · \(state.currentApp)"
        }
        if case .finished(let status) = state.phase, !state.result.trimmed.isEmpty,
           !state.listening || status == .failed || status == .question {
            return state.result.trimmed
        }
        if state.listening {
            return state.heard.trimmed.isEmpty ? "正在聆听，请直接说话…" : state.heard.trimmed
        }
        return state.result.trimmed.isEmpty ? "点按说话，或输入指令" : state.result.trimmed
    }

    var body: some View {
        let replyText = state.bubbleReply.trimmed
        let isIdle = !state.listening && !state.busy && replyText.isEmpty && bannerText == nil

        VStack(spacing: 5) {
            if let banner = bannerText {
                HStack(spacing: 5) {
                    Circle()
                        .fill(Color.accentBlue)
                        .frame(width: 5.5, height: 5.5)
                    Text(banner)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
                .foregroundStyle(Color.white.opacity(0.92))
                .padding(.horizontal, 10)
                .frame(height: 22)
                .background(Color.obsidian.opacity(state.reduceTransparency ? 1.0 : 0.90), in: Capsule())
                .overlay(Capsule().stroke(Color.accentBlue.opacity(0.45), lineWidth: 0.75))
            }

            // Primary Dark-Obsidian Frosted Horizontal Capsule
            HStack(spacing: 8) {
                Button {
                    state.startVoice(global: true)
                } label: {
                    if state.listening {
                        HStack(spacing: 2.2) {
                            ForEach(0..<4, id: \.self) { i in
                                let ratio = [0.46, 0.84, 1.0, 0.64][i]
                                Capsule()
                                    .fill(Color.accentBlue)
                                    .frame(width: 2.4, height: 4.5 + (5 + 11.5 * liveLevel) * ratio)
                            }
                        }
                        .animation(state.reduceMotion ? nil : .linear(duration: 0.08), value: liveLevel)
                        .frame(width: 22, height: 24)
                    } else if state.busy {
                        Circle()
                            .fill(Color.accentBlue)
                            .frame(width: 7.5, height: 7.5)
                            .frame(width: 22, height: 24)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.white.opacity(0.88))
                            .frame(width: 22, height: 24)
                    }
                }
                .buttonStyle(.plain)
                .help(state.listening ? "结束聆听" : "开始聆听")

                Button {
                    state.toggleComposer?()
                } label: {
                    Text(capsuleMessage)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isShowingLiveTranscript ? Color.white : Color.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(isShowingLiveTranscript ? .head : .tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("输入文字指令 (\(state.keys.showLabel))")

                if !state.backlog.isEmpty {
                    Text("+\(state.backlog.count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.accentBlue)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(Color.accentBlue.opacity(0.18), in: Capsule())
                }

                if state.busy || state.listening {
                    Button {
                        state.stop()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(Color.obsidian)
                            .frame(width: 22, height: 22)
                            .background(Color.white, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("停止")
                } else {
                    Button {
                        state.onCloseHUD?()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.65))
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.plain)
                    .help("收起胶囊")
                }
            }
            .padding(.leading, 11)
            .padding(.trailing, 8)
            .frame(width: isIdle ? Self.idleWidth : Self.activeWidth, height: 38)
            .background(Color.obsidian.opacity(state.reduceTransparency ? 1.0 : 0.90), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
            .foregroundStyle(Color.white)

            // Compact Conversational Reply Pill (only shown when AI speaks back or answers a question)
            if !replyText.isEmpty {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentBlue)
                        .padding(.top, 2)
                    Text(replyText)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.95))
                        .lineSpacing(2)
                        .lineLimit(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 8.5)
                .frame(maxWidth: Self.activeWidth, alignment: .leading)
                .background(Color.obsidian.opacity(state.reduceTransparency ? 1.0 : 0.88), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color.white.opacity(0.14), lineWidth: 0.75))
                .onTapGesture {
                    if !state.busy {
                        state.bubbleReply = ""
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

            TextField(state.busy || state.pending != nil ? "输入新方向纠偏，回车切换…" : "输入指令或对话内容，回车执行…", text: $state.newTaskText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .medium))
                .focused($focused)
                .onSubmit { submit() }
                .onExitCommand { cancel() }

            if state.newTaskText.trimmed.isEmpty {
                Button { cancel() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.quiet)
                        .frame(width: 25, height: 25)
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
