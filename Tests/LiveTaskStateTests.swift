import Foundation

@MainActor enum LiveTaskStateTests {
    private static func request(_ decision: LiveDecision, _ text: String = "接着处理") -> LiveRequest {
        LiveRequest(epoch: 7, utterance: text, decision: decision, callID: UUID().uuidString, anchor: .init())
    }

    static func run() throws {
        try reports()
        try lifecycle()
        try intent()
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
        var fresh = CompletionTracker()
        fresh.observed(Action(kind: .click), evidence: .loading)
        try check(fresh.assess(claim, wholeGoal: true) != .accept, "loading must settle")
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
        let delegated = LiveRequest(id:direct.id, epoch:direct.epoch, utterance:direct.utterance,
            decision:.init(kind:.delegate, text:"展开后选择目标项", detail:.dense), callID:"follow", anchor:.init())
        state.adopt(delegated)
        try check(state.current?.goal == delegated.decision.text, "accepted handoff replaces the first click hint")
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
}
