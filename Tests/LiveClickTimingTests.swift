import Foundation

@MainActor
enum LiveClickTimingTests {
    static func run() async throws {
        let before = try Practice().render()
        let focused = try Practice(focused: true).render()
        let tap = Action(kind: .click, x: 500, y: 810)
        let element = Action(kind: .clickElement, id: 1)

        func physicalClick(_ dwellMS: Int = 20) -> ClickTiming {
            let timing = ClickTiming(start: 0)
            timing.mark(.beforeDown, at: 100_000_000)
            timing.mark(.pressed, at: 158_000_000)
            timing.mark(.settle, at: UInt64(158 + dwellMS) * 1_000_000)
            return timing
        }

        // Timestamps relative to the return from InputExecutor.perform.
        func probe(_ action: Action, _ timing: ClickTiming?, _ frames: [Observation],
                   settleMS: Int = 260, practice: Bool = false, captureMS: Int = 0)
            async throws -> (times: [Int], evidence: ActionFeedback.Evidence) {
            var now = 0, times = [Int]()
            let feedback = try await ActionFeedback.collect(
                before: before, action: action, settleMS: settleMS, practice: practice, clickTiming: timing,
                nowMS: { now }, sleep: { now += $0 }, observe: {
                    times.append(now)
                    now += captureMS
                    return frames[min(times.count, frames.count) - 1]
                })
            try check(feedback.samples == times.count, "one counted sample per observation")
            return (times, feedback.evidence)
        }

        let baseline = try await probe(tap, nil, [focused])
        let timing = physicalClick(20)
        let fast = try await probe(tap, timing, [focused])
        try check(baseline.times == [35] && fast.times == [15] && fast.evidence == .focus,
                  "20ms release dwell overlaps the 35ms ultraFast click first probe cleanly")
        try check(timing.milliseconds == ["beforeDown": 100, "pressed": 58, "settle": 20],
                  "consuming the dwell preserves independent click metrics")
        let reused = try await probe(tap, timing, [focused])
        try check(reused.times == baseline.times, "a second collection cannot reuse the first click")
        for dwell in [15, 35, 85, 2000] {
            let result = try await probe(element, physicalClick(dwell), [focused])
            try check(result.times == [max(0, 35 - dwell)], "physical fallback respects the configured dwell under ultraFast")
        }

        let ax = ClickTiming(start: 0)
        ax.mark(.hit, at: 40_000_000)
        let axResult = try await probe(element, ax, [focused])
        let interrupted = ClickTiming(start: 0)
        interrupted.mark(.pressed, at: 100_000_000)
        let unfinished = try await probe(tap, interrupted, [focused])
        try check(axResult.times == baseline.times && unfinished.times == baseline.times,
                  "AX delivery and interrupted release have no completed physical dwell")
        for other in [Action(kind: .click, x: 500, y: 810, count: 2),
                      Action(kind: .click, x: 500, y: 810, count: 3),
                      Action(kind: .click, x: 500, y: 810, button: "right"),
                      Action(kind: .click, x: 500, y: 810, button: "middle")] {
            let result = try await probe(other, physicalClick(20), [focused])
            try check(result.times == baseline.times, "no single-tap credit for other buttons or multi-clicks")
        }
        let key = try await probe(Action(kind: .key, keys: ["TAB"]), physicalClick(20), [focused])
        let scroll = try await probe(Action(kind: .scroll, x: 500, y: 500, dy: -20), physicalClick(20), [focused])
        let pasteTable = try await probe(Action(kind: .pasteTable, rows: [["A", "B"], ["1", "2"]]), physicalClick(20), [focused])
        let practice = try await probe(tap, physicalClick(20), [focused], practice: true)
        try check(key.times == [12] && scroll.times == [20, 65] && pasteTable.times == [65] && practice.times == [0],
                  "ultraFast key (12ms), scroll (20ms+stability), pasteTable (65ms) and practice (0ms) schedules remain intact")

        let slow = try await probe(tap, physicalClick(20), [before, before, focused])
        let unchanged = try await probe(tap, physicalClick(2000), [before])
        try check(slow.times == [15, 110, 200] && slow.evidence == .focus &&
                  unchanged.times == [0, 110, 200] && unchanged.evidence == .unchanged,
                  "long dwell never consumes the ultraFast late-navigation budget (240ms) or fabricates progress")
        let shortest = try await probe(tap, physicalClick(20), [before], settleMS: 100)
        let longest = try await probe(tap, physicalClick(20), [before], settleMS: 1200)
        let costly = try await probe(tap, physicalClick(20), [before], captureMS: 500)
        try check(shortest.times == [15, 110, 200] && longest.times == [15, 110, 200] &&
                  costly.times == [15], "ultraFast ceiling bounds unchanged probes to 240ms and honors costly observation deadline")

        // Web/navigation frame raises unchanged deadline from 240ms to 260ms
        let webBefore = Observation(
            pid: before.pid, bundle: before.bundle, name: before.name, windowID: before.windowID, bounds: before.bounds,
            ax: AXContext(windowTitle: before.ax.windowTitle, windowFrame: before.ax.windowFrame,
                          items: [AXItem(id: 1, role: "AXLink", label: "Next", frame: CGRect(x: 450, y: 780, width: 100, height: 40), canPress: true)],
                          focusedRole: "AXWebArea", secure: false, focusedFrame: nil),
            picture: before.picture, captured: before.captured
        )
        var webNow = 0, webTimes = [Int]()
        let webFb = try await ActionFeedback.collect(
            before: webBefore, action: tap, settleMS: 260, practice: false, clickTiming: physicalClick(20),
            nowMS: { webNow }, sleep: { webNow += $0 }, observe: { webTimes.append(webNow); return webBefore }
        )
        try check(webFb.evidence == .unchanged && webTimes == [15, 110, 200] && webNow == 200,
                  "web navigation ultraFast probe schedule preserves 260ms budget")

        let enabled = try Practice(draft: "x").render()
        let pixels = try await probe(Action(kind: .clickElement, id: 2), physicalClick(20), [enabled])
        try check(pixels.evidence == .target && pixels.times == [15, 60],
                  "pixel-only feedback below fast-advance threshold needs a +45ms stability check (15ms -> 60ms)")

        let cancelled = Task { @MainActor in
            try await ActionFeedback.collect(
                before: before, action: tap, settleMS: 260, practice: false, clickTiming: physicalClick(),
                nowMS: { 0 }, sleep: { _ in withUnsafeCurrentTask { $0?.cancel() } },
                observe: { throw Failure.failed("cancelled click should never capture a frame") })
        }
        do {
            _ = try await cancelled.value
            throw Failure.failed("cancellation while awaiting click feedback must propagate")
        } catch is CancellationError {}
        print("PASS single-click release overlap, sampling deadlines and cancellation")
    }
}
