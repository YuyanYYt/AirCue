import Foundation

/// Keep the original ASR timestamp attached when editing or moving a queued request.
struct QueuedSpeech {
    var text: String
    let anchor: Timeline.Anchor
    var voiceWindow: PendingVoiceWindow?
    // A launch and its read-only continuation are separate capabilities.
    // This survives queue movement and never comes from dictated content.
    let assistantAfterLaunch: String?

    var awaitsCircleTarget: Bool {
        assistantAfterLaunch != nil && AssistantSurface.request(text) == .circleLead
    }

    mutating func appendCircleTarget(_ part: String) -> Bool {
        guard awaitsCircleTarget, let target = AssistantSurface.extendCircle(text, with: part) else { return false }
        text = target
        return true
    }

    init(_ text: String, at anchor: Timeline.Anchor? = nil, voiceWindow: PendingVoiceWindow? = nil,
         assistantAfterLaunch: String? = nil) {
        self.assistantAfterLaunch = assistantAfterLaunch
        self.text = text
        self.anchor = anchor ?? .init()
        self.voiceWindow = voiceWindow
    }
}

enum LiveSpeechContinuity {
    enum Route: Equatable {
        case normal, aside, enqueue
    }

    /// Screen-inspection or verification questions must reach the visual arbiter rather than
    /// being queued behind the active task or swallowed by a local step-progress banner.
    private static let visualVerificationMarkers = [
        "画面", "屏幕", "页面", "网页", "窗口", "图里", "上面", "里面",
        "报错", "错误", "显示", "看到", "写着", "写了", "写的",
        "对吗", "对不对", "点到", "成功了吗", "好了吗", "完了吗",
        "多少", "多少钱", "价格", "进度", "第几", "哪一集", "多长",
        "百分比", "百分之", "卡在", "右上角", "左上角", "右下角", "左下角"
    ]

    /// True when the utterance is a live screen-inspection / verification question that should
    /// be answered against the current frame by the single-hop visual arbiter.
    static func isVisualVerificationQuestion(_ input: String, apps: [AppTarget]) -> Bool {
        let cleaned = SpokenPrefix.clean(input.trimmed)
        let text = cleaned.isEmpty ? input.trimmed : cleaned
        guard SpeechCommands.isConversationalSpeech(text),
              AppTarget.requestedStart(text, apps: apps) == nil else { return false }
        return visualVerificationMarkers.contains(where: text.contains)
    }

    /// Only used for a fresh ASR utterance while work is in progress. The recognizer's
    /// own correction and command parsers still own edits, stops and continuations.
    static func route(_ input: String, apps: [AppTarget]) -> Route {
        let cleaned = SpokenPrefix.clean(input.trimmed)
        let text = cleaned.isEmpty ? input.trimmed : cleaned
        guard !SpokenEdit.begins(text), SpeechBargeIn.splitStop(text) == nil,
              !SpeechSteering.continuation(text) else { return .normal }
        if LocalActionPlanner.dictatedText(text) != nil || SpeechSteering.isDialogInputInstruction(text) {
            return .enqueue
        }
        // The whole quoted utterance can arrive in one packet. Ask the same parser
        // that handles split packets whether the prefix takes dictated content.
        if let quote = text.firstIndex(where: { "“‘「『\"".contains($0) }) {
            var prefix = SpeechCommands()
            _ = prefix.accept(String(text[..<quote]), apps: [], hasContext: true)
            if prefix.protectsDictation { return .enqueue }
        }
        guard SpeechCommands.isConversationalSpeech(text) else { return .normal }
        // Visual verification / screen-inspection questions (e.g. "左边那个对吗？", "报错写了什么？",
        // "导出到多少了？", "现在是第几集？") need the live visual arbiter immediately.
        if AppTarget.requestedStart(text, apps: apps) == nil &&
            visualVerificationMarkers.contains(where: text.contains) {
            return .normal
        }
        // A question can also be an actionable instruction (e.g. "你能帮我打开云画吗？").
        // Pass `hasContext: true` so contextual directives aren't misclassified as pure small-talk.
        if SpeechCommands.isInstruction(text, hasContext: true) || AppTarget.requestedStart(text, apps: apps) != nil {
            return .enqueue
        }
        return .aside
    }

    /// A new destination invalidates clicks, typing and other unscoped operations on
    /// the old screen. A separately addressed app starts its own chain, including its
    /// dependent steps. A self-contained search can restart a chain in the same app.
    static func independentTail(_ queue: [QueuedSpeech], after replacement: String,
                                target: AppTarget?, apps: [AppTarget]) -> [QueuedSpeech] {
        guard !queue.isEmpty else { return [] }
        let next = BrowserTask.initialApp(replacement, from: target, apps: apps)
        let boundary = queue.firstIndex { entry in
            let text = entry.text
            if AppTarget.requestedStart(text, apps: apps) != nil ||
                CommandPlan.closeTarget(text, apps: apps) != nil { return true }
            if let browser = apps.first(where: { $0.defaultBrowser }),
               BrowserTask.parse(text, in: browser)?.destination != nil { return true }
            guard let target, next?.id == target.id else { return false }
            return SearchSequence.parse(text, target: target, allowImplicitWatch: false) != nil
        }
        guard let boundary else { return [] }
        return Array(queue[boundary...])
    }
}
