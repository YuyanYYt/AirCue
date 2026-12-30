import CoreGraphics
import Foundation

/// Wave 6B (Track B) offline regression suite:
/// 1. Non-Live ASR "边说边做" early clause splitting (399 conditional positive + irreversible/negated/lexical/dangling negative guards)
/// 2. `SpeechCommands` dangling condition hold + pure exclamation filtering
/// 3. `SpeechSteering` conditional follow-up, dangling merge, multi-char correction guards, safe additive & incomplete correction partials
/// 4. `LiveDispatchGate` soft-pause vs hard-pause escalation + `Session.isLowRiskReversibleGoal`
/// 5. 0ms semantic mouse release (`SpeechBargeIn.isRelease`/`splitRelease`, `TranscriptCursor.consumedReleasePrefix`, `LiveTurnRouter.onRelease`)
/// 6. Conditional wait (`ProgressGuard.ConditionalWaitBudget`, `isCompoundConditionalGoal`, `before`/`accept`/`observed`, `PlannerTurnMetadata.waitMode`)
/// 7. 2nd-click toggle repeat warning (`ProgressGuard.toggleRepeatWarningIfNeeded`) & repeatable-control/calculator/multi-click exclusions
@MainActor enum LiveWave6BTests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave6BTests failed: \(msg)") }
    }

    private static let displayBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)

    private static func makeTexturedImage(width: Int = 320, height: Int = 200, luma: UInt8 = 220) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let v: UInt8 = (x < 64 || y == 120 || (x > 90 && x < 200 && y > 30 && y < 70)) ? UInt8(max(0, Int(luma) - 70)) : luma
                rgba[idx] = v
                rgba[idx + 1] = v
                rgba[idx + 2] = v
                rgba[idx + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw DiveError("LiveWave6BTests failed to create CGImage")
        }
        return cg
    }

    private static func makeObs(
        pid: pid_t = 900,
        bundle: String = "com.apple.Safari",
        name: String = "Safari",
        windowID: CGWindowID = 3001,
        windowTitle: String = "视频播放器",
        items: [AXItem] = [],
        luma: UInt8 = 220
    ) throws -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: CGRect(x: 40, y: 40, width: 1000, height: 700),
            items: items,
            focusedRole: "AXWebArea",
            secure: false,
            focusedFrame: nil
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: displayBounds,
            ax: ax,
            picture: try Picture(makeTexturedImage(luma: luma)),
            captured: Date(),
            isDesktop: true,
            windowBounds: ax.windowFrame
        )
    }

    static func run() async throws {
        try testEarlyClauseSplitting399AndSafetyGuards()
        try testDanglingConditionAndPureExclamation()
        try testSteeringConditionalFollowUpMergeAndPartials()
        try await testLiveDispatchGateSoftPauseAndLowRiskGoals()
        try testSemanticVoiceReleaseAndRouterDedup()
        try testConditionalWaitBudgetAndMetadata()
        try testToggleRepeatWarningAndExclusions()
        try testWave6BExtendedConditionalsPoliteStopsNegationAndSecurity()
        try testProgressGuardCooldownTransientAndHighRiskExclusions()
        try await testShortWaitAnchorAndLocalROIReadyWake()
        try testContinuousMotionWaitSpinPreventionAndCooldownCap()
        print("PASS LiveWave6BTests (399 non-Live ASR early split, dangling condition hold & merge, pure exclamation filter, soft-pause escalation, 0ms semantic mouse release & negative/trailing-stop/poison guards, conditional wait 15-poll/60s budget & dynamic elapsed, 2nd-click toggle warning, cooldown-transient exemption & per-spot cap across wait, short-wait anchor & local ROI ready-wake, continuous-motion wait spin prevention, pre-click disabled settle, & terminal taint/goal security)")
    }

    // MARK: - 1. Non-Live ASR Early Clause Splitting (399 + Safety Guards)

    private static func testEarlyClauseSplitting399AndSafetyGuards() throws {
        // Positive 399 streaming split & uncommitted tail preservation in `cursor.livePartial`
        try check(
            TranscriptCursor.earlyClause("帮我播放这个视频，当画面出现399的时候帮我点暂停") == "帮我播放这个视频",
            "399 compound conditional splits reversible playback lead"
        )
        try check(
            TranscriptCursor.earlyClause("帮我打开B站，等到加载完成后点第一个") == "帮我打开B站",
            "launch + conditional wait splits reversible lead"
        )
        try check(
            TranscriptCursor.earlyClause("先往下滑，如果画面出现促销就停下来") == "先往下滑",
            "scroll + conditional splits reversible lead"
        )

        var cursor = TranscriptCursor()
        let p1 = SpeechPacket(text: "帮我播放这个视频，当画面", parts: [], last: false)
        let p2 = SpeechPacket(text: "帮我播放这个视频，当画面出现", parts: [], last: false)
        try check(cursor.update(p1, speedProfile: .standard).isEmpty, "standard first partial waits for stability")
        let emitted = cursor.update(p2, speedProfile: .standard)
        try check(emitted == ["帮我播放这个视频"], "second stable partial emits reversible lead: \(emitted)")
        try check(
            cursor.livePartial == "当画面出现" || (cursor.livePartial?.hasPrefix("当画面") == true),
            "uncommitted tail preserved in cursor.livePartial: \(String(describing: cursor.livePartial))"
        )
        var turboCursor = TranscriptCursor()
        try check(turboCursor.update(p1) == ["帮我播放这个视频"], "ultraFast 1-hit emits reversible lead on first partial")
        try check(turboCursor.update(p2).isEmpty && turboCursor.livePartial == "当画面出现",
                  "ultraFast preserves uncommitted conditional tail in livePartial without replay")

        // Negative safety guards: NEVER early-split irreversible leads, negated conditions, lexical compounds, or dangling leads
        try check(TranscriptCursor.earlyClause("发给张三，然后打开微信") == nil, "irreversible send lead never early-splits")
        try check(TranscriptCursor.earlyClause("删除这个文件，然后清空") == nil, "irreversible delete lead never early-splits")
        try check(TranscriptCursor.earlyClause("submit the form, then close") == nil, "irreversible ASCII lead never early-splits")
        try check(TranscriptCursor.earlyClause("帮我播放这个视频，如果没登录就先别放") == nil, "negated conditional tail blocks early split")
        try check(TranscriptCursor.earlyClause("帮我播放这个视频，当然可以") == nil, "lexical compound '当然' blocks conditional split")
        try check(TranscriptCursor.earlyClause("帮我播放这个视频，等一下") == nil, "stop phrase '等一下' blocks conditional split")
        try check(TranscriptCursor.earlyClause("当画面出现399的时候，帮我点暂停") == nil, "dangling condition lead never early-splits")
    }

    // MARK: - 2. Dangling Conditions & Pure Exclamations

    private static func testDanglingConditionAndPureExclamation() throws {
        let danglingPositives = [
            "画面出现399的时候",
            "当画面出现399的时候",
            "当出现地铁跑酷时",
            "等下载完成之后",
            "如果画面变绿了",
            "好的，当画面出现399的时候"
        ]
        for s in danglingPositives {
            try check(SpeechCommands.isDanglingCondition(s), "expected dangling condition: \(s)")
        }

        let danglingNegatives = [
            "打开倒计时",
            "24小时",
            "搜索花开的时候",
            "查一下什么时候下雨",
            "查看实时天气",
            "打开时钟",
            "看看几点了",
            "当画面出现399的时候帮我点暂停",
            "等一下",
            "当前页面"
        ]
        for s in danglingNegatives {
            try check(!SpeechCommands.isDanglingCondition(s), "must NOT be dangling condition: \(s)")
        }

        var commands = SpeechCommands()
        try check(commands.accept("当画面出现399的时候", apps: []).isEmpty, "dangling condition held in pending")
        try check(commands.pending == "当画面出现399的时候", "pending retains exact dangling condition")
        try check(commands.holdsIncompleteVerbStub, "dangling condition protected from 1.1s blind auto-flush")
        let merged = commands.accept("帮我点击暂停", apps: [])
        try check(merged == ["当画面出现399的时候，帮我点击暂停"], "consequent merges cleanly with held dangling condition: \(merged)")

        // Pure exclamations vs real short commands
        for ex in ["哎呀", "哈哈", "哈哈哈", "嗯嗯", "哦", "哇塞", "嗯！", "啊呀"] {
            try check(SpeechCommands.isPureExclamation(ex), "expected pure exclamation: \(ex)")
            var sc = SpeechCommands()
            try check(sc.accept(ex, apps: [], expectReply: false, hasContext: true, allowVisualIntent: true).isEmpty,
                      "pure exclamation ignored by SpeechCommands.accept: \(ex)")
        }
        for real in ["好", "停", "对", "发", "点暂停", "播放"] {
            try check(!SpeechCommands.isPureExclamation(real), "real short command must NOT be exclamation: \(real)")
        }
    }

    // MARK: - 3. SpeechSteering Conditional Follow-Up, Dangling Merge, Correction & Partials

    private static func testSteeringConditionalFollowUpMergeAndPartials() throws {
        for ok in [
            "当画面出现399的时候帮我点暂停",
            "画面出现399就暂停",
            "等下载完成之后帮我打开",
            "然后画面出现399就点暂停"
        ] {
            try check(SpeechSteering.isConditionalFollowUp(ok), "expected complete conditional follow-up: \(ok)")
        }
        for bad in ["画面出现399的时候", "搜索花开的时候", "什么时候暂停？", "打开倒计时"] {
            try check(!SpeechSteering.isConditionalFollowUp(bad), "must NOT be conditional follow-up: \(bad)")
        }

        let steering = SpeechSteering()
        let d1 = steering.classify("当画面出现399的时候帮我点暂停", active: "帮我播放这个视频", queued: nil, target: nil, apps: [])
        try check(d1 == .queue, "conditional follow-up queues behind active playback (got \(d1))")
        let d2 = steering.classify("画面出现399就暂停", active: "帮我播放这个视频", queued: nil, target: nil, apps: [])
        try check(d2 == .queue, "opener-less conditional follow-up queues behind active playback (got \(d2))")

        // Multi-char correction markers ONLY (zero bare single-char 换/改/重 collisions)
        for nonCorr in ["搜索重庆天气", "帮我修改一下文档", "切换标签页", "打开重启菜单"] {
            try check(!SpeechSteering.isCorrectionIntent(nonCorr), "ordinary phrase must NOT trigger correction: \(nonCorr)")
        }
        for corr in ["换成另一个", "改成发给李四", "不对，点旁边", "重来一次"] {
            try check(SpeechSteering.isCorrectionIntent(corr), "explicit correction should match: \(corr)")
        }

        // Dangling condition merge
        try check(
            SpeechSteering.mergeDanglingConditionIfNeeded(dangling: "当画面出现399的时候", followUp: "帮我点击暂停") == "当画面出现399的时候，帮我点击暂停",
            "merge dangling condition with consequent"
        )
        try check(
            SpeechSteering.mergeDanglingConditionIfNeeded(dangling: "当画面出现399的时候", followUp: "算了") == nil,
            "cancel does not merge into dangling condition"
        )
        try check(
            SpeechSteering.mergeDanglingConditionIfNeeded(dangling: "当画面出现399的时候", followUp: "打开计算器") == nil,
            "unrelated app launch does not merge into dangling condition"
        )
        try check(
            SpeechSteering.mergeDanglingConditionIfNeeded(dangling: "当画面出现399的时候", followUp: "今天天气怎么样？") == nil,
            "unrelated question does not merge into dangling condition"
        )

        // Safe additive partials vs incomplete correction partials
        for add in ["当画面", "画面出现", "如果画面", "等画面", "然后当", "等到", "屏幕出现"] {
            try check(SpeechSteering.isSafeAdditivePartial(add), "expected safe additive partial: \(add)")
        }
        for unsafe in ["不对", "换成", "等一下", "别点了", "删除这个", "发给张三", "哎呀"] {
            try check(!SpeechSteering.isSafeAdditivePartial(unsafe), "unsafe partial must NOT be safe additive: \(unsafe)")
        }

        for inc in ["等一下，发给", "换成", "改成发给", "不是那个", "别发给", "换个"] {
            try check(SpeechSteering.isIncompleteCorrectionPartial(inc), "expected incomplete correction partial: \(inc)")
        }
        for complete in ["当画面出现399", "帮我播放这个视频", "打开设置"] {
            try check(!SpeechSteering.isIncompleteCorrectionPartial(complete), "non-correction must NOT match incomplete correction: \(complete)")
        }
    }

    // MARK: - 4. LiveDispatchGate Soft-Pause vs Hard-Pause Escalation & Low-Risk Goals

    private static func testLiveDispatchGateSoftPauseAndLowRiskGoals() async throws {
        let gate = LiveDispatchGate()
        let g0 = gate.generation
        try check(!gate.isPaused && !gate.isSoftPaused && !gate.isHardPaused, "initial gate open")

        // Soft pause does NOT bump generation
        try check(gate.softPause(), "softPause succeeds from open")
        try check(gate.isSoftPaused && !gate.isHardPaused && gate.isPaused, "gate is soft-paused")
        try check(gate.generation == g0, "softPause MUST NOT bump generation")

        // resumeSoftPause clears soft pause cleanly without bumping generation
        gate.resumeSoftPause()
        try check(!gate.isPaused && !gate.isSoftPaused && gate.generation == g0, "resumeSoftPause restores open without generation bump")

        // Escalate soft pause to hard invalidation -> bumps generation & blocks resumeSoftPause
        try check(gate.softPause(), "re-enter softPause")
        try check(gate.escalateSoftPauseToHardInvalidation(), "escalate to hard pause")
        try check(gate.isHardPaused && !gate.isSoftPaused && gate.isPaused, "escalated gate is hard-paused")
        try check(gate.generation == g0 &+ 1, "escalation bumps generation")
        gate.resumeSoftPause()
        try check(gate.isHardPaused && gate.isPaused, "resumeSoftPause MUST NEVER clear a hard pause")
        gate.resume()
        try check(!gate.isPaused, "explicit resume clears hard pause")

        // Session.isLowRiskReversibleGoal classification
        try check(Session.isLowRiskReversibleGoal("帮我播放这个视频"), "video playback is low-risk reversible")
        try check(Session.isLowRiskReversibleGoal("打开B站"), "app open is low-risk reversible")
        try check(Session.isLowRiskReversibleGoal("往下滑"), "scroll is low-risk reversible")
        try check(!Session.isLowRiskReversibleGoal("发给张三今天不去了"), "messaging is NOT low-risk")
        try check(!Session.isLowRiskReversibleGoal("删除这个文件"), "delete is NOT low-risk")
        try check(!Session.isLowRiskReversibleGoal("确认转账100元"), "transfer is NOT low-risk")
        try check(!Session.isLowRiskReversibleGoal(""), "empty goal is NOT low-risk")
    }

    // MARK: - 5. 0ms Semantic Voice Release (`SpeechBargeIn`, `TranscriptCursor`, `LiveTurnRouter`)

    private static func testSemanticVoiceReleaseAndRouterDedup() throws {
        // Positive live & final release phrases
        for phrase in [
            "松手", "松开鼠标", "松开左键", "松开右键",
            "放开", "放手", "放开鼠标", "放下来",
            "就放这", "就放这儿", "放这里", "松手吧",
            "好的，松手", "好的，现在，松手",
            "let go", "release", "release mouse", "drop it", "okay, let go", "please release now"
        ] {
            try check(SpeechBargeIn.isRelease(phrase, partial: true), "live release should match: \(phrase)")
            try check(SpeechBargeIn.splitRelease(phrase, partial: true) != nil, "splitRelease should match: \(phrase)")
        }

        // Final-only release phrases
        for finalOnly in ["放下", "drop"] {
            try check(!SpeechBargeIn.isRelease(finalOnly, partial: true), "final-only release blocked on partial: \(finalOnly)")
            try check(SpeechBargeIn.isRelease(finalOnly, partial: false), "final-only release matches on final: \(finalOnly)")
        }

        // Combined release + follow-up & chained releases
        let split1 = SpeechBargeIn.splitRelease("就放这儿，然后保存", partial: false)
        try check(split1?.release == "就放这儿" && split1?.remainder == "然后保存", "split release preserves remainder: \(String(describing: split1))")
        let split2 = SpeechBargeIn.splitRelease("松手，松开鼠标，点击确定", partial: false)
        try check(split2?.remainder == "点击确定", "chained release preserves remainder: \(String(describing: split2))")

        // Negations MUST NEVER trigger release
        for neg in ["别松手", "不要松开", "先别放", "继续按住", "don't let go", "keep holding", "do not release", "don't drop"] {
            try check(!SpeechBargeIn.isRelease(neg, partial: true) && !SpeechBargeIn.isRelease(neg, partial: false),
                      "negation must NOT trigger release: \(neg)")
            try check(SpeechBargeIn.splitRelease(neg, partial: false) == nil, "negation splitRelease must be nil: \(neg)")
        }

        // CRITICAL macOS negative assertions: NEVER match "show everything" or "全部放行"
        for forbidden in ["show everything", "全部放行", "Show Everything", "全部放行吧"] {
            try check(!SpeechBargeIn.isRelease(forbidden, partial: true) && !SpeechBargeIn.isRelease(forbidden, partial: false),
                      "macOS release list must NEVER include: \(forbidden)")
            try check(SpeechBargeIn.splitRelease(forbidden, partial: true) == nil &&
                      SpeechBargeIn.splitRelease(forbidden, partial: false) == nil,
                      "splitRelease must be nil for: \(forbidden)")
        }

        // Stop phrase does not falsely classify as release
        try check(SpeechBargeIn.isStop("停下", partial: true) && !SpeechBargeIn.isRelease("停下", partial: true),
                  "stop phrase stays stop, not release")

        // TranscriptCursor consumedReleasePrefix deduplication (partial "就放这" -> final "就放这儿，然后保存")
        var cursor = TranscriptCursor()
        _ = cursor.update(SpeechPacket(text: "就放这", parts: [], last: false))
        try check(cursor.livePartial == "就放这", "cursor exposes live release partial")
        cursor.commitLivePartial()
        let afterFinal = cursor.update(SpeechPacket(text: "就放这儿，然后保存", parts: [], last: true))
        try check(afterFinal == ["然后保存"], "consumedReleasePrefix strips expanded final release and emits only remainder: \(afterFinal)")

        // LiveTurnRouter.onRelease integration (held vs unheld)
        let router = LiveTurnRouter()
        var releasedCalls: [(String, Bool)] = []
        var requests: [LiveRequest] = []
        var mouseHeld = true
        router.onRelease = { phrase, partial in
            guard mouseHeld else { return false }
            releasedCalls.append((phrase, partial))
            mouseHeld = false
            return true
        }
        router.onRequest = { requests.append($0) }

        // (a) Standalone release while held -> 0ms release on partial, silent retire on final
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "rel-1"])
        router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "rel-1", "delta": "松手"])
        try check(releasedCalls.count == 1 && releasedCalls[0].0 == "松手" && releasedCalls[0].1 == true,
                  "LiveTurnRouter triggers 0ms partial onRelease")
        router.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "rel-1", "transcript": "松手"])
        try check(requests.isEmpty && !router.waiting, "standalone release retires cleanly without emitting onRequest")

        // (b) Release + follow-up while held -> releases once on partial, strips release prefix on final
        mouseHeld = true
        releasedCalls.removeAll()
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "rel-2"])
        router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "rel-2", "delta": "就放这"])
        try check(releasedCalls.count == 1, "partial release fired once")
        router.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "rel-2", "transcript": "就放这儿，然后保存"])
        router.ingest(["type": "response.created", "response": ["id": "resp-rel-2"]])
        router.ingest([
            "type": "response.done",
            "response": [
                "id": "resp-rel-2",
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "call_id": "call-rel-2",
                    "name": "delegate_task",
                    "status": "completed",
                    "arguments": #"{"goal":"然后保存"}"#
                ]]
            ]
        ])
        try check(requests.count == 1 && requests[0].utterance == "然后保存",
                  "release remainder forwarded to Live request: \(requests.map(\.utterance))")

        // (c) No mouse button held (`onRelease` returns `false`) -> normal routing untouched
        mouseHeld = false
        requests.removeAll()
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "rel-3"])
        router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "rel-3", "delta": "松手"])
        router.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "rel-3", "transcript": "松手"])
        router.ingest(["type": "response.created", "response": ["id": "resp-rel-3"]])
        router.ingest([
            "type": "response.done",
            "response": [
                "id": "resp-rel-3",
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "call_id": "call-rel-3",
                    "name": "ask_user",
                    "status": "completed",
                    "arguments": #"{"question":"当前没有按住鼠标"}"#
                ]]
            ]
        ])
        try check(requests.count == 1 && requests[0].utterance == "松手",
                  "unheld mouse leaves normal Live routing untouched")
    }

    // MARK: - 6. Conditional Wait Budget & `PlannerTurnMetadata.waitMode`

    private static func testConditionalWaitBudgetAndMetadata() throws {
        for g in [
            "帮我播放这个视频，当画面出现399的时候帮我点暂停",
            "直到下载完成再打开",
            "等到进度条满就提醒我",
            "画面出现399就暂停",
            "如果画面变绿了就点暂停",
            "wait until 399 appears then click pause",
            "when download finishes click open"
        ] {
            try check(ProgressGuard.isCompoundConditionalGoal(g), "expected compound conditional goal: \(g)")
        }
        for non in ["打开微信", "搜索天气", "点击发送"] {
            try check(!ProgressGuard.isCompoundConditionalGoal(non), "must NOT be compound conditional goal: \(non)")
        }

        // Conditional wait allows 15 unchanged polls, throws on 16th; resets on changed non-wait action
        let obs = try makeObs()
        let waitAct = Action(kind: .wait, ms: 800)
        let t0 = ContinuousClock.now
        var guardState = ProgressGuard()
        for i in 1...15 {
            let now = t0 + .seconds(i * 2)
            try guardState.before(waitAct, in: obs, isConditionalWait: true, now: now)
            _ = try guardState.observed(obs, obs, action: waitAct, isConditionalWait: true, now: now)
        }
        try check(guardState.conditionalWaitPolls == 15, "15 healthy conditional wait polls tracked")

        // 16th poll throws dynamic elapsed timeout ("30 秒" from t0+2s to t0+32s)
        var threwPollCap = false
        do {
            try guardState.before(waitAct, in: obs, isConditionalWait: true, now: t0 + .seconds(32))
        } catch {
            threwPollCap = error.localizedDescription.contains("30 秒")
        }
        try check(threwPollCap, "16th conditional wait poll throws dynamic elapsed timeout ('30 秒')")

        // Wall-clock > 60s throws dynamic elapsed timeout ("62 秒") even at poll 2
        var wallGuard = ProgressGuard()
        try wallGuard.before(waitAct, in: obs, isConditionalWait: true, now: t0)
        _ = try wallGuard.observed(obs, obs, action: waitAct, isConditionalWait: true, now: t0)
        var threwWallCap = false
        do {
            try wallGuard.before(waitAct, in: obs, isConditionalWait: true, now: t0 + .seconds(62))
        } catch {
            threwWallCap = error.localizedDescription.contains("62 秒")
        }
        try check(threwWallCap, "conditional wait exceeding 60s wall time throws dynamic elapsed timeout ('62 秒')")

        // Non-wait action with changed == true resets conditional wait budget
        var resetGuard = ProgressGuard()
        for i in 1...4 {
            try resetGuard.before(waitAct, in: obs, isConditionalWait: true, now: t0 + .seconds(i))
            _ = try resetGuard.observed(obs, obs, action: waitAct, isConditionalWait: true, now: t0 + .seconds(i))
        }
        try check(resetGuard.conditionalWaitPolls == 4, "4 conditional polls recorded before reset")
        let nextObs = try makeObs(windowTitle: "已暂停", luma: 140)
        let clickAct = Action(kind: .click, x: 500, y: 400)
        try resetGuard.before(clickAct, in: obs, isConditionalWait: false, now: t0 + .seconds(5))
        let changed = try resetGuard.observed(obs, nextObs, action: clickAct, isConditionalWait: false, now: t0 + .seconds(5))
        try check(changed && resetGuard.conditionalWaitPolls == 0, "changed non-wait action resets conditionalWaitPolls")

        // Normal wait (`isConditionalWait: false`) STILL hits 3-step stagnation
        var normalGuard = ProgressGuard()
        var threwNormal = false
        for _ in 1...4 {
            do {
                try normalGuard.before(waitAct, in: obs, isConditionalWait: false)
                _ = try normalGuard.observed(obs, obs, action: waitAct, isConditionalWait: false)
            } catch {
                threwNormal = true
                break
            }
        }
        try check(threwNormal, "normal non-conditional wait still triggers 3-step stagnation guard")

        // PlannerTurnMetadata wait_mode parsing
        var streamCond = ReplyStream()
        let condPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"wait","ms":800,"wait_mode":"condition","thought":"等待399出现"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try streamCond.add(condPayload)
        let condMeta = streamCond.plannerMetadata()
        try check(condMeta.waitMode == "condition", "PlannerTurnMetadata parses wait_mode=condition: \(condMeta)")
        let condAction = try streamCond.action()
        try check(condAction.kind == .wait && condAction.ms == 800, "conditional wait action parses cleanly")

        var streamNorm = ReplyStream()
        let normPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"wait","ms":500,"wait_mode":"normal"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try streamNorm.add(normPayload)
        try check(streamNorm.plannerMetadata().waitMode == "normal", "PlannerTurnMetadata parses wait_mode=normal")
    }

    // MARK: - 7. 2nd-Click Toggle Repeat Warning & Exclusions

    private static func testToggleRepeatWarningAndExclusions() throws {
        let playObs = try makeObs(bundle: "com.apple.Safari", name: "Safari", windowTitle: "视频页")
        let c1 = Action(kind: .click, x: 500, y: 500)
        let c2Near = Action(kind: .click, x: 503, y: 502) // within 18pt in 1280x800
        var guardState = ProgressGuard()

        let w1 = guardState.toggleRepeatWarningIfNeeded(for: c1, in: playObs, goal: "播放视频出现399暂停", targetLabel: "播放")
        try check(w1 == nil, "1st click must not warn")
        let w2 = guardState.toggleRepeatWarningIfNeeded(for: c2Near, in: playObs, goal: "播放视频出现399暂停", targetLabel: "播放")
        try check(w2?.contains("状态核对提醒") == true && w2?.contains("wait_mode=\"condition\"") == true,
                  "2nd click at same spot emits non-fatal toggle warning: \(String(describing: w2))")
        let w3 = guardState.toggleRepeatWarningIfNeeded(for: c2Near, in: playObs, goal: "播放视频出现399暂停", targetLabel: "播放")
        try check(w3 == nil, "3rd click does not spam duplicate 2nd-click warning")

        // Exclusion 1: Calculator app
        let calcObs = try makeObs(bundle: "com.apple.calculator", name: "计算器", windowTitle: "计算器")
        var calcGuard = ProgressGuard()
        _ = calcGuard.toggleRepeatWarningIfNeeded(for: c1, in: calcObs, goal: "算22+22", targetLabel: "2")
        try check(
            calcGuard.toggleRepeatWarningIfNeeded(for: c1, in: calcObs, goal: "算22+22", targetLabel: "2") == nil,
            "calculator digits excluded from toggle warning"
        )

        // Exclusion 2: Repeatable controls (stepper / zoom / next / volume / undo)
        let stepperItem = AXItem(id: 1, role: "AXStepper", label: "数量", frame: CGRect(x: 620, y: 380, width: 40, height: 40), canPress: true)
        let stepperObs = try makeObs(items: [stepperItem])
        var stepGuard = ProgressGuard()
        _ = stepGuard.toggleRepeatWarningIfNeeded(for: c1, in: stepperObs, goal: "调大数量", targetLabel: "数量")
        try check(
            stepGuard.toggleRepeatWarningIfNeeded(for: c1, in: stepperObs, goal: "调大数量", targetLabel: "数量") == nil,
            "AXStepper excluded from toggle warning"
        )
        for label in ["+", "下一页", "放大", "Next", "Undo", "Volume"] {
            var repGuard = ProgressGuard()
            _ = repGuard.toggleRepeatWarningIfNeeded(for: c1, in: playObs, goal: "操作界面", targetLabel: label)
            try check(
                repGuard.toggleRepeatWarningIfNeeded(for: c1, in: playObs, goal: "操作界面", targetLabel: label) == nil,
                "repeatable label '\(label)' excluded from toggle warning"
            )
        }

        // Exclusion 3: Explicit multi-click goal
        for goal in ["连点两次这个按钮", "点两下", "click twice"] {
            var multiGuard = ProgressGuard()
            _ = multiGuard.toggleRepeatWarningIfNeeded(for: c1, in: playObs, goal: goal, targetLabel: "按钮")
            try check(
                multiGuard.toggleRepeatWarningIfNeeded(for: c1, in: playObs, goal: goal, targetLabel: "按钮") == nil,
                "explicit multi-click goal '\(goal)' excluded from toggle warning"
            )
        }
    }

    // MARK: - 8. Extended Conditionals, Polite Stops, Release Dedup/Qualifiers/Trailing-Stop/Negation Poison & Security

    private static func testWave6BExtendedConditionalsPoliteStopsNegationAndSecurity() throws {
        // Complete conditionals & ordinary utterances must NOT be misclassified as dangling conditions
        for completeCond in ["等下载完再打开", "等到399再点暂停", "直到下载完成再打开"] {
            try check(!SpeechCommands.isDanglingCondition(completeCond), "complete conditional must NOT be dangling: \(completeCond)")
            try check(SpeechSteering.isConditionalFollowUp(completeCond), "complete conditional recognized as conditional follow-up: \(completeCond)")
            var sc = SpeechCommands()
            let accepted = sc.accept(completeCond, apps: [])
            try check(accepted == [completeCond] && sc.pending == nil, "complete conditional accepted immediately: \(completeCond) -> \(accepted)")
        }
        for nonDangling in ["翻译一下他说的话", "等我一下"] {
            try check(!SpeechCommands.isDanglingCondition(nonDangling), "ordinary phrase must NOT be dangling: \(nonDangling)")
        }
        try check(!SpeechCommands.isUnfinishedClause("翻译一下他说的话"), "'翻译一下他说的话' must NOT be unfinished")

        // Polite stops vs media clicks vs negated media clicks
        for politeStop in ["帮我停下", "请停一下", "请停下", "帮我停一下", "帮我取消", "请取消"] {
            try check(SpeechBargeIn.isStop(politeStop, partial: true), "polite stop matched at 0ms partial: \(politeStop)")
        }
        for notStop in ["帮我点击暂停", "请别点暂停", "点击暂停按钮"] {
            try check(!SpeechBargeIn.isStop(notStop, partial: true) && !SpeechBargeIn.isStop(notStop, partial: false),
                      "media click must NOT trigger barge-in stop: \(notStop)")
        }

        // earlyClause MUST block polite-stop tail & truncated "等一" tail
        try check(TranscriptCursor.earlyClause("帮我播放这个视频，帮我停一下") == nil,
                  "earlyClause blocks polite stop tail '帮我停一下'")
        try check(TranscriptCursor.earlyClause("帮我播放这个视频，等一") == nil,
                  "earlyClause blocks truncated '等一' tail")

        // Release dedup ("松手了", "先松手") + post-verb qualifiers rejected
        for relPhrase in ["松手了", "先松手", "松开了", "放手了", "就放这吧"] {
            try check(SpeechBargeIn.isRelease(relPhrase, partial: true), "release phrase matched: \(relPhrase)")
        }
        do {
            var cur1 = TranscriptCursor()
            _ = cur1.update(SpeechPacket(text: "松手", parts: [], last: false))
            cur1.commitLivePartial()
            let after1 = cur1.update(SpeechPacket(text: "松手了", parts: [], last: true))
            try check(after1.isEmpty, "'松手' -> '松手了' deduplicated cleanly: \(after1)")

            var cur2 = TranscriptCursor()
            _ = cur2.update(SpeechPacket(text: "先松手", parts: [], last: false))
            cur2.commitLivePartial()
            let after2 = cur2.update(SpeechPacket(text: "先松手，然后点保存", parts: [], last: true))
            try check(after2 == ["然后点保存"], "'先松手' -> '先松手，然后点保存' keeps only remainder: \(after2)")
        }
        for qualified in ["松手之前先移到右边", "let go when it turns green", "放开之后再点击", "release after it finishes"] {
            try check(SpeechBargeIn.splitRelease(qualified, partial: true) == nil &&
                      SpeechBargeIn.splitRelease(qualified, partial: false) == nil,
                      "post-verb qualifier rejected from release: \(qualified)")
        }

        // Trailing stop after release ("松手，停下") in SpeechBargeIn AND LiveTurnRouter
        let relStop = SpeechBargeIn.splitRelease("松手，停下", partial: true)
        try check(relStop?.release == "松手" && relStop?.remainder == "停下" &&
                  SpeechBargeIn.isStop(relStop?.remainder ?? "", partial: true),
                  "SpeechBargeIn splits '松手，停下' into release + trailing stop: \(String(describing: relStop))")

        do {
            let router = LiveTurnRouter()
            var releases = 0
            var stops = 0
            var requests = 0
            var held = true
            router.onRelease = { _, _ in
                guard held else { return false }
                releases += 1
                held = false
                return true
            }
            router.onStop = { stops += 1 }
            router.onRequest = { _ in requests += 1 }
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "rel-stop-1"])
            router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "rel-stop-1", "delta": "松手，停下"])
            router.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "rel-stop-1", "transcript": "松手，停下"])
            try check(releases == 1 && stops == 1 && requests == 0,
                      "LiveTurnRouter fires both release and trailing stop for '松手，停下' (rel=\(releases), stop=\(stops), req=\(requests))")
        }

        // Utterance negation poison ("不要，松手" & cross-segment "不要" -> "松手")
        try check(SpeechBargeIn.containsReleaseNegation("不要，松手"), "containsReleaseNegation detects '不要，松手'")
        try check(SpeechBargeIn.splitRelease("不要，松手", partial: true) == nil, "'不要，松手' never triggers release")
        do {
            let router = LiveTurnRouter()
            var releases = 0
            router.onRelease = { _, _ in releases += 1; return true }
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "neg-poison-1"])
            router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "neg-poison-1", "delta": "不要"])
            router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "neg-poison-1", "delta": "，松手"])
            router.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "neg-poison-1", "transcript": "不要，松手"])
            try check(releases == 0, "utterance negation poison blocks release on '不要，松手' (releases=\(releases))")
        }
        do {
            var cur = TranscriptCursor()
            _ = cur.update(SpeechPacket(text: "先别", parts: [], last: true))
            try check(cur.hasRecentNegation(), "TranscriptCursor records cross-segment negation window after '先别'")
        }

        // Action terminal taint helpers + Session.isTerminalBundle + Session.isLowRiskReversibleGoal + isDynamicTrackingGoal
        try check(Action(kind: .key, keys: ["A"]).isPrintableCharacterKey, "single 'A' is printable")
        try check(Action(kind: .key, keys: ["SHIFT", "Z"]).isPrintableCharacterKey, "'SHIFT+Z' is printable")
        try check(!Action(kind: .key, keys: ["CMD", "C"]).isPrintableCharacterKey, "'CMD+C' is not printable")
        try check(!Action(kind: .key, keys: ["ESC"]).isPrintableCharacterKey, "'ESC' is not printable")
        try check(Action(kind: .key, keys: ["CMD", "V"]).isPasteShortcut, "'CMD+V' is paste shortcut")
        try check(Action(kind: .key, keys: ["CMD", "SHIFT", "V"]).isPasteShortcut, "'CMD+SHIFT+V' is paste shortcut")
        try check(!Action(kind: .key, keys: ["V"]).isPasteShortcut, "bare 'V' is not paste shortcut")
        try check(Action(kind: .key, keys: ["A"]).mutatesTerminalLine, "printable key mutates terminal line")
        try check(Action(kind: .key, keys: ["CMD", "V"]).mutatesTerminalLine, "CMD+V mutates terminal line")
        try check(Action(kind: .key, keys: ["BACKSPACE"]).mutatesTerminalLine, "BACKSPACE mutates terminal line")
        try check(Action(kind: .key, keys: ["SPACE"]).mutatesTerminalLine, "SPACE mutates terminal line")
        try check(!Action(kind: .key, keys: ["RETURN"]).mutatesTerminalLine, "RETURN does not mutate line itself")
        try check(!Action(kind: .key, keys: ["ESC"]).mutatesTerminalLine, "ESC does not mutate terminal line")
        try check(Session.isTerminalBundle("com.apple.Terminal") && Session.isTerminalBundle("com.mitchellh.ghostty") && Session.isTerminalBundle("com.googlecode.iterm2"),
                  "terminal bundles matched")
        try check(!Session.isTerminalBundle("com.apple.Safari") && !Session.isTerminalBundle("com.example.game"),
                  "non-terminal bundles excluded from terminal taint")
        for highRiskGoal in [
            "打开微信给张三发微信说晚上见",
            "打开终端执行脚本",
            "打开浏览器去付款结账",
            "发邮件给王总汇报进度",
            "卸载这个应用",
            "运行 bash 脚本清理文件"
        ] {
            try check(!Session.isLowRiskReversibleGoal(highRiskGoal), "high-risk goal must NOT be low-risk reversible: \(highRiskGoal)")
        }
        try check(Session.isDynamicTrackingGoal("按住跟着这个移动的目标") && Session.isDynamicTrackingGoal("follow the moving card"),
                  "generic dynamic tracking goals detected")
        try check(!Session.isDynamicTrackingGoal("打开计算器") && !Session.isDynamicTrackingGoal("打开微信给张三发微信"),
                  "static goals do not arm planning ring buffer")
    }

    // MARK: - 9. ProgressGuard Cooldown-Transient Exemption & High-Risk Exclusions

    private static func testProgressGuardCooldownTransientAndHighRiskExclusions() throws {
        let obs = try makeObs(bundle: "com.apple.Safari", name: "Safari", windowTitle: "应用页")
        let nextObs = try makeObs(bundle: "com.apple.Safari", name: "Safari", windowTitle: "应用页", luma: 140)
        let btnClick = Action(kind: .click, x: 500, y: 500, count: 1, button: "left")
        let unchangedFeedback = ActionFeedback.compare(before: obs, after: obs, action: btnClick)
        let changedFeedback = ActionFeedback.compare(before: obs, after: nextObs, action: btnClick)
        let t0 = ContinuousClock.now

        // (a) Low-risk disabled control (`axTargetDisabled: true`) gets 1-shot cooldown exemption without raising ineffective
        var lowRiskGuard = ProgressGuard()
        try lowRiskGuard.before(btnClick, in: obs, now: t0)
        let changed1 = try lowRiskGuard.accept(
            unchangedFeedback, before: obs, action: btnClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "刷新",
            axTargetDisabled: true, now: t0
        )
        try check(!changed1 && lowRiskGuard.lastClickWasCooldownTransient && lowRiskGuard.ineffective == 0,
                  "low-risk axTargetDisabled click gets 1-shot cooldown exemption (flag=\(lowRiskGuard.lastClickWasCooldownTransient), ineffective=\(lowRiskGuard.ineffective))")
        // Second consecutive miss does NOT stay exempt forever (no infinite spin)
        try lowRiskGuard.before(btnClick, in: obs, now: t0 + .milliseconds(400))
        _ = try lowRiskGuard.accept(
            unchangedFeedback, before: obs, action: btnClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "刷新",
            axTargetDisabled: true, now: t0 + .milliseconds(400)
        )
        try check(!lowRiskGuard.lastClickWasCooldownTransient && lowRiskGuard.ineffective == 1,
                  "2nd consecutive cooldown miss clears exemption and counts ineffective")

        // (b) Immediate duplicate `!changed` click with `axTargetDisabled: false` (e.g. already-selected static swatch)
        // MUST NOT receive cooldown exemption and MUST stay blocked via `uselessRepeat`!
        var staticDupGuard = ProgressGuard()
        try staticDupGuard.before(btnClick, in: obs, now: t0)
        _ = try staticDupGuard.accept(
            changedFeedback, before: obs, action: btnClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "颜色",
            axTargetDisabled: false, now: t0
        )
        try staticDupGuard.before(btnClick, in: obs, now: t0 + .milliseconds(600))
        _ = try staticDupGuard.accept(
            unchangedFeedback, before: obs, action: btnClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "颜色",
            axTargetDisabled: false, now: t0 + .milliseconds(600)
        )
        try check(!staticDupGuard.lastClickWasCooldownTransient && staticDupGuard.ineffective == 1 && staticDupGuard.uselessRepeat(btnClick, in: obs),
                  "static enabled duplicate click stays blocked (not falsely exempted as cooldown)")

        // (c) High-risk / Send / Delete clicks MUST BE STRICTLY EXCLUDED from cooldown exemption!
        for (desc, risk, label) in [
            ("high-risk action", RiskLevel.high, "确认提交"),
            ("send button", RiskLevel.medium, "发送"),
            ("delete button", RiskLevel.medium, "删除")
        ] {
            var strictGuard = ProgressGuard()
            try strictGuard.before(btnClick, in: obs, now: t0)
            _ = try strictGuard.accept(
                unchangedFeedback, before: obs, action: btnClick,
                riskLevel: risk, targetRole: "AXButton", targetLabel: label,
                axTargetDisabled: true, now: t0
            )
            try check(!strictGuard.lastClickWasCooldownTransient && strictGuard.ineffective == 1,
                      "\(desc) strictly excluded from cooldown exemption (flag=\(strictGuard.lastClickWasCooldownTransient), ineffective=\(strictGuard.ineffective))")
        }
    }

    // MARK: - 10. Screenshot-Anchored Short Wait & Local ROI Ready-Wake

    private static func makeImageWithLocalizedButton(
        width: Int = 320,
        height: Int = 200,
        buttonRect: CGRect,
        buttonLuma: UInt8,
        bgLuma: UInt8 = 60
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let inButton = buttonRect.contains(CGPoint(x: x, y: y))
                let v = inButton ? buttonLuma : bgLuma
                rgba[idx] = v
                rgba[idx + 1] = v
                rgba[idx + 2] = v
                rgba[idx + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw DiveError("LiveWave6BTests failed to create localized-button CGImage")
        }
        return cg
    }

    private static func testShortWaitAnchorAndLocalROIReadyWake() async throws {
        // 1. remainingShortWaitMs: RTT change, elapsed >= requested, and exact remaining duration
        try check(
            Picture.remainingShortWaitMs(requestedMs: 600, elapsedSinceShotMs: 0, changedDuringRTT: true) == 0,
            "changedDuringRTT=true must return 0ms immediately"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 600, elapsedSinceShotMs: 250, changedDuringRTT: true) == 0,
            "changedDuringRTT=true with partial elapsed must return 0ms"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 500, elapsedSinceShotMs: 500, changedDuringRTT: false) == 0,
            "elapsed == requested must return 0ms"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 500, elapsedSinceShotMs: 850, changedDuringRTT: false) == 0,
            "elapsed > requested must return 0ms"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 600, elapsedSinceShotMs: 220, changedDuringRTT: false) == 380,
            "elapsed < requested returns exact remaining duration (380ms)"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 600, elapsedSinceShotMs: 560, changedDuringRTT: false, minResidualMs: 80) == 40,
            "small remaining duration (40ms) must not overshoot requestedMs"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 400, elapsedSinceShotMs: -25, changedDuringRTT: false) == 400,
            "negative elapsed clamps to 0 and returns requestedMs"
        )
        try check(
            Picture.remainingShortWaitMs(requestedMs: 0, elapsedSinceShotMs: 0, changedDuringRTT: false) == 0,
            "zero requestedMs returns 0"
        )

        // 2. localROIChange on real 320x200 Picture.luma samples:
        // Small button (16x10 = 160px = 0.25% of 64,000px full screen!) at asymmetric top-right (0.78, 0.22)
        // transitions from dimmed (luma 95) to lit (luma 205).
        let btnCenterNorm = CGPoint(x: 0.78, y: 0.22)
        let btnRect = CGRect(x: 242, y: 39, width: 16, height: 10) // center ≈ (250, 44) => (0.78, 0.22) in 320x200
        let dimmedCG = try makeImageWithLocalizedButton(buttonRect: btnRect, buttonLuma: 95)
        let litCG = try makeImageWithLocalizedButton(buttonRect: btnRect, buttonLuma: 205)
        let beforeSample = try Picture.luma(dimmedCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
        let afterSample = try Picture.luma(litCG, width: Picture.sampleWidth, height: Picture.sampleHeight)

        let globalChange = Core.change(beforeSample, afterSample)
        let localAtButton = Picture.localROIChange(before: beforeSample, after: afterSample, normalizedCenter: btnCenterNorm)
        let localUnchanged = Picture.localROIChange(before: beforeSample, after: beforeSample, normalizedCenter: btnCenterNorm)
        let localFarAway = Picture.localROIChange(before: beforeSample, after: afterSample, normalizedCenter: CGPoint(x: 0.20, y: 0.80))
        let localFlippedY = Picture.localROIChange(before: beforeSample, after: afterSample, normalizedCenter: CGPoint(x: 0.78, y: 0.78))
        let localBadLen = Picture.localROIChange(before: [0, 1, 2], after: [255, 255, 255], normalizedCenter: btnCenterNorm)

        try check(globalChange < 0.01,
                  "localized <1% button change stays tiny globally (global=\(globalChange))")
        try check(localAtButton >= 0.035,
                  "localized dimmed->lit button (<1% of screen) triggers localROIChange >= 0.035 (got \(localAtButton))")
        try check(localUnchanged < 0.01,
                  "unchanged frame returns localROIChange < 0.01 (got \(localUnchanged))")
        try check(localFarAway < 0.01,
                  "change far outside ROI returns localROIChange < 0.01 (got \(localFarAway))")
        try check(localFlippedY < 0.01,
                  "Quartz top-left Y orientation matches Picture.luma row layout (mirrored Y got \(localFlippedY))")
        try check(localBadLen == 0,
                  "mismatched buffer size safely returns 0 (got \(localBadLen))")

        // 3. Universal partial-speech safety & short-wait/direct-click prompt guidance
        let prompt = ModelClient.directive(coordinateSpace: .imagePixels)
        try check(prompt.contains("局部语音尚未完结") &&
                  prompt.contains("继续正常推进当前进行中的可逆操作") &&
                  prompt.contains("不要因未完结的局部语音片段而贸然触发新指令") &&
                  prompt.contains("不可逆或终结性操作"),
                  "directive continues ongoing reversible work during partial speech and blocks premature new/irreversible actions")
        try check(prompt.contains("普通短等待（wait）会在目标控件或画面就绪变化时自动提前唤醒") &&
                  !prompt.contains("短暂置灰"),
                  "directive notes short wait auto ready-wake without task-flavored dimmed/busy prompt wording")
        try check(!prompt.contains("0..1000") && !prompt.contains("0 到 1000"),
                  "imagePixels directive remains free of 0..1000 contradictions")

        // 4. Pre-Click AX-Disabled Settle gate (`sameSpotRepeatClickWithinWindow`) & interruptible settle loop
        let winBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let p0 = CGPoint(x: 640, y: 400)
        // First click (nil previous) -> false (0.0ms overhead)
        try check(!Session.sameSpotRepeatClickWithinWindow(
            point: p0, pid: 900, windowID: 3001, bounds: winBounds,
            previousPoint: nil, previousPID: nil, previousWindowID: nil, previousBounds: nil,
            elapsed: nil
        ), "first click never triggers pre-click disabled settle")
        // Same window, within <= 24pt, < 2.5s -> true
        try check(Session.sameSpotRepeatClickWithinWindow(
            point: CGPoint(x: 640 + 24, y: 400), pid: 900, windowID: 3001, bounds: winBounds,
            previousPoint: p0, previousPID: 900, previousWindowID: 3001, previousBounds: winBounds,
            elapsed: .milliseconds(2499)
        ), "same-spot click at exact 24pt and 2499ms matches gate")
        // Different target (> 24pt) -> false
        try check(!Session.sameSpotRepeatClickWithinWindow(
            point: CGPoint(x: 640 + 25, y: 400), pid: 900, windowID: 3001, bounds: winBounds,
            previousPoint: p0, previousPID: 900, previousWindowID: 3001, previousBounds: winBounds,
            elapsed: .milliseconds(500)
        ), "different target (>24pt) skips pre-click disabled settle")
        // Expired window (>= 2.5s) -> false
        try check(!Session.sameSpotRepeatClickWithinWindow(
            point: p0, pid: 900, windowID: 3001, bounds: winBounds,
            previousPoint: p0, previousPID: 900, previousWindowID: 3001, previousBounds: winBounds,
            elapsed: .milliseconds(2500)
        ), "repeat click at >=2500ms skips pre-click disabled settle")
        // Different windowID or PID -> false
        try check(!Session.sameSpotRepeatClickWithinWindow(
            point: p0, pid: 900, windowID: 3002, bounds: winBounds,
            previousPoint: p0, previousPID: 900, previousWindowID: 3001, previousBounds: winBounds,
            elapsed: .milliseconds(300)
        ), "different windowID skips pre-click disabled settle")
        try check(!Session.sameSpotRepeatClickWithinWindow(
            point: p0, pid: 901, windowID: 3001, bounds: winBounds,
            previousPoint: p0, previousPID: 900, previousWindowID: 3001, previousBounds: winBounds,
            elapsed: .milliseconds(300)
        ), "different pid skips pre-click disabled settle")

        // Settle loop: (a) notDisabled returns immediately with 0 sleeps
        var sleepsNotDisabled = 0
        let outNotDisabled = try await Session.settleWhileDisabledControl(
            isDisabled: { false },
            isInterrupted: { false },
            checkCurrent: {},
            sleep: { _ in sleepsNotDisabled += 1 }
        )
        try check(outNotDisabled == .notDisabled && sleepsNotDisabled == 0,
                  "enabled control returns .notDisabled with 0 sleeps (out=\(outNotDisabled), sleeps=\(sleepsNotDisabled))")

        // Settle loop: (b) disabled -> re-enabled early breaks before cap
        var pollCount = 0
        let outReenabled = try await Session.settleWhileDisabledControl(
            isDisabled: {
                pollCount += 1
                return pollCount < 2
            },
            isInterrupted: { false },
            checkCurrent: {},
            maxCapMs: 450,
            sliceMs: 10,
            pollIntervalMs: 20
        )
        if case .reenabled(let waitedMs) = outReenabled {
            try check(waitedMs < 400, "re-enabled control woke early well under cap (waitedMs=\(waitedMs))")
        } else {
            throw DiveError("expected .reenabled, got \(outReenabled)")
        }

        // Settle loop: (c) voice interruption aborts cleanly without clicking
        var interruptStep = 0
        let outInterrupted = try await Session.settleWhileDisabledControl(
            isDisabled: { true },
            isInterrupted: { interruptStep >= 1 },
            checkCurrent: {},
            maxCapMs: 450,
            sliceMs: 10,
            pollIntervalMs: 20,
            sleep: { _ in interruptStep += 1 }
        )
        try check(outInterrupted == .interrupted, "voice interruption aborts settle cleanly (got \(outInterrupted))")

        // Settle loop: (d) voice stop (checkCurrent throws CancellationError) aborts immediately
        var stopThrewCancel = false
        var stopStep = 0
        do {
            _ = try await Session.settleWhileDisabledControl(
                isDisabled: { true },
                isInterrupted: { false },
                checkCurrent: {
                    if stopStep >= 1 { throw CancellationError() }
                },
                maxCapMs: 450,
                sliceMs: 10,
                pollIntervalMs: 20,
                sleep: { _ in stopStep += 1 }
            )
        } catch is CancellationError {
            stopThrewCancel = true
        }
        try check(stopThrewCancel, "voice stop CancellationError aborts settle without clicking")

        // Settle loop: (e) persistent disabled caps cleanly at maxCapMs
        let outTimedOut = try await Session.settleWhileDisabledControl(
            isDisabled: { true },
            isInterrupted: { false },
            checkCurrent: {},
            maxCapMs: 60,
            sliceMs: 15,
            pollIntervalMs: 25
        )
        if case .timedOut(let waitedMs) = outTimedOut {
            try check(waitedMs >= 45 && waitedMs < 300, "persistent disabled control times out cleanly near cap (waitedMs=\(waitedMs))")
        } else {
            throw DiveError("expected .timedOut, got \(outTimedOut)")
        }
    }

    // MARK: - 11. Continuous-Motion .wait Spin Prevention & Per-Spot Cooldown Cap Across .wait

    private static func testContinuousMotionWaitSpinPreventionAndCooldownCap() throws {
        // 1. Session.evaluateShortWait: unanchored global motion NEVER triggers 0ms wake and enforces min(budgetMs, 180) floor
        let staticSample = [UInt8](repeating: 80, count: Picture.sampleWidth * Picture.sampleHeight)
        var ambientMovedSample = staticSample
        // Mutate 12% of screen (> 0.03 and > 0.08) to simulate continuous ambient motion
        for i in 0..<(ambientMovedSample.count / 8) {
            ambientMovedSample[i] = 210
        }
        let unanchoredWait = Session.evaluateShortWait(
            beforeSample: staticSample,
            probeSample: ambientMovedSample,
            targetNormPt: nil,
            budgetMs: 350,
            elapsedSinceShotMs: 310,
            ambientMotionActive: false,
            isConditionalWait: false
        )
        try check(!unanchoredWait.changedDuringRTT && unanchoredWait.ambientMotionDetected && unanchoredWait.remainingMs == 180,
                  "unanchored global motion never triggers 0ms early wake and enforces 180ms floor (got \(unanchoredWait))")

        let expiredRTTAmbient = Session.evaluateShortWait(
            beforeSample: staticSample,
            probeSample: nil,
            targetNormPt: nil,
            budgetMs: 350,
            elapsedSinceShotMs: 900,
            ambientMotionActive: true,
            isConditionalWait: false
        )
        try check(!expiredRTTAmbient.changedDuringRTT && expiredRTTAmbient.remainingMs == 180,
                  "ambientMotionActive enforces 180ms floor even when elapsedSinceShotMs >= budgetMs (got \(expiredRTTAmbient))")

        let smallBudgetAmbient = Session.evaluateShortWait(
            beforeSample: staticSample,
            probeSample: nil,
            targetNormPt: nil,
            budgetMs: 120,
            elapsedSinceShotMs: 500,
            ambientMotionActive: true,
            isConditionalWait: false
        )
        try check(smallBudgetAmbient.remainingMs == 120,
                  "ambient floor caps at min(budgetMs, 180) = 120ms (got \(smallBudgetAmbient.remainingMs))")

        // Localized dimmed->lit button WITH quiet outer screen (<0.08) wakes at 0ms
        let btnCenterNorm = CGPoint(x: 0.78, y: 0.22)
        let btnRect = CGRect(x: 242, y: 39, width: 16, height: 10)
        let dimmedCG = try makeImageWithLocalizedButton(buttonRect: btnRect, buttonLuma: 95)
        let litCG = try makeImageWithLocalizedButton(buttonRect: btnRect, buttonLuma: 205)
        let beforeBtnSample = try Picture.luma(dimmedCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
        let afterBtnSample = try Picture.luma(litCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
        let anchoredQuietWake = Session.evaluateShortWait(
            beforeSample: beforeBtnSample,
            probeSample: afterBtnSample,
            targetNormPt: btnCenterNorm,
            budgetMs: 600,
            elapsedSinceShotMs: 120,
            ambientMotionActive: false,
            isConditionalWait: false
        )
        try check(anchoredQuietWake.changedDuringRTT && anchoredQuietWake.remainingMs == 0,
                  "anchored local ROI change on quiet outer display triggers 0ms ready-wake (got \(anchoredQuietWake))")

        // Anchored local ROI change WHILE outer display is in heavy ambient motion (>= 0.08) MUST NOT wake at 0ms
        var heavyOuterPlusBtnSample = afterBtnSample
        for i in 0..<(heavyOuterPlusBtnSample.count / 5) {
            heavyOuterPlusBtnSample[i] = 220
        }
        let anchoredHeavyOuter = Session.evaluateShortWait(
            beforeSample: beforeBtnSample,
            probeSample: heavyOuterPlusBtnSample,
            targetNormPt: btnCenterNorm,
            budgetMs: 600,
            elapsedSinceShotMs: 500,
            ambientMotionActive: false,
            isConditionalWait: false
        )
        try check(!anchoredHeavyOuter.changedDuringRTT && anchoredHeavyOuter.ambientMotionDetected && anchoredHeavyOuter.remainingMs == 180,
                  "heavy outer ambient motion (>=0.08) blocks false local ready-wake and enforces 180ms floor (got \(anchoredHeavyOuter))")

        // 2. ActionFeedback.classifyProgressTier: .wait + .screen -> .dispatchedOnly, while .stroke/.drag/.text/non-nav .key stay .substantive
        let obsA = try makeObs(bundle: "com.apple.Safari", name: "Safari", windowTitle: "动画页", luma: 220)
        let obsB = try makeObs(bundle: "com.apple.Safari", name: "Safari", windowTitle: "动画页", luma: 120)
        let waitAction = Action(kind: .wait, ms: 350)
        let waitFB = ActionFeedback.compare(before: obsA, after: obsB, action: waitAction)
        try check(waitFB.evidence == .screen && waitFB.progressTier == .dispatchedOnly,
                  ".wait + .screen classifies as .dispatchedOnly (got ev=\(waitFB.evidence), tier=\(waitFB.progressTier))")

        let strokeAction = Action(kind: .stroke, points: [UnitPoint(200, 200), UnitPoint(400, 400)])
        let strokeFB = ActionFeedback.compare(before: obsA, after: obsB, action: strokeAction)
        try check(strokeFB.progressTier == .substantive,
                  ".stroke with visual change stays .substantive (got ev=\(strokeFB.evidence), tier=\(strokeFB.progressTier))")

        let dragAction = Action(kind: .drag, from: UnitPoint(200, 200), to: UnitPoint(400, 400))
        let dragFB = ActionFeedback.compare(before: obsA, after: obsB, action: dragAction)
        try check(dragFB.progressTier == .substantive,
                  ".drag with visual change stays .substantive (got ev=\(dragFB.evidence), tier=\(dragFB.progressTier))")

        let textAction = Action(kind: .text, text: "hello")
        let textFB = ActionFeedback.compare(before: obsA, after: obsB, action: textAction)
        try check(textFB.progressTier == .substantive,
                  ".text with screen change stays .substantive (got ev=\(textFB.evidence), tier=\(textFB.progressTier))")

        let nonNavKeyAction = Action(kind: .key, keys: ["A"])
        let nonNavKeyFB = ActionFeedback.compare(before: obsA, after: obsB, action: nonNavKeyAction)
        try check(nonNavKeyFB.evidence == .screen && nonNavKeyFB.progressTier == .substantive,
                  "non-nav .key + .screen stays .substantive (got ev=\(nonNavKeyFB.evidence), tier=\(nonNavKeyFB.progressTier))")

        let navKeyAction = Action(kind: .key, keys: ["TAB"])
        let navKeyFB = ActionFeedback.compare(before: obsA, after: obsB, action: navKeyAction)
        try check(navKeyFB.evidence == .screen && navKeyFB.progressTier == .controlOnly,
                  "nav-only .key (TAB) + .screen classifies as .controlOnly (got ev=\(navKeyFB.evidence), tier=\(navKeyFB.progressTier))")

        // 3. ProgressGuard: passive .screen .wait NEVER resets `same` or `ineffective`
        var spinGuard = ProgressGuard()
        let t0 = ContinuousClock.now
        let noopClick = Action(kind: .click, x: 500, y: 500, count: 1, button: "left")
        let unchangedClickFB = ActionFeedback.compare(before: obsA, after: obsA, action: noopClick)
        try spinGuard.before(noopClick, in: obsA, now: t0)
        _ = try spinGuard.accept(unchangedClickFB, before: obsA, action: noopClick, axTargetDisabled: false, progressTier: unchangedClickFB.progressTier, now: t0)
        try check(spinGuard.ineffective == 1, "baseline ineffective == 1 before passive wait")
        for i in 1...3 {
            let ti = t0 + .milliseconds(300 * i)
            try spinGuard.before(waitAction, in: obsA, now: ti)
            _ = try spinGuard.accept(waitFB, before: obsA, action: waitAction, progressTier: waitFB.progressTier, now: ti)
            try check(spinGuard.ineffective == 1,
                      "passive .screen .wait #\(i) must NOT reset ineffective (got \(spinGuard.ineffective))")
        }
        var blockedFourthWait = false
        do {
            try spinGuard.before(waitAction, in: obsA, now: t0 + .milliseconds(1200))
        } catch {
            blockedFourthWait = true
        }
        try check(blockedFourthWait, "4th consecutive passive-motion .wait is stopped by ProgressGuard.same repeatLimit")

        // 4. Per-spot cooldown exemption is capped at 1 EVEN across an intervening .wait
        var capGuard = ProgressGuard()
        let disabledClick = Action(kind: .click, x: 600, y: 400, count: 1, button: "left")
        let disabledPt = try disabledClick.target(in: obsA)!
        let disabledUnchanged = ActionFeedback.compare(before: obsA, after: obsA, action: disabledClick)

        try capGuard.before(disabledClick, in: obsA, now: t0)
        _ = try capGuard.accept(
            disabledUnchanged, before: obsA, action: disabledClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "刷新",
            axTargetDisabled: true, progressTier: disabledUnchanged.progressTier, now: t0
        )
        try check(capGuard.lastStepExemptedCooldown && capGuard.lastClickWasCooldownTransient &&
                  capGuard.hasExemptedCooldownSpot(at: disabledPt, in: obsA) && capGuard.ineffective == 0,
                  "1st disabled click receives 1-shot cooldown exemption")

        // Intervening .wait clears `lastStepExemptedCooldown` (no duplicate hint) while preserving `lastClickWasCooldownTransient` & spot cap
        try capGuard.before(waitAction, in: obsA, now: t0 + .milliseconds(300))
        _ = try capGuard.accept(waitFB, before: obsA, action: waitAction, progressTier: waitFB.progressTier, now: t0 + .milliseconds(300))
        try check(!capGuard.lastStepExemptedCooldown && capGuard.lastClickWasCooldownTransient &&
                  capGuard.hasExemptedCooldownSpot(at: disabledPt, in: obsA),
                  "intervening .wait clears lastStepExemptedCooldown while preserving per-spot cooldown cap")

        // 2nd disabled click at the same spot MUST NOT receive another cooldown exemption
        try capGuard.before(disabledClick, in: obsA, now: t0 + .milliseconds(600))
        _ = try capGuard.accept(
            disabledUnchanged, before: obsA, action: disabledClick,
            riskLevel: .low, targetRole: "AXButton", targetLabel: "刷新",
            axTargetDisabled: true, progressTier: disabledUnchanged.progressTier, now: t0 + .milliseconds(600)
        )
        try check(!capGuard.lastStepExemptedCooldown && !capGuard.lastClickWasCooldownTransient &&
                  capGuard.ineffective == 1 && capGuard.uselessRepeat(disabledClick, in: obsA),
                  "2nd disabled click at same spot after .wait gets zero exemption, increments ineffective, and marks spot stagnant")
    }
}
