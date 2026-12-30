import AppKit

@MainActor
enum ClickAlignmentTests {
    static func run() async throws {
        let practice = try Practice(draft: "草稿").render(includeAX: false)
        let bounds = CGRect(x: -1470, y: -100, width: 1470, height: 956)
        func frame(_ focus: CGRect?, role: String = "AXWebArea", id: CGWindowID = 9,
                   picture: Picture? = nil, secure: Bool = false, items: [AXItem] = []) -> Observation {
            let ax = AXContext(windowTitle: "示例", windowFrame: bounds, items: items, focusedRole: role,
                               secure: secure, focusedFrame: focus)
            return Observation(pid: 1, bundle: "test.window", name: "示例", windowID: id,
                               bounds: bounds, ax: ax, picture: picture ?? practice.picture, captured: Date(),
                               isDesktop: true, windowBounds: bounds)
        }
        let before = frame(nil)
        let tap = Action(kind: .click, x: 870, y: 812, count: 1, button: "left")
        let label = "示例动作"
        let initial = UnitPoint(870, 812).global(in: bounds)
        let control = CGRect(x: initial.x - 55, y: initial.y - 18, width: 110, height: 36)
        let expected = UnitPoint(Practice.send.center, in: practice.bounds).global(in: bounds)
        let destination = CGRect(x: expected.x - 48, y: expected.y - 14, width: 96, height: 28)
        let visible = VisualSearch.Line(value: "▶ 示例 动作", rect: destination, confidence: 1)
        func decide(_ lines: [VisualSearch.Line]?, action: Action = tap, target: String? = label,
                    in snapshot: Observation = before) -> ClickAlignment.Result {
            ClickAlignment.resolve(action, label: target, in: snapshot, lines: lines)
        }
        guard case let .corrected(adjusted) = decide([visible]) else { throw Failure.failed("correct a high click") }
        try check(adjusted.point == UnitPoint(expected, in: bounds), "align on a scaled secondary display")
        try check(adjusted.kind == tap.kind && adjusted.button == tap.button && adjusted.count == tap.count, "only location changes")
        try check(decide([visible], action: adjusted) == .original, "retain an accurate point")
        try check(decide(nil) == .original && decide([]) == .original, "no blocking on OCR")
        try check(decide([visible], target: nil) == .original, "icons have no text to align")
        try check(decide([visible], target: "示例") == .original, "do not infer target from a substring")
        let generic = ModelClient.directive(withElements: false, includeClickTarget: true)
        try check(generic.contains("\"target\"") && !generic.contains("click_element\",\"id"), "visual-only click schema")
        let passive = AXItem(id: 6, role: "AXStaticText", label: label, frame: destination, canPress: false)
        try check(LocalActionPlanner.namedControl("点击"+label, in: frame(nil, items: [passive])) == nil, "a static label is not an actionable control")
        let other = VisualSearch.Line(value: label, rect: destination.offsetBy(dx: -101, dy: 0), confidence: 1)
        try check(decide([visible, other]) == .original, "trust 1568px VLM point instead of aborting when duplicates are far from tap")
        let closeDupPt = UnitPoint(CGPoint(x: expected.x, y: expected.y - 20), in: bounds)
        let closeDupTap = Action(kind: .click, x: closeDupPt.x, y: closeDupPt.y, count: 1, button: "left")
        guard case let .corrected(snappedDup) = decide([visible, other], action: closeDupTap) else {
            throw Failure.failed("snap to nearest duplicate when within 24pt and >=12pt closer than runner-up")
        }
        try check(snappedDup.point == UnitPoint(expected, in: bounds), "nearest duplicate snap targets exact center")
        let far = VisualSearch.Line(value: label, rect: destination.offsetBy(dx: -550, dy: 0), confidence: 1)
        try check(decide([far]) == .original, "no long-distance retargeting")
        let weak = VisualSearch.Line(value: label, rect: destination, confidence: 0.2)
        try check(decide([weak]) == .original, "weak OCR cannot move a click")
        var hidden = before
        hidden.limitedSharing = true
        try check(decide([visible], in: hidden) == .original && decide([visible], in: frame(nil, secure: true)) == .original,
                  "never align against protected content")
        var outside = before
        outside.windowBounds = CGRect(x: bounds.minX, y: bounds.minY, width: 400, height: 400)
        try check(decide([visible], in: outside) == .original, "do not move into another window")
        for action in [Action(kind: .clickElement, id: 9), Action(kind: .click, x: 870, y: 812, button: "right"),
                       Action(kind: .click, x: 870, y: 812, count: 2), Action(kind: .scroll, x: 870, y: 812, dy: -100)] {
            try check(decide([visible], action: action) == .original, "only single visual taps are candidates")
        }
        for role in ["AXButton", "AXSearchField", "AXTextArea"] {
            let hit = AXItem(id: 1, role: role, label: label, frame: control, canPress: role == "AXButton")
            try check(decide([visible], in: frame(nil, items: [hit])) == .original, "keep native control")
        }
        let button = AXItem(id: 2, role: "AXButton", label: label, frame: destination, canPress: true)
        try check(decide(nil, in: frame(nil, items: [button])) == .corrected(adjusted), "native geometry needs no OCR")
        var reply = ReplyStream()
        let args = #"{"kind":"click","x":870,"y":812,"button":"left","count":1,"target":"示例动作"}"#
        let chunk: [String: Any] = ["choices": [["delta": ["tool_calls": [
            ["index": 0, "id": "item", "function": ["name": "operate", "arguments": args]]
        ]], "finish_reason": "tool_calls"]]]
        try reply.add(JSONSerialization.data(withJSONObject: chunk))
        try check(reply.thinkingMetadata().target == label, "same operator response supplies label")
        try check(try reply.action() == tap, "metadata cannot change the action")
        try check(ClickAlignment.sameTarget(before, before, action: adjusted), "stable target can proceed")
        try check(!ClickAlignment.sameTarget(before, frame(nil, id: 10), action: adjusted), "changed window invalidates proposal")
        let changedPicture = try Practice().render(includeAX: false).picture
        try check(!ClickAlignment.sameTarget(before, frame(nil, picture: changedPicture), action: adjusted), "changed target invalidates proposal")
        let focusOnly = frame(bounds)
        let feedback = ActionFeedback.compare(before: before, after: focusOnly, action: tap)
        try check(!feedback.changed && feedback.evidence == .unchanged, "web area focus alone is not success")
        var policy = ProgressGuard()
        _ = try policy.accept(feedback, before: before, action: tap)
        try check(policy.ineffective == 1 && policy.uselessRepeat(tap, in: focusOnly), "immediate recovery, no blind retry")
        policy.resetForModelEscalation()
        try check(policy.ineffective == 0 && policy.uselessRepeat(tap, in: focusOnly), "keep an ineffective point across planner changes")
        try check(!policy.uselessRepeat(adjusted, in: focusOnly), "a different control remains available")
        try check(!policy.uselessRepeat(tap, in: frame(nil, id: 10)), "the same point in another window is independent")
        let editor = frame(control, role: "AXSearchField")
        _ = try policy.accept(ActionFeedback.compare(before: before, after: editor, action: tap), before: before, action: tap)
        try check(!policy.uselessRepeat(tap, in: editor), "verified progress releases the previous point")
        try check(ActionFeedback.compare(before: before, after: editor, action: tap).evidence == .focus, "real editor focus")
        try check(ActionFeedback.compare(before: editor, after: editor, action: tap).evidence == .focusReady, "already focused editor")
        var now = 0, samples = 0
        let delayed = try await ActionFeedback.collect(before: before, action: tap, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: {
                samples += 1
                return samples == 1 ? focusOnly : frame(nil, id: 10)
            })
        try check(delayed.evidence == .window && delayed.samples == 2, "wait for actual navigation after a web focus change")
        try await remoteOutput()
        try await clickPacing(tap)
        print("PASS single-request click alignment, rejection, stale frame checks, focus and navigation feedback")
    }

