import Foundation

@MainActor enum LiveClickTests {
    typealias Event = [String: Any]

    static func run() async throws {
        try schema()
        try performSchemaAndReview()
        try localMotion()
        try await flow()
        try await performRouterRecoveryAndQuarantine()
        try await stopHistory()
        print("PASS Live click proposals, step feedback, stale responses, cancellation and fallback")
    }

    private static func localMotion() throws {
        let empty = [UInt8](repeating: 0, count: 88 * 48)
        var icon = empty
        for y in 16..<32 {
            for x in 40..<48 { icon[y * 88 + x] = 255 }
        }
        var movingNeighbor = icon
        var emptyNeighbor = empty
        for y in 0..<48 {
            for x in 0..<26 {
                movingNeighbor[y * 88 + x] = 255
                emptyNeighbor[y * 88 + x] = 255
            }
        }
        try check(!Picture.samePatch(icon,movingNeighbor,strict:false) &&
                  LiveClickReview.stablePoint(icon,movingNeighbor),
                  "a moving preview next to an unchanged icon does not force a second model request")
        try check(!LiveClickReview.stablePoint(icon,emptyNeighbor) &&
                  !LiveClickReview.stablePoint(empty,empty) &&
                  !LiveClickReview.stablePoint([],icon),
                  "motion cannot conceal an erased target or an invalid capture")
    }

