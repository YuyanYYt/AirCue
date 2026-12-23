import Foundation

@MainActor enum LiveDelegationTests {
    private typealias Event = [String: Any]

    static func run() async throws {
        try await LiveTaskStateTests.run()
        try await LiveOperationTests.run()
        try await negotiation()
        try await cache()
        try await turns()
        try await dispatchGateAndAppSummary()
        print("PASS Live capability negotiation, turn ownership, safe fallback, dispatch gate, app summary and receipts")
    }

    private static func negotiation() async throws {
        let audio = "m=audio 9 UDP/TLS/RTP/SAVPF 111\r\na=sendrecv\r\n"
        let video = "m=video 9 UDP/TLS/RTP/SAVPF 98\r\n"
        let accepted = audio + video + "a=recvonly\r\n"
        for answer in [audio, audio + "m=video 0 RTP/AVP 98\na=recvonly", video + "a=inactive",
                       "a=sendonly\n" + video, video + "a=sendonly\n" + audio] {
            try check(!WebRTCRoute.receivesVideo(answer), "rejected or outgoing-only video")
        }
        try check(WebRTCRoute.receivesVideo("a=inactive\n" + accepted), "media overrides session direction")
        try check(WebRTCRoute.declaredVision(["modalities": ["audio", "video"]]) == nil,
                  "reply formats are not input capabilities")
        try check(WebRTCRoute.declaredVision(["input_modalities": ["text", "audio"]]) == false &&
                  WebRTCRoute.declaredVision(["capabilities": ["input_modalities": ["INPUT_IMAGE"]]]) == true &&
                  WebRTCRoute.declaredVision(["video": ["input": ["enabled": false]]]) == false,
                  "input capabilities from session metadata")

        var probes = 0
        func route(_ allowed: Bool, _ answer: String, _ declared: Bool?, _ proof: Bool? = nil) async -> WebRTCRoute {
            await WebRTCReservationPool.negotiate(allowed: allowed, answer: answer, declared: declared) {
                probes += 1
                return proof
            }
        }
        let denied = await route(false, accepted, nil)
        let rejected = await route(true, audio, true)
        let speech = await route(true, accepted, false)
        let live = await route(true, accepted, true)
        try check(denied == .sharingOff && rejected == .audioOnly && speech == .audioOnly &&
                  live.live && probes == 0, "consent and video transport must precede any probe")
        let unknown = await route(true, accepted, nil)
        let failed = await route(true, accepted, nil, false)
        let verified = await route(true, accepted, nil, true)
        try check(!unknown.live && !failed.live && verified.live && probes == 3,
                  "undeclared vision needs positive evidence")
        for mode in [denied, rejected, unknown, .liveTools, .liveJSON] {
            let config = WebRTCReservationPool.sessionConfig(guideMode: false, voiceReply: false,
                                                            apps: ["SampleVideoApp[entertainment]", "/Applications/Secret.app"],
                                                            route: mode, memorySummary: "主题：蒙太奇剪辑手法")
            let names = (config["tools"] as? [Event])?.compactMap { $0["name"] as? String }
            let expected = mode == .liveTools ? LiveDecision.Kind.allCases.map(\.rawValue) : []
            let serialized = String(describing: config)
            try check(names == expected && !serialized.contains("/Applications/Secret.app"),
                      "realtime model has no desktop tools or local filesystem paths")
            if mode.live {
                try check(serialized.contains("SampleVideoApp[entertainment]") &&
                          serialized.contains("蒙太奇剪辑手法"),
                          "consented live route receives compact app capability summary and bounded memory context")
            } else {
                try check(!serialized.contains("SampleVideoApp") && !serialized.contains("蒙太奇剪辑手法"),
                          "unconsented or audio-only route receives no app summary or memory context")
            }
        }
    }

    private static func cache() async throws {
        let store = LiveVisionCheck(directory: nil)
        let now = Date()
        func key(_ endpoint: String, _ model: String, _ override: String? = nil) -> String {
            LiveVisionCheck.key(endpoint: endpoint, model: model, override: override)
        }
        let a = key("service-a", "model-a")
        try check(Set([a, key("service-b", "model-a"), key("service-a", "model-b"),
                       key("service-a", "model-a", "signalling-b")]).count == 4,
                  "vision evidence is scoped to endpoint, model and signalling override")
        let first = await store.resolve(key: a, now: now) { true }
        let reused = await store.resolve(key: a, now: now.addingTimeInterval(60)) { false }
        let expired = await store.resolve(key: a, now: now.addingTimeInterval(8 * 86400)) { nil }
        try check(first == true && reused == true && expired == nil, "bounded positive vision cache")
        let b = key("service-a", "model-b")
        let transient = await store.resolve(key: b, now: now) { nil }
        let retry = await store.resolve(key: b, now: now.addingTimeInterval(3601)) { true }
        try check(transient == nil && retry == true, "temporary failure does not disable future checks")
    }

