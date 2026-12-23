import AppKit

@MainActor enum LiveSceneTests {
    private typealias Surface = LiveSceneSampler.Surface

    @MainActor private final class Scene {
        let surface = Surface(pid: 47, window: 21,
                              bounds: CGRect(x: -1420, y: 50, width: 1320, height: 620),
                              display: CGRect(x: -1440, y: 0, width: 1440, height: 720))
        var current: Surface?
        var image: Picture
        var count = 0
        var pause = false
        var pauseFocus = false
        var focusAllowed = true
        var resume: CheckedContinuation<Void, Never>?
        var items: [AXItem] = []
        var secure = false
        var limited = false
        var age: TimeInterval = 0

        init() throws {
            image = try Self.picture(1536)
            current = surface
        }
        static func picture(_ width: Int, reversed: Bool = false, blank: Bool = false,
                            background: Bool = false) throws -> Picture {
            guard let context = CGContext(data: nil, width: width, height: width / 2, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
            else { throw Failure.failed("live scene bitmap") }
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: width / 2))
            if !blank {
                context.setFillColor(gray: 1, alpha: 1)
                context.fill(CGRect(x: reversed ? width / 2 : 0, y: 0, width: width / 2, height: width / 2))
                if background {
                    context.setFillColor(gray: 0, alpha: 1)
                    context.fill(CGRect(x: 0, y: 0, width: width / 4, height: width / 2))
                }
            }
            guard let image = context.makeImage() else { throw Failure.failed("live scene image") }
            return try Picture(image)
        }
        func checkFocus() async -> Bool {
            if pauseFocus {
                pauseFocus = false
                await withCheckedContinuation { resume = $0 }
                resume = nil
            }
            return focusAllowed
        }