    private static func stopHistory() async throws {
        let directory = URL(fileURLWithPath:".build/live-history-\(UUID().uuidString)",isDirectory:true)
        let stub = Stub()
        let session = Session(directory:directory,ephemeral:true,client:stub)
        session.prefs.keepHistory = true
        session.prefs.useWebRTCSpeechChannel = true
        session.configured = true
        session.start(simulation:true)
        try check(session.busy && session.tasks.first?.state == .running, "simulated run started")
        session.listening = true
        session.configured = false
        session.stop("测试中断",show:false)
        await Task.yield()
        let calls = await stub.calls
        try check(!session.busy && !session.listening && session.records.first?.state == .stopped &&
                  session.tasks.first?.state == .stopped && calls == 0,
                  "ending voice must not record successful execution on an interrupted run")

        // Cancelling a ReviewCard confirmation keeps active resident listening alive
        actor StrictConfirmStub: ActionPlanner {
            func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
                try Core.parse(#"{"kind":"click_element","id":2}"#)
            }
        }
        var strictPrefs = Preferences()
        strictPrefs.activeProvider = ProviderPreset(
            id: "test-strict", name: "Test Strict",
            baseURL: "https://example.invalid/v1", apiProtocol: .chat,
            model: "test-model", useToolCalls: false, thinking: .off, builtIn: false
        )
        strictPrefs.strict = true
        let keepSession = Session(directory: directory, ephemeral: true, client: StrictConfirmStub(),
                                  resolveProvider: { try Provider($0, token: "fake-token") })
        keepSession.prefs = strictPrefs
        keepSession.configured = true
        keepSession.start(simulation: true)
        keepSession.listening = true
        let deadline = ContinuousClock.now + .seconds(2)
        while keepSession.pending == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard let card = keepSession.pending else {
            throw Failure.failed("expected ReviewCard prompt in strict mode")
        }
        keepSession.respond(false, card: card.id)
        let stopDeadline = ContinuousClock.now + .seconds(2)
        while keepSession.busy && .now < stopDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(!keepSession.busy && keepSession.listening && keepSession.phase == .finished(.stopped),
                  "cancelling ReviewCard preserves active resident voice listening")
        keepSession.listening = false

        // Task CancellationError while attempt == id also preserves active resident listening
        actor CancellingStub: ActionPlanner {
            func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
                throw CancellationError()
            }
        }
        let cancelSession = Session(directory: directory, ephemeral: true, client: CancellingStub(),
                                    resolveProvider: { try Provider($0, token: "fake-token") })
        cancelSession.prefs = strictPrefs
        cancelSession.prefs.strict = false
        cancelSession.configured = true
        cancelSession.start(simulation: true)
        cancelSession.listening = true
        let cancelDeadline = ContinuousClock.now + .seconds(2)
        while cancelSession.busy && .now < cancelDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(!cancelSession.busy && cancelSession.listening && cancelSession.phase == .finished(.stopped),
                  "CancellationError with matching attempt preserves active resident voice listening")
        cancelSession.listening = false
        print("PASS stopping a WebRTC task records stopped in both history and tasks")
    }

    private static func schema() throws {
        let click = "locate_click"
        let valid = #"{"x":621,"y":147,"target":"活动记录"}"#
        let parsed = LiveDecision.decode(valid, function: click)
        try check(parsed?.proposedTap == Action(kind:.click, x:621, y:147), "one coordinate, no extra action")
        let bad = [
            #"{"x":true,"y":1,"target":"A"}"#,
            #"{"x":1,"y":null,"target":"A"}"#,
            #"{"x":1,"y":0.25,"target":"A"}"#,
            #"{"x":-1,"y":0,"target":"A"}"#,
            #"{"x":1001,"y":0,"target":"A"}"#,
            #"{"x":"1","y":1,"target":"A"}"#,
            #"{"x":100,"y":1,"target":""}"#,
            #"{"x":100,"y":1,"target":"A","keys":["RETURN"]}"#,
            #"{"x":100,"y":1,"target":"A","count":2}"#,
            #"{"x":100,"y":1,"target":"A","approve":true}"#,
            #"{"x":100,"y":1,"target":"A","\u0078":10}"#
        ]
        try check(bad.allSatisfy { LiveDecision.decode($0, function:click) == nil },
                  "malformed proposals cannot inject inputs")
        try check(LiveDecision.decode(#"{"kind":"locate_click","x":19,"y":15,"target":"A"}"#) == nil,
                  "the text-only fallback cannot propose coordinates")
        try check(WebRTCRoute.declaredVision(["video":["input":["codec":"H264"]]]) == nil,
                  "transport codec is not declared visual input")
        let guide = WebRTCReservationPool.sessionConfig(guideMode:true,voiceReply:false,apps:[],route:.liveTools)
        let names = (guide["tools"] as? [Event])?.compactMap { $0["name"] as? String } ?? []
        try check(!names.contains(click) && !names.contains("finish_task"), "guide does not advertise direct actions")
        try check(!LiveClickReview.canReview(.focus) && !LiveClickReview.canReview(.unchanged) &&
                  !LiveClickReview.canReview(.background) && !LiveClickReview.canReview(.window) &&
                  LiveClickReview.canReview(.target), "a focus or background change is not completion")
        let finish = LiveDecision(kind:.finish,text:"任务完成")
        let wait = LiveDecision(kind:.observe,text:"内容仍在加载")
        try check(LiveClickReview.interpret(.init(kind:.answer,text:"还没看清"),loading:false,waited:false) == .fallback,
                  "a conversational reply must not become proof of success")
        try check(LiveClickReview.interpret(finish,loading:true,waited:false) == .fallback &&
                  LiveClickReview.interpret(wait,loading:true,waited:false) == .observe &&
                  LiveClickReview.interpret(wait,loading:true,waited:true) == .fallback,
                  "no premature success or waiting loop")
    }

    private static func flow() async throws {
        let router = LiveTurnRouter()
        defer { router.reset() }
        var requests = [LiveRequest]()
        var stopped = 0
        var missing = 0
        router.onMissingSpeech = { _ in missing += 1 }
        router.onRequest = { requests.append($0) }
        router.onCancelResponse = { stopped += 1 }
        let raw = "我想看看这个月借过几本书"
        let tap = #"{"target":"借阅历史","x":320,"y":430}"#
        func speech(_ id:String) {
            router.ingest(["type":"input_audio_buffer.speech_started","item_id":id])
            router.ingest(["type":"input_audio_buffer.speech_stopped","item_id":id])
            router.ingest(["type":"conversation.item.input_audio_transcription.completed","item_id":id,"transcript":raw])
        }
        func created(_ id:String) {
            router.ingest(["type":"response.created","response":["id":id]])
        }
        func end(_ id:String, _ name:String, _ arguments:String) {
            let tool:Event = ["type":"function_call", "status":"completed", "call_id":"c-"+id,
                              "name":name,"arguments":arguments]
            let response:Event = ["id":id,"status":"completed","output":[tool]]
            router.ingest(["type":"response.done","response":response])
        }
        func begin(_ id:String) throws -> LiveRequest {
            speech("u-"+id)
            created(id)
            end(id,"locate_click",tap)
            guard let request = requests.last, request.callID == "c-"+id, request.decision.kind == .click else {
                throw Failure.failed("no click request")
            }
            return request
        }
        let first = try begin("initial")
        guard let item = first.feedback(outcome:"可见控件已变化", steps:1)?["item"] as? Event,
              let output = item["output"] as? String,
              let status = try JSONSerialization.jsonObject(with:Data(output.utf8)) as? Event else {
            throw Failure.failed("missing observation")
        }
        try check(item["call_id"] as? String == first.callID && status["status"] as? String == "observed" &&
                  status["job_id"] as? String == first.id.uuidString, "job and call IDs bound to feedback")
        let second = await router.next(after:first) {
            created("second")
            end("initial","locate_click",tap)
            end("second","locate_click",#"{"x":480,"y":502,"target":"本月"}"#)
        }
        guard let second else { throw Failure.failed("no second decision") }
        try check(second.id == first.id && second.epoch == first.epoch && second.utterance == first.utterance &&
                  second.callID == "c-second" && second.decision.point == UnitPoint(480,502) && requests.count == 1,
                  "only a fresh reply can continue the same task, without re-queuing speech")
        let finish = await router.next(after:second) {
            created("third")
            end("third","finish_task",#"{"text":"显示本月 12 册"}"#)
        }
        try check(finish?.decision.kind == .finish && finish?.id == first.id && finish?.callID == "c-third",
                  "completion follows an observation and correlates to the last tool")
        if let finish {
            let extra = await router.next(after:finish) { throw Failure.failed("cannot resume terminal reply") }
            try check(extra == nil && finish.feedback(outcome:"",steps:3) == nil, "no next action after completion")
        }
        let beforeStop = try begin("interrupt")
        let stale = await router.next(after:beforeStop) {
            created("late")
            speech("replacement")
            end("late","locate_click",tap)
        }
        try check(stale == nil && stopped == 1 && !router.isCurrent(beforeStop), "new utterance retires the old decision")
        created("replacement-r")
        end("replacement-r","answer_user",#"{"text":"已暂停"}"#)
        try check(requests.last?.decision.kind == .answer && requests.count == 3, "late input never queued")
        let closed = try begin("closed")
        let aborted = await router.next(after:closed) { router.reset() }
        try check(aborted == nil && !router.waiting, "disconnect releases outstanding continuation")
        let interrupted = try begin("taskcancel")
        let pending = Task { await router.next(after:interrupted) { created("pending") } }
        for _ in 0..<100 where !router.waiting { await Task.yield() }
        pending.cancel()
        let cancelled = await pending.value
        try check(cancelled == nil && !router.waiting, "task cancellation releases outstanding continuation")
        let failed = try begin("failed")
        let unavailable = await router.next(after:failed) { throw Failure.failed("disconnected") }
        try check(unavailable == nil && !router.waiting, "a failed send releases outstanding continuation")
        for (i,kind) in ["locate_click","delegate_task"].enumerated() {
            let id = "partial-\(i)"
            speech("u-"+id)
            created(id)
            router.ingest(["type":"response.function_call_arguments.delta","response_id":id,
                           "call_id":"c-"+id,"delta":i == 0 ? tap : #"{"goal":"打开记录"}"#])
            end(id,kind,"")
            if i == 0 {
                try check(requests.last?.decision.kind == .ask, "a delta cannot authorize a click")
            } else {
                try check(requests.last?.decision.kind == .delegate &&
                          requests.last?.decision.needsIntentReview == true &&
                          requests.last?.decision.text == raw &&
                          requests.last?.decision.text != "打开记录",
                          "missing final delegate arguments discard delta text and recover via raw transcript intent review")
            }
        }
        speech("u-conflict")
        created("conflict")
        router.ingest(["type":"response.function_call_arguments.done","response_id":"conflict",
                       "call_id":"c-conflict","arguments":tap])
        end("conflict","locate_click",#"{"x":1,"y":2,"target":"另一个目标"}"#)
        try check(requests.last?.decision.kind == .ask, "conflicting committed and final data")
        speech("u-finish")
        created("early")
        end("early","finish_task",#"{"text":"完成"}"#)
        try check(requests.last?.decision.kind == .ask, "no success claim without a preceding action")

        let oldCount = requests.count
        let missed = missing
        speech("ended-but-no-reply")
        speech("new-speaker")
        created("old-after-new")
        end("old-after-new","locate_click",tap)
        created("also-in-doubt")
        end("also-in-doubt","locate_click",tap)
        try check(requests.count == oldCount && missing == missed + 1 && !router.waiting,
                  "a late reply with no prior ID cannot borrow another transcript")
        let count = requests.count
        speech("launcher")
        created("queued-click")
        router.supersede()
        end("queued-click","locate_click",tap)
        try check(requests.count == count && !router.waiting, "typed steering supersedes a pending voice proposal")
        speech("before-launcher")
        router.supersede()
        created("late-after-launcher")
        end("late-after-launcher","locate_click",tap)
        _ = try begin("healthy-after-cancellation")
        try check(requests.count == count + 1, "late replies drained while idle never contaminate a new voice round")
    }

    private static func performSchemaAndReview() throws {
        let scroll = LiveDecision.decode(#"{"kind":"scroll","goal":"往下翻一页","x":500,"y":500,"dy":-400}"#, function: "perform_action")
        try check(scroll?.isDirect == true && scroll?.operation == Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -400),
                  "perform_action decodes scroll cleanly")
        let drag = LiveDecision.decode(#"{"kind":"drag","goal":"拖动滑块","x":200,"y":300,"to_x":500,"to_y":300,"duration_ms":240}"#, function: "perform_action")
        try check(drag?.operation == Action(kind: .drag, from: UnitPoint(200, 300), to: UnitPoint(500, 300), duration_ms: 240),
                  "perform_action decodes drag cleanly")
        try check(LiveDecision.decode(#"{"kind":"drag","goal":"零距离","x":200,"y":300,"to_x":200,"to_y":300}"#, function: "perform_action") == nil,
                  "perform_action rejects zero-distance drag")
        let key = LiveDecision.decode(#"{"kind":"key","goal":"复制","keys":["Command","C"]}"#, function: "perform_action")
        try check(key?.operation == Action(kind: .key, keys: ["CMD", "C"]), "perform_action normalizes shortcut keys")
        try check(LiveDecision.decode(#"{"kind":"key","goal":"锁屏","keys":["CMD","ALT","ESC"]}"#, function: "perform_action") == nil,
                  "perform_action enforces key whitelist")
        let searchApp = LiveDecision.decode(#"{"kind":"search","goal":"在应用内搜","scope":"APP","site":"示例站点","text":"柯南"}"#, function: "perform_action")
        try check(searchApp?.scope == .app && searchApp?.site == nil && searchApp?.query == "柯南",
                  "perform_action search drops redundant site on app scope")
        let searchPage = LiveDecision.decode(#"{"kind":"search","goal":"站内搜","scope":"page","site":"example.com","text":"袜子"}"#, function: "perform_action")
        try check(searchPage?.scope == .page && searchPage?.site == "example.com" && searchPage?.query == "袜子",
                  "perform_action search retains site on page scope")
        try check(LiveDecision.decode(#"{"kind":"search","goal":"站内搜","scope":"page","site":"sk-secret12345678","text":"袜子"}"#, function: "perform_action") == nil,
                  "perform_action rejects secret in site field")
        try check(LiveDecision.decode(#"{"kind":"activate","goal":"打开设置","app":"/Applications/Bad.app"}"#, function: "perform_action") == nil,
                  "perform_action rejects filesystem path in activate")
        try check(LiveDecision.diagnoseFailure(#"{"kind":"scroll","goal":"往下滑"}"#, function: "perform_action") == "perform_invalid_scroll" &&
                  LiveDecision.diagnoseFailure(#"{"kind":"bad","goal":"x"}"#, function: "perform_action") == "perform_bad_kind",
                  "diagnoseFailure reports safe perform_action codes")

        try check(!LiveClickReview.canReview(.window, for: .click) &&
                  !LiveClickReview.canReview(.focus, for: .click) &&
                  LiveClickReview.canReview(.window, for: .activate) &&
                  LiveClickReview.canReview(.focus, for: .key) &&
                  LiveClickReview.canReview(.focusReady, for: .text) &&
                  LiveClickReview.canReview(.viewport, for: .scroll) &&
                  !LiveClickReview.canReview(.window, for: .scroll),
                  "canReview respects action-specific transitions")
    }

    private static func performRouterRecoveryAndQuarantine() async throws {
        let router = LiveTurnRouter()
        defer { router.reset() }
        var requests = [LiveRequest]()
        router.onRequest = { requests.append($0) }

        func sendTurn(_ id: String, _ transcript: String, createdID: String, toolName: String, args: String) {
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": id])
            router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": id])
            router.ingest(["type": "conversation.item.input_audio_transcription.completed",
                           "item_id": id, "transcript": transcript])
            router.ingest(["type": "response.created", "response": ["id": createdID]])
            let item: Event = ["type": "function_call", "status": "completed", "call_id": "call-\(createdID)",
                               "name": toolName, "arguments": args]
            router.ingest(["type": "response.done", "response": ["id": createdID, "status": "completed", "output": [item]]])
        }

        // 1. Malformed perform_action recovers via needsIntentReview (without approving extra keys)
        sendTurn("bad-perf", "往下翻一下", createdID: "r-bad-perf", toolName: "perform_action", args: #"{"kind":"scroll","goal":"往下翻"}"#)
        try check(requests.last?.decision.kind == .delegate && requests.last?.decision.needsIntentReview == true &&
                  requests.last?.utterance == "往下翻一下",
                  "malformed perform_action recovers safely via intent review")
        let beforeDup = requests.count
        sendTurn("dup-perf", "往下翻一下", createdID: "r-dup-perf", toolName: "perform_action", args: #"{"kind":"scroll","kind":"key","goal":"x"}"#)
        try check(requests.count == beforeDup || requests.last?.decision.kind == .ask,
                  "duplicate keys in perform_action never recover as delegate")

        // 2. Timeout on Turn A must not poison a subsequent <400ms Turn B
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "timeout-a"])
        router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "timeout-a"])
        router.ingest(["type": "conversation.item.input_audio_transcription.completed",
                       "item_id": "timeout-a", "transcript": "前一句话"])
        let deadline = ContinuousClock.now + .seconds(3)
        while router.waiting && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let beforeShort = requests.count
        sendTurn("short-b", "继续", createdID: "r-short-b", toolName: "resume_task", args: "{}")
        try check(requests.count == beforeShort + 1 && requests.last?.decision.kind == .resume,
                  "timed-out turn does not quarantine subsequent short <400ms turn")

        // 3. >=400ms turn where transcription.completed arrives before speech_stopped still prunes pre-turn orphan quarantine
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "pre-c"])
        router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "pre-c"])
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "long-d"])
        try await Task.sleep(for: .milliseconds(420))
        router.ingest(["type": "conversation.item.input_audio_transcription.completed",
                       "item_id": "long-d", "transcript": "往下滚动页面"])
        router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "long-d"])
        router.ingest(["type": "response.created", "response": ["id": "r-long-d"]])
        let scrollCall: Event = ["type": "function_call", "status": "completed", "call_id": "call-long-d",
                                 "name": "perform_action", "arguments": #"{"kind":"scroll","goal":"往下滚动","x":500,"y":500,"dy":-300}"#]
        router.ingest(["type": "response.done", "response": ["id": "r-long-d", "status": "completed", "output": [scrollCall]]])
        try check(requests.last?.decision.kind == .perform && requests.last?.decision.operation?.kind == .scroll,
                  ">=400ms turn with completed before speech_stopped clears pre-turn orphan quarantine")
    }
}
