import Foundation

@MainActor
enum LiveClickTimingTests {
    static func run() async throws {
        let before = try Practice().render()
        let focused = try Practice(focused: true).render()
        let tap = Action(kind: .click, x: 500, y: 810)
        let element = Action(kind: .clickElement, id: 1)

        func physicalClick(_ dwellMS: Int = 85) -> ClickTiming {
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
        let timing = physicalClick()
        let fast = try await probe(tap, timing, [focused])
        try check(baseline.times == [165] && fast.times == [80] && fast.evidence == .focus,
                  "85ms release dwell overlaps only the first probe for a verified click")
        try check(timing.milliseconds == ["beforeDown": 100, "pressed": 58, "settle": 85],
                  "consuming the dwell preserves independent click metrics")
        let reused = try await probe(tap, timing, [focused])
        try check(reused.times == baseline.times, "a second collection cannot reuse the first click")
        for dwell in [135, 165, 2000] {
            let result = try await probe(element, physicalClick(dwell), [focused])
            try check(result.times == [max(0, 165 - dwell)], "physical fallback respects the configured dwell")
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
            let result = try await probe(other, physicalClick(), [focused])
            try check(result.times == baseline.times, "no single-tap credit for other buttons or multi-clicks")
        }
        let key = try await probe(Action(kind: .key, keys: ["TAB"]), physicalClick(), [focused])
        let practice = try await probe(tap, physicalClick(), [focused], practice: true)
        try check(key.times == [25] && practice.times == [0], "unrelated feedback schedules remain intact")

        let slow = try await probe(tap, physicalClick(), [before, before, focused])
        let unchanged = try await probe(tap, physicalClick(2000), [before])
        try check(slow.times == [80, 260, 520] && slow.evidence == .focus &&
                  unchanged.times == [0, 260, 520] && unchanged.evidence == .unchanged,
                  "long dwell never consumes the late-navigation budget or fabricates progress")
        let shortest = try await probe(tap, physicalClick(), [before], settleMS: 100)
        let longest = try await probe(tap, physicalClick(), [before], settleMS: 1200)
        let costly = try await probe(tap, physicalClick(), [before], captureMS: 500)
        try check(shortest.times == [80, 165, 200] && longest.times == [80, 1200, 1460] &&
                  costly.times == [80], "respect the original upper bound including observation cost")

        let enabled = try Practice(draft: "x").render()
        let pixels = try await probe(Action(kind: .clickElement, id: 2), physicalClick(), [enabled])
        try check(pixels.evidence == .target && pixels.times == [80, 165],
                  "pixel-only feedback needs a later stability check")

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
