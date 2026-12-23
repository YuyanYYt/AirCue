import Foundation

@MainActor enum LiveReceiptLogTests {
    static func run() throws {
        try replaySpeechOverlap()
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
        tracker.receive(["type":"error", "error":["event_id":id1, "message":"Unknown function ID private-call-1"]],
                        turn:3)
        try check(lines.last?.0 == "live.receipt.rejected" && lines.last?.1["turn"] == "1" &&
                  lines.last?.1["reason"] == "unknown_function_id" && lines.last?.1["current"] == "true" &&
                  lines.last?.1["match"] == "event", "a rejected receipt retains its turn after interruption")
        _ = try send(request(3), current:true)
        tracker.receive(["type":"error", "error":["message":"Unknown function id private-call-3"]], turn:3)
        try check(lines.last?.1["match"] == "call", "correlate providers that report a call but no event ID")
        _ = try send(request(4), current:true)
        tracker.receive(["type":"error", "error":["message":"private error", "code":"password=secret"]], turn:5)
        try check(lines.last?.0 == "live.error" && lines.last?.1["match"] == "none",
                  "unmatched errors cannot reject an unrelated pending call")
        tracker.reset()
        try check(lines.last?.0 == "live.receipt.unconfirmed" && lines.last?.1["turn"] == "4",
                  "disconnection is not delivery")
        let events = String(describing:lines)
        try check(!events.contains("private") && !events.contains("secret") && !events.contains(id1),
                  "no provider IDs, prompt, raw errors or tool arguments in diagnostics")
        print("PASS Live receipt acknowledgement, rejection, interruption, disconnect and redaction")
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
