import ApplicationServices
import CoreGraphics
import Foundation

/// Wave 6C (Pillar 1 + Pillar 3) offline regression suite:
/// 1. Pillar 1: Rust Core single-key support (`W/S/Q/E/SHIFT+S/ArrowDown`), `hold_ms` bounds, dangerous chord blocks,
///    sanitized actionable validation errors, `Action.follow` parse & `.imagePixels` normalization.
/// 2. Pillar 3 (`VisualTargetTracker`): zero-idle lazy `TargetFrameBuffer`, `30×30pt` small moving button tracking,
///    dynamic pointer-centered tool occlusion calibration, 6-frame `frame.t -> now()` catch-up replay,
///    repetitive-row ambiguity fail-closed, 2-frame scene-cut loss fail-closed, and stall watchdog release.
/// 3. `InputExecutor` mock `VirtualInput` tests: held `move`, held `drag`, normal atomic `drag`/`stroke`/`onGlide`
///    0ms external release abort, `mouseUp` glide & dynamic button (right button), and `performKeyHold`
///    interruptible hold + `defer` `keyUp` unwind.
@MainActor enum LiveWave6CTrackerTests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave6CTrackerTests failed: \(msg)") }
    }

    private static let displayBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)

    // MARK: - Synthetic Frame Builder for Visual Tracker Tests

    private struct SyntheticScene {
        let width: Int
        let height: Int
        let bounds: CGRect
        var bytes: [UInt8]

        init(width: Int = 320, height: Int = 200, bounds: CGRect = CGRect(x: 0, y: 0, width: 640, height: 400), bg: (UInt8, UInt8, UInt8) = (28, 34, 44)) {
            self.width = width
            self.height = height
            self.bounds = bounds
            self.bytes = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let i = (y * width + x) * 4
                    // Subtle low-contrast gradient background
                    let grad = UInt8((x + y) % 12)
                    bytes[i] = UInt8(min(255, Int(bg.0) + Int(grad)))
                    bytes[i + 1] = UInt8(min(255, Int(bg.1) + Int(grad)))
                    bytes[i + 2] = UInt8(min(255, Int(bg.2) + Int(grad)))
                    bytes[i + 3] = 255
                }
            }
        }

        mutating func fillRect(x: Int, y: Int, w: Int, h: Int, r: UInt8, g: UInt8, b: UInt8) {
            let x0 = max(0, x)
            let y0 = max(0, y)
            let x1 = min(width, x + w)
            let y1 = min(height, y + h)
            guard x0 < x1, y0 < y1 else { return }
            for py in y0..<y1 {
                for px in x0..<x1 {
                    let i = (py * width + px) * 4
                    bytes[i] = r
                    bytes[i + 1] = g
                    bytes[i + 2] = b
                    bytes[i + 3] = 255
                }
            }
        }

        /// Draws a richly textured, asymmetric target badge centered at tracker pixel `(cx, cy)`.
        mutating func drawTargetBadge(cx: Int, cy: Int, w: Int, h: Int) {
            let x0 = cx - w / 2
            let y0 = cy - h / 2
            // Outer dark rim + vibrant orange body
            fillRect(x: x0 - 1, y: y0 - 1, w: w + 2, h: h + 2, r: 245, g: 245, b: 250)
            fillRect(x: x0, y: y0, w: w, h: h, r: 235, g: 92, b: 36)
            // Distinct asymmetric inner quadrants (teal top-left, navy bottom-right, gold stripe)
            fillRect(x: x0 + 2, y: y0 + 2, w: max(3, w / 3), h: max(3, h / 2 - 2), r: 32, g: 196, b: 224)
            fillRect(x: cx, y: cy, w: max(3, w / 2 - 2), h: max(3, h / 2 - 2), r: 24, g: 38, b: 140)
            fillRect(x: x0 + 3, y: cy - 1, w: max(4, w - 6), h: 3, r: 252, g: 218, b: 48)
        }

        /// Draws an identical high-contrast tile at `(cx, cy)` (used to test repetitive-row ambiguity).
        mutating func drawIdenticalTile(cx: Int, cy: Int, w: Int, h: Int) {
            let x0 = cx - w / 2
            let y0 = cy - h / 2
            fillRect(x: x0, y: y0, w: w, h: h, r: 220, g: 230, b: 240)
            fillRect(x: x0 + 3, y: y0 + 3, w: w - 6, h: max(3, h / 3), r: 42, g: 112, b: 232)
            fillRect(x: x0 + 3, y: cy + 2, w: max(4, w / 2), h: max(3, h / 4), r: 24, g: 48, b: 84)
        }

        /// Draws a compact bright pointer-centered tool handle overlay around `(px, py)`.
        mutating func drawPointerToolOverlay(px: Int, py: Int, radius: Int = 5) {
            fillRect(x: px - radius, y: py - radius, w: radius * 2 + 1, h: radius * 2 + 1, r: 255, g: 0, b: 255)
            fillRect(x: px - 2, y: py - 2, w: 5, h: 5, r: 255, g: 255, b: 255)
        }

        func makeTrackerFrame(timestamp: Double) -> TrackerFrame {
            TrackerFrame(width: width, height: height, bytes: bytes, timestamp: timestamp, frameBounds: bounds)
        }

        func makeCGImage() throws -> CGImage {
            guard let provider = CGDataProvider(data: Data(bytes) as CFData),
                  let cg = CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                  ) else {
                throw DiveError("LiveWave6CTrackerTests failed to create CGImage")
            }
            return cg
        }
    }

    // MARK: - Recorded Mock VirtualInput Helper

    private final class RecordedEvents: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [HIDEventPayload] = []

        func append(_ p: HIDEventPayload) {
            lock.withLock { items.append(p) }
        }

        var snapshot: [HIDEventPayload] {
            lock.withLock { items }
        }

        func clear() {
            lock.withLock { items.removeAll() }
        }
    }

    private static func makeMockExecutor(
        isolated: Bool = false
    ) -> (executor: InputExecutor, events: RecordedEvents, held: HeldInputState, virtualInput: VirtualInput) {
        let events = RecordedEvents()
        let held = HeldInputState()
        let pacing = ClickPacing(config: PacingConfig(clickQuietPeriodMs: 0, keyboardQuietPeriodMs: 0, pointerQuietPeriodMs: 0, textEventMilliseconds: 0))
        let vi = VirtualInput(
            cgPoster: { ev in
                if let payload = HIDEventPayload.from(event: ev) {
                    events.append(payload)
                }
                return true
            },
            transport: { payload in
                events.append(payload)
                return noErr
            }
        )
        let executor = InputExecutor(isolated: isolated, pacing: pacing, heldState: held, virtualInput: vi)
        return (executor, events, held, vi)
    }

    private static func makeObservation(bounds: CGRect = CGRect(x: 0, y: 0, width: 1280, height: 800)) throws -> Observation {
        var scene = SyntheticScene(width: 320, height: 200, bounds: bounds)
        scene.drawTargetBadge(cx: 160, cy: 100, w: 40, h: 30)
        let cg = try scene.makeCGImage()
        let ax = AXContext(
            windowTitle: "Canvas",
            windowFrame: bounds,
            items: [],
            focusedRole: "AXWindow",
            secure: false,
            focusedFrame: nil
        )
        return Observation(
            pid: 0,
            bundle: "com.example.canvas",
            name: "Canvas",
            windowID: 4001,
            bounds: bounds,
            ax: ax,
            picture: try Picture(cg),
            captured: Date(),
            isDesktop: true,
            windowBounds: bounds
        )
    }

    static func run() async throws {
        try testPillar1KeysHoldMsErrorsAndFollowParsing()
        try testTrackerZeroIdleLazyBuffer()
        try testTrackerSmall30x30MovingButton()
        try testTrackerDynamicPointerToolOcclusion()
        try testTrackerSixFrameCatchUp()
        try testTrackerRepetitiveRowAmbiguityFailClosed()
        try testTrackerTwoFrameSceneCutLossFailClosed()
        try testTrackerStallWatchdogReleasesHeldMouse()
        try testTrackerExactSizeLockVsDimensions1280Regression()
        try testTrackerHighOcclusionWideBrushAndSmallSprite()
        try testTrackerSceneCutAndHollowFrameDeletionFailClosed()
        try testTrackerEarlyEvictionAndWideBootstrapVelocityReset()
        try testControllerOwnerFencedWatchdogAndAlreadyHeldAdoption()
        try testReplyStreamFollowBoxBboxNormalization()
        try testDefaultStallThresholdAndRejectUnlockedMetrics()
        try await testExecutorNonTCCHeldPrimitivesMouseUpGlideAndZeroMsReleaseAbort()
        try await testExecutorPerformKeyHoldNormalAndCancelledUnwind()
        try await testExecutorPerformDragStrokeWhenTrusted()
        print("PASS LiveWave6CTrackerTests (Pillar 1 keys/hold_ms/dangerous-chords/actionable-errors/follow-parse+box/bbox+pixels; Pillar 3 exactSize geometry lock, zero-idle buffer, 30x30pt & 30x30px moving sprite, high-occlusion & wide-brush wings, scene-cut & hollow-frame Layer-B veto, early-eviction wide bootstrap velocity reset, 6-frame catch-up, ambiguity & scene-cut fail-closed, owner-fenced stall watchdog & already-held adoption; InputExecutor mock HID primitives)")
    }

    // MARK: - 1. Pillar 1: Keys, hold_ms, Dangerous Chords, Actionable Errors & Action.follow

    private static func testPillar1KeysHoldMsErrorsAndFollowParsing() throws {
        // Single keys & directional aliases
        for (raw, expected) in [
            ("W", ["W"]), ("S", ["S"]), ("Q", ["Q"]), ("E", ["E"]),
            ("ArrowDown", ["DOWN"]), ("ArrowUp", ["UP"]), ("ArrowLeft", ["LEFT"]), ("ArrowRight", ["RIGHT"]),
            ("SPACE", ["SPACE"]), ("0", ["0"]), ("9", ["9"])
        ] {
            let act = try Core.parse(#"{"kind":"key","keys":["\#(raw)"]}"#)
            try check(act.kind == .key && act.keys == expected, "single key '\(raw)' parsed as \(String(describing: act.keys))")
        }

        // Shift + key + hold_ms
        let shiftHold = try Core.parse(#"{"kind":"key","keys":["SHIFT","S"],"hold_ms":450}"#)
        try check(shiftHold.kind == .key && shiftHold.keys == ["SHIFT", "S"] && shiftHold.hold_ms == 450,
                  "SHIFT+S with hold_ms=450 parsed cleanly")
        try check(shiftHold.desc.contains("450ms"), "key desc mentions hold_ms: \(shiftHold.desc)")

        // hold_ms bounds rejected with actionable diagnostic
        for badMs in [10, 24, 2501, 9000] {
            var caughtMsg = ""
            do {
                _ = try Core.parse(#"{"kind":"key","keys":["W"],"hold_ms":\#(badMs)}"#)
            } catch {
                caughtMsg = error.localizedDescription
            }
            try check(caughtMsg.contains("hold_ms") && caughtMsg.contains("25..2500"),
                      "hold_ms=\(badMs) rejected with actionable bounds diagnostic: \(caughtMsg)")
        }

        // Dangerous chords MUST remain blocked with actionable error (CMD+W without hold_ms now auto-coerces to close(tab))
        for chord in [#"["CMD","Q"]"#, #"["CMD","SHIFT","W"]"#, #"["CMD","OPTION","ESC"]"#, #"["CMD","SHIFT","Q"]"#, #"["CMD","CTRL","Q"]"#, #"["CMD","TAB"]"#] {
            var caughtMsg = ""
            do {
                _ = try Core.parse(#"{"kind":"key","keys":\#(chord)}"#)
            } catch {
                caughtMsg = error.localizedDescription
            }
            try check(!caughtMsg.isEmpty && (caughtMsg.contains("close") || caughtMsg.contains("CMD+W")),
                      "dangerous chord \(chord) blocked with actionable message: \(caughtMsg)")
        }
        let coercedCmdW = try Core.parse(#"{"kind":"key","keys":["CMD","W"]}"#)
        try check(coercedCmdW.kind == .close && coercedCmdW.close_target == "tab" && coercedCmdW.closeTarget == .tab && coercedCmdW.app == nil,
                  "CMD+W auto-coerces to Action(kind: .close, close_target: \"tab\")")
        var caughtHeldCmdW = ""
        do {
            _ = try Core.parse(#"{"kind":"key","keys":["CMD","W"],"hold_ms":100}"#)
        } catch {
            caughtHeldCmdW = error.localizedDescription
        }
        try check(!caughtHeldCmdW.isEmpty, "CMD+W with hold_ms remains rejected")

        // Actionable errors for drag / stroke / follow / click
        do {
            _ = try Core.parse(#"{"kind":"drag","from":{"x":100,"y":100},"to":{"x":500,"y":500},"duration_ms":9000}"#)
            throw DiveError("expected drag duration_ms > 5000 rejection")
        } catch let err as ModelFormatError {
            try check(err.localizedDescription.contains("5000") && err.localizedDescription.contains("mouse_down"),
                      "drag duration error is actionable: \(err.localizedDescription)")
        }

        do {
            _ = try Core.parse(#"{"kind":"stroke","points":[{"x":200,"y":200},{"x":200,"y":200}]}"#)
            throw DiveError("expected zero-displacement stroke rejection")
        } catch let err as ModelFormatError {
            try check(err.localizedDescription.contains("有效位移"),
                      "stroke zero-displacement error is actionable: \(err.localizedDescription)")
        }

        // Action.follow parse (hold: true & hold: false) + validation
        let followHold = try Core.parse(#"{"kind":"follow","x":420,"y":310,"w":80,"h":60,"hold":true,"duration_ms":8000,"label":"红色小球"}"#)
        try check(
            followHold.kind == .follow && followHold.x == 420 && followHold.y == 310 &&
            followHold.w == 80 && followHold.h == 60 && followHold.hold == true &&
            followHold.duration_ms == 8000 && followHold.label == "红色小球" && followHold.symbol == "target",
            "follow hold=true parsed completely"
        )
        try check(followHold.desc.contains("持续跟随") && followHold.desc.contains("红色小球"), "follow desc formatted: \(followHold.desc)")

        let followHover = try Core.parse(#"{"kind":"follow","x":500,"y":500,"hold":false}"#)
        try check(followHover.kind == .follow && followHover.hold == false && followHover.desc.contains("悬停跟随"),
                  "follow hold=false parsed as hover follow")

        // follow validation failures
        for (json, expectedSubstr) in [
            (#"{"kind":"follow","x":1200,"y":500}"#, "0..1000"),
            (#"{"kind":"follow","x":500,"y":500,"w":4,"h":60}"#, "8..1000"),
            (#"{"kind":"follow","x":500,"y":500,"duration_ms":100}"#, "200..30000"),
            (#"{"kind":"follow","x":500,"y":500,"duration_ms":45000}"#, "200..30000")
        ] {
            var msg = ""
            do {
                _ = try Core.parse(json)
            } catch {
                msg = error.localizedDescription
            }
            try check(msg.contains(expectedSubstr), "follow invalid payload '\(json)' actionable diagnostic missing '\(expectedSubstr)': \(msg)")
        }

        // Action.follow pixel normalization (.imagePixels -> norm-1000)
        var pixelStream = ReplyStream(coordinateSpace: .imagePixels, imagePixelSize: CGSize(width: 1280, height: 800))
        let pixelPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"follow","x":640,"y":400,"w":128,"h":80,"hold":true,"label":"移动滑块"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try pixelStream.add(pixelPayload)
        let normFollow = try pixelStream.action()
        try check(
            normFollow.kind == .follow &&
            abs(Int(normFollow.x ?? 0) - 500) <= 1 &&
            abs(Int(normFollow.y ?? 0) - 500) <= 1 &&
            abs(Int(normFollow.w ?? 0) - 100) <= 1 &&
            abs(Int(normFollow.h ?? 0) - 100) <= 1,
            "Action.follow pixel coordinates normalized to norm-1000: x=\(String(describing: normFollow.x)), y=\(String(describing: normFollow.y)), w=\(String(describing: normFollow.w)), h=\(String(describing: normFollow.h))"
        )
    }

    // MARK: - 2. VisualTargetTracker: Zero-Idle Lazy Buffer

    private static func testTrackerZeroIdleLazyBuffer() throws {
        let buffer = TargetFrameBuffer()
        try check(!buffer.isArmed && buffer.count == 0 && buffer.totalBytes == 0, "fresh buffer disarmed with 0 bytes")

        let scene = SyntheticScene()
        let f1 = scene.makeTrackerFrame(timestamp: 1.0)
        try check(!buffer.push(f1) && buffer.count == 0 && buffer.totalBytes == 0,
                  "push while disarmed allocates 0 bytes and drops frame")

        let controller = VisualFollowController(session: VisualFollowSession(frameBuffer: buffer))
        let cg = try scene.makeCGImage()
        try check(controller.onCGImage(cg, timestamp: 1.05, frameBounds: scene.bounds) == nil,
                  "VisualFollowController.onCGImage returns nil with zero overhead when idle")
        try check(buffer.count == 0 && buffer.totalBytes == 0, "controller idle callback retains 0 bytes")

        buffer.arm()
        try check(buffer.isArmed && buffer.push(f1) && buffer.count == 1 && buffer.totalBytes == f1.byteCount,
                  "armed buffer stores valid frame")
        buffer.disarm()
        try check(!buffer.isArmed && buffer.count == 0 && buffer.totalBytes == 0,
                  "disarm immediately drops retained memory to 0 bytes")
    }

    // MARK: - 3. VisualTargetTracker: 30x30pt Small Moving Button

    private static func testTrackerSmall30x30MovingButton() throws {
        // 320x200 tracker buffer covering 640x400pt global space -> 30x30pt button = 15x15px in tracker space
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        s0.drawTargetBadge(cx: 80, cy: 70, w: 16, h: 16)
        let f0 = s0.makeTrackerFrame(timestamp: 10.0)

        let tracker = AdaptiveVisualTracker(
            referenceFrame: f0,
            anchorGlobal: CGPoint(x: 160, y: 140),
            targetBoxGlobal: CGSize(width: 30, height: 30)
        )
        try check(tracker.isValid && tracker.featureCount >= 16,
                  "30x30pt small button yields crisp adaptive features (count=\(tracker.featureCount), stride=\(tracker.samplingStride))")

        let positions: [(Double, Int, Int)] = [
            (10.05, 92, 76),
            (10.10, 104, 82),
            (10.15, 118, 90),
            (10.20, 132, 98)
        ]
        for (ts, tx, ty) in positions {
            var sn = SyntheticScene(width: 320, height: 200, bounds: bounds)
            sn.drawTargetBadge(cx: tx, cy: ty, w: 16, h: 16)
            let step = tracker.step(sn.makeTrackerFrame(timestamp: ts))
            let expectedGlobal = CGPoint(x: CGFloat(tx * 2), y: CGFloat(ty * 2))
            let errPt = hypot(step.globalPoint.x - expectedGlobal.x, step.globalPoint.y - expectedGlobal.y)
            try check(!step.lost && !step.ambiguous && errPt <= 6.0,
                      "30x30pt moving button tracked accurately at t=\(ts): err=\(String(format: "%.1f", errPt))pt, score=\(String(format: "%.2f", step.score))")
        }
    }

    // MARK: - 4. VisualTargetTracker: Dynamic Pointer-Centered Tool Occlusion

    private static func testTrackerDynamicPointerToolOcclusion() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var beforeScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
        beforeScene.drawTargetBadge(cx: 120, cy: 100, w: 48, h: 36)
        let fBefore = beforeScene.makeTrackerFrame(timestamp: 20.0)

        // (a) No tool overlay -> occlusionOffsetRect MUST remain nil
        let cleanTracker = AdaptiveVisualTracker(
            referenceFrame: fBefore,
            anchorGlobal: CGPoint(x: 240, y: 200),
            targetBoxGlobal: CGSize(width: 96, height: 72)
        )
        let fAfterClean = beforeScene.makeTrackerFrame(timestamp: 20.05)
        let cleanRect = cleanTracker.calibrateToolOcclusion(before: fBefore, after: fAfterClean, pointerGlobal: CGPoint(x: 240, y: 200))
        try check(cleanRect == nil && cleanTracker.occlusionOffsetRect == nil,
                  "no pointer overlay leaves occlusionOffsetRect nil (100% features active)")

        // (b) Compact pointer-centered tool overlay appears after press -> calibrated & masked across motion
        var afterToolScene = beforeScene
        afterToolScene.drawPointerToolOverlay(px: 120, py: 100, radius: 6)
        let fAfterTool = afterToolScene.makeTrackerFrame(timestamp: 20.05)

        let occludedTracker = AdaptiveVisualTracker(
            referenceFrame: fBefore,
            anchorGlobal: CGPoint(x: 240, y: 200),
            targetBoxGlobal: CGSize(width: 96, height: 72)
        )
        let calRect = occludedTracker.calibrateToolOcclusion(before: fBefore, after: fAfterTool, pointerGlobal: CGPoint(x: 240, y: 200))
        try check(calRect != nil && occludedTracker.occlusionOffsetRect != nil,
                  "compact pointer-centered tool overlay detected and calibrated")

        // Move target AND pointer-centered tool together across 3 frames
        var prevPtrGlobal = CGPoint(x: 240, y: 200)
        for (i, (tx, ty)) in [(132, 106), (144, 112), (156, 118)].enumerated() {
            var moved = SyntheticScene(width: 320, height: 200, bounds: bounds)
            moved.drawTargetBadge(cx: tx, cy: ty, w: 48, h: 36)
            moved.drawPointerToolOverlay(px: tx, py: ty, radius: 6)
            let step = occludedTracker.step(moved.makeTrackerFrame(timestamp: 20.10 + Double(i) * 0.05), pointerGlobal: prevPtrGlobal)
            let expected = CGPoint(x: CGFloat(tx * 2), y: CGFloat(ty * 2))
            let errPt = hypot(step.globalPoint.x - expected.x, step.globalPoint.y - expected.y)
            try check(!step.lost && !step.ambiguous && errPt <= 8.0,
                      "occluded target tracked through motion step \(i): err=\(String(format: "%.1f", errPt))pt, score=\(String(format: "%.2f", step.score))")
            prevPtrGlobal = step.globalPoint
        }
    }

    // MARK: - 5. VisualTargetTracker: 6-Frame `frame.t -> now()` Temporal Catch-Up

    private static func testTrackerSixFrameCatchUp() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        let buffer = TargetFrameBuffer()
        buffer.arm()
        let session = VisualFollowSession(frameBuffer: buffer)

        var refScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
        refScene.drawTargetBadge(cx: 80, cy: 100, w: 40, h: 32)
        let refFrame = refScene.makeTrackerFrame(timestamp: 100.0)

        // Buffer 6 live frames after refFrame as target glides smoothly to cx=140 (+120pt global)
        for i in 1...6 {
            var s = SyntheticScene(width: 320, height: 200, bounds: bounds)
            s.drawTargetBadge(cx: 80 + i * 10, cy: 100 + i * 2, w: 40, h: 32)
            try check(buffer.push(s.makeTrackerFrame(timestamp: 100.0 + Double(i) * 0.05)), "push catch-up frame \(i)")
        }

        let startNow = 100.32 // 20ms after 6th frame (within 350ms stall threshold)
        let outcome = session.start(
            referenceFrame: refFrame,
            anchorGlobal: CGPoint(x: 160, y: 200),
            targetBoxGlobal: CGSize(width: 80, height: 64),
            hold: true,
            now: startNow
        )
        try check(outcome.accepted && outcome.catchUpSteps == 6,
                  "6-frame temporal catch-up succeeded (accepted=\(outcome.accepted), steps=\(outcome.catchUpSteps), reject=\(String(describing: outcome.rejectReason)))")
        let caughtUpPt = outcome.initialGlobalPoint ?? .zero
        // Target reached (140*2=280, 112*2=224) at t=100.30 plus small velocity lead to t=100.32
        try check(caughtUpPt.x >= 268 && caughtUpPt.x <= 304 && abs(caughtUpPt.y - 224) <= 16,
                  "initialGlobalPoint caught up from stale (160,200) to live target position: \(caughtUpPt)")
        _ = session.stop(reason: .closed, disarmBuffer: true, now: startNow)
    }

    // MARK: - 6. VisualTargetTracker: Repetitive-Row Ambiguity Fail-Closed

    private static func testTrackerRepetitiveRowAmbiguityFailClosed() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        // Uniform list background so repetitive identical rows are genuinely indistinguishable
        s0.fillRect(x: 0, y: 0, w: 320, h: 200, r: 30, g: 34, b: 42)
        // Adjacent identical rows spaced 20px apart (well inside searchRadius ~29px and beyond minSep ~9px)
        for row in 0..<5 {
            s0.drawIdenticalTile(cx: 160, cy: 40 + row * 20, w: 44, h: 16)
        }
        let f0 = s0.makeTrackerFrame(timestamp: 50.0)
        let session = VisualFollowSession()
        let started = session.start(
            referenceFrame: f0,
            anchorGlobal: CGPoint(x: 320, y: 160), // row 2 (cy=80 -> y=160)
            targetBoxGlobal: CGSize(width: 88, height: 32),
            hold: true,
            now: 50.02
        )
        try check(started.accepted, "repetitive-row session started")

        let f1 = s0.makeTrackerFrame(timestamp: 50.08)
        let obs = session.observe(f1, now: 50.09, respectDispatchGate: false)
        var stoppedAmbiguous = false
        if case let .stop(_, _, reason, shouldRelease, _, _) = obs.action {
            stoppedAmbiguous = (reason == VisualFollowSession.EndReason.ambiguous.rawValue && shouldRelease)
        }
        try check(stoppedAmbiguous && !session.active && session.frameBuffer.totalBytes == 0,
                  "repetitive identical rows trigger fail-closed ambiguous stop with mouse release (action=\(obs.action))")
    }

    // MARK: - 7. VisualTargetTracker: 2-Frame Scene-Cut Loss Fail-Closed

    private static func testTrackerTwoFrameSceneCutLossFailClosed() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        s0.drawTargetBadge(cx: 150, cy: 100, w: 40, h: 32)
        let f0 = s0.makeTrackerFrame(timestamp: 60.0)

        let session = VisualFollowSession()
        let started = session.start(
            referenceFrame: f0,
            anchorGlobal: CGPoint(x: 300, y: 200),
            targetBoxGlobal: CGSize(width: 80, height: 64),
            hold: true,
            now: 60.02
        )
        try check(started.accepted, "scene-cut test session started")

        // Completely different scene (blank bright blue screen, target vanished)
        let cutScene = SyntheticScene(width: 320, height: 200, bounds: bounds, bg: (220, 235, 250))
        let obs1 = session.observe(cutScene.makeTrackerFrame(timestamp: 60.08), now: 60.09, respectDispatchGate: false)
        var coastedOnFirst = false
        if case .coast = obs1.action { coastedOnFirst = true }
        try check(coastedOnFirst && session.active, "1st scene-cut frame coasts briefly without premature loss: \(obs1.action)")

        let obs2 = session.observe(cutScene.makeTrackerFrame(timestamp: 60.14), now: 60.15, respectDispatchGate: false)
        var lostOnSecond = false
        if case let .stop(_, _, reason, shouldRelease, _, _) = obs2.action {
            lostOnSecond = (reason == VisualFollowSession.EndReason.lost.rawValue && shouldRelease)
        }
        try check(lostOnSecond && !session.active && session.frameBuffer.totalBytes == 0,
                  "2nd consecutive weak scene-cut frame terminates fail-closed as 'lost' with mouse release: \(obs2.action)")
    }

    // MARK: - 8. VisualTargetTracker: Stall Watchdog Releases Held Mouse

    private static func testTrackerStallWatchdogReleasesHeldMouse() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        s0.drawTargetBadge(cx: 160, cy: 100, w: 40, h: 32)
        let f0 = s0.makeTrackerFrame(timestamp: 70.0)

        let (executor, events, held, _) = makeMockExecutor()
        let obs = try makeObservation(bounds: bounds)
        let controller = VisualFollowController()

        let started = try controller.start(
            referenceFrame: f0,
            anchorGlobal: CGPoint(x: 320, y: 200),
            targetBoxGlobal: CGSize(width: 80, height: 64),
            hold: true,
            button: .left,
            executor: executor,
            observation: obs,
            now: 70.02
        )
        try check(started.accepted && controller.isActive && held.hasHeldMouseButton,
                  "VisualFollowController pressed mouseDown on start")

        // Before stall threshold: watchdog stays quiet
        try check(controller.checkWatchdog(now: 70.20) == nil && controller.isActive,
                  "watchdog does not fire before stall threshold")

        // Past 350ms stall threshold: watchdog stops session, emits leftMouseUp, clears held button & buffer
        let stopped = controller.checkWatchdog(now: 70.50)
        try check(stopped?.stopped == true && stopped?.reason == VisualFollowSession.EndReason.stall.rawValue,
                  "stall watchdog stopped session: \(String(describing: stopped))")
        try check(!controller.isActive && !held.hasHeldMouseButton && controller.frameBuffer.totalBytes == 0,
                  "stall watchdog released held mouse and freed ring buffer")
        let upCount = events.snapshot.filter { $0.kind == .leftMouseUp }.count
        try check(upCount == 1, "exactly one leftMouseUp posted by stall watchdog (got \(upCount))")
    }

    // MARK: - 8B. P0-1 Regression: `DesktopCapture.dimensions(..., limit: 1280)` vs `exactSize` Probe Lock

    private static func testTrackerExactSizeLockVsDimensions1280Regression() throws {
        let displays = [
            CGRect(x: 0, y: 0, width: 1512, height: 982),
            CGRect(x: 0, y: 0, width: 1728, height: 1117),
            CGRect(x: 0, y: 0, width: 1440, height: 900)
        ]
        for bounds in displays {
            let refDims = DesktopCapture.dimensions(bounds, limit: 1280)
            var refScene = SyntheticScene(width: refDims.width, height: refDims.height, bounds: bounds)
            let refCX = refDims.width / 2
            let refCY = refDims.height / 2
            refScene.drawTargetBadge(cx: refCX, cy: refCY, w: 96, h: 72)
            let refCG = try refScene.makeCGImage()

            guard let referenceFrame = TrackerFrame.from(cgImage: refCG, timestamp: 10.0, frameBounds: bounds) else {
                throw DiveError("failed to construct referenceFrame for \(bounds)")
            }
            let exactSize = (width: referenceFrame.width, height: referenceFrame.height)

            // Confirm the legacy unaligned limit:640 capture diverges (e.g. 630 vs 640 on 1512x982)
            let legacyProbeDims = DesktopCapture.dimensions(bounds, limit: 640)
            if bounds.width == 1512 {
                try check(legacyProbeDims.width != referenceFrame.width,
                          "1512x982 legacy limit:640 (\(legacyProbeDims)) diverges from referenceFrame (\(exactSize)), verifying regression scenario")
            }

            // Probe captured at locked `exactSize` MUST pass sameGeometry and track without geometry_changed
            var probeScene = SyntheticScene(width: exactSize.width, height: exactSize.height, bounds: bounds)
            let probeCX = exactSize.width / 2 + 8
            let probeCY = exactSize.height / 2 + 4
            probeScene.drawTargetBadge(cx: probeCX, cy: probeCY, w: 48, h: 36)
            let probeCG = try probeScene.makeCGImage()
            guard let probeFrame = TrackerFrame.from(
                cgImage: probeCG,
                timestamp: 10.05,
                frameBounds: bounds,
                exactSize: exactSize
            ) else {
                throw DiveError("failed to construct exactSize probeFrame")
            }
            try check(probeFrame.sameGeometry(as: referenceFrame),
                      "exactSize probe matches referenceFrame geometry for \(bounds): ref=\(referenceFrame.width)x\(referenceFrame.height), probe=\(probeFrame.width)x\(probeFrame.height)")

            let tracker = AdaptiveVisualTracker(
                referenceFrame: referenceFrame,
                anchorGlobal: CGPoint(x: bounds.midX, y: bounds.midY),
                targetBoxGlobal: CGSize(width: 112, height: 84)
            )
            let step = tracker.step(probeFrame)
            try check(!step.geometryChanged && !step.lost && !step.ambiguous,
                      "exactSize locked probe tracks cleanly without geometry_changed on \(bounds) (step=\(step))")
        }
    }

    // MARK: - 8C. High-Occlusion (~75-82% interior), Wide Brush (brushH > boxH) & 30x30px Small Moving Sprite

    private static func testTrackerHighOcclusionWideBrushAndSmallSprite() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)

        // (a) High interior occlusion (~75-80% interior covered by central overlay, outer rim survives)
        do {
            let boxW = 56, boxH = 44
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 120, cy: 100, w: boxW, h: boxH)
            let fBefore = before.makeTrackerFrame(timestamp: 30.0)

            // Large central occluder covering ~40x32 inside 56x44 (~78% interior area), leaving outer rim visible
            var after = before
            after.fillRect(x: 120 - 18, y: 100 - 14, w: 36, h: 28, r: 245, g: 30, b: 220)
            after.fillRect(x: 120 - 8, y: 100 - 6, w: 16, h: 12, r: 255, g: 255, b: 255)
            let fAfter = after.makeTrackerFrame(timestamp: 30.05)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 240, y: 200),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            let cal = tracker.calibrateToolOcclusion(before: fBefore, after: fAfter, pointerGlobal: CGPoint(x: 240, y: 200))
            try check(cal != nil && tracker.occlusionOffsetRect != nil,
                      "high interior occlusion (~78%) calibrated cleanly")

            var prevPtr = CGPoint(x: 240, y: 200)
            for (i, (tx, ty)) in [(132, 104), (144, 108), (156, 112), (168, 116)].enumerated() {
                var moved = SyntheticScene(width: 320, height: 200, bounds: bounds)
                moved.drawTargetBadge(cx: tx, cy: ty, w: boxW, h: boxH)
                moved.fillRect(x: tx - 18, y: ty - 14, w: 36, h: 28, r: 245, g: 30, b: 220)
                moved.fillRect(x: tx - 8, y: ty - 6, w: 16, h: 12, r: 255, g: 255, b: 255)
                let step = tracker.step(moved.makeTrackerFrame(timestamp: 30.10 + Double(i) * 0.05), pointerGlobal: prevPtr, isHolding: true)
                let expected = CGPoint(x: CGFloat(tx * 2), y: CGFloat(ty * 2))
                let errPt = hypot(step.globalPoint.x - expected.x, step.globalPoint.y - expected.y)
                try check(!step.lost && !step.ambiguous && errPt <= 10.0,
                          "high-occlusion tracking step \(i) accurate: err=\(String(format: "%.1f", errPt))pt, score=\(String(format: "%.2f", step.score))")
                prevPtr = step.globalPoint
            }
        }

        // (b) Wide horizontal bar where vertical brush height (32px) > boxH (24px) while left/right wings survive
        do {
            let boxW = 84, boxH = 24
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 130, cy: 100, w: boxW, h: boxH)
            // Rich distinct left & right wing stripes
            before.fillRect(x: 130 - 38, y: 100 - 9, w: 14, h: 18, r: 30, g: 220, b: 140)
            before.fillRect(x: 130 + 24, y: 100 - 9, w: 14, h: 18, r: 60, g: 120, b: 255)
            let fBefore = before.makeTrackerFrame(timestamp: 32.0)

            // Tall brush overlay (26x32) taller than boxH=24 centered on pointer, leaving left/right wings unoccluded
            var after = before
            after.fillRect(x: 130 - 13, y: 100 - 16, w: 26, h: 32, r: 250, g: 40, b: 200)
            let fAfter = after.makeTrackerFrame(timestamp: 32.05)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 260, y: 200),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            let cal = tracker.calibrateToolOcclusion(before: fBefore, after: fAfter, pointerGlobal: CGPoint(x: 260, y: 200))
            try check(cal != nil && tracker.occlusionOffsetRect != nil,
                      "wide horizontal bar with brushH > boxH calibrated via surviving left/right wings")

            var prevPtr = CGPoint(x: 260, y: 200)
            for (i, (tx, ty)) in [(142, 102), (154, 104), (166, 106)].enumerated() {
                var moved = SyntheticScene(width: 320, height: 200, bounds: bounds)
                moved.drawTargetBadge(cx: tx, cy: ty, w: boxW, h: boxH)
                moved.fillRect(x: tx - 38, y: ty - 9, w: 14, h: 18, r: 30, g: 220, b: 140)
                moved.fillRect(x: tx + 24, y: ty - 9, w: 14, h: 18, r: 60, g: 120, b: 255)
                moved.fillRect(x: tx - 13, y: ty - 16, w: 26, h: 32, r: 250, g: 40, b: 200)
                let step = tracker.step(moved.makeTrackerFrame(timestamp: 32.10 + Double(i) * 0.05), pointerGlobal: prevPtr, isHolding: true)
                let expected = CGPoint(x: CGFloat(tx * 2), y: CGFloat(ty * 2))
                let errPt = hypot(step.globalPoint.x - expected.x, step.globalPoint.y - expected.y)
                try check(!step.lost && !step.ambiguous && errPt <= 10.0,
                          "wide bar brushH>boxH step \(i) accurate: err=\(String(format: "%.1f", errPt))pt")
                prevPtr = step.globalPoint
            }
        }

        // (c) 30x30px small moving sprite in tracker space under central pointer occlusion
        do {
            let boxW = 30, boxH = 30
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 100, cy: 90, w: boxW, h: boxH)
            let fBefore = before.makeTrackerFrame(timestamp: 34.0)

            var after = before
            after.drawPointerToolOverlay(px: 100, py: 90, radius: 5)
            let fAfter = after.makeTrackerFrame(timestamp: 34.05)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 200, y: 180),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            let cal = tracker.calibrateToolOcclusion(before: fBefore, after: fAfter, pointerGlobal: CGPoint(x: 200, y: 180))
            try check(cal != nil, "30x30px small sprite calibrated central pointer occlusion")

            var prevPtr = CGPoint(x: 200, y: 180)
            for (i, (tx, ty)) in [(112, 96), (124, 102), (136, 108)].enumerated() {
                var moved = SyntheticScene(width: 320, height: 200, bounds: bounds)
                moved.drawTargetBadge(cx: tx, cy: ty, w: boxW, h: boxH)
                moved.drawPointerToolOverlay(px: tx, py: ty, radius: 5)
                let step = tracker.step(moved.makeTrackerFrame(timestamp: 34.10 + Double(i) * 0.05), pointerGlobal: prevPtr, isHolding: true)
                let expected = CGPoint(x: CGFloat(tx * 2), y: CGFloat(ty * 2))
                let errPt = hypot(step.globalPoint.x - expected.x, step.globalPoint.y - expected.y)
                try check(!step.lost && !step.ambiguous && errPt <= 8.0,
                          "30x30px occluded sprite step \(i) accurate: err=\(String(format: "%.1f", errPt))pt")
                prevPtr = step.globalPoint
            }
        }
    }

    // MARK: - 8D. Scene-Cut Outer-Annulus Veto & Hollow-Frame Deletion Layer-B AND-Veto Under Occlusion

    private static func testTrackerSceneCutAndHollowFrameDeletionFailClosed() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        let boxW = 52, boxH = 40

        // (a) Outer-annulus consistency veto: scene cut on post-press frame MUST NOT calibrate as tool occlusion
        do {
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 150, cy: 100, w: boxW, h: boxH)
            let fBefore = before.makeTrackerFrame(timestamp: 40.0)

            // Complete scene cut: outer target vanished, replaced by unrelated solid color + small center spot
            var cutAfter = SyntheticScene(width: 320, height: 200, bounds: bounds, bg: (210, 225, 240))
            cutAfter.fillRect(x: 150 - 8, y: 100 - 8, w: 16, h: 16, r: 240, g: 50, b: 180)
            let fCut = cutAfter.makeTrackerFrame(timestamp: 40.05)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 300, y: 200),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            let cal = tracker.calibrateToolOcclusion(before: fBefore, after: fCut, pointerGlobal: CGPoint(x: 300, y: 200))
            try check(cal == nil && tracker.occlusionOffsetRect == nil,
                      "outer-annulus consistency veto rejects scene cut during tool occlusion calibration")
        }

        // (b) Scene-cut fail-closed DURING active tool occlusion:
        // once tool occlusion is calibrated, if the underlying target vanishes (scene cut while pointer tool stays),
        // Layer A unoccluded outer features fail closed in 2 frames (`weak` -> `lost`).
        do {
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 150, cy: 100, w: boxW, h: boxH)
            let fBefore = before.makeTrackerFrame(timestamp: 41.0)

            var occluded = before
            occluded.drawPointerToolOverlay(px: 150, py: 100, radius: 6)
            let fOcc = occluded.makeTrackerFrame(timestamp: 41.05)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 300, y: 200),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            let cal = tracker.calibrateToolOcclusion(before: fBefore, after: fOcc, pointerGlobal: CGPoint(x: 300, y: 200))
            try check(cal != nil, "occlusion calibrated before occluded scene-cut test")

            // Scene cut: target vanishes completely, leaving only blank bright screen + pointer overlay
            var cutScene = SyntheticScene(width: 320, height: 200, bounds: bounds, bg: (220, 235, 250))
            cutScene.drawPointerToolOverlay(px: 150, py: 100, radius: 6)
            let c1 = tracker.step(cutScene.makeTrackerFrame(timestamp: 41.10), pointerGlobal: CGPoint(x: 300, y: 200), isHolding: true)
            try check(c1.weak && !c1.lost, "1st occluded scene-cut frame goes weak: \(c1)")
            let c2 = tracker.step(cutScene.makeTrackerFrame(timestamp: 41.15), pointerGlobal: CGPoint(x: 300, y: 200), isHolding: true)
            try check(c2.weak && c2.lost, "2nd occluded scene-cut frame terminates fail-closed (lost=true): \(c2)")
        }

        // (c) Hollow-frame deletion Layer-B AND-veto (`isHolding == true && activeOcclusionRect == nil`):
        // After settling post-press held identity over 6 frames, wiping the interior content while
        // keeping the static outer rim intact MUST trigger Layer-B veto -> weak -> lost in 2 frames!
        do {
            var before = SyntheticScene(width: 320, height: 200, bounds: bounds)
            before.drawTargetBadge(cx: 150, cy: 100, w: boxW, h: boxH)
            // High-contrast interior icon/content inside the badge
            before.fillRect(x: 150 - 11, y: 100 - 9, w: 22, h: 18, r: 30, g: 220, b: 240)
            before.fillRect(x: 150 - 5, y: 100 - 4, w: 10, h: 8, r: 255, g: 255, b: 255)
            before.fillRect(x: 150 - 2, y: 100 - 7, w: 4, h: 14, r: 240, g: 40, b: 190)
            let fBefore = before.makeTrackerFrame(timestamp: 42.0)

            let tracker = AdaptiveVisualTracker(
                referenceFrame: fBefore,
                anchorGlobal: CGPoint(x: 300, y: 200),
                targetBoxGlobal: CGSize(width: CGFloat(boxW * 2), height: CGFloat(boxH * 2))
            )
            try check(tracker.occlusionOffsetRect == nil, "no tool occlusion for Layer-B hollow-frame test")

            // Settle Layer-B post-press identity over 6 clean holding steps (step 2 captures core; steps 3..6 build 4-sample history)
            for i in 1...6 {
                let s = tracker.step(before.makeTrackerFrame(timestamp: 42.05 + Double(i) * 0.05), pointerGlobal: CGPoint(x: 300, y: 200), isHolding: true)
                try check(!s.weak && !s.lost, "settling step \(i) stays locked before hollow deletion")
            }

            // Now keep the outer rim intact while completely erasing the interior core into flat dark background (hollow frame deletion).
            var hollow = before
            hollow.fillRect(x: 150 - 14, y: 100 - 11, w: 28, h: 22, r: 28, g: 34, b: 44)
            let s7 = tracker.step(hollow.makeTrackerFrame(timestamp: 42.40), pointerGlobal: CGPoint(x: 300, y: 200), isHolding: true)
            try check(s7.weak && !s7.lost, "1st hollow-frame deletion triggers Layer-B AND-veto (weak=true, lost=false): \(s7)")
            let s8 = tracker.step(hollow.makeTrackerFrame(timestamp: 42.45), pointerGlobal: CGPoint(x: 300, y: 200), isHolding: true)
            try check(s8.weak && s8.lost, "2nd consecutive hollow-frame deletion terminates fail-closed (lost=true): \(s8)")
        }
    }

    // MARK: - 8E. Early-Frame Eviction & Single-Jump Wide Bootstrap With Velocity Reset (0,0)

    private static func testTrackerEarlyEvictionAndWideBootstrapVelocityReset() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)

        // (a) Single preProbe after 0.80s VLM RTT (> 350ms stall threshold):
        // wide bootstrap jumps to live position AND resets velocity to (0,0) (zero bogus RTT overshoot)
        do {
            let buffer = TargetFrameBuffer()
            buffer.arm()
            let session = VisualFollowSession(frameBuffer: buffer)

            var refScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
            refScene.drawTargetBadge(cx: 90, cy: 100, w: 40, h: 32)
            let refFrame = refScene.makeTrackerFrame(timestamp: 100.0)

            var liveScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
            liveScene.drawTargetBadge(cx: 138, cy: 106, w: 40, h: 32) // moved +48px tracker (+96pt global) during 0.80s RTT
            try check(buffer.push(liveScene.makeTrackerFrame(timestamp: 100.80)), "push single post-RTT probe")

            let outcome = session.start(
                referenceFrame: refFrame,
                anchorGlobal: CGPoint(x: 180, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                now: 100.84
            )
            try check(outcome.accepted && outcome.catchUpSteps == 1,
                      "single post-RTT wide bootstrap accepted (outcome=\(outcome))")
            try check(session.velocityPtPerSec == .zero,
                      "single-jump wide bootstrap resets velocity to (0,0) to prevent bogus overshoot: \(session.velocityPtPerSec)")
            let initPt = outcome.initialGlobalPoint ?? .zero
            try check(hypot(initPt.x - 276, initPt.y - 212) <= 10.0,
                      "wide bootstrap landed accurately on live target (expected ~(276,212), got \(initPt))")
            _ = session.stop(reason: .closed, disarmBuffer: true, now: 100.84)
        }

        // (b) Early-frame eviction in small ring buffer (maxFrames=4):
        // 12 frames pushed after refFrame -> frames 1..8 evicted -> bufferedAfter[0] has 0.90s gap ->
        // wide bootstrap + replay of remaining 3 frames succeeds with catchUpSteps == 4!
        do {
            let buffer = TargetFrameBuffer(maxFrames: 4, maxBytes: 16 * 1024 * 1024, maxAgeSeconds: 4.0)
            buffer.arm()
            let session = VisualFollowSession(frameBuffer: buffer)

            var refScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
            refScene.drawTargetBadge(cx: 70, cy: 100, w: 40, h: 32)
            let refFrame = refScene.makeTrackerFrame(timestamp: 200.0)

            for i in 1...12 {
                var s = SyntheticScene(width: 320, height: 200, bounds: bounds)
                s.drawTargetBadge(cx: 70 + i * 5, cy: 100, w: 40, h: 32)
                try check(buffer.push(s.makeTrackerFrame(timestamp: 200.0 + Double(i) * 0.10)), "push frame \(i)")
            }
            try check(buffer.count == 4, "ring buffer evicted early frames down to maxFrames=4 (count=\(buffer.count))")

            let outcome = session.start(
                referenceFrame: refFrame,
                anchorGlobal: CGPoint(x: 140, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                now: 201.24
            )
            try check(outcome.accepted && outcome.catchUpSteps == 4,
                      "early-frame eviction recovered via wide bootstrap + 3-frame tail replay (outcome=\(outcome))")
            let initPt = outcome.initialGlobalPoint ?? .zero
            // Final target at i=12 -> cx=130 -> global x=260 (+40ms lead -> ~264)
            try check(abs(initPt.x - 260) <= 16.0 && abs(initPt.y - 200) <= 10.0,
                      "eviction catch-up tracks live target accurately: \(initPt)")
            _ = session.stop(reason: .closed, disarmBuffer: true, now: 201.24)
        }
    }

    // MARK: - 8F. Owner-Fenced Watchdog & Already-Held Button Adoption

    private static func testControllerOwnerFencedWatchdogAndAlreadyHeldAdoption() throws {
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        s0.drawTargetBadge(cx: 160, cy: 100, w: 40, h: 32)
        let f0 = s0.makeTrackerFrame(timestamp: 300.0)
        let obs = try makeObservation(bounds: bounds)

        // (a) Stale watchdog from gesture A MUST NEVER stop newer gesture B
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let controller = VisualFollowController()

            let startA = try controller.start(
                referenceFrame: f0,
                anchorGlobal: CGPoint(x: 320, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                button: .left,
                executor: executor,
                observation: obs,
                now: 300.02
            )
            guard let ownerA = startA.owner else { throw DiveError("gesture A missing owner") }
            _ = controller.stop(reason: .closed, owner: ownerA, disarmBuffer: true, now: 300.05)

            let fB = s0.makeTrackerFrame(timestamp: 300.10)
            let startB = try controller.start(
                referenceFrame: fB,
                anchorGlobal: CGPoint(x: 320, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                button: .left,
                executor: executor,
                observation: obs,
                now: 300.12
            )
            guard let ownerB = startB.owner, ownerB != ownerA else { throw DiveError("gesture B missing distinct owner") }
            events.clear()

            // Stale ownerA watchdog far past stall threshold -> ignored!
            let staleRes = controller.checkWatchdog(now: 301.00, expectedOwner: ownerA)
            try check(staleRes == nil && controller.isActive && held.hasHeldMouseButton && events.snapshot.isEmpty,
                      "stale ownerA watchdog never stops newer gesture B (res=\(String(describing: staleRes)))")

            // Matching ownerB watchdog -> stops gesture B and emits leftMouseUp!
            let realRes = controller.checkWatchdog(now: 301.00, expectedOwner: ownerB)
            try check(realRes?.stopped == true && !controller.isActive && !held.hasHeldMouseButton &&
                      events.snapshot.filter { $0.kind == .leftMouseUp }.count == 1,
                      "ownerB watchdog stops gesture B and releases mouse cleanly")
        }

        // (b) Already-held button adoption: when our session already holds `.left`,
        // `VisualFollowController.start(..., hold: true)` adopts existing press via `leftMouseDragged` (0 duplicate `leftMouseDown`)!
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let existingOwner = try executor.dispatchMouseDown(at: CGPoint(x: 200, y: 200), button: .left, frame: nil)
            try check(held.ownsPress(.left, owner: existingOwner), "pre-existing left mouse press active")
            events.clear()

            let controller = VisualFollowController()
            let started = try controller.start(
                referenceFrame: f0,
                anchorGlobal: CGPoint(x: 320, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                button: .left,
                executor: executor,
                observation: obs,
                now: 300.02
            )
            let startKinds = events.snapshot.map(\.kind)
            try check(started.accepted && controller.isActive &&
                      !startKinds.contains(.leftMouseDown) &&
                      startKinds.contains(.leftMouseDragged) &&
                      held.ownsPress(.left, owner: existingOwner),
                      "already-held button adopted without duplicate mouseDown (kinds=\(startKinds))")

            // Stopping the follow controller releases the adopted press cleanly with 1 leftMouseUp
            events.clear()
            _ = controller.stop(reason: .closed, disarmBuffer: true, now: 300.10)
            let stopKinds = events.snapshot.map(\.kind)
            try check(!held.hasHeldMouseButton && stopKinds == [.leftMouseUp],
                      "stopping adopted follow releases mouse cleanly once (kinds=\(stopKinds))")
        }
    }

    // MARK: - 8G. `ReplyStream` `follow` `box`/`bbox` Normalization

    private static func testReplyStreamFollowBoxBboxNormalization() throws {
        // (a) norm-1000 `box`: [x1, y1, x2, y2] -> center (x, y) & size (w, h)
        var normStream = ReplyStream()
        let boxPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"follow","box":[100,200,300,400],"hold":true,"label":"移动卡片"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try normStream.add(boxPayload)
        let boxAct = try normStream.action()
        try check(
            boxAct.kind == .follow && boxAct.x == 200 && boxAct.y == 300 && boxAct.w == 200 && boxAct.h == 200,
            "follow 'box' normalized to center+size: x=\(String(describing: boxAct.x)), y=\(String(describing: boxAct.y)), w=\(String(describing: boxAct.w)), h=\(String(describing: boxAct.h))"
        )

        // (b) `.imagePixels` `bbox` on 1280x800: [320, 200, 640, 400] -> center (480,300)->(375,375), size (320,200)->(250,250)
        var pixelStream = ReplyStream(coordinateSpace: .imagePixels, imagePixelSize: CGSize(width: 1280, height: 800))
        let bboxPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"follow","bbox":[320,200,640,400],"hold":false,"label":"悬浮目标"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try pixelStream.add(bboxPayload)
        let bboxAct = try pixelStream.action()
        try check(
            bboxAct.kind == .follow &&
            abs(Int(bboxAct.x ?? 0) - 375) <= 1 &&
            abs(Int(bboxAct.y ?? 0) - 375) <= 1 &&
            abs(Int(bboxAct.w ?? 0) - 250) <= 1 &&
            abs(Int(bboxAct.h ?? 0) - 250) <= 1 &&
            bboxAct.hold == false,
            "follow pixel 'bbox' normalized to norm-1000: x=\(String(describing: bboxAct.x)), y=\(String(describing: bboxAct.y)), w=\(String(describing: bboxAct.w)), h=\(String(describing: bboxAct.h))"
        )
    }

    // MARK: - 8H. Plan v2.1: 0.50s Default Stall Threshold, Buffer Sizing & rejectUnlocked() Metric Preservation

    static func testDefaultStallThresholdAndRejectUnlockedMetrics() throws {
        // 1. Default stall threshold is 0.50s (never prematurely triggers at 0.45s, fires at >= 0.50s)
        try check(VisualFollowSession.defaultStallThresholdSeconds == 0.50,
                  "VisualFollowSession.defaultStallThresholdSeconds must be 0.50 (got \(VisualFollowSession.defaultStallThresholdSeconds))")
        let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
        var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
        s0.drawTargetBadge(cx: 160, cy: 100, w: 40, h: 32)
        let f0 = s0.makeTrackerFrame(timestamp: 500.0)
        let quietSession = VisualFollowSession()
        let started = quietSession.start(
            referenceFrame: f0,
            anchorGlobal: CGPoint(x: 320, y: 200),
            targetBoxGlobal: CGSize(width: 80, height: 64),
            hold: true,
            now: 500.02
        )
        try check(started.accepted && quietSession.stallThresholdSeconds == 0.50,
                  "VisualFollowSession defaults to 0.50s stallThresholdSeconds")
        try check(quietSession.checkWatchdog(now: 500.45) == nil && quietSession.active,
                  "watchdog stays quiet at 0.45s (< 0.50s)")
        let stallStop = quietSession.checkWatchdog(now: 500.51)
        try check(stallStop?.stopped == true && stallStop?.reason == VisualFollowSession.EndReason.stall.rawValue,
                  "watchdog fires at 0.51s (>= 0.50s): \(String(describing: stallStop))")

        // 2. rejectUnlocked() preserves catchUpSteps, score, and secondPeakScore on catch-up ambiguity rejection
        do {
            let buffer = TargetFrameBuffer(maxFrames: 20, maxBytes: 24 * 1024 * 1024, maxAgeSeconds: 2.2)
            try check(buffer.totalBytes == 0 && !buffer.isArmed, "planning ring buffer starts disarmed at 0 bytes")
            buffer.arm()
            var ambScene = SyntheticScene(width: 320, height: 200, bounds: bounds)
            ambScene.fillRect(x: 0, y: 0, w: 320, h: 200, r: 30, g: 34, b: 42)
            for row in 0..<5 {
                ambScene.drawIdenticalTile(cx: 160, cy: 40 + row * 20, w: 44, h: 16)
            }
            let refF = ambScene.makeTrackerFrame(timestamp: 600.0)
            let liveF = ambScene.makeTrackerFrame(timestamp: 600.09)
            try check(buffer.push(liveF), "push ambiguous catch-up frame")

            let session = VisualFollowSession(frameBuffer: buffer)
            let outcome = session.start(
                referenceFrame: refF,
                anchorGlobal: CGPoint(x: 320, y: 160),
                targetBoxGlobal: CGSize(width: 88, height: 32),
                hold: true,
                now: 600.12
            )
            try check(
                !outcome.accepted &&
                outcome.rejectReason == VisualFollowSession.EndReason.ambiguous.rawValue &&
                outcome.catchUpSteps >= 1 &&
                outcome.score > 0.25 &&
                outcome.secondPeakScore >= AdaptiveVisualTracker.ambiguityMinSecondPeak &&
                buffer.totalBytes == 0 && !buffer.isArmed,
                "rejectUnlocked() on catch-up ambiguity preserves catchUpSteps=\(outcome.catchUpSteps), score=\(outcome.score), secondPeakScore=\(outcome.secondPeakScore) and disarms buffer"
            )
        }

        // 3. rejectUnlocked() preserves catchUpSteps and score on multi-frame catch-up scene-cut loss
        do {
            let buffer = TargetFrameBuffer(maxFrames: 20, maxBytes: 24 * 1024 * 1024, maxAgeSeconds: 2.2)
            buffer.arm()
            let cutScene = SyntheticScene(width: 320, height: 200, bounds: bounds, bg: (220, 235, 250))
            try check(buffer.push(cutScene.makeTrackerFrame(timestamp: 700.09)), "push scene-cut frame 1")
            try check(buffer.push(cutScene.makeTrackerFrame(timestamp: 700.18)), "push scene-cut frame 2")

            let session = VisualFollowSession(frameBuffer: buffer)
            let outcome = session.start(
                referenceFrame: s0.makeTrackerFrame(timestamp: 700.0),
                anchorGlobal: CGPoint(x: 320, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                now: 700.20
            )
            try check(
                !outcome.accepted &&
                outcome.rejectReason == VisualFollowSession.EndReason.lost.rawValue &&
                outcome.catchUpSteps == 2 &&
                buffer.totalBytes == 0 && !buffer.isArmed,
                "rejectUnlocked() on catch-up loss preserves catchUpSteps=\(outcome.catchUpSteps) and disarms buffer (outcome=\(outcome))"
            )
        }
    }

    // MARK: - 9. InputExecutor Mock VirtualInput: Non-TCC Held Primitives, Dynamic Right-Button mouseUp Glide & onGlide 0ms Release Abort

    private static func testExecutorNonTCCHeldPrimitivesMouseUpGlideAndZeroMsReleaseAbort() async throws {
        let obs = try makeObservation()

        // (a) Held move/drag primitives: dispatchMouseDown -> postHeldPointerUpdate -> releaseHeldMouseButtons (owner-fenced, zero double mouseUp)
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let owner = try executor.dispatchMouseDown(at: CGPoint(x: 200, y: 200), button: .left, frame: nil)
            try check(held.hasHeldMouseButton && held.primaryHeldButton == .left && held.ownsPress(.left, owner: owner),
                      "dispatchMouseDown records left button and press owner")
            events.clear()

            try executor.postHeldPointerUpdate(to: CGPoint(x: 360, y: 260), button: .left, frame: nil)
            try executor.postHeldPointerUpdate(to: CGPoint(x: 520, y: 340), button: .left, frame: nil)
            let kinds = events.snapshot.map(\.kind)
            try check(kinds == [.leftMouseDragged, .leftMouseDragged] && held.primaryHeldLocation == CGPoint(x: 520, y: 340),
                      "postHeldPointerUpdate emits pure leftMouseDragged without mouseMoved/mouseUp: \(kinds)")

            // 0ms external release pops held button cleanly and fences subsequent stale owner mouseUp
            let released = executor.releaseHeldMouseButtons()
            try check(released.count == 1 && released[0].button == .left && !held.hasHeldMouseButton && !held.ownsPress(.left, owner: owner),
                      "releaseHeldMouseButtons pops left button atomically")
            let staleUpPosted = try executor.dispatchMouseUp(at: CGPoint(x: 520, y: 340), button: .left, owner: owner, frame: nil)
            let upCount = events.snapshot.filter { $0.kind == .leftMouseUp }.count
            try check(!staleUpPosted && upCount == 1,
                      "owner-fenced dispatchMouseUp prevents double mouseUp after 0ms external release (ups=\(upCount))")
        }

        // (b) Dynamic right-button `mouseUp` glide through `InputExecutor.perform` (runs unconditionally without TCC!)
        do {
            let (executor, events, held, _) = makeMockExecutor()
            _ = try executor.dispatchMouseDown(at: CGPoint(x: 250, y: 250), button: .right, frame: nil)
            try check(held.primaryHeldButton == .right, "right mouse button held before mouseUp")
            events.clear()

            // Call perform(.mouseUp) at a new destination WITHOUT specifying button -> must infer `.right` and glide via `.rightMouseDragged`
            let msg = try await executor.perform(Action(kind: .mouseUp, x: 550, y: 400), frame: obs, hit: nil)
            let kinds = events.snapshot.map(\.kind)
            try check(
                msg.contains("right") &&
                kinds.contains(.rightMouseDragged) &&
                kinds.last == .rightMouseUp &&
                !kinds.contains(.leftMouseDragged) &&
                !kinds.contains(.leftMouseUp) &&
                !kinds.contains(.mouseMoved) &&
                !held.hasHeldMouseButton,
                "mouseUp glides with rightMouseDragged and ends with rightMouseUp (msg=\(msg), kinds=\(kinds))"
            )
        }

        // (c) `onGlide` 0ms external release abort during `performMove` (via held `mouseUp` glide, runs unconditionally!)
        do {
            let (executor, events, held, _) = makeMockExecutor()
            _ = try executor.dispatchMouseDown(at: CGPoint(x: 200, y: 200), button: .left, frame: nil)
            events.clear()
            var stepsCalled = 0
            let res = try await executor.perform(
                Action(kind: .mouseUp, x: 700, y: 500),
                frame: obs,
                hit: nil,
                onGlide: { from, to, _, stepSystem in
                    for i in 1...6 {
                        let frac = CGFloat(i) / 6.0
                        let pt = CGPoint(x: from.x + (to.x - from.x) * frac, y: from.y + (to.y - from.y) * frac)
                        if i == 3 {
                            _ = executor.releaseHeldMouseButtons()
                        }
                        stepsCalled += 1
                        try stepSystem?(pt)
                    }
                }
            )
            let kinds = events.snapshot.map(\.kind)
            let upIdx = kinds.firstIndex(of: .leftMouseUp)
            let upCount = kinds.filter { $0 == .leftMouseUp }.count
            let trailingDrags = upIdx.map { idx in kinds[(idx + 1)...].contains(.leftMouseDragged) } ?? true
            try check(res == "已由语音松开鼠标" && stepsCalled == 3 && upCount == 1 && !trailingDrags && !held.hasHeldMouseButton,
                      "onGlide aborts immediately on 0ms external release with 1 mouseUp and zero trailing drags (res=\(res), steps=\(stepsCalled), kinds=\(kinds))")
        }

        // (d) `VisualFollowController` 0ms external voice release mid-follow -> terminates as `speech_release` with zero trailing drag
        do {
            let bounds = CGRect(x: 0, y: 0, width: 640, height: 400)
            var s0 = SyntheticScene(width: 320, height: 200, bounds: bounds)
            s0.drawTargetBadge(cx: 120, cy: 100, w: 40, h: 32)
            let f0 = s0.makeTrackerFrame(timestamp: 80.0)

            let (executor, events, held, _) = makeMockExecutor()
            let followObs = try makeObservation(bounds: bounds)
            let controller = VisualFollowController()
            let started = try controller.start(
                referenceFrame: f0,
                anchorGlobal: CGPoint(x: 240, y: 200),
                targetBoxGlobal: CGSize(width: 80, height: 64),
                hold: true,
                button: .left,
                executor: executor,
                observation: followObs,
                now: 80.02
            )
            try check(started.accepted && controller.isActive && held.hasHeldMouseButton, "follow controller started holding left button")
            events.clear()

            // Simulate 0ms voice release while follow loop is running
            _ = executor.releaseHeldMouseButtons()
            var s1 = SyntheticScene(width: 320, height: 200, bounds: bounds)
            s1.drawTargetBadge(cx: 132, cy: 104, w: 40, h: 32)
            let afterRelease = controller.onFrame(s1.makeTrackerFrame(timestamp: 80.07), now: 80.08)
            let kinds = events.snapshot.map(\.kind)
            var stoppedBySpeech = false
            if case let .stop(_, _, reason, shouldRelease, _, _) = afterRelease.action {
                stoppedBySpeech = (reason == VisualFollowSession.EndReason.speechRelease.rawValue && !shouldRelease)
            }
            try check(stoppedBySpeech && !controller.isActive && kinds == [.leftMouseUp],
                      "VisualFollowController respects 0ms external release without trailing drag or double mouseUp (action=\(afterRelease.action), kinds=\(kinds))")
        }
    }

    // MARK: - 10. InputExecutor Mock VirtualInput: `performKeyHold` Normal & Cancelled Unwind

    private static func testExecutorPerformKeyHoldNormalAndCancelledUnwind() async throws {
        // (a) Normal interruptible hold (`hold_ms: 80` on SHIFT+W via `performKeyHold`)
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let t0 = ContinuousClock.now
            try await executor.performKeyHold(keys: ["SHIFT", "W"], holdMs: 80, frame: nil, pid: 0)
            let elapsed = t0.duration(to: ContinuousClock.now)
            let elapsedMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            let kinds = events.snapshot.map(\.kind)
            try check(
                kinds == [.flagsChanged, .keyDown, .keyUp, .flagsChanged] &&
                elapsedMs >= 60 &&
                !held.hasHeldInput,
                "performKeyHold holds ~80ms and emits balanced flags/keyDown/keyUp/flags (elapsed=\(elapsedMs)ms, kinds=\(kinds))"
            )
        }

        // (b) Cancelled mid-hold (`hold_ms: 1500`, cancelled after 45ms) -> wakes early AND defer unwinds keyUp + flagsChanged!
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let t0 = ContinuousClock.now
            let task = Task { @MainActor in
                try await executor.performKeyHold(keys: ["SHIFT", "W"], holdMs: 1500, frame: nil, pid: 0)
            }
            try await Task.sleep(for: .milliseconds(45))
            task.cancel()
            var cancelled = false
            do {
                try await task.value
            } catch is CancellationError {
                cancelled = true
            }
            let elapsed = t0.duration(to: ContinuousClock.now)
            let elapsedMs = Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000)
            let kinds = events.snapshot.map(\.kind)
            try check(
                cancelled &&
                elapsedMs < 400 &&
                kinds == [.flagsChanged, .keyDown, .keyUp, .flagsChanged] &&
                !held.hasHeldInput,
                "cancelled performKeyHold exits promptly (\(elapsedMs)ms) and unwinds keyUp + flagsChanged via defer (kinds=\(kinds))"
            )
        }
    }

    // MARK: - 11. InputExecutor Full `perform(...)` Held Move/Drag & Atomic Drag/Stroke 0ms Abort (TCC-Gated)

    private static func testExecutorPerformDragStrokeWhenTrusted() async throws {
        guard AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() else {
            print("SKIP LiveWave6CTrackerTests.testExecutorPerformDragStrokeWhenTrusted (requires Accessibility + ScreenCapture trust)")
            return
        }
        let obs = try makeObservation()

        // (a) Full perform: mouseDown -> held move -> held drag
        do {
            let (executor, events, held, _) = makeMockExecutor()
            _ = try await executor.perform(Action(kind: .mouseDown, x: 200, y: 200), frame: obs, hit: nil)
            events.clear()
            let moveMsg = try await executor.perform(Action(kind: .move, x: 400, y: 300), frame: obs, hit: nil)
            let moveKinds = events.snapshot.map(\.kind)
            try check(moveMsg.contains("按住拖动") && moveKinds.contains(.leftMouseDragged) && !moveKinds.contains(.mouseMoved) && held.hasHeldMouseButton,
                      "trusted held move emits pure leftMouseDragged")
            events.clear()
            let dragMsg = try await executor.perform(Action(kind: .drag, from: UnitPoint(400, 300), to: UnitPoint(650, 450), duration_ms: 80), frame: obs, hit: nil)
            let dragKinds = events.snapshot.map(\.kind)
            try check(dragMsg.contains("继续拖动") && dragKinds.contains(.leftMouseDragged) && !dragKinds.contains(.leftMouseDown) && !dragKinds.contains(.leftMouseUp) && held.hasHeldMouseButton,
                      "trusted held drag emits pure leftMouseDragged")
            _ = executor.releaseHeldMouseButtons()
        }

        // (b) Normal atomic drag & stroke 0ms external release aborts
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let releaser = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(35))
                _ = executor.releaseHeldMouseButtons()
            }
            let dragRes = try await executor.perform(Action(kind: .drag, from: UnitPoint(150, 200), to: UnitPoint(800, 600), duration_ms: 320), frame: obs, hit: nil)
            await releaser.value
            try check(dragRes == "已由语音松开鼠标" && events.snapshot.filter { $0.kind == .leftMouseUp }.count == 1 && !held.hasHeldMouseButton,
                      "trusted normal drag aborts on 0ms external release with 1 mouseUp")
        }
        do {
            let (executor, events, held, _) = makeMockExecutor()
            let releaser = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(45))
                _ = executor.releaseHeldMouseButtons()
            }
            let strokeAction = Action(kind: .stroke, duration_ms: 360, points: [UnitPoint(150, 200), UnitPoint(400, 350), UnitPoint(700, 500)])
            let strokeRes = try await executor.perform(strokeAction, frame: obs, hit: nil)
            await releaser.value
            try check(strokeRes == "已由语音松开鼠标" && events.snapshot.filter { $0.kind == .leftMouseUp }.count == 1 && !held.hasHeldMouseButton,
                      "trusted normal stroke aborts on 0ms external release with 1 mouseUp")
        }
    }
}
