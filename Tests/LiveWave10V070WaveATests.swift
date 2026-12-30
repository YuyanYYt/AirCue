import AppKit
import Foundation

@MainActor
enum LiveWave10V070WaveATests {
    static func run(base: URL) async throws {
        try testBubbleNLPPositiveAndNegativeMatrix()
        try testMultiTurnReplyContextAndSessionIntegration(base: base)
        try testReplyUIControlAuthorizationAndManifest()
        try testMorningLogRootFixes(base: base)
        try await testPreferencesInteractionModeDodgeScrollAndPointerYield(base: base)
        print("PASS LiveWave10V070WaveATests")
    }

    // 1. All 5 live bubble failures + GPT C3 9 positive / 7 negative expressions
    private static func testBubbleNLPPositiveAndNegativeMatrix() throws {
        let resolver: any CaptionIntentResolving = DeterministicCaptionIntentResolver()

        // 5 live failures + extended positive expressions
        try check(
            resolver.resolveLocal("呃，字幕往左边移一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .left,
            "Filler-prefixed bubble move resolves locally"
        )
        try check(
            resolver.resolveLocal("你可以把字幕往左边移一点吗", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .left,
            "Polite modal question with concrete move passes Predicate-Specificity Gate"
        )
        try check(
            resolver.resolveLocal("这个字幕能不能往左边挪一点？", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .left,
            "Post-subject modal question with concrete move passes Predicate-Specificity Gate"
        )
        try check(
            resolver.resolveLocal("再往左边挪一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .left,
            "Directional bare move succeeds whenever hasRecentReply == true (no prior step required)"
        )
        let upperMove = resolver.resolveLocal("上面那个往左移一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)
        try check(upperMove?.position == .upper && upperMove?.move == .left,
                  "Positioned reference '上面那个往左移一点' targets upper bubble left")
        let upperLine = resolver.resolveLocal("上面那一条往右边一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)
        try check(upperLine?.position == .upper && upperLine?.move == .right,
                  "Positioned line reference '上面那一条往右边一点' targets upper bubble right")

        let combined = resolver.resolveLocal("往左移一点再变大一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)
        try check(combined?.move == .left && combined?.action == .larger,
                  "Combined 2-clause join parses both move (.left) and non-dismiss action (.larger)")

        try check(
            resolver.resolveLocal("你这个字太小了", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.action == .larger,
            "Owned font-size complaint '你这个字太小了' maps to .larger"
        )
        try check(
            resolver.resolveLocal("大过头了，缩回来一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.action == .smaller,
            "Oversized complaint + shrink clause maps to .smaller"
        )
        try check(
            resolver.resolveLocal("把弹窗往右移", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .right,
            "Bare '弹窗' move succeeds when assistant reply is visible"
        )
        try check(
            resolver.resolveLocal("默认大小", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.action == .resetSize,
            "'默认大小' maps to .resetSize when recent reply exists"
        )
        try check(
            resolver.resolveLocal("默认大小", hasRecentReply: false, hasPriorStep: false, hasVisibleReply: false) == nil,
            "Bare '默认大小' does not hijack unrelated app settings when no reply is visible"
        )
        try check(
            resolver.resolveLocal("靠右一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.move == .right,
            "'靠右一点' maps to .right when recent reply exists"
        )
        try check(
            resolver.resolveLocal("放回左上角", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.anchor == .topLeft &&
            resolver.resolveLocal("把气泡移到右下角", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.anchor == .bottomRight &&
            resolver.resolveLocal("字幕居中", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)?.anchor == .center,
            "Anchor placement parses corners and center"
        )
        let anchorAndSize = resolver.resolveLocal("把这个字幕放到右上角，再调大一点", hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true)
        try check(anchorAndSize?.anchor == .topRight && anchorAndSize?.action == .larger,
                  "Combined anchor + style parses both anchor and action")

        // Negative matrix (MUST ALL stay strictly nil)
        let negatives = [
            "关闭系统登录弹窗",
            "你可以给气泡换色吗",
            "把你的气泡调小了吗？",
            "不要关掉气泡",
            "关闭视频字幕",
            "输入“关闭气泡”",
            "关闭气泡并点击按钮",
            "把这个移到左边去",
            "为什么你的气泡是白色的？",
            "气泡往左挪一点再点确认",
            "把弹窗关掉再点确认"
        ]
        for text in negatives {
            try check(
                resolver.resolveLocal(text, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true) == nil,
                "Negative expression must NOT match local reply control: \(text)"
            )
        }
        try check(
            resolver.resolveLocal("关闭弹窗", hasRecentReply: false, hasPriorStep: false, hasVisibleReply: false) == nil,
            "Bare '关闭弹窗' with no visible reply must stay nil (external modal)"
        )
        try check(
            SpokenPrefix.stripLeadingFillers("呃，字幕往左边移一点") == "字幕往左边移一点" &&
            SpokenPrefix.stripLeadingFillers("那个，把气泡调大") == "把气泡调大" &&
            SpokenPrefix.stripLeadingFillers("这个字幕往左移") == "这个字幕往左移",
            "stripLeadingFillers strips vocal fillers & comma-delimited '那个，' without stripping bare demonstratives"
        )
    }

    // 2. ReplyContext state + multi-turn Session integration
    private static func testMultiTurnReplyContextAndSessionIntegration(base: URL) throws {
        // Unit-level ReplyContext invariants
        var ctx = ReplyContext()
        let t0 = Date()
        ctx.recordReplyShown(1, at: t0)
        try check(ctx.hasRecentReply(visibleTargets: [], now: t0.addingTimeInterval(5), window: 15),
                  "ReplyContext reports recent reply within window")
        try check(!ctx.hasRecentReply(visibleTargets: [], now: t0.addingTimeInterval(20), window: 15),
                  "ReplyContext expires recent reply after window when no targets visible")
        let leftStep = ReplyAdjustment.Step(dx: -1, dy: 0)
        ctx.recordMove(id: 1, step: leftStep, at: t0)
        ctx.recordScaleOrTint(id: 1, scaleDirection: 1, at: t0)
        try check(ctx.priorMoveStep(for: 1) == leftStep && ctx.lastScaleDirection == 1,
                  "recordScaleOrTint on same bubble preserves lastMoveStep")
        ctx.recordScaleOrTint(id: 2, scaleDirection: -1, at: t0)
        try check(ctx.selectedReplyID == 2 && ctx.priorMoveStep(for: 2) == nil,
                  "Switching target clears prior move step")
        ctx.markDismissed(2, at: t0)
        try check(ctx.isTombstoned(2) && ctx.selectedReplyID == 2 && ctx.priorMoveStep(for: 2) == nil,
                  "markDismissed tombstones dismissed target without switching to survivor")
        let survivor = [ReplyTarget(id: 1, centerY: 400, tone: .white)]
        try check(ReplyControl(action: .larger).target(in: survivor, continuing: ctx.selectedReplyID) == nil,
                  "Bare follow-up after tombstone never silently hijacks surviving bubble")

        // Session multi-turn sequence: "上面那个往左移一点" -> "放大一点" -> "再多挪一点"
        let session = Session(directory: base.appendingPathComponent("wavea-session"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline") })
        defer { session.tearDown() }
        session.listening = true
        session.phase = .listening

        session.presentConversationalBubble("第一条较早回复", autoFadeAfter: 4)
        let first = session.replyRevision
        session.onKeepReply = { $0 == first }
        session.presentConversationalBubble("第二条最新回复", autoFadeAfter: 4)
        let second = session.replyRevision
        var targets = [
            ReplyTarget(id: second, centerY: 240, tone: .blue, isLatest: true),
            ReplyTarget(id: first, centerY: 600, tone: .white, isLatest: false)
        ]
        session.replyTargets = { _ in targets }

        var events: [String] = []
        session.onNudgeReply = { id, step in
            events.append("nudge:\(id):\(step.dx),\(step.dy)x\(step.amount)")
            return .moved
        }
        session.onMoveReplyAnchor = { id, anchor in
            events.append("anchor:\(id):\(anchor.rawValue)")
            return .moved
        }
        session.onResizeReply = { id, delta in
            events.append("resize:\(id):\(delta)")
            return true
        }
        session.onResetReplySize = { id in
            events.append("resetSize:\(id)")
            return true
        }
        session.onTintReply = { id, tone in
            events.append("tint:\(id):\(tone.rawValue)")
            return true
        }

        try check(session.adjustReplyFromSpeech("上面那个往左移一点") == true, "Move upper bubble left")
        try check(session.adjustReplyFromSpeech("放大一点") == true, "Resize same upper bubble larger")
        try check(session.adjustReplyFromSpeech("再多挪一点") == true, "Continue moving upper bubble left x2 after intervening resize")
        try check(events == [
            "nudge:\(first):-1,0x1.0",
            "resize:\(first):1",
            "nudge:\(first):-1,0x2.0"
        ], "Resize preserved lastMoveStep on bubble A: got \(events)")

        // Combined utterance executes move first, then resize sequentially
        events.removeAll()
        try check(session.adjustReplyFromSpeech("往左移一点再变大一点") == true, "Combined move + resize succeeds")
        try check(events == [
            "nudge:\(first):-1,0x1.0",
            "resize:\(first):1"
        ], "Combined move + resize ran sequentially: got \(events)")

        // Anchor, resetSize, resetTone (via LiveDecision)
        events.removeAll()
        try check(session.adjustReplyFromSpeech("放回左上角") == true, "Anchor topLeft succeeds")
        try check(session.adjustReplyFromSpeech("默认大小") == true, "resetSize succeeds")
        let resetToneDecision = LiveDecision.decode(#"{"text":"恢复默认配色","topic":"independent","reply_action":"reset_tone"}"#, function: "answer_user")
        try check(resetToneDecision?.replyAction == .resetTone, "LiveDecision decodes reset_tone")
        try check(session.adjustReplyFromSpeech("恢复默认颜色", decision: resetToneDecision) == true, "reset_tone tints to .automatic")
        try check(events == [
            "anchor:\(first):top_left",
            "resetSize:\(first)",
            "tint:\(first):automatic"
        ], "Anchor, resetSize, and resetTone wired cleanly: got \(events)")

        // Combined reply_size + tone reply_action applies tone even if size is already at target
        events.removeAll()
        session.onSetReplySize = { _, _ in false }
        let sizeAndTone = LiveDecision.decode(#"{"text":"换色","topic":"independent","reply_size":"large","reply_action":"black"}"#, function: "answer_user")
        try check(sizeAndTone?.replySize == .large && sizeAndTone?.replyAction == .black,
                  "LiveDecision decodes combined reply_size + tone reply_action")
        try check(session.adjustReplyFromSpeech("把气泡设成大号并换成黑色", decision: sizeAndTone) == true &&
                  events == ["tint:\(first):black"],
                  "Combined reply_size + tone applies tone even when size is unchanged: got \(events)")

        // Edge-clamped nudge surfaces user feedback banner and does not record direction
        session.resetReplyDirection()
        session.onNudgeReply = { _, _ in .edgeClamped }
        try check(session.adjustReplyFromSpeech("把字幕往左挪一点") == false, "Edge-clamped nudge returns false")
        try check(session.hudBanner == "已经靠边了，无法再向该方向移动。", "Edge-clamped banner surfaced")
        try check(session.adjustReplyFromSpeech("再多挪一点") == nil, "Edge-clamped move does not create prior direction")

        // Preserve userPlaced bubbles when onClearUnpinnedReplies is wired
        var unpinnedClears = 0
        var fullClears = 0
        session.onClearUnpinnedReplies = { unpinnedClears += 1 }
        session.onClearReplies = { fullClears += 1 }
        session.presentConversationalBubble("固定答案", autoFadeAfter: 4)
        let pinnedID = session.replyRevision
        session.onKeepReply = { $0 == pinnedID }
        targets = [ReplyTarget(id: pinnedID, centerY: 400, tone: .white, userPlaced: true, isLatest: true)]
        session.prepareScreenReplies(for: "打开 Safari 浏览器", sameSurfaceQuestion: false)
        try check(unpinnedClears == 1 && fullClears == 0 && session.retainedReply == pinnedID,
                  "Unrelated desktop task calls onClearUnpinnedReplies and preserves userPlaced reply")
        session.clearScreenReplies()
        try check(fullClears == 1 && session.retainedReply == nil,
                  "Explicit full clear calls onClearReplies")

        // Ephemeral flag propagation via onShowReply
        var lastEphemeral: Bool?
        session.onShowReply = { _, _, _, eph in lastEphemeral = eph }
        session.presentConversationalBubble("隐私回复", autoFadeAfter: 4, ephemeral: true)
        try check(lastEphemeral == true && session.replyIsEphemeral, "ephemeral flag propagated to onShowReply")
    }

    // 3. ReplyUIControl + ReplyUIAuthorization + ReplyManifestFormatter
    private static func testReplyUIControlAuthorizationAndManifest() throws {
        let validSpec = ReplyUISpec.parse(from: ["kind": "reply_ui", "target": "r1", "move": "left", "size": "large"])
        try check(validSpec?.move == .left && validSpec?.size == .large && validSpec?.resolvedTarget == "r1",
                  "ReplyUISpec parses valid move + size")
        try check(ReplyUISpec.parse(from: ["kind": "reply_ui", "move": "left", "anchor": "top_left"]) == nil,
                  "ReplyUISpec rejects move + anchor conflict")
        try check(ReplyUISpec.parse(from: ["kind": "reply_ui", "dismiss": true, "move": "left"]) == nil,
                  "ReplyUISpec rejects dismiss + move")
        try check(ReplyUISpec.parse(from: ["kind": "reply_ui", "target": "all", "move": "left"]) == nil,
                  "ReplyUISpec rejects target=all for non-dismiss")
        try check(ReplyUISpec.parse(from: ["kind": "reply_ui", "target": "all", "dismiss": true])?.dismiss == true,
                  "ReplyUISpec allows target=all for dismiss")

        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let coordSpec = ReplyUISpec(x: 500, y: 200)
        let anchorPt = coordSpec.appKitAnchor(in: screen, coordinateSpace: .norm1000, panelSize: CGSize(width: 300, height: 100))
        try check(anchorPt == CGPoint(x: 720, y: 720), "norm1000 maps cleanly to AppKit top-left anchor")

        let t1 = ReplyTarget(
            id: 10, centerY: 600, tone: .black,
            frame: CGRect(x: 900, y: 500, width: 320, height: 120),
            normalizedRect: CGRect(x: 0.625, y: 0.25, width: 0.22, height: 0.13),
            size: .regular, userPlaced: false, originWasEphemeral: false, isLatest: true
        )
        let moveLeft = ReplyUISpec(move: .left)
        let dismissSpec = ReplyUISpec(dismiss: true)

        try check(
            ReplyUIAuthorization.allows(moveLeft, userUtterance: "挡住右边按钮了，挪开一点", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Allows implicit occlusion avoidance '挡住右边按钮了，挪开一点'"
        )
        try check(
            ReplyUIAuthorization.allows(moveLeft, userUtterance: "气泡往左挪一点再点确认", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Allows companion bubble adjustment '气泡往左挪一点再点确认'"
        )
        try check(
            !ReplyUIAuthorization.allows(moveLeft, userUtterance: "把气泡关掉再点确认", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks non-dismiss ReplyUISpec when companion head is dismiss ('把气泡关掉再点确认')"
        )
        try check(
            !ReplyUIAuthorization.allows(moveLeft, userUtterance: "关闭气泡并点击按钮", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks non-dismiss ReplyUISpec on '关闭气泡并点击按钮'"
        )
        try check(
            !ReplyUIAuthorization.allows(moveLeft, userUtterance: "气泡放哪了，再点确认", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks non-dismiss ReplyUISpec on interrogative head ('气泡放哪了，再点确认')"
        )
        try check(
            !ReplyUIAuthorization.allows(dismissSpec, userUtterance: "帮我点确认", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks webpage-injected reply_ui dismiss on plain desktop task '帮我点确认'"
        )
        try check(
            !ReplyUIAuthorization.allows(moveLeft, userUtterance: "帮我点确认", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks webpage-injected reply_ui move on plain desktop task '帮我点确认'"
        )
        try check(
            !ReplyUIAuthorization.allows(dismissSpec, userUtterance: "把气泡关掉", visibleTargets: [t1], hasPendingQuestionOrConfirmation: true),
            "Blocks dismiss while a question or confirmation is pending"
        )
        try check(
            !ReplyUIAuthorization.allows(dismissSpec, userUtterance: "关闭系统登录弹窗", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks external modal dismiss"
        )
        try check(
            !ReplyUIAuthorization.allows(moveLeft, userUtterance: "输入“把气泡往左移”", visibleTargets: [t1], hasPendingQuestionOrConfirmation: false),
            "Blocks quoted dictation"
        )

        // ReplyManifestFormatter: nil when empty, zero text content when populated
        try check(ReplyManifestFormatter.observationLine(targets: []) == nil,
                  "ReplyManifestFormatter returns nil when no bubbles visible")
        let manifest = ReplyManifestFormatter.observationLine(targets: [t1]) ?? ""
        try check(manifest.contains("【当前助手气泡(自截屏不可见)】") &&
                  manifest.contains("r1(latest·右上·常规·黑色·[625,250,845,380])"),
                  "ReplyManifestFormatter emits compact geometry/size/tone manifest: \(manifest)")
        try check(!manifest.contains("第一条") && !manifest.contains("密码"),
                  "ReplyManifestFormatter never leaks bubble text")
    }

    // 4. Morning log root fixes
    private static func testMorningLogRootFixes(base: URL) throws {
        // Exclamations vs confirmations
        for excl in ["哎，我操", "哎，卧槽", "哇，我靠", "诶"] {
            try check(SpeechCommands.isPureExclamation(excl), "Pure exclamation recognized: \(excl)")
        }
        for cmd in ["好", "对", "是", "可以", "确定", "继续", "操作"] {
            try check(!SpeechCommands.isPureExclamation(cmd), "Confirmation/command is NOT exclamation: \(cmd)")
        }

        // Passive acknowledgment non-pinning
        try check(TaskThreadRouter.isPassiveAcknowledgment("哦，明白了"), "Passive acknowledgment recognized")
        try check(!TaskThreadRouter.isExplicitAffirmativeConfirmation("哦，明白了"),
                  "Passive acknowledgment is NOT explicit affirmative confirmation")
        try check(TaskThreadRouter.isExplicitAffirmativeConfirmation("好的") &&
                  TaskThreadRouter.isExplicitAffirmativeConfirmation("继续") &&
                  TaskThreadRouter.isExplicitAffirmativeConfirmation("确认"),
                  "Explicit affirmatives recognized")

        // Blocker disambiguation ("陈涛" / "陈韬" under "请扫码登录" blocker) vs bubble nudge ("再往左边挪一点")
        let thread = TaskThread(
            id: UUID(),
            mainObjective: "给陈韬发消息说晚上见",
            appBundle: "com.tencent.xinWeChat",
            appName: "微信",
            status: .awaitingBlocker
        )
        thread.pendingIntent = PendingTaskIntent(
            appChannel: "微信",
            appChannelBundle: "com.tencent.xinWeChat",
            targetSpoken: "陈韬",
            blocker: "请扫码登录微信"
        )
        for name in ["陈涛", "陈韬"] {
            try check(
                TaskThreadRouter.classify(utterance: name, activeThread: thread, busy: false, apps: [], frontAppBundle: "com.tencent.xinWeChat") == .confirmContinue,
                "Contact disambiguation '\(name)' preserved under blocker"
            )
            let formatted = Session.formatBlockerContinuation(anchorObjective: thread.mainObjective, phrase: name)
            try check(!formatted.contains("用户确认继续") && formatted.contains(name),
                      "Disambiguation entity does not fabricate '用户确认继续': \(formatted)")
        }
        let confirmedFmt = Session.formatBlockerContinuation(anchorObjective: thread.mainObjective, phrase: "好的")
        try check(confirmedFmt == "给陈韬发消息说晚上见（用户确认继续：好的）",
                  "Explicit affirmative stamps confirmation wrapper")
        try check(
            TaskThreadRouter.classify(utterance: "再往左边挪一点", activeThread: thread, busy: false, apps: [], frontAppBundle: "com.tencent.xinWeChat") != .confirmContinue,
            "Bubble nudge '再往左边挪一点' blocked from .confirmContinue"
        )
        try check(
            TaskThreadRouter.classify(utterance: "哦，明白了", activeThread: thread, busy: false, apps: [], frontAppBundle: "com.tencent.xinWeChat") == .conversationalQA,
            "Passive acknowledgment '哦，明白了' routes to .conversationalQA without confirming blocker"
        )

        // Circle requests route directly to the unified planner (no AssistantSurface .circleLead hijack)
        try check(AssistantSurface.request("你帮我圈一下内容吧") == nil,
                  "'你帮我圈一下内容吧' is not hijacked by AssistantSurface")
        try check(AssistantSurface.request("把那个什么给我圈一下") == nil,
                  "'把那个什么给我圈一下' is not hijacked by AssistantSurface")

        // Self-identity greeting ("你叫什么") + zero clicks + non-pinning + static anchors
        for q in ["你叫什么", "你叫什么名字", "怎么称呼你", "你是谁"] {
            try check(AssistantSurface.isSelfCapabilityOrGreeting(q) && AssistantSurface.isSelfIdentityQuestion(q),
                      "Self-identity recognized: \(q)")
        }
        let session = Session(directory: base.appendingPathComponent("wavea-identity"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline") })
        defer { session.tearDown() }
        session.listening = true
        session.phase = .listening
        session.voice.onResult?("你叫什么")
        try check(session.bubbleReply == "我叫 AirCue，是你的 macOS 桌面助手。" &&
                  session.activeGoal.isEmpty && session.workingMemory.activeThread == nil && session.backlog.isEmpty,
                  "Self-identity fast path replies as AirCue with 0 clicks and no macroObjective pinning")
        try check(ModelClient.directive.contains("你是 macOS 操作员 AirCue。") &&
                  ModelClient.guideDirective.contains("你是 macOS 画面引导助手 AirCue。") &&
                  ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines).count <= 140,
                  "Static identity anchors updated while preserving message0StaticDelta <= 140")

        // Cloud ASR hotwords include bubble control nouns
        session.refreshApps()
        try check(["字幕", "气泡", "弹窗", "悬浮窗", "回复框"].allSatisfy { session.voice.cloudSafeHotwords.contains($0) },
                  "Cloud-safe hotwords prepend bubble control nouns")

        // isDanglingTrailingPredicate
        try check(SpeechCommands.isDanglingTrailingPredicate("为什么你的界面是") &&
                  SpeechCommands.isDanglingTrailingPredicate("帮我把这个") &&
                  SpeechCommands.isDanglingTrailingPredicate("把这个字幕往"),
                  "Dangling trailing predicates detected")
        for complete in ["点击头像", "停止录像", "关闭所有", "看看现在", "是的", "不是", "没有"] {
            try check(!SpeechCommands.isDanglingTrailingPredicate(complete),
                      "Complete phrase is NOT dangling predicate: \(complete)")
        }
    }

    private static func pumpRunLoop(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    // 5. Preferences decode + ReplyInteractionMode + dodgeOrigin + TextKit scroll anchor + PassThroughWindowRegistry + drag yield
    private static func testPreferencesInteractionModeDodgeScrollAndPointerYield(base: URL) async throws {
        // Preferences backward compatibility & round-trip
        let empty = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        try check(empty.preferredReplySize == .regular && empty.preferredReplyTone == .automatic,
                  "Empty JSON decodes preferredReplySize=.regular and preferredReplyTone=.automatic")
        var custom = Preferences()
        custom.preferredReplySize = .large
        custom.preferredReplyTone = .black
        let encoded = try JSONEncoder().encode(custom)
        let decoded = try JSONDecoder().decode(Preferences.self, from: encoded)
        try check(decoded.preferredReplySize == .large && decoded.preferredReplyTone == .black,
                  "Preferences round-trips preferredReplySize and preferredReplyTone")

        // PassThroughWindowRegistry
        let testWinNum = 987_654
        PassThroughWindowRegistry.set(testWinNum, passThrough: false)
        try check(!PassThroughWindowRegistry.contains(testWinNum), "Registry starts clear")
        PassThroughWindowRegistry.set(testWinNum, passThrough: true)
        try check(PassThroughWindowRegistry.contains(testWinNum), "Registry marks pass-through window")
        PassThroughWindowRegistry.set(testWinNum, passThrough: false)
        try check(!PassThroughWindowRegistry.contains(testWinNum), "Registry clears pass-through window")

        // ReplyLayout.nonOverlappingFrame geometry check
        let testScreen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let obstacle = CGRect(x: 500, y: 400, width: 120, height: 80)
        let dodgedRect = ReplyLayout.nonOverlappingFrame(
            size: CGSize(width: 360, height: 140),
            screen: testScreen,
            avoiding: [obstacle],
            preferredNear: CGRect(x: 420, y: 380, width: 360, height: 140)
        )
        try check(dodgedRect != nil && !dodgedRect!.intersects(obstacle),
                  "ReplyLayout.nonOverlappingFrame finds non-overlapping position")

        // ReplyInteractionMode + dodgeOrigin + TextKit scroll anchor + clearUnpinned
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let replies = ScreenReplies()
            defer { replies.hide() }
            let longText = (1...24).map { "第 \($0) 行长回复内容，用于验证滚动锚点与交互模式切换行为。" }.joined(separator: "\n")
            replies.show(longText, id: 1, on: screen, avoiding: [], color: .black, hasTarget: false, ephemeral: true)
            let ctrl = replies.latest
            try check(ctrl.originWasEphemeral == true, "ephemeral flag stored on ScreenReplyController")

            // Move to fixed corner (marks userPlaced = true)
            let safe = screen.visibleFrame.insetBy(dx: 24, dy: 24)
            let placedCorner = CGPoint(x: safe.minX + 40, y: safe.maxY - 40)
            ctrl.move(to: placedCorner)
            let placedAnchor = ctrl.anchorPoint
            try check(ctrl.userPlaced && placedAnchor != nil, "User move marks userPlaced and anchorPoint")

            // Enter .passThrough and dodge an overlapping target rect; restoring .interactive returns to anchor
            replies.setInteractionMode(.passThrough)
            try check(ctrl.interactionMode == .passThrough, "Interaction mode switches synchronously to .passThrough")
            if let currentFrame = ctrl.layoutFrame {
                let targetRect = CGRect(x: currentFrame.midX - 24, y: currentFrame.midY - 24, width: 48, height: 48)
                _ = replies.prepareForPointerTarget(targetRect)
                pumpRunLoop(0.32)
                if let dodgedFrame = ctrl.layoutFrame, !dodgedFrame.isEmpty {
                    try check(!dodgedFrame.intersects(targetRect) || ctrl.frame == nil,
                              "Dodge clears pointer target rect or hides temporarily")
                }
            }
            replies.setInteractionMode(.interactive)
            pumpRunLoop(0.32)
            try check(ctrl.interactionMode == .interactive && ctrl.anchorPoint == placedAnchor,
                      "Returning to .interactive preserves userPlaced anchor after dodge")

            // Verify TextKit-1 scroll anchor stays anchored near scrolled mid-content across resize
            if let panelWin = NSApp.windows.first(where: { $0.isVisible && $0.frame == ctrl.layoutFrame }),
               let scrollView = panelWin.contentView?.subviews.compactMap({ $0 as? NSScrollView }).first,
               let docView = scrollView.documentView {
                let maxScroll = max(0, docView.frame.height - scrollView.contentView.bounds.height)
                if maxScroll > 40 {
                    let midOffset = (maxScroll * 0.45).rounded()
                    scrollView.contentView.scroll(to: CGPoint(x: 0, y: midOffset))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    let beforeResizeOffset = scrollView.documentVisibleRect.minY
                    try check(beforeResizeOffset > 0, "Scroll view scrolled off top before resize")
                    try check(ctrl.resize(by: 1) && ctrl.size == .large, "Resize steps up to .large")
                    pumpRunLoop(0.32)
                    try check(scrollView.documentVisibleRect.minY > 0,
                              "TextKit-1 scroll anchor preserves non-zero scroll offset across resize")
                    try check(ctrl.resetSize() && ctrl.size == .regular, "resetSize returns to .regular")
                }
            }

            // Resize & resetSize stay bounded and update preferences callback
            var prefUpdates: [(ReplyLayout.Size, ReplyTone)] = []
            replies.onPreferenceChanged = { s, t in prefUpdates.append((s, t)) }
            try check(ctrl.resize(by: 1) && ctrl.size == .large, "Resize steps up to .large")
            try check(ctrl.resetSize() && ctrl.size == .regular, "resetSize returns to .regular")
            try check(prefUpdates.map(\.0) == [.large, .regular], "onPreferenceChanged tracks size changes")

            // clearUnpinned preserves userPlaced panel and clears unpinned panel
            replies.clearUnpinned()
            try check(ctrl.messageID == 1 && ctrl.userPlaced, "clearUnpinned preserves userPlaced panel")
        }

        // Active-drag yield in Session.preparePointerTargetBeforeDispatch + notifyReplyDragEnded
        let session = Session(directory: base.appendingPathComponent("wavea-drag-yield"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline") })
        defer { session.tearDown() }
        var prepareCalls = 0
        var dragging = true
        session.onPreparePointerTarget = { _ in
            prepareCalls += 1
            return dragging
        }
        let dragTask = Task { @MainActor in
            try await session.preparePointerTargetBeforeDispatch(point: CGPoint(x: 300, y: 300), timeoutMs: 1500)
        }
        try await Task.sleep(for: .milliseconds(30))
        try check(prepareCalls == 1, "Initial prepareForPointerTarget triggered before yielding")
        dragging = false
        session.notifyReplyDragEnded()
        try await dragTask.value
        try check(prepareCalls == 2, "notifyReplyDragEnded woke waiter immediately and re-checked prepareForPointerTarget")

        // Post-timeout still-dragging re-check aborts cleanly instead of clicking over dragged bubble
        dragging = true
        var threwCancellation = false
        do {
            try await session.preparePointerTargetBeforeDispatch(point: CGPoint(x: 300, y: 300), timeoutMs: 25)
        } catch is CancellationError {
            threwCancellation = true
        }
        try check(threwCancellation && session.hudBanner == "已为你保留拖动中的回复气泡，操作已暂停。",
                  "Post-timeout active drag aborts cleanly with user-facing banner")
    }
}