    /// A control panel and its readout can be far apart on a scaled display.
    private static func remoteOutput() async throws {
        let display = CGRect(x: -1280, y: -80, width: 1280, height: 800)
        let window = CGRect(x: -1200, y: 0, width: 920, height: 640)
        let readout = CGRect(x: -700, y: 64, width: 240, height: 48)
        let controls = (0..<4).map { n in
            AXItem(id: n+1, role: "AXButton", label: "Option \(n)",
                   frame: CGRect(x: -1120 + n*80, y: 496, width: 64, height: 56), canPress: true)
        }
        func frame(_ value: Int, output: CGRect = readout, secure: Bool = false,
                   limited: Bool = false, expose: Bool = true) throws -> Observation {
            guard let c = CGContext(data: nil, width: 960, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw Failure.failed("readout bitmap")
            }
            c.scaleBy(x: 0.75, y: 0.75)
            c.setFillColor(CGColor.white)
            c.fill(CGRect(origin: .zero, size: display.size))
            c.setFillColor(CGColor.black)
            c.fill(CGRect(x: output.minX-display.minX+CGFloat(value*20), y: display.maxY-output.maxY+6,
                          width: 12, height: 36))
            let ax = AXContext(windowTitle: "Options", windowFrame: window, items: controls,
                               focusedRole: "AXGroup", secure: secure, focusedFrame: nil,
                               textRegions: expose ? [output] : [])
            return Observation(pid: 44, bundle: "test.panel", name: "Options", windowID: 7, bounds: display,
                               ax: ax, picture: try Picture(c.makeImage()!), captured: Date(),
                               limitedSharing: limited, isDesktop: true, windowBounds: window)
        }
        func collect(_ old: Observation, _ action: Action, _ frames: [Observation],
                     cost: Int = 120) async throws -> ActionFeedback {
            var clock = 0, index = 0
            return try await ActionFeedback.collect(before: old, action: action, settleMS: 180, practice: false,
                nowMS: { clock }, sleep: { clock += $0 }, observe: {
                    clock += cost
                    defer { index += 1 }
                    return frames[min(index, frames.count-1)]
                })
        }
        let initial = try frame(0), first = try frame(1), second = try frame(2)
        let tap = Action(kind: .clickElement, id: 1)
        var policy = ProgressGuard()
        for (i, index) in [0, 1, 0, 3, 2, 1, 3].enumerated() {
            let pt = UnitPoint(controls[index].frame.center, in: display)
            let action = i % 2 == 0 ? Action(kind: .clickElement, id: index+1) : Action(kind: .click, x: pt.x, y: pt.y)
            let old = try frame(i), new = try frame(i+1)
            let feedback = try await collect(old, action, [new])
            try check(feedback.evidence == .output && feedback.samples == 2, "stable readout after step \(i+1)")
            try check(try policy.accept(feedback, before: old, action: action) && policy.ineffective == 0,
                      "persistent output clears ineffective count")
            try check(!CompletionTracker.canContinueBatch(Action(kind: .key, keys: ["RETURN"]), after: action,
                before: old, feedback: feedback, reviewed: false, submitted: false), "readout cannot authorize queued keys")
        }
        let outside = try frame(1, output: CGRect(x: -256, y: 64, width: 240, height: 48))
        let blank = Action(kind: .click, x: 100, y: 980)
        for (action, frames) in [(tap, [first,second]), (tap, [first,initial]),
                                  (tap, [initial,first]), (tap, [outside]), (blank, [first]),
                                  (tap, [try frame(1,secure: true)]), (tap, [try frame(1,limited: true)]),
                                  (tap, [try frame(1,expose: false)])] {
            let feedback = try await collect(initial, action, frames)
            try check(!feedback.changed, "no credit for motion, unrelated, unconfirmed or protected changes")
        }
        let late = try await collect(initial, tap, [first], cost: 400)
        try check(!late.changed && late.samples == 1, "no extra capture beyond the deadline")
        let noise = try await collect(initial, tap, [first,second])
        for _ in 0..<4 { _ = try policy.accept(noise, before: initial, action: tap) }
        try rejects("background motion must still stop on step five") {
            _ = try policy.accept(noise, before: initial, action: tap)
        }
        try check(LiveClickReview.canReview(.output) &&
                  !LiveClickReview.canFinish(.init(kind:.finish, text:"done"), evidence:.output, refreshed:false, multiStep:false),
                  "live output needs explicit proof of completion")

        // Regression guards from 4-model audit:
        // 1. Newly mounted textRegion (absent from `before`) cannot falsely credit `.output`
        let unexposedBefore = try frame(0, expose: false)
        let newlyMounted = try await collect(unexposedBefore, tap, [first])
        try check(!newlyMounted.changed, "newly mounted toast/textRegion absent from before must not credit .output")

        // 2. Web AXLink and generic container AXGroup cannot credit remote `.output`
        let linkHit = AXItem(id: 90, role: "AXLink", label: "Banner", frame: controls[0].frame, canPress: true)
        let groupHit = AXItem(id: 91, role: "AXGroup", label: "Card", frame: controls[0].frame, canPress: true)
        for badHit in [linkHit, groupHit] {
            var clock = 0
            let rejected = try await ActionFeedback.collect(
                before: initial, action: tap, settleMS: 180, practice: false, hit: badHit,
                nowMS: { clock }, sleep: { clock += $0 }, observe: { clock += 120; return first }
            )
            try check(!rejected.changed, "excluded role \(badHit.role) must not credit remote .output")
        }

        // 3. Active window background animation between prior and after rejects `.output`,
        //    while animation OUTSIDE the active floating window (desktop behind Calculator) does NOT block `.output`
        func frameWithMotion(_ value: Int, bannerOffset: Int, outsideWindow: Bool = false, outputRect: CGRect = readout) throws -> Observation {
            guard let c = CGContext(data: nil, width: 960, height: 600, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw Failure.failed("motion bitmap")
            }
            c.scaleBy(x: 0.75, y: 0.75)
            c.setFillColor(CGColor.white)
            c.fill(CGRect(origin: .zero, size: display.size))
            c.setFillColor(CGColor.black)
            c.fill(CGRect(x: outputRect.minX-display.minX+CGFloat(value*20), y: display.maxY-outputRect.maxY+6,
                          width: 12, height: 36))
            if outsideWindow {
                // Background desktop animation strictly outside `window` (`x = -1200..-280`, so display x `1020..1240` is outside)
                c.fill(CGRect(x: 1020, y: 200 + CGFloat(bannerOffset * 90), width: 200, height: 140))
            } else {
                // Unrelated animating video block inside `window` (far from both controls and readout)
                c.fill(CGRect(x: 120 + CGFloat(bannerOffset * 40), y: 400, width: 160, height: 100))
            }
            let ax = AXContext(windowTitle: "Options", windowFrame: window, items: controls,
                               focusedRole: "AXGroup", secure: false, focusedFrame: nil,
                               textRegions: [outputRect])
            return Observation(pid: 44, bundle: "test.panel", name: "Options", windowID: 7, bounds: display,
                               ax: ax, picture: try Picture(c.makeImage()!), captured: Date(),
                               limitedSharing: false, isDesktop: true, windowBounds: window)
        }
        let motionBefore = try frameWithMotion(0, bannerOffset: 0)
        let motionPrior = try frameWithMotion(1, bannerOffset: 1)
        let motionAfter = try frameWithMotion(1, bannerOffset: 2)
        let motionRejected = try await collect(motionBefore, tap, [motionPrior, motionAfter])
        try check(!motionRejected.changed, "active window animation between prior and after blocks .output")

        let bgBefore = try frameWithMotion(0, bannerOffset: 0, outsideWindow: true)
        let bgPrior = try frameWithMotion(1, bannerOffset: 1, outsideWindow: true)
        let bgAfter = try frameWithMotion(1, bannerOffset: 2, outsideWindow: true)
        let bgAccepted = try await collect(bgBefore, tap, [bgPrior, bgAfter])
        try check(bgAccepted.evidence == .output && bgAccepted.changed,
                  "background animation outside floating window must not block .output")

        // 3b. Fit-to-text readout whose width grows horizontally on the same vertical band (e.g. SwiftUI Calculator)
        let narrowReadout = CGRect(x: -540, y: 64, width: 80, height: 48)
        let grownReadout = CGRect(x: -660, y: 64, width: 200, height: 48)
        let growBefore = try frame(0, output: narrowReadout)
        let growAfter = try frame(1, output: grownReadout)
        let growAccepted = try await collect(growBefore, tap, [growAfter])
        try check(growAccepted.evidence == .output && growAccepted.changed,
                  "expanding same-band readout still qualifies for .output")

        // 4. Magnetic small-control snap propagated via ClickTiming enables `.output` for slightly off-center tap
        let offPoint = UnitPoint(CGPoint(x: controls[0].frame.maxX + 6, y: controls[0].frame.midY), in: display)
        let offTap = Action(kind: .click, x: offPoint.x, y: offPoint.y)
        let timing = ClickTiming(start: 0)
        timing.recordResolvedTarget(point: controls[0].frame.center, hit: controls[0])
        var snapClock = 0
        let snapped = try await ActionFeedback.collect(
            before: initial, action: offTap, settleMS: 180, practice: false, clickTiming: timing, hit: nil,
            nowMS: { snapClock }, sleep: { snapClock += $0 }, observe: { snapClock += 120; return first }
        )
        try check(snapped.evidence == .output && snapped.changed,
                  "resolved magnetic snap target in ClickTiming synchronizes .output verification")

        // 5. CompletionTracker: 1-effect .output requires explicit verified evidence and cannot reset stalledReports
        var tracker = CompletionTracker()
        tracker.observed(tap, evidence: .output)
        let bareDone = Action(kind: .done, summary: "done")
        let verifiedDone = Action(kind: .done, summary: "done", completion: .verified, evidence: "readout shows 1")
        if case .reconsider = tracker.assess(bareDone, wholeGoal: false) {
            // expected
        } else {
            throw Failure.failed("1-effect .output must require explicit verified proof")
        }
        try check(tracker.assess(verifiedDone, wholeGoal: false) == .accept,
                  "1-effect .output accepts done with explicit verified evidence")
        var stallTracker = CompletionTracker()
        _ = stallTracker.assess(bareDone, wholeGoal: true)
        _ = stallTracker.assess(bareDone, wholeGoal: true)
        for _ in 0..<4 { stallTracker.observed(tap, evidence: .output) }
        try check(stallTracker.assess(bareDone, wholeGoal: true) == .unresolved,
                  ".output ticks alone must not clear CompletionTracker stalledReports")

        print("PASS seven distant output updates, animation, window boundaries and stall protection")
    }

