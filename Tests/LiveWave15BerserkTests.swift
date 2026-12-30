import AppKit
import CoreGraphics
import Foundation

/// Wave 15 (Plan 2 "Berserk Mode") comprehensive offline verification suite + `[BERSERK-BENCH]`.
/// Deterministic even when `IsSecureEventInputEnabled() == true` by passing `checkLiveSecureInput: false`
/// on synthetic `PostActionSettleGate.verify` frames.
@MainActor
enum LiveWave15BerserkTests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave15BerserkTests failed: \(message)") }
    }

    static func run(base: URL) async throws {
        try await test1PreferencesCodableAndSessionSaveSync(base: base)
        try await test2KVSignatureToolSchemaAndLazyURLSessionPools()
        try test3EndpointTelemetryGovernorAndLaneGate()
        try await test4ThreeLaneZeroMsHedgeRaceAndRedTeamInvariants()
        try test5BerserkSlimPromptSchemaAndModelContextAudit()
        try await test6SpeculativeBufferFourSlotRollingSnowball()
        let settleAvgMs = try test7PostActionSettleGateAndMicroBench()

        let settleFmt = String(format: "%.4f", settleAvgMs)
        print("[BERSERK-BENCH] settleGate=\(settleFmt)ms")
        print("PASS LiveWave15BerserkTests (Pillars 1-4 + Red-Team + [BERSERK-BENCH])")
    }

    // MARK: - Synthetic Fixtures

    private static func makeCheckerImage(
        width: Int = 320,
        height: Int = 200,
        mutatePixels: ((inout [UInt8], Int, Int) -> Void)? = nil
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let rowStart = y * width * 4
            let stripeY = (y / 20) % 2
            for x in 0..<width {
                let idx = rowStart + x * 4
                let v: UInt8 = (((x / 20) + stripeY) % 2 == 0) ? 210 : 50
                rgba[idx] = v
                rgba[idx + 1] = v
                rgba[idx + 2] = v
                rgba[idx + 3] = 255
            }
        }
        mutatePixels?(&rgba, width, height)
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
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
            throw DiveError("failed to synthesize \(width)x\(height) CGImage")
        }
        return cg
    }

    private static func makeUniformImage(width: Int = 320, height: Int = 200, luma: UInt8 = 240) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in stride(from: 0, to: rgba.count, by: 4) {
            rgba[i] = luma
            rgba[i + 1] = luma
            rgba[i + 2] = luma
            rgba[i + 3] = 255
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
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
            throw DiveError("failed to synthesize uniform CGImage")
        }
        return cg
    }

    private static func makeObservation(
        pid: pid_t = 4242,
        bundle: String = "com.apple.Safari",
        name: String = "Safari",
        windowID: CGWindowID = 808,
        windowTitle: String = "Docs",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 1000),
        isDesktop: Bool = true,
        focusedRole: String = "AXWebArea",
        focusedFrame: CGRect? = CGRect(x: 100, y: 120, width: 220, height: 32),
        items: [AXItem] = [],
        readouts: [AXReadout] = [],
        hasModalOrSheet: Bool = false,
        secure: Bool = false,
        limitedSharing: Bool = false,
        image: CGImage? = nil
    ) throws -> Observation {
        let cg = try image ?? makeCheckerImage()
        let pic = try Picture(cg, quality: 0.78)
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: bounds,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
            readouts: readouts,
            axReadable: true,
            axTraversalComplete: true,
            axFocusQueryClean: true,
            hasNonShellAXNode: !items.isEmpty,
            hasModalOrSheet: hasModalOrSheet
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: pic,
            captured: Date(),
            captureRoute: "test",
            limitedSharing: limitedSharing,
            isDesktop: isDesktop,
            windowBounds: bounds
        )
    }

    private static func makeBerserkProvider(
        baseURL: String,
        berserkMode: Bool = true,
        thinking: ThinkingMode = .off,
        useToolCalls: Bool = true
    ) throws -> Provider {
        var prefs = Preferences()
        prefs.berserkMode = berserkMode
        prefs.activeProvider = ProviderPreset(
            id: "berserk-test-\(UUID().uuidString)",
            name: "Berserk Test",
            baseURL: baseURL,
            apiProtocol: .chat,
            model: "qwen3-vl-plus",
            fallbackModel: "qwen3-vl-plus",
            useToolCalls: useToolCalls,
            thinking: thinking,
            builtIn: false,
            capabilities: ProviderCapabilities(
                supportsToolCalls: true,
                forcedToolChoiceSupported: true,
                supportsImageFirstPrefixCaching: true
            )
        )
        return try Provider(prefs, token: "sk-berserk-test-token")
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0
        @discardableResult func increment() -> Int {
            lock.withLock {
                storage += 1
                return storage
            }
        }
        var value: Int { lock.withLock { storage } }
    }

    // MARK: - Mock URLProtocol for 3-Lane 0ms Hedge Race & Lazy Pools

    private final class BerserkMockURLProtocol: URLProtocol, @unchecked Sendable {
        struct ScriptedStep: Sendable {
            let delayMs: Int
            let statusCode: Int
            let chunks: [(afterMs: Int, sse: String)]
        }

        private static let registryLock = NSLock()
        private static var handlers: [String: @Sendable (Int, URLRequest) -> ScriptedStep] = [:]
        private static var hitCounters: [String: Int] = [:]

        static func register(host: String, handler: @escaping @Sendable (Int, URLRequest) -> ScriptedStep) {
            registryLock.withLock {
                handlers[host] = handler
                hitCounters[host] = 0
            }
        }

        static func unregister(host: String) {
            registryLock.withLock {
                handlers.removeValue(forKey: host)
                hitCounters.removeValue(forKey: host)
            }
        }

        static func hits(for host: String) -> Int {
            registryLock.withLock { hitCounters[host] ?? 0 }
        }

        private let stateLock = NSLock()
        private var stopped = false
        private var workItems: [DispatchWorkItem] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let host = request.url?.host ?? ""
            let (hitIndex, handler): (Int, (@Sendable (Int, URLRequest) -> ScriptedStep)?) = Self.registryLock.withLock {
                let next = (Self.hitCounters[host] ?? 0) + 1
                Self.hitCounters[host] = next
                return (next, Self.handlers[host])
            }
            let step = handler?(hitIndex, request) ?? ScriptedStep(
                delayMs: 0,
                statusCode: 200,
                chunks: [(0, Self.toolSSE(args: #"{"kind":"click","x":100,"y":100}"#, finishReason: "tool_calls"))]
            )
            let url = request.url ?? URL(string: "https://berserk.test/v1/chat/completions")!
            let headers = step.statusCode == 200
                ? ["Content-Type": "text/event-stream"]
                : ["Content-Type": "application/json"]
            let response = HTTPURLResponse(
                url: url,
                statusCode: step.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!

            let sendResponse = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let isStopped = self.stateLock.withLock { self.stopped }
                guard !isStopped else { return }
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if step.statusCode != 200 {
                    let errPayload = Data(#"{"error":{"message":"rate limited"}}"#.utf8)
                    self.client?.urlProtocol(self, didLoad: errPayload)
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
                if step.chunks.isEmpty {
                    self.client?.urlProtocolDidFinishLoading(self)
                    return
                }
                var cumulativeMs = 0
                for (idx, chunk) in step.chunks.enumerated() {
                    cumulativeMs += max(0, chunk.afterMs)
                    let isLast = (idx == step.chunks.count - 1)
                    let item = DispatchWorkItem { [weak self] in
                        guard let self else { return }
                        let cancelled = self.stateLock.withLock { self.stopped }
                        guard !cancelled else { return }
                        if !chunk.sse.isEmpty {
                            self.client?.urlProtocol(self, didLoad: Data(chunk.sse.utf8))
                        }
                        if isLast {
                            self.client?.urlProtocolDidFinishLoading(self)
                        }
                    }
                    self.stateLock.withLock {
                        if !self.stopped { self.workItems.append(item) }
                    }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(
                        deadline: .now() + .milliseconds(cumulativeMs),
                        execute: item
                    )
                }
            }
            stateLock.withLock {
                if !stopped { workItems.append(sendResponse) }
            }
            if step.delayMs <= 0 {
                DispatchQueue.global(qos: .userInitiated).async(execute: sendResponse)
            } else {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(
                    deadline: .now() + .milliseconds(step.delayMs),
                    execute: sendResponse
                )
            }
        }

        override func stopLoading() {
            let items: [DispatchWorkItem] = stateLock.withLock {
                stopped = true
                let copy = workItems
                workItems.removeAll()
                return copy
            }
            for item in items { item.cancel() }
        }

        static func toolDeltaSSE(name: String? = "operate", args: String, finishReason: String? = nil) -> String {
            var fn: [String: Any] = ["arguments": args]
            if let name { fn["name"] = name }
            let tc: [String: Any] = ["index": 0, "id": "call_b0", "function": fn]
            var choice: [String: Any] = ["delta": ["tool_calls": [tc]]]
            if let finishReason { choice["finish_reason"] = finishReason }
            let obj: [String: Any] = ["choices": [choice]]
            let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            let json = String(data: data, encoding: .utf8) ?? "{}"
            var out = "data: \(json)\n\n"
            if finishReason != nil {
                out += "data: [DONE]\n\n"
            }
            return out
        }

        static func toolSSE(args: String, finishReason: String = "tool_calls") -> String {
            toolDeltaSSE(name: "operate", args: args, finishReason: finishReason)
        }
    }

    // MARK: - 1. Preferences.berserkMode Codable & Session.savePreferences() Sync

    private static func test1PreferencesCodableAndSessionSaveSync(base: URL) async throws {
        // Legacy JSON `{}` decodes `berserkMode == nil` and inherits compile-time default.
        let legacyDecoded = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        #if BERSERK_DEFAULT
        let expectedDefault = true
        #else
        let expectedDefault = false
        #endif
        try check(legacyDecoded.berserkMode == nil && legacyDecoded.isBerserkMode == expectedDefault,
                  "legacy {} decodes berserkMode=nil and inherits build default \(expectedDefault)")

        // Explicit true / false round-trip.
        var explicitTrue = Preferences()
        explicitTrue.berserkMode = true
        let rtTrue = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(explicitTrue))
        try check(rtTrue.berserkMode == true && rtTrue.isBerserkMode == true, "explicit berserkMode=true round-trip")

        var explicitFalse = Preferences()
        explicitFalse.berserkMode = false
        let rtFalse = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(explicitFalse))
        try check(rtFalse.berserkMode == false && rtFalse.isBerserkMode == false, "explicit berserkMode=false round-trip")

        // Session.savePreferences() persists prefs, syncs speculativeBuffer capacity (4 vs 1), and discards on disable.
        let dir = base.appendingPathComponent("w15-prefs-\(UUID().uuidString)", isDirectory: true)
        let session = Session(directory: dir, ephemeral: true, resolveProvider: { try Provider($0, token: "sk-test") })
        session.prefs.berserkMode = true
        session.savePreferences()
        try check(session.speculativeBuffer.effectiveMaxInFlightSlots == 4,
                  "savePreferences(berserk=true) expands speculativeBuffer to 4 slots")
        let files = try LocalFiles(directory: dir)
        try check((try files.read()).berserkMode == true, "savePreferences persisted berserkMode=true to disk")

        let cancelledOnDisable = AtomicCounter()
        _ = session.speculativeBuffer.beginInFlight(
            utteranceID: 55,
            endpointKey: "https://ep.test/v1",
            turnEpoch: 55,
            partialText: "打开浏览器搜索",
            revision: 1
        ) {
            cancelledOnDisable.increment()
        }
        try check(session.speculativeBuffer.inFlightCount == 1, "in-flight slot registered before disabling Berserk")

        session.prefs.berserkMode = false
        session.savePreferences()
        try check(session.speculativeBuffer.effectiveMaxInFlightSlots == 1 &&
                  session.speculativeBuffer.inFlightCount == 0 &&
                  cancelledOnDisable.value == 1 &&
                  (try files.read()).berserkMode == false,
                  "savePreferences(berserk=false) shrinks to 1 slot, discards in-flight slots, and persists")

        // Startup reload picks up saved berserkMode=true and syncs capacity to 4 on init.
        session.prefs.berserkMode = true
        session.savePreferences()
        let reloaded = Session(directory: dir, ephemeral: true, resolveProvider: { try Provider($0, token: "sk-test") })
        try check(reloaded.prefs.isBerserkMode && reloaded.speculativeBuffer.effectiveMaxInFlightSlots == 4,
                  "Session.init syncs speculativeBuffer maxInFlightSlots from loaded prefs")

        // Verify Session.init wires speculativeBuffer.onDiscardAll -> client.cancelAllIsolatedLanes().
        let cancelHits = AtomicCounter()
        actor IsolatedCancelSpyPlanner: ActionPlanner {
            let counter: AtomicCounter
            init(counter: AtomicCounter) { self.counter = counter }
            func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
                Action(kind: .done, summary: "ok")
            }
            func cancelAllIsolatedLanes() async {
                counter.increment()
            }
        }
        let spyPlanner = IsolatedCancelSpyPlanner(counter: cancelHits)
        let spySession = Session(directory: dir, ephemeral: true, client: spyPlanner, resolveProvider: { try Provider($0, token: "sk-test") })
        spySession.speculativeBuffer.discardAll()
        for _ in 0..<20 where cancelHits.value == 0 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        try check(cancelHits.value >= 1, "Session.init wires speculativeBuffer.discardAll() -> client.cancelAllIsolatedLanes()")
    }

    // MARK: - 2. KV Signature Isolation, ToolSchemaKey Isolation & Lazy 4/2/2/2 + B(2)/Spec(4) Pools

    private static func test2KVSignatureToolSchemaAndLazyURLSessionPools() async throws {
        // (a) SharedVisionKVSession.Signature isolates `.standard` vs `.berserkSlim`.
        let kv = SharedVisionKVSession()
        let stdSig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "qwen3-vl-plus",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true,
            siteEvidence: false,
            coordinateSpace: .norm1000,
            authMode: .apiKey,
            promptProfile: .standard
        )
        let slimSig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "qwen3-vl-plus",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true,
            siteEvidence: false,
            coordinateSpace: .norm1000,
            authMode: .apiKey,
            promptProfile: .berserkSlim
        )
        try check(stdSig != slimSig, "SharedVisionKVSession.Signature differentiates .standard vs .berserkSlim")
        _ = kv.buildChatMessages(systemPrompt: "STANDARD_SYS", signature: stdSig, userText: "u1", image: nil, previousImage: nil)
        _ = kv.commitTurn(userText: "u1", image: nil, previousImage: nil, assistantReply: "a1", stepTag: "s1")
        let genAfterStd = kv.currentGeneration
        try check(kv.readOnlySnapshot(matching: stdSig) != nil && kv.readOnlySnapshot(matching: slimSig) == nil,
                  "readOnlySnapshot(matching:) isolates .standard from .berserkSlim")

        _ = kv.buildChatMessages(systemPrompt: "BERSERK_SYS", signature: slimSig, userText: "u2", image: nil, previousImage: nil)
        try check(kv.currentGeneration > genAfterStd &&
                  kv.readOnlySnapshot(matching: slimSig) != nil &&
                  kv.readOnlySnapshot(matching: stdSig) == nil,
                  "switching promptProfile cleanly resets KV generation and prefix")

        // (b) ToolSchemaKey isolates chatTool & responsesTool schemas while guideMode locks `.standard`.
        let stdChatJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: false, promptProfile: .standard),
            options: [.sortedKeys]
        )
        let slimChatJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: false, promptProfile: .berserkSlim),
            options: [.sortedKeys]
        )
        let stdRespJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.responsesTool(guideMode: false, withElements: true, siteEvidence: false, promptProfile: .standard),
            options: [.sortedKeys]
        )
        let slimRespJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.responsesTool(guideMode: false, withElements: true, siteEvidence: false, promptProfile: .berserkSlim),
            options: [.sortedKeys]
        )
        let guideStdJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.chatTool(guideMode: true, withElements: false, siteEvidence: false, promptProfile: .standard),
            options: [.sortedKeys]
        )
        let guideSlimJSON = try JSONSerialization.data(
            withJSONObject: ModelClient.chatTool(guideMode: true, withElements: false, siteEvidence: false, promptProfile: .berserkSlim),
            options: [.sortedKeys]
        )
        try check(stdChatJSON != slimChatJSON && stdRespJSON != slimRespJSON && slimChatJSON.count < stdChatJSON.count,
                  "ToolSchemaKey isolates .standard vs .berserkSlim for both Chat and Responses tools")
        try check(guideStdJSON == guideSlimJSON, "guideMode always locks .standard tool schema")

        // (c) Default 4/2/2/2 URLSession invariant UNCHANGED; lazy hedgeSessionB(2) & berserkSpeculativeSession(4)
        //     inherit protocolClasses and cleanly tear down in deinit.
        let poolHost = "berserk-pool-\(UUID().uuidString.prefix(8).lowercased()).test"
        let poolURL = "https://\(poolHost)/v1"
        BerserkMockURLProtocol.register(host: poolHost) { _, _ in
            BerserkMockURLProtocol.ScriptedStep(
                delayMs: 0,
                statusCode: 200,
                chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":200,"y":200}"#))]
            )
        }
        defer {
            BerserkMockURLProtocol.unregister(host: poolHost)
            EndpointTelemetryGovernor.shared.resetBerserkHedgeState(for: poolURL)
        }

        weak var weakClient: ModelClient?
        do {
            let client = ModelClient(protocolClasses: [BerserkMockURLProtocol.self])
            weakClient = client
            try check(client.foregroundMaxConnectionsPerHost == 4 &&
                      client.speculativeMaxConnectionsPerHost == 2 &&
                      client.hedgeMaxConnectionsPerHost == 2 &&
                      client.advisoryMaxConnectionsPerHost == 2 &&
                      client.hasDistinctLaneSessions,
                      "default 4/2/2/2 URLSession lane pool invariant unchanged")
            try check(client.initializedHedgeSessionBMaxConnectionsPerHost == nil &&
                      client.initializedBerserkSpeculativeMaxConnectionsPerHost == nil,
                      "hedgeSessionB and berserkSpeculativeSession remain lazily uninitialized before Berserk use")

            let frame = try makeObservation()
            let provider = try makeBerserkProvider(baseURL: poolURL, berserkMode: true)

            // Trigger 3-lane hedge -> initializes hedgeSessionB(2) inheriting BerserkMockURLProtocol.
            let res = try await client.planStreamingWithReply(
                provider: provider,
                goal: "点击按钮",
                frame: frame,
                kvSession: nil,
                ephemeral: false,
                history: [],
                apps: []
            ) { _ in }
            try check(!res.commands.isEmpty &&
                      client.initializedHedgeSessionBMaxConnectionsPerHost == 2 &&
                      BerserkMockURLProtocol.hits(for: poolHost) == 3,
                      "3-lane Berserk hedge lazily initializes hedgeSessionB(2) and inherits URLProtocol")

            // Trigger berserkSpeculativeSession(4) via planSpeculative(useBerserkPool: true).
            let specKV = SharedVisionKVSession()
            let specSig = SharedVisionKVSession.Signature(
                endpoint: poolURL,
                model: provider.preferences.model,
                apiProtocol: .chat,
                guideMode: false,
                useToolCalls: true,
                speakWhileExecuting: false,
                withElements: true,
                siteEvidence: false,
                coordinateSpace: .norm1000,
                authMode: .apiKey,
                promptProfile: .berserkSlim
            )
            _ = specKV.buildChatMessages(systemPrompt: "BERSERK_SYS", signature: specSig, userText: "u0", image: nil, previousImage: nil)
            guard let snap = specKV.readOnlySnapshot(matching: specSig) else {
                throw DiveError("expected readOnlySnapshot for specSig")
            }
            let hitsBeforeSpec = BerserkMockURLProtocol.hits(for: poolHost)
            let specRes = try await client.planSpeculative(
                snapshot: snap,
                goal: "点击按钮",
                frame: frame,
                provider: provider,
                useBerserkPool: true
            )
            try check(!specRes.commands.isEmpty &&
                      client.initializedBerserkSpeculativeMaxConnectionsPerHost == 4 &&
                      BerserkMockURLProtocol.hits(for: poolHost) == hitsBeforeSpec + 1,
                      "planSpeculative(useBerserkPool:true) lazily initializes berserkSpeculativeSession(4) and inherits URLProtocol")
        }
        try check(weakClient == nil, "ModelClient with lazy Berserk URLSessions deallocates cleanly with zero retain cycle")
    }

    // MARK: - 3. EndpointTelemetryGovernor Step-Down / Recovery & concurrentHedgeLaneCount Gate

    private static func test3EndpointTelemetryGovernorAndLaneGate() throws {
        let gov = EndpointTelemetryGovernor()
        let ep = "https://berserk-gov.test/v1"
        let t0 = ContinuousClock.now

        // Healthy endpoint starts at width 3 and NEVER drops to 2 on clean calls 8..15.
        try check(gov.berserkHedgeWidth(for: ep, now: t0) == 3, "healthy endpoint starts at 3 lanes")
        for i in 1...20 {
            let w = gov.recordBerserkCleanSuccess(endpoint: ep, now: t0 + .seconds(i))
            try check(w == 3, "healthy endpoint must stay at 3 on clean call #\(i) (got \(w))")
        }

        // First 429 drops 3 -> 1 with 120s cooldown.
        try check(gov.recordBerserkRateLimit(endpoint: ep, now: t0) == 1, "1st 429 drops width 3 -> 1")
        try check(gov.berserkHedgeWidth(for: ep, now: t0 + .seconds(119)) == 1, "stays at 1 during 120s cooldown")
        try check(gov.recordBerserkCleanSuccess(endpoint: ep, now: t0 + .seconds(60)) == 1,
                  "clean success inside 120s cooldown does not advance recovery")

        // After 120s cooldown: clean streak 1..7 -> 1, 8..15 -> 2, 16 -> 3.
        let tAfter = t0 + .seconds(121)
        for streak in 1...7 {
            let w = gov.recordBerserkCleanSuccess(endpoint: ep, now: tAfter + .milliseconds(streak))
            try check(w == 1, "streak \(streak) stays at 1 (got \(w))")
        }
        for streak in 8...15 {
            let w = gov.recordBerserkCleanSuccess(endpoint: ep, now: tAfter + .milliseconds(streak))
            try check(w == 2, "streak \(streak) recovers to 2 (got \(w))")
        }
        let w16 = gov.recordBerserkCleanSuccess(endpoint: ep, now: tAfter + .milliseconds(16))
        try check(w16 == 3 && gov.berserkHedgeWidth(for: ep, now: tAfter + .milliseconds(17)) == 3,
                  "streak 16 recovers to 3 (got \(w16))")

        // Hard gates on ExecutionBudgetPolicy.concurrentHedgeLaneCount.
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: false, authMode: .apiKey, isLocal: false, thinkingOn: false, imageCount: 1, endpoint: ep, telemetry: gov, now: tAfter
        ) == 1, "non-Berserk forces 1 lane")
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: true, authMode: .chatgptSubscription, isLocal: false, thinkingOn: false, imageCount: 1, endpoint: ep, telemetry: gov, now: tAfter
        ) == 1, "SIWC forces 1 lane")
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: true, authMode: .apiKey, isLocal: true, thinkingOn: false, imageCount: 1, endpoint: ep, telemetry: gov, now: tAfter
        ) == 1, "local endpoint forces 1 lane")
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: true, authMode: .apiKey, isLocal: false, thinkingOn: true, imageCount: 1, endpoint: ep, telemetry: gov, now: tAfter
        ) == 1, "thinkingOn forces 1 lane")
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: true, authMode: .apiKey, isLocal: false, thinkingOn: false, imageCount: 2, endpoint: ep, telemetry: gov, now: tAfter
        ) == 1, "multi-image (>1) forces 1 lane")
        try check(ExecutionBudgetPolicy.concurrentHedgeLaneCount(
            isBerserkMode: true, authMode: .apiKey, isLocal: false, thinkingOn: false, imageCount: 1, endpoint: ep, telemetry: gov, now: tAfter
        ) == 3, "eligible Berserk single-image non-thinking API turn gets 3 lanes")
    }

    // MARK: - 4. Mock URLProtocol 3-Lane 0ms Hedge Race & Winner-Lock / 429 / Truncation Invariants

    private static func test4ThreeLaneZeroMsHedgeRaceAndRedTeamInvariants() async throws {
        let frame = try makeObservation()

        // (a) 3 simultaneous lanes: bare tool header + early partial on Lane 1 MUST NOT lock winner;
        //     Lane 2 closing slot#0 locks winner; Lane 1's buffered earlyAim NEVER leaks.
        let hostA = "berserk-race-a-\(UUID().uuidString.prefix(8).lowercased()).test"
        let urlA = "https://\(hostA)/v1"
        BerserkMockURLProtocol.register(host: hostA) { hit, _ in
            switch hit {
            case 1:
                // Immediate bare tool header + unclosed partial click(111, 222), then stalls 450ms.
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 0,
                    statusCode: 200,
                    chunks: [
                        (0, BerserkMockURLProtocol.toolDeltaSSE(name: "operate", args: "")),
                        (5, BerserkMockURLProtocol.toolDeltaSSE(name: nil, args: #"{"kind":"click","x":111,"y":222,"#)),
                        (450, BerserkMockURLProtocol.toolDeltaSSE(name: nil, args: #""reason":"slow"}"#, finishReason: "tool_calls"))
                    ]
                )
            case 2:
                // Arrives slightly later (30ms) but closes slot#0 first with click(333, 444)!
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 30,
                    statusCode: 200,
                    chunks: [
                        (0, BerserkMockURLProtocol.toolDeltaSSE(name: "operate", args: #"{"kind":"click","x":333,"y":444,"#)),
                        (10, BerserkMockURLProtocol.toolDeltaSSE(name: nil, args: #""reason":"fast"}"#, finishReason: "tool_calls"))
                    ]
                )
            default:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 450,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":999,"y":999}"#))]
                )
            }
        }
        defer {
            BerserkMockURLProtocol.unregister(host: hostA)
            EndpointTelemetryGovernor.shared.resetBerserkHedgeState(for: urlA)
        }

        let clientA = ModelClient(protocolClasses: [BerserkMockURLProtocol.self])
        let provA = try makeBerserkProvider(baseURL: urlA, berserkMode: true)
        var aimsA: [EarlyAim] = []
        var readyActionsA: [Action] = []
        let resA = try await clientA.planStreamingWithReply(
            provider: provA,
            goal: "点击目标",
            frame: frame,
            kvSession: nil,
            ephemeral: false,
            history: [],
            apps: []
        ) { ev in
            switch ev {
            case .earlyAimPreview(let aim): aimsA.append(aim)
            case .actionReady(_, let act): readyActionsA.append(act)
            default: break
            }
        }
        let firstActA: Action? = resA.commands.compactMap { if case .action(let a) = $0 { return a }; return nil }.first
        try check(BerserkMockURLProtocol.hits(for: hostA) == 3, "0ms hedge fires 3 simultaneous lanes (got \(BerserkMockURLProtocol.hits(for: hostA)))")
        try check(firstActA?.kind == .click && firstActA?.x == 333 && firstActA?.y == 444,
                  "bare tool header on Lane 1 did NOT lock winner; Lane 2 slot#0 close won (\(String(describing: firstActA)))")
        try check(!aimsA.contains(where: { $0.x == 111 && $0.y == 222 }) &&
                  aimsA.last?.x == 333 && aimsA.last?.y == 444 &&
                  readyActionsA.first?.x == 333,
                  "only winning lane's earlyAim/actionReady flushed (aims=\(aimsA))")

        // Verify latest-only `earlyAim` coalescing inside HedgeRaceCoordinator.
        enum MockEv: Sendable, Equatable {
            case earlyAim(Int, Int)
            case actionReady(Int)
        }
        let coord = HedgeRaceCoordinator<MockEv>(coalesceFlush: { events in
            guard let lastIdx = events.lastIndex(where: { if case .earlyAim = $0 { return true }; return false }) else {
                return events
            }
            return events.enumerated().compactMap { idx, ev in
                if case .earlyAim = ev, idx != lastIdx { return nil }
                return ev
            }
        })
        await coord.registerLane("lane-a") {}
        await coord.registerLane("lane-b") {}
        _ = await coord.submit(laneID: "lane-a", event: .earlyAim(10, 10), isValidContentOrToolDelta: false)
        _ = await coord.submit(laneID: "lane-a", event: .earlyAim(20, 20), isValidContentOrToolDelta: false)
        _ = await coord.submit(laneID: "lane-a", event: .earlyAim(30, 30), isValidContentOrToolDelta: false)
        let winDecision = await coord.submit(laneID: "lane-a", event: .actionReady(0), isValidContentOrToolDelta: true)
        if case .won(let flushed) = winDecision {
            try check(flushed == [.earlyAim(30, 30), .actionReady(0)],
                      "HedgeRaceCoordinator coalesces buffered earlyAim to latest-only before flush (got \(flushed))")
        } else {
            throw DiveError("expected lane-a to win HedgeRaceCoordinator")
        }

        // (b) Single-lane 429 lets sibling lane win while stepping down next turn from 3 -> 1.
        let host429 = "berserk-race-429-\(UUID().uuidString.prefix(8).lowercased()).test"
        let url429 = "https://\(host429)/v1"
        BerserkMockURLProtocol.register(host: host429) { hit, _ in
            switch hit {
            case 1:
                return BerserkMockURLProtocol.ScriptedStep(delayMs: 0, statusCode: 429, chunks: [])
            case 2:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 25,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":505,"y":606}"#))]
                )
            case 3:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 450,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":777,"y":777}"#))]
                )
            default:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 0,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":123,"y":456}"#))]
                )
            }
        }
        defer {
            BerserkMockURLProtocol.unregister(host: host429)
            EndpointTelemetryGovernor.shared.resetBerserkHedgeState(for: url429)
        }
        let client429 = ModelClient(protocolClasses: [BerserkMockURLProtocol.self])
        let prov429 = try makeBerserkProvider(baseURL: url429, berserkMode: true)
        let res429 = try await client429.planStreamingWithReply(
            provider: prov429,
            goal: "点击目标",
            frame: frame,
            kvSession: nil,
            ephemeral: false,
            history: [],
            apps: []
        ) { _ in }
        let act429: Action? = res429.commands.compactMap { if case .action(let a) = $0 { return a }; return nil }.first
        try check(act429?.x == 505 && act429?.y == 606, "sibling lane survived single-lane 429")
        try check(EndpointTelemetryGovernor.shared.berserkHedgeWidth(for: url429) == 1,
                  "single-lane 429 stepped down next turn hedge width to 1")
        let hitsAfterTurn1 = BerserkMockURLProtocol.hits(for: host429)
        _ = try await client429.planStreamingWithReply(
            provider: prov429,
            goal: "第二步",
            frame: frame,
            kvSession: nil,
            ephemeral: false,
            history: [],
            apps: []
        ) { _ in }
        try check(BerserkMockURLProtocol.hits(for: host429) == hitsAfterTurn1 + 1,
                  "stepped-down next turn fired strictly 1 lane")

        // (c) `finish_reason == "length"` truncated lane MUST NOT steal winner from healthy sibling.
        let hostTrunc = "berserk-race-trunc-\(UUID().uuidString.prefix(8).lowercased()).test"
        let urlTrunc = "https://\(hostTrunc)/v1"
        BerserkMockURLProtocol.register(host: hostTrunc) { hit, _ in
            switch hit {
            case 1:
                // Immediate truncated stream with finish_reason="length" (unclosed JSON arguments).
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 0,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolDeltaSSE(name: "operate", args: #"{"kind":"click","x":111"#, finishReason: "length"))]
                )
            case 2:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 35,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":710,"y":280}"#, finishReason: "tool_calls"))]
                )
            default:
                return BerserkMockURLProtocol.ScriptedStep(
                    delayMs: 450,
                    statusCode: 200,
                    chunks: [(0, BerserkMockURLProtocol.toolSSE(args: #"{"kind":"click","x":888,"y":888}"#, finishReason: "tool_calls"))]
                )
            }
        }
        defer {
            BerserkMockURLProtocol.unregister(host: hostTrunc)
            EndpointTelemetryGovernor.shared.resetBerserkHedgeState(for: urlTrunc)
        }
        let clientTrunc = ModelClient(protocolClasses: [BerserkMockURLProtocol.self])
        let provTrunc = try makeBerserkProvider(baseURL: urlTrunc, berserkMode: true)
        let resTrunc = try await clientTrunc.planStreamingWithReply(
            provider: provTrunc,
            goal: "点击目标",
            frame: frame,
            kvSession: nil,
            ephemeral: false,
            history: [],
            apps: []
        ) { _ in }
        let actTrunc: Action? = resTrunc.commands.compactMap { if case .action(let a) = $0 { return a }; return nil }.first
        try check(actTrunc?.kind == .click && actTrunc?.x == 710 && actTrunc?.y == 280,
                  "finish_reason=length truncated lane did NOT steal winner from healthy sibling (got \(String(describing: actTrunc)))")
    }

    // MARK: - 5. `.berserkSlim` Prompt, 28-Kind / 65+-Key Schema & modelContext(maxItems: 32) Audit

    private static func test5BerserkSlimPromptSchemaAndModelContextAudit() throws {
        let stdTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .standard)
        let slimTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .berserkSlim)
        let stdProps = ((stdTool["function"] as? [String: Any])?["parameters"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        let slimProps = ((slimTool["function"] as? [String: Any])?["parameters"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        let stdKinds = Set((stdProps["kind"] as? [String: Any])?["enum"] as? [String] ?? [])
        let slimKinds = Set((slimProps["kind"] as? [String: Any])?["enum"] as? [String] ?? [])

        try check(slimKinds == stdKinds && slimKinds.count >= 28,
                  ".berserkSlim preserves all \(stdKinds.count) (>=28) Kind enum values (got \(slimKinds.count))")
        try check(Set(slimProps.keys) == Set(stdProps.keys) && slimProps.count >= 65,
                  ".berserkSlim preserves all \(stdProps.count) (>=65) property keys (got \(slimProps.count))")

        try check(ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines).count <= 140,
                  "message0StaticDelta <= 140 chars")

        let stdPrompt = ModelClient.directive(withElements: true, speakWhileExecuting: false, includeClickTarget: true, coordinateSpace: .imagePixels, dialect: .lenientGuided)
        let slimPromptPx = ModelClient.berserkSlimDirective(coordinateSpace: .imagePixels, useToolCalls: true, dialect: .lenientGuided, withElements: true, speakWhileExecuting: false)
        try check(slimPromptPx.hasPrefix("你是 macOS 操作员 AirCue。"), ".berserkSlim starts with AirCue operator header")
        for requiredToken in [
            "[OBSERVATION_ONLY]",
            "真实图像像素",
            "禁归一化缩放",
            "规则7",
            "规则8",
            "read_page",
            "recall_memory",
            "draft_from_memory",
            "paste_text",
            "paste_table",
            "annotate",
            "clear_annotations",
            "reply_ui",
            "ambient_ignored",
            "close("
        ] {
            try check(slimPromptPx.contains(requiredToken), ".berserkSlim preserves required token '\(requiredToken)'")
        }

        let stdSchemaBytes = try JSONSerialization.data(withJSONObject: stdTool, options: [.sortedKeys]).count
        let slimSchemaBytes = try JSONSerialization.data(withJSONObject: slimTool, options: [.sortedKeys]).count
        let stdTotalChars = stdPrompt.count + stdSchemaBytes
        let slimTotalChars = slimPromptPx.count + slimSchemaBytes
        let reduction = 1.0 - (Double(slimTotalChars) / Double(max(1, stdTotalChars)))
        try check(reduction >= 0.45,
                  ".berserkSlim achieves >= 45% char reduction vs .standard (std=\(stdTotalChars), slim=\(slimTotalChars), reduction=\(String(format: "%.1f%%", reduction * 100)))")

        // Verify `Observation.modelContext(maxItems: 32)` prioritizes editable + interactive controls over static text.
        var items: [AXItem] = []
        for idx in 1...50 {
            items.append(AXItem(
                id: idx,
                role: "AXStaticText",
                label: "装饰文案\(idx)",
                frame: CGRect(x: 10, y: CGFloat(idx * 10), width: 100, height: 14),
                canPress: false
            ))
        }
        for idx in 51...60 {
            items.append(AXItem(
                id: idx,
                role: "AXTextField",
                label: "输入框\(idx)",
                frame: CGRect(x: 200, y: CGFloat((idx - 50) * 30), width: 180, height: 24),
                canPress: false
            ))
        }
        for idx in 61...80 {
            items.append(AXItem(
                id: idx,
                role: "AXButton",
                label: "按钮\(idx)",
                frame: CGRect(x: 420, y: CGFloat((idx - 60) * 24), width: 90, height: 22),
                canPress: true
            ))
        }
        let richObs = try makeObservation(items: items)
        let compactCtx = richObs.modelContext(maxItems: 32)
        for id in 51...60 {
            try check(compactCtx.contains("输入框\(id)"), "modelContext(maxItems: 32) retains editable AXTextField \(id)")
        }
        for id in 61...80 {
            try check(compactCtx.contains("按钮\(id)"), "modelContext(maxItems: 32) retains interactive AXButton \(id)")
        }
        try check(!compactCtx.contains("装饰文案50"), "modelContext(maxItems: 32) trims low-priority static text items")

        // Verify compactAppsLinesForBerserk caps 97-app planner JSON to <= 760 chars and prioritizes default/running apps.
        var plannerApps: [String] = []
        for i in 1...95 {
            plannerApps.append("{\"names\":[\"UtilityApp\(i)\"],\"hints\":[]}")
        }
        plannerApps.append("{\"names\":[\"Safari\"],\"hints\":[\"default-browser\",\"running\"]}")
        plannerApps.append("{\"names\":[\"Music\"],\"hints\":[\"running\"]}")
        let compactApps = ModelClient.compactAppsLinesForBerserk(plannerApps)
        let joinedApps = compactApps.joined(separator: "\n")
        try check(joinedApps.count <= 760 && compactApps.first?.contains("Safari") == true && joinedApps.contains("Music"),
                  "compactAppsLinesForBerserk caps 97 apps to <=760 chars (got \(joinedApps.count)) and prioritizes default/running")
    }

    // MARK: - 6. SpeculativePlanBuffer 4-Slot Rolling Snowball

    private static func test6SpeculativeBufferFourSlotRollingSnowball() async throws {
        // Default maxInFlightSlots == 1 preserved.
        try check(SpeculativePlanBuffer.maxInFlightSlots == 1, "static maxInFlightSlots == 1 preserved")
        let buf = SpeculativePlanBuffer()
        try check(buf.effectiveMaxInFlightSlots == 1, "default instance effectiveMaxInFlightSlots == 1")

        // Runtime expansion to 4 slots + FIFO eviction of ONLY oldest un-adopted slot (never adopted slot!).
        buf.setMaxInFlightSlots(4)
        try check(buf.effectiveMaxInFlightSlots == 4, "setMaxInFlightSlots(4) expands capacity to 4")

        let ep = "https://snowball.test/v1"
        let c1 = AtomicCounter(); let c2 = AtomicCounter(); let c3 = AtomicCounter(); let c4 = AtomicCounter(); let c5 = AtomicCounter()
        let p1 = UUID(); let p2 = UUID(); let p3 = UUID(); let p4 = UUID(); let p5 = UUID()

        _ = buf.beginInFlight(utteranceID: 700, endpointKey: ep, turnEpoch: 700, partialText: "打开音乐", planID: p1, revision: 1) { c1.increment() }
        _ = buf.beginInFlight(utteranceID: 700, endpointKey: ep, turnEpoch: 700, partialText: "打开音乐搜索", planID: p2, revision: 2) { c2.increment() }
        _ = buf.beginInFlight(utteranceID: 700, endpointKey: ep, turnEpoch: 700, partialText: "打开音乐搜索晴", planID: p3, revision: 3) { c3.increment() }
        _ = buf.beginInFlight(utteranceID: 700, endpointKey: ep, turnEpoch: 700, partialText: "打开音乐搜索晴天", planID: p4, revision: 4) { c4.increment() }
        try check(buf.inFlightCount == 4 && c1.value == 0 && c2.value == 0 && c3.value == 0 && c4.value == 0,
                  "4 concurrent snowball slots coexist without premature eviction")

        // 5th slot FIFO-evicts ONLY oldest un-adopted slot (p1).
        _ = buf.beginInFlight(utteranceID: 700, endpointKey: ep, turnEpoch: 700, partialText: "打开音乐搜索晴天并播放", planID: p5, revision: 5) { c5.increment() }
        try check(buf.inFlightCount == 4 && c1.value == 1 && c2.value == 0 && c3.value == 0 && c4.value == 0 && c5.value == 0,
                  "5th slot FIFO-evicts ONLY oldest un-adopted slot p1")

        // Stage rev 2 & rev 4 while rev 3 & rev 5 remain in flight.
        let staged2 = StagedSpeculativePlan(planID: p2, utteranceID: 700, revision: 2, partialText: "打开音乐搜索", actions: [Action(kind: .click, x: 100, y: 100)], endpointKey: ep)
        let staged4 = StagedSpeculativePlan(planID: p4, utteranceID: 700, revision: 4, partialText: "打开音乐搜索晴天", actions: [Action(kind: .click, x: 400, y: 400)], endpointKey: ep)
        try check(buf.stage(staged2, endpointKey: ep) && buf.stage(staged4, endpointKey: ep),
                  "staging rev 2 and rev 4 succeeds")
        // Evicted p1 is tombstoned and rejected on late stage.
        let lateP1 = StagedSpeculativePlan(planID: p1, utteranceID: 700, revision: 1, partialText: "打开音乐", actions: [Action(kind: .click, x: 50, y: 50)], endpointKey: ep)
        try check(!buf.stage(lateP1, endpointKey: ep), "tombstoned evicted p1 cannot late-stage")

        // adoptBestMatch picks freshest prefix-matching staged rev 4 & cancels/tombstones siblings outside lock.
        guard let best = buf.adoptBestMatch(forEpoch: 700, utteranceID: 700, finalUtterance: "打开音乐搜索晴天", endpointKey: ep) else {
            throw DiveError("expected adoptBestMatch to pick staged rev 4")
        }
        let bestPlan = await best.awaitPlan(timeoutMs: 200)
        try check(best.revision == 4 && bestPlan?.planID == p4 && c3.value == 1 && c5.value == 1,
                  "adoptBestMatch selected rev 4 and cancelled siblings p3/p5")

        // Adopted slot is NEVER evicted when 4 new un-adopted slots arrive.
        let adoptedKeepCancel = AtomicCounter()
        let keepID = UUID()
        _ = buf.beginInFlight(utteranceID: 701, endpointKey: ep, turnEpoch: 701, partialText: "打开备忘录", planID: keepID, revision: 1) {
            adoptedKeepCancel.increment()
        }
        let keepHandle = buf.adoptBestMatch(forEpoch: 701, utteranceID: 701, finalUtterance: "打开备忘录", endpointKey: ep)
        try check(keepHandle != nil, "adopted slot 701 handle acquired")
        var fillerCancels: [AtomicCounter] = []
        for idx in 1...5 {
            let ctr = AtomicCounter()
            fillerCancels.append(ctr)
            _ = buf.beginInFlight(utteranceID: 702, endpointKey: ep, turnEpoch: 702, partialText: "打开日历第\(idx)次", revision: UInt64(idx)) {
                ctr.increment()
            }
        }
        try check(adoptedKeepCancel.value == 0 && fillerCancels[0].value == 1,
                  "FIFO eviction NEVER cancels an adopted slot; evicts oldest un-adopted slot instead")

        // Self-correction ("不对，改成周杰伦") rejects all old slots and cancels + tombstones siblings.
        let scCancel = AtomicCounter()
        let scID = UUID()
        _ = buf.beginInFlight(utteranceID: 703, endpointKey: ep, turnEpoch: 703, partialText: "打开音乐搜索林俊杰", planID: scID, revision: 1) {
            scCancel.increment()
        }
        let selfCorrected = buf.adoptBestMatch(forEpoch: 703, utteranceID: 703, finalUtterance: "打开音乐搜索林俊杰，不对，改成周杰伦", endpointKey: ep)
        try check(selfCorrected == nil && scCancel.value == 1,
                  "adoptBestMatch rejects self-corrected utterance and cancels/tombstones stale slots")

        // discardAll invokes onDiscardAll outside lock (re-entering buf.activeSlotCount inside callback must NOT deadlock).
        let discardReentryCount = AtomicCounter()
        buf.setOnDiscardAll {
            _ = buf.activeSlotCount
            discardReentryCount.increment()
        }
        buf.discardAll()
        try check(discardReentryCount.value == 1 && buf.activeSlotCount == 0 && buf.inFlightCount == 0,
                  "discardAll invokes onDiscardAll outside lock and empties buffer cleanly")
        buf.setOnDiscardAll(nil)
    }

    // MARK: - 7. PostActionSettleGate.verify + [BERSERK-BENCH] (< 0.5ms)

    private static func test7PostActionSettleGateAndMicroBench() throws -> Double {
        let baseImg = try makeCheckerImage()
        let axItems = [
            AXItem(id: 1, role: "AXButton", label: "搜索", frame: CGRect(x: 100, y: 100, width: 80, height: 32), canPress: true),
            AXItem(id: 2, role: "AXTextField", label: "关键词", frame: CGRect(x: 200, y: 100, width: 220, height: 32), canPress: false)
        ]
        let early = try makeObservation(items: axItems, image: baseImg)
        let settled = try makeObservation(items: axItems, image: baseImg)
        let targetPt = CGPoint(x: 500, y: 500)

        // 1. Clean settled frame accepted.
        let cleanRes = PostActionSettleGate.verify(
            early: early,
            settled: settled,
            settledEvidence: .screen,
            targetPoint: targetPt,
            expectedWindowTopologySeq: 10,
            currentWindowTopologySeq: 10,
            earlyHasFreshAX: false,
            checkLiveSecureInput: false
        )
        try check(cleanRes.accepted && cleanRes.reason == "accepted", "clean settled frame accepted (got \(cleanRes))")

        // 2. privacy_or_secure (ax.secure, limitedSharing, vault bundle).
        let secureSettled = try makeObservation(items: axItems, secure: true, image: baseImg)
        let limitedSettled = try makeObservation(items: axItems, limitedSharing: true, image: baseImg)
        let vaultSettled = try makeObservation(bundle: "com.agilebits.onepassword7", name: "1Password", items: axItems, image: baseImg)
        for (label, obs) in [("ax.secure", secureSettled), ("limitedSharing", limitedSettled), ("vault", vaultSettled)] {
            let r = PostActionSettleGate.verify(
                early: early, settled: obs, settledEvidence: .screen, targetPoint: targetPt,
                expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
            )
            try check(!r.accepted && r.reason == "privacy_or_secure", "\(label) rejected with privacy_or_secure (got \(r.reason))")
        }

        // 3. surface_mismatch (pid, windowID, bundle, bounds > 2pt, topologySeq).
        let pidMis = try makeObservation(pid: 9999, items: axItems, image: baseImg)
        let winMis = try makeObservation(windowID: 999, items: axItems, image: baseImg)
        let bundleMis = try makeObservation(bundle: "com.apple.Notes", items: axItems, image: baseImg)
        let boundsMis = try makeObservation(bounds: CGRect(x: 10, y: 0, width: 1000, height: 1000), items: axItems, image: baseImg)
        for (label, obs, curSeq) in [
            ("pid", pidMis, UInt64(10)),
            ("windowID", winMis, UInt64(10)),
            ("bundle", bundleMis, UInt64(10)),
            ("bounds", boundsMis, UInt64(10)),
            ("topologySeq", settled, UInt64(11))
        ] {
            let r = PostActionSettleGate.verify(
                early: early, settled: obs, settledEvidence: .screen, targetPoint: targetPt,
                expectedWindowTopologySeq: 10, currentWindowTopologySeq: curSeq, checkLiveSecureInput: false
            )
            try check(!r.accepted && r.reason == "surface_mismatch", "\(label) rejected with surface_mismatch (got \(r.reason))")
        }

        // 4. loading_or_blank (loading evidence OR uniform blank frame).
        let loadingRes = PostActionSettleGate.verify(
            early: early, settled: settled, settledEvidence: .loading, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        let blankSettled = try makeObservation(items: axItems, image: try makeUniformImage(luma: 245))
        let blankRes = PostActionSettleGate.verify(
            early: early, settled: blankSettled, settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(!loadingRes.accepted && loadingRes.reason == "loading_or_blank" &&
                  !blankRes.accepted && blankRes.reason == "loading_or_blank",
                  "loading evidence and blank frame rejected with loading_or_blank")

        // 5. window_changed (whole-window delta > 0.006).
        let driftedImg = try makeCheckerImage { rgba, w, h in
            // Flip top quarter of the image so wholeDelta >> 0.006 while still having non-blank content.
            for y in 0..<(h / 4) {
                for x in 0..<w {
                    let i = (y * w + x) * 4
                    let inv: UInt8 = rgba[i] > 128 ? 30 : 230
                    rgba[i] = inv; rgba[i + 1] = inv; rgba[i + 2] = inv
                }
            }
        }
        let driftedSettled = try makeObservation(items: axItems, image: driftedImg)
        let winChangedRes = PostActionSettleGate.verify(
            early: early, settled: driftedSettled, settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(!winChangedRes.accepted && winChangedRes.reason == "window_changed",
                  "whole-window drift rejected with window_changed (got \(winChangedRes.reason))")

        // 6a. moving_tiles — Youku video flicker in mid-window tile (col=6, row=4; 20 pixels changed by 160 luma).
        let youkuImg = try makeCheckerImage { rgba, w, _ in
            for y in 82..<86 {
                for x in 98..<103 { // 5x4 = 20 pixels >= 13 inside tile (col=6, row=4), wholeDelta << 0.006
                    let i = (y * w + x) * 4
                    let inv: UInt8 = rgba[i] > 128 ? 20 : 240
                    rgba[i] = inv; rgba[i + 1] = inv; rgba[i + 2] = inv
                }
            }
        }
        let youkuRes = PostActionSettleGate.verify(
            early: early, settled: try makeObservation(items: axItems, image: youkuImg),
            settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(!youkuRes.accepted && youkuRes.reason == "moving_tiles",
                  "localized Youku video flicker rejected with moving_tiles (got \(youkuRes.reason))")

        // 6b. moving_tiles — Row-0 browser tab spinner (col=2, row=0; NOT top-right menu-bar clock!).
        let tabSpinnerImg = try makeCheckerImage { rgba, w, _ in
            for y in 2..<6 {
                for x in 34..<39 { // 5x4 = 20 pixels inside row-0 col-2 browser tab area
                    let i = (y * w + x) * 4
                    let inv: UInt8 = rgba[i] > 128 ? 20 : 240
                    rgba[i] = inv; rgba[i + 1] = inv; rgba[i + 2] = inv
                }
            }
        }
        let tabSpinnerRes = PostActionSettleGate.verify(
            early: early, settled: try makeObservation(items: axItems, image: tabSpinnerImg),
            settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(!tabSpinnerRes.accepted && tabSpinnerRes.reason == "moving_tiles",
                  "row-0 browser tab spinner rejected with moving_tiles (got \(tabSpinnerRes.reason))")

        // 6c. Top-right macOS menu-bar clock on desktop IS masked and still accepted.
        let clockFlipImg = try makeCheckerImage { rgba, w, _ in
            for y in 1..<5 {
                for x in 295..<300 { // col >= 16, y < menuBarSampleY (8px on 1000pt display)
                    let i = (y * w + x) * 4
                    let inv: UInt8 = rgba[i] > 128 ? 20 : 240
                    rgba[i] = inv; rgba[i + 1] = inv; rgba[i + 2] = inv
                }
            }
        }
        let clockRes = PostActionSettleGate.verify(
            early: early, settled: try makeObservation(items: axItems, image: clockFlipImg),
            settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(clockRes.accepted && clockRes.reason == "accepted",
                  "top-right macOS menu-bar clock tick masked and accepted (got \(clockRes.reason))")

        // 7. target_roi_changed — 6x6 patch straddling 4-tile corner at (160, 100) => 9 px/tile (<13) but 36/4224 (>0.0030) in ROI patch!
        let roiImg = try makeCheckerImage { rgba, w, _ in
            for y in 97..<103 {
                for x in 157..<163 {
                    let i = (y * w + x) * 4
                    let inv: UInt8 = rgba[i] > 128 ? 15 : 245
                    rgba[i] = inv; rgba[i + 1] = inv; rgba[i + 2] = inv
                }
            }
        }
        let roiRes = PostActionSettleGate.verify(
            early: early, settled: try makeObservation(items: axItems, image: roiImg),
            settledEvidence: .screen, targetPoint: targetPt,
            expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
        )
        try check(!roiRes.accepted && roiRes.reason == "target_roi_changed",
                  "target ROI mutation rejected with target_roi_changed (got \(roiRes.reason), patchDelta=\(String(describing: roiRes.patchDelta)))")

        // 8. hasEarlyPixelChange check.
        try check(!PostActionSettleGate.hasEarlyPixelChange(
            previous: early, early: settled, expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10
        ), "hasEarlyPixelChange false on identical frame + same topologySeq")
        try check(PostActionSettleGate.hasEarlyPixelChange(
            previous: early, early: settled, expectedWindowTopologySeq: 10, currentWindowTopologySeq: 11
        ), "hasEarlyPixelChange true on window topologySeq change")
        try check(PostActionSettleGate.hasEarlyPixelChange(
            previous: early, early: driftedSettled, expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10
        ), "hasEarlyPixelChange true when pixel change >= 0.012")
        try check(!PostActionSettleGate.hasEarlyPixelChange(
            previous: early, early: blankSettled, expectedWindowTopologySeq: 10, currentWindowTopologySeq: 11
        ), "hasEarlyPixelChange false when early frame is blank")

        // 9. Micro-benchmark (release `-O` target < 0.5ms; unoptimized `test-core.sh` `-Onone` ceiling < 25ms).
        for _ in 0..<5 {
            _ = PostActionSettleGate.verify(
                early: early, settled: settled, settledEvidence: .screen, targetPoint: targetPt,
                expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
            )
        }
        let iters = 100
        let tStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iters {
            let r = PostActionSettleGate.verify(
                early: early, settled: settled, settledEvidence: .screen, targetPoint: targetPt,
                expectedWindowTopologySeq: 10, currentWindowTopologySeq: 10, checkLiveSecureInput: false
            )
            if !r.accepted { throw DiveError("benchmark iteration unexpectedly rejected") }
        }
        let tEnd = DispatchTime.now().uptimeNanoseconds
        let avgMs = Double(tEnd - tStart) / 1_000_000.0 / Double(iters)
        try check(avgMs < 25.0, "PostActionSettleGate.verify avg \(String(format: "%.4f", avgMs))ms exceeds unoptimized test ceiling")
        return avgMs
    }
}
