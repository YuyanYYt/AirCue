import AppKit
import CoreGraphics
import Foundation

/// Comprehensive offline regression suite for v0.7.0 Wave B+ (Blocks B+1 through B+8).
enum LiveWave11V070WaveBPlusTests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("Wave11 WaveB+ test failed: \(message)") }
    }

    private static func makeTestImage(width: Int = 64, height: Int = 48, r: UInt8 = 120, g: UInt8 = 130, b: UInt8 = 140) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = r
            bytes[i + 1] = g
            bytes[i + 2] = b
            bytes[i + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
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
            throw DiveError("failed to synthesize test CGImage")
        }
        return cg
    }

    private static func makeObservation(
        pid: pid_t = 777,
        bundle: String = "com.tencent.xinWeChat",
        name: String = "WeChat",
        windowID: CGWindowID = 42,
        title: String = "微信",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1280, height: 800),
        r: UInt8 = 120
    ) throws -> Observation {
        let cg = try makeTestImage(r: r)
        let picture = try Picture(cg)
        let ax = AXContext(
            windowTitle: title,
            windowFrame: bounds,
            items: [],
            focusedRole: "AXWindow",
            secure: false,
            focusedFrame: nil
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: picture,
            captured: Date(),
            captureRoute: "test",
            isDesktop: true,
            windowBounds: bounds
        )
    }

    @MainActor
    static func run(base: URL) async throws {
        _ = base
        try test1CompatibleCallReplyUIAndEarlyAim()
        try test2ReadOnlyKVSnapshotImageFirstAndBubbleStripping()
        try test3LiveAdvisoryBadgeAndProgressRelocation()
        try await test4BudgetPolicyTelemetryGovernorHedgeAndFourLanePools()
        try test5SpeechLedgerPauseTicketAndInterruptBus()
        try test6SpeculativeCommitValidatorAndBuffer()
        try test7ToolSayScannerAndExecutionProgressPanel()
        try test8CropInvertHeadphoneEchoGateAndWarmHTTP()
        print("PASS LiveWave11V070WaveBPlusTests (8 Wave B+ domains)")
    }

    // MARK: - 1. Rust CompatibleCall FFI (`say`/`reply_ui`), Standalone & Companion `reply_ui`, 5-Kind `peekEarlyAim`

    private static func test1CompatibleCallReplyUIAndEarlyAim() throws {
        // Rust FFI CompatibleCall accepts optional `say` and `reply_ui` while stripping them into clean Action.
        let withSayAndReplyUI = #"{"kind":"click","x":320,"y":480,"button":"left","count":1,"say":"正在打开设置","reply_ui":{"target":"r1","move":"left"}}"#
        let parsedDirect = try Core.parse(withSayAndReplyUI)
        try check(parsedDirect.kind == .click && parsedDirect.x == 320 && parsedDirect.y == 480,
                  "Rust FFI CompatibleCall accepts optional say & reply_ui")

        // Strict Action JSONDecoder / sanitizeSingleOperateObject strips `say` and `reply_ui`.
        let sanitized = ReplyStream.sanitizeOperateArguments(withSayAndReplyUI)
        try check(!sanitized.contains("\"say\"") && !sanitized.contains("\"reply_ui\""),
                  "sanitizeOperateArguments strips say & reply_ui before strict Rust parse")
        let parsedSanitized = try Core.parse(sanitized)
        try check(parsedSanitized.kind == .click && parsedSanitized.x == 320,
                  "sanitized operate payload parses cleanly")

        // Rust FFI still rejects genuinely unknown fields via strict Action / CompatibleCall rules.
        var rejectedUnknown = false
        do {
            _ = try Core.parse(#"{"kind":"click","x":100,"y":200,"totally_unknown_xyz":123}"#)
        } catch {
            rejectedUnknown = true
        }
        try check(rejectedUnknown, "Rust FFI rejects genuinely unknown fields")

        // PlannerTurnMetadata extracts both `operateSay` and `companionReplyUI`.
        let meta = ReplyStream.plannerMetadata(from: withSayAndReplyUI)
        try check(meta.operateSay == "正在打开设置" && meta.companionReplyUI?.move == .left && meta.companionReplyUI?.resolvedTarget == "r1",
                  "PlannerTurnMetadata extracts operateSay and companionReplyUI")

        // Standalone `"kind":"reply_ui"` is intercepted cleanly in ReplyStream.commands() BEFORE CommandTokenizer.parse.
        var standaloneStream = ReplyStream(isToolMode: true)
        try standaloneStream.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c_ui","function":{"name":"operate","arguments":"{\"kind\":\"reply_ui\",\"target\":\"r1\",\"anchor\":\"top_right\",\"size\":\"large\",\"summary\":\"已移到右上角并放大\"}"}}]}}]}"#.utf8))
        try standaloneStream.add(Data(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#.utf8))
        let standaloneCmds = try standaloneStream.commands()
        try check(standaloneCmds.count == 3, "standalone reply_ui emits [.replyUI, .speech, .done], got \(standaloneCmds.count)")
        if case .replyUI(let spec) = standaloneCmds[0] {
            try check(spec.anchor == .topRight && spec.size == .large && spec.resolvedTarget == "r1",
                      "standalone reply_ui parsed exact spec")
        } else {
            try check(false, "expected .replyUI as first decoded command")
        }
        if case .speech(let summary) = standaloneCmds[1], case .action(let doneAct) = standaloneCmds[2] {
            try check(summary == "已移到右上角并放大" && doneAct.kind == .done,
                      "standalone reply_ui attaches summary speech and done action")
        } else {
            try check(false, "expected trailing speech + done for standalone reply_ui")
        }

        // Tool schema includes optional `say`, `reply_ui`, and `reply_ui` kind with `required == ["kind"]`.
        let toolDef = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: false)
        let params = (toolDef["function"] as? [String: Any])?["parameters"] as? [String: Any]
        let props = params?["properties"] as? [String: Any]
        let reqFields = params?["required"] as? [String] ?? []
        let kindEnum = (props?["kind"] as? [String: Any])?["enum"] as? [String] ?? []
        try check(props?["say"] != nil && props?["reply_ui"] != nil && kindEnum.contains("reply_ui") && reqFields == ["kind"],
                  "actionParameters appends optional say/reply_ui and reply_ui kind while keeping required=[kind]")
        try check(ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines).count <= 140,
                  "message0StaticDelta remains <= 140 chars")

        // 5-kind read-only `peekEarlyAim()`
        func streamArgs(_ rawArgs: String) throws -> ReplyStream {
            var rs = ReplyStream(coordinateSpace: .norm1000)
            let escaped = rawArgs.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            try rs.add(Data("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"a1\",\"function\":{\"name\":\"operate\",\"arguments\":\"\(escaped)\"}}]}}]}".utf8))
            return rs
        }
        var aimClick = try streamArgs(#"{"kind":"click","x":120,"y":340,"#)
        try check(aimClick.peekEarlyAim() == EarlyAim(kind: .click, x: 120, y: 340) && aimClick.peekEarlyAim() == nil,
                  "peekEarlyAim emits click once")
        var aimScroll = try streamArgs(#"{"kind":"scroll","x":500,"y":600,"dy":-200,"#)
        try check(aimScroll.peekEarlyAim() == EarlyAim(kind: .scroll, x: 500, y: 600),
                  "peekEarlyAim emits scroll")
        var aimHover = try streamArgs(#"{"kind":"follow","x":410,"y":290,"w":80,"#)
        try check(aimHover.peekEarlyAim() == EarlyAim(kind: .hover, x: 410, y: 290),
                  "peekEarlyAim emits hover/follow")
        var aimText = try streamArgs(#"{"kind":"text","x":300,"y":700,"text":"hi","#)
        try check(aimText.peekEarlyAim() == EarlyAim(kind: .text, x: 300, y: 700),
                  "peekEarlyAim emits text when coordinates present")
        // Drag waits until BOTH `from` and `to` are closed!
        var aimDragPartial = try streamArgs(#"{"kind":"drag","from":{"x":100,"y":200},"to":{"x":500,"#)
        try check(aimDragPartial.peekEarlyAim() == nil, "peekEarlyAim waits until drag `to` is closed")
        var aimDragFull = try streamArgs(#"{"kind":"drag","from":{"x":100,"y":200},"to":{"x":500,"y":600},"#)
        try check(aimDragFull.peekEarlyAim() == EarlyAim(kind: .drag, x: 100, y: 200, toX: 500, toY: 600),
                  "peekEarlyAim emits drag with from+to once both closed")
    }

    // MARK: - 2. `ReadOnlyKVPrefixSnapshot`, `imageFirst: true`, & `【当前助手气泡` Stripping

    private static func test2ReadOnlyKVSnapshotImageFirstAndBubbleStripping() throws {
        let kv = SharedVisionKVSession()
        let sig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "gpt-5-mini",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: true,
            withElements: true
        )
        try check(kv.readOnlySnapshot(matching: sig) == nil, "uninitialized KV returns nil snapshot")
        _ = kv.ensureSystemPrompt("SYS-LOCKED", signature: sig)
        kv.updateScratchpadSnapshot(epoch: 3, rawText: "草稿=周报")
        kv.commitTurn(userText: "第一步", image: nil, previousImage: nil, assistantReply: "{\"kind\":\"wait\",\"ms\":100}", stepTag: "s1")

        let genBefore = kv.currentGeneration
        let epochBefore = kv.prefixEpoch
        let turnsBefore = kv.turnCount

        guard let snap = kv.readOnlySnapshot(matching: sig) else {
            throw DiveError("expected valid ReadOnlyKVPrefixSnapshot")
        }
        try check(snap.scratchpadEpoch == 3 && snap.kvGeneration == genBefore && snap.turns.count == turnsBefore,
                  "ReadOnlyKVPrefixSnapshot captures exact epochs and turns")

        let img = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let chatMsgs = SharedVisionKVSession.buildChatMessages(from: snap, userText: "点一下", image: img, previousImage: nil, imageFirst: true)
        let chatLastParts = (chatMsgs.last?["content"] as? [[String: Any]]) ?? []
        try check(chatLastParts.count == 2 &&
                  (chatLastParts[0]["type"] as? String) == "image_url" &&
                  (chatLastParts[1]["type"] as? String) == "text",
                  "buildChatMessages(from:..., imageFirst: true) places image BEFORE text")

        let respBuilt = SharedVisionKVSession.buildResponsesInput(from: snap, userText: "点一下", image: img, previousImage: nil, imageFirst: true)
        let respLastParts = (respBuilt.input.last?["content"] as? [[String: Any]]) ?? []
        try check(respLastParts.count == 2 &&
                  (respLastParts[0]["type"] as? String) == "input_image" &&
                  (respLastParts[1]["type"] as? String) == "input_text",
                  "buildResponsesInput(from:..., imageFirst: true) places input_image BEFORE input_text")

        // Multi-frame imageFirst: true with extraImages + previousImage + liveImage all present
        let extraImg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x11])
        let prevImg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x12])
        let multiChat = SharedVisionKVSession.buildChatMessages(
            from: snap,
            userText: "对比三帧后点发送",
            image: img,
            previousImage: prevImg,
            extraImages: [extraImg],
            extraImageLabels: ["【历史参考帧】"],
            imageFirst: true
        )
        let multiChatParts = (multiChat.last?["content"] as? [[String: Any]]) ?? []
        try check(multiChatParts.count == 7 &&
                  (multiChatParts[0]["text"] as? String) == "【历史参考帧】" &&
                  (multiChatParts[1]["type"] as? String) == "image_url" &&
                  (multiChatParts[3]["type"] as? String) == "image_url" &&
                  (multiChatParts[5]["type"] as? String) == "image_url" &&
                  (multiChatParts[6]["type"] as? String) == "text" &&
                  (multiChatParts[6]["text"] as? String) == "对比三帧后点发送",
                  "buildChatMessages(from:..., imageFirst: true) keeps extraImages + previousImage + liveImage ahead of trailing user text")

        let multiResp = SharedVisionKVSession.buildResponsesInput(
            from: snap,
            userText: "对比三帧后点发送",
            image: img,
            previousImage: prevImg,
            extraImages: [extraImg],
            extraImageLabels: ["【历史参考帧】"],
            imageFirst: true
        )
        let multiRespParts = (multiResp.input.last?["content"] as? [[String: Any]]) ?? []
        try check(multiRespParts.count == 7 &&
                  (multiRespParts[0]["text"] as? String) == "【历史参考帧】" &&
                  (multiRespParts[1]["type"] as? String) == "input_image" &&
                  (multiRespParts[3]["type"] as? String) == "input_image" &&
                  (multiRespParts[5]["type"] as? String) == "input_image" &&
                  (multiRespParts[6]["type"] as? String) == "input_text" &&
                  (multiRespParts[6]["text"] as? String) == "对比三帧后点发送",
                  "buildResponsesInput(from:..., imageFirst: true) keeps extraImages + previousImage + liveImage ahead of trailing user text")

        // Verify zero live KV mutation!
        try check(kv.currentGeneration == genBefore && kv.prefixEpoch == epochBefore && kv.turnCount == turnsBefore,
                  "ReadOnlyKVPrefixSnapshot builders perform zero mutation on live SharedVisionKVSession")

        // Also test ModelClient.request(..., imageFirst: true) vs default false.
        let client = ModelClient()
        var prefs = Preferences()
        prefs.activeProvider.baseURL = "https://api.example.com/v1"
        prefs.activeProvider.model = "gpt-5-mini"
        let prov = try Provider(prefs, token: "sk-test-token")
        let reqImgFirst = try client.request(provider: prov, input: "hello", image: img, imageFirst: true)
        let bodyImgFirst = try JSONSerialization.jsonObject(with: reqImgFirst.httpBody!) as! [String: Any]
        let msgsImgFirst = bodyImgFirst["messages"] as! [[String: Any]]
        let partsImgFirst = msgsImgFirst[1]["content"] as! [[String: Any]]
        try check((partsImgFirst[0]["type"] as? String) == "image_url" && (partsImgFirst[1]["type"] as? String) == "text",
                  "ModelClient.request(..., imageFirst: true) orders image before text")

        // Strip `【当前助手气泡` in BOTH SharedVisionKVSession and ModelClient!
        let sampleWithBubble = """
        目标：打开设置
        【当前助手气泡(自截屏不可见)】r1(latest·右上·常规·自动·[700,40,960,120])
        [OBSERVATION_ONLY]
        【当前助手气泡(自截屏不可见)】r2(earlier·左上·紧凑·黑色·[20,40,260,100])
        [/OBSERVATION_ONLY]
        当前窗口：设置
        """
        let strippedKV = SharedVisionKVSession.stripEphemeralObservations(from: sampleWithBubble)
        let strippedClient = ModelClient.stripEphemeralObservations(sampleWithBubble)
        try check(!strippedKV.contains("【当前助手气泡") && strippedKV.contains("目标：打开设置") && strippedKV.contains("当前窗口：设置"),
                  "SharedVisionKVSession strips bare and tagged 【当前助手气泡 lines")
        try check(strippedClient == strippedKV,
                  "ModelClient.stripEphemeralObservations has 100% parity with SharedVisionKVSession")
    }

    // MARK: - 3. `LiveAdvisory` Badge Normalization & Progress Relocation

    private static func test3LiveAdvisoryBadgeAndProgressRelocation() throws {
        try check(AdvisoryPhase.normalizedTitleForStrategicMatch("微信 (3)") == "微信",
                  "strips trailing unread badge (3)")
        try check(AdvisoryPhase.normalizedTitleForStrategicMatch("微信 (99+)") == "微信",
                  "strips trailing unread badge (99+)")
        try check(AdvisoryPhase.normalizedTitleForStrategicMatch("(2) 收件箱") == "收件箱",
                  "strips leading unread badge (2)")
        try check(AdvisoryPhase.normalizedTitleForStrategicMatch("报告 (2025)") == "报告 (2025)" &&
                  AdvisoryPhase.normalizedTitleForStrategicMatch("报告 (2025)") != AdvisoryPhase.normalizedTitleForStrategicMatch("报告 (2026)"),
                  "preserves 4-digit year numbers so distinct documents never collapse")

        let base = try makeObservation(title: "微信", r: 100)
        let badged = try makeObservation(title: "微信 (3)", r: 100)
        let doc2025 = try makeObservation(title: "报告 (2025)", r: 100)
        let doc2026 = try makeObservation(title: "报告 (2026)", r: 100)
        let owner = UUID()
        let v0 = AdvisoryPhase.Version(owner: owner, generation: 0, progress: 0, constraintEpoch: 0)
        guard let phase = AdvisoryPhase(base, version: v0) else {
            throw DiveError("failed to create AdvisoryPhase")
        }

        let badgeMatch = phase.evaluateStrategic(badged, version: v0)
        try check(badgeMatch.matched && badgeMatch.relocated,
                  "unread badge update matches strategic with relocated=true")
        try check(!phase.matchesTerminal(badged, version: v0),
                  "matchesTerminal strictly rejects raw title mismatch")

        let p1 = phase.evaluateStrategic(base, version: .init(owner: owner, generation: 0, progress: 1, constraintEpoch: 0))
        let p2 = phase.evaluateStrategic(base, version: .init(owner: owner, generation: 0, progress: 2, constraintEpoch: 0))
        let p3 = phase.evaluateStrategic(base, version: .init(owner: owner, generation: 0, progress: 3, constraintEpoch: 0))
        try check(p1.matched && p1.relocated && p2.matched && p2.relocated && !p3.matched,
                  "progress +1/+2 match with relocated=true; progress +3 rejected")

        guard let docPhase = AdvisoryPhase(doc2025, version: v0) else {
            throw DiveError("failed to create doc AdvisoryPhase")
        }
        try check(!docPhase.matchesStrategic(doc2026, version: v0),
                  "报告 (2025) does NOT match 报告 (2026)")
    }

    // MARK: - 4. `ExecutionBudgetPolicy`, `EndpointTelemetryGovernor`, `HedgeRaceCoordinator`, & 4-Lane Isolation

    private static func test4BudgetPolicyTelemetryGovernorHedgeAndFourLanePools() async throws {
        // ExecutionBudgetPolicy invariants
        let siwcDefault = ExecutionBudgetPolicy(isSIWC: true, isLocal: false, allowChatGPTSpeculative: false, rateLimitLevel: .normal)
        try check(!siwcDefault.allowHTTPWarm && !siwcDefault.allowL0KVWarm && !siwcDefault.allowL2Speculative &&
                  !siwcDefault.allowR2DualGrounding && !siwcDefault.allowTailHedge(imageCount: 1, thinkingOn: false) &&
                  !siwcDefault.allowContinuousAdvisory,
                  "SIWC hard disables all non-foreground/speculative lanes by default")

        let localPolicy = ExecutionBudgetPolicy(isSIWC: false, isLocal: true, allowChatGPTSpeculative: false, rateLimitLevel: .normal)
        try check(!localPolicy.allowTailHedge(imageCount: 1, thinkingOn: false) && localPolicy.allowL0KVWarm,
                  "local endpoint disables tail hedge while keeping warm/speculative")

        let paidNormal = ExecutionBudgetPolicy(isSIWC: false, isLocal: false, allowChatGPTSpeculative: false, rateLimitLevel: .normal)
        try check(paidNormal.allowTailHedge(imageCount: 1, thinkingOn: false) &&
                  !paidNormal.allowTailHedge(imageCount: 1, thinkingOn: true),
                  "thinkingOn hard disables tail hedge")

        // EndpointTelemetryGovernor 120s shedding ladder & rolling P85 adaptive delay
        let gov = EndpointTelemetryGovernor()
        let ep = "https://api.paid-test.example.com/v1"
        let t0: UInt64 = 1_000_000_000
        try check(gov.shedLevel(for: ep, nowTicks: t0) == .normal, "starts normal")
        try check(gov.recordRateLimit(endpointKey: ep, statusCode: 429, nowTicks: t0) == .shedL0L2, "1st 429 -> shedL0L2")
        try check(gov.recordRateLimit(endpointKey: ep, statusCode: 503, nowTicks: t0 + 1_000_000) == .shedR2Race, "2nd 503 -> shedR2Race")
        try check(gov.recordRateLimit(endpointKey: ep, statusCode: 529, nowTicks: t0 + 2_000_000) == .shedHedge, "3rd 529 -> shedHedge")
        try check(gov.recordRateLimit(endpointKey: ep, statusCode: 429, nowTicks: t0 + 3_000_000) == .shedAllBackground, "4th 429 -> shedAllBackground")
        // Non-sheddable 400 does not escalate
        try check(gov.recordRateLimit(endpointKey: ep, statusCode: 400, nowTicks: t0 + 4_000_000) == .shedAllBackground, "400 ignored")
        // After 120s window expires -> resets to normal
        try check(gov.shedLevel(for: ep, nowTicks: t0 + 3_000_000 + EndpointTelemetryGovernor.rateLimitWindowNs) == .normal,
                  "120s cooldown expires cleanly back to normal")

        // Rolling P85 adaptive hedge delay
        try check(gov.adaptiveHedgeDelayMs(endpointKey: ep, model: "m1", imageCount: 1) == 800 &&
                  gov.adaptiveHedgeDelayMs(endpointKey: ep, model: "m1", imageCount: 2) == 1400,
                  "ultraFast cold defaults 800ms single / 1400ms multi-image")
        for sample in [800, 900, 1000, 1400, 1500, 1600, 1750, 1800, 1900, 2200] {
            gov.recordTTFT(endpointKey: ep, model: "m1", imageCount: 1, ttftMs: sample)
        }
        let adapted = gov.adaptiveHedgeDelayMs(endpointKey: ep, model: "m1", imageCount: 1)
        try check(adapted == 1900, "rolling P85 adaptive hedge delay computes exact 1900ms, got \(adapted)")

        // HedgeRaceCoordinator single-winner zero-interleave guarantee
        final class LockedBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T
            init(_ initial: T) { storage = initial }
            func withValue<R>(_ body: (inout T) -> R) -> R {
                lock.withLock { body(&storage) }
            }
        }
        let coord = HedgeRaceCoordinator<String>()
        let cancelledBox = LockedBox<[String]>([])
        await coord.registerLane("primary") { cancelledBox.withValue { $0.append("primary") } }
        await coord.registerLane("hedge") { cancelledBox.withValue { $0.append("hedge") } }

        let preBuf = await coord.submit(laneID: "primary", event: "meta-p", isValidContentOrToolDelta: false)
        if case .buffered = preBuf {} else { try check(false, "non-delta event should buffer") }
        let hedgeBuf = await coord.submit(laneID: "hedge", event: "meta-h", isValidContentOrToolDelta: false)
        if case .buffered = hedgeBuf {} else { try check(false, "hedge non-delta should buffer") }

        let hedgeWin = await coord.submit(laneID: "hedge", event: "delta-h1", isValidContentOrToolDelta: true)
        if case .won(let flushed) = hedgeWin {
            try check(flushed == ["meta-h", "delta-h1"], "winning lane flushes only its own buffered events in order")
        } else {
            try check(false, "expected hedge to claim victory")
        }
        let primaryLate = await coord.submit(laneID: "primary", event: "delta-p1", isValidContentOrToolDelta: true)
        if case .dropped = primaryLate {} else { try check(false, "losing lane delta must be dropped") }
        let hedgeNext = await coord.submit(laneID: "hedge", event: "delta-h2", isValidContentOrToolDelta: false)
        if case .forward(let ev) = hedgeNext {
            try check(ev == "delta-h2", "winning lane forwards subsequent events")
        } else {
            try check(false, "expected winner event forward")
        }
        let cancelledSnap = cancelledBox.withValue { $0 }
        try check(cancelledSnap == ["primary"], "winning lane immediately cancels losing lane")

        // HedgeRaceCoordinator.laneFailed anti-hijack: late delta from failed lane is dropped
        let antiHijackCoord = HedgeRaceCoordinator<String>()
        await antiHijackCoord.registerLane("primary") {}
        await antiHijackCoord.registerLane("hedge") {}
        await antiHijackCoord.laneFailed("primary")
        let hijackAttempt = await antiHijackCoord.submit(laneID: "primary", event: "stale-primary-delta", isValidContentOrToolDelta: true)
        if case .dropped = hijackAttempt {} else {
            try check(false, "failed lane late delta MUST be dropped and never hijack winner")
        }
        try check(await !antiHijackCoord.hasWinner(), "failed lane cannot claim victory")
        let hedgeCleanWin = await antiHijackCoord.submit(laneID: "hedge", event: "hedge-real-delta", isValidContentOrToolDelta: true)
        if case .won(let flushed) = hedgeCleanWin {
            let hedgeIsWinner = await antiHijackCoord.isWinner("hedge")
            try check(flushed == ["hedge-real-delta"] && hedgeIsWinner,
                      "healthy hedge lane still wins cleanly after primary fails")
        } else {
            try check(false, "expected hedge lane to claim victory after primary failed")
        }

        // 4-lane isolated URLSession pools on ModelClient
        let client = ModelClient()
        try check(client.hasDistinctLaneSessions &&
                  client.foregroundMaxConnectionsPerHost == 4 &&
                  client.speculativeMaxConnectionsPerHost == 2 &&
                  client.hedgeMaxConnectionsPerHost == 2 &&
                  client.advisoryMaxConnectionsPerHost == 2,
                  "ModelClient allocates 4 physically isolated URLSession lanes (4/2/2/2)")
    }

    // MARK: - 5. `SpeechExecutionLedger`, `PauseTicket`, & `RealtimeInterruptBus`

    private static func test5SpeechLedgerPauseTicketAndInterruptBus() throws {
        let ledger = SpeechExecutionLedger()
        let bus = RealtimeInterruptBus()
        let monitor = LiveSurfaceMonitor(subscribeWorkspace: false)
        let gate = LiveDispatchGate()

        // Utterance / revision deduplication vs intentional repeat ("再大一点" spoken twice)
        let u1 = ledger.beginUtterance(heard: "再大一点")
        try check(!ledger.shouldDeduplicate(utteranceID: u1.utteranceID, revision: u1.revision),
                  "first delivery of u1 passes")
        try check(ledger.shouldDeduplicate(utteranceID: u1.utteranceID, revision: u1.revision),
                  "duplicate ASR callback on same (u1, rev1) deduplicates")
        let u1SameRev = ledger.updateRevision(utteranceID: u1.utteranceID, heard: "再大一点。")
        try check(u1SameRev == u1.revision, "punctuation-only duplicate keeps revision unchanged")
        let u1NewRev = ledger.updateRevision(utteranceID: u1.utteranceID, heard: "再大一点放右边")
        try check(u1NewRev == u1.revision + 1 && !ledger.shouldDeduplicate(utteranceID: u1.utteranceID, revision: u1NewRev),
                  "genuinely revised utterance bumps revision and delivers once")
        let u2 = ledger.beginUtterance(heard: "再大一点")
        try check(u2.utteranceID != u1.utteranceID && !ledger.shouldDeduplicate(utteranceID: u2.utteranceID, revision: u2.revision),
                  "intentional repeat on new utteranceID is NEVER deduplicated")

        // Transactional CAS lifecycle: staged -> preflight -> dispatched -> verified
        let planID = UUID()
        _ = monitor.bumpSurfaceSeq(frontmostPID: 777)
        let epoch = ledger.epochSnapshot(utteranceID: u2.utteranceID, gate: gate, surfaceMonitor: monitor)
        let actID = ledger.stageAction(planID: planID, kind: .click, epoch: epoch, targetPID: 777)
        try check(ledger.state(for: actID) == .staged, "action staged")
        guard let ticket = ledger.markPreflighted(actionID: actID, expectedEpoch: epoch, expectedGateGeneration: gate.generation) else {
            throw DiveError("expected preflight ticket")
        }
        try check(ledger.state(for: actID) == .preflight, "action preflighted")

        // RealtimeInterruptBus latch blocks atomicCommit; clearing matching epoch restores commit
        let irq = bus.signalVoiceInterrupt()
        try check(!bus.isClear() && !ledger.atomicCommit(ticket: ticket, gate: gate, interruptBus: bus, surfaceMonitor: monitor, secureEventInput: false, screenLocked: false),
                  "pending voice interrupt blocks atomicCommit")
        bus.clearVoiceInterrupt(ifMatching: irq + 999)
        try check(!bus.isClear(), "mismatched epoch cannot clear voice interrupt")
        bus.clearVoiceInterrupt(ifMatching: irq)
        try check(bus.isClear(), "matching epoch clears voice interrupt")

        let committed = ledger.atomicCommit(ticket: ticket, gate: gate, interruptBus: bus, surfaceMonitor: monitor, secureEventInput: false, screenLocked: false)
        try check(committed && ledger.state(for: actID) == .dispatched, "CAS transitions preflight -> dispatched")
        try check(!ledger.atomicCommit(ticket: ticket, gate: gate, interruptBus: bus, surfaceMonitor: monitor, secureEventInput: false, screenLocked: false),
                  "single-use ticket cannot double-commit")
        try check(ledger.markVerified(actionID: actID) && ledger.state(for: actID) == .verified,
                  "action transitions dispatched -> verified")

        // 512-slot ring buffer capacity check
        for i in 0..<600 {
            _ = ledger.beginUtterance(heard: "cmd-\(i)")
        }
        try check(ledger.eventCount == SpeechExecutionLedger.ringCapacity && ledger.totalEventsRecorded > 600,
                  "ledger ring stays bounded at exactly 512 slots")

        // PauseTicket re-entrancy & soft-ticket-cannot-resume-hard-pause
        guard let softTicket = gate.acquirePause(soft: true, utteranceID: 10) else {
            throw DiveError("expected soft pause ticket")
        }
        try check(gate.isSoftPaused && !gate.isHardPaused, "soft pause active")
        guard let hardTicket = gate.acquirePause(soft: false, utteranceID: 11) else {
            throw DiveError("expected hard pause ticket")
        }
        try check(gate.isHardPaused && !gate.isSoftPaused, "hard pause escalates cleanly")
        try check(!gate.resumeSoftPause(ifMatching: softTicket) && !gate.resume(ifMatching: softTicket) && gate.isHardPaused,
                  "stale soft ticket CANNOT resume a hard pause")
        try check(gate.resume(ifMatching: hardTicket) && !gate.isPaused,
                  "matching hard ticket resumes hard pause cleanly")

        // LiveSurfaceMonitor.classifyCreatedWindow benign vs topology-changing windows
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXHelpTag", subrole: nil, isModal: false, isMain: false, isFocused: false) == .none,
                  "AXHelpTag classifies as .none")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXPopover", subrole: nil, isModal: false, isMain: false, isFocused: false) == .none,
                  "non-modal AXPopover classifies as .none")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXUnknown", subrole: nil, isModal: false, isMain: false, isFocused: false) == .none,
                  "non-modal/non-main/non-focused AXUnknown classifies as .none")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXWindow", subrole: "AXDialog", isModal: false, isMain: false, isFocused: false) == .topologyAndFocus,
                  "AXDialog classifies as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXWindow", subrole: "AXSystemDialog", isModal: false, isMain: false, isFocused: false) == .topologyAndFocus,
                  "AXSystemDialog classifies as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXSheet", subrole: "AXSheet", isModal: false, isMain: false, isFocused: false) == .topologyAndFocus,
                  "AXSheet classifies as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXWindow", subrole: "AXStandardWindow", isModal: false, isMain: false, isFocused: false) == .topologyAndFocus,
                  "AXStandardWindow classifies as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXPopover", subrole: nil, isModal: true, isMain: false, isFocused: false) == .topologyAndFocus &&
                  LiveSurfaceMonitor.classifyCreatedWindow(role: "AXUnknown", subrole: nil, isModal: false, isMain: true, isFocused: false) == .topologyAndFocus &&
                  LiveSurfaceMonitor.classifyCreatedWindow(role: "AXUnknown", subrole: nil, isModal: false, isMain: false, isFocused: true) == .topologyAndFocus,
                  "isModal / isMain / isFocused classify as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXMenu", subrole: nil, isModal: false, isMain: false, isFocused: false) == .topologyAndFocus,
                  "AXMenu classifies as .topologyAndFocus")
        try check(LiveSurfaceMonitor.classifyCreatedWindow(role: "AXUnknown", subrole: nil, isModal: false, isMain: false, isFocused: false, hasNonEmptyTitle: true, hasDialogButtons: false) == .topologyAndFocus &&
                  LiveSurfaceMonitor.classifyCreatedWindow(role: "AXWindow", subrole: "AXFloatingWindow", isModal: false, isMain: false, isFocused: false, hasNonEmptyTitle: false, hasDialogButtons: true) == .topologyAndFocus &&
                  LiveSurfaceMonitor.classifyCreatedWindow(role: "AXWindow", subrole: "AXFloatingWindow", isModal: false, isMain: false, isFocused: false, hasNonEmptyTitle: false, hasDialogButtons: false) == .none,
                  "AXUnknown/AXFloatingWindow with title or dialog buttons -> .topologyAndFocus; empty-title buttonless -> .none")

        // Dual-sequence LiveSurfaceMonitor: focus-only bump preserves windowTopologySeq
        let dualMon = LiveSurfaceMonitor(subscribeWorkspace: false)
        let topo0 = dualMon.bumpWindowTopologyForTesting(frontmostPID: 777)
        let focus0 = dualMon.currentFocusSeq
        let focus1 = dualMon.bumpFocusOnlyForTesting()
        try check(focus1 == focus0 + 1 && dualMon.currentWindowTopologySeq == topo0,
                  "bumpFocusOnlyForTesting increments focusSeq without touching windowTopologySeq")
        try check(dualMon.fastCheck(expectedPID: 777, expectedTopologySeq: topo0, expectedFocusSeq: nil),
                  "fastCheck with expectedFocusSeq=nil PASSES across focus-only bump")
        try check(!dualMon.fastCheck(expectedPID: 777, expectedTopologySeq: topo0, expectedFocusSeq: focus0),
                  "fastCheck with stale expectedFocusSeq FAILS after focus-only bump")
        try check(dualMon.fastCheck(expectedPID: 777, expectedTopologySeq: topo0, expectedFocusSeq: focus1),
                  "fastCheck with updated expectedFocusSeq PASSES")

        // allowOwnPID underlay check: passes with allowOwnPID=true, fails with allowOwnPID=false
        let ownPIDTopo = dualMon.bumpWindowTopologyForTesting(frontmostPID: getpid())
        try check(dualMon.fastCheck(expectedPID: 777, expectedTopologySeq: ownPIDTopo, expectedFocusSeq: nil, allowOwnPID: true),
                  "fastCheck passes when own PID is frontmost and allowOwnPID=true")
        try check(!dualMon.fastCheck(expectedPID: 777, expectedTopologySeq: ownPIDTopo, expectedFocusSeq: nil, allowOwnPID: false),
                  "fastCheck fails when own PID is frontmost and allowOwnPID=false")

        // RealtimeInterruptBus.clearPendingInterruptsForTaskBoundary() clears latched voice + takeover epochs
        let boundaryBus = RealtimeInterruptBus()
        _ = boundaryBus.signalVoiceInterrupt()
        _ = boundaryBus.signalPhysicalMouseTakeover()
        try check(!boundaryBus.isClear() && boundaryBus.pendingVoiceInterruptEpoch != 0 && boundaryBus.pendingTakeoverEpoch != 0,
                  "both voice and takeover epochs latched before boundary clear")
        boundaryBus.clearPendingInterruptsForTaskBoundary()
        try check(boundaryBus.isClear() && boundaryBus.pendingVoiceInterruptEpoch == 0 && boundaryBus.pendingTakeoverEpoch == 0,
                  "clearPendingInterruptsForTaskBoundary clears latched takeover and voice epochs cleanly")
    }

    // MARK: - 6. `SpeculativeCommitValidator` (`G1-G4`) & `SpeculativePlanBuffer`

    private static func test6SpeculativeCommitValidatorAndBuffer() throws {
        let gateID = UUID()
        let epoch = LedgerEpoch(utteranceID: 5, revision: 2, gateID: gateID, pauseNumber: 0, surfaceSeq: 12)
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let digest = [UInt8](repeating: 120, count: 64)
        let nowTicks = DispatchTime.now().uptimeNanoseconds

        func makePlan(partial: String, action: Action = Action(kind: .activate, app: "WeChat"), targetLabel: String = "") -> StagedSpeculativePlan {
            StagedSpeculativePlan(
                utteranceID: 5,
                revision: 2,
                partialText: partial,
                actions: [action, Action(kind: .click, x: 200, y: 200)],
                rawAssistantReply: #"{"kind":"activate","app":"WeChat"}"#,
                userPromptSent: "目标：\(partial)",
                capturedFrameDigest: digest,
                targetPID: 777,
                targetWindowID: 42,
                targetBounds: bounds,
                gateGeneration: 0,
                surfaceSeq: 12,
                createdAtTicks: nowTicks,
                endpointKey: "https://api.example.com/v1",
                targetLabel: targetLabel
            )
        }

        func makeCtx(final: String, label: String = "", ephemeral: Bool = false) -> SpeculativeCommitValidator.ValidationContext {
            SpeculativeCommitValidator.ValidationContext(
                finalUtterance: final,
                currentEpoch: epoch,
                expectedEpoch: epoch,
                currentGateGeneration: 0,
                currentSurfaceSeq: 12,
                currentPID: 777,
                currentWindowID: 42,
                currentBounds: bounds,
                currentFrameDigest: digest,
                targetLabel: label,
                isEphemeralSurface: ephemeral,
                isSecureEventInput: false,
                targetInProtectedOrWindowControlRect: false,
                nowTicks: nowTicks + 100_000_000
            )
        }

        // PASS: negation appears strictly INSIDE dictation payload after delimiter ("发个消息说")
        let passDecision = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我打开微信"),
            context: makeCtx(final: "帮我打开微信，给肖超发个消息说我不去了")
        )
        if case .commit(let step1, let strippedTail, let payload) = passDecision {
            try check(step1.kind == .activate && strippedTail == 1 && payload == "我不去了",
                      "dictation payload negation passes G2 and strips batch tail cleanly")
        } else {
            try check(false, "expected PASS for dictation-delimited utterance, got \(passDecision)")
        }

        // REJECT: negation in control suffix ("先别")
        let negControl = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我打开微信"),
            context: makeCtx(final: "帮我打开微信，先别给肖超发")
        )
        try check(!negControl.isCommit, "control suffix '先别' rejected: \(negControl)")

        // REJECT: correction token ("不对")
        let corrControl = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我打开微信"),
            context: makeCtx(final: "帮我打开微信，不对打开钉钉")
        )
        try check(!corrControl.isCommit, "control suffix '不对' rejected: \(corrControl)")

        // REJECT: retroactive prefix rewrite
        let rewrite = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我打开微信"),
            context: makeCtx(final: "帮我关闭微信")
        )
        try check(rewrite == .reject(.g2PrefixRewritten), "retroactive prefix rewrite rejected")

        // REJECT: irreversible target label ("发送")
        let irrevLabel = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "点击按钮", action: Action(kind: .click, x: 500, y: 500), targetLabel: "发送"),
            context: makeCtx(final: "点击按钮", label: "发送")
        )
        try check(!irrevLabel.isCommit, "irreversible target label '发送' rejected")

        // REJECT: ephemeral surface
        let ephReject = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我打开微信"),
            context: makeCtx(final: "帮我打开微信", ephemeral: true)
        )
        try check(ephReject == .reject(.g4EphemeralSurface), "ephemeral surface rejected")

        // PASS: "输入法" / "输入框" compound guard does NOT mis-split as dictation delimiter
        let inputBoxSplit = SpeculativeCommitValidator.splitDictation("帮我切换输入法并点开输入框")
        try check(inputBoxSplit.payload == nil && inputBoxSplit.control == "帮我切换输入法并点开输入框",
                  "输入法 / 输入框 compound nouns are NOT treated as dictation delimiter")
        let compoundPass = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "帮我点开输入法", action: Action(kind: .click, x: 300, y: 300)),
            context: makeCtx(final: "帮我点开输入法再点输入框")
        )
        try check(compoundPass.isCommit, "输入法/输入框 compound guard commits cleanly")

        // REJECT: English cancel/negation tokens ("wait no cancel")
        let enReject = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "open settings"),
            context: makeCtx(final: "open settings wait no cancel")
        )
        try check(!enReject.isCommit, "English 'wait no cancel' rejected: \(enReject)")

        // REJECT: live AX hit-label "发送" passed via ValidationContext (even when plan.targetLabel is empty)
        let liveAXSendReject = SpeculativeCommitValidator.validate(
            plan: makePlan(partial: "点一下右下角", action: Action(kind: .click, x: 900, y: 740), targetLabel: ""),
            context: makeCtx(final: "点一下右下角", label: "发送")
        )
        try check(liveAXSendReject == .reject(.g1IrreversibleTargetLabel("发送")),
                  "live AX hit-label '发送' rejects coordinate click even when plan.targetLabel is empty")

        // PASS: windowTopologySeq survives a focusSeq-only bump during speculative validation
        let specMon = LiveSurfaceMonitor(subscribeWorkspace: false)
        let specTopo = specMon.bumpWindowTopologyForTesting(frontmostPID: 777)
        let specFocusBefore = specMon.currentFocusSeq
        _ = specMon.bumpFocusOnlyForTesting()
        let specEpochAfterFocus = LedgerEpoch(
            utteranceID: 5,
            revision: 2,
            gateID: gateID,
            pauseNumber: 0,
            windowTopologySeq: specMon.currentWindowTopologySeq,
            focusSeq: specMon.currentFocusSeq
        )
        try check(specEpochAfterFocus.windowTopologySeq == specTopo && specEpochAfterFocus.focusSeq == specFocusBefore + 1,
                  "focusSeq bumped while windowTopologySeq stayed stable")
        let topoPlan = StagedSpeculativePlan(
            utteranceID: 5,
            revision: 2,
            partialText: "帮我打开微信",
            actions: [Action(kind: .activate, app: "WeChat")],
            capturedFrameDigest: digest,
            targetPID: 777,
            targetWindowID: 42,
            targetBounds: bounds,
            gateGeneration: 0,
            surfaceSeq: specTopo,
            createdAtTicks: nowTicks,
            endpointKey: "https://api.example.com/v1"
        )
        let topoCtx = SpeculativeCommitValidator.ValidationContext(
            finalUtterance: "帮我打开微信",
            currentEpoch: specEpochAfterFocus,
            expectedEpoch: LedgerEpoch(utteranceID: 5, revision: 2, gateID: gateID, pauseNumber: 0, windowTopologySeq: specTopo, focusSeq: specFocusBefore),
            currentGateGeneration: 0,
            currentSurfaceSeq: specEpochAfterFocus.windowTopologySeq,
            currentPID: 777,
            currentWindowID: 42,
            currentBounds: bounds,
            currentFrameDigest: digest,
            nowTicks: nowTicks + 50_000_000
        )
        let topoDecision = SpeculativeCommitValidator.validate(plan: topoPlan, context: topoCtx)
        try check(topoDecision.isCommit, "speculative commit survives focusSeq-only bump when windowTopologySeq matches")

        // Buffer superseding & discardAll + tombstone rejection
        final class FlagBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func set() { lock.withLock { value = true } }
            var get: Bool { lock.withLock { value } }
        }
        let buf = SpeculativePlanBuffer()
        let cancelledOld = FlagBox()
        let oldID = buf.beginInFlight(utteranceID: 9, endpointKey: "ep") { cancelledOld.set() }
        let newID = buf.beginInFlight(utteranceID: 9, endpointKey: "ep") {}
        try check(cancelledOld.get && oldID != newID, "new in-flight supersedes and cancels prior slot")
        let stalePlan = StagedSpeculativePlan(planID: oldID, utteranceID: 9, revision: 1, partialText: "a", actions: [Action(kind: .wait, ms: 100)], endpointKey: "ep")
        try check(!buf.stage(stalePlan), "superseded planID cannot overwrite active slot")

        let supID = buf.beginInFlight(utteranceID: 21, endpointKey: "ep") {}
        buf.supersede(utteranceID: 21)
        let supPlan = StagedSpeculativePlan(planID: supID, utteranceID: 21, revision: 1, partialText: "b", actions: [Action(kind: .wait, ms: 100)], endpointKey: "ep")
        try check(!buf.stage(supPlan), "SpeculativePlanBuffer.stage rejects tombstoned plan after supersede()")

        let discID = buf.beginInFlight(utteranceID: 22, endpointKey: "ep") {}
        buf.discardAll()
        let discPlan = StagedSpeculativePlan(planID: discID, utteranceID: 22, revision: 1, partialText: "c", actions: [Action(kind: .wait, ms: 100)], endpointKey: "ep")
        try check(!buf.stage(discPlan), "SpeculativePlanBuffer.stage rejects tombstoned plan after discardAll()")
        try check(buf.activeSlotCount == 0 && buf.stagedPlanCount == 0, "discardAll clears all slots cleanly")
    }

    // MARK: - 7. `ToolSayStreamScanner` & `ExecutionProgressPanelController`

    @MainActor
    private static func test7ToolSayScannerAndExecutionProgressPanel() throws {
        // UTF-16 surrogate pair decoding + nested `reply_ui` depth safety + waits for closing quote
        var scanner = ToolSayStreamScanner()
        let chunk1 = #"{"kind":"click","reply_ui":{"target":"r1","say":"nested_ignored"},"say":"已定位\uD83D"#
        try check(scanner.feed(chunk1) == nil, "nested say ignored & incomplete surrogate buffered until closing quote")
        let chunk2 = #"\uDE00"}"#
        let emitted = scanner.feed(chunk2)
        try check(emitted == "已定位😀", "UTF-16 surrogate pair decoded cleanly after closing quote: got \(String(describing: emitted))")

        // OBS PII drop-on-change checks
        let blockedPayloads = [
            "test@example.com",
            "联系13812345678",
            "验证码123 456",
            "密码是123456",
            "sk_live_abc123"
        ]
        for secret in blockedPayloads {
            var piiScanner = ToolSayStreamScanner()
            let json = "{\"kind\":\"click\",\"say\":\"\(secret)\"}"
            try check(piiScanner.feed(json) == nil, "ToolSayStreamScanner MUST drop OBS-unsafe say: \(secret)")
            try check(ExecutionCue.modelSay(secret, isEphemeralSurface: false) == nil,
                      "ExecutionCue.modelSay MUST drop OBS-unsafe text: \(secret)")
        }

        // Ephemeral surface drop
        var ephScanner = ToolSayStreamScanner(isEphemeralSurface: true)
        try check(ephScanner.feed(#"{"kind":"click","say":"正在打开设置"}"#) == nil,
                  "ephemeral surface drops modelSay completely")
        try check(ExecutionCue.modelSay("正在打开设置", isEphemeralSurface: true) == nil,
                  "ExecutionCue.modelSay drops on ephemeral surface")

        // ExecutionProgressPanelController layout, suspension & ephemeral guard
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hudAnchor = CGRect(x: 600, y: 820, width: 240, height: 40)
        let laid = ExecutionProgressPanelController.layoutFrame(size: CGSize(width: 160, height: 24), anchorRect: hudAnchor, screenVisibleFrame: screen)
        try check(laid.maxY == hudAnchor.minY - 6 && abs(laid.midX - hudAnchor.midX) <= 1,
                  "progress pill sits 6pt below HUD centered horizontally")

        let ctrl = ExecutionProgressPanelController()
        ctrl.setSuspended(true)
        ctrl.show(ExecutionCue.searching())
        try check(ctrl.activeCue == nil && !ctrl.isVisible, "suspended panel rejects cues")
        ctrl.setSuspended(false)
        ctrl.setEphemeralSurface(true)
        ctrl.show(ExecutionCue(kind: .modelSay, text: "正在打开设置"))
        try check(ctrl.activeCue == nil, "ephemeral panel rejects modelSay")
        ctrl.hide()
    }

    // MARK: - 8. `invertCropCoordinate`, `isHeadphoneDeviceName`, `canWarmHTTP`, & `Preferences` Compat

    private static func test8CropInvertHeadphoneEchoGateAndWarmHTTP() throws {
        // invertCropCoordinate exact geometry
        let frameBounds = CGRect(x: 100, y: 50, width: 1000, height: 800)
        let roiGlobal = CGRect(x: 350, y: 250, width: 200, height: 160)
        let centerInv = DesktopCapture.invertCropCoordinate(u: 500, v: 500, roiGlobal: roiGlobal, frameBounds: frameBounds)
        // center global = (450, 330) -> norm = ((450-100)/1000*1000=350, (330-50)/800*1000=350)
        try check(centerInv.x == 350 && centerInv.y == 350,
                  "invertCropCoordinate maps crop center exactly to (350, 350), got \(centerInv)")
        let originInv = DesktopCapture.invertCropCoordinate(u: 0, v: 0, roiGlobal: roiGlobal, frameBounds: frameBounds)
        try check(originInv.x == 250 && originInv.y == 250,
                  "invertCropCoordinate maps crop origin to (250, 250), got \(originInv)")

        // CoreAudio headphone-only EchoGate classifier
        try check(VoiceInput.isHeadphoneDeviceName("AirPods Pro"), "AirPods Pro -> true")
        try check(VoiceInput.isHeadphoneDeviceName("External Headphones"), "External Headphones -> true")
        try check(!VoiceInput.isHeadphoneDeviceName("Studio Display Speakers"), "Studio Display Speakers -> false")
        try check(!VoiceInput.isHeadphoneDeviceName("MacBook Pro Speakers"), "MacBook Pro Speakers -> false")

        // LiveModelRouting.canWarmHTTP
        var httpPrefs = Preferences()
        httpPrefs.activeProvider = ProviderPreset(id: "p1", name: "HTTP", baseURL: "https://api.example.com/v1", apiProtocol: .chat, model: "gpt-5-mini")
        try check(LiveModelRouting.canWarmHTTP(httpPrefs), "non-SIWC HTTP provider eligible for canWarmHTTP")
        httpPrefs.activeProvider.authMode = .chatgptSubscription
        try check(!LiveModelRouting.canWarmHTTP(httpPrefs), "SIWC provider blocked from canWarmHTTP")
        httpPrefs.activeProvider.authMode = .apiKey
        httpPrefs.activeProvider.apiProtocol = .realtime
        try check(!LiveModelRouting.canWarmHTTP(httpPrefs), "realtime protocol excluded from canWarmHTTP")

        // Preferences empty JSON decoding compatibility (`allowChatGPTSpeculativeRequests` defaults false)
        let decodedEmpty = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        try check(decodedEmpty == Preferences() && decodedEmpty.allowChatGPTSpeculativeRequests == false,
                  "empty JSON decodes to default Preferences with allowChatGPTSpeculativeRequests == false")
        try check(ProviderCapabilities().supportsImageFirstPrefixCaching == true,
                  "ProviderCapabilities.supportsImageFirstPrefixCaching defaults to true")
    }
}
