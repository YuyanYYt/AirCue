import AppKit
import CoreGraphics
import Foundation
import os

/// Wave 19 (CP5.2 Turbo Control + Anti-Loop + Context Continuity)
/// 100% deterministic, zero-network offline verification suite covering all 5 CP5.2 pillars:
/// 1. Instant Browse Stop (`SpeechBargeIn`, `LiveDispatchGate.waitWhileSoftPaused`, `PageReader.readByScrollOCR`)
/// 2. Mid-Run Channel-1 Routing, `LiveTurnRouter` Quarantine Races A/B, `live.cancel.noop`, `buildFastTaskStartedEvent`
/// 3. `stream.action` Guard Parity, `.scroll` s17 Ceiling, Compact Control-Frame Lock, Editor/Nav-Chrome Non-Unlock, `FastBurstCycleDetector`
/// 4. `awaitingUser` Context Continuity, Blocker-Option `PhoneticMatcher`, `WorkingMemory` `lastAnsweredBlocker` Lifecycle
/// 5. `Session.hasExplicitSequentialQueueLead` & Mid-Run Preemption Helpers
@MainActor
enum LiveWave19CP52ControlTests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave19CP52ControlTests failed: \(message)") }
    }

    static func run() async throws {
        defer {
            RealtimeInterruptBus.shared.clearPendingInterruptsForTaskBoundary()
            VisualSearch.clearCache(reason: "cp52_test_cleanup")
        }

        try await test1InstantBrowseStopPageReaderAndSoftPauseGate()
        try await test2MidRunRoutingTurnRouterQuarantineAndCancelNoop()
        try test3StreamGuardParityScrollCeilingControlLockAndCycleDetector()
        try test4AwaitingUserContextBlockerPhoneticAndWorkingMemoryLifecycle()
        try test5SequentialQueueLeadAndMidRunPreemptionHelpers()

        print("PASS LiveWave19CP52ControlTests (5 CP5.2 Turbo Control Pillars)")
    }

    // MARK: - Synthetic Fixtures

    nonisolated private static func makePatternImage(
        width: Int = 240,
        height: Int = 160,
        seed: UInt8 = 0
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let band = ((y + Int(seed) * 11) % 24) < 8
            for x in 0..<width {
                let block = ((x + Int(seed) * 17) % 32) < 16
                let luma: UInt8 = (band && block) ? UInt8(35 &+ (seed &* 19) % 120) : UInt8(215 &- (seed &* 7) % 40)
                let off = (y * width + x) * 4
                rgba[off] = luma
                rgba[off + 1] = luma
                rgba[off + 2] = luma
                rgba[off + 3] = 255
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

    nonisolated private static func makeDistinctLuma(seed: UInt8, count: Int = 64) -> [UInt8] {
        (0..<count).map { idx in
            UInt8((idx * 17 + Int(seed) * 53) % 256)
        }
    }

    nonisolated private static func makeObservation(
        pid: pid_t = 6101,
        bundle: String = "com.google.Chrome",
        name: String = "Google Chrome",
        windowID: CGWindowID = 808,
        windowTitle: String = "AirCue Test Page",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900),
        windowBounds: CGRect? = CGRect(x: 100, y: 60, width: 1200, height: 780),
        items: [AXItem] = [],
        focusedRole: String = "",
        focusedFrame: CGRect? = nil,
        seed: UInt8 = 1
    ) throws -> Observation {
        let img = try makePatternImage(seed: seed)
        let picture = try Picture(img, quality: 0.72)
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: windowBounds ?? bounds,
            items: items,
            focusedRole: focusedRole,
            secure: false,
            focusedFrame: focusedFrame,
            axReadable: true,
            axFocusQueryClean: true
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
            captureRoute: "test.synthetic",
            limitedSharing: false,
            isDesktop: true,
            isIsolatedUnderlay: false,
            windowBounds: windowBounds
        )
    }

    // MARK: - Pillar 1: Instant Browse Stop & PageReader + LiveDispatchGate.waitWhileSoftPaused

    private static func test1InstantBrowseStopPageReaderAndSoftPauseGate() async throws {
        // 1A. SpeechBargeIn live & finalOnly lexicon + false-positive exclusions
        let liveStopPhrases = [
            "停下来", "别滑了", "别翻了", "别滚了", "先别翻页", "快停",
            "快停下", "别看了", "停止滚动", "停止翻页", "停止浏览"
        ]
        for phrase in liveStopPhrases {
            try check(SpeechBargeIn.isStop(phrase, partial: true),
                      "SpeechBargeIn.live must match partial stop phrase '\(phrase)'")
        }
        let nonStopPartials = ["先别翻译", "停止下载", "暂停视频", "别滑太快", "停", "等下"]
        for phrase in nonStopPartials {
            try check(!SpeechBargeIn.isStop(phrase, partial: true),
                      "SpeechBargeIn must NOT false-trigger partial stop on '\(phrase)'")
        }
        for phrase in ["停", "我来", "我自己来", "让我来", "我来吧"] {
            try check(!SpeechBargeIn.isStop(phrase, partial: true),
                      "finalOnly stop '\(phrase)' must not trigger on partial:true")
            try check(SpeechBargeIn.isStop(phrase, partial: false),
                      "finalOnly stop '\(phrase)' must trigger on partial:false")
        }

        // 1B. LiveDispatchGate.waitWhileSoftPaused()
        do {
            let gate = LiveDispatchGate()
            let openResult = try await gate.waitWhileSoftPaused()
            try check(openResult == true, "open gate must immediately return true from waitWhileSoftPaused()")

            let genBefore = gate.generation
            let softTicket = gate.acquirePause(soft: true)
            try check(softTicket != nil && gate.isSoftPaused && gate.generation == genBefore,
                      "softPause must not bump generation")

            let softWaitTask = Task { try await gate.waitWhileSoftPaused() }
            try await Task.sleep(for: .milliseconds(25))
            try check(gate.resumeSoftPause(ifMatching: softTicket), "resumeSoftPause must clear matching soft ticket")
            let softResumed = try await softWaitTask.value
            try check(softResumed == true && gate.generation == genBefore,
                      "waitWhileSoftPaused() must return true with generation unchanged on resumeSoftPause()")

            // Soft pause escalated to hard invalidation -> immediately wakes returning false even if resume() follows!
            _ = gate.acquirePause(soft: true)
            let escalateTask = Task { try await gate.waitWhileSoftPaused() }
            try await Task.sleep(for: .milliseconds(25))
            let escalated = gate.escalateSoftPauseToHardInvalidation()
            _ = gate.resume()
            let escalateRes = try await escalateTask.value
            try check(escalated && escalateRes == false && gate.generation > genBefore,
                      "escalateSoftPauseToHardInvalidation() must wake waitWhileSoftPaused() returning false even if resume() runs right after")

            // Direct pause() escalation from soft pause also returns false immediately
            _ = gate.acquirePause(soft: true)
            let pauseTask = Task { try await gate.waitWhileSoftPaused() }
            try await Task.sleep(for: .milliseconds(25))
            _ = gate.pause()
            let pauseRes = try await pauseTask.value
            try check(pauseRes == false, "pause() must immediately wake waitWhileSoftPaused() returning false")
            _ = gate.resume()

            // Cancel while soft-paused throws CancellationError
            _ = gate.acquirePause(soft: true)
            let cancelTask = Task { () -> Bool in
                do {
                    _ = try await gate.waitWhileSoftPaused()
                    return false
                } catch is CancellationError {
                    return true
                }
            }
            try await Task.sleep(for: .milliseconds(25))
            gate.cancel()
            let threwCancel = try await cancelTask.value
            try check(threwCancel, "cancel() while soft-paused must throw CancellationError")
        }

        // 1C. PageReader.readByScrollOCR: soft-pause parks & resumes with deadline credit,
        //     signalVoiceInterrupt() does NOT false-abort, gate.cancel() aborts immediately,
        //     and empty interrupted snapshot does NOT wipe existing KB page!
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var captures = 0
            var scrolls = 0
            func nextCapture() -> Int { lock.withLock { captures += 1; return captures } }
            func nextScroll() -> Int { lock.withLock { scrolls += 1; return scrolls } }
            var scrollCount: Int { lock.withLock { scrolls } }
        }

        do {
            // (a) Soft pause + deadline credit + signalVoiceInterrupt() non-abort
            RealtimeInterruptBus.shared.clearPendingInterruptsForTaskBoundary()
            let kb = SessionKnowledgeBase()
            let reader = PageReader(knowledgeBase: kb)
            let frame = try makeObservation(windowID: 810, windowTitle: "Scroll Soft Pause Page", seed: 1)
            let gate = LiveDispatchGate()
            let counter = CounterBox()
            let softTicketBox = OSAllocatedUnfairLock<LiveDispatchGate.Pause?>(initialState: nil)

            let readRes = try await LiveDispatchGate.$current.withValue(gate) {
                try await reader.readByScrollOCR(
                    frame: frame,
                    titleHint: "Scroll Soft Pause Page",
                    urlSanitized: nil,
                    pageRefHint: "P1",
                    maxScreens: 3,
                    captureDeadlineMs: 420,
                    captureScreen: {
                        let idx = counter.nextCapture()
                        if idx == 1 {
                            // Signal voice interrupt (WebRTC audio VAD) + soft pause BEFORE screen 2 scroll.
                            _ = RealtimeInterruptBus.shared.signalVoiceInterrupt()
                            let t = gate.acquirePause(soft: true)
                            softTicketBox.withLock { $0 = t }
                            Task {
                                try? await Task.sleep(for: .milliseconds(160))
                                let ticket = softTicketBox.withLock { $0 }
                                _ = gate.resumeSoftPause(ifMatching: ticket)
                            }
                        }
                        let img = try makePatternImage(seed: UInt8(idx + 10))
                        let luma = makeDistinctLuma(seed: UInt8(idx + 10))
                        return (img, luma, frame.effectiveWindowBounds)
                    },
                    scrollDown: { _ in
                        _ = counter.nextScroll()
                    }
                )
            }
            RealtimeInterruptBus.shared.clearPendingInterruptsForTaskBoundary()
            try check(readRes.stoppedReason != "interrupted",
                      "soft-pause + signalVoiceInterrupt() must resume cleanly, not abort (got \(readRes.stoppedReason))")
            try check(counter.scrollCount >= 2,
                      "PageReader must resume scrolling after soft-pause release with deadline credit (scrolls=\(counter.scrollCount))")
        }

        do {
            // (b) gate.cancel() aborts immediately without waiting on OCR drain
            let kb = SessionKnowledgeBase()
            let reader = PageReader(knowledgeBase: kb)
            let frame = try makeObservation(windowID: 811, windowTitle: "Scroll Cancel Page", seed: 2)
            let gate = LiveDispatchGate()
            let counter = CounterBox()
            let start = ContinuousClock.now
            var caughtCancel = false
            do {
                _ = try await LiveDispatchGate.$current.withValue(gate) {
                    try await reader.readByScrollOCR(
                        frame: frame,
                        titleHint: "Scroll Cancel Page",
                        urlSanitized: nil,
                        pageRefHint: "P1",
                        maxScreens: 8,
                        captureDeadlineMs: 4000,
                        captureScreen: {
                            let idx = counter.nextCapture()
                            if idx == 1 {
                                gate.cancel()
                            }
                            let img = try makePatternImage(seed: UInt8(idx + 20))
                            return (img, makeDistinctLuma(seed: UInt8(idx + 20)), frame.effectiveWindowBounds)
                        },
                        scrollDown: { _ in
                            _ = counter.nextScroll()
                        }
                    )
                }
            } catch is CancellationError {
                caughtCancel = true
            }
            let elapsed = start.duration(to: .now)
            try check(caughtCancel, "gate.cancel() must immediately abort readByScrollOCR with CancellationError")
            try check(elapsed < .seconds(2) && counter.scrollCount == 0,
                      "gate.cancel() must stop before dispatching scroll and without waiting on OCR drain (scrolls=\(counter.scrollCount), elapsed=\(elapsed))")
        }

        do {
            // (c) Empty interrupted snapshot must NOT wipe existing KB page
            let kb = SessionKnowledgeBase()
            let frame = try makeObservation(windowID: 812, windowTitle: "Preserved KB Page", seed: 3)
            let existing = kb.storePage(
                appBundle: frame.bundle,
                appName: frame.name,
                pid: frame.pid,
                windowID: frame.windowID,
                windowTitle: frame.ax.windowTitle,
                tier: .scrollOCR,
                scrollScreens: 2,
                headings: ["已有正文标题"],
                verbatimText: "这是此前已成功提取并保存的页面正文内容，不应被空的中断快照覆盖清空。",
                replaceExistingForActiveRead: true
            )
            let reader = PageReader(knowledgeBase: kb)
            let gate = LiveDispatchGate()
            let counter = CounterBox()
            let interruptedRes = try await LiveDispatchGate.$current.withValue(gate) {
                try await reader.readByScrollOCR(
                    frame: frame,
                    titleHint: frame.ax.windowTitle,
                    urlSanitized: nil,
                    pageRefHint: existing.pageRef,
                    maxScreens: 5,
                    captureDeadlineMs: 3000,
                    captureScreen: {
                        let idx = counter.nextCapture()
                        // Hard-pause immediately after screen 0 capture so pool cancels queued job before completion
                        _ = gate.pause()
                        let img = try makePatternImage(seed: UInt8(idx + 30))
                        return (img, makeDistinctLuma(seed: UInt8(idx + 30)), frame.effectiveWindowBounds)
                    },
                    scrollDown: { _ in
                        _ = counter.nextScroll()
                    }
                )
            }
            try check(interruptedRes.stoppedReason == "interrupted",
                      "hard-paused scroll read must report stoppedReason == 'interrupted' (got \(interruptedRes.stoppedReason))")
            let recall = kb.recall(query: "已成功提取并保存", pageRef: existing.pageRef, limit: 5)
            try check(!recall.isEmpty && recall.formattedText.contains("此前已成功提取并保存"),
                      "empty interrupted snapshot must NOT wipe existing KB page")
        }
    }

    // MARK: - Pillar 2: Mid-Run Routing, LiveTurnRouter Quarantine Races & live.cancel.noop

    private static func test2MidRunRoutingTurnRouterQuarantineAndCancelNoop() async throws {
        // 2A. LiveTurnRouter Race A:
        //     Turn 1 fast-direct quarantines idle response.created for up to 1200ms (firing onCancelResponse),
        //     while Turn 2 ending >450ms later claims its own legitimate response.created cleanly!
        do {
            let router = LiveTurnRouter(fastDirectOnTranscript: true)
            var fastDirects = [LiveRequest]()
            var toolReqs = [LiveRequest]()
            var cancels = 0
            let busyHost = false
            router.shouldUseFastDirectHandoff = { _, _ in !busyHost }
            router.onFastDirectTranscript = { fastDirects.append($0) }
            router.onRequest = { toolReqs.append($0) }
            router.onCancelResponse = { cancels += 1 }

            // Turn 1: fast-direct on transcript while idle
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_r1"])
            router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_r1"])
            router.ingest([
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_r1",
                "transcript": "打开飞书"
            ])
            try check(fastDirects.count == 1, "Turn 1 must fast-direct immediately")

            // Idle late response.created at ~100ms is quarantined and triggers onCancelResponse
            try await Task.sleep(for: .milliseconds(80))
            let cancelsBeforeIdleResp = cancels
            router.ingest(["type": "response.created", "response": ["id": "resp_orphan_r1"]])
            router.ingest([
                "type": "response.done",
                "response": [
                    "id": "resp_orphan_r1",
                    "status": "completed",
                    "output": [[
                        "type": "function_call",
                        "call_id": "call_orphan_r1",
                        "name": "delegate_task",
                        "arguments": #"{"goal":"打开飞书"}"#
                    ]]
                ]
            ])
            try check(cancels > cancelsBeforeIdleResp && toolReqs.isEmpty,
                      "Idle orphan response.created within 1200ms must be quarantined and cancelled")

            // Now test Race A specifically when an UNCONSUMED Turn 1 quarantine is still within 1200ms
            // but Turn 2 arrives >450ms later while host is busy!
            let router2 = LiveTurnRouter(fastDirectOnTranscript: true)
            var fast2 = [LiveRequest]()
            var reqs2 = [LiveRequest]()
            var busy2 = false
            router2.shouldUseFastDirectHandoff = { _, _ in !busy2 }
            router2.onFastDirectTranscript = { fast2.append($0) }
            router2.onRequest = { reqs2.append($0) }

            router2.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_a1"])
            router2.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_a1"])
            router2.ingest([
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_a1",
                "transcript": "帮我请假"
            ])
            try check(fast2.count == 1, "Race A Turn 1 must fast-direct")
            busy2 = true
            // Wait >450ms (still well inside 1200ms idle quarantine window)
            try await Task.sleep(for: .milliseconds(500))
            router2.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_a2"])
            router2.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_a2"])
            router2.ingest([
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_a2",
                "transcript": "我要请假的内容是事假"
            ])
            // Turn 2's legitimate response.created + steer_task must NOT be poisoned by Turn 1's 1200ms quarantine!
            router2.ingest(["type": "response.created", "response": ["id": "resp_legit_a2"]])
            router2.ingest([
                "type": "response.done",
                "response": [
                    "id": "resp_legit_a2",
                    "status": "completed",
                    "output": [[
                        "type": "function_call",
                        "call_id": "call_legit_a2",
                        "name": "steer_task",
                        "arguments": #"{"goal":"我要请假的内容是事假"}"#
                    ]]
                ]
            ])
            try check(reqs2.count == 1 && reqs2[0].decision.kind == .steer,
                      "Race A: Turn 2 after >450ms must claim its legitimate response.created cleanly (got \(reqs2.count))")
        }

            // 2B. LiveTurnRouter Race B:
            //     Turn 1 retires on transcription.completed BEFORE speech_stopped arrives;
            //     Turn 2 starts; delayed Turn 1 speech_stopped arrives -> still pruned cleanly!
            do {
                let router = LiveTurnRouter(fastDirectOnTranscript: true)
                var fastReqs = [LiveRequest]()
                var toolReqs = [LiveRequest]()
                var cancels = 0
                var busyHost = false
                router.shouldUseFastDirectHandoff = { _, _ in !busyHost }
            router.onFastDirectTranscript = { fastReqs.append($0) }
            router.onRequest = { toolReqs.append($0) }
            router.onCancelResponse = { cancels += 1 }

            // Turn 1 retires BEFORE its speech_stopped arrives
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_b1"])
            router.ingest([
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_b1",
                "transcript": "打开钉钉"
            ])
            try check(fastReqs.count == 1, "Race B Turn 1 must fast-direct before speech_stopped")

            // Turn 2 starts while busy
            busyHost = true
            try await Task.sleep(for: .milliseconds(500))
            router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_b2"])
            // Delayed Turn 1 speech_stopped arrives AFTER Turn 2 started!
            let cancelsBeforeDelayedStop = cancels
            router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_b1"])
            try check(cancels > cancelsBeforeDelayedStop,
                      "Race B: delayed Turn 1 speech_stopped must still be intercepted by retiredBeforeSpeechStopped")
            try check(router.isSpeechOpen,
                      "Race B: delayed Turn 1 speech_stopped must NOT close Turn 2's active speech")

            // Now Turn 2 finishes normally and receives its response
            router.ingest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_b2"])
            router.ingest([
                "type": "conversation.item.input_audio_transcription.completed",
                "item_id": "item_b2",
                "transcript": "换成飞书"
            ])
            router.ingest(["type": "response.created", "response": ["id": "resp_legit_b2"]])
            router.ingest([
                "type": "response.done",
                "response": [
                    "id": "resp_legit_b2",
                    "status": "completed",
                    "output": [[
                        "type": "function_call",
                        "call_id": "call_legit_b2",
                        "name": "steer_task",
                        "arguments": #"{"goal":"换成飞书"}"#
                    ]]
                ]
            ])
            try check(toolReqs.count == 1 && toolReqs[0].decision.kind == .steer,
                      "Race B: Turn 2 must succeed cleanly after delayed Turn 1 speech_stopped (got \(toolReqs.count))")
        }

        // 2C. LiveToolReceipts: live.cancel.noop vs live.error
        do {
            let receipts = LiveToolReceipts()
            var reportedStages = [String]()
            receipts.report = { stage, _, _, _ in
                reportedStages.append(stage)
            }

            let noopEvent: [String: Any] = [
                "type": "error",
                "error": [
                    "code": "response_cancel_not_active",
                    "message": "Cancellation failed: no active response found"
                ]
            ]
            let noopHandled = receipts.receive(noopEvent, turn: 1)
            try check(noopHandled == true && reportedStages.last == "live.cancel.noop",
                      "response.cancel noop error must report live.cancel.noop and return true")

            let subCanceledEvent: [String: Any] = [
                "type": "error",
                "error": [
                    "code": "billing_error",
                    "message": "Your subscription canceled and cannot make requests"
                ]
            ]
            let subHandled = receipts.receive(subCanceledEvent, turn: 1)
            try check(subHandled == false && reportedStages.last == "live.error",
                      "'subscription canceled' must report live.error and return false")

            let genericErrEvent: [String: Any] = [
                "type": "error",
                "error": [
                    "code": "invalid_request_error",
                    "message": "Invalid session parameter"
                ]
            ]
            let genericHandled = receipts.receive(genericErrEvent, turn: 1)
            try check(genericHandled == false && reportedStages.last == "live.error",
                      "non-cancel error must report live.error and return false")
        }

        // 2D. SkydiveRealtimeCoordinator.buildFastTaskStartedEvent
        do {
            let jobID = UUID()
            let ephemeralNil = SkydiveRealtimeCoordinator.buildFastTaskStartedEvent(
                jobID: jobID,
                epoch: 3,
                goal: "查看密码",
                appName: "1Password",
                ephemeral: true
            )
            try check(ephemeralNil == nil, "buildFastTaskStartedEvent must return nil when ephemeral == true")

            let built = SkydiveRealtimeCoordinator.buildFastTaskStartedEvent(
                jobID: jobID,
                epoch: 7,
                goal: "帮我提交飞书请假单",
                appName: "飞书",
                ephemeral: false
            )
            try check(built != nil, "buildFastTaskStartedEvent must build payload when ephemeral == false")
            let event = built!
            try check((event["type"] as? String) == "conversation.item.create",
                      "event type must be conversation.item.create (no response.create)")
            let item = event["item"] as? [String: Any]
            try check((item?["role"] as? String) == "assistant", "item.role must be assistant")
            let content = (item?["content"] as? [[String: Any]])?.first
            try check((content?["type"] as? String) == "text", "content[0].type must be text")
            let jsonText = content?["text"] as? String ?? ""
            try check(jsonText.contains("\"status\":\"running\"") && jsonText.contains(jobID.uuidString) && jsonText.contains("\"epoch\":7"),
                      "encoded JSON must include running status, job_id, and epoch")
        }
    }

    // MARK: - Pillar 3: stream.action Guard Parity, Scroll Ceiling, Control-Frame Lock & CycleDetector

    private static func test3StreamGuardParityScrollCeilingControlLockAndCycleDetector() throws {
        let fieldRect = CGRect(x: 200, y: 104, width: 400, height: 40)
        let textFieldItem = AXItem(
            id: 1,
            role: "AXTextField",
            label: "搜索",
            frame: fieldRect,
            canPress: true
        )
        let frame1 = try makeObservation(
            windowID: 901,
            windowTitle: "Tab A - Google Chrome",
            items: [textFieldItem],
            focusedRole: "AXTextField",
            focusedFrame: fieldRect,
            seed: 41
        )
        let frame2 = try makeObservation(
            windowID: 901,
            windowTitle: "Tab B - Google Chrome",
            items: [textFieldItem],
            focusedRole: "AXTextField",
            focusedFrame: fieldRect,
            seed: 49
        )

        // 3A. ProgressGuard.before: .scroll allows >12 effective scrolls (up to 48) while .click throws on 13th
        do {
            var scrollGuard = ProgressGuard()
            let scrollAct = Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -360)
            for _ in 1...24 {
                try scrollGuard.before(scrollAct, in: frame1)
                let fb = ActionFeedback.compare(before: frame1, after: frame2, action: scrollAct)
                _ = try scrollGuard.accept(fb, before: frame1, action: scrollAct, progressTier: .substantive)
            }
            try check(FastBurstCycleDetector.productiveScrollCeiling == 48,
                      "productiveScrollCeiling must be 48")

            var clickGuard = ProgressGuard()
            let clickAct = Action(kind: .click, x: 400, y: 400)
            for _ in 1...12 {
                try clickGuard.before(clickAct, in: frame1)
                let fb = ActionFeedback.compare(before: frame1, after: frame2, action: clickAct)
                _ = try clickGuard.accept(fb, before: frame1, action: clickAct, progressTier: .substantive)
            }
            try check(clickGuard.wouldRejectInBefore(clickAct, in: frame1),
                      "wouldRejectInBefore must return true on 13th consecutive click without mutating")
            var threwOn13th = false
            do {
                try clickGuard.before(clickAct, in: frame1)
            } catch {
                threwOn13th = true
            }
            try check(threwOn13th, "ProgressGuard.before must throw on 13th consecutive click")
        }

        // 3B. wouldRejectInBefore & wouldWarnToggleRepeat are strictly non-mutating
        do {
            var g = ProgressGuard()
            let tap = Action(kind: .click, x: 300, y: 300)
            for _ in 0..<5 {
                try check(!g.wouldWarnToggleRepeat(for: tap, in: frame1, goal: "点击开关", targetLabel: "开关"),
                          "wouldWarnToggleRepeat must stay false on repeated probes before any recorded click")
                try check(!g.wouldRejectInBefore(tap, in: frame1),
                          "wouldRejectInBefore must stay false on repeated non-mutating probes")
            }
            let firstWarn = g.toggleRepeatWarningIfNeeded(for: tap, in: frame1, goal: "点击开关", targetLabel: "开关")
            try check(firstWarn == nil, "first real click records spot without warning")
            // 2nd click within 18pt triggers non-mutating wouldWarnToggleRepeat == true
            let nearTap = Action(kind: .click, x: 304, y: 302)
            try check(g.wouldWarnToggleRepeat(for: nearTap, in: frame1, goal: "点击开关", targetLabel: "开关"),
                      "wouldWarnToggleRepeat must return true for 2nd click within 18pt")
            try check(g.wouldWarnToggleRepeat(for: nearTap, in: frame1, goal: "点击开关", targetLabel: "开关"),
                      "wouldWarnToggleRepeat repeated calls remain consistent and non-mutating")
        }

        // 3C. Compact control-frame lock (`AXTextField` 400x40) + Editor-local / Nav-chrome non-unlock
        do {
            var g = ProgressGuard()
            let lockPt = CGPoint(x: 257, y: 124)
            g.lockOscillatingCycle(points: [lockPt], in: frame1)

            // +95pt inside the exact same 400x40 AXTextField must be blocked!
            let shiftedPt = CGPoint(x: 352, y: 124)
            let shiftedUnit = UnitPoint(shiftedPt, in: frame1.bounds)
            let shiftedClick = Action(kind: .click, x: shiftedUnit.x, y: shiftedUnit.y)
            try check(g.isBlockedPingPong(shiftedClick, in: frame1),
                      "locking [257,124] inside 400x40 AXTextField must block [352,124] (+95pt inside same box)")
            try check(g.uselessRepeat(shiftedClick, in: frame1, currentHit: textFieldItem),
                      "uselessRepeat must also block shifted click inside locked compact AXTextField")

            // Editor-local .text, CMD+A, BACKSPACE must NOT unlock pingPongLockedPoints!
            let editorFrameAfter = try makeObservation(
                windowID: 901,
                windowTitle: "Tab A - Google Chrome",
                items: [textFieldItem],
                focusedRole: "AXTextField",
                focusedFrame: fieldRect,
                seed: 55
            )
            let editorActions: [Action] = [
                Action(kind: .text, text: "重搜关键字"),
                Action(kind: .key, keys: ["CMD", "A"]),
                Action(kind: .key, keys: ["BACKSPACE"])
            ]
            for edAct in editorActions {
                try g.before(edAct, in: frame1)
                let fb = ActionFeedback.compare(before: frame1, after: editorFrameAfter, action: edAct)
                _ = try g.accept(
                    fb,
                    before: frame1,
                    action: edAct,
                    targetRole: "AXTextField",
                    progressTier: .substantive,
                    isEditorLocalMutation: true
                )
                try check(g.isBlockedPingPong(shiftedClick, in: frame1),
                          "editor-local action \(edAct.kind.rawValue) must NOT unlock pingPongLockedPoints")
            }

            // Nav-chrome prep click with `isNavigationChromePrep: true` must ALSO NOT unlock pingPongLockedPoints!
            let tabPt = CGPoint(x: 260, y: 80) // inside top chrome strip of windowBounds (minY=60)
            let tabUnit = UnitPoint(tabPt, in: frame1.bounds)
            let tabClick = Action(kind: .click, x: tabUnit.x, y: tabUnit.y)
            try g.before(tabClick, in: frame1)
            let tabFb = ActionFeedback.compare(before: frame1, after: frame2, action: tabClick)
            _ = try g.accept(
                tabFb,
                before: frame1,
                action: tabClick,
                targetRole: "AXTab",
                progressTier: .substantive,
                isNavigationChromePrep: true
            )
            try check(g.isBlockedPingPong(shiftedClick, in: frame1),
                      "nav-chrome prep click (isNavigationChromePrep: true) must NOT unlock pingPongLockedPoints")
        }

        // 3D. FastBurstCycleDetector: nav-chrome across Chrome tab-title changes, non-search form commit, question-turn reset
        do {
            var detector = FastBurstCycleDetector()
            let chromeTitles = ["首页 - Chrome", "审批 - Chrome", "请假 - Chrome", "通知 - Chrome", "首页 - Chrome"]
            let xs: [CGFloat] = [200, 320, 440, 560, 200]
            for i in 0..<chromeTitles.count {
                let tabFrame = try makeObservation(
                    pid: 7001,
                    windowID: 909,
                    windowTitle: chromeTitles[i],
                    seed: UInt8(60 + i)
                )
                let pt = CGPoint(x: xs[i], y: 82)
                let u = UnitPoint(pt, in: tabFrame.bounds)
                let act = Action(kind: .click, x: u.x, y: u.y)
                _ = detector.record(
                    act,
                    progressed: true,
                    windowKey: FastBurstCycleDetector.windowKey(of: tabFrame),
                    axDigest: i + 1,
                    visualSample: tabFrame.picture.sample,
                    progressTier: .substantive,
                    point: pt,
                    evidence: .title,
                    strokeBounds: tabFrame.bounds,
                    isNavigationChromePrep: true
                )
            }
            try check(detector.distinctPrepStreak == 5,
                      "isNavigationChromePrep must keep distinctPrepStreak climbing across tab-title changes (got \(detector.distinctPrepStreak))")
            try check(detector.sameStripPrepStreak == 5,
                      "isNavigationChromePrep must keep sameStripPrepStreak climbing across tab-title changes (got \(detector.sameStripPrepStreak))")
            try check(detector.prepOscillationCount >= 1,
                      "revisiting tab 0 after other tabs must increment prepOscillationCount even across title changes (got \(detector.prepOscillationCount))")

            // Question-turn carryover reset zeros streaks while preserving prepOscillationCount & entries
            var carryover = detector.exportCarryover()
            let oscBefore = carryover.prepOscillationCount
            let entriesBefore = carryover.entries.count
            carryover.resetPrepStreakForQuestionTurn()
            try check(carryover.distinctPrepStreak == 0 && carryover.sameStripPrepStreak == 0 && carryover.stripPrepPointsNorm.isEmpty,
                      "resetPrepStreakForQuestionTurn must zero distinctPrepStreak, sameStripPrepStreak, and stripPrepPointsNorm")
            try check(carryover.prepOscillationCount == oscBefore && carryover.entries.count == entriesBefore,
                      "resetPrepStreakForQuestionTurn must preserve prepOscillationCount and entries")

            // Non-search form text commit resets distinctPrepStreak & sameStripPrepStreak while keeping prepOscillationCount
            detector.noteNonSearchFormTextCommit()
            try check(detector.distinctPrepStreak == 0 && detector.sameStripPrepStreak == 0,
                      "noteNonSearchFormTextCommit must zero distinctPrepStreak and sameStripPrepStreak for 10-field forms")
            try check(detector.prepOscillationCount == oscBefore,
                      "noteNonSearchFormTextCommit must preserve prepOscillationCount")

            // Piped window titles (`|` inside window title) keep surface identity constant across tab switches
            var pipedDetector = FastBurstCycleDetector()
            let pipedTitles = ["Docs | Tab 1 - Chrome", "Docs | Tab 2 - Chrome", "Docs | Tab 3 - Chrome"]
            for (idx, title) in pipedTitles.enumerated() {
                let pf = try makeObservation(pid: 7002, windowID: 910, windowTitle: title, seed: UInt8(80 + idx))
                let pt = CGPoint(x: CGFloat(210 + idx * 110), y: 84)
                let u = UnitPoint(pt, in: pf.bounds)
                _ = pipedDetector.record(
                    Action(kind: .click, x: u.x, y: u.y),
                    progressed: true,
                    windowKey: FastBurstCycleDetector.windowKey(of: pf),
                    axDigest: idx + 1,
                    visualSample: pf.picture.sample,
                    progressTier: .substantive,
                    point: pt,
                    evidence: .title,
                    strokeBounds: pf.bounds,
                    isNavigationChromePrep: true
                )
            }
            try check(pipedDetector.distinctPrepStreak == 3 && pipedDetector.sameStripPrepStreak == 3,
                      "piped window titles must preserve same surface identity and climb streaks (got \(pipedDetector.distinctPrepStreak)/\(pipedDetector.sameStripPrepStreak))")

            // Top-header non-false-cycle: returning to cluster A with a genuinely distinct full-frame visual sample
            // (same window title so sample is NOT scrubbed) must NOT false-increment prepOscillationCount!
            var nonCycleDetector = FastBurstCycleDetector()
            let baseSampleA = [UInt8](repeating: 30, count: 64)
            let baseSampleB = [UInt8](repeating: 140, count: 64)
            let changedSampleA = [UInt8](repeating: 230, count: 64)
            let stableTitleFrame = try makeObservation(pid: 7003, windowID: 911, windowTitle: "Workspace - App", seed: 90)
            let ptA = CGPoint(x: 220, y: 84)
            let ptB = CGPoint(x: 380, y: 84)
            let uA = UnitPoint(ptA, in: stableTitleFrame.bounds)
            let uB = UnitPoint(ptB, in: stableTitleFrame.bounds)
            _ = nonCycleDetector.record(
                Action(kind: .click, x: uA.x, y: uA.y),
                progressed: true,
                windowKey: FastBurstCycleDetector.windowKey(of: stableTitleFrame),
                visualSample: baseSampleA,
                progressTier: .controlOnly,
                point: ptA,
                evidence: .controls,
                strokeBounds: stableTitleFrame.bounds,
                isNavigationChromePrep: true
            )
            _ = nonCycleDetector.record(
                Action(kind: .click, x: uB.x, y: uB.y),
                progressed: true,
                windowKey: FastBurstCycleDetector.windowKey(of: stableTitleFrame),
                visualSample: baseSampleB,
                progressTier: .controlOnly,
                point: ptB,
                evidence: .controls,
                strokeBounds: stableTitleFrame.bounds,
                isNavigationChromePrep: true
            )
            _ = nonCycleDetector.record(
                Action(kind: .click, x: uA.x, y: uA.y),
                progressed: true,
                windowKey: FastBurstCycleDetector.windowKey(of: stableTitleFrame),
                visualSample: changedSampleA,
                progressTier: .controlOnly,
                point: ptA,
                evidence: .controls,
                strokeBounds: stableTitleFrame.bounds,
                isNavigationChromePrep: true
            )
            try check(nonCycleDetector.prepOscillationCount == 0,
                      "revisiting top-header cluster with distinct non-nil full visual sample must NOT false-increment prepOscillationCount (got \(nonCycleDetector.prepOscillationCount))")

            // Vertical checklist / row forward clicks (`isChecklistOrRowForwardClick: true`) must NOT trip strip/prep streak!
            var checklistDetector = FastBurstCycleDetector()
            for row in 0..<10 {
                let rowPt = CGPoint(x: 240, y: CGFloat(180 + row * 48))
                let u = UnitPoint(rowPt, in: stableTitleFrame.bounds)
                _ = checklistDetector.record(
                    Action(kind: .click, x: u.x, y: u.y),
                    progressed: true,
                    windowKey: FastBurstCycleDetector.windowKey(of: stableTitleFrame),
                    axDigest: 100 + row,
                    visualSample: makeDistinctLuma(seed: UInt8(100 + row)),
                    progressTier: .controlOnly,
                    point: rowPt,
                    evidence: .controls,
                    strokeBounds: stableTitleFrame.bounds,
                    isNavigationChromePrep: false,
                    isChecklistOrRowForwardClick: true
                )
            }
            try check(checklistDetector.distinctPrepStreak == 0 && checklistDetector.sameStripPrepStreak == 0,
                      "vertical checklist/row forward clicks must NOT accumulate prep/strip streaks (got \(checklistDetector.distinctPrepStreak)/\(checklistDetector.sameStripPrepStreak))")

            // ProgressGuard.recordBlockedRepeat: compact control priority over enclosing generic AXGroup container
            let groupWrapper = AXItem(
                id: 99,
                role: "AXGroup",
                label: "容器",
                frame: CGRect(x: 100, y: 80, width: 900, height: 400),
                canPress: false
            )
            let wrappedFrame = try makeObservation(
                pid: 7004,
                windowID: 912,
                windowTitle: "Wrapped Search",
                items: [groupWrapper, textFieldItem],
                focusedRole: "",
                focusedFrame: nil,
                seed: 95
            )
            let wrappedFrame2 = try makeObservation(
                pid: 7004,
                windowID: 912,
                windowTitle: "Wrapped Search Updated",
                items: [groupWrapper, textFieldItem],
                focusedRole: "",
                focusedFrame: nil,
                seed: 96
            )
            var wrapGuard = ProgressGuard()
            let ptSpotA = CGPoint(x: 257, y: 124)
            let ptSpotB = CGPoint(x: 700, y: 420)
            let actA = Action(kind: .click, x: UnitPoint(ptSpotA, in: wrappedFrame.bounds).x, y: UnitPoint(ptSpotA, in: wrappedFrame.bounds).y)
            let actB = Action(kind: .click, x: UnitPoint(ptSpotB, in: wrappedFrame.bounds).x, y: UnitPoint(ptSpotB, in: wrappedFrame.bounds).y)
            // First substantive click at B sets triggerPoint = B; stagnant click at A records pair (B -> A)
            try wrapGuard.before(actB, in: wrappedFrame)
            _ = try wrapGuard.accept(
                ActionFeedback.compare(before: wrappedFrame, after: wrappedFrame2, action: actB),
                before: wrappedFrame,
                action: actB,
                progressTier: .substantive
            )
            try wrapGuard.before(actA, in: wrappedFrame)
            _ = try wrapGuard.accept(
                ActionFeedback.compare(before: wrappedFrame, after: wrappedFrame, action: actA, practice: true),
                before: wrappedFrame,
                action: actA,
                targetRole: "AXGroup",
                hitFrame: groupWrapper.frame,
                progressTier: .dispatchedOnly
            )
            // Now recordBlockedRepeat with generic AXGroup hit must prioritize compact AXTextField and lock [352, 124]!
            let wrapVerdict = wrapGuard.recordBlockedRepeat(actA, in: wrappedFrame, currentHit: groupWrapper, maxConsecutiveLimit: 3)
            if case .pingPongDetected = wrapVerdict {
                // expected
            } else {
                try check(false, "expected .pingPongDetected on wrapped AXGroup repeat, got \(wrapVerdict)")
            }
            let shiftedWrapped = Action(
                kind: .click,
                x: UnitPoint(CGPoint(x: 352, y: 124), in: wrappedFrame.bounds).x,
                y: UnitPoint(CGPoint(x: 352, y: 124), in: wrappedFrame.bounds).y
            )
            try check(wrapGuard.isBlockedPingPong(shiftedWrapped, in: wrappedFrame),
                      "recordBlockedRepeat with generic AXGroup hit must prioritize compact AXTextField and lock [352,124]")
        }

        // 3E. Session helper parity: isEditorLocalAction & isNavigationChromePrepClick
        try check(Session.isEditorLocalAction(Action(kind: .text, text: "abc"), evidence: .editor),
                  "isEditorLocalAction must match .text")
        try check(Session.isEditorLocalAction(Action(kind: .key, keys: ["CMD", "A"]), evidence: .screen),
                  "isEditorLocalAction must match CMD+A")
        try check(!Session.isEditorLocalAction(Action(kind: .drag, from: .init(100, 100), to: .init(200, 200)), evidence: .screen),
                  "isEditorLocalAction must reject .drag")
        try check(Session.isNavigationChromePrepClick(
            action: Action(kind: .click, x: 200, y: 90),
            point: CGPoint(x: 260, y: 90),
            hitRole: "AXTab",
            in: frame1,
            evidence: .title
        ), "isNavigationChromePrepClick must match AXTab click with .title evidence")
        try check(!Session.isNavigationChromePrepClick(
            action: Action(kind: .click, x: 200, y: 90),
            point: CGPoint(x: 260, y: 90),
            hitRole: "AXTab",
            in: frame1,
            evidence: .window
        ), "isNavigationChromePrepClick must NOT match .window evidence")
    }

    // MARK: - Pillar 4: awaitingUser Context, Blocker-Option PhoneticMatcher & WorkingMemory Lifecycle

    private static func test4AwaitingUserContextBlockerPhoneticAndWorkingMemoryLifecycle() throws {
        // 4A. PhoneticMatcher.extractBlockerOptionCandidates + match
        do {
            let feishuBlocker = "请问您要请哪种类型的假？例如年假、事假、病假、调休，请告诉我。"
            let feishuCandidates = PhoneticMatcher.extractBlockerOptionCandidates(from: feishuBlocker)
            let feishuLabels = feishuCandidates.map(\.label)
            try check(feishuLabels.contains("事假") && feishuLabels.contains("年假") && feishuLabels.contains("病假"),
                      "Feishu leave blocker must extract leave type options (got \(feishuLabels))")

            let matches = PhoneticMatcher.match(goal: "试驾。", candidates: feishuCandidates, maxResults: 5)
            try check(matches.first?.label == "事假" && matches.first?.matchKind == .exactHomophone && matches.first?.distance == 0,
                      "'试驾。' against Feishu blocker must match '事假' as exactHomophone distance 0 (got \(String(describing: matches.first)))")

            let qualityLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "请问选标清或者高清？").map(\.label)
            try check(qualityLabels.contains("标清") && qualityLabels.contains("高清"),
                      "'请问选标清或者高清？' must extract ['标清', '高清'] (got \(qualityLabels))")

            let personLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "请问是发给陈韬还是陈涛？").map(\.label)
            try check(personLabels.contains("陈韬") && personLabels.contains("陈涛"),
                      "'请问是发给陈韬还是陈涛？' must extract ['陈韬', '陈涛'] (got \(personLabels))")

            let seatLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "选一等座或者二等座").map(\.label)
            try check(seatLabels.contains("一等座") && seatLabels.contains("二等座"),
                      "'选一等座或者二等座' must extract ['一等座', '二等座'] (got \(seatLabels))")

            let emojiLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "1️⃣高清，2️⃣标清，请选一个").map(\.label)
            try check(emojiLabels.contains("高清") && emojiLabels.contains("标清"),
                      "'1️⃣高清，2️⃣标清…' must extract ['高清', '标清'] (got \(emojiLabels))")

            let preserveLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "请选择：林心如、中等或者web3.js？").map(\.label)
            try check(preserveLabels.contains("林心如") && preserveLabels.contains("中等") && preserveLabels.contains("web3.js"),
                      "must preserve '林心如', '中等', 'web3.js' without mangling (got \(preserveLabels))")

            let askChooseLabels = PhoneticMatcher.extractBlockerOptionCandidates(from: "请问选择：林心如、王小明").map(\.label)
            try check(askChooseLabels.contains("林心如") && askChooseLabels.contains("王小明"),
                      "'请问选择：林心如、王小明' must cleanly extract '林心如' and '王小明' (got \(askChooseLabels))")
        }

        // 4B. WorkingMemory `lastAnsweredBlocker` capture, redaction, tight-budget delta, effectiveGoalText isolation, and cleanup
        do {
            let wm = ConversationWorkingMemory()
            let feishuApp = AppTarget(id: "com.electron.lark", name: "飞书", path: URL(fileURLWithPath: "/Applications/Lark.app"), localNames: ["Lark", "Feishu"])
            let now = Date()

            // Turn 1: start task and pause at `.question` blocker containing a sensitive API key token
            _ = wm.routeUtterance(
                "帮我在飞书提交请假申请",
                busy: false,
                apps: [feishuApp],
                frontAppBundle: feishuApp.id,
                frontAppName: feishuApp.name,
                now: now
            )
            wm.recordTurn(
                goal: "帮我在飞书提交请假申请",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .question,
                outcome: "请问您要请年假还是事假？（测试密钥 sk-proj-abc1234567890SECRETTOKEN999）",
                lastThought: "等待请假类型",
                inAppEffects: 1,
                rawUtterance: "帮我在飞书提交请假申请",
                now: now.addingTimeInterval(1)
            )
            try check(wm.activeThread?.status == .awaitingBlocker,
                      "question turn must put activeThread in .awaitingBlocker")

            // Add verified dialog facts to trigger tight `hasFacts == true` budget in `turnContextDelta`
            wm.recordConversationTurn(
                utterance: "今天星期几？",
                reply: "今天是星期四，并且当前审批页面显示有三条未处理记录需要确认。",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                isQuestion: false,
                isEphemeral: false,
                now: now.addingTimeInterval(2)
            )
            let syncedEpochBeforeAnswer = wm.memoryEpoch - 1

            // User answers blocker -> `.confirmContinue` or `.refineConstraint` captures `lastAnsweredBlocker`
            let mode = wm.routeUtterance(
                "试驾。",
                busy: false,
                apps: [feishuApp],
                frontAppBundle: feishuApp.id,
                frontAppName: feishuApp.name,
                preclassifiedMode: .confirmContinue,
                isEphemeral: false,
                now: now.addingTimeInterval(3)
            )
            try check(mode == .confirmContinue, "preclassified .confirmContinue must route cleanly")
            let answered = wm.activeThread?.lastAnsweredBlocker
            try check(answered != nil, "lastAnsweredBlocker must be captured on .confirmContinue")
            try check(!answered!.question.contains("sk-proj-abc1234567890SECRETTOKEN999"),
                      "lastAnsweredBlocker must redact secrets via SensitivePayloadFilter")
            try check(answered!.answer.contains("试驾"),
                      "lastAnsweredBlocker must preserve user voice reply")

            // Preserved in turnContextDelta even under tight hasFacts == true budget
            let delta = wm.turnContextDelta(since: syncedEpochBeforeAnswer, now: now.addingTimeInterval(3.5))
            try check(delta != nil && delta!.contains("已答待补充提问") && delta!.contains("试驾"),
                      "turnContextDelta must preserve lastAnsweredBlocker under hasFacts == true budget (got \(delta ?? "nil"))")

            // NOT injected into effectiveGoalText (constraints preserved cleanly)
            let effectiveGoal = wm.effectiveGoalText(for: "试驾。", now: now.addingTimeInterval(3.5))
            try check(!effectiveGoal.contains("已答待补充提问"),
                      "effectiveGoalText must NOT inject lastAnsweredBlocker (got \(effectiveGoal))")

            // Cleared on recordTurn(isEphemeral: true)
            wm.recordTurn(
                goal: "试驾。",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .running,
                outcome: "继续",
                lastThought: "",
                inAppEffects: 0,
                rawUtterance: "试驾。",
                isEphemeral: true,
                now: now.addingTimeInterval(4)
            )
            try check(wm.activeThread?.lastAnsweredBlocker == nil,
                      "recordTurn(isEphemeral: true) must clear lastAnsweredBlocker")

            // Re-capture and verify cleanup on `.completed` and `.stopped`
            wm.recordTurn(
                goal: "帮我在飞书提交请假申请",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .question,
                outcome: "请问请年假还是事假？",
                lastThought: "",
                inAppEffects: 1,
                rawUtterance: "帮我在飞书提交请假申请",
                now: now.addingTimeInterval(5)
            )
            _ = wm.routeUtterance(
                "事假",
                busy: false,
                apps: [feishuApp],
                frontAppBundle: feishuApp.id,
                frontAppName: feishuApp.name,
                preclassifiedMode: .confirmContinue,
                isEphemeral: false,
                now: now.addingTimeInterval(6)
            )
            try check(wm.activeThread?.lastAnsweredBlocker != nil, "re-captured lastAnsweredBlocker")
            wm.recordTurn(
                goal: "事假",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .completed,
                outcome: "已提交事假申请",
                lastThought: "",
                inAppEffects: 2,
                rawUtterance: "事假",
                now: now.addingTimeInterval(7)
            )
            try check(wm.activeThread?.lastAnsweredBlocker == nil,
                      "recordTurn(.completed) must clear lastAnsweredBlocker")

            // Also verify `.stopped` clears lastAnsweredBlocker
            wm.recordTurn(
                goal: "帮我在飞书提交请假申请",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .question,
                outcome: "请问请年假还是事假？",
                lastThought: "",
                inAppEffects: 1,
                rawUtterance: "帮我在飞书提交请假申请",
                now: now.addingTimeInterval(8)
            )
            _ = wm.routeUtterance(
                "事假",
                busy: false,
                apps: [feishuApp],
                frontAppBundle: feishuApp.id,
                frontAppName: feishuApp.name,
                preclassifiedMode: .confirmContinue,
                isEphemeral: false,
                now: now.addingTimeInterval(9)
            )
            try check(wm.activeThread?.lastAnsweredBlocker != nil, "captured before .stopped check")
            wm.recordTurn(
                goal: "事假",
                appName: feishuApp.name,
                appBundle: feishuApp.id,
                delivered: [],
                state: .stopped,
                outcome: "已停止",
                lastThought: "",
                inAppEffects: 0,
                rawUtterance: "事假",
                now: now.addingTimeInterval(10)
            )
            try check(wm.activeThread?.lastAnsweredBlocker == nil,
                      "recordTurn(.stopped) must clear lastAnsweredBlocker")
        }

        // 4C. LiveTaskState.continuing(..., attachAwaitingUser: true) + begin preserves unrelated paused suspended checkpoint
        do {
            var state = LiveTaskState()
            let feishuApp = AppTarget(id: "com.electron.lark", name: "飞书", path: URL(fileURLWithPath: "/Applications/Lark.app"), localNames: ["Lark"])
            let notesApp = AppTarget(id: "com.apple.Notes", name: "备忘录", path: URL(fileURLWithPath: "/System/Applications/Notes.app"), localNames: ["Notes"])

            // Create and pause an unrelated Task A (becomes suspended)
            let reqA = LiveRequest(
                epoch: 1,
                utterance: "在备忘录整理会议纪要",
                decision: LiveDecision(kind: .delegate, text: "在备忘录整理会议纪要", relation: .new),
                callID: nil,
                anchor: .init()
            )
            state.begin(reqA, target: notesApp, complex: false)
            state.pause()
            state.finish(owner: reqA.id, state: .stopped, result: "已暂停", steps: 1)
            try check(state.current?.phase == .paused, "Task A must be paused")

            // Start Task B (moves paused Task A into `suspended`), finish Task B with `.question` -> `.awaitingUser`
            let handoffB = TaskHandoffState(
                sourceTaskIDs: [reqA.id],
                queuedAfterTaskID: reqA.id,
                sourceAppBundle: notesApp.id,
                sourceAppName: notesApp.name,
                targetAppBundle: feishuApp.id,
                targetAppName: feishuApp.name,
                memoSummary: "飞书请假表已打开",
                reversiblePrepReady: true
            )
            let reqB = LiveRequest(
                epoch: 2,
                utterance: "帮我在飞书请假",
                decision: LiveDecision(kind: .delegate, text: "帮我在飞书请假", relation: .new),
                callID: nil,
                anchor: .init()
            )
            state.begin(reqB, target: feishuApp, complex: false, handoffState: handoffB)
            state.finish(owner: reqB.id, state: .question, result: "请问请年假还是事假？", steps: 2, handoffState: handoffB)
            try check(state.current?.phase == .awaitingUser && state.suspended?.id == reqA.id,
                      "Task B must be awaitingUser while Task A remains suspended")

            // Incoming reply with relation == nil:
            // attachAwaitingUser: false must NOT attach resumeFrom
            let rawReply = LiveRequest(
                epoch: 3,
                utterance: "试驾。",
                decision: LiveDecision(kind: .delegate, text: "试驾。", relation: nil),
                callID: nil,
                anchor: .init()
            )
            let notAttached = state.continuing(rawReply, attachAwaitingUser: false)
            try check(notAttached.resumeFrom == nil,
                      "continuing(attachAwaitingUser: false) must remain strictly .followUp-only")

            // attachAwaitingUser: true MUST attach Task B as resumeFrom
            let attached = state.continuing(rawReply, attachAwaitingUser: true)
            try check(attached.resumeFrom?.id == reqB.id,
                      "continuing(attachAwaitingUser: true) must attach .awaitingUser checkpoint")

            // begin(attached) must preserve unrelated paused `suspended` (Task A) and inherit handoff via forFollowUpInheritance()
            state.begin(attached, target: feishuApp, complex: false)
            try check(state.suspended?.id == reqA.id && state.suspended?.phase == .paused,
                      "begin() continuing awaitingUser must preserve unrelated paused suspended checkpoint Task A")
            try check(state.current?.handoffState?.memoSummary == "飞书请假表已打开" &&
                      state.current?.handoffState?.queuedAfterTaskID == nil &&
                      state.current?.handoffState?.reversiblePrepReady == false,
                      "begin() continuing awaitingUser must inherit handoffState via forFollowUpInheritance()")
        }
    }

    // MARK: - Pillar 5: hasExplicitSequentialQueueLead & Mid-Run Preemption Helpers

    private static func test5SequentialQueueLeadAndMidRunPreemptionHelpers() throws {
        let queuedPhrases = [
            "然后帮我打开备忘录",
            "好的，然后帮我打开备忘录",
            "顺便查天气",
            "接着发给张三",
            "待会帮我关掉浏览器",
            "等会再发",
            "等会儿提醒我开会",
            "等下载完成之后帮我打开",
            "一会儿帮我看看邮件",
            "完了之后保存一下",
            "弄完后打开日历"
        ]
        for phrase in queuedPhrases {
            try check(Session.hasExplicitSequentialQueueLead(phrase),
                      "hasExplicitSequentialQueueLead must return true for '\(phrase)'")
        }

        let nonQueuedPhrases = [
            "我要请假的内容是事假。",
            "这个网页讲的是什么？",
            "等会，别发了！",
            "别点那个，点左边",
            "换成事假",
            "你在干嘛？",
            "不对，是明天下午"
        ]
        for phrase in nonQueuedPhrases {
            try check(!Session.hasExplicitSequentialQueueLead(phrase),
                      "hasExplicitSequentialQueueLead must return false for '\(phrase)'")
        }

        // Verify mid-run preemption helper alignment & stall snapshot threshold parity
        try check(BusyInterruptionRouter.isUrgentSteerIntent("换成事假"),
                  "BusyInterruptionRouter must classify '换成事假' as urgent steer")
        try check(BusyInterruptionRouter.isUrgentSteerIntent("点错了"),
                  "BusyInterruptionRouter must classify '点错了' as urgent steer")
        try check(BusyInterruptionRouter.isUrgentSteerIntent("不对 我要请事假"),
                  "BusyInterruptionRouter must classify '不对 我要请事假' as urgent steer")
        try check(!BusyInterruptionRouter.isUrgentSteerIntent("不要太快行不行？"),
                  "BusyInterruptionRouter must reject question '不要太快行不行？'")
        try check(SpeechSteering.isCorrectionIntent("不对，我要请事假"),
                  "SpeechSteering must classify correction phrase cleanly")
        try check(LiveSpeechContinuity.isVisualVerificationQuestion("这个网页写了什么？", apps: []),
                  "LiveSpeechContinuity must classify visual verification question cleanly")

        var snap = Session.ActiveRunStallSnapshot.idle
        snap.distinctPrepStreak = 5
        try check(!snap.isStalledOrLooping, "5-step formatting must NOT mark ActiveRunStallSnapshot as stalled")
        snap.sameStripPrepStreak = 6
        try check(snap.isStalledOrLooping, "sameStripPrepStreak == 6 must mark ActiveRunStallSnapshot as stalled")
        snap = .idle
        snap.distinctPrepStreak = 7
        try check(snap.isStalledOrLooping, "distinctPrepStreak == 7 must mark ActiveRunStallSnapshot as stalled")

        let navObs = try makeObservation(pid: 7001, windowID: 909, windowTitle: "Tab - Chrome", seed: 77)
        let navPt = CGPoint(x: 520, y: 84)
        let navUnit = UnitPoint(navPt, in: navObs.bounds)
        let navClick = Action(kind: .click, x: navUnit.x, y: navUnit.y)
        try check(
            Session.isNavigationChromePrepClick(action: navClick, point: navPt, hitRole: "AXGroup", in: navObs, evidence: .target),
            "isNavigationChromePrepClick must classify top-strip .target tab clicks as navigation chrome"
        )
        try check(
            !Session.isNavigationChromePrepClick(action: navClick, point: navPt, hitRole: "AXGroup", in: navObs, evidence: .window),
            "isNavigationChromePrepClick must exclude .window evidence"
        )
        try check(
            !Session.isNavigationChromePrepClick(action: navClick, point: navPt, hitRole: "AXGroup", in: navObs, evidence: .output),
            "isNavigationChromePrepClick must exclude .output evidence"
        )
    }
}
