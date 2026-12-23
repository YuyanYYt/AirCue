import Foundation

@MainActor enum LiveReceiptLogTests {
    static func run() throws {
        try replaySpeechOverlap()
        try replayBackgroundJob()
        try replayRejectedJobs()
        typealias Event = [String:Any]
        let tracker = LiveToolReceipts()
        var lines = [(String, [String:String])]()
        tracker.report = { stage, _, _, fields in lines.append((stage, fields)) }
        func request(_ turn: Int) -> LiveRequest {
            .init(epoch:turn, utterance:"private prompt", decision:.init(kind:.delegate, text:"private label"),
                  callID:"private-call-\(turn)", anchor:.init())
        }
        func send(_ r: LiveRequest, current:Bool) throws -> String {
            let call = r.callID!
            let invocation: Event = ["type":"function_call", "call_id":call]
            tracker.receive(["type":"conversation.item.created", "item":invocation], turn:r.epoch)
            tracker.receive(["type":"response.function_call_arguments.done", "call_id":call,
                             "name":"delegate_task", "arguments":"private args"], turn:r.epoch)
            var wire = Event()
            let packet = r.receipt(state:.completed, outcome:"private result", steps:1)!
            try tracker.send(packet, for:r, status:"completed", current:current) { wire = $0 }
            let item = wire["item"] as? Event
            try check(item?["call_id"] as? String == call && lines.last?.0 == "live.receipt.sent" &&
                      lines.last?.1["item_seen"] == "true" && lines.last?.1["args_seen"] == "true",
                      "an emitted receipt preserves the actual ID and is not yet an acknowledgement")
            guard let id = wire["event_id"] as? String else { throw Failure.failed("no event ID") }
            return id
        }
        let first = request(1), second = request(2)
        let id1 = try send(first, current:true)
        let id2 = try send(second, current:true)
        try check(id1 != id2, "requests need independent event IDs")
        let ack: Event = ["type":"conversation.item.created",
                          "item":["type":"function_call_output", "call_id":second.callID!]]
        tracker.receive(ack, turn:3)
        tracker.receive(ack, turn:3)
        try check(lines.filter { $0.0 == "live.receipt.ack" }.count == 1 && lines.last?.1["turn"] == "2",
                  "late and duplicate service acknowledgements stay bound to the original request")
        let handledReject = tracker.receive(["type":"error", "error":["event_id":id1, "message":"Unknown function ID private-call-1"]],
                        turn:3)
        try check(handledReject && lines.last?.0 == "live.receipt.rejected" && lines.last?.1["turn"] == "1" &&
                  lines.last?.1["reason"] == "unknown_function_id" && lines.last?.1["current"] == "true" &&
                  lines.last?.1["match"] == "event", "a rejected receipt retains its turn after interruption and suppresses redundant HUD error")
        let handledDuplicate = tracker.receive(["type":"error", "error":["message":"Unknown function id private-call-1"]], turn:3)
        try check(handledDuplicate, "late duplicate unknown_function_id referencing a consumed call is also suppressed cleanly")
        _ = try send(request(3), current:true)
        let handledByCall = tracker.receive(["type":"error", "error":["message":"Unknown function id private-call-3"]], turn:3)
        try check(handledByCall && lines.last?.1["match"] == "call", "correlate providers that report a call but no event ID")
        _ = try send(request(4), current:true)
        let unrelated = tracker.receive(["type":"error", "error":["message":"Unknown function id private-call-40"]], turn:5)
        try check(!unrelated && lines.last?.1["match"] == "none", "call prefix may not release another job")
        let stale = tracker.receive(["type":"error", "error":["event_id":"absent","call_id":"private-call-4",
                                     "message":"Unknown function ID"]], turn:5)
        try check(!stale && lines.last?.1["match"] == "none", "unmatched event ID beats a matching call")
        let handledUnmatched = tracker.receive(["type":"error", "error":["message":"private error", "code":"password=secret"]], turn:5)
        try check(!handledUnmatched && lines.last?.0 == "live.error" && lines.last?.1["match"] == "none",
                  "unmatched errors cannot reject an unrelated pending call and remain surfaced")
        tracker.reset()
        try check(lines.last?.0 == "live.receipt.unconfirmed" && lines.last?.1["turn"] == "4",
                  "disconnection is not delivery")
        let events = String(describing:lines)
        try check(!events.contains("private") && !events.contains("secret") && !events.contains(id1),
                  "no provider IDs, prompt, raw errors or tool arguments in diagnostics")
        let takeover = request(7).delegated(goal:"已交给执行器",keepCall:false)
        var forwarded = [Event]()
        tracker.registerTakeover(takeover)
        tracker.registerTakeover(takeover)
        tracker.stageResult(takeover,state:.completed,outcome:"done",steps:3)
        tracker.flushJobSummaries(ifIdle:false,turn:8) { forwarded.append($0) }
        try check(forwarded.isEmpty, "no background sync during an interruption")
        for _ in 0..<2 { tracker.flushJobSummaries(ifIdle:true,turn:8) { forwarded.append($0) } }
        try check(forwarded.count == 1 && (forwarded.first?["item"] as? Event)?["role"] as? String == "assistant",
                  "expired direct call gets one independent final result, never a second tool reply")
        print("PASS Live receipt acknowledgement, rejection, interruption, disconnect and redaction")
    }

