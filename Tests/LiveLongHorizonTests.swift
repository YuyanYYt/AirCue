import AppKit
import CoreGraphics
import Darwin
import Foundation

enum LiveLongHorizonTests {
    private static func makeSyntheticImage(width: Int = 200, height: Int = 160, r: UInt8 = 60, g: UInt8 = 120, b: UInt8 = 200, gradient: Bool = false) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if gradient {
                    pixels[i] = UInt8((Int(r) + x * 2) % 255)
                    pixels[i + 1] = UInt8((Int(g) + y * 2) % 255)
                    pixels[i + 2] = UInt8((Int(b) + x + y) % 255)
                } else {
                    pixels[i] = r
                    pixels[i + 1] = g
                    pixels[i + 2] = b
                }
                pixels[i + 3] = 255
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let img = ctx.makeImage() else {
            throw Failure.failed("failed to create synthetic CGImage")
        }
        return img
    }

    private static func pixelRGB(in jpegData: Data, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw Failure.failed("failed to decode JPEG")
        }
        let w = cg.width, h = cg.height
        guard x >= 0, x < w, y >= 0, y < h else { throw Failure.failed("pixel out of bounds") }
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &bytes,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw Failure.failed("failed to create bitmap context")
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        // CGBitmapContext row 0 is top of image in memory buffer (Quartz bitmap layout)
        let idx = (y * w + x) * 4
        return (bytes[idx], bytes[idx + 1], bytes[idx + 2])
    }

    private final class LoopbackHTTPServer: @unchecked Sendable {
        struct RequestInfo: @unchecked Sendable {
            let method: String
            let path: String
            let bodyJSON: [String: Any]
        }

        private let listenFD: Int32
        let port: UInt16
        private let lock = NSLock()
        private var closed = false
        private var _requests: [RequestInfo] = []
        var requests: [RequestInfo] { lock.withLock { _requests } }
        var baseURL: String { "http://127.0.0.1:\(port)/v1" }

        init(handler: @escaping @Sendable (Int, RequestInfo) -> (status: String, contentType: String, chunks: [Data])) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.failed("socket failed") }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                throw Failure.failed("bind/listen failed")
            }
            var assigned = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assigned) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: assigned.sin_port)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var idx = 0
                while true {
                    guard let self, !self.isClosed() else { break }
                    var clientAddr = sockaddr_in()
                    var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.accept(fd, $0, &clientLen)
                        }
                    }
                    if clientFD < 0 { break }
                    let reqIdx = idx
                    idx += 1
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { Darwin.close(clientFD) }
                        guard let req = Self.readHTTPRequest(fd: clientFD) else { return }
                        self.lock.withLock { self._requests.append(req) }
                        let resp = handler(reqIdx, req)
                        let header = "HTTP/1.1 \(resp.status)\r\nContent-Type: \(resp.contentType)\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"
                        Self.writeAll(fd: clientFD, data: Data(header.utf8))
                        for chunk in resp.chunks where !chunk.isEmpty {
                            let prefix = String(format: "%x\r\n", chunk.count)
                            Self.writeAll(fd: clientFD, data: Data(prefix.utf8))
                            Self.writeAll(fd: clientFD, data: chunk)
                            Self.writeAll(fd: clientFD, data: Data("\r\n".utf8))
                        }
                        Self.writeAll(fd: clientFD, data: Data("0\r\n\r\n".utf8))
                    }
                }
            }
        }

        private func isClosed() -> Bool { lock.withLock { closed } }
        func close() {
            lock.withLock { closed = true }
            Darwin.close(listenFD)
        }

        private static func writeAll(fd: Int32, data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        private static func readHTTPRequest(fd: Int32) -> RequestInfo? {
            var buffer = Data()
            var temp = [UInt8](repeating: 0, count: 8192)
            var headerEnd: Int?
            var contentLength = 0
            while true {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { break }
                buffer.append(temp, count: n)
                if headerEnd == nil, let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range.upperBound
                    let headerStr = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    for line in headerStr.split(separator: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        }
                    }
                }
                if let end = headerEnd, buffer.count >= end + contentLength { break }
            }
            guard let end = headerEnd else { return nil }
            let headerStr = String(decoding: buffer[..<end], as: UTF8.self)
            let firstLine = headerStr.split(separator: "\r\n").first.map(String.init) ?? ""
            let parts = firstLine.split(separator: " ")
            let method = parts.first.map(String.init) ?? "POST"
            let path = parts.dropFirst().first.map(String.init) ?? "/"
            let body = buffer.subdata(in: end..<min(buffer.count, end + contentLength))
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return RequestInfo(method: method, path: path, bodyJSON: json)
        }
    }

    @MainActor
    static func run() async throws {
        try testLazyPictureAndRedCrosshair()
        try testSharedKVSessionAndCycleDetector()
        try testULBAcousticVADSoftFreezeAndRouting()
        try testActionBatchFiveBreakers()
        try testStrokeInterpolationAndProgressGuard()
        try await testActiveShellController()
        try testArchivePolicyBudgetAndDriftMonitor()
        try await testModelClientThinkRescueKVStabilityAndReflect()
        try testCodexCherryPickHardening()
        print("PASS ULB + MiniSkydive Long-Horizon Engine + Codex Cherry-Pick Hardening")
    }

    private static func testLazyPictureAndRedCrosshair() throws {
        let cg = try makeSyntheticImage(width: 200, height: 160, r: 40, g: 120, b: 220)
        let pic = try Picture(cg)
        try check(pic.cachedJPEG == nil, "Picture encodes JPEG lazily (not eagerly at init)")
        let encoded = try pic.encodedJPEG()
        try check(!encoded.isEmpty && pic.cachedJPEG == encoded, "Picture caches encoded JPEG after first access")

        // Verify Quartz top-left point (40, 30) in (0,0,200,160) lands at top-left (40, 30) NOT bottom-left (40, 130)!
        let bounds = CGRect(x: 0, y: 0, width: 200, height: 160)
        guard let annotated = PointerMarkerAnnotation.annotate(image: cg, point: CGPoint(x: 40, y: 30), in: bounds, quality: 0.95) else {
            throw Failure.failed("PointerMarkerAnnotation returned nil")
        }
        let topPx = try pixelRGB(in: annotated, x: 40, y: 30)
        let botPx = try pixelRGB(in: annotated, x: 40, y: 130)
        try check(topPx.r > 200 && topPx.b < 90, "red crosshair center lands at top-left Quartz Y=30 (got \(topPx))")
        try check(botPx.b > 170 && botPx.r < 90, "bottom-left Y=130 stays original blue (got \(botPx))")
    }

    private static func testSharedKVSessionAndCycleDetector() throws {
        let kv = SharedVisionKVSession()
        let sig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "test-vl",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true
        )
        _ = kv.ensureSystemPrompt("sys", signature: sig)
        let g0 = kv.currentGeneration
        try check(kv.commitTurn(
            userText: "step 1",
            image: nil,
            previousImage: nil,
            assistantReply: "<think>hidden chain</think>{\"kind\":\"wait\",\"ms\":200}",
            stepTag: "s1",
            expectedGeneration: g0
        ), "matching generation commits turn")
        let msgs = kv.buildChatMessages(systemPrompt: "sys", signature: sig, userText: "step 2", image: nil, previousImage: nil)
        try check(msgs.count == 4, "buildChatMessages preserves committed turns + ephemeral probe (got \(msgs.count))")
        try check((msgs[2]["content"] as? String) == "{\"kind\":\"wait\",\"ms\":200}", "commitTurn strips <think> blocks")
        try check(kv.turnCount == 2, "ephemeral buildChatMessages does not mutate committed turns")

        // Stale generation commit atomically discarded after reset() AND after signature change in ensureSystemPrompt
        kv.reset()
        let g1 = kv.currentGeneration
        try check(g1 > g0 && kv.turnCount == 0, "reset increments generation")
        try check(!kv.commitTurn(userText: "stale", image: nil, previousImage: nil, assistantReply: "stale", expectedGeneration: g0),
                  "stale generation commit discarded")
        _ = kv.ensureSystemPrompt("sys", signature: sig)
        let gInitialized = kv.currentGeneration
        try check(gInitialized == g1, "first ensureSystemPrompt after reset initializes signature without breaking caller generation")
        let sig2 = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "test-vl-escalated",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true
        )
        _ = kv.ensureSystemPrompt("sys", signature: sig2)
        try check(kv.currentGeneration > gInitialized && !kv.commitTurn(userText: "staleSig", image: nil, previousImage: nil, assistantReply: "stale", expectedGeneration: gInitialized),
                  "signature switch increments generation and rejects stale commit")

        // Compaction hysteresis: > 36 turns compacts to 18 tail + 2 summary = 20
        let compactKV = SharedVisionKVSession()
        _ = compactKV.ensureSystemPrompt("sys", signature: sig)
        for s in 1...19 {
            compactKV.commitTurn(userText: "u\(s)", image: nil, previousImage: nil, assistantReply: "a\(s) " + String(repeating: "x", count: 210))
        }
        try check(compactKV.turnCount == 20 && compactKV.archivedSnippetCount == 20 &&
                  compactKV.archivedSnippetEntries.allSatisfy { $0.count <= 180 },
                  "SharedVisionKVSession compacts >36 turns into 18 tail + 2 summary")

        // FastBurstCycleDetector catches 1/2/3-step cycles even with coordinate jitter
        var cycle = FastBurstCycleDetector()
        let c1 = Action(kind: .click, x: 505, y: 302, count: 1, button: "left")
        let c1Jitter = Action(kind: .click, x: 512, y: 315, count: 1, button: "left")
        try check(cycle.record(c1) == 0 && cycle.record(c1Jitter) == 1, "1-step cycle caught across 20-unit bin jitter")
        cycle.reset()
        let c2 = Action(kind: .click, x: 205, y: 205, count: 1, button: "left")
        let k1 = Action(kind: .key, keys: ["TAB"])
        try check(cycle.record(c2) == 0 && cycle.record(k1) == 0 && cycle.record(c2) == 0 && cycle.record(k1) == 2,
                  "2-step alternating cycle caught")
    }

    private static func testULBAcousticVADSoftFreezeAndRouting() throws {
        // Anti-keystroke VAD: rejects 1-frame spike, triggers onset at 4th frame, prefetch at 160ms, offset at 300ms
        let vad = LocalAcousticVAD()
        try check(vad.processMetrics(voiceRMS: 0.08, bandRatio: 0.85, uptimeNs: 10_000_000) == .none, "1-frame impulse rejected")
        try check(vad.processMetrics(voiceRMS: 0.002, bandRatio: 0.2, uptimeNs: 32_000_000) == .none, "resets after keystroke")
        for f in 0..<3 {
            let ev = vad.processMetrics(voiceRMS: 0.06, bandRatio: 0.85, uptimeNs: UInt64(100 + f * 21) * 1_000_000)
            try check(ev == .none, "frames 1..3 build onset")
        }
        let onset = vad.processMetrics(voiceRMS: 0.06, bandRatio: 0.85, uptimeNs: 163_000_000)
        guard case .speechStarted(let startedTicks) = onset, startedTicks == 100_000_000 else {
            throw Failure.failed("expected .speechStarted(100_000_000), got \(onset)")
        }
        try check(vad.processMetrics(voiceRMS: 0.002, bandRatio: 0.2, uptimeNs: 200_000_000) == .none, "silence starts at 200ms")
        let prefetch = vad.processMetrics(voiceRMS: 0.002, bandRatio: 0.2, uptimeNs: 370_000_000)
        guard case .silencePrefetch = prefetch else { throw Failure.failed("expected .silencePrefetch at 170ms silence") }
        let ended = vad.processMetrics(voiceRMS: 0.002, bandRatio: 0.2, uptimeNs: 520_000_000)
        guard case .speechEnded = ended else { throw Failure.failed("expected .speechEnded at 320ms silence") }

        // SoftFreezeController: drag exemption + deferred freeze + 2-strike speaker backoff
        var sf = SoftFreezeController()
        try check(sf.handleSpeechActivity(active: true, ticks: 555, busy: true, hasHeldInput: true, protectsDictation: false) == .deferAfterGesture,
                  "active drag defers soft-freeze")
        try check(sf.handleGestureReleased(busy: true) == true, "deferred freeze activates right after mouseUp")
        try check(sf.consumeSpeechStartTicks() == 555, "captures exact acoustic start ticks")
        try check(sf.evaluateNoiseTimeout() == true && !sf.degradedToPartialOnly, "1st false freeze auto-resumes")
        try check(sf.handleSpeechActivity(active: true, ticks: 900, busy: true, hasHeldInput: false, protectsDictation: false) == .softFreeze,
                  "2nd acoustic onset freezes")
        try check(sf.evaluateNoiseTimeout() == true && sf.degradedToPartialOnly, "2nd false freeze degrades to L1 partial-only")
        try check(sf.handleSpeechActivity(active: true, ticks: 1200, busy: true, hasHeldInput: false, protectsDictation: false) == .ignoreDegraded,
                  "degraded controller ignores raw acoustic bursts")
        try check(sf.handlePartialText("停一下", busy: true, hasHeldInput: true, protectsDictation: false) == false,
                  "L1 degraded partial defers during active drag instead of interrupting")
        sf.recordAmbientIgnored(busy: true)
        try check(sf.handleGestureReleased(busy: true) == false,
                  "recordAmbientIgnored clears deferredFreezeAfterGesture to prevent post-drag deadlock")
        try check(sf.handlePartialText("停一下", busy: true, hasHeldInput: false, protectsDictation: false) == true,
                  "L1 partial text freezes degraded gate when not dragging")

        // BusyInterruptionRouter & ParkedArbiterDecision & VoiceAttentionGate
        try check(BusyInterruptionRouter.route(utterance: "停一下", plannerInFlight: true, activeGoal: "剪辑", executedSteps: 3) == .hardStop,
                  "stop phrase routes to hardStop")
        if case .optimisticPreemptiveReplan(let merged) = BusyInterruptionRouter.route(utterance: "换第二段素材", plannerInFlight: true, activeGoal: "剪辑", executedSteps: 3) {
            try check(merged.contains("换第二段素材") && merged.contains("3 步"), "preemptive replan merges context")
        } else {
            throw Failure.failed("expected optimisticPreemptiveReplan")
        }
        try check(BusyInterruptionRouter.route(utterance: "换第二段素材", plannerInFlight: false, activeGoal: "剪辑", executedSteps: 3) == .parkedArbitration,
                  "non-inflight busy routes to parkedArbitration")
        let arb = ParkedArbiterDecision.parse(#"{"decision":"steer","reply":"好的","new_goal":"点旁边按钮","first_action":{"kind":"click","x":120,"y":240}}"#)
        try check(arb?.kind == .steer && arb?.newGoal == "点旁边按钮" && arb?.firstAction?.kind == .click,
                  "ParkedArbiterDecision parses steer + first_action")

        let videoApp = AppTarget(id: "com.example.Player", name: "Player", path: URL(fileURLWithPath: "/Applications/Player.app"),
                                 capabilities: AppCapabilities(info: ["LSApplicationCategoryType": "public.app-category.video"]))
        try check(VoiceAttentionGate.ambientMediaLikely(frontApp: videoApp, runningApps: []), "detects video app via LaunchServices hints")
        try check(VoiceAttentionGate.shouldConfirmColdStartSideEffect(
            isHotContext: false, ambientMediaActive: true, utterance: "这啥呀",
            action: Action(kind: .click, x: 500, y: 500), targetLabel: "删除"
        ), "cold-start ambiguous utterance under video playback requires confirmation")
        try check(VoiceAttentionGate.shouldConfirmColdStartSideEffect(
            isHotContext: false, ambientMediaActive: true, utterance: "这啥呀",
            action: Action(kind: .shell, command: "echo hi"), targetLabel: nil
        ) && VoiceAttentionGate.shouldConfirmColdStartSideEffect(
            isHotContext: false, ambientMediaActive: true, utterance: "这啥呀",
            action: Action(kind: .stroke, points: [UnitPoint(10, 10), UnitPoint(90, 90)]), targetLabel: nil
        ), "cold-start guard covers .shell and .stroke too")
        try check(!VoiceAttentionGate.shouldConfirmColdStartSideEffect(
            isHotContext: true, ambientMediaActive: true, utterance: "这啥呀",
            action: Action(kind: .click, x: 500, y: 500), targetLabel: "删除"
        ), "hot context never blocks")

        // ambient_ignored Rust parsing
        let ambient = try Core.parse(#"{"kind":"ambient_ignored"}"#)
        try check(ambient.kind == .done && ambient.completion == .ambientIgnored, "Core.parse maps ambient_ignored alias")
    }

    private static func testActionBatchFiveBreakers() throws {
        let cg = try makeSyntheticImage(width: 200, height: 160)
        let pic = try Picture(cg)
        let editor = AXItem(id: 1, role: "AXTextField", label: "搜索框", frame: CGRect(x: 10, y: 10, width: 120, height: 30), canPress: true)
        let frameEditable = Observation(
            pid: 500, bundle: "com.test.App", name: "App", windowID: 42,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            ax: AXContext(windowTitle: "Main", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), items: [editor], focusedRole: "AXTextField", secure: false, focusedFrame: editor.frame),
            picture: pic, captured: Date()
        )
        let frameUnfocused = Observation(
            pid: 500, bundle: "com.test.App", name: "App", windowID: 42,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            ax: AXContext(windowTitle: "Main", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), items: [editor], focusedRole: "AXWindow", secure: false, focusedFrame: nil),
            picture: pic, captured: Date()
        )
        let frameSecure = Observation(
            pid: 500, bundle: "com.test.App", name: "App", windowID: 42,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            ax: AXContext(windowTitle: "Main", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600), items: [editor], focusedRole: "AXTextField", secure: true, focusedFrame: editor.frame),
            picture: pic, captured: Date()
        )
        let frameOtherWin = Observation(
            pid: 500, bundle: "com.test.App", name: "App", windowID: 99,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            ax: frameEditable.ax, picture: pic, captured: Date()
        )

        // Shell and Stroke strictly forbidden from micro-batching
        try check(ActionBatch(actions: [Action(kind: .shell, command: "ls"), Action(kind: .wait, ms: 200)], in: frameEditable, gateGeneration: 1) == nil,
                  "ActionBatch bans .shell")
        try check(ActionBatch(actions: [Action(kind: .stroke, points: [UnitPoint(10, 10), UnitPoint(90, 90)]), Action(kind: .wait, ms: 200)], in: frameEditable, gateGeneration: 1) == nil,
                  "ActionBatch bans .stroke")

        let clickAct = Action(kind: .click, x: 50, y: 50, count: 1, button: "left")
        let typeAct = Action(kind: .text, text: "hello")
        let retAct = Action(kind: .key, keys: ["RETURN"])

        // Happy path
        guard var happy = ActionBatch(actions: [clickAct, typeAct, retAct], in: frameEditable, gateGeneration: 7) else {
            throw Failure.failed("expected valid 3-step click->text->return batch")
        }
        let focusFeedback = ActionFeedback.compare(before: frameUnfocused, after: frameEditable, action: clickAct)
        happy.observed(focusFeedback, action: clickAct)
        try check(happy.next(in: frameEditable, currentGateGeneration: 7, secureEventInput: false)?.kind == .text, "pops text on verified editable focus")
        happy.observed(focusFeedback, action: typeAct)
        try check(happy.next(in: frameEditable, currentGateGeneration: 7, secureEventInput: false)?.kind == .key, "pops RETURN")

        // Breaker 1: Gate generation change
        var b1 = ActionBatch(actions: [clickAct, typeAct], in: frameEditable, gateGeneration: 7)!
        b1.observed(focusFeedback, action: clickAct)
        try check(b1.next(in: frameEditable, currentGateGeneration: 8, secureEventInput: false) == nil, "Breaker 1: gate generation change aborts batch")

        // Breaker 2: Window ID jump
        var b2 = ActionBatch(actions: [clickAct, typeAct], in: frameEditable, gateGeneration: 7)!
        b2.observed(focusFeedback, action: clickAct)
        try check(b2.next(in: frameOtherWin, currentGateGeneration: 7, secureEventInput: false) == nil, "Breaker 2: window jump aborts batch")

        // Breaker 3: Secure field
        var b3 = ActionBatch(actions: [clickAct, typeAct], in: frameEditable, gateGeneration: 7)!
        b3.observed(focusFeedback, action: clickAct)
        try check(b3.next(in: frameSecure, currentGateGeneration: 7, secureEventInput: false) == nil, "Breaker 3: secure input aborts batch")

        // Breaker 4: Non-editable focus
        var b4 = ActionBatch(actions: [clickAct, typeAct], in: frameEditable, gateGeneration: 7)!
        b4.observed(focusFeedback, action: clickAct)
        try check(b4.next(in: frameUnfocused, currentGateGeneration: 7, secureEventInput: false) == nil, "Breaker 4: unfocused text entry aborts batch")

        // Breaker 4b (tautology regression): click returning non-focus evidence (e.g. .controls)
        // must abort queued text entry even when an editable field was already focused before clicking
        let frameWithExtraControl = Observation(
            pid: 500, bundle: "com.test.App", name: "App", windowID: 42,
            bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
            ax: AXContext(
                windowTitle: "Main",
                windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
                items: [editor, AXItem(id: 2, role: "AXButton", label: "Popup", frame: CGRect(x: 20, y: 20, width: 40, height: 24), canPress: true)],
                focusedRole: "AXTextField",
                secure: false,
                focusedFrame: editor.frame
            ),
            picture: pic, captured: Date()
        )
        let nonFocusFeedback = ActionFeedback.compare(before: frameEditable, after: frameWithExtraControl, action: clickAct)
        try check(nonFocusFeedback.evidence == .controls, "setup produces .controls evidence")
        var b4Tautology = ActionBatch(actions: [clickAct, typeAct], in: frameEditable, gateGeneration: 7)!
        b4Tautology.observed(nonFocusFeedback, action: clickAct)
        try check(b4Tautology.next(in: frameWithExtraControl, currentGateGeneration: 7, secureEventInput: false) == nil,
                  "Breaker 4b: click with non-focus evidence must not type into pre-existing focused editor")

        // Dynamic screen hotword extraction
        let hotwords = VoiceInput.extractScreenHotwords(from: frameEditable, limit: 10)
        try check(hotwords.contains("搜索框") && hotwords.contains("Main"), "extractScreenHotwords collects AX labels & title")
    }

    private static func testStrokeInterpolationAndProgressGuard() throws {
        // Barry-Goldman Centripetal Catmull-Rom α=0.5: 2-point smoothstep, non-uniform L-bend zero loop/overshoot, smooth=false exact
        let twoPts = InputExecutor.sampleStrokePoints([CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], smooth: true)
        try check(twoPts.count >= 16 && twoPts.first == CGPoint(x: 0, y: 0) && twoPts.last == CGPoint(x: 100, y: 0) &&
                  twoPts.allSatisfy { abs($0.y) < 1e-6 }, "2-point smooth stroke stays collinear")

        let lBend = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 102, y: 2), CGPoint(x: 102, y: 100)]
        let sampledL = InputExecutor.sampleStrokePoints(lBend, smooth: true)
        try check(sampledL.count >= 16 && sampledL.count <= 200 &&
                  sampledL.allSatisfy { $0.x >= -2.0 && $0.x <= 106.0 && $0.y >= -2.0 && $0.y <= 102.0 },
                  "centripetal α=0.5 avoids extreme overshoot on 50:1 non-uniform L-bend")

        let poly = InputExecutor.sampleStrokePoints(lBend, smooth: false)
        try check(poly.allSatisfy { $0.x >= 0 && $0.x <= 102 && $0.y >= 0 && $0.y <= 100 }, "smooth=false strictly follows polyline")

        // ProgressGuard: nav/editing key repeatLimit = 10 & shell success resets ineffective
        let cg = try makeSyntheticImage(width: 100, height: 100)
        let frame = Observation(
            pid: 1, bundle: "com.test.NLE", name: "NLE", windowID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            ax: AXContext(windowTitle: "Edit", windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), items: [], focusedRole: "", secure: false, focusedFrame: nil),
            picture: try Picture(cg), captured: Date()
        )
        var guardState = ProgressGuard()
        let cutKey = Action(kind: .key, keys: ["CMD", "B"])
        for _ in 0..<8 {
            try guardState.before(cutKey, in: frame)
        }
        try check(try guardState.recordShell(exitCode: 0) == true && guardState.ineffective == 0,
                  "shell exit=0 resets ineffective counter")

        // 4 distinct closed strokes sharing (500,500) start/end (e.g. petals) must NOT falsely trip repeatLimit=4
        let petals: [[UnitPoint]] = [
            [UnitPoint(500, 500), UnitPoint(400, 300), UnitPoint(500, 200), UnitPoint(500, 500)],
            [UnitPoint(500, 500), UnitPoint(650, 350), UnitPoint(700, 500), UnitPoint(500, 500)],
            [UnitPoint(500, 500), UnitPoint(600, 700), UnitPoint(500, 800), UnitPoint(500, 500)],
            [UnitPoint(500, 500), UnitPoint(350, 650), UnitPoint(300, 500), UnitPoint(500, 500)],
        ]
        var petalGuard = ProgressGuard()
        for pts in petals {
            try petalGuard.before(Action(kind: .stroke, points: pts), in: frame)
        }

        // CompletionTracker: 3+ verified actions between milestones resets stalledReports (unlike 1-click oscillation)
        var longTracker = CompletionTracker()
        let progressDone = try Core.parse(#"{"kind":"done","completion":"progress","summary":"第一段粗剪完成","remaining":"继续加转场"}"#)
        for _ in 0..<4 {
            longTracker.observed(Action(kind: .click), evidence: .controls)
            longTracker.observed(Action(kind: .drag), evidence: .screen)
            longTracker.observed(Action(kind: .key, keys: ["CMD", "B"]), evidence: .content)
            try check(longTracker.assess(progressDone, wholeGoal: true) != .unresolved,
                      "sustained 3+ verified steps between milestones never falsely triggers .unresolved")
        }
    }

    private static func testActiveShellController() async throws {
        try check(ActiveShellController.isLongMediaCommand("ffmpeg -i in.mp4 out.mp4") &&
                  !ActiveShellController.isLongMediaCommand("ls -la /tmp"), "long media detector")
        try check(ActiveShellController.resolvedTimeoutSeconds(for: "ffmpeg -version", requested: nil) == 120 &&
                  ActiveShellController.resolvedTimeoutSeconds(for: "ls", requested: nil) == 30, "adaptive shell timeouts")

        let formatted = ActiveShellController.formatTruncatedOutput(
            String(repeating: "中", count: 600) + String(repeating: "M", count: 3000) + String(repeating: "🎬", count: 1200) + " key=sk-1234567890abcdef TAIL_OK",
            maxBytes: 6144
        )
        try check(formatted.utf8.count <= 6144 && formatted.contains("...[truncated ") &&
                  formatted.hasSuffix("TAIL_OK") && !formatted.contains("sk-1234567890abcdef"),
                  "head+tail 6KB UTF-8 safe truncation preserves tail & redacts secrets")

        let shell = ActiveShellController()
        let attempt = UUID()
        let stdinRes = try await shell.execute(command: "cat && echo STDIN_EOF_OK", cwd: "/tmp", timeoutSeconds: 5, attempt: attempt)
        try check(stdinRes.succeeded && stdinRes.combinedOutput.contains("STDIN_EOF_OK"), "stdin=/dev/null never blocks")

        let bigRes = try await shell.execute(
            command: "python3 -c 'print(\"HEAD_OK\"); print(\"A\" * 80000); print(\"TAIL_OK\")'",
            cwd: "/tmp", timeoutSeconds: 10, attempt: attempt
        )
        try check(bigRes.succeeded && bigRes.combinedOutput.contains("HEAD_OK") && bigRes.combinedOutput.contains("TAIL_OK"),
                  "80KB pipe drains cleanly without deadlock")

        // Default cwd == nil lands in sandbox AirCueWork temp dir (never $HOME)
        let defaultCwdRes = try await shell.execute(command: "pwd", cwd: nil, timeoutSeconds: 5, attempt: attempt)
        try check(defaultCwdRes.succeeded && defaultCwdRes.combinedOutput.contains("AirCueWork"),
                  "default cwd isolates into AirCueWork temp directory: \(defaultCwdRes.combinedOutput)")

        // Process-group kill terminates spawned background grandchild with zero orphans
        let cancelAttempt = UUID()
        let pidFile = "/tmp/aircue_pgid_test_\(UUID().uuidString).pid"
        defer { try? FileManager.default.removeItem(atPath: pidFile) }
        let epochBefore = shell.currentLaunchEpoch
        let running = Task {
            try await shell.execute(command: "sleep 30 & echo $! > '\(pidFile)'; wait", cwd: "/tmp", timeoutSeconds: 30, attempt: cancelAttempt)
        }
        for _ in 0..<40 {
            if FileManager.default.fileExists(atPath: pidFile) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let childPID = pid_t(((try? String(contentsOfFile: pidFile, encoding: .utf8)) ?? "").trimmed) ?? 0
        try check(childPID > 1, "spawned grandchild pid=\(childPID)")
        shell.cancel(attempt: cancelAttempt)
        try check(shell.currentLaunchEpoch > epochBefore, "cancel bumps launchEpoch")
        let cancelledRes = try await running.value
        try check(cancelledRes.cancelled && !cancelledRes.succeeded, "cancelled shell reports cancelled=true")
        try await Task.sleep(for: .milliseconds(350))
        try check(Darwin.kill(childPID, 0) != 0, "process-group SIGTERM/SIGKILL killed grandchild pid=\(childPID)")
    }

    private static func testArchivePolicyBudgetAndDriftMonitor() throws {
        let img = try makeSyntheticImage(width: 960, height: 600)
        guard let compact = EpisodicFrameArchive.compactJPEG(from: img, maxEdge: 768, quality: 0.55) else {
            throw Failure.failed("compactJPEG failed")
        }
        let archive = EpisodicFrameArchive(maxFrames: 48)
        for s in 1...55 {
            archive.append(step: s, bundle: "com.test.App", windowTitle: "W\(s)", label: s == 1 ? "initial" : "post_action", note: s == 30 ? "render_done" : "s\(s)", jpegData: compact)
        }
        try check(archive.count == 48 && archive.allFrames.first?.seq == 1 && archive.allFrames.last?.seq == 55,
                  "EpisodicFrameArchive caps at 48 while preserving seq==1")
        let recalled = archive.recallFrames(stepRange: 10...40, maxImages: 4)
        try check(recalled.frames.count == 4 && recalled.frames.first?.step == 10 && recalled.frames.last?.step == 40,
                  "recallFrames evenly samples endpoints")
        try check(archive.recallFrames(keyword: "render_done", maxImages: 4).frames.first?.step == 30, "keyword recall")
        // Privacy redlines: reject ax.secure, limitedSharing, credential vault bundle, and stale generation
        let secureObs = Observation(
            pid: 1, bundle: "com.test.App", name: "App", windowID: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            ax: AXContext(windowTitle: "Login", windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), items: [], focusedRole: "AXTextField", secure: true, focusedFrame: nil),
            picture: try Picture(img), captured: Date()
        )
        let limitedObs = Observation(
            pid: 1, bundle: "com.test.App", name: "App", windowID: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            ax: AXContext(windowTitle: "Hidden", windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), items: [], focusedRole: "", secure: false, focusedFrame: nil),
            picture: try Picture(img), captured: Date(), limitedSharing: true
        )
        let vaultObs = Observation(
            pid: 1, bundle: "com.1password.1password", name: "1Password", windowID: 1, bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            ax: AXContext(windowTitle: "Vault", windowFrame: CGRect(x: 0, y: 0, width: 400, height: 300), items: [], focusedRole: "", secure: false, focusedFrame: nil),
            picture: try Picture(img), captured: Date()
        )
        let oldArchiveGen = archive.currentGeneration
        archive.reset()
        try check(archive.append(step: 1, observation: secureObs, label: "post") == nil, "EpisodicFrameArchive rejects ax.secure")
        try check(archive.append(step: 1, observation: limitedObs, label: "post") == nil, "EpisodicFrameArchive rejects limitedSharing")
        try check(archive.append(step: 1, observation: vaultObs, label: "post") == nil, "EpisodicFrameArchive rejects credential vault bundle")
        try check(archive.append(step: 1, bundle: "com.test.App", windowTitle: "W", label: "post", jpegData: compact, expectedGeneration: oldArchiveGen) == nil,
                  "EpisodicFrameArchive drops stale generation")

        let refl = PostBurstReflection.parse(#"<think>checking</think>```json{"task_completed":false,"should_continue":true,"progress_made":true,"goal_progress_pct":70,"next_action_plan":"export","need_more_steps":true,"recall_range":[1,10]}```"#)
        try check(refl?.taskCompleted == false && refl?.goalProgressPct == 70 && refl?.recallRange == (1...10), "PostBurstReflection.parse")
        try check(!PostBurstPolicy.shouldReflectOnDone(isComplexTask: false, step: 2, inAppEffects: 1, disputedContinuation: false, doneAudits: 0),
                  "simple 1-2 step click skips reflector at 0ms")
        try check(PostBurstPolicy.shouldReflectOnDone(isComplexTask: true, step: 1, inAppEffects: 1, disputedContinuation: false, doneAudits: 0),
                  "complex task audits done")

        var budget = DynamicStepBudget(configuredMaxSteps: 14, isComplexTask: true)
        try check(budget.currentBudget == 20, "complex starts at 20")
        try check(budget.tryExpand(currentStep: 18, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true) && budget.currentBudget == 32, "+12 expansion")
        _ = budget.tryExpand(currentStep: 30, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true)
        _ = budget.tryExpand(currentStep: 42, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true)
        try check(budget.currentBudget == 48 && !budget.tryExpand(currentStep: 47, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true), "hard ceiling 48")

        let drift = ThinkingDriftMonitor(threshold: 0.025, maxFrames: 4, width: 320, height: 200)
        let base = [UInt8](repeating: 100, count: 320 * 200)
        drift.setBaseline(luma: base)
        var topOnly = base
        for i in 0..<(8 * 320) { topOnly[i] = 250 }
        try check(drift.record(luma: topOnly) == 0.0 && !drift.needsRefocus, "top 4% menu bar masked")
        for k in 1...6 {
            var body = base
            for i in (10 * 320)..<(30 * 320) { body[i] = UInt8(200 + k) }
            _ = drift.record(luma: body)
        }
        try check(drift.needsRefocus && drift.retainedFrames.count == 4, "drift monitor caps retained frames at 4")
    }

    @MainActor
    private static func testModelClientThinkRescueKVStabilityAndReflect() async throws {
        // Early click SSE preview + strict alternating think rescue
        var rs = ReplyStream()
        try rs.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":420,\"y\":310,"}}]}}]}"#.utf8))
        let early = rs.peekEarlyClick()
        try check(early?.x == 420 && early?.y == 310 && rs.peekEarlyClick() == nil, "peekEarlyClick emits once on delimited ints")
        var rsPx = ReplyStream(coordinateSpace: .imagePixels, imagePixelSize: CGSize(width: 1280, height: 720))
        try rsPx.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c2","function":{"name":"pc.operate","arguments":"{\"kind\":\"click\",\"x\":640,\"y\":360,"}}]}}]}"#.utf8))
        let earlyPx = rsPx.peekEarlyClick()
        try check(earlyPx?.x == 500 && earlyPx?.y == 500 && rsPx.peekEarlyClick() == nil,
                  "peekEarlyClick normalizes imagePixels coordinates to 0..1000 and handles pc.operate")

        let rescueMsgs = ModelClient.buildThinkRescueMessages(
            baseMessages: [["role": "system", "content": "sys"], ["role": "user", "content": "u1"]],
            reasoningText: String(repeating: "思", count: 2200)
        )
        try check(rescueMsgs.compactMap { $0["role"] as? String } == ["system", "user", "assistant", "user"],
                  "think rescue maintains strict user->assistant->user alternation")

        let server = try LoopbackHTTPServer { reqIdx, _ in
            if reqIdx == 0 {
                let s1 = Data("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"深度推理中...\"}}]}\n\n".utf8)
                let s2 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n".utf8)
                return ("200 OK", "text/event-stream", [s1, s2])
            } else if reqIdx == 1 {
                let s1 = Data("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"r1\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"click\\\",\\\"x\\\":300,\\\"y\\\":400}\"}}]}}]}\n\n".utf8)
                let s2 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n".utf8)
                return ("200 OK", "text/event-stream", [s1, s2])
            } else if reqIdx == 2 {
                let s1 = Data("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"r2\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"wait\\\",\\\"ms\\\":200}\"}}]}}]}\n\n".utf8)
                let s2 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n".utf8)
                return ("200 OK", "text/event-stream", [s1, s2])
            } else {
                let reflectJSON = #"{"task_completed":false,"should_continue":true,"progress_made":true,"goal_progress_pct":55,"verified_evidence":"已执行","missing_or_defect":"还差导出","next_action_plan":"点击导出","prefer_shortcuts":true,"need_more_steps":false}"#
                let encoded1 = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": reflectJSON]]]])
                let encoded2 = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": [String: Any](), "finish_reason": "stop"]]])
                let sse = Data("data: ".utf8) + encoded1 + Data("\n\ndata: ".utf8) + encoded2 + Data("\n\ndata: [DONE]\n\n".utf8)
                return ("200 OK", "text/event-stream", [sse])
            }
        }
        defer { server.close() }

        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "lh-loopback", name: "LH", baseURL: server.baseURL, apiProtocol: .chat,
            model: "qwen3.5-plus", useToolCalls: true, thinking: .medium, builtIn: false
        )
        let provider = try Provider(prefs, token: "test-token")
        let client = ModelClient()
        let kv = SharedVisionKVSession()
        let gen0 = kv.currentGeneration

        let img = try makeSyntheticImage(width: 200, height: 160, gradient: true)
        let pic = try Picture(img)
        let compact = EpisodicFrameArchive.compactJPEG(from: img)!
        let obs1 = Observation(
            pid: 1, bundle: "com.test.App", name: "Test", windowID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            ax: AXContext(windowTitle: "Ed", windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                          items: [AXItem(id: 1, role: "AXButton", label: "Save", frame: CGRect(x: 10, y: 10, width: 50, height: 24), canPress: true)],
                          focusedRole: "", secure: false, focusedFrame: nil),
            picture: pic, captured: Date()
        )
        let obs2 = Observation(
            pid: 1, bundle: "com.test.App", name: "Test", windowID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            ax: AXContext(windowTitle: "Ed", windowFrame: CGRect(x: 0, y: 0, width: 1000, height: 800), items: [], focusedRole: "", secure: false, focusedFrame: nil),
            picture: pic, captured: Date()
        )

        let r1 = try await client.planStreamingWithReply(provider: provider, goal: "剪辑", frame: obs1, kvSession: kv, history: ["h1"], apps: ["Test"]) { _ in }
        try check(r1.commands == [.action(Action(kind: .click, x: 300, y: 400, count: 1, button: "left"))] && kv.turnCount == 0,
                  "think-rescue succeeds and does not auto-commit kvSession")
        kv.commitTurn(userText: r1.userPrompt, image: compact, previousImage: nil, assistantReply: r1.rawAssistantReply, expectedGeneration: gen0)

        let r2 = try await client.planStreamingWithReply(
            provider: provider, goal: "剪辑", frame: obs2, kvSession: kv,
            history: [
                "第1步：旧步骤不要重复",
                "第2步：执行本地命令 `ffprobe a.mp4` → exit=0。输出：duration=12.4s",
                "【当前阶段计划】继续导出",
                "【红十字落点自纠】核对偏移",
                "核对用户要求的整体结果"
            ],
            apps: ["Test"]
        ) { _ in }
        try check(r2.commands == [.action(Action(kind: .wait, ms: 200))] &&
                  r2.userPrompt.contains("duration=12.4s") &&
                  r2.userPrompt.contains("【当前阶段计划】"),
                  "follow-up KV turn preserves shell output even when followed by 3 trailing guidance hints")
        kv.commitTurn(userText: r2.userPrompt, image: compact, previousImage: nil, assistantReply: r2.rawAssistantReply, expectedGeneration: gen0)

        let refl = try await client.reflectPostBurst(provider: provider, prompt: "核验进度", frame: obs2, extraImages: [compact], kvSession: kv)
        try check(refl.reflection?.goalProgressPct == 55 && kv.turnCount == 4, "reflectPostBurst parses JSON without mutating KV")

        let reqs = server.requests
        try check(reqs.count == 4, "expected 4 requests (initial+rescue+step2+reflect), got \(reqs.count)")
        let sys0 = (reqs[0].bodyJSON["messages"] as? [[String: Any]])?.first?["content"] as? String
        let sys2 = (reqs[2].bodyJSON["messages"] as? [[String: Any]])?.first?["content"] as? String
        let sys3 = (reqs[3].bodyJSON["messages"] as? [[String: Any]])?.first?["content"] as? String
        try check(sys0 != nil && sys0 == sys2 && sys0 == sys3, "Message 0 byte-identical across AX non-empty, AX empty, and reflectPostBurst")
        let t0 = try JSONSerialization.data(withJSONObject: reqs[0].bodyJSON["tools"] as Any, options: [.sortedKeys])
        let t1 = try JSONSerialization.data(withJSONObject: reqs[1].bodyJSON["tools"] as Any, options: [.sortedKeys])
        let t2 = try JSONSerialization.data(withJSONObject: reqs[2].bodyJSON["tools"] as Any, options: [.sortedKeys])
        let t3 = try JSONSerialization.data(withJSONObject: reqs[3].bodyJSON["tools"] as Any, options: [.sortedKeys])
        try check(t0 == t1 && t0 == t2 && t0 == t3, "tools JSON byte-identical across step1, rescue, empty-AX step2, and reflectPostBurst")
        try check((reqs[3].bodyJSON["tool_choice"] as? String) == "none", "reflectPostBurst sets tool_choice=none while preserving tools prefix")
        let reflectLastText = (((reqs[3].bodyJSON["messages"] as? [[String: Any]])?.last?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        try check(reflectLastText.contains("\"task_completed\"") && reflectLastText.contains("严禁调用"),
                  "reflectPostBurst prompt explicitly enforces JSON-only schema and forbids operate tool")
        try check(reqs[0].bodyJSON["max_tokens"] as? Int == 4096 &&
                  reqs[1].bodyJSON["max_tokens"] as? Int == 600 &&
                  reqs[3].bodyJSON["max_tokens"] as? Int == 4096,
                  "token budgets enforced (4096 thinking / 600 rescue / 4096 reflect)")
    }

    @MainActor
    private static func testCodexCherryPickHardening() throws {
        // 1. ReplyStream Responses API hardening (poll snapshot, args consistency, non-doubling, inline <think> compat)
        var pollStream = ReplyStream()
        try pollStream.add(Data(#"{"status":"in_progress","output":[{"type":"function_call","id":"i1","call_id":"c1","name":"operate","arguments":"{\"kind\":\"click\",\"x\":10,\"y\":20}"}]}"#.utf8))
        try check(!pollStream.ended && !pollStream.hasVisibleActionOrText, "in_progress poll snapshot is ignored")
        try pollStream.add(Data(#"{"status":"completed","output":[{"type":"function_call","status":"completed","id":"i1","call_id":"c1","name":"operate","arguments":"{\"kind\":\"click\",\"x\":10,\"y\":20}"}]}"#.utf8))
        try check(pollStream.ended, "completed snapshot commits cleanly")

        var reorderStream = ReplyStream()
        try reorderStream.add(Data(#"{"type":"response.function_call_arguments.delta","item_id":"i1","call_id":"c1","name":"operate","delta":"{\"kind\":\"click\",\"x\":100,\"y\":200}"}"#.utf8))
        try reorderStream.add(Data(#"{"type":"response.function_call_arguments.done","item_id":"i1","call_id":"c1","name":"operate","arguments":"{\"y\":200,\"x\":100,\"kind\":\"click\"}"}"#.utf8))
        try reorderStream.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","status":"completed","id":"i1","call_id":"c1","name":"operate","arguments":"{\"x\":100,\"kind\":\"click\",\"y\":200}"}]}}"#.utf8))
        try check(reorderStream.ended, "key-reordered equivalent args pass consistency check")

        var conflictStream = ReplyStream()
        try conflictStream.add(Data(#"{"type":"response.function_call_arguments.delta","item_id":"i1","call_id":"c1","name":"operate","delta":"{\"kind\":\"click\",\"x\":100,\"y\":200}"}"#.utf8))
        try rejects("conflicting final tool arguments") {
            try conflictStream.add(Data(#"{"type":"response.function_call_arguments.done","item_id":"i1","call_id":"c1","name":"operate","arguments":"{\"kind\":\"click\",\"x\":999,\"y\":200}"}"#.utf8))
        }

        var thinkTextStream = ReplyStream()
        try thinkTextStream.add(Data(#"{"type":"response.output_text.delta","delta":"<think>analyzing</think>{\"ok\":true}"}"#.utf8))
        try thinkTextStream.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"<think>analyzing</think>{\"ok\":true}"}]}]}}"#.utf8))
        try check(thinkTextStream.committedText && thinkTextStream.text == #"{"ok":true}"# && thinkTextStream.reasoningText == "analyzing",
                  "inline <think> in Responses output_text delta does not false-conflict with response.completed")

        var textConflictStream = ReplyStream()
        try textConflictStream.add(Data(#"{"type":"response.output_text.delta","delta":"hello"}"#.utf8))
        try rejects("contradictory final output_text") {
            try textConflictStream.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"tampered"}]}]}}"#.utf8))
        }

        var incompleteItemStream = ReplyStream()
        try rejects("incomplete output item in response.completed") {
            try incompleteItemStream.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"in_progress","content":[{"type":"output_text","text":"partial"}]}]}}"#.utf8))
        }

        var emptyDeltaKeepalive = ReplyStream()
        try emptyDeltaKeepalive.add(Data(#"{"type":"response.output_text.delta","delta":""}"#.utf8))
        try emptyDeltaKeepalive.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"message","status":"completed","content":[{"type":"output_text","text":"{\"ok\":true}"}]}]}}"#.utf8))
        try check(emptyDeltaKeepalive.committedText && emptyDeltaKeepalive.text == #"{"ok":true}"#,
                  "empty output_text.delta keepalive does not false-conflict with response.completed")

        // 2. GoalReport: <think> + code fence stripping + mid-task proofs:[] + Chinese "无" sentinel + pinned outcomes
        let midTaskEmptyProofs = GoalReport.read(#"{"task_completed":false,"missing_or_defect":"还差导出","outcomes":["裁剪片头","导出视频"],"proofs":[]}"#)
        try check(midTaskEmptyProofs != nil && midTaskEmptyProofs?.malformed == false &&
                  midTaskEmptyProofs?.outcomes == ["裁剪片头", "导出视频"] && midTaskEmptyProofs?.proofs == nil,
                  "mid-task reflection with proofs:[] pins outcomes instead of marking malformed")
        let completedWithWuSentinel = GoalReport.read(#"{"task_completed":true,"missing_or_defect":"无缺失。","outcomes":["裁剪片头","导出视频"],"proofs":["时间轴已剪去片头","桌面可见 out.mp4"]}"#)
        try check(completedWithWuSentinel != nil && completedWithWuSentinel?.remaining.isEmpty == true &&
                  GoalReport.coverage(completedWithWuSentinel, against: ["裁剪片头", "导出视频"]) == .complete,
                  "Chinese sentinel missing_or_defect ('无缺失。') does not falsely veto complete proofs")
        let emptyBothArrays = GoalReport.read(#"{"task_completed":true,"missing_or_defect":"无","outcomes":[],"proofs":[]}"#)
        try check(emptyBothArrays == nil, "empty outcomes:[] + proofs:[] returns nil instead of malformed")
        try check(AppTarget.blocked("com.aircue.mac.dev") && AppTarget.blocked("com.aircue.mac"),
                  "isolated AirCue Dev bundle ID is mutually blocked")
        let mergedPrompt = "原目标：在星册里搜索春天\n用户刚刚实时插话（最高优先级）：打开云画画一朵花\n请结合最新画面一次性判断"
        try check(CommandPlan.steps(mergedPrompt, apps: []) == [mergedPrompt],
                  "CommandPlan.steps preserves multi-line ULB preemptive-replan meta-prompt intact")

        let fencedReport = GoalReport.read("<think>verify</think>\n```json\n{\"outcomes\":[\"表格\",\"图例\"],\"proofs\":[\"四列可见\",\"下方蓝色图例\"],\"remaining\":\"\"}\n```")
        try check(fencedReport != nil && fencedReport?.malformed == false &&
                  GoalReport.coverage(fencedReport, against: ["表格", "图例"]) == .complete,
                  "GoalReport strips <think> and code fences and accepts complete proofs")
        let missingProof = GoalReport.read(#"{"outcomes":["表格","图例"],"proofs":["四列可见",""],"remaining":""}"#)
        try check({ if case .missing(let msg) = GoalReport.coverage(missingProof, against: ["表格", "图例"]) { return msg.contains("图例") }; return false }(),
                  "GoalReport rejects empty proof for pinned outcome")
        let tautologyProof = GoalReport.read(#"{"outcomes":["表格","图例"],"proofs":["表格","下方蓝色图例"],"remaining":""}"#)
        try check({ if case .missing(let msg) = GoalReport.coverage(tautologyProof, against: ["表格", "图例"]) { return msg.contains("表格") }; return false }(),
                  "GoalReport rejects tautological proof matching outcome text")
        let sharedProof = GoalReport.read(#"{"outcomes":["表格","图例"],"proofs":["页面已打开","页面已打开"],"remaining":""}"#)
        try check({ if case .missing(let msg) = GoalReport.coverage(sharedProof, against: ["表格", "图例"]) { return msg.contains("相同") }; return false }(),
                  "GoalReport rejects duplicated proof reused across outcomes")
        let droppedOutcome = GoalReport.read(#"{"outcomes":["表格"],"proofs":["四列可见"],"remaining":""}"#)
        try check({ if case .missing(let msg) = GoalReport.coverage(droppedOutcome, against: ["表格", "图例"]) { return msg.contains("更换或遗漏") }; return false }(),
                  "GoalReport rejects dropped or reordered pinned outcomes")

        var checklist = GoalChecklistState()
        checklist.pinIfEmpty(from: fencedReport)
        checklist.pinIfEmpty(from: droppedOutcome)
        try check(checklist.outcomes == ["表格", "图例"], "GoalChecklistState pins first valid outcomes immutably")

        let reflWithChecklist = PostBurstReflection.parse(#"<think>audit</think>```json{"task_completed":true,"should_continue":false,"progress_made":true,"goal_progress_pct":100,"verified_evidence":"ok","missing_or_defect":"","next_action_plan":"","outcomes":["表格","图例"],"proofs":["四列可见",""]}```"#)
        try check(reflWithChecklist?.taskCompleted == true &&
                  reflWithChecklist?.outcomes == ["表格", "图例"] &&
                  { if case .missing = GoalReport.coverage(reflWithChecklist?.goalReport, against: checklist.outcomes) { return true }; return false }(),
                  "PostBurstReflection extracts GoalReport so incomplete proofs veto premature task_completed")

        // 3. VisualComparison.needed omits redundant previousImage on strong structural evidence, preserves on drag/stroke/weak
        let click = Action(kind: .click, x: 500, y: 500)
        let drag = Action(kind: .drag, from: UnitPoint(100, 100), to: UnitPoint(300, 300))
        let stroke = Action(kind: .stroke, points: [UnitPoint(100, 100), UnitPoint(200, 200)])
        try check(!VisualComparison.needed(after: click, evidence: .title, requested: false) &&
                  !VisualComparison.needed(after: click, evidence: .controls, requested: false) &&
                  VisualComparison.needed(after: click, evidence: .unchanged, requested: false) &&
                  VisualComparison.needed(after: click, evidence: .title, requested: true) &&
                  VisualComparison.needed(after: drag, evidence: .content, requested: false) &&
                  VisualComparison.needed(after: stroke, evidence: .content, requested: false),
                  "VisualComparison.needed drops previous frame on clear transitions and preserves on drag/stroke/weak/requested")

        // 4. CompletionTracker.canContinueBatch safety gates
        let before = try Practice().render()
        let focused = try Practice(focused: true).render()
        let boxClick = Action(kind: .click, x: 500, y: 810)
        let focusFeedback = ActionFeedback.compare(before: before, after: focused, action: boxClick)
        let missFeedback = ActionFeedback.compare(before: before, after: focused, action: click)
        let textAct = Action(kind: .text, text: "hello")
        let shellAct = Action(kind: .shell, command: "echo ok")
        try check(focusFeedback.evidence == .focus &&
                  CompletionTracker.canContinueBatch(textAct, after: boxClick, before: before, feedback: focusFeedback, reviewed: false, submitted: false),
                  "canContinueBatch allows text after confirmed focus click")
        try check(!CompletionTracker.canContinueBatch(textAct, after: click, before: before, feedback: missFeedback, reviewed: false, submitted: false) &&
                  !CompletionTracker.canContinueBatch(textAct, after: boxClick, before: before, feedback: focusFeedback, reviewed: true, submitted: false) &&
                  !CompletionTracker.canContinueBatch(textAct, after: boxClick, before: before, feedback: focusFeedback, reviewed: false, submitted: true) &&
                  !CompletionTracker.canContinueBatch(textAct, after: shellAct, before: before, feedback: focusFeedback, reviewed: false, submitted: false),
                  "canContinueBatch blocks after blank-space click, review, submission, or shell action")
    }
}
