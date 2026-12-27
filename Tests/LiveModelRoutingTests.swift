import Foundation

@MainActor enum LiveModelRoutingTests {
    static func run() async throws {
        let prefs = fixture()
        try await routeChoices(prefs)
        try streamingReplies()
        try await reservations(prefs)
        print("PASS Live visual routing, credential isolation, WS standby, cancellation, frame order and capsule visibility")
    }

    private static func fixture() -> Preferences {
        var p = Preferences()
        p.providers = [
            .init(id:"main", name:"Video", baseURL:"https://video.example/v1", apiProtocol:.webrtc,
                  model:"vision-stream", fallbackModel:"locator", useToolCalls:true, groundingProviderID:"detail"),
            .init(id:"detail", name:"Detail", baseURL:"https://VIDEO.example/v1/", apiProtocol:.responses,
                  model:"locator", fallbackModel:"review", useToolCalls:true)
        ]
        p.activeProviderID = "main"
        p.allowWebRTCScreen = true
        return p
    }

    private static func routeChoices(_ profile: Preferences) async throws {
        let route = LiveModelRouting(profile, voiceCanSee:true)
        try check(LiveModelRouting.canWarm(profile) && route.reason == .realtime &&
                  route.stages.map(\.model) == ["vision-stream","locator","review"],
                  "two presets on one endpoint keep the WS and both HTTP tiers")
        try check(route.stages.map(\.apiProtocol) == [.webrtc,.responses,.responses], "respect each configured protocol")
        let detail = try route.nextStage(from:0, needsEvidence:false, blocked:false, madeProgress:false, needsDetail:true)
        try check(detail == 1 && route.nextStage(from:detail, needsEvidence:false, blocked:false, madeProgress:true) == 0,
                  "dense handoff uses one detail phase without losing the warm channel")
        try check(LiveModelRouting.advancesPhase(.viewport,after:.scroll) &&
                  LiveModelRouting.advancesPhase(.controls,after:.click) &&
                  LiveModelRouting.advancesPhase(.content,after:.click) &&
                  !LiveModelRouting.advancesPhase(.target,after:.click) &&
                  !LiveModelRouting.advancesPhase(.editor,after:.text) &&
                  !LiveModelRouting.advancesPhase(.focus,after:.click) &&
                  !LiveModelRouting.advancesPhase(.screen,after:.key), "only meaningful progress can downgrade")
        let l2 = try route.nextStage(from:0, needsEvidence:false, blocked:true, madeProgress:false)
        let l3 = try route.nextStage(from:l2, needsEvidence:false, blocked:true, madeProgress:false)
        try check(l2 == 1 && l3 == 2 && route.nextStage(from:l3, needsEvidence:false, blocked:true, madeProgress:false) == 2,
                  "a blocked step escalates once and never exceeds the configured budget")
        try check(route.nextStage(from:l3, needsEvidence:false, blocked:false, madeProgress:true) == 0,
                  "resume the fast path after correction")
        try check(route.nextStage(from:0, needsEvidence:true, blocked:false, madeProgress:true) == 1,
                  "a page review requested after the first WS action must use HTTP")
        for transition in [LiveModelRouting(profile, requireSiteEvidence:true),
                           LiveModelRouting(profile, deepSelection:true), LiveModelRouting(profile, voiceCanSee:false)] {
            try check(transition.stages.map(\.model) == ["locator","review"], "direct detail preserves flagship fallback")
        }
        let first = try Provider(profile, token:"local-fixture")
        let same = try await route.provider(at:2, after:first) { _ in throw Failure.failed("unnecessary vault lookup") }
        try check(same?.token == first.token && same?.preferences.model == "review", "same service retains its key")
        var cross = profile
        cross.providers[1].baseURL = "https://independent.example/v2"
        let independent = LiveModelRouting(cross, voiceCanSee:true)
        try check(independent.reason == .independent && independent.stages.map(\.model) == ["locator","review"],
                  "an independent HTTP locator is selected immediately and retains its own fallback")
        let external = try await independent.provider(at:0, after:first) { try Provider($0, token:"independent-fixture") }
        try check(external?.token == "independent-fixture", "never forward a primary key across endpoints")
        do {
            _ = try await independent.provider(at:0, after:first) { _ in throw DiveError("missing key") }
            throw Failure.failed("a missing secondary credential must not reuse the primary one")
        } catch is DiveError {}
        var disabled = profile
        disabled.allowWebRTCScreen = false
        try check(!LiveModelRouting.canWarm(disabled) && LiveModelRouting(disabled, voiceCanSee:true).reason == .visualFallback,
                  "a video-capable session cannot override sharing consent")
        disabled.providers[0].apiProtocol = .realtime
        try check(LiveModelRouting.canWarm(disabled), "a separate visual WebSocket with system ASR is eligible")
        disabled.providers[0].capabilities.supportsVision = false
        try check(!LiveModelRouting.canWarm(disabled), "declared audio-only model cannot be used for vision")
        disabled = profile
        disabled.autoEscalate = false
        let manual = LiveModelRouting(disabled)
        try check(manual.nextStage(from:0, needsEvidence:false, blocked:true, madeProgress:false) == 0,
                  "disabled automatic escalation is respected")
        var only = profile
        only.providers[0].groundingProviderID = nil
        only.providers[0].fallbackModel = ""
        try check(LiveModelRouting(only, voiceCanSee:false).stages.isEmpty, "no alternate model means no screen upload")
        try rejects("never fake website evidence when no HTTP model is available") {
            _ = try LiveModelRouting(only).nextStage(from:0, needsEvidence:true, blocked:false, madeProgress:false)
        }
        only.providers[0].apiProtocol = .responses
        try check(LiveModelRouting(only).reason == .http && !LiveModelRouting.canWarm(only), "pure HTTP remains unchanged")
        try check(LiveModelRouting.hasDedicatedGroundingVL(profile),
                  "same-endpoint HTTP grounding tier counts as dedicated grounding VL")
        var noGrounding = profile
        noGrounding.providers[0].groundingProviderID = nil
        noGrounding.providers[0].fallbackModel = ""
        try check(!LiveModelRouting.hasDedicatedGroundingVL(noGrounding),
                  "realtime-only profile has no dedicated grounding VL")
        var slowDirectorOnly = profile
        slowDirectorOnly.dualBrainEnabled = true
        slowDirectorOnly.providers[1].thinking = .high
        slowDirectorOnly.providers[1].fallbackModel = ""
        slowDirectorOnly.directorProviderID = "detail"
        slowDirectorOnly.directorModel = "locator"
        try check(!LiveModelRouting.hasDedicatedGroundingVL(slowDirectorOnly),
                  "thinking director alone does not qualify as fast Turn-1 grounding VL")
        var thinkingBackup = profile
        thinkingBackup.providers[1].thinking = .medium
        let thinkingRoute = LiveModelRouting(thinkingBackup, voiceCanSee: true)
        try check(thinkingRoute.stages.count == 3 && thinkingRoute.stages[2].activeProvider.thinking == .medium,
                  "backup escalation tier respects grounding preset thinking config")
        try check(!LiveModelRouting.transportInterrupted(URLError(.cancelled)) &&
                  !LiveModelRouting.transportInterrupted(URLError(.serverCertificateUntrusted)) &&
                  LiveModelRouting.transportInterrupted(URLError(.networkConnectionLost)), "only transport interruptions can retry")
    }