    private static func replayBackgroundJob() throws {
        typealias Event = LiveToolReceipts.Event
        let receipts = LiveToolReceipts()
        let job = LiveRequest(epoch: 1, utterance: "private", decision: .init(kind: .delegate, text: "private"),
                              callID: "first", anchor: .init())
        let next = LiveRequest(epoch: 2, utterance: "new", decision: .init(kind: .answer, text: "ok"),
                               callID: "second", anchor: .init())
        var wire = [Event]()
        func transmit(_ event: Event) { wire.append(event) }
        func flush(_ idle: Bool) { receipts.flushJobSummaries(ifIdle: idle, turn: 2, via: transmit) }
        func acknowledge(_ call: String, status: String = "completed") {
            let item: Event = ["type":"function_call_output", "call_id":call, "status":status]
            receipts.receive(["type":"conversation.item.created", "item":item], turn: 2)
        }
        func payload(_ item: Event, output: Bool) throws -> Event {
            let content = item["content"] as? [Event]
            guard let json = (output ? item["output"] : content?.first?["text"]) as? String,
                  let body = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? Event
            else { throw Failure.failed("invalid job payload") }
            return body
        }
        try receipts.accept(job, current: true, via: transmit)
        try receipts.accept(job, current: true, via: transmit)
        try receipts.accept(next, current: true, via: transmit)
        guard wire.count == 1, let item = wire[0]["item"] as? Event
        else { throw Failure.failed("only a single queued job has an acceptance") }
        let accepted = try payload(item, output: true)
        try check(item["type"] as? String == "function_call_output" && item["call_id"] as? String == job.callID &&
                  accepted["status"] as? String == "accepted" && accepted["job_id"] as? String == job.id.uuidString,
                  "acceptance carries no claim of completion")
        let old = LiveRequest(id:job.id, epoch:job.epoch, utterance:"private", decision:.init(kind:.click,text:"old"),
                              callID:"old-click",anchor:.init())
        try check(!old.sameCall(as:job), "a follow-up shares the task but never the previous call")
        receipts.stageResult(old, state:.failed, outcome:"stale", steps:1)
        receipts.stageResult(job, state: .running, outcome: "ignore", steps: 1)
        receipts.stageResult(job, state: .completed, outcome: "first outcome", steps: 2)
        receipts.stageResult(job, state: .failed, outcome: "duplicate", steps: 3)
        acknowledge("first", status: "in_progress")
        flush(true)
        acknowledge("first")
        flush(false)
        try check(wire.count == 1, "do not publish before acknowledgement or during speech")
        let reply = next.receipt(state: .completed, outcome: "ok", steps: 0)!
        try receipts.send(reply, for: next, status: "completed", current: true, via: transmit)
        flush(true)
        try check(wire.count == 2, "do not interrupt a newer tool receipt")
        acknowledge("second")
        flush(true)
        flush(true)
        try receipts.accept(job, current: true, via: transmit)
        try receipts.send(reply, for: next, status: "completed", current: true, via: transmit)
        guard wire.count == 3, let summary = wire.last?["item"] as? Event
        else { throw Failure.failed("one final summary, never a second function output") }
        let record = try payload(summary, output: false)
        try check(wire.allSatisfy { $0["type"] as? String == "conversation.item.create" } &&
                  summary["type"] as? String == "message" && summary["role"] as? String == "assistant" &&
                  summary["call_id"] == nil && record["type"] as? String == "job_result" &&
                  record["job_id"] as? String == job.id.uuidString && record["status"] as? String == "completed" &&
                  record["observed_state"] as? String == "first outcome",
                  "independent context preserves the job and never starts a response")
    }

