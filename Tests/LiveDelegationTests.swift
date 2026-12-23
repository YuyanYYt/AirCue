import Foundation

@MainActor enum LiveDelegationTests {
    private typealias Event = [String: Any]

    static func run() async throws {
        try await negotiation()
        try await cache()
        try await turns()
        print("PASS Live capability negotiation, turn ownership, safe fallback and receipts")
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
                                                            apps: ["PrivateAppFixture"], route: mode)
            let names = (config["tools"] as? [Event])?.compactMap { $0["name"] as? String }
            let expected = mode == .liveTools ? LiveDecision.Kind.allCases.map(\.rawValue) : []
            try check(names == expected && !String(describing: config).contains("PrivateAppFixture"),
                      "realtime model has no desktop tools or private inventory")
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
            [], [call("empty", "answer_user", "")], [call("bad", "operate", #"{"kind":"click"}"#)],
            [call("duplicates", "delegate_task", #"{"goal":"A","goal":"B"}"#)],
            [call("escaped-duplicate", "delegate_task", #"{"goal":"A","\u0067oal":"B"}"#)],
            [call("extra", "delegate_task", #"{"goal":"整理","approve":true}"#)],
            [call("one"), call("two")], [message("好的，我这就处理。")]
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
        start("timeout", raw)
        let deadline = ContinuousClock.now + .seconds(3)
        while router.waiting && .now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try check(!router.waiting, "missing response ends the current turn")
        done("timeout", [call("late")])
        start("reset", raw)
        router.reset()
        done("reset", [call("closed")])
        try check(!requests.contains { $0.decision.kind == .delegate || $0.decision.kind == .steer },
                  "no desktop action for invalid, ambiguous, incomplete, untranscribed, stale or late responses")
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
}