    private static func streamingReplies() throws {
        func completed(_ args: String, second: Bool = false) throws -> RealtimeEventAccumulator {
            var stream = RealtimeEventAccumulator()
            try stream.ingest(["type":"response.text.delta","delta":"准备核对"])
            let call = ["type":"function_call","call_id":"job","name":"operate","arguments":args]
            try stream.ingest(["type":"response.done","response":["status":"completed","output":second ? [call,call] : [call]]])
            return stream
        }
        let query = try completed(#"{"kind":"search","scope":"page","site":"library.test","text":"小岛","intent":"找书"}"#)
        let decoded = try query.finishCommands()
        try check(decoded.callID == "job" && decoded.commands == [.action(Action(kind:.search, text:"小岛", scope:.page, site:"library.test"))] &&
                  query.thinkingMetadata().intent == "找书", "a single tool with prose keeps its scope and metadata")
        for payload in [#"{"kind":"click","x":9,"x":200,"y":16}"#, #"{"kind":"click","x":22"#,
                        #"{"kind":"click","x":1,"y":2}{"kind":"click","x":10,"y":20}"#] {
            try rejects("do not repair duplicate keys, truncated or multiple actions") {
                _ = try completed(payload).finishCommands()
            }
        }
        try rejects("duplicate final tool calls") { _ = try completed(#"{"kind":"wait","ms":50}"#, second:true) }
        try rejects("a delta without a terminal event cannot act") {
            var stream = RealtimeEventAccumulator()
            try stream.ingest(["type":"response.function_call_arguments.delta","name":"operate","delta":#"{"kind":"wait","ms":50}"#])
            _ = try stream.finishCommands()
        }
    }

    private final class Wire: RealtimePlannerSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var received = 0
        private var waitForGreeting = true
        var sent: [String] { lock.withLock { events } }
        func record(_ value:String) { lock.withLock { events.append(value) } }
        func release() { lock.withLock { waitForGreeting = false } }
        func connect() { record("connect") }
        func close() { record("close") }
        func sendCancelBestEffort() { record("cancel") }
        func sendJSON(_ object:[String:Any]) async throws {
            let item = object["item"] as? [String:Any]
            record(item?["type"] as? String ?? object["type"] as? String ?? "unknown")
        }
        func receiveJSON(timeoutSec:Double) async throws -> [String:Any] {
            let step = lock.withLock { received += 1; return received }
            if step == 1 { return ["type":"session.created"] }
            if step == 2 {
                for _ in 0..<1000 where lock.withLock({ waitForGreeting }) {
                    try await Task.sleep(for:.milliseconds(1))
                }
                try Task.checkCancellation()
                return ["type":"session.updated"]
            }
            let call = ["type":"function_call","name":"operate","call_id":"action-\(step)",
                        "arguments":#"{"kind":"click","x":120,"y":600,"target":"示例"}"#]
            return ["type":"response.done","response":["status":"completed","output":[call]]]
        }
    }

    private static func reservations(_ profile: Preferences) async throws {
        let provider = try Provider(profile, token:"fixture")
        let wire = Wire()
        let planner = RealtimeVideoPlanner(openSocket:{ _ in wire })
        planner.onVideoTransmissionChanged = { wire.record($0 ? "hide" : "show") }
        let frame = try Practice().render()
        let preparing = Task { await planner.warmUp(provider:provider) }
        for _ in 0..<1000 where !wire.sent.contains("session.update") { try await Task.sleep(for:.milliseconds(1)) }
        await planner.warmUp(provider:provider)
        try check(wire.sent == ["connect","session.update"], "coalesce prewarm requests without sending user content")
        let first = Task {
            try await planner.planStreaming(provider:provider, goal:"第一步", frame:frame, history:[], apps:[]) { event in
                if case .thinking(_, _, let label) = event { wire.record(label ?? "missing") }
            }
        }
        try await Task.sleep(for:.milliseconds(10))
        wire.release()
        _ = try await first.value
        await preparing.value
        _ = try await planner.plan(provider:provider, goal:"第一步", frame:frame, history:[], apps:[])
        let turn = ["hide", "input_audio_buffer.append", "input_image_buffer.append", "input_audio_buffer.commit",
                    "show", "message", "response.create"]
        try check(wire.sent == ["connect","session.update"] + turn + ["示例","function_call_output"] + turn,
                  "claim an in-flight standby, reuse it, pair audio before every image and hide only during frame sends")
        await planner.resetSession(discardStandby:true)
        try check(wire.sent.last == "close", "release the active connection")
        let interrupted = Wire()
        let cancelPlanner = RealtimeVideoPlanner(openSocket:{ _ in interrupted })
        let preparingAgain = Task { await cancelPlanner.warmUp(provider:provider) }
        for _ in 0..<1000 where !interrupted.sent.contains("session.update") { try await Task.sleep(for:.milliseconds(1)) }
        await cancelPlanner.resetSession(discardStandby:true)
        await preparingAgain.value
        try check(interrupted.sent.contains("close") && !interrupted.sent.contains("input_image_buffer.append"),
                  "profile changes cancel a pending handshake without uploading anything")
    }
}
