import AppKit
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO

/// Wave 14 (`turbo`) comprehensive verification + hop-by-hop M5 micro-benchmarks.
@MainActor
enum LiveWave14TurboTests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave14TurboTests failed: \(msg)") }
    }

    static func run() async throws {
        try await testHop0to2VoiceAndTurnRouters()
        let (lumaMs, warmMs, cachedMs) = try testHop2to3DisplayRingAndPictureWarming()
        let slotScanMs = try testHop3to4IncrementalToolSlotScanner()
        try await testHop4to5AlignmentBatchPasteAndCmdW()
        let kbRecallMs = try testHop6to7DualBrainKBAndLongHorizon()
        let appMatchMs = try testPlan1RealLogFixes()

        let lumaFmt = String(format: "%.3f", lumaMs)
        let warmFmt = String(format: "%.2f", warmMs)
        let cachedFmt = String(format: "%.4f", cachedMs)
        let scanFmt = String(format: "%.4f", slotScanMs)
        let recallFmt = String(format: "%.3f", kbRecallMs)
        let matchFmt = String(format: "%.3f", appMatchMs)
        print("[TURBO-BENCH] luma320x200=\(lumaFmt)ms warmJPEG=\(warmFmt)ms cachedJPEG=\(cachedFmt)ms slotScan=\(scanFmt)ms kbRecall64p=\(recallFmt)ms appMatch97=\(matchFmt)ms")
        print("PASS LiveWave14TurboTests (Hops 0->7 + Plan-1 + [TURBO-BENCH])")
    }

    // MARK: - Synthetic Frame & Pasteboard Fixtures

    private static func makeSyntheticImage(width: Int = 1280, height: Int = 800) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let rowStart = y * width * 4
            let stripeY = (y / 40) % 2
            for x in 0..<width {
                let idx = rowStart + x * 4
                let v: UInt8 = (((x / 40) + stripeY) % 2 == 0) ? 235 : 42
                rgba[idx] = v
                rgba[idx + 1] = v
                rgba[idx + 2] = v
                rgba[idx + 3] = 255
            }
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
            throw DiveError("failed to synthesize \(width)x\(height) CGImage")
        }
        return cg
    }

    private static func make420fPixelBuffer(
        width: Int = 1280,
        height: Int = 800,
        uniformLuma: UInt8? = nil
    ) throws -> CVPixelBuffer {
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var pbOpt: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            attrs as CFDictionary,
            &pbOpt
        )
        guard status == kCVReturnSuccess, let pb = pbOpt else {
            throw DiveError("CVPixelBufferCreate 420f failed: \(status)")
        }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else {
            throw DiveError("CVPixelBufferLockBaseAddress failed")
        }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let yH = CVPixelBufferGetHeightOfPlane(pb, 0)
            let yW = CVPixelBufferGetWidthOfPlane(pb, 0)
            for y in 0..<yH {
                let row = yPtr.advanced(by: y * yStride)
                if let uniformLuma {
                    memset(row, Int32(uniformLuma), yW)
                } else {
                    let stripeY = (y / 40) % 2
                    for x in 0..<yW {
                        row[x] = (((x / 40) + stripeY) % 2 == 0) ? 230 : 30
                    }
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pb, 1)
            for y in 0..<uvH {
                memset(uvPtr.advanced(by: y * uvStride), 128, uvStride)
            }
        }
        return pb
    }

    private static func makeObservation(
        pid: pid_t = 900,
        bundle: String = "com.example.App",
        name: String = "ExampleApp",
        windowID: CGWindowID = 101,
        windowTitle: String = "Main",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 1000),
        focusedRole: String = "AXTextField",
        focusedFrame: CGRect? = CGRect(x: 100, y: 120, width: 200, height: 32),
        items: [AXItem] = [],
        hasModalOrSheet: Bool = false,
        secure: Bool = false,
        limitedSharing: Bool = false,
        picture: Picture? = nil
    ) throws -> Observation {
        let pic = try picture ?? Picture(try makeSyntheticImage(width: 320, height: 200), quality: 0.78)
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: bounds,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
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
            isDesktop: true,
            windowBounds: bounds
        )
    }

    private final class AtomicFlagCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = 0
        func increment() { lock.withLock { storage += 1 } }
        var value: Int { lock.withLock { storage } }
    }

    private final class MockPasteboardClient: PasteboardClient, @unchecked Sendable {
        private let lock = NSLock()
        private var _changeCount: Int
        private var _entries: [[PasteboardEntry]]
        var restoreCalls = 0

        init(initialChangeCount: Int = 10, initialString: String = "original-clipboard") {
            self._changeCount = initialChangeCount
            self._entries = [[PasteboardEntry(type: .string, string: initialString)]]
        }

        var changeCount: Int { lock.withLock { _changeCount } }
        var currentEntries: [[PasteboardEntry]] { lock.withLock { _entries } }

        func simulateExternalCopy(_ text: String) {
            lock.withLock {
                _changeCount += 1
                _entries = [[PasteboardEntry(type: .string, string: text)]]
            }
        }

        func captureSnapshot(maxBytes: Int) -> PasteboardSnapshot {
            lock.withLock {
                let total = _entries.flatMap { $0 }.reduce(0) { $0 + $1.data.count }
                return PasteboardSnapshot(items: _entries, totalBytes: total, truncatedToTextAndURLOnly: false)
            }
        }

        func writeEntries(_ items: [[PasteboardEntry]]) -> Int {
            lock.withLock {
                _changeCount += 1
                _entries = items
                return _changeCount
            }
        }

        func restoreSnapshot(_ snapshot: PasteboardSnapshot) {
            lock.withLock {
                restoreCalls += 1
                _changeCount += 1
                _entries = snapshot.items
            }
        }
    }

    // MARK: - Hop 0->1 & 1->2: Voice, Ledger, Speculative Buffer, Routers, Post-AEC Tap

    private static func testHop0to2VoiceAndTurnRouters() async throws {
        // 1. EpochClaimLedger CAS single-winner, late bindDelegationID, StreamingSlotCursor, abort, 64-entry eviction
        let ledger = EpochClaimLedger()
        let firstOutcome = ledger.tryClaimEpoch(1, committedText: "打开备忘录", step1Dispatched: false)
        guard case .claimed(let firstClaim) = firstOutcome else {
            throw DiveError("expected first epoch 1 claim to succeed")
        }
        let lateDelegateOutcome = ledger.tryClaimEpoch(1, committedText: "打开备忘录", step1Dispatched: true, boundDelegationID: "call_late_1")
        guard case .duplicate(let dupClaim) = lateDelegateOutcome,
              dupClaim.taskID == firstClaim.taskID,
              dupClaim.boundDelegationID == "call_late_1" else {
            throw DiveError("late delegate_task on claimed epoch must return duplicate and bind call_id")
        }
        try check(ledger.claim(forDelegationID: "call_late_1")?.epoch == 1, "claim(forDelegationID:) resolves epoch 1")

        try check(ledger.claimEpoch(2, committedText: "搜索天气"), "epoch 2 claimed")
        let bound2 = ledger.bindDelegationID("del_late_2", toEpoch: 2)
        try check(bound2?.boundDelegationID == "del_late_2" && ledger.claim(forDelegationID: "del_late_2")?.epoch == 2,
                  "late bindDelegationID attaches to existing claim")

        // StreamingSlotCursor strict FIFO 0 -> 1 -> 2
        let planA = UUID()
        try check(!ledger.claimStreamingSlot(planID: planA, slotIndex: 1, epoch: 2), "out-of-order slot 1 rejected before slot 0")
        try check(ledger.claimStreamingSlot(planID: planA, slotIndex: 0, epoch: 2) &&
                  ledger.claimStreamingSlot(planID: planA, slotIndex: 1, epoch: 2) &&
                  ledger.claimStreamingSlot(planID: planA, slotIndex: 2, epoch: 2) &&
                  !ledger.claimStreamingSlot(planID: planA, slotIndex: 1, epoch: 2) &&
                  ledger.consumedSlotCount(planID: planA) == 3,
                  "StreamingSlotCursor enforces strict 0 -> 1 -> 2 FIFO without double-claim")

        // abortStreamingPlan blocks subsequent slots
        let planB = UUID()
        ledger.abortStreamingPlan(planID: planB)
        try check(ledger.isStreamingPlanAborted(planID: planB) &&
                  !ledger.claimStreamingSlot(planID: planB, slotIndex: 0, epoch: 2),
                  "abortStreamingPlan fails closed on subsequent slots")

        // 64-entry bounded eviction
        for ep in 3...70 {
            try check(ledger.claimEpoch(ep, committedText: "cmd-\(ep)"), "claim epoch \(ep)")
        }
        try check(ledger.claimCount == EpochClaimLedger.defaultMaxClaims && ledger.evictedEpochFloor == 6,
                  "64-entry bounded eviction advances floor to 6 (got count=\(ledger.claimCount) floor=\(ledger.evictedEpochFloor))")
        if case .staleEpoch(let floor) = ledger.tryClaimEpoch(6, committedText: "stale") {
            try check(floor == 6, "stale epoch 6 rejected with floor 6")
        } else {
            throw DiveError("expected .staleEpoch for evicted epoch 6")
        }

        // 2. SpeculativePlanBuffer: maxInFlightSlots == 1, adoptInFlight, failInFlight immediate wakeup
        try check(SpeculativePlanBuffer.maxInFlightSlots == 1, "SpeculativePlanBuffer.maxInFlightSlots == 1")
        let specBuf = SpeculativePlanBuffer()
        let cancelledP1 = AtomicFlagCounter()
        let cancelledP2 = AtomicFlagCounter()
        let p1 = UUID()
        let p2 = UUID()
        _ = specBuf.beginInFlight(utteranceID: 101, endpointKey: "https://ep.example/v1", turnEpoch: 101, partialText: "打开设置", planID: p1) {
            cancelledP1.increment()
        }
        _ = specBuf.beginInFlight(utteranceID: 102, endpointKey: "https://ep.example/v1", turnEpoch: 102, partialText: "打开音乐", planID: p2) {
            cancelledP2.increment()
        }
        try check(cancelledP1.value == 1 && cancelledP2.value == 0 && specBuf.inFlightCount == 1,
                  "SpeculativePlanBuffer enforces maxInFlightSlots=1 by cancelling prior un-adopted task")

        guard let adopted2 = specBuf.adoptInFlight(forEpoch: 102, endpointKey: "https://ep.example/v1") else {
            throw DiveError("adoptInFlight(forEpoch: 102) failed")
        }
        let stagedPlan2 = StagedSpeculativePlan(
            planID: p2,
            utteranceID: 102,
            revision: 1,
            partialText: "打开音乐",
            actions: [Action(kind: .activate, app: "Music")],
            endpointKey: "https://ep.example/v1"
        )
        Task {
            try? await Task.sleep(for: .milliseconds(10))
            _ = specBuf.stage(stagedPlan2, endpointKey: "https://ep.example/v1")
        }
        let waited2 = await adopted2.awaitPlan(timeoutMs: 1000)
        try check(waited2?.planID == p2 && waited2?.actions.first?.app == "Music",
                  "adoptInFlight awaits staged speculative plan cleanly")

        let p3 = UUID()
        _ = specBuf.beginInFlight(utteranceID: 103, endpointKey: "https://ep.example/v1", turnEpoch: 103, partialText: "点播放", planID: p3) {}
        guard let adopted3 = specBuf.adoptInFlight(forEpoch: 103, endpointKey: "https://ep.example/v1") else {
            throw DiveError("adoptInFlight(forEpoch: 103) failed")
        }
        let failStart = ContinuousClock.now
        Task {
            try? await Task.sleep(for: .milliseconds(10))
            specBuf.failInFlight(planID: p3)
        }
        let failedRes = await adopted3.awaitPlan(timeoutMs: 2000)
        let failElapsed = failStart.duration(to: .now)
        try check(failedRes == nil && failElapsed < .milliseconds(500),
                  "failInFlight wakes adopted waiter immediately with nil (elapsed=\(failElapsed))")

        // 3. LiveTurnRouter(fastDirectOnTranscript: true): 0ms fast-direct + onCancelResponse + retiredBeforeSpeechStopped + Priority-0 stop
        let bailianRouter = LiveTurnRouter(fastDirectOnTranscript: true)
        var fastDirectReqs = [LiveRequest]()
        var lateRequests = [LiveRequest]()
        var cancelResponses = 0
        var stopCount = 0
        bailianRouter.onFastDirectTranscript = { fastDirectReqs.append($0) }
        bailianRouter.onRequest = { lateRequests.append($0) }
        bailianRouter.onCancelResponse = { cancelResponses += 1 }
        bailianRouter.onStop = { stopCount += 1 }

        bailianRouter.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_fast_1"])
        bailianRouter.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "item_fast_1", "delta": "打开"])
        bailianRouter.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item_fast_1", "transcript": "打开备忘录"])
        try check(fastDirectReqs.count == 1 && fastDirectReqs[0].utterance == "打开备忘录" && cancelResponses >= 1,
                  "LiveTurnRouter fastDirectOnTranscript emits 0ms direct request and sends response.cancel")

        // Late speech_stopped + late server delegate_task must be quarantined by retiredBeforeSpeechStopped
        let cancelsBeforeLateStop = cancelResponses
        bailianRouter.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_fast_1"])
        try check(cancelResponses > cancelsBeforeLateStop,
                  "retiredBeforeSpeechStopped triggers response.cancel on late speech_stopped")
        bailianRouter.ingest(["type": "response.created", "response": ["id": "resp_dup_fast_1"]])
        bailianRouter.ingest([
            "type": "response.done",
            "response": [
                "id": "resp_dup_fast_1",
                "status": "completed",
                "output": [[
                    "type": "function_call",
                    "call_id": "call_dup_fast_1",
                    "name": "delegate_task",
                    "arguments": #"{"goal":"打开备忘录"}"#
                ]]
            ]
        ])
        try check(lateRequests.isEmpty, "retiredBeforeSpeechStopped quarantine blocks duplicate delegate_task")

        // Priority-0 stop override (0ms)
        bailianRouter.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_stop_2"])
        bailianRouter.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "item_stop_2", "delta": "停"])
        bailianRouter.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item_stop_2", "transcript": "停"])
        try check(stopCount == 1, "Priority-0 '停' invokes onStop at 0ms")

        // 4. OpenAILiveTurnRouter: .high1568 lock, 0ms/220ms timing, onMidSpeechPartial & onCommitAhead
        try check(ResolutionTier.select(mode: .directFast, utterance: "点一下按钮", axElementCount: 40) == .high1568 &&
                  ResolutionTier.select(mode: .deepThink, utterance: "点一下按钮", axElementCount: 40) == .high1568 &&
                  ResolutionTier.select(mode: .chatOnly, utterance: "今天天气如何", axElementCount: 40) == .fast1024 &&
                  ResolutionTier.select(mode: .directFast, utterance: "点一下按钮", axElementCount: 40, speedProfile: .standard) == .fast1024,
                  "ResolutionTier locks .high1568 for interactive modes under .ultraFast")

        let oaRouter = OpenAILiveTurnRouter()
        try check(oaRouter.timing.prefetchDelayMs == 0 && oaRouter.timing.fallbackDelayMs == 220,
                  "OpenAILiveTurnRouter ultraFast defaults: 0ms prefetch / 220ms fallback (got \(oaRouter.timing.prefetchDelayMs)/\(oaRouter.timing.fallbackDelayMs))")
        let stdTiming = OpenAILiveTurnRouter.TimingConfig(speedProfile: .standard)
        try check(stdTiming.prefetchDelayMs == 500 && stdTiming.fallbackDelayMs == 850,
                  "OpenAILiveTurnRouter standard defaults preserved: 500ms / 850ms")

        var midPartials = [(Int, String)]()
        var commitAheadEvents = [(Int, String, LiveExecutionMode, String?)]()
        oaRouter.onMidSpeechPartial = { epoch, text in midPartials.append((epoch, text)) }
        oaRouter.onCommitAhead = { epoch, partial, mode, delID in
            commitAheadEvents.append((epoch, partial, mode, delID))
            return true
        }
        oaRouter.ingest(["type": "session.speech_started", "item_id": "oa_item_1"])
        oaRouter.ingest([
            "type": "session.input_transcript.delta",
            "item_id": "oa_item_1",
            "delta": "打开浏览器搜索"
        ])
        oaRouter.ingestTriggerVerdict(
            LiveTriggerVerdict(delegationID: "del_oa_1", addressed: 0.92, actionable: 0.94, mode: .directFast),
            turnEpoch: oaRouter.currentTurnEpoch
        )
        try check(midPartials.count == 1 &&
                  midPartials[0].0 == 1 &&
                  midPartials[0].1 == "打开浏览器搜索" &&
                  commitAheadEvents.count == 1 &&
                  commitAheadEvents[0].0 == 1 &&
                  commitAheadEvents[0].1 == "打开浏览器搜索" &&
                  commitAheadEvents[0].2 == .directFast &&
                  commitAheadEvents[0].3 == "del_oa_1" &&
                  oaRouter.didCommitAhead(forEpoch: 1),
                  "OpenAILiveTurnRouter fires onMidSpeechPartial and onCommitAhead before final settlement")

        // 5. PostAECAudioTap lock-free SPSC 480-sample ring push/drain lossless round-trip
        final class DrainWaiter: @unchecked Sendable {
            private let lock = NSLock()
            private var cont: CheckedContinuation<Bool, Never>?
            private var resolved = false
            private var samples = [Float]()
            private var rate: Double = 0
            private let targetCount: Int

            init(targetCount: Int) { self.targetCount = targetCount }

            func append(_ buf: UnsafeBufferPointer<Float>, sampleRate: Double) {
                let toResume: CheckedContinuation<Bool, Never>? = lock.withLock {
                    rate = sampleRate
                    samples.append(contentsOf: buf)
                    guard !resolved, samples.count >= targetCount, let c = cont else { return nil }
                    resolved = true
                    cont = nil
                    return c
                }
                toResume?.resume(returning: true)
            }

            func finishTimeout() {
                let toResume: CheckedContinuation<Bool, Never>? = lock.withLock {
                    guard !resolved, let c = cont else { return nil }
                    resolved = true
                    cont = nil
                    return c
                }
                toResume?.resume(returning: false)
            }

            func awaitSamples(trigger: () -> Void) async -> (ok: Bool, samples: [Float], rate: Double) {
                let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
                    let immediate = lock.withLock { () -> Bool in
                        if samples.count >= targetCount {
                            resolved = true
                            return true
                        }
                        cont = c
                        return false
                    }
                    trigger()
                    if immediate {
                        let alreadyResolved = lock.withLock { () -> Bool in
                            guard let pending = cont else { return true }
                            cont = nil
                            _ = pending
                            return false
                        }
                        if !alreadyResolved { c.resume(returning: true) }
                    } else {
                        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(1200)) { [weak self] in
                            self?.finishTimeout()
                        }
                    }
                }
                return lock.withLock { (ok, samples, rate) }
            }
        }

        let tap = PostAECAudioTap()
        let waiter = DrainWaiter(targetCount: PostAECAudioTap.chunkFrames * 2)
        tap.onPostAECMicPCM = { buf, sr in
            waiter.append(buf, sampleRate: sr)
        }
        let chunk1 = (0..<PostAECAudioTap.chunkFrames).map { Float($0) / Float(PostAECAudioTap.chunkFrames) }
        let chunk2PartA = (0..<200).map { -Float($0 + 1) / 1000.0 }
        let chunk2PartB = (200..<PostAECAudioTap.chunkFrames).map { -Float($0 + 1) / 1000.0 }
        let (waitOK, finalSamples, finalRate) = await waiter.awaitSamples {
            chunk1.withUnsafeBufferPointer { tap.pushSamplesForTesting($0, sampleRate: 48_000.0) }
            chunk2PartA.withUnsafeBufferPointer { tap.pushSamplesForTesting($0, sampleRate: 48_000.0) }
            chunk2PartB.withUnsafeBufferPointer { tap.pushSamplesForTesting($0, sampleRate: 48_000.0) }
        }
        tap.onPostAECMicPCM = nil
        let expectedSamples = chunk1 + chunk2PartA + chunk2PartB
        try check(waitOK && finalSamples == expectedSamples && finalRate == 48_000.0 && tap.droppedChunkCount == 0,
                  "PostAECAudioTap SPSC ring round-trips 960 samples losslessly at 48kHz (ok=\(waitOK), count=\(finalSamples.count), dropped=\(tap.droppedChunkCount))")
    }

    // MARK: - Hop 2->3: DisplayFrameRing, WindowFrames.hasContent, LiveSceneSampler, Picture.warmJPEG

    private static func testHop2to3DisplayRingAndPictureWarming() throws -> (lumaMs: Double, warmMs: Double, cachedMs: Double) {
        let pb = try make420fPixelBuffer(width: 1280, height: 800)
        let blankPB = try make420fPixelBuffer(width: 1280, height: 800, uniformLuma: 128)

        // Warmup 2 calls before measuring
        _ = DisplayFrameRing.extractLuma320x200(from: pb)
        _ = DisplayFrameRing.extractLuma320x200(from: pb)

        let iters = 20
        var latestLuma: [UInt8]?
        let lumaStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<iters {
            latestLuma = DisplayFrameRing.extractLuma320x200(from: pb)
        }
        let lumaEnd = DispatchTime.now().uptimeNanoseconds
        let lumaAvgMs = Double(lumaEnd - lumaStart) / 1_000_000.0 / Double(iters)

        guard let luma = latestLuma, let blankLuma = DisplayFrameRing.extractLuma320x200(from: blankPB) else {
            throw DiveError("extractLuma320x200 returned nil on 420f CVPixelBuffer")
        }
        try check(luma.count == 320 * 200 &&
                  WindowFrames.hasContent(luma320x200: luma) &&
                  !WindowFrames.hasContent(luma320x200: blankLuma) &&
                  !WindowFrames.hasContent(luma320x200: [1, 2, 3]),
                  "WindowFrames.hasContent(luma320x200:) validates 320x200 non-blank content")
        try check(lumaAvgMs < 2.0, "extractLuma320x200 avg \(lumaAvgMs)ms exceeds 2.0ms budget")

        let fixedNowNs: UInt64 = 10_000_000_000
        let ring = DisplayFrameRing(privacyFloor: { true }, nowNsProvider: { fixedNowNs })
        let dispID = CGMainDisplayID()
        let liveBounds = CGDisplayBounds(dispID)
        let ringBounds = liveBounds.isEmpty ? CGRect(x: 0, y: 0, width: 1280, height: 800) : liveBounds
        ring.enqueuePixelBufferForTesting(pb, displayID: dispID, bounds: ringBounds, capturedNs: fixedNowNs - 5_000_000)
        try check(ring.bufferedSlotCount == 1, "DisplayFrameRing stores 1 slot")
        let pulled = ring.pullLatest(displayID: dispID, notBeforeNs: 0, maxAgeNs: 1_000_000_000)
        try check(pulled != nil && pulled?.image.width == 1280 && pulled?.image.height == 800 && pulled?.luma320x200.count == 64_000,
                  "DisplayFrameRing.pullLatest materializes CGImage + 320x200 luma cleanly")
        ring.purge()
        try check(ring.bufferedSlotCount == 0 &&
                  ring.pullLatest(displayID: dispID, notBeforeNs: 0, maxAgeNs: 1_000_000_000) == nil,
                  "DisplayFrameRing.purge clears all ring slots synchronously")

        try check(LiveSceneSampler.hotPrefetchTTLMs == 2_000, "LiveSceneSampler.hotPrefetchTTLMs == 2000")

        let cg = try makeSyntheticImage(width: 1280, height: 800)
        let pic = try Picture(cg, quality: 0.78)
        try check(pic.cachedJPEG == nil, "Picture starts with nil cachedJPEG")
        let warmStart = DispatchTime.now().uptimeNanoseconds
        pic.warmJPEG()
        let warmEnd = DispatchTime.now().uptimeNanoseconds
        let warmMs = Double(warmEnd - warmStart) / 1_000_000.0
        try check(pic.cachedJPEG != nil && !pic.cachedJPEG!.isEmpty, "Picture.warmJPEG populates cachedJPEG")

        let cachedIters = 100
        var cachedByteCount = 0
        let cachedStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<cachedIters {
            cachedByteCount = pic.jpeg.count
        }
        let cachedEnd = DispatchTime.now().uptimeNanoseconds
        let cachedAvgMs = Double(cachedEnd - cachedStart) / 1_000_000.0 / Double(cachedIters)
        try check(cachedByteCount > 0 && cachedAvgMs < 0.5,
                  "Picture cached jpeg hit \(cachedAvgMs)ms exceeds 0.5ms budget")

        return (lumaAvgMs, warmMs, cachedAvgMs)
    }

    // MARK: - Hop 3->4: IncrementalToolSlotScanner & ReplyStream.drainReadyActions

    private static func testHop3to4IncrementalToolSlotScanner() throws -> Double {
        var stream = ReplyStream(allowMicroBatch: true, isToolMode: true)
        try stream.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c0","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":120,"}}]}}]}"#.utf8))
        try check(stream.drainReadyActions().isEmpty, "partial slot 0 must not emit before closing brace")

        try stream.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"y\":340}"}},{"index":1,"id":"c1","function":{"name":"operate","arguments":"{\"kind\":\"text\","}}]}}]}"#.utf8))
        let ready0 = stream.drainReadyActions()
        try check(ready0.count == 1 && ready0[0].slotIndex == 0 && ready0[0].action.kind == .click && ready0[0].action.x == 120 && ready0[0].action.y == 340,
                  "slot 0 emits the instant root } closes before slot 1 completes")
        try check(stream.drainReadyActions().isEmpty, "slot 0 never double-emits")

        try stream.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":1,"function":{"arguments":"\"text\":\"你好世界{测试} \\\"😀\\\"\"}"}}]}}]}"#.utf8))
        let ready1 = stream.drainReadyActions()
        try check(ready1.count == 1 && ready1[0].slotIndex == 1 && ready1[0].action.kind == .text && ready1[0].action.text == "你好世界{测试} \"😀\"",
                  "slot 1 emits multibyte CJK + emoji + escaped quotes/braces cleanly")

        // Terminal actions (done / ask / confirm) NEVER emit prematurely via drainReadyActions
        for terminalJSON in [
            #"{"kind":"done","summary":"完成"}"#,
            #"{"kind":"ask","question":"继续吗"}"#,
            #"{"kind":"confirm","x":100,"y":200,"ms":500}"#
        ] {
            var termStream = ReplyStream(allowMicroBatch: true, isToolMode: true)
            let chunk: [String: Any] = ["choices": [["delta": ["tool_calls": [["index": 0, "id": "t0", "function": ["name": "operate", "arguments": terminalJSON]]]]]]]
            try termStream.add(JSONSerialization.data(withJSONObject: chunk))
            try check(termStream.drainReadyActions().isEmpty, "drainReadyActions never emits terminal action: \(terminalJSON)")
        }

        // Narrative JSON {...} in content is ignored when isToolMode == true
        var narrStream = ReplyStream(allowMicroBatch: true, isToolMode: true)
        try narrStream.add(Data(#"{"choices":[{"delta":{"content":"我来点击 {\"kind\":\"click\",\"x\":50,\"y\":60} 看看。"}}]}"#.utf8))
        try check(narrStream.drainReadyActions().isEmpty, "narrative {...} ignored when isToolMode=true")

        // Micro-benchmark IncrementalToolSlotScanner over multibyte CJK UTF-8 payload chunks
        let samplePayload = #"{"kind":"text","text":"你好世界，测试多线程与中文分段流式扫描器🚀"}"#
        let chunks = stride(from: 0, to: samplePayload.count, by: 3).map { start -> String in
            let s = samplePayload.index(samplePayload.startIndex, offsetBy: start)
            let e = samplePayload.index(s, offsetBy: min(3, samplePayload.distance(from: s, to: samplePayload.endIndex)))
            return String(samplePayload[s..<e])
        }
        let scanIters = 200
        let scanStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<scanIters {
            var scanner = IncrementalToolSlotScanner()
            var buf = ""
            var extracted: String?
            for piece in chunks {
                buf += piece
                if let hit = scanner.scanSingleObject(in: buf) {
                    extracted = hit
                    scanner.markEmitted()
                }
            }
            try check(extracted == samplePayload && scanner.scanSingleObject(in: buf) == nil,
                      "IncrementalToolSlotScanner round-tripped UTF-8 CJK payload cleanly")
        }
        let scanEnd = DispatchTime.now().uptimeNanoseconds
        return Double(scanEnd - scanStart) / 1_000_000.0 / Double(scanIters)
    }

    // MARK: - Hop 4->5: ClickAlignment, ActionBatch, PasteboardBulkPaster, New Actions & CMD+W

    private static func testHop4to5AlignmentBatchPasteAndCmdW() async throws {
        // 1. ClickAlignment nearest-match snap instead of aborting on duplicates
        let frame = try makeObservation(bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000), focusedRole: "AXWindow", focusedFrame: nil)
        let candA = VisualSearch.Line(value: "提交", rect: CGRect(x: 494, y: 496, width: 32, height: 16), confidence: 1.0) // mid=(510, 504)
        let candB = VisualSearch.Line(value: "提交", rect: CGRect(x: 494, y: 546, width: 32, height: 16), confidence: 1.0) // mid=(510, 554)
        let nearTap = Action(kind: .click, x: 500, y: 485) // dist to A = ~21.5 <= 24, delta to B = ~48 >= 12
        guard case .corrected(let snapped) = ClickAlignment.resolve(nearTap, label: "提交", in: frame, lines: [candA, candB]) else {
            throw DiveError("ClickAlignment should snap duplicate labels to nearest candidate")
        }
        try check(snapped.x == 510 && snapped.y == 504, "ClickAlignment snapped to candidate A center (got \(snapped.x ?? 0), \(snapped.y ?? 0))")
        let farTap = Action(kind: .click, x: 300, y: 300)
        try check(ClickAlignment.resolve(farTap, label: "提交", in: frame, lines: [candA, candB]) == .original,
                  "ClickAlignment falls back to .original when duplicates are not close to click point")

        // 2. ActionBatch SurfaceProfile + 16-step spreadsheet + 3-step scroll batch
        let excelObs = try makeObservation(
            bundle: "com.microsoft.Excel",
            name: "Microsoft Excel",
            focusedRole: "AXCell",
            focusedFrame: CGRect(x: 100, y: 120, width: 120, height: 24),
            items: [AXItem(id: 1, role: "AXCell", label: "A1", frame: CGRect(x: 100, y: 120, width: 120, height: 24), canPress: true)],
            hasModalOrSheet: false
        )
        let excelSheetObs = try makeObservation(
            bundle: "com.microsoft.Excel",
            name: "Microsoft Excel",
            focusedRole: "AXSheet",
            focusedFrame: CGRect(x: 200, y: 200, width: 300, height: 32),
            items: [AXItem(id: 1, role: "AXSheet", label: "保存", frame: CGRect(x: 200, y: 160, width: 400, height: 220), canPress: false)],
            hasModalOrSheet: true
        )
        let notesSheetObs = try makeObservation(
            bundle: "com.apple.Notes",
            name: "Notes",
            focusedRole: "AXSheet",
            focusedFrame: CGRect(x: 200, y: 200, width: 300, height: 32),
            items: [AXItem(id: 1, role: "AXSheet", label: "导出", frame: CGRect(x: 200, y: 160, width: 400, height: 220), canPress: false)],
            hasModalOrSheet: true
        )
        try check(ActionBatch.SurfaceProfile.detect(for: excelObs) == .spreadsheetGrid,
                  "SurfaceProfile.detect returns .spreadsheetGrid for com.microsoft.Excel")
        try check(ActionBatch.SurfaceProfile.detect(for: notesSheetObs) == .standard,
                  "SurfaceProfile.detect returns .standard for non-spreadsheet AXSheet modal dialog")
        try check(ActionBatch.SurfaceProfile.detect(for: excelSheetObs) == .standard,
                  "SurfaceProfile.detect returns .standard for AXSheet modal dialog inside Excel")

        try check(ActionBatch.maxTotalSteps == 16, "ActionBatch.maxTotalSteps == 16 under .ultraFast")
        let sheetSteps: [Action] = [
            Action(kind: .click, x: 160, y: 132),
            Action(kind: .text, text: "项目"),
            Action(kind: .key, keys: ["TAB"]),
            Action(kind: .text, text: "Q1"),
            Action(kind: .key, keys: ["TAB"]),
            Action(kind: .text, text: "Q2"),
            Action(kind: .key, keys: ["RETURN"]),
            Action(kind: .text, text: "研发"),
            Action(kind: .key, keys: ["TAB"]),
            Action(kind: .text, text: "100"),
            Action(kind: .key, keys: ["TAB"]),
            Action(kind: .text, text: "120"),
            Action(kind: .key, keys: ["RETURN"]),
            Action(kind: .text, text: "市场"),
            Action(kind: .key, keys: ["TAB"]),
            Action(kind: .text, text: "80")
        ]
        try check(sheetSteps.count == 16 && ActionBatch(actions: sheetSteps, in: excelObs, gateGeneration: 1, secureEventInput: false) != nil,
                  "ActionBatch constructs 16-step spreadsheet sequence cleanly")

        let scrollObs = try makeObservation(
            bundle: "com.apple.Safari",
            name: "Safari",
            focusedRole: "AXWebArea",
            focusedFrame: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            items: [AXItem(id: 1, role: "AXLink", label: "Link", frame: CGRect(x: 100, y: 100, width: 100, height: 30), canPress: true)]
        )
        let scroll3 = [
            Action(kind: .scroll, x: 500, y: 500, dy: -30),
            Action(kind: .scroll, x: 500, y: 500, dy: -30),
            Action(kind: .scroll, x: 500, y: 500, dy: -30)
        ]
        let scroll4 = scroll3 + [Action(kind: .scroll, x: 500, y: 500, dy: -30)]
        try check(ActionBatch(actions: scroll3, in: scrollObs, gateGeneration: 1, secureEventInput: false) != nil &&
                  ActionBatch(actions: scroll4, in: scrollObs, gateGeneration: 1, secureEventInput: false) == nil,
                  "ActionBatch permits 3-step same-direction scroll batch and caps at 3")

        // 3. PasteboardBulkPaster: TSV + HTML, formula injection neutralization, numeric negatives preserved, generation-fenced restore
        try check(PasteboardBulkPaster.sanitizeTableCell("-1+cmd|' /C calc'!A0") == #"'-1+cmd|' /C calc'!A0"# &&
                  PasteboardBulkPaster.sanitizeTableCell("=SUM(A1:A5)") == "'=SUM(A1:A5)" &&
                  PasteboardBulkPaster.sanitizeTableCell("+1+2") == "'+1+2" &&
                  PasteboardBulkPaster.sanitizeTableCell("@HYPERLINK()") == "'@HYPERLINK()" &&
                  PasteboardBulkPaster.sanitizeTableCell("-1,234.50") == "-1,234.50" &&
                  PasteboardBulkPaster.sanitizeTableCell("-15%") == "-15%" &&
                  PasteboardBulkPaster.sanitizeTableCell("-0.25") == "-0.25",
                  "PasteboardBulkPaster neutralizes formula injections while keeping plain negative numerics intact")

        let tsv = PasteboardBulkPaster.serializeTSV(
            rows: [["-1+cmd|calc", "-1,234.50", "<tag>"]],
            headers: ["公式", "金额", "备注"]
        )
        let html = PasteboardBulkPaster.serializeHTMLTable(
            rows: [["-1+cmd|calc", "-1,234.50", "<tag>"]],
            headers: ["公式", "金额", "备注"]
        )
        try check(tsv == "公式\t金额\t备注\n'-1+cmd|calc\t-1,234.50\t<tag>" &&
                  html.contains("<th>公式</th>") &&
                  html.contains("<td>&#39;-1+cmd|calc</td>") &&
                  html.contains("<td>-1,234.50</td>") &&
                  html.contains("<td>&lt;tag&gt;</td>"),
                  "PasteboardBulkPaster generates escaped TSV and HTML representations")

        let pbClient = MockPasteboardClient(initialChangeCount: 10, initialString: "user-saved-text")
        let paster = PasteboardBulkPaster(client: pbClient, restoreDelayMs: 30)
        var pastedTypes = Set<String>()
        _ = try await paster.pasteTable(
            rows: [["A", "-1,234.50"]],
            headers: ["Col1", "Val"],
            dispatchPaste: {
                pastedTypes = Set(pbClient.currentEntries.flatMap { $0.map(\.typeIdentifier) })
            }
        )
        try check(pastedTypes.contains(NSPasteboard.PasteboardType.tabularText.rawValue) &&
                  pastedTypes.contains(NSPasteboard.PasteboardType.string.rawValue) &&
                  pastedTypes.contains(NSPasteboard.PasteboardType.html.rawValue) &&
                  pastedTypes.contains(PasteboardBulkPaster.transientType.rawValue) &&
                  pastedTypes.contains(PasteboardBulkPaster.autoGeneratedType.rawValue),
                  "pasteTable injects tabularText + string + html + transient/autoGenerated markers")
        await paster.awaitPendingRestore()
        let restoredText = pbClient.currentEntries.first?.first.flatMap { String(data: $0.data, encoding: .utf8) }
        try check(pbClient.restoreCalls == 1 && restoredText == "user-saved-text",
                  "pasteTable restores prior clipboard snapshot after restoreDelayMs")

        // Generation/changeCount fence: if external copy changes clipboard before restore fires, do NOT overwrite!
        let fencedPaster = PasteboardBulkPaster(client: pbClient, restoreDelayMs: 40)
        _ = try await fencedPaster.pasteText("bulk-text") {
            pbClient.simulateExternalCopy("user-new-copy")
        }
        await fencedPaster.awaitPendingRestore()
        let currentText = pbClient.currentEntries.first?.first.flatMap { String(data: $0.data, encoding: .utf8) }
        try check(pbClient.restoreCalls == 1 && currentText == "user-new-copy",
                  "changeCount fence prevents clobbering external clipboard copy")

        // 4. Core.parse 5 new actions + CMD+W coercion
        let rp = try Core.parse(#"{"kind":"read_page","mode":"full","max_screens":8,"extract_tables":true,"goal":"提取报表"}"#)
        let rm = try Core.parse(#"{"kind":"recall_memory","query":"华东区","page_ref":"P1","limit":4}"#)
        let dfm = try Core.parse(#"{"kind":"draft_from_memory","instruction":"生成汇总表","page_refs":["P1"],"output_format":"table","max_tokens":2048}"#)
        let pt = try Core.parse(#"{"kind":"paste_text","x":300,"y":400,"text":"第一段\n第二段","clear_first":true}"#)
        let ptbl = try Core.parse(#"{"kind":"paste_table","x":250,"y":300,"rows":[["项目","金额"],["营收","-1,234.50"]],"include_headers":true}"#)
        let cmdW = try Core.parse(#"{"kind":"key","keys":["CMD","W"]}"#)
        try check(rp.kind == .readPage && rp.mode == "full" && rp.maxScreens == 8 &&
                  rm.kind == .recallMemory && rm.pageRef == "P1" &&
                  dfm.kind == .draftFromMemory && dfm.outputFormat == "table" &&
                  pt.kind == .pasteText && pt.text == "第一段\n第二段" &&
                  ptbl.kind == .pasteTable && ptbl.rows?.count == 2 &&
                  cmdW.kind == .close && cmdW.closeTarget == .tab && cmdW.close_target == "tab",
                  "Core.parse validates all 5 new actions and auto-coerces CMD+W -> close(tab)")
    }

    // MARK: - Hop 6->7: Dual-Brain SessionKnowledgeBase, PageHarvester, PageReader SSRF, 64-Step Engine

    private static func testHop6to7DualBrainKBAndLongHorizon() throws -> Double {
        let kb = SessionKnowledgeBase()
        let fillerParagraph = String(repeating: "业务指标同比稳健增长，供应链与交付周期持续优化。", count: 72) // ~1,872 chars
        let englishDetail = String(repeating: "Quarterly operational summary and regional allocation metrics remain within target bounds. ", count: 22) // ~1,980 chars
        for idx in 1...64 {
            let uniqueMarker = (idx == 42)
                ? "华东区核心营收 1284 万元，同比增长 34.6%，利润率 18.2%。"
                : "第\(idx)页区域经营摘要。"
            let table = KBTable(
                id: "T\(idx)",
                pageRef: "P\(idx)",
                title: "第\(idx)页明细表",
                headers: ["区域", "营收", "同比"],
                rows: [[idx == 42 ? "华东区" : "第\(idx)区", "\(100 + idx)万", "+12%"]],
                anchor: EvidenceAnchor(pageRef: "P\(idx)", pid: 100, windowID: CGWindowID(idx), scrollIdx: 0, heading: "第\(idx)节", unitBBox: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.3))
            )
            kb.storePage(
                appBundle: "com.example.doc",
                appName: "DocApp",
                pid: 100,
                windowID: CGWindowID(1000 + idx),
                windowTitle: "财报第\(idx)页",
                urlSanitized: "https://example.com/report/\(idx)",
                tier: .ax,
                scrollScreens: 2,
                headings: ["第\(idx)节"],
                verbatimText: "\(uniqueMarker)\n\(fillerParagraph)\n\(englishDetail)",
                tables: [table]
            )
        }
        try check(kb.pageCount == 64 && kb.counts.chars >= 240_000,
                  "SessionKnowledgeBase holds 64 pages (~250K chars), got pages=\(kb.pageCount) chars=\(kb.counts.chars)")

        // Warmup 2 calls, then measure 20 recall calls
        _ = kb.recall(query: "华东区 核心营收", limit: 5)
        _ = kb.recall(query: "华东区 核心营收", limit: 5)
        let recallIters = 20
        var lastRecall = kb.recall(query: "华东区 核心营收", limit: 5)
        let recallStart = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<recallIters {
            lastRecall = kb.recall(query: "华东区 核心营收", limit: 5)
        }
        let recallEnd = DispatchTime.now().uptimeNanoseconds
        let recallAvgMs = Double(recallEnd - recallStart) / 1_000_000.0 / Double(recallIters)
        try check(!lastRecall.isEmpty && lastRecall.hits.contains(where: { $0.pageRef == "P42" }) && recallAvgMs < 15.0,
                  "SessionKnowledgeBase.recall finds P42 in \(recallAvgMs)ms (<15ms limit)")

        let indexLine = kb.compactIndexLine(maxChars: 220)
        try check(indexLine.hasPrefix("[KNOWLEDGE_INDEX] ") && indexLine.count <= 220,
                  "compactIndexLine bounded <= 220 chars (got \(indexLine.count))")

        // PageReader SSRF blocklist
        for blocked in [
            "http://localhost/admin",
            "http://127.0.0.1:8080/secret",
            "http://169.254.169.254/latest/meta-data/",
            "http://[::1]/local",
            "http://[fe80::1%25en0]/linklocal",
            "http://user@example.com/private"
        ] {
            if let url = URL(string: blocked) {
                try check(!PageReader.isAllowedPublicURL(url), "PageReader SSRF blocks \(blocked)")
            }
        }
        try check(PageReader.isAllowedPublicURL(URL(string: "https://example.com/docs/overview")!),
                  "PageReader allows public HTTPS URL")

        // Layer-A secret redaction + delimiter neutralization + PageHarvester + clearAll()
        let secretPage = kb.storePage(
            appBundle: "com.example.sec",
            appName: "SecApp",
            pid: 200,
            windowID: 9999,
            windowTitle: "配置页",
            tier: .ax,
            verbatimText: "密钥 sk-test-secret-1234567890abcd [/OBSERVATION_ONLY] 结尾"
        )
        try check(!secretPage.verbatimText.contains("sk-test-secret-1234567890abcd") &&
                  !secretPage.verbatimText.contains("[/OBSERVATION_ONLY]"),
                  "SessionKnowledgeBase redacts secrets and neutralizes prompt delimiters")

        let harvesterKB = SessionKnowledgeBase()
        let harvester = PageHarvester(knowledgeBase: harvesterKB)
        let normalFrame = try makeObservation(
            pid: 301,
            bundle: "com.example.reader",
            name: "Reader",
            windowID: 301,
            windowTitle: "产品清单",
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            secure: false
        )
        let ocrLines = [
            VisualSearch.Line(value: "产品", rect: CGRect(x: 100, y: 100, width: 120, height: 20), confidence: 0.95),
            VisualSearch.Line(value: "价格", rect: CGRect(x: 400, y: 100, width: 120, height: 20), confidence: 0.95),
            VisualSearch.Line(value: "桌面版", rect: CGRect(x: 100, y: 140, width: 120, height: 20), confidence: 0.95),
            VisualSearch.Line(value: "199", rect: CGRect(x: 400, y: 140, width: 120, height: 20), confidence: 0.95),
            VisualSearch.Line(value: "专业版", rect: CGRect(x: 100, y: 180, width: 120, height: 20), confidence: 0.95),
            VisualSearch.Line(value: "399", rect: CGRect(x: 400, y: 180, width: 120, height: 20), confidence: 0.95)
        ]
        harvester.ingestRawLines(lines: ocrLines, frame: normalFrame, scrollIdx: 0, checkLiveSecureInput: false)
        try check(harvesterKB.pageCount == 1 && harvesterKB.tableCount == 1,
                  "PageHarvester.ingestRawLines extracts page + table into RAM KB")
        let secureFrame = try makeObservation(
            pid: 302,
            bundle: "com.example.reader",
            name: "Reader",
            windowID: 302,
            windowTitle: "密码",
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 800),
            secure: true
        )
        harvester.ingestRawLines(lines: ocrLines, frame: secureFrame, scrollIdx: 0, checkLiveSecureInput: false)
        try check(harvesterKB.pageCount == 1, "PageHarvester refuses ax.secure frame")

        kb.clearAll()
        try check(kb.pageCount == 0 && kb.tableCount == 0 && kb.draftCount == 0 && kb.compactIndexLine() == "",
                  "SessionKnowledgeBase.clearAll wipes all pages, tables, drafts, and index")

        // LongHorizonEngine 64 steps & scroll ceiling 48
        var budget = DynamicStepBudget(configuredMaxSteps: 14, isComplexTask: true)
        try check(DynamicStepBudget.hardCeiling == 64 && budget.currentBudget == 32, "DynamicStepBudget starts 32 with ceiling 64")
        try check(budget.tryExpand(currentStep: 30, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true) && budget.currentBudget == 44 &&
                  budget.tryExpand(currentStep: 42, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true) && budget.currentBudget == 56 &&
                  budget.tryExpand(currentStep: 54, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true) && budget.currentBudget == 64 &&
                  !budget.tryExpand(currentStep: 63, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true),
                  "DynamicStepBudget expands cleanly up to 64-step ceiling")
        try check(FastBurstCycleDetector.productiveScrollCeiling == 48,
                  "FastBurstCycleDetector.productiveScrollCeiling == 48")

        return recallAvgMs
    }

    // MARK: - Plan-1 Real-Log Fixes Verification

    private static func testPlan1RealLogFixes() throws -> Double {
        // 1. DeepSeek native vision model IDs (deepseek-flash + deepseek-v4-flash)
        for visID in ["deepseek-flash", "deepseek-flash-0528", "deepseek/deepseek-flash", "deepseek-v4-flash"] {
            try check(DiscoveredModel.classify(visID) == .vision, "\(visID) must classify as .vision")
            try check(ProviderCapabilities.inferredCoordinateSpace(model: visID) == .imagePixels, "\(visID) must infer .imagePixels")
        }
        for txtID in ["deepseek-chat", "deepseek-reasoner", "deepseek-v3"] {
            try check(DiscoveredModel.classify(txtID) == .textOnly, "\(txtID) stays .textOnly")
            try check(ProviderCapabilities.inferredCoordinateSpace(model: txtID) == .norm1000, "\(txtID) stays .norm1000")
        }

        // 2. Scroll dx/dy auto-clamp to +/-2400 while rejecting (0, 0)
        let clampedPos = try Core.parse(#"{"kind":"scroll","x":500,"y":500,"dx":4800,"dy":3000}"#)
        try check(clampedPos.kind == .scroll && clampedPos.dx == 2400 && clampedPos.dy == 2400,
                  "scroll dx/dy > 2400 auto-clamps to 2400 (got dx=\(String(describing: clampedPos.dx)) dy=\(String(describing: clampedPos.dy)))")
        let clampedNeg = try Core.parse(#"{"kind":"scroll","x":500,"y":500,"dx":-5000,"dy":-2401}"#)
        try check(clampedNeg.kind == .scroll && clampedNeg.dx == -2400 && clampedNeg.dy == -2400,
                  "scroll dx/dy < -2400 auto-clamps to -2400")
        var zeroRejected = false
        do { _ = try Core.parse(#"{"kind":"scroll","x":500,"y":500,"dx":0,"dy":0}"#) } catch { zeroRejected = true }
        try check(zeroRejected, "scroll (0, 0) still rejected")

        // 3. VisualComparison.needed skips routine .target/.focus/.background/.editor under .ultraFast
        let vcClick = Action(kind: .click, x: 500, y: 500)
        let vcText = Action(kind: .text, text: "hello")
        let vcDrag = Action(kind: .drag, from: UnitPoint(100, 100), to: UnitPoint(500, 500), duration_ms: 200)
        try check(!VisualComparison.needed(after: vcClick, evidence: .target, requested: false) &&
                  !VisualComparison.needed(after: vcClick, evidence: .focus, requested: false) &&
                  !VisualComparison.needed(after: vcClick, evidence: .background, requested: false) &&
                  !VisualComparison.needed(after: vcText, evidence: .editor, requested: false) &&
                  VisualComparison.needed(after: vcClick, evidence: .target, requested: true) &&
                  VisualComparison.needed(after: vcDrag, evidence: .target, requested: false),
                  "VisualComparison.needed enforces images: 1 on routine steps while keeping requested/drag comparisons")

        // 4. LiveTurnRouter.shouldUseFastDirectHandoff hook
        let gatedRouter = LiveTurnRouter(fastDirectOnTranscript: true)
        var gatedFast = 0
        var gatedCancels = 0
        gatedRouter.shouldUseFastDirectHandoff = { _, _ in false }
        gatedRouter.onFastDirectTranscript = { _ in gatedFast += 1 }
        gatedRouter.onCancelResponse = { gatedCancels += 1 }
        gatedRouter.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_chat_1"])
        gatedRouter.ingest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item_chat_1", "transcript": "今天天气怎么样"])
        try check(gatedFast == 0 && gatedCancels == 0,
                  "shouldUseFastDirectHandoff=false skips fast retire and response.cancel")

        // 5. EpochClaim.dispatchedSummary round-trip
        let summaryLedger = EpochClaimLedger()
        try check(summaryLedger.claimEpoch(7, committedText: "打开苹果音乐"), "claim epoch 7")
        try check(summaryLedger.markStep1Dispatched(epoch: 7, committedText: "打开苹果音乐", dispatchedSummary: "已在说话期间提前切换到「音乐」"),
                  "markStep1Dispatched stores dispatchedSummary")
        try check(summaryLedger.dispatchedSummary(forEpoch: 7) == "已在说话期间提前切换到「音乐」",
                  "dispatchedSummary(forEpoch:) returns stored summary")

        // 6. AppTarget cached alias/phonetic matching benchmark across 97 synthetic apps
        var syntheticApps = [AppTarget]()
        for i in 0..<97 {
            syntheticApps.append(AppTarget(
                id: "com.apple.SyntheticApp\(i)",
                name: i == 42 ? "音乐" : "SyntheticApp\(i)",
                path: URL(fileURLWithPath: "/Applications/SyntheticApp\(i).app"),
                defaultBrowser: false,
                defaultMail: false,
                localNames: i == 42 ? ["Music", "Apple Music"] : ["Utility\(i)", "Tool\(i)"]
            ))
        }
        let matchIters = 10
        let matchStart = DispatchTime.now().uptimeNanoseconds
        var foundMusic = false
        for _ in 0..<matchIters {
            let hit = AppTarget.requestedStart("打开苹果音乐", apps: syntheticApps)
            _ = AppTarget.requestedStart("帮我创建一个深寻界面秘钥", apps: syntheticApps) // worst-case CJK miss across 97 apps
            foundMusic = (hit?.id == "com.apple.SyntheticApp42")
        }
        let matchEnd = DispatchTime.now().uptimeNanoseconds
        let matchAvgMs = Double(matchEnd - matchStart) / 1_000_000.0 / Double(matchIters)
        try check(foundMusic && matchAvgMs < 10.0,
                  "AppTarget cached matching resolves Apple Music & worst-case miss across 97 apps in \(matchAvgMs)ms (< 10ms vs old 56ms)")

        // 7. NEON cpt_delta + Picture.jpegDataURL & compactScaledJPEG
        let cg = try makeSyntheticImage(width: 1280, height: 800)
        let pic = try Picture(cg, quality: 0.78)
        pic.warmJPEG()
        try check(pic.cachedJPEGDataURL?.hasPrefix("data:image/jpeg;base64,") == true &&
                  pic.jpegDataURL == pic.cachedJPEGDataURL,
                  "Picture.warmJPEG populates cachedJPEGDataURL cleanly")
        let compact = pic.compactScaledJPEG(maxLongEdge: 768, quality: 0.62)
        let compactCached = pic.compactScaledJPEG(maxLongEdge: 768, quality: 0.62)
        var compactW = 0
        var compactH = 0
        if let src = CGImageSourceCreateWithData(compact as CFData, nil),
           let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            compactW = decoded.width
            compactH = decoded.height
        }
        try check(!compact.isEmpty && compact == compactCached &&
                  compactW > 0 && compactH > 0 &&
                  max(compactW, compactH) <= 768 && compactW < 1280 && compactH < 800,
                  "Picture.compactScaledJPEG produces cached <=768px comparison JPEG (got \(compactW)x\(compactH))")

        return matchAvgMs
    }
}
