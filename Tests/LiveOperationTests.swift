import Foundation

@MainActor enum LiveOperationTests {
    private typealias Event = [String: Any]
    private static let tool = "perform_action"
    private static let scroll = #"{"goal":"翻页后查找文字","kind":"scroll","x":400,"y":800,"dx":0,"dy":-320}"#
    private static let shortcut = #"{"goal":"打开查找框","kind":"key","keys":["command","f"]}"#

    static func run() async throws {
        try schema()
        try decoding()
        try await followUp()
        try repeatedActions()
        print("PASS Live operations, action schemas, review ownership and duplicate prevention")
    }

    private static func schema() throws {
        func advertised(_ guide: Bool, _ route: WebRTCRoute) -> [Event] {
            let config = WebRTCReservationPool.sessionConfig(guideMode:guide, voiceReply:false, apps:[], route:route)
            return (config["tools"] as? [Event] ?? []).filter { $0["name"] as? String == tool }
        }
        let tools = advertised(false, .liveTools)
        guard tools.count == 1, let parameters = tools.first?["parameters"] as? Event,
              let fields = parameters["properties"] as? Event, let kind = fields["kind"] as? Event,
              let names = kind["enum"] as? [String] else { throw Failure.failed("missing perform_action schema") }
        try check(Set(names) == ["scroll","drag","key","text","search","activate","close"] &&
                  Set(parameters["required"] as? [String] ?? []) == ["goal","kind"] &&
                  parameters["additionalProperties"] as? Bool == false, "only scoped direct actions are advertised")
        try check(advertised(true, .liveTools).isEmpty && advertised(false, .liveJSON).isEmpty &&
                  advertised(false, .sharingOff).isEmpty, "direct operations require visual tools and execution mode")
        try check(LiveDecision.decode(scroll) == nil &&
                  LiveDecision.decode(#"{"kind":"perform_action","goal":"切换","app":"便签"}"#) == nil,
                  "plain JSON cannot request a direct action")
    }

    private static func decoding() throws {
        let valid: [(String, Action)] = [
            (#"{"goal":"移动卡片","kind":"drag","x":0,"y":80,"to_x":1000,"to_y":940,"duration_ms":280}"#,
             Action(kind:.drag, from:UnitPoint(0,80), to:UnitPoint(1000,940), duration_ms:280)),
            (#"{"goal":"逐字录入","kind":"text","text":"一 二  三","app":null}"#, Action(kind:.text, text:"一 二  三")),
            (#"{"goal":"访问档案站","kind":"search","text":"archive.example","scope":"navigate"}"#,
             Action(kind:.search, text:"archive.example", scope:.navigate)),
            (#"{"goal":"切换到便签","kind":"activate","app":"便签"}"#, Action(kind:.activate, app:"便签")),
            (#"{"goal":"关闭当前窗口","kind":"close","close_target":"window","app":"音乐"}"#, Action(kind:.close, app:"音乐", close_target:"window"))
        ]
        for (raw, expected) in valid {
            guard let decision = LiveDecision.decode(raw, function:tool) else {
                throw Failure.failed("rejected valid \(expected.kind.rawValue)")
            }
            try check(decision.kind == .perform && decision.operation == expected && decision.isDirect &&
                      decision.proposedTap == nil, "operation payload for \(expected.kind.rawValue)")
            try check(LiveClickReview.interpret(decision, loading:false, waited:false) == .perform &&
                      LiveClickReview.interpret(decision, loading:true, waited:false) == .fallback,
                      "loading must not issue the next operation")
            if expected.kind == .search {
                let plan = try ModelSearchPlan(action:expected, inBrowser:true)
                try check(decision.query == expected.text && decision.scope == .navigate &&
                          plan.destinationHost == "archive.example", "navigation preserves the model's exact destination")
                try rejects("web scope cannot dispatch to a native app") {
                    _ = try ModelSearchPlan(action:expected, inBrowser:false)
                }
            }
        }
        let invalid = [
            #"{"kind":"text","text":"无目标"}"#,
            #"{"goal":"  ","kind":"activate","app":"桌面"}"#,
            #"{"goal":"A","kind":"scroll","x":false,"y":20,"dy":100}"#,
            #"{"goal":"A","kind":"scroll","x":40.5,"y":20,"dy":100}"#,
            #"{"goal":"A","kind":"scroll","x":20,"y":20,"dy":-2401}"#,
            #"{"goal":"A","kind":"scroll","x":20,"y":20,"dy":0,"dx":0}"#,
            #"{"goal":"A","kind":"drag","x":20,"y":20,"to_x":1001,"to_y":400}"#,
            #"{"goal":"A","kind":"drag","x":20,"y":20,"to_x":30,"to_y":70,"duration_ms":59}"#,
            #"{"goal":"A","kind":"drag","x":20,"y":20,"to_x":"30","to_y":70}"#,
            #"{"goal":"A","kind":"key","keys":"CMD+F"}"#,
            #"{"goal":"A","kind":"key","keys":[]}"#,
            #"{"goal":"A","kind":"text","text":"one","\u0074ext":"two"}"#,
            #"{"goal":"A","kind":"text","text":"one","keys":["RETURN"]}"#,
            #"{"goal":"A","kind":"text","text":"one","approve":true}"#,
            #"{"goal":"A","kind":"text","text":"access_token=fixture"}"#,
            #"{"goal":"A","kind":"search","text":"民歌"}"#,
            #"{"goal":"A","kind":"search","text":"民歌","scope":"unknown"}"#,
            #"{"goal":"A","kind":"activate","app":"file:///tmp/example"}"#,
            #"{"goal":"A","kind":"mouse_down","x":12,"y":34}"#,
            #"{"goal":"A","kind":"click_element","id":3}"#,
            #"{"goal":"A","kind":"close","close_target":"all"}"#,
            #"{"goal":"A","kind":"close"}"#,
            #"{"goal":"A","kind":"key","keys":["CMD","W"]}"#,
            #"{"goal":"A","kind":"key","keys":["CMD","Q"]}"#
        ]
        for (index, raw) in invalid.enumerated() {
            try check(LiveDecision.decode(raw, function:tool) == nil, "invalid operation \(index) accepted")
        }
    }

    private static func followUp() async throws {
        let router = LiveTurnRouter()
        defer { router.reset() }
        var initial = [LiveRequest]()
        var rejected = [LiveRequest]()
        router.onRequest = { initial.append($0) }
        router.onRejectedFollowUp = { rejected.append($0) }
        func reply(_ id: String, _ name: String, _ args: String) {
            let response = "response-" + id
            router.ingest(["type":"response.created", "response":["id":response]])
            let item: Event = ["type":"function_call", "status":"completed", "call_id":id,
                               "name":name, "arguments":args]
            let result: Event = ["id":response, "status":"completed", "output":[item]]
            router.ingest(["type":"response.done", "response":result])
        }
        func begin(_ id: String) throws -> LiveRequest {
            let voice = "voice-" + id
            router.ingest(["type":"input_audio_buffer.speech_started", "item_id":voice])
            router.ingest(["type":"input_audio_buffer.speech_stopped", "item_id":voice])
            router.ingest(["type":"conversation.item.input_audio_transcription.completed",
                           "item_id":voice, "transcript":"翻下去再找一下"])
            reply(id, tool, scroll)
            guard let first = initial.last, first.callID == id else { throw Failure.failed("missing operation") }
            return first
        }
        let first = try begin("first")
        let receipts = LiveToolReceipts()
        var sent = [Event]()
        func transmit(_ event: Event) { sent.append(event) }
        func observe(_ request: LiveRequest, step: Int) throws {
            guard let packet = request.feedback(outcome:"已派发，等待核实", steps:step) else {
                throw Failure.failed("missing observation packet")
            }
            try check(try receipts.send(packet, for:request, status:"observed", current:true, via:transmit),
                      "observation was not sent")
        }
        try observe(first, step:1)
        let follow = await router.next(after:first) { reply("second", tool, shortcut) }
        guard let follow else { throw Failure.failed("missing follow-up operation") }
        try observe(follow, step:2)
        try check(first.id == follow.id && first.epoch == follow.epoch && !first.sameCall(as:follow) &&
                  follow.callID == "second" && first.decision.operation?.kind == .scroll &&
                  follow.decision.operation?.keys == ["CMD","F"] && follow.acceptance() == nil,
                  "review keeps the job, consumes a fresh call and never acknowledges it as queued")
        let delegate = await router.next(after:follow) {
            reply("handoff", "delegate_task", #"{"goal":"核实页面内容","strategy":"parallel","relation":"followUp"}"#)
        }
        guard let delegate else { throw Failure.failed("missing delegation") }
        try check(delegate.canAcceptJob && delegate.callID == "handoff" && delegate.id == first.id &&
                  delegate.feedback(outcome:"", steps:2) == nil && initial.count == 1,
                  "one accepted delegation after two observations")
        try receipts.accept(delegate, current:true, via:transmit)
        try receipts.accept(delegate, current:true, via:transmit)
        let ids = sent.compactMap { ($0["item"] as? Event)?["call_id"] as? String }
        try check(ids == ["first","second","handoff"], "each call gets exactly one response")
        receipts.stageResult(follow, state:.failed, outcome:"stale", steps:2)
        receipts.stageResult(delegate, state:.completed, outcome:"verified", steps:3)
        for id in ids.reversed() {
            let ack: Event = ["type":"function_call_output", "call_id":id, "status":"completed"]
            receipts.receive(["type":"conversation.item.created", "item":ack], turn:first.epoch)
        }
        receipts.flushJobSummaries(ifIdle:false, turn:first.epoch, via:transmit)
        try check(sent.count == 3, "no summary during a speech turn")
        receipts.flushJobSummaries(ifIdle:true, turn:first.epoch, via:transmit)
        receipts.flushJobSummaries(ifIdle:true, turn:first.epoch, via:transmit)
        guard sent.count == 4, let item = sent.last?["item"] as? Event,
              let body = (item["content"] as? [Event])?.first?["text"] as? String,
              let record = try JSONSerialization.jsonObject(with:Data(body.utf8)) as? Event else {
            throw Failure.failed("missing final result for delegated operation")
        }
        try check(item["call_id"] == nil && record["type"] as? String == "job_result" &&
                  record["job_id"] as? String == first.id.uuidString && record["observed_state"] as? String == "verified",
                  "a late result for a previous operation cannot settle the delegation")
        for (id, name, args) in [("invalid",tool,#"{"goal":"A","kind":"drag","x":1}"#),
                                 ("status","report_status","{}"), ("resume","resume_task","{}"),
                                 ("steer","steer_task",#"{"goal":"新任务"}"#)] {
            let parent = try begin("start-" + id)
            let next = await router.next(after:parent) { reply(id, name, args) }
            try check(next == nil && !router.waiting && rejected.last?.id == parent.id &&
                      rejected.last?.callID == id && rejected.last?.decision.operation == nil,
                      "rejected review \(id) retires its own call without starting work")
        }
        try check(initial.count == 5 && rejected.count == 4, "one terminal decision per turn")
    }

    private static func repeatedActions() throws {
        let frame = try Practice().render()
        let another = Observation(pid:frame.pid, bundle:frame.bundle, name:frame.name, windowID:frame.windowID + 1,
                                  bounds:frame.bounds, ax:frame.ax, picture:frame.picture, captured:Date())
        let drag = Action(kind:.drag, from:UnitPoint(80,80), to:UnitPoint(120,140))
        let query = Action(kind:.search, text:"纸张", scope:.web)
        let protected = [drag, query, Action(kind:.text, text:"单次写入"), Action(kind:.activate, app:"Paper")]
        for action in protected {
            let record = LiveTapRecord(in:frame, at:.zero, action:action)
            try check(record.repeats(action, in:frame) && !record.repeats(action, in:another),
                      "repeat protection is scoped to the same window for \(action.kind.rawValue)")
        }
        let page = Action(kind:.search, text:query.text, scope:.page)
        try check(!LiveTapRecord(in:frame, at:.zero, action:query).repeats(page, in:frame),
                  "the same term in a different search scope is a separate operation")
    }
}
