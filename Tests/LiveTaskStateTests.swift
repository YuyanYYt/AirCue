import Foundation

@MainActor enum LiveTaskStateTests {
    private static func request(_ decision: LiveDecision, _ text: String = "接着处理") -> LiveRequest {
        LiveRequest(epoch: 7, utterance: text, decision: decision, callID: UUID().uuidString, anchor: .init())
    }

    static func run() async throws {
        try reports()
        try lifecycle()
        try intent()
        try queueAndCompatibility()
        try await adviceAndInterruption()
        try await postActionOwnership()
        print("PASS Live goal evidence, resume, reporting, handoff, exact query and stale owner isolation")
    }

    private static func reports() throws {
        let old = try Core.parse(#"{"kind":"done","summary":"已处理素材，仍在编辑"}"#)
        let progress = try Core.parse(#"{"kind":"done","summary":"已准备","completion":"progress","remaining":"核对合成结果"}"#)
        let changed = try Core.parse(#"{"kind":"replan","summary":"入口不可用","remaining":"寻找另一个入口"}"#)
        let claim = try Core.parse(#"{"kind":"done","completion":"verified","evidence":"编辑区显示完整排版与预期段落","summary":"已排版。"}"#)
        let contradictory = try Core.parse(#"{"kind":"done","completion":"verified","evidence":"部分条目可见","remaining":"第二页","summary":"完成"}"#)
        var checkGoal = CompletionTracker()
        try check(checkGoal.assess(old, wholeGoal: false) == .accept, "legacy simple task stays compatible")
        checkGoal.observed(Action(kind: .drag), evidence: .focus)
        checkGoal.observed(Action(kind: .key, keys: ["CMD","B"]), evidence: .screen)
        checkGoal.observed(Action(kind: .key, keys: ["CMD","B"]), evidence: .screen)
        try check(checkGoal.assess(old, wholeGoal: true) != .accept, "dispatch and a summary alone are not a finished edit")
        try check(checkGoal.assess(progress, wholeGoal: true) != .accept, "preserve partial result")
        try check(checkGoal.assess(contradictory, wholeGoal: true) == .unresolved, "bounded ambiguous terminal reports")
        checkGoal.observed(Action(kind: .click), evidence: .controls)
        try check(checkGoal.assess(claim, wholeGoal: true) == .accept, "concrete evidence uses existing frame")
        try check(changed.completion == .replan && checkGoal.assess(changed, wholeGoal: false) != .accept,
                  "replanning never masquerades as success")
        // 1-step .verified on .focus / .focusReady / .background when wholeGoal == false must be accepted
        for ev in [ActionFeedback.Evidence.focus, .focusReady, .background] {
            var oneStep = CompletionTracker()
            oneStep.observed(Action(kind: .click), evidence: ev)
            try check(oneStep.assess(claim, wholeGoal: false) == .accept,
                      "1-step verified claim with \(ev.rawValue) is accepted when wholeGoal == false")
        }
        // Alternating click -> progress must NOT reset stalledReports and bypass the 3-strike unresolved limit
        var osc = CompletionTracker()
        osc.observed(Action(kind: .click), evidence: .controls)
        try check(osc.assess(progress, wholeGoal: false) != .unresolved, "1st progress reconsiders")
        osc.observed(Action(kind: .click), evidence: .controls)
        try check(osc.assess(progress, wholeGoal: false) != .unresolved, "2nd progress reconsiders")
        osc.observed(Action(kind: .click), evidence: .controls)
        try check(osc.assess(progress, wholeGoal: false) == .unresolved, "3rd progress after click hits unresolved")

        var fresh = CompletionTracker()
        fresh.observed(Action(kind: .activate), evidence: .window)
        try check(fresh.effects == 1 && fresh.inAppEffects == 0,
                  "activate increments total effects without counting as in-app execution")
        fresh.observed(Action(kind: .click), evidence: .loading)
        try check(fresh.effects == 2 && fresh.inAppEffects == 1,
                  "in-app actions increment both effects and inAppEffects")
        try check(fresh.assess(claim, wholeGoal: true) != .accept, "loading must settle")
        try check(fresh.assess(claim, wholeGoal: false) != .accept, "loading still settles on 1-step goal")
        try check(fresh.assess(claim, wholeGoal: true) != .accept, "repeating the claim is not a new observation")
        fresh.reobserved()
        try check(fresh.assess(claim, wholeGoal: true) == .accept, "another observation can confirm")
        try rejects("unrecognized completion value") {
            _ = try Core.parse(#"{"kind":"done","completion":"yes","summary":"ok"}"#)
        }
    }

    private static func lifecycle() throws {
        var state = LiveTaskState()
        let original = request(.init(kind: .delegate, text: "整理当前文档并核对版式"), "用这个文档")
        state.begin(original)
        state.dispatched(Action(kind: .click), observed: "焦点变化", owner: original.id, step: 1)
        state.progress("核对版式", owner: original.id)
        let resume = request(.init(kind: .resume, text: ""))
        try check(state.resume(resume) == nil && state.current?.phase == .running, "do not duplicate active goal")
        state.pause()
        state.finish(owner: original.id, state: .stopped, result: "paused", steps: 1)
        guard let resumed = state.resume(resume) else { throw Failure.failed("resume checkpoint") }
        try check(resumed.executionGoal == original.decision.text && resumed.hint.contains("焦点变化")
                  && resumed.hint.contains("核对版式") && resumed.canAcceptJob, "resume retains facts with a new receipt")
        state.begin(resumed)
        state.finish(owner: original.id, state: .completed, result: "old", steps: 1)
        try check(state.current?.phase == .running && state.current?.id == resume.id, "ignore superseded completion")
        state.finish(owner: resume.id, state: .completed, result: "排版正常", steps: 2)
        try check(state.resume(resume) == nil && state.status(queued: 0).contains("排版正常"),
                  "completed goal cannot be replayed")
        state.begin(original)
        state.finish(owner: original.id, state: .question, result: "选哪项？", steps: 1)
        try check(state.resume(resume) != nil, "unfinished goal is recoverable")
        state.cancel()
        try check(state.resume(resume) == nil, "cancelled goal cannot auto-resume")
        let direct = request(.init(kind: .click, text: "展开"), "定位选项")
        state.begin(direct)
        let followUpPerform = LiveRequest(id: direct.id, epoch: direct.epoch, utterance: direct.utterance,
            decision: .init(kind: .perform, text: "往下滑看看", query: "剧集", detail: .compare, scope: .page,
                            operation: Action(kind: .scroll, x: 500, y: 500, dy: -240)),
            callID: "follow-perf", anchor: .init())
        state.adopt(followUpPerform)
        try check(state.current?.goal == direct.executionGoal && state.current?.detail == .compare &&
                  state.current?.scope == .page && state.current?.query == "剧集",
                  "follow-up perform sub-step preserves parent overarching user goal while adopting metadata")
        let delegated = LiveRequest(id:direct.id, epoch:direct.epoch, utterance:direct.utterance,
            decision:.init(kind:.delegate, text:"展开后选择目标项", detail:.dense), callID:"follow", anchor:.init())
        state.adopt(delegated)
        try check(state.current?.goal == delegated.decision.text && state.current?.detail == .dense,
                  "accepted handoff replaces the first click hint and preserves detail")

        // Explicit steer / correct replacements must NOT archive the replaced resumable checkpoint into suspended
        var corrected = LiveTaskState()
        let abandoned = request(.init(kind: .delegate, text: "找旧电影", relation: .new), "找旧电影")
        corrected.begin(abandoned, target: AppTarget(id: "test.video", name: "视频", path: URL(fileURLWithPath: "/Applications/Video.app")))
        corrected.finish(owner: abandoned.id, state: .question, result: "选哪部？", steps: 1)
        let steerReplace = request(.init(kind: .steer, text: "改找新电影", relation: .correct), "不对，找新电影")
        corrected.begin(steerReplace)
        try check(corrected.suspended == nil, "explicit steer/correct replacement does not archive replaced checkpoint into suspended")
        corrected.finish(owner: steerReplace.id, state: .completed, result: "已找到", steps: 1)
        try check(corrected.resume(resume) == nil, "replaced checkpoint cannot resurrect on later resume")

        var correctRelation = LiveTaskState()
        correctRelation.begin(abandoned)
        correctRelation.pause()
        correctRelation.finish(owner: abandoned.id, state: .stopped, result: "paused", steps: 1)
        let delegateCorrect = request(.init(kind: .delegate, text: "换成另一个", relation: .correct), "换成另一个")
        correctRelation.begin(delegateCorrect)
        try check(correctRelation.suspended == nil, "delegate with relation=.correct does not archive replaced checkpoint into suspended")

        // Preserving paused checkpoint across subsequent click/perform/new runs and brief TTL
        var preserved = LiveTaskState()
        let appTarget = AppTarget(id: "test.editor", name: "文档", path: URL(fileURLWithPath: "/Applications/Doc.app"))
        let pausedJob = request(.init(kind: .delegate, text: "整理排版", site: "docs.example", query: "模板",
                                      detail: .compare, scope: .page, relation: .new), "帮我整理排版")
        let t0 = Date()
        preserved.begin(pausedJob, target: appTarget, now: t0)
        preserved.pause()
        preserved.finish(owner: pausedJob.id, state: .stopped, result: "paused", steps: 2, now: t0)
        let quickClick = request(.init(kind: .click, text: "关闭弹窗", point: UnitPoint(50, 50)))
        preserved.begin(quickClick, now: t0.addingTimeInterval(5))
        preserved.finish(owner: quickClick.id, state: .completed, result: "已关闭", steps: 1, now: t0.addingTimeInterval(6))
        let quickNew = request(.init(kind: .delegate, text: "查看时间", relation: .new))
        preserved.begin(quickNew, now: t0.addingTimeInterval(10))
        preserved.finish(owner: quickNew.id, state: .completed, result: "10:00", steps: 1, now: t0.addingTimeInterval(11))
        guard let recovered = preserved.resume(resume, now: t0.addingTimeInterval(20)) else {
            throw Failure.failed("paused checkpoint was lost after subsequent click/.new")
        }
        try check(recovered.resumeFrom?.id == pausedJob.id &&
                  recovered.resumeFrom?.detail == .compare &&
                  recovered.resumeFrom?.scope == .page &&
                  recovered.resumeFrom?.site == "docs.example" &&
                  recovered.resumeFrom?.query == "模板" &&
                  recovered.resumeFrom?.targetBundle == appTarget.id &&
                  recovered.resumeFrom?.targetName == appTarget.name,
                  "resume recovers paused checkpoint and all metadata after intermediate runs")
        try check(preserved.resume(resume, now: t0.addingTimeInterval(ConversationWorkingMemory.sessionIdleTTL + 1)) == nil,
                  "paused checkpoint expires cleanly after WorkingMemory TTL")
        preserved.cancel()
        try check(preserved.resume(resume, now: t0.addingTimeInterval(20)) == nil,
                  "cancel clears both current and suspended checkpoints")
    }

    private static func intent() throws {
        for kind in [LiveDecision.Kind.status, .resume, .pause] {
            try check(LiveDecision.decode("{}", function:kind.rawValue)?.kind == kind, "control tool decode")
            try check(LiveDecision.decode(#"{"goal":"another task"}"#, function:kind.rawValue) == nil,
                      "control cannot supply a new instruction")
        }
        let app = AppTarget(id:"test.music", name:"乐音", path:URL(fileURLWithPath:"/Applications/MusicTest.app"))
        let goal = LiveDecision(kind:.steer, text:"在乐音中搜索晨风", query:"晨风", scope:.app, relation:.correct)
        let job = request(goal, "找一下陈峰")
        try check(job.nativeSearch(in:app, selected:app)?.query == "晨风" &&
                  job.executionGoal == goal.text && job.hint.contains("陈峰"), "model correction wins, source retained")
        for scope in [ModelSearchScope.web, .navigate, .page] {
            var web = goal
            web.scope = scope
            try check(request(web).nativeSearch(in:app, selected:app) == nil, "no native hijack of a browser search")
        }
        let raw = request(.init(kind:.delegate, text:"搜索样本", needsIntentReview:true), "疑似听错")
        try check(raw.nativeSearch(in:app, selected:app) == nil && raw.executionGoal == "疑似听错", "no guessing on recovery")
    }

    private static func queueAndCompatibility() throws {
        var state = LiveTaskState()
        let original = request(.init(kind:.delegate, text:"排版"), "把这些段落排一下")
        state.begin(original)
        state.dispatched(Action(kind:.click), observed:"已选中", owner:original.id, step:1)
        state.progress("核对标题", owner:original.id)
        let more = state.continuing(request(.init(kind:.steer, text:"排版并统一字号", relation:.followUp), "字号也统一"))
        try check(more.executionGoal == "排版并统一字号" && more.hint.contains("已选中") &&
                  more.hint.contains("核对标题"), "follow-up takes latest goal plus prior checkpoint")
        state.begin(more)
        try check(state.current?.original.contains("字号也统一") == true && state.current?.receipts.count == 1,
                  "follow-up preserves facts and actual words")
        var followState = LiveTaskState()
        let firstApp = AppTarget(id: "test.first", name: "首选应用", path: URL(fileURLWithPath: "/Applications/First.app"))
        let firstJob = request(.init(kind: .delegate, text: "打开首选应用", relation: .new), "打开首选应用")
        followState.begin(firstJob, target: firstApp)
        followState.finish(owner: firstJob.id, state: .completed, result: "已打开", steps: 1, effects: 1, inAppEffects: 0, wasLaunchOnly: true)
        let followReq = followState.continuing(request(.init(kind: .delegate, text: "接着点下一步", relation: .followUp, strategy: .direct), "接着点下一步"))
        try check(followReq.resumeFrom?.targetBundle == firstApp.id && !LiveTaskState.isDisputedContinuation(followReq),
                  "followUp after pure app launch carries targetBundle without triggering disputed continuation")

        // Normal multi-turn followUp after real in-app work must NOT trigger disputedContinuation
        var normalSeq = LiveTaskState()
        let searchJob = request(.init(kind: .delegate, text: "搜索柯南", relation: .new, strategy: .direct), "搜柯南")
        normalSeq.begin(searchJob, target: firstApp)
        normalSeq.dispatched(Action(kind: .click), observed: "已搜索", owner: searchJob.id, step: 1)
        normalSeq.finish(owner: searchJob.id, state: .completed, result: "已搜索柯南", steps: 1)
        let nextEp = normalSeq.continuing(request(.init(kind: .delegate, text: "点击第183集", relation: .followUp, strategy: .direct), "再点第183集"))
        try check(!LiveTaskState.isDisputedContinuation(nextEp),
                  "normal sequential followUp after in-app effect is NOT disputed")

        // Complex task ending with 0 in-app effects (activate only) -> followUp IS disputed & status discloses 0 in-app effects
        var zeroInApp = LiveTaskState()
        let montage = request(.init(kind: .delegate, text: "剪个视频", relation: .new, strategy: .parallel), "剪个视频吧")
        zeroInApp.begin(montage, target: firstApp, complex: true)
        zeroInApp.dispatched(Action(kind: .activate), observed: "已切换窗口", owner: montage.id, step: 1)
        zeroInApp.finish(owner: montage.id, state: .completed, result: "已打开编辑界面", steps: 2)
        try check(zeroInApp.status(queued: 0).contains("未在应用内执行操作即结束") &&
                  zeroInApp.status(queued: 0).contains("已打开编辑界面"),
                  "completed status discloses zero in-app effects while preserving summary")
        let pushback = zeroInApp.continuing(request(.init(kind: .delegate, text: "开始剪辑", relation: .followUp, strategy: .parallel), "开始吧"))
        try check(LiveTaskState.isDisputedContinuation(pushback) &&
                  pushback.hint.contains("应用内操作 0 次") &&
                  pushback.hint.contains("严禁直接复述"),
                  "followUp after 0-in-app-effect non-launch completion triggers disputed framing")

        // job_result JSON exposes real effects & in_app_effects
        if let packet = montage.receipt(state: .completed, outcome: "已打开编辑界面", steps: 2, background: true, effects: 1, inAppEffects: 0),
           let item = packet["item"] as? [String: Any],
           let content = (item["content"] as? [[String: Any]])?.first,
           let text = content["text"] as? String {
            try check(text.contains("\"effects\":1") && text.contains("\"in_app_effects\":0"),
                      "job_result includes real effects and in_app_effects counts")
        } else {
            throw Failure.failed("expected background receipt packet")
        }

        // WorkingMemory coalesces repeated 0-in-app-effect completed loops and pins substantive raw utterance
        let mem = ConversationWorkingMemory()
        mem.startNewSession()
        mem.recordTurn(goal: "在软件中创建项目并打开编辑界面", appName: "剪辑", appBundle: "test.edit",
                       delivered: [], state: .completed, outcome: "已打开编辑界面",
                       inAppEffects: 0, rawUtterance: "剪个视频吧，我想用蒙太奇手法")
        mem.recordTurn(goal: "在软件中创建项目并打开编辑界面", appName: "剪辑", appBundle: "test.edit",
                       delivered: [], state: .completed, outcome: "已打开编辑界面",
                       inAppEffects: 0, rawUtterance: "开始吧", isDisputed: true)
        try check(mem.recentTurns.count == 1 &&
                  mem.macroObjective.contains("蒙太奇") &&
                  mem.contextLines().joined(separator: "\n").contains("未执行桌面操作"),
                  "WorkingMemory coalesces 0-effect completed loops, labels them honestly, and pins substantive user utterance")

        let different = state.continuing(request(.init(kind:.delegate, text:"查资料", relation:.new)))
        try check(different.resumeFrom == nil, "independent goals have no borrowed progress")
        let oldJSON = LiveDecision.decode(#"{"kind":"answer_user","text":"蓝色"}"#)!
        let oldTool = LiveDecision.decode(#"{"text":"蓝色"}"#, function:"answer_user")!
        let status = request(.init(kind:.status, text:""))
        for phase in [RunState.running, .completed] {
            if phase == .completed { state.finish(owner:more.id, state:phase, result:"处理成功", steps:2) }
            for answer in [oldJSON, oldTool, LiveDecision(kind:.answer, text:"蓝色", topic:.independent)] {
                try check(request(answer).reply(in:state, queued:0) == "蓝色", "legacy question remains answerable")
            }
            try check(status.reply(in:state, queued:0) == state.status(queued:0) &&
                request(.init(kind:.answer,text:"虚构的进度",topic:.status)).reply(in:state,queued:0) == state.status(queued:0),
                "status is resolved locally")
        }
        for kind in [LiveDecision.Kind.pause, .resume, .status] {
            for raw in ["null", "{}", #"{"unused":null}"#] {
                try check(LiveDecision.decode(raw, function:kind.rawValue)?.kind == kind, "nullable control tool")
            }
            try check(LiveDecision.decode(#"{"goal":"another"}"#, function:kind.rawValue) == nil, "no argument injection")
        }
        let valid = try Core.parse(#"{"kind":"done","summary":"成功","completion":"verified","remaining":"","evidence":"已显示结果"}"#)
        try check(valid.remaining == "" && valid.completion == .verified, "Rust accepts empty optional result field")
        try check(try Core.parse(#"{"kind":"ask","question":"选哪个？","decision_required":true}"#).decision_required == true,
                  "a genuine choice is marked explicitly")
        var queue = LiveTaskQueue()
        let click = request(.init(kind:.click,text:"旧位置",point:UnitPoint(10,20)))
        try check(queue.enqueue(different,replacing:false) && queue.enqueue(click,replacing:false), "enqueue")
        queue.pause()
        try check(queue.discardDirectActions().map(\.id) == [click.id] && queue.count == 1 &&
                  queue.next() == nil, "pause keeps unrelated task frozen and retires old coordinates")
        let resume = request(.init(kind:.resume, text:""))
        try check(queue.enqueue(resume,replacing:false) && queue.next()?.id == resume.id &&
            queue.next()?.id == different.id && queue.next() == nil, "resume only once before queue")

        // Queue pause UX traps: .new must not freeze, and .click/.perform must not unfreeze unrelated frozen tasks
        var uxQueue = LiveTaskQueue()
        let bg = request(.init(kind: .delegate, text: "后台长任务", relation: .new))
        let freshNew = request(.init(kind: .delegate, text: "新独立任务", relation: .new))
        let quickTap = request(.init(kind: .click, text: "确认", point: UnitPoint(100, 100)))
        let quickPerform = request(.init(kind: .perform, text: "下滑",
                                         operation: Action(kind: .scroll, x: 500, y: 500, dy: -200)))
        try check(uxQueue.enqueue(bg, replacing: false), "enqueue bg")
        uxQueue.pause()
        try check(uxQueue.paused && uxQueue.hasPaused && uxQueue.next() == nil, "bg frozen")
        try check(uxQueue.enqueue(quickTap, replacing: false) && uxQueue.enqueue(quickPerform, replacing: false), "enqueue direct")
        try check(uxQueue.next()?.id == quickTap.id && uxQueue.next()?.id == quickPerform.id && uxQueue.next() == nil,
                  "direct click/perform run immediately without unpausing frozen bg")
        try check(uxQueue.hasPaused && uxQueue.paused, "bg stays paused after direct actions")
        try check(uxQueue.enqueue(freshNew, replacing: false) && !uxQueue.paused &&
                  uxQueue.next()?.id == freshNew.id && uxQueue.next() == nil && uxQueue.hasPaused,
                  "delegate(relation: .new) runs immediately without freezing while paused bg remains frozen")
        try check(uxQueue.enqueue(quickPerform, replacing: false) &&
                  uxQueue.discardDirectActions().map(\.id) == [quickPerform.id],
                  "discardDirectActions retires both click and perform")
        uxQueue.resume()
        try check(!uxQueue.hasPaused && uxQueue.next()?.id == bg.id, "explicit resume unfreezes bg")
    }

    private static func adviceAndInterruption() async throws {
        let version = AdvisoryPhase.Version(owner: UUID(), generation: 0, progress: 1)
        let frame = try Practice().render()
        guard let phase = AdvisoryPhase(frame, version: version) else { throw Failure.failed("phase") }
        try check(phase.matches(frame,version:version) &&
                  !phase.matches(frame,version:.init(owner:version.owner,generation:1,progress:1)) &&
                  !phase.matches(frame,version:.init(owner:version.owner,generation:0,progress:2)) &&
                  !phase.matches(frame,version:.init(owner:UUID(),generation:0,progress:1)), "stale advisory epoch")
        var hidden = frame
        hidden.limitedSharing = true
        try check(!phase.matches(hidden,version:version) && AdvisoryPhase(hidden,version:version) == nil,
                  "unshared frame is never sent to the advisor")
        let bad = DirectorJSONExtractor.parseAdvice(#"{"verdict":"unknown","nextSteps":["try"]}"#)
        try check(bad == nil, "a suggestion never implies an executable verdict")
        let completeAdvice = DirectorJSONExtractor.parseAdvice(#"{"verdict":"complete","summary":"当前画面已完整呈现目标结果"}"#)
        try check(completeAdvice == .complete(summary: "当前画面已完整呈现目标结果"),
                  "DirectorJSONExtractor parses unbiased complete verdict")
        let completeJob = LiveAdvisory(phase: phase)
        completeJob.start { completeAdvice }
        for _ in 0..<100 where !completeJob.ready { try await Task.sleep(for: .milliseconds(2)) }
        try check(completeJob.takeExecuteIfReady() == nil && !completeJob.consumed,
                  "takeExecuteIfReady never consumes a finished .complete advisory")
        let preservedComplete = await completeJob.take(wait: false)
        try check(preservedComplete == completeAdvice,
                  "terminal handler can still consume preserved .complete advisory")
        let job = LiveAdvisory(phase:phase)
        let advice = DirectorAdvice.execute(strategy:"核实状态", nextSteps:["检查"], preferShortcuts:false)
        job.start { advice }
        let unavailable = await job.take(wait:false)
        let first = await job.take(wait:true)
        let duplicate = await job.take(wait:true)
        try check(unavailable == nil && first == advice && duplicate == nil, "nonblocking and single use advisory")
        let expired = LiveAdvisory(phase:phase,budget:.milliseconds(8))
        expired.start { try? await Task.sleep(for:.seconds(5)); return advice }
        let late = await expired.take(wait:true)
        try check(late == nil && expired.expired && expired.consumed, "one deadline closes a stalled advisor")
        let gate = LiveDispatchGate()
        try LiveDispatchGate.$current.withValue(gate) {
            let generation = gate.generation
            try LiveDispatchGate.checkDrag(since:generation)
            gate.pause()
            try rejects("do not hold mouse down across a pause") { try LiveDispatchGate.checkDrag(since:generation) }
            gate.resume()
            try rejects("old drag cannot resume after brief pause") { try LiveDispatchGate.checkDrag(since:generation) }
            try LiveDispatchGate.checkDrag(since:gate.generation)
            gate.cancel()
            try check(!LiveDispatchGate.mayCommit,"cancelled AX side effects")
        }

        // Pausing LiveDispatchGate mid-glide rejects moveSystem with TargetMoved.beforeDispatch
        let glideGate = LiveDispatchGate()
        let exec = InputExecutor(isolated: false, virtualInput: VirtualInput(cgPoster: { _ in true }, transport: { _ in noErr }))
        try LiveDispatchGate.$current.withValue(glideGate) {
            glideGate.pause()
            do {
                try exec.moveSystem(frame.bounds.center, frame: frame)
                throw Failure.failed("expected TargetMoved.beforeDispatch when gate is paused during moveSystem")
            } catch TargetMoved.beforeDispatch {}
        }
    }

    private static func postActionOwnership() async throws {
        let pointer = HeldInputState()
        let firstPress = pointer.recordMouseDown(.left, at:.zero)
        try check(pointer.takePress(.left,owner:firstPress) && !pointer.takePress(.left,owner:firstPress),
                  "release each mouse press at most once")
        let other = pointer.recordMouseDown(.left,at:.zero)
        try check(!pointer.takePress(.left,owner:firstPress) && pointer.hasHeldMouseButton &&
                  pointer.takePress(.left,owner:other), "previous task cannot release a new press")
        let gate = LiveDispatchGate()
        let sleeper = Task {
            try await LiveDispatchGate.$current.withValue(gate) {
                try await LiveDispatchGate.hold(milliseconds: 1500)
            }
        }
        try await Task.sleep(for: .milliseconds(24))
        gate.pause()
        do { try await sleeper.value; throw Failure.failed("paused long press reached full duration") }
        catch is LiveDispatchGate.InterruptedDrag {}
        let done = Action(kind:.done, summary:"完成", completion:.verified,evidence:"已显示")
        let click = Action(kind:.click,x:21,y:90)
        let scroll = Action(kind:.scroll,x:100,y:400,dy:150)
        try check(CompletionTracker.pending(after:[click,scroll,done]) == [scroll],
                  "a batched terminal claim never verifies an action in that batch")
        var task = LiveTaskState()
        let job = request(.init(kind:.delegate,text:"处理"))
        task.begin(job)
        task.pending(click,owner:job.id,step:1)
        task.dispatched(click,observed:"控件变化",owner:job.id,step:1)
        try check(task.current?.receipts.count == 1 && task.current?.pendingStep == nil,
                  "post-action frame replaces the in-flight record")
        task.pending(scroll,owner:job.id,step:2)
        try check(task.current?.receipts.last?.contains("[UNSETTLED]") == true &&
                  task.current?.context.contains("[UNSETTLED]") == true,
                  "pending emits [UNSETTLED] in both receipt and checkpoint context")
        task.clearPending(owner: UUID(), step: 2)
        task.clearPending(owner: job.id, step: 99)
        try check(task.current?.pendingStep == 2 && task.current?.receipts.count == 2,
                  "clearPending only clears matching owner and step")
        task.pause()
        task.finish(owner:job.id,state:.stopped,result:"暂停",steps:2)
        let resumed = task.resume(request(.init(kind:.resume,text:"")))
        try check(resumed?.resumeFrom?.receipts.count == 2 &&
                  resumed?.hint.contains("结果待核实") == true &&
                  resumed?.hint.contains("[UNSETTLED]") == true,
                  "interruption between dispatch and feedback retains the pending [UNSETTLED] effect")
        var rollbackTask = LiveTaskState()
        let rbJob = request(.init(kind: .delegate, text: "取消前检查"))
        rollbackTask.begin(rbJob)
        rollbackTask.pending(click, owner: rbJob.id, step: 1)
        rollbackTask.clearPending(owner: rbJob.id, step: 1)
        try check(rollbackTask.current?.pendingStep == nil &&
                  rollbackTask.current?.receipts.isEmpty == true &&
                  rollbackTask.current?.effectCount == 0,
                  "clearPending rolls back exact pre-dispatch pending receipt")
        let finish = LiveDecision(kind:.finish,text:"已选定",evidence:"目标行被选中")
        try check(!LiveClickReview.canFinish(finish,evidence:.focus,refreshed:false,multiStep:false) &&
                  !LiveClickReview.canFinish(finish,evidence:.loading,refreshed:false,multiStep:true) &&
                  !LiveClickReview.canFinish(finish,evidence:.loading,refreshed:true,multiStep:true) &&
                  LiveClickReview.canFinish(finish,evidence:.controls,refreshed:false,multiStep:true) &&
                  LiveClickReview.canFinish(finish,evidence:.controls,refreshed:true,multiStep:true) &&
                  !LiveClickReview.canFinish(.init(kind:.finish,text:"完成"),evidence:.controls,refreshed:false,multiStep:true),
                  "focus and still-loading frames are not completion and complex goals need evidence")
    }
}
