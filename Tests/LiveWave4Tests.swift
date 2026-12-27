import CoreGraphics
import Foundation
import Network

/// Wave 4 (v0.6.3) offline & loopback acceptance suite:
/// 1. `LocalPCMOnsetTracker` 2-frame impulse debounce, 300ms silence reset, edge timestamps & robust `computeRMS`
/// 2. `VoiceOnsetSceneTimeline` real `CGImage` `recordSample` state machine, 2nd-frame settled refresh, frozen
///    `referenceLuma` slow-drift capture, out-of-order rejection, cancellation/generation guards, ring cap & 3-tier adaptive cadence
/// 3. `VoiceOnsetSceneTimeline.buildWindow` exact `[-2, -1, ★0, +1, +2]` alignment, post-transition exact containment,
///    live-frame onset (`anchorIndex == -1`), `+120ms` fallback, `10s` lookback, `<400ms` post-action preservation,
///    `UInt64.max` saturating arithmetic, dynamic legend, and static-screen zero-overhead
/// 4. Strict privacy & isolation enforcement (screen lock purge, `IsSecureEventInputEnabled`, credential vault purge,
///    `ax.secure`, `limitedSharing`, `AppTarget.blocked`, `isIsolatedUnderlay`, same-PID cross-window & `windowID==0` rejection)
/// 5. `SharedVisionKVSession` + `ModelClient.planStreamingWithReply` loopback on BOTH `/chat/completions` and `/responses`
///    verifying exact interleaved part ordering, base64 byte identity, 100% byte-identical Message 0 / instructions,
///    zero committed images, and `incrementalKVContext` retention of BOTH Step-1 directives and temporal headers
enum LiveWave4Tests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave4Tests failed: \(msg)") }
    }

    private static func makePatternImage(width: Int = 128, height: Int = 80, r: UInt8, g: UInt8, b: UInt8) -> CGImage {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let delta = ((x / 8 + y / 8) % 2 == 0) ? 14 : -14
                px[i] = UInt8(max(0, min(255, Int(r) + delta)))
                px[i + 1] = UInt8(max(0, min(255, Int(g) + delta)))
                px[i + 2] = UInt8(max(0, min(255, Int(b) + delta)))
                px[i + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(px) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func makeObs(
        pid: pid_t = 42,
        windowID: CGWindowID = 700,
        bundle: String = "com.test.slideshow",
        lumaByte: UInt8 = 240,
        secure: Bool = false,
        limitedSharing: Bool = false,
        isolatedUnderlay: Bool = false
    ) throws -> Observation {
        let img = makePatternImage(width: 128, height: 80, r: lumaByte, g: lumaByte, b: lumaByte)
        return Observation(
            pid: pid,
            bundle: bundle,
            name: "Slideshow",
            windowID: windowID,
            bounds: CGRect(x: 0, y: 0, width: 1280, height: 800),
            ax: AXContext(
                windowTitle: "Deck",
                windowFrame: CGRect(x: 0, y: 0, width: 1280, height: 800),
                items: [],
                focusedRole: "AXGroup",
                secure: secure,
                focusedFrame: nil
            ),
            picture: try Picture(img),
            captured: Date(),
            limitedSharing: limitedSharing,
            isDesktop: true,
            isIsolatedUnderlay: isolatedUnderlay
        )
    }

    private final class LoopbackServer: @unchecked Sendable {
        struct Captured {
            let path: String
            let bodyJSON: [String: Any]
        }
        struct Response {
            let status: Int
            let contentType: String
            let body: Data
        }
        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.wave4.loopback")
        private let lock = NSLock()
        private let handler: @Sendable (Int, Captured) -> Response
        private var _requests = [Captured]()
        private(set) var port: UInt16 = 0
        var baseURL: String { "http://127.0.0.1:\(port)/v1" }
        var requests: [Captured] { lock.withLock { _requests } }

        init(_ handler: @escaping @Sendable (Int, Captured) -> Response) throws {
            self.handler = handler
            let l = try NWListener(using: .tcp, on: .any)
            self.listener = l
            let ready = DispatchSemaphore(value: 0)
            l.stateUpdateHandler = { st in
                if case .ready = st { ready.signal() }
                if case .failed = st { ready.signal() }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.start(queue: queue)
            guard ready.wait(timeout: .now() + .seconds(5)) == .success, let p = l.port?.rawValue else {
                l.cancel()
                throw DiveError("Wave4 LoopbackServer failed to start")
            }
            self.port = p
        }

        func close() { listener.cancel() }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            var buf = Data()
            func pump() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, _ in
                    guard let self else { conn.cancel(); return }
                    if let data { buf.append(data) }
                    if let sep = buf.range(of: Data("\r\n\r\n".utf8)) {
                        let head = String(data: buf[..<sep.lowerBound], encoding: .utf8) ?? ""
                        let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
                        let reqPath = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                        let cl = head.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") })
                            .flatMap { Int($0.split(separator: ":").dropFirst().joined().trimmingCharacters(in: .whitespaces)) } ?? 0
                        let bodyStart = sep.upperBound
                        if buf.count >= bodyStart + cl || isDone {
                            let body = Data(buf[bodyStart..<min(buf.count, bodyStart + cl)])
                            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                            let cap = Captured(path: reqPath, bodyJSON: json)
                            let idx = self.lock.withLock { () -> Int in
                                let i = self._requests.count
                                self._requests.append(cap)
                                return i
                            }
                            let res = self.handler(idx, cap)
                            let hdr = "HTTP/1.1 \(res.status) OK\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(res.body.count)\r\nConnection: close\r\n\r\n"
                            var out = Data(hdr.utf8)
                            out.append(res.body)
                            conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    if isDone { conn.cancel(); return }
                    pump()
                }
            }
            pump()
        }
    }

    @MainActor
    static func run() async throws {
        try testLocalPCMOnsetTracker()
        try testTimelineDeduplicationRefreshAndCGImageStateMachine()
        try testTemporalWindowAlignmentEdgeCasesAndIsolation()
        try testPrivacyAndSecurityGuards()
        try testDeepSeekV4MultimodalRouting()
        try await testSharedKVAndLoopbackLabels()
        print("PASS LiveWave4Tests (v0.6.3 voice-onset timeline, PCM onset tracker, privacy & KV loopback)")
    }

    private static func testLocalPCMOnsetTracker() throws {
        var tracker = LocalPCMOnsetTracker()
        let sec: UInt64 = 1_000_000_000

        // Quiet noise never triggers
        try check(tracker.process(rms: 0.002, uptimeNs: 1 * sec) == nil, "quiet noise must not trigger")
        try check(tracker.process(rms: 0.0119, uptimeNs: 2 * sec) == nil, "below threshold must not trigger")
        try check(!tracker.isSpeaking && tracker.lastOnsetTicks == nil, "idle state before speech")

        // Single-buffer impulse (mouse click / cough) does NOT latch speaking
        try check(tracker.process(rms: 0.04, uptimeNs: 2 * sec + 500_000_000) == nil, "single impulse must not trigger")
        try check(tracker.process(rms: 0.002, uptimeNs: 2 * sec + 521_000_000) == nil, "quiet after impulse resets pending counter")
        try check(!tracker.isSpeaking && tracker.lastOnsetTicks == nil, "impulse rejected cleanly")

        // 2 consecutive loud buffers emit exact FIRST candidate buffer's timestamp
        let firstVoiceTick = 3 * sec + 250_000_000
        try check(tracker.process(rms: 0.015, uptimeNs: firstVoiceTick) == nil, "1st voice buffer buffered")
        let onset1 = tracker.process(rms: 0.018, uptimeNs: firstVoiceTick + 21_000_000)
        try check(onset1 == firstVoiceTick && tracker.isSpeaking, "2nd consecutive frame emits 1st frame exact onset")
        try check(tracker.process(rms: 0.025, uptimeNs: firstVoiceTick + 42_000_000) == nil, "continued speech does not re-emit")

        // Brief dip (<300ms) preserves speaking state
        try check(tracker.process(rms: 0.001, uptimeNs: 3 * sec + 400_000_000) == nil, "dip start")
        try check(tracker.process(rms: 0.001, uptimeNs: 3 * sec + 600_000_000) == nil, "200ms dip < 300ms")
        try check(tracker.isSpeaking, "still speaking after 200ms dip")
        try check(tracker.process(rms: 0.018, uptimeNs: 3 * sec + 650_000_000) == nil, "resumed speech within same utterance")

        // Sustained silence (>=300ms) resets speaking state so next utterance gets fresh onset
        try check(tracker.process(rms: 0.001, uptimeNs: 4 * sec) == nil, "silence start")
        try check(tracker.process(rms: 0.001, uptimeNs: 4 * sec + 310_000_000) == nil, "silence reset at 310ms")
        try check(!tracker.isSpeaking, "speaking reset after 310ms silence")

        let secondVoiceTick = 5 * sec
        try check(tracker.process(rms: 0.020, uptimeNs: secondVoiceTick) == nil, "2nd utterance frame 1")
        let onset2 = tracker.process(rms: 0.022, uptimeNs: secondVoiceTick + 21_000_000)
        try check(onset2 == secondVoiceTick && tracker.lastOnsetTicks == secondVoiceTick, "second utterance emits fresh onset")

        // Invalid inputs & reset
        try check(tracker.process(rms: .nan, uptimeNs: 6 * sec) == nil, "NaN ignored")
        try check(tracker.process(rms: -0.5, uptimeNs: 6 * sec) == nil, "negative RMS ignored")
        tracker.reset(clearLastOnset: true)
        try check(!tracker.isSpeaking && tracker.lastOnsetTicks == nil, "reset clears state and lastOnset")

        // computeRMS edge cases: varying amplitudes, stride > count, count == 0, NaN/Inf filtering
        let mixed: [Float] = [0.0, 9.0, 9.0, 9.0, 0.6, 9.0, 9.0, 9.0, 0.8, 9.0, 9.0, 9.0, .nan, 0.0, 0.0, 0.0, .infinity]
        // Stride 4 visits indices 0 (0.0), 4 (0.6), 8 (0.8), 12 (NaN skipped), 16 (Inf skipped) -> sqrt((0+0.36+0.64)/3) = sqrt(1/3)
        let mixedRMS = mixed.withUnsafeBufferPointer {
            LocalPCMOnsetTracker.computeRMS(samples: $0.baseAddress!, count: $0.count, stride: 4)
        }
        try check(abs(mixedRMS - sqrt(1.0 / 3.0)) < 1e-5, "computeRMS accurately strides and skips NaN/Inf")

        let shortBuf: [Float] = [0.4, 0.9]
        let shortRMS = shortBuf.withUnsafeBufferPointer {
            LocalPCMOnsetTracker.computeRMS(samples: $0.baseAddress!, count: $0.count, stride: 8)
        }
        try check(abs(shortRMS - 0.4) < 1e-6, "computeRMS handles stride > count")
        let emptyRMS = shortBuf.withUnsafeBufferPointer {
            LocalPCMOnsetTracker.computeRMS(samples: $0.baseAddress!, count: 0, stride: 4)
        }
        try check(emptyRMS == 0, "computeRMS returns 0 when count == 0")
    }

    private static func testTimelineDeduplicationRefreshAndCGImageStateMachine() throws {
        let timeline = VoiceOnsetSceneTimeline(
            maxScenes: 6,
            sceneChangeThreshold: 0.065,
            isScreenLocked: { false },
            isSecureInput: { false }
        )
        let sec: UInt64 = 1_000_000_000

        // 1. Real CGImage recordSample state machine: encodeNew -> encodeRefreshSecondFrame -> extendOnly
        let cg1 = makePatternImage(width: 128, height: 80, r: 40, g: 40, b: 40)
        let cg2 = makePatternImage(width: 128, height: 80, r: 42, g: 42, b: 42)
        let cg3 = makePatternImage(width: 128, height: 80, r: 44, g: 44, b: 44)
        let luma1 = try Picture.luma(cg1, width: 320, height: 200)
        let luma2 = try Picture.luma(cg2, width: 320, height: 200)
        let luma3 = try Picture.luma(cg3, width: 320, height: 200)

        let gen = timeline.currentGeneration
        let added1 = timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: luma1, image: cg1, ticks: 10 * sec, expectedGeneration: gen)
        try check(added1 && timeline.count == 1, "CGImage frame 1 creates slice 1")
        let jpegAfter1 = timeline.allScenes[0].jpegData

        let added2 = timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: luma2, image: cg2, ticks: 10 * sec + 110_000_000, expectedGeneration: gen)
        try check(!added2 && timeline.count == 1 && timeline.allScenes[0].frameCount == 2, "CGImage frame 2 refreshes settled JPEG")
        let jpegAfter2 = timeline.allScenes[0].jpegData
        try check(!jpegAfter2.isEmpty && jpegAfter2 != jpegAfter1, "frame 2 actually re-encoded distinct settled JPEG")

        let added3 = timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: luma3, image: cg3, ticks: 10 * sec + 500_000_000, expectedGeneration: gen)
        try check(!added3 && timeline.allScenes[0].frameCount == 3 && timeline.allScenes[0].jpegData == jpegAfter2, "frame 3 extends only without re-encoding JPEG")

        // 2. Slow crossfade drift detection via frozen referenceLuma (3% steps eventually cross 6.5% vs referenceLuma!)
        var stepLumaVal: UInt8 = 48
        var crossed = false
        for stepIdx in 1...6 {
            stepLumaVal &+= 6 // ~2.4% per tick; cumulatively >6.5% by tick 3
            let cgDrift = makePatternImage(width: 128, height: 80, r: stepLumaVal, g: stepLumaVal, b: stepLumaVal)
            let lDrift = try Picture.luma(cgDrift, width: 320, height: 200)
            if timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: lDrift, image: cgDrift, ticks: 11 * sec + UInt64(stepIdx) * 110_000_000) {
                crossed = true
                break
            }
        }
        try check(crossed && timeline.count == 2, "frozen referenceLuma detects gradual crossfade drift past 6.5%")

        // 3. Stale out-of-order ticks, wrong generation, and cancelled callback are strictly rejected
        let cgNew = makePatternImage(width: 128, height: 80, r: 210, g: 210, b: 210)
        let lNew = try Picture.luma(cgNew, width: 320, height: 200)
        try check(!timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: lNew, image: cgNew, ticks: 9 * sec), "out-of-order older ticks rejected")
        try check(!timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: lNew, image: cgNew, ticks: 13 * sec, expectedGeneration: gen &+ 99), "mismatched generation rejected")
        try check(!timeline.recordSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: lNew, image: cgNew, ticks: 13 * sec, isCancelled: { true }), "cancelled sampler sample rejected")
        try check(timeline.count == 2, "rejected samples did not mutate timeline")

        // 4. estimatedMemoryBytes includes jpeg + referenceLuma + lastLuma
        let slice0 = timeline.allScenes[0]
        try check(timeline.estimatedMemoryBytes >= slice0.jpegData.count + slice0.referenceLuma.count + slice0.lastLuma.count,
                  "estimatedMemoryBytes accounts for both JPEG and luma buffers")

        // 5. 3-tier progressive adaptive cadence: 110ms -> 280ms -> 650ms
        let changeT = timeline.lastSceneChangeTicks
        try check(timeline.recommendedSampleIntervalMs(nowTicks: changeT + 1 * sec) == 110, "110ms within 4s of scene change")
        try check(timeline.recommendedSampleIntervalMs(nowTicks: changeT + 8 * sec) == 280, "280ms between 4s..15s stillness")
        try check(timeline.recommendedSampleIntervalMs(nowTicks: changeT + 20 * sec) == 650, "650ms prolonged quiet backoff >= 15s")
        timeline.noteVoiceActivity(ticks: changeT + 20 * sec)
        try check(timeline.recommendedSampleIntervalMs(nowTicks: changeT + 22 * sec) == 110, "110ms immediately on voice activity")

        // 6. Ring buffer cap enforcement (maxScenes = 6)
        for i in 0..<10 {
            let val = UInt8((i * 37) % 240)
            let luma = [UInt8](repeating: val, count: 64)
            _ = timeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.app", luma: luma, jpegData: Data("s\(i)".utf8), ticks: UInt64(40 + i) * sec)
        }
        try check(timeline.count == 6, "ring buffer strictly bounded at maxScenes=6")
    }

    private static func testTemporalWindowAlignmentEdgeCasesAndIsolation() throws {
        let timeline = VoiceOnsetSceneTimeline(
            isScreenLocked: { false },
            isSecureInput: { false }
        )
        let sec: UInt64 = 1_000_000_000

        // 1. Static single-scene screen => buildWindow MUST return nil (ZERO overhead!)
        let staticObs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 200)
        _ = timeline.record(observation: staticObs, ticks: 10 * sec)
        let staticPending = PendingVoiceWindow(
            onsetTicks: 10 * sec + 200_000_000,
            endTicks: 11 * sec,
            utterance: "点击确认",
            createdTicks: 11 * sec,
            pid: 42,
            windowID: 700,
            bundle: "com.test.slideshow"
        )
        try check(
            timeline.buildWindow(for: staticPending, currentFrame: staticObs, lastNonWaitActionTicks: nil, nowTicks: 11 * sec + 100_000_000) == nil,
            "static single-scene screen produces nil temporal window (zero overhead)"
        )

        // 2. Dynamic 6-slide sequence + current picker grid (7th scene)
        timeline.reset()
        let slideLumas: [UInt8] = [10, 50, 90, 130, 170, 210]
        for (idx, lv) in slideLumas.enumerated() {
            let obs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: lv)
            let t0 = UInt64(20 + idx * 2) * sec
            let t1 = t0 + 1_500_000_000
            _ = timeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: obs.picture.sample, jpegData: Data("slide-\(idx)".utf8), ticks: t0)
            _ = timeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: obs.picture.sample, jpegData: Data("slide-\(idx)-settled".utf8), ticks: t1)
        }
        let gridObs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 250)
        _ = timeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: gridObs.picture.sample, jpegData: Data("grid-live".utf8), ticks: 32 * sec)

        // 2a. User spoke during slide #3 (t=26.0s..28.0s, onset=26.6s)
        let pending = PendingVoiceWindow(
            onsetTicks: 26 * sec + 600_000_000,
            endTicks: 28 * sec,
            utterance: "刚才那个，保存上一个",
            createdTicks: 28 * sec,
            pid: 42,
            windowID: 700,
            bundle: "com.test.slideshow"
        )
        let win = timeline.buildWindow(for: pending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000)
        try check(win != nil, "dynamic sequence builds temporal window")
        guard let win else { return }
        try check(win.images.count == 5 && win.sceneOffsets == [-2, -1, 0, 1, 2] && win.anchorIndex == 2,
                  "centered window attaches 5 scenes [-2, -1, 0, +1, +2]")
        try check(win.images[0] == Data("slide-1-settled".utf8) &&
                  win.images[2] == Data("slide-3-settled".utf8) &&
                  win.images[4] == Data("slide-5-settled".utf8),
                  "images map strictly to slides 1..5 excluding live grid")
        try check(win.labels[1].contains("偏移 -1（上一画面") &&
                  win.labels[2].contains("★ 偏移 0（用户开口瞬间") &&
                  win.labels[3].contains("偏移 +1（下一画面"),
                  "labels include exact Chinese relative offset tags")

        // 2b. Onset 60ms AFTER transition into slide #3 (t=26.06s, while slide #2.tEnd == 26.00s):
        // exact half-open matching MUST anchor slide #3, NOT slide #2!
        let postTransitionPending = PendingVoiceWindow(
            onsetTicks: 26 * sec + 60_000_000,
            endTicks: 27 * sec,
            utterance: "这个",
            createdTicks: 27 * sec,
            pid: 42,
            windowID: 700,
            bundle: "com.test.slideshow"
        )
        let ptWin = timeline.buildWindow(for: postTransitionPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000)
        try check(ptWin?.images[ptWin!.anchorIndex] == Data("slide-3-settled".utf8),
                  "onset 60ms after transition anchors new slide #3, not prior slide #2")

        // 2c. Onset AFTER live grid appeared (t=32.3s): live frame is ★0, so slide #5 is Offset -1 and slide #4 is Offset -2!
        let liveOnsetPending = PendingVoiceWindow(
            onsetTicks: 32 * sec + 300_000_000,
            endTicks: 33 * sec,
            utterance: "选上一个",
            createdTicks: 33 * sec,
            pid: 42,
            windowID: 700,
            bundle: "com.test.slideshow"
        )
        let liveWin = timeline.buildWindow(for: liveOnsetPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 33 * sec + 100_000_000)
        try check(liveWin != nil && liveWin!.anchorIndex == -1 && liveWin!.sceneOffsets == [-2, -1],
                  "onset on live currentFrame anchors virtual ★0 at live frame with past offsets [-2, -1]")
        try check(liveWin!.images.last == Data("slide-5-settled".utf8) && liveWin!.promptHeader.contains("★0=当前最新画面"),
                  "most recent past slide labeled -1 and header notes live ★0")

        // 2d. Dynamic legend check: when only 1 past scene exists, header must NOT falsely mention -2 or +2
        let onePastTimeline = VoiceOnsetSceneTimeline(isScreenLocked: { false }, isSecureInput: { false })
        let obsA = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 30)
        _ = onePastTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: obsA.picture.sample, jpegData: Data("only-past".utf8), ticks: 10 * sec)
        let oneWin = onePastTimeline.buildWindow(
            for: PendingVoiceWindow(onsetTicks: 10 * sec + 100_000_000, endTicks: 11 * sec, utterance: "点那个", createdTicks: 11 * sec, pid: 42, windowID: 700, bundle: "com.test.slideshow"),
            currentFrame: gridObs,
            lastNonWaitActionTicks: nil,
            nowTicks: 11 * sec + 100_000_000
        )
        try check(oneWin != nil && oneWin!.images.count == 1 && !oneWin!.promptHeader.contains("-2") && !oneWin!.promptHeader.contains("+2"),
                  "promptHeader dynamically omits absent offsets")

        // 3. Fast post-action scene (<400ms render latency, stays visible for 2s) MUST be preserved while pre-action & <400ms flash are dropped!
        let fastTimeline = VoiceOnsetSceneTimeline(isScreenLocked: { false }, isSecureInput: { false })
        let lPre = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 20).picture.sample
        let lFlash = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 90).picture.sample
        let lReal = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 160).picture.sample
        _ = fastTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lPre, jpegData: Data("pre".utf8), ticks: 24 * sec)
        // Action at 25.00s; transient flash at 25.05s..25.15s (ends <= 25.40s -> dropped); real scene starts at 25.15s and stays till 27.5s -> KEPT!
        _ = fastTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lFlash, jpegData: Data("flash".utf8), ticks: 25 * sec + 50_000_000)
        _ = fastTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("real-fast".utf8), ticks: 25 * sec + 150_000_000)
        _ = fastTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("real-fast-settled".utf8), ticks: 27 * sec + 500_000_000)
        let fastPending = PendingVoiceWindow(onsetTicks: 26 * sec, endTicks: 27 * sec, utterance: "点这个", createdTicks: 27 * sec, pid: 42, windowID: 700, bundle: "com.test.slideshow")
        let fastWin = fastTimeline.buildWindow(for: fastPending, currentFrame: gridObs, lastNonWaitActionTicks: 25 * sec, nowTicks: 28 * sec)
        try check(fastWin != nil && fastWin!.images == [Data("real-fast-settled".utf8)],
                  "fast post-action scene (tStart=T+150ms, tEnd=T+2.5s) preserved while pre-action & <400ms flash dropped")

        // 4. 10s lookback floor eviction + nearest-prior (+120ms) fallback + UInt64.max saturating add safety
        let oldTimeline = VoiceOnsetSceneTimeline(isScreenLocked: { false }, isSecureInput: { false })
        _ = oldTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lPre, jpegData: Data("too-old".utf8), ticks: 10 * sec)
        // Transition to a different scene at 12s so "too-old" ended at 12s (< 24.91s - 10s = 14.91s) -> MUST be evicted!
        _ = oldTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lFlash, jpegData: Data("mid-ended-at-14s".utf8), ticks: 12 * sec)
        // Separate windowID break ends "mid" cleanly at 12s, or transition to "recent" at 25s (mid stays till 25s unless replaced at 14s).
        // Simulate a brief scene on another window or wait: replace mid at 14s by transitioning to another window, then back at 25s!
        _ = oldTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("recent".utf8), ticks: 25 * sec)
        let lookbackPending = PendingVoiceWindow(onsetTicks: 24 * sec + 910_000_000, endTicks: 26 * sec, utterance: "那个", createdTicks: 26 * sec, pid: 42, windowID: 700, bundle: "com.test.slideshow")
        let lbWin = oldTimeline.buildWindow(for: lookbackPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 26 * sec + 100_000_000)
        try check(lbWin != nil && !lbWin!.images.contains(Data("too-old".utf8)) && lbWin!.images.contains(Data("recent".utf8)),
                  "evicts >10s old scene (ended at 12s) and matches recent scene cleanly")

        // Dedicated +120ms nearest-prior fallback check: only scene starts at 25.00s, onset is 24.91s (+90ms within 120ms fallback, > 80ms direct tol)
        let fallbackTimeline = VoiceOnsetSceneTimeline(isScreenLocked: { false }, isSecureInput: { false })
        _ = fallbackTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("fallback-only".utf8), ticks: 25 * sec)
        let fbWin = fallbackTimeline.buildWindow(for: lookbackPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 26 * sec + 100_000_000)
        try check(fbWin != nil && fbWin!.images == [Data("fallback-only".utf8)], "+90ms onset matches via +120ms fallback")

        let nearMaxTimeline = VoiceOnsetSceneTimeline(isScreenLocked: { false }, isSecureInput: { false })
        let nearMax = UInt64.max - 50_000_000
        _ = nearMaxTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("near-max".utf8), ticks: nearMax - 2 * sec)
        _ = nearMaxTimeline.recordPreEncodedSample(pid: 42, windowID: 700, bundle: "com.test.slideshow", luma: lReal, jpegData: Data("near-max".utf8), ticks: nearMax)
        let nearMaxPending = PendingVoiceWindow(onsetTicks: nearMax - 10_000_000, endTicks: nearMax, utterance: "测试边界", createdTicks: nearMax, pid: 42, windowID: 700, bundle: "com.test.slideshow")
        let nmWin = nearMaxTimeline.buildWindow(for: nearMaxPending, currentFrame: gridObs, lastNonWaitActionTicks: nearMax - 5 * sec, nowTicks: nearMax)
        try check(nmWin != nil && nmWin!.images == [Data("near-max".utf8)], "UInt64.max saturating addition avoids wraparound overflow")

        // 5. Strict same-(pid, windowID) isolation (same PID different windowID & wildcard windowID==0 / pid==0 rejected!)
        let samePidOtherWin = try makeObs(pid: 42, windowID: 701, bundle: "com.test.slideshow", lumaByte: 250)
        try check(timeline.buildWindow(for: pending, currentFrame: samePidOtherWin, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000) == nil,
                  "same PID different windowID (e.g. Incognito vs normal tab) strictly isolated")
        let zeroWinPending = PendingVoiceWindow(onsetTicks: 26 * sec + 600_000_000, endTicks: 28 * sec, utterance: "x", createdTicks: 28 * sec, pid: 0, windowID: 0, bundle: "")
        try check(timeline.buildWindow(for: zeroWinPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000) == nil,
                  "zero pid/bundle wildcard pending window rejected")
        let zeroWinObs = try makeObs(pid: 42, windowID: 0, bundle: "com.test.slideshow", lumaByte: 250)
        try check(timeline.buildWindow(for: pending, currentFrame: zeroWinObs, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000) == nil,
                  "windowID == 0 observation rejected")

        // 6. TTL expiry (>22s), isolatedUnderlay & pending.windowID==0 strict checks
        try check(timeline.buildWindow(for: pending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 51 * sec) == nil,
                  "expired PendingVoiceWindow (>22s) returns nil")
        let underlayGrid = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 250, isolatedUnderlay: true)
        try check(timeline.buildWindow(for: pending, currentFrame: underlayGrid, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000) == nil,
                  "buildWindow rejects isIsolatedUnderlay window-crop observation")
        let zeroWinOnlyPending = PendingVoiceWindow(onsetTicks: 26 * sec + 600_000_000, endTicks: 28 * sec, utterance: "x", createdTicks: 28 * sec, pid: 42, windowID: 0, bundle: "com.test.slideshow")
        try check(timeline.buildWindow(for: zeroWinOnlyPending, currentFrame: gridObs, lastNonWaitActionTicks: nil, nowTicks: 32 * sec + 200_000_000) == nil,
                  "buildWindow rejects pending.windowID == 0")
    }

    private static func testPrivacyAndSecurityGuards() throws {
        final class MutableFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var flag: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let locked = MutableFlag()
        let secureInput = MutableFlag()
        let timeline = VoiceOnsetSceneTimeline(
            isScreenLocked: { locked.flag },
            isSecureInput: { secureInput.flag }
        )
        let sec: UInt64 = 1_000_000_000
        let obs1 = try makeObs(pid: 42, windowID: 700, bundle: "com.test.app", lumaByte: 30)
        let obs2 = try makeObs(pid: 42, windowID: 700, bundle: "com.test.app", lumaByte: 190)
        _ = timeline.record(observation: obs1, ticks: 10 * sec)
        try check(timeline.count == 1, "normal observation recorded")

        // Isolated underlay window-crop skipped
        let underlayObs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.app", lumaByte: 100, isolatedUnderlay: true)
        try check(!timeline.record(observation: underlayObs, ticks: 10 * sec + 500_000_000) && timeline.count == 1,
                  "isIsolatedUnderlay window crop skipped")

        // AppTarget.blocked ("com.aircue.mac", empty bundle) rejected
        let ownObs = try makeObs(pid: 42, windowID: 700, bundle: "com.aircue.mac", lumaByte: 120)
        let emptyBundleObs = try makeObs(pid: 42, windowID: 700, bundle: "", lumaByte: 130)
        try check(!timeline.record(observation: ownObs, ticks: 11 * sec) && timeline.count == 1, "AppTarget.blocked bundle rejected")
        try check(!timeline.record(observation: emptyBundleObs, ticks: 11 * sec) && timeline.count == 1, "empty bundle rejected")

        // Secure AX & limitedSharing rejected on BOTH record and buildWindow
        let secureObs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.app", lumaByte: 120, secure: true)
        let limitedObs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.app", lumaByte: 150, limitedSharing: true)
        let pending = PendingVoiceWindow(onsetTicks: 10 * sec, endTicks: 11 * sec, utterance: "点那个", createdTicks: 11 * sec, pid: 42, windowID: 700, bundle: "com.test.app")
        try check(!timeline.record(observation: secureObs, ticks: 11 * sec) && timeline.count == 1, "ax.secure never archived")
        try check(!timeline.record(observation: limitedObs, ticks: 11 * sec) && timeline.count == 1, "limitedSharing never archived")
        try check(timeline.buildWindow(for: pending, currentFrame: secureObs, lastNonWaitActionTicks: nil, nowTicks: 12 * sec) == nil, "ax.secure blocks buildWindow")
        try check(timeline.buildWindow(for: pending, currentFrame: limitedObs, lastNonWaitActionTicks: nil, nowTicks: 12 * sec) == nil, "limitedSharing blocks buildWindow")

        // IsSecureEventInputEnabled blocks recording AND buildWindow
        secureInput.flag = true
        try check(!timeline.record(observation: obs2, ticks: 12 * sec) && timeline.count == 1, "secure input blocks recording")
        try check(timeline.buildWindow(for: pending, currentFrame: obs2, lastNonWaitActionTicks: nil, nowTicks: 12 * sec) == nil, "secure input blocks buildWindow")
        secureInput.flag = false

        // Credential vault bundle purges existing RAM scenes on record, recordAsync (even when limitedSharing==true), AND buildWindow;
        // afterwards, per-iteration fresh probeGen resumes cleanly while stale pre-reset probeGen is rejected!
        let preVaultGen = timeline.currentGeneration
        let vaultObs = try makeObs(pid: 55, windowID: 701, bundle: "com.1password.1password", lumaByte: 80)
        try check(!timeline.record(observation: vaultObs, ticks: 13 * sec) && timeline.count == 0, "credential vault focus purges timeline RAM")
        try check(!timeline.record(observation: obs1, ticks: 13 * sec + 500_000_000, expectedGeneration: preVaultGen) && timeline.count == 0,
                  "stale pre-vault probeGen rejected after vault reset")
        let postVaultGen = timeline.currentGeneration
        try check(timeline.record(observation: obs1, ticks: 14 * sec, expectedGeneration: postVaultGen) && timeline.count == 1,
                  "fresh post-vault probeGen resumes recording cleanly")
        let vaultLimitedObs = try makeObs(pid: 55, windowID: 701, bundle: "com.1password.1password", lumaByte: 80, limitedSharing: true)
        timeline.recordAsync(observation: vaultLimitedObs, ticks: 14 * sec + 500_000_000)
        try check(timeline.count == 0, "recordAsync on vault bundle with limitedSharing==true immediately purges RAM")
        _ = timeline.record(observation: obs1, ticks: 14 * sec + 800_000_000)
        try check(timeline.buildWindow(for: pending, currentFrame: vaultObs, lastNonWaitActionTicks: nil, nowTicks: 15 * sec) == nil && timeline.count == 0,
                  "buildWindow on vault bundle purges timeline RAM")

        // Screen lock purges existing RAM scenes on BOTH record AND buildWindow
        _ = timeline.record(observation: obs1, ticks: 16 * sec)
        locked.flag = true
        try check(!timeline.record(observation: obs2, ticks: 17 * sec) && timeline.count == 0, "screen lock purges timeline RAM on record")
        locked.flag = false
        _ = timeline.record(observation: obs1, ticks: 18 * sec)
        locked.flag = true
        try check(timeline.buildWindow(for: pending, currentFrame: obs2, lastNonWaitActionTicks: nil, nowTicks: 19 * sec) == nil && timeline.count == 0,
                  "screen lock purges timeline RAM on buildWindow")
    }

    @MainActor
    private static func testDeepSeekV4MultimodalRouting() throws {
        // DeepSeek V4+ is natively multimodal vision; legacy V3/R1/Chat remain text-only
        try check(DiscoveredModel.classify("deepseek-v4.1-flash") == .vision, "deepseek-v4.1-flash classifies as .vision")
        try check(DiscoveredModel.classify("deepseek-v4.1-flash-1214") == .vision, "deepseek-v4.1-flash-1214 classifies as .vision")
        try check(DiscoveredModel.classify("deepseek-v4-pro") == .vision, "deepseek-v4-pro classifies as .vision")
        try check(DiscoveredModel.classify("deepseek-v3") == .textOnly, "legacy deepseek-v3 remains .textOnly")
        try check(DiscoveredModel.classify("deepseek-r1") == .textOnly, "legacy deepseek-r1 remains .textOnly")
        try check(DiscoveredModel.classify("deepseek-chat") == .textOnly, "legacy deepseek-chat remains .textOnly")

        // Verify Qwen3.8 Realtime WS + DeepSeek-V4.1-Flash (chat + imagePixels) routes cleanly with .keyboardSafe!
        let dsPreset = ProviderPreset(
            id: "volc-ds-v4",
            name: "Volces DeepSeek V4",
            baseURL: "https://ark.cn-beijing.volces.com/api/plan/v3",
            apiProtocol: .chat,
            model: "deepseek-v4.1-flash",
            useToolCalls: true,
            thinking: .off,
            capabilities: ProviderCapabilities(
                supportsToolCalls: true,
                thinkingParameterStyle: .thinkingObject,
                supportsVision: true,
                coordinateSpace: .imagePixels
            )
        )
        let wsPreset = ProviderPreset(
            id: "bailian-ws-qwen38",
            name: "Bailian Qwen 3.8 WS",
            baseURL: "https://ws-oqhnp6f6zytzcq63.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            useToolCalls: true,
            thinking: .off,
            groundingProviderID: "volc-ds-v4"
        )
        var prefs = Preferences()
        prefs.providers = [wsPreset, dsPreset]
        prefs.activeProviderID = wsPreset.id
        prefs.realtimeVoiceTransport = .realtimeWS
        prefs.allowWebRTCScreen = true
        prefs.dualBrainEnabled = false

        try check(LiveModelRouting.hasDedicatedGroundingVL(prefs), "DeepSeek-V4.1-Flash recognized as dedicated grounding VL")
        try check(SkydiveRealtimeCoordinator.resolvedDirectPolicy(prefs: prefs, guideMode: false) == .keyboardSafe,
                  "Qwen3.8 WS + DeepSeek-V4.1-Flash resolves to .keyboardSafe policy")
        let routing = LiveModelRouting(prefs, voiceCanSee: true)
        try check(routing.stages.first?.model == "deepseek-v4.1-flash", "Stage 0 routes to deepseek-v4.1-flash")
        try check(routing.stages.first?.apiProtocol == .chat, "Stage 0 preserves chat_completions protocol")
        try check(routing.stages.first?.activeProvider.capabilities.coordinateSpace == .imagePixels,
                  "Stage 0 preserves imagePixels coordinate space")
    }

    @MainActor
    private static func testSharedKVAndLoopbackLabels() async throws {
        let obs = try makeObs(pid: 42, windowID: 700, bundle: "com.test.slideshow", lumaByte: 220)
        let extra1 = Data("fake-jpeg-offset-minus-1".utf8)
        let extra2 = Data("fake-jpeg-offset-zero".utf8)
        let prevImg = Data("fake-jpeg-previous".utf8)
        let labels = [
            "【时间轴回溯 · 偏移 -1（上一画面，-1.5s..-0.1s）】",
            "【时间轴回溯 · ★ 偏移 0（用户开口瞬间，0.0s..+1.1s）】"
        ]
        let temporalHeader = "【开口瞬间时间轴关键帧回溯】针对用户语音「保存刚才那个」，附带 2 张历史变化画面（-1=上一画面 / ★0=开口瞬间）。"
        let visualOnlyNote = "当前未提供控件 id，请用整图坐标定位，不能使用 click_element。"

        // 1. Chat protocol loopback with SharedVisionKVSession
        let chatServer = try LoopbackServer { _, _ in
            let sse = """
            data: {"choices":[{"delta":{"content":"{\\"kind\\":\\"wait\\",\\"ms\\":300}"},"finish_reason":null}]}

            data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

            data: [DONE]

            """
            return .init(status: 200, contentType: "text/event-stream", body: Data(sse.utf8))
        }
        defer { chatServer.close() }

        var chatPrefs = Preferences()
        chatPrefs.activeProvider = ProviderPreset(
            id: "wave4-chat",
            name: "Wave4 Chat",
            baseURL: chatServer.baseURL,
            apiProtocol: .chat,
            model: "deepseek-v4.1-flash",
            useToolCalls: false,
            thinking: .off
        )
        let chatProvider = try Provider(chatPrefs, token: "sk-test-wave4")
        let kv = SharedVisionKVSession()
        let client = ModelClient()

        // Turn 1: with temporal extraImages + custom labels
        let res1 = try await client.planStreamingWithReply(
            provider: chatProvider,
            goal: "保存刚才那个",
            frame: obs,
            previousImage: nil,
            annotatedImage: nil,
            extraImages: [extra1, extra2],
            extraImageLabels: labels,
            kvSession: kv,
            ephemeral: false,
            allowMicroBatch: false,
            history: [visualOnlyNote, temporalHeader],
            apps: ["Slideshow"]
        ) { _ in }
        try check(res1.commands.count == 1, "chat turn 1 decoded command")
        kv.commitTurn(userText: res1.userPrompt, image: nil, previousImage: nil, assistantReply: res1.rawAssistantReply, stepTag: "step-1")
        try check(kv.attachedImageCount == 0, "committed KV turn stays image-free (extraImages strictly ephemeral)")

        // Turn 2: follow-up Step-1 KV turn (no execution prefix yet!) MUST retain BOTH visualOnlyNote AND temporalHeader!
        let res2 = try await client.planStreamingWithReply(
            provider: chatProvider,
            goal: "再选下一个",
            frame: obs,
            previousImage: nil,
            annotatedImage: nil,
            extraImages: [],
            extraImageLabels: [],
            kvSession: kv,
            ephemeral: false,
            allowMicroBatch: false,
            history: [visualOnlyNote, temporalHeader],
            apps: ["Slideshow"]
        ) { _ in }
        try check(res2.commands.count == 1, "chat turn 2 decoded command")

        let reqs = chatServer.requests
        try check(reqs.count == 2, "captured 2 chat requests")
        let msgs1 = reqs[0].bodyJSON["messages"] as? [[String: Any]] ?? []
        let msgs2 = reqs[1].bodyJSON["messages"] as? [[String: Any]] ?? []
        let sys1 = msgs1.first?["content"] as? String ?? ""
        let sys2 = msgs2.first?["content"] as? String ?? ""
        try check(!sys1.isEmpty && sys1 == sys2, "Chat Message 0 stays 100% byte-identical across temporal and normal turns")

        // Verify EXACT interleaved part ordering & exact base64 byte identity!
        let user1Parts = msgs1.last?["content"] as? [[String: Any]] ?? []
        try check(user1Parts.count == 7, "expected exact 7 interleaved parts [prompt, lbl0, img0, lbl1, img1, liveMarker, liveImg], got \(user1Parts.count)")
        try check((user1Parts[0]["type"] as? String) == "text", "part 0 is main prompt text")
        try check((user1Parts[1]["text"] as? String) == labels[0], "part 1 is exact label 0")
        try check(((user1Parts[2]["image_url"] as? [String: Any])?["url"] as? String) == "data:image/jpeg;base64," + extra1.base64EncodedString(), "part 2 is exact extra1 base64")
        try check((user1Parts[3]["text"] as? String) == labels[1], "part 3 is exact label 1")
        try check(((user1Parts[4]["image_url"] as? [String: Any])?["url"] as? String) == "data:image/jpeg;base64," + extra2.base64EncodedString(), "part 4 is exact extra2 base64")
        try check((user1Parts[5]["text"] as? String) == "【当前最新画面（请以此帧坐标为准）】", "part 5 is live marker")
        try check(((user1Parts[6]["image_url"] as? [String: Any])?["url"] as? String)?.hasPrefix("data:image/jpeg;base64,") == true, "part 6 is live frame image")

        // Verify Turn 2 committed turn has zero images AND incrementalKVContext retained BOTH visualOnlyNote & temporalHeader!
        let committedUser = msgs2[1]["content"] as? String
        try check(committedUser != nil, "committed turn 1 in KV prefix is compact text-only")
        let user2Parts = msgs2.last?["content"] as? [[String: Any]] ?? []
        let user2MainText = user2Parts.first?["text"] as? String ?? ""
        try check(user2MainText.contains(visualOnlyNote) && user2MainText.contains("【开口瞬间时间轴关键帧回溯】"),
                  "incrementalKVContext preserves Step-1 visualOnly guidance AND temporal header without truncation")

        // 2. 2-Turn `/responses` Streaming KV Loopback with previousImage + custom/fallback labels
        let respServer = try LoopbackServer { _, _ in
            let sse = """
            data: {"type":"response.output_text.delta","delta":"{\\"kind\\":\\"wait\\",\\"ms\\":250}"}

            data: {"type":"response.completed","response":{"status":"completed"}}

            """
            return .init(status: 200, contentType: "text/event-stream", body: Data(sse.utf8))
        }
        defer { respServer.close() }

        var respPrefs = Preferences()
        respPrefs.activeProvider = ProviderPreset(
            id: "wave4-resp",
            name: "Wave4 Responses",
            baseURL: respServer.baseURL,
            apiProtocol: .responses,
            model: "gpt-5",
            useToolCalls: false,
            thinking: .off
        )
        let respProvider = try Provider(respPrefs, token: "sk-test-wave4")
        let respKV = SharedVisionKVSession()
        let respTurn1 = try await client.planStreamingWithReply(
            provider: respProvider,
            goal: "点刚才那个",
            frame: obs,
            previousImage: prevImg,
            annotatedImage: nil,
            extraImages: [extra1, extra2],
            extraImageLabels: [labels[0]], // 2nd extra intentionally unlabeled -> tests fallback!
            kvSession: respKV,
            ephemeral: false,
            allowMicroBatch: false,
            history: [temporalHeader],
            apps: ["Slideshow"]
        ) { _ in }
        try check(respTurn1.commands.count == 1, "responses turn 1 decoded")
        respKV.commitTurn(userText: respTurn1.userPrompt, image: nil, previousImage: nil, assistantReply: respTurn1.rawAssistantReply, stepTag: "r-1")
        try check(respKV.attachedImageCount == 0, "responses KV commit remains image-free")

        let respTurn2 = try await client.planStreamingWithReply(
            provider: respProvider,
            goal: "点刚才那个",
            frame: obs,
            previousImage: nil,
            annotatedImage: nil,
            extraImages: [],
            extraImageLabels: [],
            kvSession: respKV,
            ephemeral: false,
            allowMicroBatch: false,
            history: ["第1步：Slideshow / wait · 等待中"],
            apps: ["Slideshow"]
        ) { _ in }
        try check(respTurn2.commands.count == 1, "responses turn 2 decoded")

        let respReqs = respServer.requests
        try check(respReqs.count == 2, "captured 2 responses requests")
        let inst1 = respReqs[0].bodyJSON["instructions"] as? String ?? ""
        let inst2 = respReqs[1].bodyJSON["instructions"] as? String ?? ""
        try check(!inst1.isEmpty && inst1 == inst2, "Responses instructions stay 100% byte-identical across turns")

        let r1Input = respReqs[0].bodyJSON["input"] as? [[String: Any]] ?? []
        let r1Parts = r1Input.last?["content"] as? [[String: Any]] ?? []
        // Expected: [prompt, lbl0, extra1, fallback#2, extra2, prevMarker, prevImg, liveMarker, liveImg] = 9 parts
        try check(r1Parts.count == 9, "expected exact 9 interleaved responses parts with previousImage, got \(r1Parts.count)")
        try check((r1Parts[1]["text"] as? String) == labels[0] &&
                  (r1Parts[2]["image_url"] as? String) == "data:image/jpeg;base64," + extra1.base64EncodedString() &&
                  (r1Parts[3]["text"] as? String) == "【回顾历史参考帧 #2】" &&
                  (r1Parts[4]["image_url"] as? String) == "data:image/jpeg;base64," + extra2.base64EncodedString() &&
                  (r1Parts[5]["text"] as? String) == "【上一帧画面（动作前对比）】" &&
                  (r1Parts[6]["image_url"] as? String) == "data:image/jpeg;base64," + prevImg.base64EncodedString() &&
                  (r1Parts[7]["text"] as? String) == "【当前最新画面（请以此帧坐标为准）】",
                  "responses interleaved ordering, custom label, fallback label, and base64 bytes all exact")
    }
}
