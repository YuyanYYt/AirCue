import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
enum LivePointerRouteTests {
    private final class PayloadRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [HIDEventPayload]()

        func append(_ payload: HIDEventPayload) {
            lock.withLock { items.append(payload) }
        }

        func snapshot() -> [HIDEventPayload] {
            lock.withLock { items }
        }

        func reset() {
            lock.withLock { items.removeAll() }
        }
    }

    static func run() async throws {
        try await testGuardsAndReleaseUnwinding()
        try testPointerRouteContractsAndTimeline()
        try await testNonTCCPointerIsolationAndOutputHitGuard()
        try await testPerformPointerRoutingWhenTrusted()
        print("PASS Live pointer route: click (system.restore) vs clickElement (AXPress/fallback) & privatePointer overlay")
    }

    private static func makeFixtureObservation(
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 800),
        items: [AXItem],
        secure: Bool = false,
        limitedSharing: Bool = false
    ) throws -> Observation {
        let picture = try Practice().render(includeAX: false).picture
        let ax = AXContext(
            windowTitle: "PointerRouteFixture",
            windowFrame: bounds,
            items: items,
            focusedRole: "AXWindow",
            secure: secure,
            focusedFrame: nil
        )
        return Observation(
            pid: 0,
            bundle: "test.pointer.route",
            name: "PointerRouteFixture",
            windowID: 0,
            bounds: bounds,
            ax: ax,
            picture: picture,
            captured: Date(),
            limitedSharing: limitedSharing,
            isDesktop: true,
            windowBounds: bounds
        )
    }

    private static func makeExecutor(
        isolated: Bool,
        recorder: PayloadRecorder,
        heldState: HeldInputState = HeldInputState()
    ) -> InputExecutor {
        let vi = VirtualInput(
            cgPoster: { _ in false },
            transport: { payload in
                recorder.append(payload)
                return noErr
            }
        )
        return InputExecutor(
            isolated: isolated,
            pacing: ClickPacing(config: PacingConfig(
                clickQuietPeriodMs: 0,
                keyboardQuietPeriodMs: 0,
                pointerQuietPeriodMs: 0,
                textEventMilliseconds: 0
            )),
            heldState: heldState,
            virtualInput: vi
        )
    }

    private static func testGuardsAndReleaseUnwinding() async throws {
        let recorder = PayloadRecorder()
        let held = HeldInputState()
        held.recordModifierDown(CGKeyCode(55), flag: .maskCommand)
        held.recordKeyDown(CGKeyCode(0))
        held.recordMouseDown(.left, at: CGPoint(x: 240, y: 320))

        let button = AXItem(id: 1, role: "AXButton", label: "Confirm",
                            frame: CGRect(x: 420, y: 360, width: 80, height: 36), canPress: true)
        let frame = try makeFixtureObservation(items: [button])
        let releaseExec = makeExecutor(isolated: true, recorder: recorder, heldState: held)
        let releaseMsg = try await releaseExec.perform(Action(kind: .release), frame: frame, hit: nil)
        try check(!releaseMsg.isEmpty && !held.hasHeldInput &&
                  recorder.snapshot().map(\.kind) == [.leftMouseUp, .keyUp, .flagsChanged],
                  ".release unwinds held mouse/key/modifier in balanced order without posting click")

        // Secure frame must fail closed with zero HID events.
        recorder.reset()
        let secureFrame = try makeFixtureObservation(items: [button], secure: true)
        let secureExec = makeExecutor(isolated: true, recorder: recorder)
        try await rejectsAsync("secure input blocks click dispatch") {
            _ = try await secureExec.perform(Action(kind: .click, x: 460, y: 472), frame: secureFrame, hit: nil)
        }
        try check(recorder.snapshot().isEmpty, "secure input posts zero HID events")

        // Without both AX and ScreenCapture access, perform fails closed with zero HID events.
        if !(AXIsProcessTrusted() && CGPreflightScreenCaptureAccess()) {
            recorder.reset()
            try await rejectsAsync("perform fails closed without AX/SC trust") {
                _ = try await secureExec.perform(Action(kind: .click, x: 460, y: 472), frame: frame, hit: nil)
            }
            try check(recorder.snapshot().isEmpty, "perform permission-gated fail-closed path posts zero HID events")
        }
        // performOnDisplay checks AX trust independently of ScreenCapture access.
        if !AXIsProcessTrusted() {
            recorder.reset()
            try await rejectsAsync("performOnDisplay fails closed without AX trust") {
                _ = try await secureExec.performOnDisplay(
                    Action(kind: .click, x: 460, y: 472),
                    displayBounds: frame.bounds,
                    ax: frame.ax,
                    pid: 0
                )
            }
            try check(recorder.snapshot().isEmpty, "performOnDisplay permission-gated fail-closed path posts zero HID events")
        }
    }

    private static func testPointerRouteContractsAndTimeline() throws {
        let tap = Action(kind: .click, x: 460, y: 472, count: 1, button: "left")
        let element = Action(kind: .clickElement, id: 1)
        let allow = Review(decision: .allow, reason: "", risk: .low)

        // 1. privatePointer cursor preview eligibility: coordinate click -> overlay preview allowed; clickElement / non-private -> disallowed
        try check(CursorRoute.canPreview(tap, review: allow, pace: .fast, privatePointer: true, strict: false, practice: false),
                  "privatePointer=true allows overlay preview for coordinate click")
        try check(!CursorRoute.canPreview(tap, review: allow, pace: .fast, privatePointer: false, strict: false, practice: false),
                  "privatePointer=false disallows overlay preview")
        try check(!CursorRoute.canPreview(element, review: allow, pace: .fast, privatePointer: true, strict: false, practice: false),
                  "clickElement never previews overlay glide as a coordinate tap")

        // 2. ClickTiming release dwell distinguishes physical system.restore click from AXPress clickElement
        let physical = ClickTiming(start: 0)
        physical.mark(.beforeDown, at: 50_000_000)
        physical.mark(.pressed, at: 108_000_000)
        physical.mark(.settle, at: 193_000_000)
        try check(physical.takeReleaseWaitMS(for: tap) == 85,
                  "physical click earns 85ms release dwell overlap")

        let axOnly = ClickTiming(start: 0)
        axOnly.mark(.hit, at: 12_000_000)
        try check(axOnly.takeReleaseWaitMS(for: element) == 0,
                  "AXPress delivery has zero physical mouse-up dwell")

        // 3. Sanitizer preserves click vs click_element boundary
        let sanitizedClickWithID = ReplyStream.sanitizeOperateArguments(#"{"kind":"click","x":460,"y":472,"id":1}"#)
        let decodedClick = try Core.parse(sanitizedClickWithID)
        try check(decodedClick.kind == .click && decodedClick.x == 460 && decodedClick.y == 472 && decodedClick.id == nil,
                  "click with redundant id normalizes to coordinate click")

        let sanitizedElem = ReplyStream.sanitizeOperateArguments(#"{"kind":"click_element","id":1}"#)
        let decodedElem = try Core.parse(sanitizedElem)
        try check(decodedElem.kind == .clickElement && decodedElem.id == 1,
                  "click_element with id stays semantic clickElement")

        let sanitizedElemXY = ReplyStream.sanitizeOperateArguments(#"{"kind":"click_element","x":460,"y":472}"#)
        let decodedElemXY = try Core.parse(sanitizedElemXY)
        try check(decodedElemXY.kind == .click && decodedElemXY.x == 460 && decodedElemXY.y == 472,
                  "click_element with coordinates but no id promotes to coordinate click")

        // 4. Timeline records overlay vs system.restore vs AXPress routes cleanly
        let dir = URL(fileURLWithPath: ".build/pointer-route-log-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let timeline = Timeline()
        try timeline.setDirectory(dir)
        let pt = CGPoint(x: 460, y: 378)
        timeline.record("cursor.move", since: .init(), run: "r1", step: 1, app: "test.pointer.route",
                        effect: "已到达目标", target: pt, cursorFrom: CGPoint(x: 100, y: 100), cursorTo: pt, route: "overlay")
        timeline.record("input.click", since: .init(), run: "r1", step: 1, app: "test.pointer.route",
                        effect: "系统点击并尝试还原指针，等待核对", target: pt, route: "system.restore")
        timeline.record("input.click_element", since: .init(), run: "r1", step: 2, app: "test.pointer.route",
                        effect: "已调用控件，等待核对", target: pt, route: "AXPress")
        timeline.flush()

        guard let logURL = timeline.url else {
            throw Failure.failed("missing timeline URL")
        }
        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
            .map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
        try check(lines.count == 3, "timeline recorded all 3 pointer route events")
        try check((lines[0]["input_route"] as? String) == "overlay" &&
                  (lines[1]["input_route"] as? String) == "system.restore" &&
                  (lines[2]["input_route"] as? String) == "AXPress",
                  "timeline preserves distinct overlay, system.restore, and AXPress routes")
    }

    private static func testNonTCCPointerIsolationAndOutputHitGuard() async throws {
        // 1. moveSystemDisplay isolation invariant (runs reliably without Accessibility TCC)
        let recorder = PayloadRecorder()
        let isolatedExec = makeExecutor(isolated: true, recorder: recorder)
        let systemExec = makeExecutor(isolated: false, recorder: recorder)
        let targetPt = CGPoint(x: 320, y: 240)

        try isolatedExec.moveSystemDisplay(targetPt)
        try check(recorder.snapshot().isEmpty,
                  "isolated moveSystemDisplay suppresses raw HID mouseMoved events")

        try systemExec.moveSystemDisplay(targetPt)
        let moved = recorder.snapshot()
        try check(moved.map(\.kind) == [.mouseMoved] && moved.first?.location == targetPt,
                  "non-isolated moveSystemDisplay posts mouseMoved at target")

        // 2. CursorRoute duration scaling & smoothstep clamping
        let route = CursorRoute(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 400, y: 300))
        try check(route.duration(for: .balanced) == route.milliseconds &&
                  route.duration(for: .fast) < route.milliseconds &&
                  route.duration(for: .fast) >= 45,
                  "CursorRoute fast pace shortens glide duration cleanly")
        try check(route.point(at: -0.5) == route.start &&
                  route.point(at: 0.5) == CGPoint(x: 200, y: 150) &&
                  route.point(at: 1.5) == route.end,
                  "CursorRoute clamps endpoints and reaches midpoint at t=0.5")

        // 3. ActionFeedback.collect explicit `hit:` guard for remote `.output` evidence (no TCC required)
        let display = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let window = CGRect(x: 40, y: 40, width: 920, height: 720)
        let readout = CGRect(x: 120, y: 80, width: 220, height: 48)
        let buttonRect = CGRect(x: 680, y: 520, width: 72, height: 48)
        let pressableHit = AXItem(id: 1, role: "AXButton", label: "Trigger", frame: buttonRect, canPress: true)
        let passiveHit = AXItem(id: 2, role: "AXStaticText", label: "Label", frame: buttonRect, canPress: false)
        let tapPt = UnitPoint(buttonRect.center, in: display)
        let tap = Action(kind: .click, x: tapPt.x, y: tapPt.y)

        func makeOutputFrame(_ value: Int, items: [AXItem]) throws -> Observation {
            guard let ctx = CGContext(data: nil, width: 1000, height: 800, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw Failure.failed("output hit bitmap")
            }
            ctx.setFillColor(CGColor.white)
            ctx.fill(display)
            ctx.setFillColor(CGColor.black)
            ctx.fill(CGRect(x: readout.minX + CGFloat(value * 24), y: display.maxY - readout.maxY + 6,
                            width: 14, height: 34))
            let ax = AXContext(windowTitle: "OutputHitFixture", windowFrame: window, items: items,
                               focusedRole: "AXGroup", secure: false, focusedFrame: nil,
                               textRegions: [readout])
            return Observation(pid: 88, bundle: "test.output.hit", name: "OutputHitFixture", windowID: 12,
                               bounds: display, ax: ax, picture: try Picture(ctx.makeImage()!),
                               captured: Date(), limitedSharing: false, isDesktop: true, windowBounds: window)
        }

        let emptyBefore = try makeOutputFrame(0, items: [])
        let nextFrame = try makeOutputFrame(1, items: [])
        func collectWithHit(_ old: Observation, _ new: Observation, hit: AXItem?) async throws -> ActionFeedback {
            var clock = 0
            return try await ActionFeedback.collect(
                before: old, action: tap, settleMS: 180, practice: false, hit: hit,
                nowMS: { clock }, sleep: { clock += $0 }, observe: { clock += 120; return new }
            )
        }

        let hitAccepted = try await collectWithHit(emptyBefore, nextFrame, hit: pressableHit)
        try check(hitAccepted.evidence == .output && hitAccepted.changed,
                  "explicit pressable hit enables remote .output verification even without items snapshot")

        let populatedBefore = try makeOutputFrame(0, items: [pressableHit])
        let populatedNext = try makeOutputFrame(1, items: [pressableHit])
        let passiveRejected = try await collectWithHit(populatedBefore, populatedNext, hit: passiveHit)
        try check(!passiveRejected.changed && passiveRejected.evidence != .output,
                  "non-pressable explicit hit overrides items snapshot and blocks .output")

        let protectedRejected = try await collectWithHit(populatedBefore, populatedNext, hit: AXItem.protectedInput(at: buttonRect.center))
        try check(!protectedRejected.changed && protectedRejected.evidence != .output,
                  "protected explicit hit overrides items snapshot and blocks .output")
    }

    private static func testPerformPointerRoutingWhenTrusted() async throws {
        guard AXIsProcessTrusted() && CGPreflightScreenCaptureAccess() else {
            print("SKIP LivePointerRouteTests.testPerformPointerRoutingWhenTrusted (requires Accessibility + ScreenCapture trust)")
            return
        }

        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        // Small pressable AXButton centered at (450, 380), unit coords (450, 475)
        let smallButton = AXItem(id: 1, role: "AXButton", label: "Action",
                                 frame: CGRect(x: 426, y: 364, width: 48, height: 32), canPress: true)
        // Pressable AXLink centered at (200, 200), unit coords (200, 250)
        let linkItem = AXItem(id: 2, role: "AXLink", label: "Details",
                              frame: CGRect(x: 160, y: 184, width: 80, height: 32), canPress: true)
        // Editable AXTextField centered at (500, 600), unit coords (500, 750)
        let textField = AXItem(id: 3, role: "AXTextField", label: "Query",
                               frame: CGRect(x: 380, y: 584, width: 240, height: 32), canPress: false)

        let frame = try makeFixtureObservation(bounds: bounds, items: [smallButton, linkItem, textField], limitedSharing: false)
        let limitedFrame = try makeFixtureObservation(bounds: bounds, items: [smallButton, linkItem, textField], limitedSharing: true)

        let recorder = PayloadRecorder()
        let privateExec = makeExecutor(isolated: true, recorder: recorder)
        let systemExec = makeExecutor(isolated: false, recorder: recorder)

        // 1. Coordinate `click` with isolated=true (system.restore) & preferAX=true over AXButton:
        //    MUST NOT short-circuit to AXPress; MUST dispatch .mouseMoved -> .leftMouseDown -> .leftMouseUp
        recorder.reset()
        let tapCoord = Action(kind: .click, x: 450, y: 475, count: 1, button: "left")
        let privateResult = try await privateExec.perform(tapCoord, frame: frame, hit: nil, preferAX: true)
        let privatePayloads = recorder.snapshot()
        try check(privateResult == "系统点击并尝试还原指针，等待核对",
                  "isolated click returns system.restore feedback: \(privateResult)")
        try check(privatePayloads.map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp] &&
                  privatePayloads.allSatisfy { $0.clickState == 1 && $0.location == CGPoint(x: 450, y: 380) },
                  "coordinate click dispatches full VirtualInput sequence even when preferAX=true")

        // 2. Coordinate `click` with isolated=false (system):
        recorder.reset()
        let systemResult = try await systemExec.perform(tapCoord, frame: frame, hit: nil, preferAX: true)
        let systemPayloads = recorder.snapshot()
        try check(systemResult == "系统点击，等待核对" &&
                  systemPayloads.map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp],
                  "non-isolated click returns system feedback and dispatches VirtualInput sequence")

        // 3. Magnetic small-control snap vs preservePoint:
        //    Click at (458, 480) -> global (458, 384), 8.94pt away from smallButton.center (450, 380)
        let offCenterTap = Action(kind: .click, x: 458, y: 480, count: 1, button: "left")
        recorder.reset()
        _ = try await privateExec.perform(offCenterTap, frame: frame, hit: nil, preferAX: true, preservePoint: false)
        try check(recorder.snapshot().allSatisfy { $0.location == smallButton.frame.center },
                  "preservePoint=false magnetically snaps nearby click to smallButton center")

        recorder.reset()
        _ = try await privateExec.perform(offCenterTap, frame: frame, hit: nil, preferAX: true, preservePoint: true)
        try check(recorder.snapshot().allSatisfy { $0.location == CGPoint(x: 458, y: 384) },
                  "preservePoint=true keeps exact coordinate without snapping")

        // 4. `clickElement` on AXButton (`limitedSharing: false`):
        //    Synthetic item has no live AXUIElement identity, so press() returns .notDispatched and falls back to VirtualInput.
        recorder.reset()
        let elemButton = Action(kind: .clickElement, id: 1)
        let elemFallback = try await privateExec.perform(elemButton, frame: frame, hit: nil, preferAX: true)
        try check(elemFallback == "系统点击并尝试还原指针，等待核对" &&
                  recorder.snapshot().map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp] &&
                  recorder.snapshot().allSatisfy { $0.location == smallButton.frame.center },
                  "clickElement falls back cleanly to VirtualInput when AXPress is notDispatched")

        // 5. `clickElement` on limitedSharing=true refuses coordinate fallback with zero HID events
        recorder.reset()
        try await rejectsAsync("limitedSharing refuses coordinate click fallback") {
            _ = try await privateExec.perform(elemButton, frame: limitedFrame, hit: nil, preferAX: true)
        }
        try check(recorder.snapshot().isEmpty, "limitedSharing blocks VirtualInput fallback")

        // 6. `clickElement` on AXLink (canPress=true) skips AXPress and routes directly to VirtualInput
        recorder.reset()
        let elemLink = Action(kind: .clickElement, id: 2)
        let linkResult = try await privateExec.perform(elemLink, frame: frame, hit: nil, preferAX: true)
        try check(linkResult == "系统点击并尝试还原指针，等待核对" &&
                  recorder.snapshot().map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp] &&
                  recorder.snapshot().allSatisfy { $0.location == linkItem.frame.center },
                  "clickElement on AXLink skips AXPress and dispatches VirtualInput")

        // 7. `clickElement` on AXTextField skips AXPress (`!editable`) and dispatches VirtualInput when !limitedSharing
        recorder.reset()
        let elemField = Action(kind: .clickElement, id: 3)
        let fieldResult = try await privateExec.perform(elemField, frame: frame, hit: nil, preferAX: true)
        try check(fieldResult == "系统点击并尝试还原指针，等待核对" &&
                  recorder.snapshot().map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp] &&
                  recorder.snapshot().allSatisfy { $0.location == textField.frame.center },
                  "clickElement on AXTextField dispatches VirtualInput when screen sharing is active")

        // 8. Double-click & right-click payload sequences
        recorder.reset()
        let doubleTap = Action(kind: .click, x: 450, y: 475, count: 2, button: "left")
        _ = try await privateExec.perform(doubleTap, frame: frame, hit: nil, preferAX: true)
        let dbl = recorder.snapshot()
        try check(dbl.map(\.kind) == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp] &&
                  dbl.map(\.clickState) == [1, 1, 1, 2, 2],
                  "double-click emits incremented clickState sequence")

        recorder.reset()
        let rightTap = Action(kind: .click, x: 450, y: 475, count: 1, button: "right")
        _ = try await privateExec.perform(rightTap, frame: frame, hit: nil, preferAX: true)
        try check(recorder.snapshot().map(\.kind) == [.mouseMoved, .rightMouseDown, .rightMouseUp],
                  "right-click dispatches right mouse events")

        // 9. `move` with onGlide: isolated=true (overlay) posts zero intermediate moves; isolated=false (system) posts intermediate moves
        var indicatorPoints = [CGPoint]()
        recorder.reset()
        let moveAction = Action(kind: .move, x: 700, y: 500, speed: 900)
        _ = try await privateExec.perform(
            moveAction,
            frame: frame,
            hit: nil,
            currentCursor: CGPoint(x: 100, y: 100),
            onGlide: { from, to, _, stepSystem in
                let mid = CGPoint(x: (from.x + to.x) * 0.5, y: (from.y + to.y) * 0.5)
                try stepSystem?(mid)
                try stepSystem?(to)
            },
            moveIndicator: { indicatorPoints.append($0) }
        )
        try check(indicatorPoints.count >= 2 && recorder.snapshot().map(\.kind) == [.mouseMoved],
                  "isolated move glides overlay indicator without intermediate HID mouseMoved events")

        recorder.reset()
        indicatorPoints.removeAll()
        _ = try await systemExec.perform(
            moveAction,
            frame: frame,
            hit: nil,
            currentCursor: CGPoint(x: 100, y: 100),
            onGlide: { from, to, _, stepSystem in
                let mid = CGPoint(x: (from.x + to.x) * 0.5, y: (from.y + to.y) * 0.5)
                try stepSystem?(mid)
                try stepSystem?(to)
            },
            moveIndicator: { indicatorPoints.append($0) }
        )
        try check(recorder.snapshot().count == 3 && recorder.snapshot().allSatisfy { $0.kind == .mouseMoved },
                  "non-isolated move posts intermediate HID mouseMoved events during glide")
    }

    private static func rejectsAsync(_ name: String, _ block: () async throws -> Void) async throws {
        do {
            try await block()
        } catch {
            return
        }
        throw Failure.failed("expected rejection: \(name)")
    }
}