        func read(as replacement: Surface? = nil) async -> Observation {
            count += 1
            if pause {
                pause = false
                await withCheckedContinuation { resume = $0 }
                resume = nil
            }
            let surface = replacement ?? self.surface
            let ax = AXContext(windowTitle: "", windowFrame: surface.bounds, items: items,
                               focusedRole: "", secure: secure, focusedFrame: nil)
            return Observation(pid: surface.pid, bundle: "test.scene", name: "", windowID: surface.window,
                               bounds: surface.display, ax: ax, picture: image, captured: Date().addingTimeInterval(-age),
                               limitedSharing: limited, isDesktop: true, windowBounds: surface.bounds)
        }
    }

    private static func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard .now < deadline else { throw Failure.failed(message) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func run() async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() },
                                       foreground: { scene.current })
        defer { sampler.stop() }
        var previews = [CGImage]()
        var events = 0
        sampler.onFrame = { previews.append($0); return true }
        sampler.onMetric = { stage, _, _ in if stage == "live.frame" { events += 1 } }
        var prefs = Preferences()
        prefs.useWebRTCSpeechChannel = true
        prefs.allowWebRTCScreen = false
        sampler.start(prefs: prefs)
        sampler.request(.speech)
        await Task.yield()
        try check(scene.count == 0, "screen sharing disabled")
        prefs.allowWebRTCScreen = true
        sampler.start(prefs: prefs)
        await Task.yield()
        try check(scene.count == 0, "idle startup never samples")
        let pid = scene.surface.pid
        func sample(_ reason: LiveSceneSampler.Reason) async throws {
            let before = events
            sampler.request(reason)
            try await waitFor("live sample completed") { events > before }
        }

        sampler.request(.window)
        sampler.request(.result)
        try await sample(.speech)
        try check(scene.count == 1 && previews.count == 1, "burst coalesced")
        try check(previews[0].width == 768 && previews[0].height == 384, "bounded video dimensions")
        try check(sampler.takeFreshFrame(for: pid)?.picture.image.width == 1536, "unscaled executor frame")
        try check(sampler.takeFreshFrame(for: pid) == nil, "prefetch consumed once")

        scene.image = try Scene.picture(1024)
        try await sample(.window)
        try check(previews.count == 1, "identical content at a different scale")
        try check(sampler.takeFreshFrame(for: pid + 1) == nil && sampler.takeFreshFrame(for: pid) == nil,
                  "different target invalidates prefetch")
        scene.image = try Scene.picture(1024, reversed: true)
        try await sample(.result)
        try check(previews.count == 2 && sampler.takeFreshFrame(for: pid) == nil, "changed result, no speculative reuse")
        try await sample(.window)
        scene.current = nil
        try check(sampler.takeFreshFrame(for: pid) == nil, "permission loss invalidates prefetch")
        scene.current = scene.surface
        try await sample(.window)
        try await Task.sleep(for: .milliseconds(340))
        try check(sampler.takeFreshFrame(for: pid) == nil && scene.count == 5, "expires without resampling")

        scene.secure = true
        try await sample(.speech)
        scene.secure = false
        scene.limited = true
        try await sample(.window)
        scene.limited = false
        scene.age = 2
        try await sample(.speech)
        scene.age = 0
        scene.image = try Scene.picture(1024, blank: true)
        try await sample(.speech)
        try check(previews.count == 2 && sampler.takeFreshFrame(for: pid) == nil, "reject protected, stale, blank frames")

        scene.image = try Scene.picture(1024)
        scene.pause = true
        let before = events
        sampler.request(.speech)
        try await waitFor("capture started") { scene.resume != nil }
        scene.current = Surface(pid: pid, window: scene.surface.window + 1, bounds: scene.surface.bounds,
                                display: scene.surface.display)
        scene.resume?.resume()
        try await waitFor("changed window discarded") { events > before }
        try check(previews.count == 2 && sampler.takeFreshFrame(for: pid) == nil, "same process switched windows")

        scene.current = scene.surface
        scene.pause = true
        sampler.request(.speech)
        try await waitFor("old capture started") { scene.resume != nil }
        sampler.stop()
        sampler.start(prefs: prefs)
        scene.resume?.resume()
        try await sample(.speech)
        try await waitFor("old capture ended") { scene.resume == nil }
        try check(previews.count == 3 && sampler.takeFreshFrame(for: pid) != nil, "late capture cannot revive old session")
        scene.pause = true
        sampler.request(.speech)
        try await waitFor("superseded capture started") { scene.resume != nil }
        scene.image = try Scene.picture(1024, reversed: true)
        sampler.request(.window)
        sampler.request(.result)
        scene.resume?.resume()
        try await waitFor("latest event wins") { previews.count == 4 }
        try check(sampler.takeFreshFrame(for: pid) == nil, "superseded speech cannot be reused after a result")
        sampler.onFrame = { [weak sampler] preview in
            previews.append(preview)
            sampler?.stop()
            return true
        }
        scene.image = try Scene.picture(1024)
        sampler.request(.speech)
        try await waitFor("reentrant stop") { previews.count == 5 }
        sampler.request(.window)
        await Task.yield()
        try check(previews.count == 5 && sampler.takeFreshFrame(for: pid) == nil, "stop clears all state")
        try check(sampler.takeEvidence() == nil, "reentrant stop revokes the submitted frame")
        try await clickEvidence(prefs)
        try await feedback(prefs)
        print("PASS Live frame safety, one-use evidence, dynamic background, feedback reuse")
    }

    private static func clickEvidence(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() }, foreground: { scene.current },
                                       focusClear: { _ in await scene.checkFocus() })
        sampler.start(prefs: prefs)
        defer { sampler.stop() }
        var accepted = true
        var frameCount = 0
        var events = 0
        sampler.onFrame = { _ in frameCount += 1; return accepted }
        sampler.onMetric = { _, _, _ in events += 1 }
        func sample(_ reason: LiveSceneSampler.Reason) async throws {
            let before = events
            sampler.request(reason)
            try await waitFor("await click evidence") { events > before }
        }
        let tap = Action(kind: .click, x: 500, y: 500)
        let point = UnitPoint(500,500).global(in:scene.surface.display)
        let rect = CGRect(x:point.x-50,y:point.y-22,width:100,height:44)
        scene.items = [AXItem(id:1, role:"AXButton", label:"本月", frame:rect, canPress:true)]
        try await sample(.speech)
        try await sample(.speechEnd)
        try check(frameCount == 2, "a static page gets a final speech frame even if the first RTP packet was lost")
        guard let first = sampler.takeEvidence() else { throw Failure.failed("missing first click evidence") }
        let current = await scene.read()
        try check(first.surface.pid == scene.surface.pid && first.permits(tap, in: current) &&
                  sampler.takeEvidence() == nil, "valid speech yields one token on a negative-origin display")
        let job = LiveRequest(epoch:1, utterance:"看看本月记录",
                              decision:.init(kind:.click, text:"本月", point:UnitPoint(500,500)),
                              callID:"first",anchor:.init())
        let candidate = LiveTapProposal(request:job,source:first)
        let sent = LiveTapRecord(in:current, at:point, control: first.controlBounds("本月",at:point,in:current,hit:nil))
        try check(candidate.candidate(in:current,after:nil) == tap && candidate.candidate(in:current,after:sent) == nil,
                  "a delivered tap is not replayed by either model")
        try check(sent.repeats(Action(kind:.click,x:505,y:500),in:current) &&
                  sent.repeats(Action(kind:.click,x:525,y:500),in:current) &&
                  !sent.repeats(Action(kind:.click,x:650,y:500),in:current), "new target remains available")
        let mistaken = LiveRequest(epoch:1,utterance:job.utterance,
                                   decision:.init(kind:.click,text:"不存在的目标",point:UnitPoint(500,500)),
                                   callID:"mistaken",anchor:.init())
        try check(LiveTapProposal(request:mistaken,source:first).candidate(in:current,after:nil) == nil,
                  "a valid-looking location without the named control cannot be dispatched")
        let wrong = AXItem(id:2, role:"AXButton", label:"另一个操作", frame:rect, canPress:true)
        let line = VisualSearch.Line(value:"本 月",rect:rect,confidence:0.94)
        try check(!LiveControlEvidence.supports("本月",at:point,in:current,hit:wrong,lines:[line]),
                  "a contradictory native hit supersedes text recognition")
        scene.items = []
        let noAX = await scene.read()
        try check(LiveControlEvidence.supports("本月",at:point,in:noAX,lines:[line]) &&
                  !LiveControlEvidence.supports("本月",at:point,in:noAX,lines:nil) &&
                  !LiveControlEvidence.supports("本月",at:point,in:noAX,lines:[line,line]) &&
                  !LiveControlEvidence.supports("本月",at:point,in:noAX,lines:[.init(value:"本月",rect:rect,confidence:0.1)]) &&
                  !LiveControlEvidence.supports("本月",at:point,in:noAX,lines:[.init(value:"本月",rect:rect.offsetBy(dx:125,dy:0),confidence:1)]),
                  "only unique, reliable, overlapping local text backs a visual click")
        let disallowed = [Action(kind: .click, x: 500, y: 10), Action(kind: .click, x: 500, y: 500, count: 2),
                          Action(kind: .click, x: 500, y: 500, button: "right"), Action(kind: .click, x: 1001, y: 500),
                          Action(kind: .clickElement, id: 1), Action(kind: .key, keys: ["RETURN"])]
        try check(disallowed.allSatisfy { !first.permits($0, in: current) }, "only in-window single left taps")
        let s = scene.surface
        for surface in [
            Surface(pid: s.pid + 1, window: s.window, bounds: s.bounds, display: s.display),
            Surface(pid: s.pid, window: s.window + 1, bounds: s.bounds, display: s.display),
            Surface(pid: s.pid, window: s.window, bounds: s.bounds.offsetBy(dx: 4, dy: 0), display: s.display),
            Surface(pid: s.pid, window: s.window, bounds: s.bounds, display: s.display.offsetBy(dx: 10, dy: 0))
        ] {
            let different = await scene.read(as: surface)
            try check(!first.permits(tap, in: different), "PID, window and bounds are all part of the evidence")
        }
        scene.age = 1
        let stale = await scene.read()
        scene.age = 0
        scene.secure = true
        let secure = await scene.read()
        scene.secure = false
        scene.limited = true
        let protected = await scene.read()
        scene.limited = false
        try check([stale, secure, protected].allSatisfy { !first.permits(tap, in: $0) },
                  "execution needs a fresh unprotected observation")
        scene.image = try Scene.picture(1536, background: true)
        let movingVideo = await scene.read()
        try check(first.permits(tap, in: movingVideo), "unrelated video does not invalidate a stable control")
        scene.image = try Scene.picture(1536, reversed: true)
        let changed = await scene.read()
        try check(!first.permits(tap, in: changed), "the target patch itself changed")
        try await sample(.speech)
        try check(!first.permits(tap, in: current), "a new utterance retires old coordinates")
        scene.image = try Scene.picture(1536)
        try await sample(.speechEnd)
        let replacement = await scene.read()
        try check(sampler.takeEvidence()?.permits(tap, in: replacement) != true,
                  "the model might still have used the pre-change frame")
        try await sample(.speech)
        scene.image = try Scene.picture(1536, background: true)
        try await sample(.speechEnd)
        let background = await scene.read()
        try check(sampler.takeEvidence()?.permits(tap, in: background) == true,
                  "late background-only changes keep both local checks valid")
        try await sample(.speech)
        try await sample(.window)
        try check(sampler.takeEvidence() == nil, "window events cannot grant direct click access")
        accepted = false
        try await sample(.speech)
        try check(sampler.takeEvidence() == nil, "a peer rejecting the frame cannot authorize a click")
        accepted = true
        scene.focusAllowed = false
        try await sample(.speech)
        try check(sampler.takeEvidence() == nil, "a protected focus blocks a speech frame")
    }

    private static func feedback(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() }, foreground: { scene.current },
                                       focusClear: { _ in await scene.checkFocus() })
        var sent = 0
        sampler.onFrame = { _ in sent += 1; return true }
        let off = await sampler.publishFeedback(scene.read())
        try check(off == nil && sent == 0, "cannot publish without enabled sharing")
        sampler.start(prefs: prefs)
        defer { sampler.stop() }
        let frame = await scene.read()
        let count = scene.count
        let published = await sampler.publishFeedback(frame)
        let tap = Action(kind: .click, x: 500, y: 500)
        try check(published?.permits(tap, in: frame) == true && sent == 1 && scene.count == count &&
                  sampler.takeEvidence() == nil, "reuse post-action observation without taking a new speech sample")
        scene.focusAllowed = false
        let protected = await sampler.publishFeedback(scene.read())
        scene.focusAllowed = true
        scene.secure = true
        let secure = await sampler.publishFeedback(scene.read())
        scene.secure = false
        scene.limited = true
        let limited = await sampler.publishFeedback(scene.read())
        scene.limited = false
        scene.age = 1
        let stale = await sampler.publishFeedback(scene.read())
        scene.age = 0
        scene.image = try Scene.picture(1536, blank: true)
        let blank = await sampler.publishFeedback(scene.read())
        try check([protected, secure, limited, stale, blank].allSatisfy { $0 == nil } && sent == 1,
                  "post-action previews also require clear focus and fresh, nonblank, shareable content")
        scene.image = try Scene.picture(1536)
        for interruption in 0..<3 {
            scene.pauseFocus = true
            let next = await scene.read()
            let update = Task { await sampler.publishFeedback(next) }
            try await waitFor("pending feedback focus check") { scene.resume != nil }
            switch interruption {
            case 0: scene.current = nil
            case 1: update.cancel()
            default:
                sampler.stop()
                sampler.start(prefs: prefs)
            }
            scene.resume?.resume()
            let token = await update.value
            scene.current = scene.surface
            try check(token == nil && sent == 1, "never publish after permission loss, cancellation or restart")
        }
        sampler.onFrame = { _ in false }
        let rejected = await sampler.publishFeedback(scene.read())
        try check(rejected == nil, "failed feedback delivery cannot authorize a continuation")
    }
}