    private static func replayRejectedJobs() throws {
        typealias Event = LiveToolReceipts.Event
        for failure in ["stale", "rejected", "disconnect", "transport", "result", "mismatch"] {
            let receipts = LiveToolReceipts()
            let job = LiveRequest(epoch: 1, utterance: "test", decision: .init(kind: .steer, text: "new"),
                                  callID: "private-call", anchor: .init())
            var packets = [Event]()
            func transmit(_ event: Event) throws {
                if failure == "transport" || failure == "result" && !packets.isEmpty {
                    throw DiveError("test only")
                }
                packets.append(event)
            }
            if failure == "mismatch" {
                let wrong = ["item":["type":"function_call_output", "call_id":"other"]]
                try receipts.send(wrong, for: job, status: "completed", current: true, via: transmit)
            } else {
                do { try receipts.accept(job, current: failure != "stale", via: transmit) }
                catch { if failure != "transport" { throw error } }
            }
            let initial = packets.count
            if failure == "disconnect" { receipts.reset() }
            if failure == "rejected" {
                let error: Event = ["event_id":packets.first?["event_id"] as? String ?? "", "message":"Unknown function ID"]
                receipts.receive(["type":"error", "error":error], turn: 1)
            }
            let ack: Event = ["type":"function_call_output", "call_id":"private-call"]
            receipts.receive(["type":"conversation.item.created", "item":ack], turn: 2)
            receipts.stageResult(job, state: .stopped, outcome: "test", steps: 0)
            receipts.flushJobSummaries(ifIdle: true, turn: 2, via: transmit)
            receipts.flushJobSummaries(ifIdle: true, turn: 2) { packets.append($0) }
            try check(initial == (["stale", "transport", "mismatch"].contains(failure) ? 0 : 1) &&
                      packets.count == initial, "\(failure) cannot replay a receipt or a stale result")
        }
    }

    /// A background job can finish during new speech. A tap can also be
    /// stopped synchronously by the router's speech-start callback.
    private static func replaySpeechOverlap() throws {
        typealias Event = [String:Any]
        let router = LiveTurnRouter()
        let receipts = LiveToolReceipts()
        defer { router.reset() }
        var requests = [LiveRequest]()
        var sent = [String]()
        var skipped = [String]()
        router.onRequest = { requests.append($0) }
        receipts.report = { stage, _, _, fields in
            if stage == "live.receipt.skipped", let state = fields["status"] { skipped.append(state) }
        }
        func finish(_ request:LiveRequest, _ state:RunState) throws {
            guard let item = request.receipt(state:state, outcome:"test", steps:1) else {
                throw Failure.failed("missing test receipt")
            }
            try receipts.send(item, for:request, status:state.rawValue, current:router.isCurrent(request)) {
                guard let call = ($0["item"] as? Event)?["call_id"] as? String else {
                    throw Failure.failed("missing wire call id")
                }
                sent.append(call)
            }
        }
        func start(_ n:Int) {
            router.ingest(["type":"input_audio_buffer.speech_started", "item_id":"u\(n)"])
        }
        func respond(_ n:Int, click:Bool = false) throws -> LiveRequest {
            router.ingest(["type":"input_audio_buffer.speech_stopped", "item_id":"u\(n)"])
            router.ingest(["type":"conversation.item.input_audio_transcription.completed",
                           "item_id":"u\(n)", "transcript":"测试第\(n)步"])
            router.ingest(["type":"response.created", "response":["id":"r\(n)"]])
            let item:Event = ["type":"function_call", "call_id":"call-\(n)", "status":"completed",
                              "name":click ? "locate_click" : "delegate_task",
                              "arguments":click ? #"{"x":300,"y":420,"target":"选项"}"# : #"{"goal":"查看结果"}"#]
            let response:Event = ["id":"r\(n)", "status":"completed", "output":[item]]
            router.ingest(["type":"response.done","response":response])
            guard let request = requests.last, request.epoch == n, request.decision.kind == (click ? .click : .delegate)
            else { throw Failure.failed("unexpected test turn") }
            return request
        }
        start(1)
        let first = try respond(1)
        start(2)
        try finish(first, .completed)
        let second = try respond(2, click:true)
        var problem: Error?
        router.onSpeech = {
            do { try finish(second, .stopped) } catch { problem = error }
        }
        start(3)
        router.onSpeech = nil
        if let problem { throw problem }
        let current = try respond(3)
        try finish(current, .completed)
        try check(sent == ["call-3"] && skipped == ["completed", "stopped"],
                  "a new utterance retires both late completions and synchronous stop receipts before transmission")
    }
}
