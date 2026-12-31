import AppKit
import Foundation

/// Wave 20 (CP5.3 Activation Recovery, Blocker Continuity, KV/Evidence Redaction & Cancel Error Correlation)
/// 100% deterministic, zero-network offline verification suite covering all 4 CP5.3 pillars:
/// 1. `Desktop.swift` `explicitlyRequested`, `ActivationWindowMissingError`, `Session.handleActivationWindowMissing` & `clearPending` rollback
/// 2. `WorkingMemory.swift` `isEnvironmentBlockerResolution` / `isConfirmOrBlockerReply`, `LiveTaskState.begin` & `Session` `.awaitingUser` target/goal/auth preservation
/// 3. `Domain.swift` + `Connection.swift` `done.evidence` redaction & `Session.scrubKVReply` 0ms byte-identical fast path
/// 4. `LiveToolReceipts.swift` cancel `event_id` correlation, `sanitizeErrorCode` & `isResponseCancelNoop`
@MainActor
enum LiveWave20CP53ActivationTests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave20CP53ActivationTests failed: \(message)") }
    }

    static func run() async throws {
        try test1ExplicitAppAndActivationWindowMissing()
        try test2EnvironmentBlockerResolutionAwaitingUserAndGoalPreservation()
        try test3DoneEvidenceRedactionAndScrubKVReplyByteIdentity()
        try test4LiveToolReceiptsCancelCorrelationAndErrorCodeSanitization()

        print("PASS LiveWave20CP53ActivationTests (4 CP5.3 Activation, Blocker, Redaction & Cancel Pillars)")
    }

    // MARK: - Synthetic App Catalog

    private static func makeCatalogApps() -> (feishu: AppTarget, chrome: AppTarget, notes: AppTarget, wechat: AppTarget, all: [AppTarget]) {
        let feishu = AppTarget(
            id: "com.electron.lark",
            name: "飞书",
            path: URL(fileURLWithPath: "/Applications/Lark.app"),
            localNames: ["Lark", "Feishu", "飞书"]
        )
        let chrome = AppTarget(
            id: "com.google.Chrome",
            name: "Google Chrome",
            path: URL(fileURLWithPath: "/Applications/Google Chrome.app"),
            defaultBrowser: true,
            localNames: ["Chrome", "谷歌浏览器"],
            handlesWeb: true
        )
        let notes = AppTarget(
            id: "com.apple.Notes",
            name: "备忘录",
            path: URL(fileURLWithPath: "/System/Applications/Notes.app"),
            localNames: ["Notes", "备忘录"]
        )
        let wechat = AppTarget(
            id: "com.tencent.xinWeChat",
            name: "微信",
            path: URL(fileURLWithPath: "/Applications/WeChat.app"),
            localNames: ["WeChat", "微信"]
        )
        return (feishu, chrome, notes, wechat, [feishu, chrome, notes, wechat])
    }

    // MARK: - Test 1: Desktop explicitlyRequested + ActivationWindowMissingError + Session Catch/Rollback

    private static func test1ExplicitAppAndActivationWindowMissing() throws {
        let catalog = makeCatalogApps()

        let matched = AppTarget.explicitlyRequested("帮我在飞书打个审批。", apps: catalog.all)
        try check(matched?.id == catalog.feishu.id,
                  "explicitlyRequested must resolve '帮我在飞书打个审批。' to Feishu (got \(matched?.id ?? "nil"))")

        let rejectedBroken = AppTarget.explicitlyRequested("用飞书打不开", apps: catalog.all)
        try check(rejectedBroken == nil,
                  "explicitlyRequested must reject '用飞书打不开' (got \(rejectedBroken?.id ?? "nil"))")

        let rejectedPrinter = AppTarget.explicitlyRequested("打开飞书打印机", apps: catalog.all)
        try check(rejectedPrinter == nil,
                  "explicitlyRequested must reject '打开飞书打印机' (got \(rejectedPrinter?.id ?? "nil"))")

        let bgErr = ActivationWindowMissingError(target: catalog.feishu, isRunningInBackground: true)
        let notRunningErr = ActivationWindowMissingError(target: catalog.feishu, isRunningInBackground: false)
        let bgDesc = bgErr.localizedDescription
        let notRunningDesc = notRunningErr.localizedDescription
        try check(bgDesc != notRunningDesc,
                  "ActivationWindowMissingError descriptions must distinguish background-running vs not-running")
        try check(bgDesc.contains(catalog.feishu.name) && bgDesc.contains("后台") && bgDesc.contains("打开了"),
                  "background-running ActivationWindowMissingError must guide user to reveal window: '\(bgDesc)'")
        try check(notRunningDesc.contains(catalog.feishu.name) && !notRunningDesc.contains("后台") && notRunningDesc.contains("窗口"),
                  "not-running ActivationWindowMissingError must prompt user to open a visible window: '\(notRunningDesc)'")

        // Verify Session central ActivationWindowMissingError handling with 0 in-app effects -> .question / .awaitingUser / .awaitingBlocker
        let zeroEffectSession = Session(ephemeral: true)
        zeroEffectSession.apps = catalog.all
        zeroEffectSession.activeGoal = "帮我在飞书打个审批。"
        zeroEffectSession.currentTarget = catalog.chrome
        zeroEffectSession.currentApp = catalog.chrome.name
        zeroEffectSession.lastRoutedContinuationMode = .newTopicPivot
        let liveReq = LiveRequest(
            epoch: 10,
            utterance: "帮我在飞书打个审批。",
            decision: LiveDecision(kind: .delegate, text: "帮我在飞书打个审批。"),
            callID: nil,
            anchor: Timeline.Anchor()
        )
        zeroEffectSession.liveJob = liveReq
        zeroEffectSession.liveState.begin(liveReq, target: catalog.chrome)

        // Simulate Step-N `.activate` pending entry rolled back via clearPending before central catch
        let activateAction = Action(kind: .activate, app: catalog.feishu.name)
        zeroEffectSession.liveState.pending(activateAction, owner: liveReq.id, step: 1)
        try check(zeroEffectSession.liveState.current?.receipts.last?.contains("[UNSETTLED]") == true,
                  "pending(.activate) must arm an [UNSETTLED] receipt before activation")
        zeroEffectSession.liveState.clearPending(owner: liveReq.id, step: 1)
        try check(zeroEffectSession.liveState.current?.receipts.isEmpty == true
                  && zeroEffectSession.liveState.current?.effectCount == 0
                  && zeroEffectSession.liveState.current?.inAppEffectCount == 0,
                  "clearPending on ActivationWindowMissingError must roll back [UNSETTLED] receipt cleanly")

        zeroEffectSession.handleActivationWindowMissing(bgErr, inAppEffectsOverride: 0)
        try check(zeroEffectSession.phase == .finished(.question)
                  && zeroEffectSession.result == bgErr.localizedDescription.redacted,
                  "0-effect ActivationWindowMissingError must finish into .question with redacted error message")
        try check(zeroEffectSession.currentTarget?.id == catalog.feishu.id && zeroEffectSession.currentApp == catalog.feishu.name,
                  "0-effect ActivationWindowMissingError must bind currentTarget/currentApp to missing app")
        try check(zeroEffectSession.liveState.current?.phase == .awaitingUser
                  && zeroEffectSession.liveState.current?.targetBundle == catalog.feishu.id,
                  "0-effect ActivationWindowMissingError must finish into liveState .awaitingUser with targetBundle")

        // Deterministic WorkingMemory transition for 0-effect .question (independent of host AX trust in CLI runner)
        let wmQuestion = ConversationWorkingMemory()
        wmQuestion.startNewSession(id: UUID())
        wmQuestion.recordTurn(
            goal: zeroEffectSession.activeGoal,
            appName: zeroEffectSession.currentApp,
            appBundle: zeroEffectSession.currentTarget?.id ?? "",
            delivered: [],
            state: .question,
            outcome: zeroEffectSession.result,
            inAppEffects: 0,
            rawUtterance: zeroEffectSession.activeGoal,
            isEphemeral: false
        )
        try check(wmQuestion.activeThread?.status == .awaitingBlocker
                  && wmQuestion.activeThread?.appBundle == catalog.feishu.id
                  && wmQuestion.activeThread?.pendingIntent?.blocker != nil,
                  "0-effect ActivationWindowMissingError .question turn must enter .awaitingBlocker with appBundle and pendingIntent.blocker")

        // Verify mid-mutation (>0 in-app effects) NEVER auto-converts to .question -> stays .failed
        let mutatedSession = Session(ephemeral: true)
        mutatedSession.apps = catalog.all
        mutatedSession.activeGoal = "先在浏览器复制链接再切到飞书发出去"
        mutatedSession.currentTarget = catalog.chrome
        mutatedSession.currentApp = catalog.chrome.name
        let mutatedReq = LiveRequest(
            epoch: 11,
            utterance: "先在浏览器复制链接再切到飞书发出去",
            decision: LiveDecision(kind: .delegate, text: "先在浏览器复制链接再切到飞书发出去"),
            callID: nil,
            anchor: Timeline.Anchor()
        )
        mutatedSession.liveJob = mutatedReq
        mutatedSession.liveState.begin(mutatedReq, target: catalog.chrome)
        mutatedSession.handleActivationWindowMissing(bgErr, inAppEffectsOverride: 1)
        try check(mutatedSession.phase == .finished(.failed)
                  && mutatedSession.liveState.current?.phase == .blocked,
                  "mid-mutation (>0 inAppEffects) ActivationWindowMissingError must finish as .failed (.blocked), never .awaitingUser")

        let wmFailed = ConversationWorkingMemory()
        wmFailed.startNewSession(id: UUID())
        wmFailed.recordTurn(
            goal: mutatedSession.activeGoal,
            appName: mutatedSession.currentApp,
            appBundle: mutatedSession.currentTarget?.id ?? "",
            delivered: ["已复制链接"],
            state: .failed,
            outcome: mutatedSession.result,
            inAppEffects: 1,
            rawUtterance: mutatedSession.activeGoal,
            isEphemeral: false
        )
        try check(wmFailed.activeThread?.status == .paused
                  && wmFailed.activeThread?.pendingIntent == nil,
                  "mid-mutation ActivationWindowMissingError .failed turn must stay .paused with nil pendingIntent")
    }

    // MARK: - Test 2: WorkingMemory Blocker Resolution + LiveTaskState & Session .awaitingUser Preservation

    private static func test2EnvironmentBlockerResolutionAwaitingUserAndGoalPreservation() throws {
        let catalog = makeCatalogApps()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let wm = ConversationWorkingMemory()
        wm.startNewSession(id: UUID())
        _ = wm.routeUtterance(
            "帮我在飞书打个审批。",
            busy: false,
            apps: catalog.all,
            frontAppBundle: catalog.chrome.id,
            frontAppName: catalog.chrome.name,
            now: t0
        )
        let blockerMsg = ActivationWindowMissingError(target: catalog.feishu, isRunningInBackground: true).localizedDescription
        wm.recordTurn(
            goal: "帮我在飞书打个审批。",
            appName: catalog.feishu.name,
            appBundle: catalog.feishu.id,
            delivered: [],
            state: .question,
            outcome: blockerMsg,
            inAppEffects: 0,
            rawUtterance: "帮我在飞书打个审批。",
            now: t0.addingTimeInterval(2)
        )
        try check(wm.activeThread?.status == .awaitingBlocker
                  && wm.activeThread?.appBundle == catalog.feishu.id
                  && wm.activeThread?.pendingIntent?.blocker != nil,
                  "setup: activeThread must be .awaitingBlocker locked on Feishu with non-nil blocker")

        // Positive cross-app (Chrome foreground) environment blocker resolutions within 120s TTL
        let positiveReplies = [
            "打开了，在后台你自己看一下。",
            "已经在后台了。",
            "我打开了",
            "切过去了"
        ]
        for phrase in positiveReplies {
            try check(TaskThreadRouter.isEnvironmentBlockerResolution(phrase, apps: catalog.all),
                      "isEnvironmentBlockerResolution must accept '\(phrase)'")
            let mode = TaskThreadRouter.classify(
                utterance: phrase,
                activeThread: wm.activeThread,
                busy: false,
                apps: catalog.all,
                frontAppBundle: catalog.chrome.id,
                currentMemoryEpoch: wm.memoryEpoch,
                now: t0.addingTimeInterval(15)
            )
            try check(mode == .confirmContinue,
                      "cross-app .awaitingBlocker must classify '\(phrase)' as .confirmContinue (got \(mode))")
        }

        // Negative replies must NEVER match .confirmContinue on cross-app .awaitingBlocker
        let negativeReplies = [
            "打开备忘录",
            "我打开了微信",
            "我开了热点",
            "打开了你说的微信",
            "没打开",
            "打开了没？",
            "帮我看一下明天天气",
            "算了，帮我查一下天气",
            "好的",
            "ok",
            "卧槽，真快"
        ]
        for phrase in negativeReplies {
            try check(!TaskThreadRouter.isEnvironmentBlockerResolution(phrase, apps: catalog.all),
                      "isEnvironmentBlockerResolution must reject '\(phrase)'")
            let mode = TaskThreadRouter.classify(
                utterance: phrase,
                activeThread: wm.activeThread,
                busy: false,
                apps: catalog.all,
                frontAppBundle: catalog.chrome.id,
                currentMemoryEpoch: wm.memoryEpoch,
                now: t0.addingTimeInterval(15)
            )
            try check(mode != .confirmContinue,
                      "negative phrase '\(phrase)' must NOT classify as .confirmContinue on cross-app .awaitingBlocker (got \(mode))")
        }

        // Stale >120s blocker must NOT match .confirmContinue
        let staleMode = TaskThreadRouter.classify(
            utterance: "打开了，在后台你自己看一下。",
            activeThread: wm.activeThread,
            busy: false,
            apps: catalog.all,
            frontAppBundle: catalog.chrome.id,
            currentMemoryEpoch: wm.memoryEpoch,
            now: t0.addingTimeInterval(130)
        )
        try check(staleMode != .confirmContinue,
                  "stale >120s blocker must NOT classify as .confirmContinue (got \(staleMode))")

        // LiveTaskState.begin multi-turn .awaitingUser preservation + continuing(attachAwaitingUser: false) gate
        var liveState = LiveTaskState()
        let req1 = LiveRequest(
            epoch: 1,
            utterance: "帮我在飞书打个审批。",
            decision: LiveDecision(kind: .delegate, text: "帮我在飞书打个审批。"),
            callID: nil,
            anchor: Timeline.Anchor()
        )
        liveState.begin(req1, target: catalog.feishu, now: t0)
        liveState.finish(owner: req1.id, state: .question, result: blockerMsg, steps: 0, now: t0.addingTimeInterval(2))
        try check(liveState.current?.phase == .awaitingUser, "Turn 1 must end in .awaitingUser")

        let reply2Raw = LiveRequest(
            epoch: 2,
            utterance: "打开了，在后台你自己看一下。",
            decision: LiveDecision(kind: .delegate, text: "打开了，在后台你自己看一下。", relation: nil),
            callID: nil,
            anchor: Timeline.Anchor()
        )
        let detached2 = liveState.continuing(reply2Raw, now: t0.addingTimeInterval(10), attachAwaitingUser: false)
        try check(detached2.resumeFrom == nil,
                  "continuing(..., attachAwaitingUser: false) must remain strictly .followUp-only")

        let attached2 = liveState.continuing(reply2Raw, now: t0.addingTimeInterval(10), attachAwaitingUser: true)
        try check(attached2.resumeFrom?.id == req1.id && attached2.resumeFrom?.phase == .awaitingUser,
                  "continuing(..., attachAwaitingUser: true) must attach .awaitingUser checkpoint")

        liveState.begin(attached2, target: catalog.feishu, now: t0.addingTimeInterval(10))
        try check(liveState.current?.goal == "帮我在飞书打个审批。",
                  "Turn 2 LiveTaskState.begin must preserve prior.goal (got '\(liveState.current?.goal ?? "")')")
        try check(liveState.current?.original == "帮我在飞书打个审批。 ➝ 打开了，在后台你自己看一下。",
                  "Turn 2 LiveTaskState.begin must chain original utterances (got '\(liveState.current?.original ?? "")')")

        // Multi-turn retry: Turn 2 hits blocker again -> Turn 3 still preserves original goal & chained originals
        liveState.finish(owner: attached2.id, state: .question, result: blockerMsg, steps: 0, now: t0.addingTimeInterval(12))
        let reply3Raw = LiveRequest(
            epoch: 3,
            utterance: "我打开了",
            decision: LiveDecision(kind: .delegate, text: "我打开了", relation: nil),
            callID: nil,
            anchor: Timeline.Anchor()
        )
        let attached3 = liveState.continuing(reply3Raw, now: t0.addingTimeInterval(20), attachAwaitingUser: true)
        liveState.begin(attached3, target: catalog.feishu, now: t0.addingTimeInterval(20))
        try check(liveState.current?.goal == "帮我在飞书打个审批。",
                  "Turn 3 multi-turn retry must STILL preserve prior.goal (got '\(liveState.current?.goal ?? "")')")
        try check(liveState.current?.original.contains("帮我在飞书打个审批。") == true
                  && liveState.current?.original.contains("打开了，在后台你自己看一下。") == true
                  && liveState.current?.original.contains("我打开了") == true,
                  "Turn 3 must keep original chained across multi-turn retries")

        // Session-level .awaitingUser fast-direct target, Step-0 explicitLiveApp, goal & authorization preservation
        let session = Session(ephemeral: true)
        session.apps = catalog.all
        session.workingMemory.startNewSession(id: UUID())
        _ = session.workingMemory.routeUtterance(
            "帮我在飞书打个审批。",
            busy: false,
            apps: catalog.all,
            frontAppBundle: catalog.chrome.id,
            frontAppName: catalog.chrome.name
        )
        session.workingMemory.recordTurn(
            goal: "帮我在飞书打个审批。",
            appName: catalog.feishu.name,
            appBundle: catalog.feishu.id,
            delivered: [],
            state: .question,
            outcome: blockerMsg,
            inAppEffects: 0,
            rawUtterance: "帮我在飞书打个审批。"
        )
        session.liveJob = attached2
        session.lastRoutedContinuationMode = .confirmContinue

        let resolved = session.resolveStartTarget(
            goal: "打开了，在后台你自己看一下。",
            rawRouteInput: "打开了，在后台你自己看一下。",
            osFront: catalog.chrome,
            usesLive: true,
            airCueFrontmost: false
        )
        try check(resolved.previewRoute == .confirmContinue && resolved.chosen?.id == catalog.feishu.id,
                  "resolveStartTarget on .awaitingUser fast-direct must select Feishu instead of front Chrome (got \(resolved.chosen?.id ?? "nil"), route=\(resolved.previewRoute))")

        try check(session.canResumeExplicitLiveApp(isConversationalQA: false),
                  "Step-0 explicitLiveApp must resume .awaitingUser target when not pivoting")
        session.lastRoutedContinuationMode = .newTopicPivot
        try check(!session.canResumeExplicitLiveApp(isConversationalQA: false),
                  "Step-0 explicitLiveApp must NOT resume .awaitingUser target on .newTopicPivot")
        session.lastRoutedContinuationMode = .confirmContinue
        try check(!session.canResumeExplicitLiveApp(isConversationalQA: true),
                  "Step-0 explicitLiveApp must NOT resume .awaitingUser target on conversationalQA")

        // effectivePlanningGoal: environment resolution & pure affirmative preserve priorGoal; short answers compose
        try check(session.effectivePlanningGoal(for: "打开了，在后台你自己看一下。") == "帮我在飞书打个审批。",
                  "effectivePlanningGoal must preserve priorGoal cleanly on blocker resolution")
        for confirmWord in ["好的", "是的", "继续", "确认", "可以", "行", "好"] {
            let confirmReq = LiveRequest(
                epoch: 4,
                utterance: confirmWord,
                decision: LiveDecision(kind: .delegate, text: confirmWord, relation: nil),
                callID: nil,
                anchor: Timeline.Anchor(),
                resumeFrom: attached2.resumeFrom
            )
            session.liveJob = confirmReq
            try check(session.effectivePlanningGoal(for: confirmWord) == "帮我在飞书打个审批。",
                      "effectivePlanningGoal must preserve priorGoal on pure affirmative '\(confirmWord)'")
        }
        for answer in ["事假", "陈韬", "大一点"] {
            let ansReq = LiveRequest(
                epoch: 5,
                utterance: answer,
                decision: LiveDecision(kind: .delegate, text: answer, relation: nil),
                callID: nil,
                anchor: Timeline.Anchor(),
                resumeFrom: attached2.resumeFrom
            )
            session.liveJob = ansReq
            let composed = session.effectivePlanningGoal(for: answer)
            try check(composed == "帮我在飞书打个审批。（用户补充：\(answer)）",
                      "effectivePlanningGoal must compose parent goal + short answer '\(answer)' (got '\(composed)')")
        }

        // effectiveAuthorizationSource preserves prior.original on fast-direct .awaitingUser turns, but not under .conversationalQA
        session.liveJob = attached2
        session.lastRoutedContinuationMode = .confirmContinue
        let authSource = session.effectiveAuthorizationSource(for: "打开了，在后台你自己看一下。")
        try check(authSource == "帮我在飞书打个审批。 ➝ 打开了，在后台你自己看一下。",
                  "effectiveAuthorizationSource must chain prior.original on fast-direct .awaitingUser turns (got '\(authSource)')")
        session.liveJob = LiveRequest(
            epoch: 6,
            utterance: "现在几点了",
            decision: LiveDecision(kind: .delegate, text: "现在几点了", relation: nil),
            callID: nil,
            anchor: Timeline.Anchor(),
            resumeFrom: attached2.resumeFrom
        )
        session.lastRoutedContinuationMode = .conversationalQA
        let qaAuthSource = session.effectiveAuthorizationSource(for: "现在几点了")
        try check(qaAuthSource == "现在几点了" && !qaAuthSource.contains("飞书"),
                  "effectiveAuthorizationSource must NOT leak prior.original under .conversationalQA (got '\(qaAuthSource)')")
        session.liveJob = LiveRequest(
            epoch: 7,
            utterance: "打开备忘录新建笔记",
            decision: LiveDecision(kind: .delegate, text: "打开备忘录新建笔记", relation: nil),
            callID: nil,
            anchor: Timeline.Anchor(),
            resumeFrom: attached2.resumeFrom
        )
        session.lastRoutedContinuationMode = .newTopicPivot
        let pivotAuthSource = session.effectiveAuthorizationSource(for: "打开备忘录新建笔记")
        try check(pivotAuthSource == "打开备忘录新建笔记" && !pivotAuthSource.contains("飞书"),
                  "effectiveAuthorizationSource must NOT leak prior.original under .newTopicPivot (got '\(pivotAuthSource)')")
    }

    // MARK: - Test 3: Domain + Connection done.evidence Redaction & Session.scrubKVReply KV Byte-Identity

    private static func test3DoneEvidenceRedactionAndScrubKVReplyByteIdentity() throws {
        // 3a. 0ms byte-identical fast path for clean JSON (no key reordering, zero false positives on dark-mode / max_tokens)
        let cleanJSON = #"{"kind":"click","x":500,"y":300,"say":"点击"}"#
        let scrubbedClean = Session.scrubKVReply(cleanJSON)
        try check(scrubbedClean == cleanJSON,
                  "Session.scrubKVReply must return clean JSON byte-for-byte identical (got '\(scrubbedClean)')")

        let cleanFalsePositiveProbe = #"{"kind":"done","summary":"已切换 dark-mode","max_tokens":1024}"#
        let scrubbedProbe = Session.scrubKVReply(cleanFalsePositiveProbe)
        try check(scrubbedProbe == cleanFalsePositiveProbe,
                  "Session.scrubKVReply must stay byte-identical on clean JSON with 'dark-mode' and 'max_tokens' (got '\(scrubbedProbe)')")

        // 3b. JSON-safe scrubbing for dirty done.evidence JSON (including multi-line PEM, zero-width split & Rule-3 password)
        let dirtyDoneJSON = #"{"kind":"done","summary":"已读取配置","evidence":"检测到密钥 sk-proj-secret1234567890 在文本框中"}"#
        let scrubbedDone = Session.scrubKVReply(dirtyDoneJSON)
        try check(!scrubbedDone.contains("sk-proj-secret1234567890") && scrubbedDone.contains("［已隐藏］"),
                  "Session.scrubKVReply must scrub sk-proj secret from JSON done.evidence")
        let reparsed = try JSONSerialization.jsonObject(with: Data(scrubbedDone.utf8), options: []) as? [String: Any]
        try check(reparsed?["kind"] as? String == "done" && (reparsed?["evidence"] as? String)?.contains("［已隐藏］") == true,
                  "Session.scrubKVReply output must remain 100% valid JSON with zero broken quotes")

        let pemBodyLine1 = "MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQC7"
        let pemBodyLine2 = "VJTUt9Us8cKjMzEfYyjiWA4R4/M2bS1GB4t7x9=="
        let pemBlock = "-----BEGIN PRIVATE KEY-----\n\(pemBodyLine1)\n\(pemBodyLine2)\n-----END PRIVATE KEY-----"
        let pemJSONData = try JSONSerialization.data(withJSONObject: [
            "kind": "done",
            "summary": "密钥内容已检查",
            "evidence": "证书内容：\n\(pemBlock)"
        ], options: [])
        let pemJSON = String(data: pemJSONData, encoding: .utf8)!
        let scrubbedPEMJSON = Session.scrubKVReply(pemJSON)
        try check(!scrubbedPEMJSON.contains(pemBodyLine1)
                  && !scrubbedPEMJSON.contains(pemBodyLine2)
                  && !scrubbedPEMJSON.lowercased().contains("-----begin private key")
                  && !scrubbedPEMJSON.lowercased().contains("-----end private key"),
                  "Session.scrubKVReply must scrub multi-line PEM Base64 body in JSON: '\(scrubbedPEMJSON)'")
        let reparsedPEM = try JSONSerialization.jsonObject(with: Data(scrubbedPEMJSON.utf8), options: []) as? [String: Any]
        try check(reparsedPEM?["kind"] as? String == "done"
                  && (reparsedPEM?["evidence"] as? String)?.contains(pemBodyLine1) == false
                  && (reparsedPEM?["evidence"] as? String)?.contains(pemBodyLine2) == false,
                  "Session.scrubKVReply multi-line PEM JSON output must remain 100% valid JSON")

        let scrubbedPEMProse = Session.scrubKVReply("发现私钥：\n\(pemBlock)\n请勿泄露")
        try check(!scrubbedPEMProse.contains(pemBodyLine1)
                  && !scrubbedPEMProse.contains(pemBodyLine2)
                  && !scrubbedPEMProse.lowercased().contains("-----begin private key")
                  && !scrubbedPEMProse.lowercased().contains("-----end private key"),
                  "Session.scrubKVReply must scrub multi-line PEM Base64 body in plain prose: '\(scrubbedPEMProse)'")

        // Zero-width-split token & Rule-3 password in Session.scrubKVReply (JSON + prose) and ReplyStream.sanitizeOperateArguments
        let zwSplitToken = "sk-\u{200B}proj-secret1234567890"
        let zwRule3JSONData = try JSONSerialization.data(withJSONObject: [
            "kind": "done",
            "summary": "检查结果",
            "evidence": "发现 \(zwSplitToken) 以及 password: MySecret123"
        ], options: [])
        let zwRule3JSON = String(data: zwRule3JSONData, encoding: .utf8)!
        let scrubbedZWRule3JSON = Session.scrubKVReply(zwRule3JSON)
        try check(!scrubbedZWRule3JSON.contains("secret1234567890")
                  && !scrubbedZWRule3JSON.contains("MySecret123"),
                  "Session.scrubKVReply must scrub zero-width-split token and Rule-3 password in JSON: '\(scrubbedZWRule3JSON)'")
        let reparsedZWRule3 = try JSONSerialization.jsonObject(with: Data(scrubbedZWRule3JSON.utf8), options: []) as? [String: Any]
        try check(reparsedZWRule3?["kind"] as? String == "done",
                  "Session.scrubKVReply zero-width + Rule-3 JSON output must remain valid JSON")

        let scrubbedZWRule3Prose = Session.scrubKVReply("日志包含 \(zwSplitToken) 且 password: MySecret123")
        try check(!scrubbedZWRule3Prose.contains("secret1234567890")
                  && !scrubbedZWRule3Prose.contains("MySecret123"),
                  "Session.scrubKVReply must scrub zero-width-split token and Rule-3 password in prose: '\(scrubbedZWRule3Prose)'")

        let standaloneRule3JSON = #"{"kind":"done","summary":"登录页","evidence":"password: MySecret123"}"#
        let scrubbedRule3JSON = Session.scrubKVReply(standaloneRule3JSON)
        try check(!scrubbedRule3JSON.contains("MySecret123"),
                  "Session.scrubKVReply must scrub standalone Rule-3 password in JSON: '\(scrubbedRule3JSON)'")
        let reparsedRule3 = try JSONSerialization.jsonObject(with: Data(scrubbedRule3JSON.utf8), options: []) as? [String: Any]
        try check(reparsedRule3?["kind"] as? String == "done",
                  "Session.scrubKVReply standalone Rule-3 JSON output must remain valid JSON")
        let scrubbedRule3Prose = Session.scrubKVReply("当前输入框显示 password: MySecret123 请确认")
        try check(!scrubbedRule3Prose.contains("MySecret123"),
                  "Session.scrubKVReply must scrub standalone Rule-3 password in prose: '\(scrubbedRule3Prose)'")

        let sanitizedZWRule3 = ReplyStream.sanitizeOperateArguments(zwRule3JSON)
        let parsedZWRule3 = try Core.parse(sanitizedZWRule3)
        let zwRule3Evidence = parsedZWRule3.evidence ?? ""
        try check(parsedZWRule3.kind == .done
                  && !zwRule3Evidence.contains("secret1234567890")
                  && !zwRule3Evidence.contains("MySecret123"),
                  "ReplyStream.sanitizeOperateArguments must scrub zero-width-split token and Rule-3 password in done.evidence: '\(zwRule3Evidence)'")

        // 3c. Plain prose containing sk- / ghp_ / -----BEGIN PRIVATE KEY-----
        let dirtyProse = "页面显示 sk-proj-secret1234567890 以及 ghp_1234567890abcdef123456 和 -----BEGIN PRIVATE KEY----- 结束"
        let scrubbedProse = Session.scrubKVReply(dirtyProse)
        try check(!scrubbedProse.contains("sk-proj-secret1234567890")
                  && !scrubbedProse.contains("ghp_1234567890abcdef123456")
                  && !scrubbedProse.lowercased().contains("-----begin private key"),
                  "Session.scrubKVReply must scrub sk-/ghp_/PEM markers from plain prose: '\(scrubbedProse)'")

        // 3d. Connection.swift ReplyStream.sanitizeOperateArguments scrubs done.evidence secrets, control chars & >600 chars
        let longTail = String(repeating: "正常说明文字", count: 130) // 780 scalars > 600
        let rawDone = #"{"kind":"done","summary":"配置检查完成","evidence":"找到 sk-proj-secret1234567890 与 api_key=abc123456\u0007\n\t"# + longTail + #""}"#
        let sanitizedDone = ReplyStream.sanitizeOperateArguments(rawDone)
        let parsedDone = try Core.parse(sanitizedDone)
        try check(parsedDone.kind == .done, "Core.parse must succeed on sanitized done.evidence")
        let evidence = parsedDone.evidence ?? ""
        try check(!evidence.isEmpty
                  && !evidence.contains("sk-proj-secret1234567890")
                  && !evidence.contains("api_key=abc123456")
                  && !evidence.unicodeScalars.contains(where: { $0.value < 0x20 })
                  && evidence.unicodeScalars.count <= 600,
                  "sanitized done.evidence must leak 0 secrets, strip control chars, and cap at <=600 scalars (len=\(evidence.unicodeScalars.count))")

        // 3e. text and shell action inputs remain untouched by done.evidence scrubber
        let rawTextSecret = #"{"kind":"text","text":"sk-proj-secret1234567890"}"#
        let sanitizedText = ReplyStream.sanitizeOperateArguments(rawTextSecret)
        try check(sanitizedText.contains("sk-proj-secret1234567890"),
                  "sanitizeOperateArguments must leave text action input untouched")
        var textRejected = false
        do { _ = try Core.parse(sanitizedText) } catch { textRejected = true }
        try check(textRejected, "Core.parse must still reject secret inside text action")

        let rawShell = #"{"kind":"shell","command":"echo sk-proj-secret1234567890"}"#
        let sanitizedShell = ReplyStream.sanitizeOperateArguments(rawShell)
        try check(sanitizedShell.contains("sk-proj-secret1234567890"),
                  "sanitizeOperateArguments must leave shell command untouched")
        let parsedShell = try Core.parse(sanitizedShell)
        try check(parsedShell.kind == .shell && parsedShell.command == "echo sk-proj-secret1234567890",
                  "shell command must remain preserved untouched through sanitizeOperateArguments + Core.parse")

        // 3f. Direct Core.parse secret rejection on raw done.evidence remains intact
        var rawDoneRejected = false
        do {
            _ = try Core.parse(#"{"kind":"done","summary":"完成","evidence":"sk-proj-secret1234567890"}"#)
        } catch {
            rawDoneRejected = true
        }
        try check(rawDoneRejected, "direct Core.parse must still reject raw secrets in done.evidence")
    }

    // MARK: - Test 4: LiveToolReceipts Cancel event_id Correlation, sanitizeErrorCode & isResponseCancelNoop

    private static func test4LiveToolReceiptsCancelCorrelationAndErrorCodeSanitization() throws {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        var events = [(stage: String, fields: [String: String])]()
        let receipts = LiveToolReceipts()
        receipts.report = { stage, _, _, fields in
            events.append((stage, fields))
        }

        // 4a. Tracked cancel_<uuid> event_id matched -> live.cancel.noop (returns true, no live.error), one-shot
        let cancelID = "cancel_" + UUID().uuidString
        receipts.noteCancelSent(eventID: cancelID, now: t0)
        events.removeAll()
        let suppressedTracked = receipts.receive([
            "type": "error",
            "error": [
                "event_id": cancelID,
                "message": "provider cancel acknowledgement race",
                "code": "40001"
            ]
        ], turn: 1, now: t0.addingTimeInterval(1))
        try check(suppressedTracked
                  && events.count == 1
                  && events[0].stage == "live.cancel.noop"
                  && events[0].fields["match"] == "cancel_event"
                  && events[0].fields["code"] == "40001",
                  "tracked cancel event_id must suppress as live.cancel.noop with numeric code preserved")

        // Reusing already-consumed cancelID must NOT suppress again
        events.removeAll()
        let replayed = receipts.receive([
            "type": "error",
            "error": [
                "event_id": cancelID,
                "message": "unrelated provider failure",
                "code": "err_429"
            ]
        ], turn: 2, now: t0.addingTimeInterval(1.5))
        try check(!replayed && events.last?.stage == "live.error" && events.last?.fields["code"] == "err_429",
                  "consumed cancel event_id must not suppress a second time; err_429 code must pass sanitizeErrorCode")

        // 4b. Expiry after 5s TTL
        let expiredCancelID = "cancel_" + UUID().uuidString
        receipts.noteCancelSent(eventID: expiredCancelID, now: t0)
        events.removeAll()
        let expiredSuppressed = receipts.receive([
            "type": "error",
            "error": [
                "event_id": expiredCancelID,
                "message": "provider error after ttl"
            ]
        ], turn: 3, now: t0.addingTimeInterval(6))
        try check(!expiredSuppressed && events.last?.stage == "live.error",
                  "tracked cancel event_id must expire after 5s")

        // 4c. Bounded to 8 tracked cancel event IDs (evicting oldest)
        let boundedIDs = (0..<9).map { "cancel_bound_\($0)_" + UUID().uuidString }
        for cid in boundedIDs {
            receipts.noteCancelSent(eventID: cid, now: t0)
        }
        events.removeAll()
        let evictedFirst = receipts.receive([
            "type": "error",
            "error": ["event_id": boundedIDs[0], "message": "evicted oldest cancel"]
        ], turn: 4, now: t0.addingTimeInterval(0.5))
        try check(!evictedFirst && events.last?.stage == "live.error",
                  "9th tracked cancel ID must evict the 1st (bounded to 8)")

        events.removeAll()
        let keptSecond = receipts.receive([
            "type": "error",
            "error": ["event_id": boundedIDs[1], "message": "second cancel still tracked"]
        ], turn: 5, now: t0.addingTimeInterval(0.5))
        try check(keptSecond && events.last?.stage == "live.cancel.noop",
                  "2nd tracked cancel ID must remain within the 8-entry bound")

        events.removeAll()
        let keptLast = receipts.receive([
            "type": "error",
            "error": ["event_id": boundedIDs[8], "message": "newest cancel still tracked"]
        ], turn: 6, now: t0.addingTimeInterval(0.5))
        try check(keptLast && events.last?.stage == "live.cancel.noop",
                  "9th tracked cancel ID must remain tracked")

        // 4d. Billing / subscription / auth / rate_limit errors are NEVER suppressed even with cancel wording or tracked ID
        let nonSuppressibleCases: [(code: String?, message: String)] = [
            (nil, "Your subscription canceled due to billing failure"),
            ("rate_limit_error", "Cancel failed because rate limit exceeded"),
            ("auth_expired", "Authentication failed while trying to cancel response")
        ]
        for (idx, tc) in nonSuppressibleCases.enumerated() {
            let trackedID = "cancel_nonsup_\(idx)_" + UUID().uuidString
            receipts.noteCancelSent(eventID: trackedID, now: t0)
            events.removeAll()
            var errObj: [String: Any] = ["event_id": trackedID, "message": tc.message]
            if let code = tc.code { errObj["code"] = code }
            let suppressed = receipts.receive(["type": "error", "error": errObj], turn: 10 + idx, now: t0.addingTimeInterval(0.5))
            try check(!suppressed && events.last?.stage == "live.error",
                      "non-suppressible error '\(tc.message)' (code=\(tc.code ?? "nil")) must NEVER become live.cancel.noop")
        }

        // 4e. sanitizeErrorCode allows safe numeric/provider codes and rejects secrets, IDs, UUIDs, assignments, digit-free cloud keys & >6 digits
        let rejectedCodes = [
            "sk-1234567890abcdef",
            "call_12345",
            "550E8400-E29B-41D4-A716-446655440000",
            "password=secret",
            "4111111111111111",
            "AIzaSyDaAbCdEfGhIjKlMnOpQrStUvWxYz",
            "AKIAIOSFODNNEXAMPLEA"
        ]
        for (idx, badCode) in rejectedCodes.enumerated() {
            events.removeAll()
            _ = receipts.receive([
                "type": "error",
                "error": ["message": "generic failure", "code": badCode]
            ], turn: 20 + idx, now: t0)
            try check(events.last?.fields["code"] == nil,
                      "sanitizeErrorCode must reject unsafe code '\(badCode)' (got '\(events.last?.fields["code"] ?? "nil")')")
        }

        // 4f. Unrelated "Upstream timeout: no response from model" without "cancel" must NOT be swallowed as live.cancel.noop
        events.removeAll()
        let timeoutSwallowed = receipts.receive([
            "type": "error",
            "error": ["message": "Upstream timeout: no response from model"]
        ], turn: 30, now: t0)
        try check(!timeoutSwallowed && events.last?.stage == "live.error",
                  "unrelated 'Upstream timeout: no response from model' must NOT be swallowed as live.cancel.noop")
    }
}
