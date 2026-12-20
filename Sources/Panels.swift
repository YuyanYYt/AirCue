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

    var body: some View {
        VStack(spacing: 5) {
            if !state.hudBanner.isEmpty {
                HStack(spacing: 5) {
                    Circle().fill(Color.accentBlue).frame(width: 5.5, height: 5.5)
                    Text(state.hudBanner)
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(Color.obsidian.opacity(0.92), in: Capsule())
                .overlay(Capsule().stroke(Color.accentBlue.opacity(0.55), lineWidth: 0.8))
            }

            HStack(spacing: 9) {
                Button { state.startVoice(global: true) } label: {
                    let hudLevel = state.prefs.apiProtocol == .webrtc ? state.webrtcLevel : voice.level
                    if state.listening {
                        HStack(spacing: 2.2) {
                            ForEach(0..<4, id: \.self) { i in
                                let ratio = [0.46, 0.82, 1.0, 0.65][i]
                                Capsule()
                                    .fill(Color.accentBlue)
                                    .frame(width: 2.4, height: 4 + (5 + 12 * hudLevel) * ratio)
                            }
                        }
                        .animation(state.reduceMotion ? nil : .linear(duration: 0.09), value: hudLevel)
                        .frame(width: 23, height: 25)
                    } else {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 12.5, weight: .medium))
                            .frame(width: 23, height: 25)
                    }
                }
                .buttonStyle(.plain)
                .help(state.listening ? "结束聆听" : "开始聆听")

                Button {
                    if state.busy { state.onMain?() } else { state.toggleComposer?() }
                } label: {
                    Text(message)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(state.busy ? .tail : .head)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(state.busy ? "打开 AirCue" : "输入文字指令")

                if !state.backlog.isEmpty {
                    Text("+\(state.backlog.count)")
                        .foregroundStyle(Color.white.opacity(0.66))
                        .font(.caption2)
                }

                if state.busy || state.listening {
                    Button { state.stop() } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.obsidian)
                            .frame(width: 23, height: 23)
                            .background(Color.white, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("结束")
                } else {
                    Button { state.onCloseHUD?() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 23, height: 23)
                    }
                    .buttonStyle(.plain)
                    .help("关闭")
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 8)
            .frame(height: 40)
            .frame(maxWidth: .infinity)
            .background(Color.obsidian.opacity(state.reduceTransparency ? 1.0 : 0.90), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.16), lineWidth: 0.8))
            .foregroundStyle(Color.white)
        }
    }

    private var message: String {
        if state.busy { return state.currentApp.isEmpty ? state.phase.title : state.phase.title + " · " + state.currentApp }
        if state.listening && !state.heard.isEmpty && state.heardAt > state.finishedAt {
            return state.heard
        }
        if case .finished(let status) = state.phase, !state.result.isEmpty,
           !state.listening || status == .failed || status == .question {
            return state.result
        }
        if state.listening { return state.heard.isEmpty ? "说话或输入指令" : state.heard }
        return state.result.isEmpty ? "说话或输入指令" : state.result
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

            TextField(state.busy || state.pending != nil ? "输入新方向纠偏，回车切换" : "输入指令", text: $state.newTaskText)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5))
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
