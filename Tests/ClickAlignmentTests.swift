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
        try check(decide([visible, other]) == .ambiguous, "do not guess between nearby duplicates")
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
        try await clickPacing(tap)
        print("PASS single-request click alignment, rejection, stale frame checks, focus and navigation feedback")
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
        for (quiet, final, minimum) in [(0, true, 85), (60, true, 85), (135, true, 135), (60, false, 160)] {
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