    private static func turns() async throws {
        let router = LiveTurnRouter()
        defer { router.reset() }
        var requests = [LiveRequest]()
        var stops = 0
        router.onRequest = { requests.append($0) }
        router.onStop = { stops += 1 }

        func start(_ id: String, _ text: String? = nil) {
            router.ingest(["type":"input_audio_buffer.speech_started", "item_id":id])
            router.ingest(["type":"input_audio_buffer.speech_stopped", "item_id":id])
            if let text { transcript(id, text) }
            router.ingest(["type":"response.created", "response":["id":"r-" + id]])
        }
        func transcript(_ id: String, _ text: String) {
            router.ingest(["type":"conversation.item.input_audio_transcription.completed",
                           "item_id":id, "transcript":text])
        }
        func call(_ id: String, _ name: String = "delegate_task", _ arguments: String = #"{"goal":"查看最近的借阅记录"}"#) -> Event {
            ["type":"function_call", "name":name, "call_id":id, "arguments":arguments, "status":"completed"]
        }
        func message(_ text: String) -> Event {
            ["type":"message", "role":"assistant", "content":[["type":"text", "text":text]]]
        }
        func done(_ id: String, _ output: [Event]?, status: String = "completed") {
            var response: Event = ["id":"r-" + id, "status":status]
            if let output { response["output"] = output }
            router.ingest(["type":"response.done", "response":response])
        }
        let raw = "我以前借的那些书，给我看看"
        start("first")
        let action = call("a")
        router.ingest(["type":"response.output_item.done", "response_id":"r-first", "item":action])
        done("first", [action])
        try check(requests.isEmpty, "a complete tool call still needs its own final transcript")
        transcript("first", raw)
        transcript("first", raw)
        done("first", [action])
        try check(requests.count == 1 && requests[0].utterance == raw && requests[0].decision.kind == .delegate &&
                  requests[0].decision.text != raw, "deliver once and preserve the user's original scope")
        try receipts(requests[0])
        start("repeat", raw)
        done("repeat", [action])
        try check(requests.count == 1, "a retransmitted call is not a second job")

        start("old", "上一页")
        start("new", "说错了，下一页")
        done("old", [call("stale")])
        done("new", [call("b", "steer_task", #"{"goal":"翻到下一页"}"#)])
        try check(requests.count == 2 && requests[1].decision.kind == .steer &&
                  requests[1].utterance == "说错了，下一页" && requests[1].epoch > requests[0].epoch,
                  "a correction supersedes in-flight speech")
        start("answer", "这是哪一页")
        done("answer", [call("c", "answer_user", #"{"text":"第九页"}"#)])
        start("ask", "那个")
        done("ask", [message(#"{"kind":"ask_user","text":"你指的是哪一项？"}"#)])
        start("cancel", "换个时间再继续吧")
        done("cancel", [call("d", "cancel_task", "{}")])
        try check(requests.suffix(3).map(\.decision.kind) == [.answer, .ask, .cancel],
                  "questions, clarifications and cancellations cannot generate clicks")
        start("stop")
        router.ingest(["type":"conversation.item.input_audio_transcription.delta", "item_id":"stop", "delta":"停下"])
        transcript("stop", "停下")
        done("stop", [call("too-late")])
        try check(stops == 1 && requests.count == 5, "local emergency stop wins immediately and only once")

        requests.removeAll()
        let invalid: [[Event]] = [
            [call("empty", "answer_user", "")], [call("bad", "operate", #"{"kind":"click"}"#)],
            [call("duplicates", "delegate_task", #"{"goal":"A","goal":"B"}"#)],
            [call("escaped-duplicate", "delegate_task", #"{"goal":"A","\u0067oal":"B"}"#)],
            [call("extra", "delegate_task", #"{"goal":"整理","approve":true}"#)],
            [call("one"), call("two")],
            [message(#"{"kind":"delegate_task","goal":"整理","approve":true}"#)]
        ]
        for (index, output) in invalid.enumerated() {
            start("invalid\(index)", raw)
            done("invalid\(index)", output)
        }
        start("empty-final", "刚才借过几本书")
        router.ingest(["type":"response.function_call_arguments.delta", "response_id":"r-empty-final",
                       "call_id":"restore", "delta":#"{"text":"36 册"}"#])
        done("empty-final", [call("restore", "answer_user", "")])
        try check(requests.last?.decision == .init(kind:.answer,text:"36 册"),
                  "use matching streamed arguments when the final event omits them")
        start("ambiguous", raw)
        for item in [call("three"), call("four")] {
            router.ingest(["type":"response.output_item.done", "response_id":"r-ambiguous", "item":item])
        }
        done("ambiguous", nil)
        for state in ["incomplete", "cancelled", "failed"] {
            start(state, raw)
            done(state, [call(state + "-call")], status: state)
        }
        start("asr")
        router.ingest(["type":"conversation.item.input_audio_transcription.failed", "item_id":"asr"])
        done("asr", [call("unheard")])
        start("reset", raw)
        router.reset()
        done("reset", [call("closed")])
        try check(!requests.contains { $0.decision.kind == .delegate || $0.decision.kind == .steer },
                  "no desktop action for invalid, unauthorized JSON, ambiguous, incomplete, untranscribed, stale or late responses")

        // Valid transcripts with empty output, plain prose message (forgot tool), missing delegate args, or timeout recover once via intent review.
        requests.removeAll()
        start("empty-output", raw)
        done("empty-output", [])
        start("plain-prose", raw)
        done("plain-prose", [message("好的，我这就处理。")])
        start("missing-delegate-args", raw)
        done("missing-delegate-args", [call("missing-args", "delegate_task", "")])
        start("timeout", raw)
        let deadline = ContinuousClock.now + .seconds(3)
        while router.waiting && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try check(!router.waiting, "missing response ends the current turn")
        done("timeout", [call("late")])
        try check(requests.count == 4 && requests.allSatisfy {
            $0.decision.kind == .delegate && $0.decision.needsIntentReview && $0.decision.text == raw &&
            $0.hint.contains("独立判断真实目的")
        }, "recoverable timeout, plain prose message or missing delegate arguments hand full transcript to planner for intent review")

        // Streaming early partial callback & isSpeechOpen invariants for safe early pre-launch.
        var partials = [(Int, String)]()
        router.onSpeechPartial = { partials.append(($0, $1)) }
        router.ingest(["type":"input_audio_buffer.speech_started", "item_id":"early-1"])
        try check(router.isSpeechOpen, "speech_started opens active speech window")
        router.ingest(["type":"conversation.item.input_audio_transcription.delta", "item_id":"early-1", "delta":"帮我打开星辰视频，然后我"])
        try check(partials.count == 1 && partials[0].1 == "帮我打开星辰视频，然后我",
                  "onSpeechPartial emits while top-level speech is open")
        router.ingest(["type":"input_audio_buffer.speech_stopped", "item_id":"early-1"])
        try check(!router.isSpeechOpen, "speech_stopped closes active speech window")
        router.ingest(["type":"conversation.item.input_audio_transcription.delta", "item_id":"early-1", "delta":"要看第12集"])
        try check(partials.count == 1, "onSpeechPartial must not fire after speech_stopped")
        router.ingest(["type":"input_audio_buffer.speech_started", "item_id":"early-stop"])
        router.ingest(["type":"conversation.item.input_audio_transcription.delta", "item_id":"early-stop", "delta":"停下"])
        try check(partials.count == 1, "onSpeechPartial must not fire on emergency stop phrase")
        router.onSpeechPartial = nil
    }

    private static func receipts(_ request: LiveRequest) throws {
        try check(request.receipt(state: .running, outcome: "", steps: 0) == nil,
                  "an active operation cannot report completion")
        let statuses: [RunState: String] = [.completed:"completed", .failed:"blocked", .question:"needs_user", .stopped:"stopped"]
        for (state, status) in statuses {
            let receipt = request.receipt(state: state, outcome: "test password=fixture-value", steps: 2)
            guard receipt?["type"] as? String == "conversation.item.create",
                  let item = receipt?["item"] as? Event, item["type"] as? String == "function_call_output",
                  item["call_id"] as? String == request.callID, let output = item["output"] as? String,
                  let record = try JSONSerialization.jsonObject(with: Data(output.utf8)) as? Event
            else { throw Failure.failed("malformed function output") }
            try check(record["job_id"] as? String == request.id.uuidString && record["epoch"] as? Int == request.epoch &&
                      record["status"] as? String == status && record["steps"] as? Int == 2 &&
                      record["needs_user_decision"] as? Bool == (state == .question) && !output.contains("fixture-value"),
                      "receipt preserves task identity, terminal state and redaction")
        }
    }

    private static func dispatchGateAndAppSummary() async throws {
        let gate = LiveDispatchGate()
        let openWaited = try await gate.wait()
        try check(!gate.isPaused && !openWaited, "open gate does not suspend")
        try check(gate.pause() && gate.isPaused && !gate.pause(), "pause transitions once and records revision")
        let waiter = Task { try await gate.wait() }
        try await Task.sleep(for: .milliseconds(15))
        gate.resume()
        let suspended = try await waiter.value
        try check(suspended && !gate.isPaused, "resume unblocks paused dispatch gate cleanly")

        let cancelGate = LiveDispatchGate()
        _ = cancelGate.pause()
        let cancelling = Task {
            do {
                _ = try await cancelGate.wait()
                return false
            } catch is CancellationError {
                return true
            }
        }
        try await Task.sleep(for: .milliseconds(15))
        cancelGate.cancel()
        cancelGate.resume()
        let didCancel = try await cancelling.value
        try check(didCancel, "cancel throws CancellationError and cannot be resumed")

        let browser = AppTarget(id: "com.demo.browser", name: "DemoBrowser",
                                path: URL(fileURLWithPath: "/Applications/DemoBrowser.app"), defaultBrowser: true)
        let video = AppTarget(id: "com.demo.video", name: "影视盒子",
                              path: URL(fileURLWithPath: "/Applications/VideoBox.app"),
                              capabilities: AppCapabilities(info: ["LSApplicationCategoryType": "public.app-category.entertainment"]))
        let sys = AppTarget(id: "com.demo.sys", name: "系统计算器",
                            path: URL(fileURLWithPath: "/System/Applications/Calc.app"))
        let inventory = AppInventory([sys, video, browser], running: ["com.demo.video"])
        try check(inventory.compactSummaryLines.first == "DemoBrowser[default-browser]" &&
                  inventory.compactSummaryLines.contains("影视盒子[entertainment]") &&
                  inventory.compactSummaryLines.joined(separator: "、").count <= 760,
                  "AppInventory.compactSummaryLines prioritizes default handlers, running apps and stays bounded")
        let withApps = LiveDecision.directive(guide: false, json: false, appSummary: inventory.compactSummaryLines.joined(separator: "、"))
        let withoutApps = LiveDecision.directive(guide: false, json: false)
        try check(withApps.contains("DemoBrowser[default-browser]") && !withoutApps.contains("本机已安装应用能力摘要"),
                  "LiveDecision.directive includes app capability summary only when provided")

        // Tolerant optional-field decoding for Live delegate_task while still blocking extra keys/bad scopes
        let withNulls = LiveDecision.decode(#"{"goal":"搜柯南","site":null,"scope":"","detail":"normal","query":"名侦探柯南"}"#, function: "delegate_task")
        try check(withNulls?.kind == .delegate && withNulls?.site == nil && withNulls?.scope == nil &&
                  withNulls?.detail == nil && withNulls?.query == "名侦探柯南",
                  "null/empty optional fields and query-without-scope decode cleanly")
        let appScoped = LiveDecision.decode(#"{"goal":"在优酷搜柯南","site":"优酷","scope":"app","query":"名侦探柯南","detail":"dense"}"#, function: "delegate_task")
        try check(appScoped?.kind == .delegate && appScoped?.site == nil && appScoped?.scope == .app &&
                  appScoped?.query == "名侦探柯南" && appScoped?.detail == .dense,
                  "app-scoped search drops redundant site instead of rejecting delegate_task")
        let pageScoped = LiveDecision.decode(#"{"goal":"在1688搜袜子","site":"1688","scope":"page","query":"袜子"}"#, function: "delegate_task")
        try check(pageScoped?.site == "1688" && pageScoped?.scope == .page && pageScoped?.query == "袜子",
                  "page-scoped site search preserves site and query")
        try check(LiveDecision.decode(#"{"goal":"搜","scope":"bogus"}"#, function: "delegate_task") == nil &&
                  LiveDecision.decode(#"{"goal":"搜","approve":true}"#, function: "delegate_task") == nil,
                  "invalid scope and unauthorized extra keys still fail closed")
        let answerWithNullGoal = LiveDecision.decode(#"{"text":"正在加载","goal":null}"#, function: "answer_user")
        let answerWithReplyKey = LiveDecision.decode(#"{"reply":"好的"}"#, function: "answer_user")
        try check(answerWithNullGoal == .init(kind: .answer, text: "正在加载") &&
                  answerWithReplyKey == .init(kind: .answer, text: "好的") &&
                  LiveDecision.decode(#"{"reply":"好的","approve":true}"#, function: "answer_user") == nil,
                  "read-only answer_user ignores null extra keys and supports reply fallback while still blocking non-null extra keys")

        // ActionFeedback: BACKSPACE on an empty placeholder field must never report false-positive change
        let practiceFrame = try Practice().render(includeAX: false)
        let box = CGRect(x: 400, y: 50, width: 320, height: 36)
        let emptyAX = AXContext(windowTitle: "优酷", windowFrame: practiceFrame.bounds, items: [],
                                focusedRole: "AXTextField", secure: false, focusedFrame: box,
                                scrollAreas: [], focusedIsEmpty: true)
        let beforeEmpty = Observation(pid: 99, bundle: "test.video", name: "优酷", windowID: 1,
                                      bounds: practiceFrame.bounds, ax: emptyAX, picture: practiceFrame.picture,
                                      captured: Date(), isDesktop: true, windowBounds: practiceFrame.bounds)
        let bsFeedback = ActionFeedback.compare(before: beforeEmpty, after: beforeEmpty, action: Action(kind: .key, keys: ["BACKSPACE"]))
        try check(!bsFeedback.changed && (bsFeedback.plannerHint?.contains("placeholder") == true) &&
                  beforeEmpty.modelContext.contains("placeholder"),
                  "empty focused field reports placeholder hint and never loops on BACKSPACE")

        // Normalized strategy / relation / topic decoding + sanitizeOperateArguments decision_required stripping
        let normalizedDelegate = LiveDecision.decode(
            #"{"goal":"继续排版","relation":" followUp ","strategy":" PARALLEL "}"#,
            function: "delegate_task"
        )
        let snakeFollow = LiveDecision.decode(
            #"{"goal":"继续排版","relation":"follow_up","strategy":"direct"}"#,
            function: "delegate_task"
        )
        let normalizedTopic = LiveDecision.decode(#"{"text":"当前第 3 页","topic":" INDEPENDENT "}"#, function: "answer_user")
        try check(normalizedDelegate?.relation == .followUp && normalizedDelegate?.strategy == .parallel &&
                  snakeFollow?.relation == .followUp && snakeFollow?.strategy == .direct &&
                  normalizedTopic?.topic == .independent,
                  "normalizes strategy, relation and topic case/whitespace")
        try check(LiveDecision.diagnoseFailure(#"{"goal":"x","strategy":"bogus"}"#, function: "delegate_task") == "bad_strategy" &&
                  LiveDecision.diagnoseFailure(#"{"goal":"x","relation":"bogus"}"#, function: "delegate_task") == "bad_relation" &&
                  LiveDecision.diagnoseFailure(#"{"text":"x","topic":"bogus"}"#, function: "answer_user") == "bad_topic",
                  "diagnoses bad strategy, relation and topic")
        let sanitizedClick = ReplyStream.sanitizeOperateArguments(#"{"kind":"click","x":100,"y":200,"decision_required":false}"#)
        let parsedClick = try Core.parse(sanitizedClick)
        try check(!sanitizedClick.contains("decision_required") && parsedClick.decision_required == nil &&
                  parsedClick == (try Core.parse(#"{"kind":"click","x":100,"y":200}"#)),
                  "sanitizeOperateArguments strips decision_required from non-ask actions")
        let sanitizedAsk = ReplyStream.sanitizeOperateArguments(#"{"kind":"ask","question":"选哪项？","decision_required":true}"#)
        try check(try Core.parse(sanitizedAsk).decision_required == true,
                  "sanitizeOperateArguments preserves decision_required on ask")
    }
}