    private static func clickPacing(_ tap: Action) async throws {
        func preview(_ action: Action, _ decision: Review.Decision = .allow, risk: RiskLevel = .low,
                     pace: Pace = .fast, isolated: Bool = true, strict: Bool = false, practice: Bool = false) -> Bool {
            CursorRoute.canPreview(action, review: Review(decision: decision, reason: "", risk: risk),
                pace: pace, privatePointer: isolated, strict: strict, practice: practice)
        }
        try check(preview(tap) && !preview(tap, .block) && !preview(tap, .confirm) &&
                  !preview(tap, risk: .high) && !preview(tap, isolated: false) &&
                  !preview(tap, strict: true) && !preview(tap, practice: true) &&
                  !preview(tap, pace: .balanced) && !preview(tap, pace: .precise),
                  "only preview unprompted fast private coordinate taps")
        for other in [Action(kind: .clickElement, id: 1), Action(kind: .click, x: 15, y: 31, count: 2),
                      Action(kind: .click, x: 15, y: 31, button: "right"), Action(kind: .move, x: 15, y: 31)] {
            try check(!preview(other), "never preview semantic clicks, gestures or hardware moves")
        }
        for (quiet, final, minimum) in [(0, true, 85), (60, true, 85), (135, true, 135), (60, false, 75)] {
            let pacing = ClickPacing(config: .init(clickQuietPeriodMs: quiet))
            let start = ContinuousClock.now
            try await pacing.afterMouseUp(final: final)
            let elapsed = start.duration(to: .now)
            try check(elapsed >= .milliseconds(minimum), "preserve hover, configured quiet period and inter-click gap")
        }
        let pacing = ClickPacing(config: .init(clickQuietPeriodMs: 2000))
        let settling = Task { try await pacing.afterMouseUp(final: true) }
        try await Task.sleep(for: .milliseconds(15))
        settling.cancel()
        do {
            try await settling.value
            throw Failure.failed("stop should cancel settling after mouse up")
        } catch is CancellationError {}
        pacing.cancel()
        try await pacing.waitIfNeeded()

        let timing = ClickTiming(start: 1_000_000)
        timing.mark(.focus, at: 3_250_000)
        timing.mark(.hit, at: 4_000_000)
        timing.mark(.settle, at: 89_000_000)
        let log = Timeline()
        let directory = URL(fileURLWithPath: ".build/clock-\(UUID().uuidString)", isDirectory: true)
        try log.setDirectory(directory)
        log.record("input.click", since: .init(), run: "fixture", step: 1, app: "", effect: "ok",
                   clickMS: timing.milliseconds)
        log.flush()
        guard let url = log.url, let row = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String:Any],
              let measured = row["click_ms"] as? [String:Double] else { throw Failure.failed("click timing JSON") }
        try check(measured == ["focus":2.25, "hit":0.75, "settle":85] && row["live_meta"] == nil,
                  "phase durations are numeric, disjoint and carry no UI contents")
        print("PASS private click preview eligibility, release timers, cancellation and click timeline")
    }
}
