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
        var title = ""
        var unobscured = true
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
            let ax = AXContext(windowTitle: title, windowFrame: surface.bounds, items: items,
                               focusedRole: "", secure: secure, focusedFrame: nil)
            return Observation(pid: surface.pid, bundle: "test.scene", name: "", windowID: surface.window,
                               bounds: surface.display, ax: ax, picture: image, captured: Date().addingTimeInterval(-age),
                               limitedSharing: limited, isDesktop: true, windowBounds: surface.bounds)
        }
    }

    private static func foregroundSelection() throws {
        typealias Row = [String: Any]
        let screen = CGRect(x: -1440, y: -100, width: 1440, height: 900)
        let bounds = CGRect(x: -1330, y: 23, width: 1152, height: 604)
        func row(_ pid: pid_t, _ window: CGWindowID, layer: Int = 0, alpha: Double = 1,
                 shared: Int = 1, onscreen: Bool = true) -> Row {
            [kCGWindowOwnerPID as String: pid, kCGWindowNumber as String: window,
             kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowSharingState as String: shared, kCGWindowIsOnscreen as String: onscreen,
             kCGWindowBounds as String: ["X": bounds.minX, "Y": bounds.minY,
                                         "Width": bounds.width, "Height": bounds.height]]
        }
        let own: pid_t = 90, app: pid_t = 51, other: pid_t = 52
        let stack = [row(own, 28, layer: 24), row(own, 29), row(67, 30, layer: 9),
                     row(67, 31, alpha: 0), row(67, 32, onscreen: false), row(app, 33),
                     row(app, 34), row(other, 35)]
        func choose(_ rows: [Row], pid: pid_t = 90, bundle: String = "",
                    display: CGRect? = CGRect(x:-1440, y:-100, width:1440, height:900))
            -> Result<Surface, LiveSceneSampler.SurfaceIssue> {
            LiveSceneSampler.selectSurface(frontPID:pid, frontBundle:bundle, ownPID:own, windows:rows,
                shareableApp:{ $0 == app || $0 == other }, display:{ _ in display })
        }
        let underlying = try choose(stack).get()
        try check(underlying == Surface(pid:app, window:33, bounds:bounds, display:screen),
                  "AirCue front uses the first visible normal window on its actual display")
        try check(try choose(stack, pid:other, bundle:"test.viewer").get().window == 35,
                  "another foreground process keeps its own window")
        try check(choose(stack, pid:67) == .failure(.blocked), "a blocked external app never grants fallback")
        var unknown = row(67, 1)
        unknown.removeValue(forKey:kCGWindowOwnerPID as String)
        for blocked in [unknown, row(67, 1), row(app, 1, shared:0)] {
            try check(choose([blocked] + stack) == .failure(.protectedUnderlay),
                      "do not look through an unknown, private or non-ordinary app")
        }
        try check(choose([row(own, 28)]) == .failure(.noWindow), "never share our own panel")
        try check(choose(stack, display:nil) == .failure(.display) &&
                  choose(stack, display:screen.offsetBy(dx:1440, dy:0)) == .failure(.display),
                  "never substitute another monitor for an unresolvable one")
    }

    private static func waitFor(_ message: String, _ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready() {
            guard .now < deadline else { throw Failure.failed(message) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func run() async throws {
        try foregroundSelection()
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() },
                                       foreground: { scene.current })
        defer { sampler.stop() }
        var previews = [CGImage]()
        var events = 0
        var visibility = [Bool]()
        var exposed = false
        sampler.onSamplingChanged = { visibility.append($0) }
        sampler.onFrame = {
            if visibility.last != true { exposed = true }
            previews.append($0)
            return true
        }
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
        try check(visibility == [true,false], "hide before capture and restore once after handoff")
        try check(previews[0].width == 1260 && previews[0].height == 630 && previews[0].width <= 1280 && previews[0].width % 14 == 0 && previews[0].height % 14 == 0, "bounded 14px-aligned high-res video dimensions")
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
        try check(visibility.last == true, "capsule stays hidden while sampling")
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
        try check(!exposed && visibility.last == false &&
                  visibility.enumerated().allSatisfy { $0.element == $0.offset.isMultiple(of:2) },
                  "sampling is balanced across supersession, failure and cancellation")
        try await clickEvidence(prefs)
        try await operationEvidence(prefs)
        try await shortSpeech(prefs)
        try await recoverSpeechFrame(prefs)
        try await feedback(prefs)
        print("PASS Live frame safety, one-use evidence, dynamic background, feedback reuse")
    }

    private static func recoverSpeechFrame(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read(as:scene.current) },
                                       foreground: { scene.current })
        sampler.start(prefs:prefs)
        defer { sampler.stop() }
        var previews = 0
        sampler.onFrame = { _ in previews += 1; return true }
        sampler.prepareSpeech()
        scene.current = nil
        sampler.request(.speech)
        sampler.prepareSpeech()
        try check(scene.count == 0 && previews == 0, "no origin or no active speech means no frame")
        scene.current = scene.surface
        for _ in 0..<4 { sampler.prepareSpeech() }
        try await waitFor("recover first speech frame on a delta") { previews == 1 }
        sampler.prepareSpeech()
        try check(scene.count == 1 && previews == 1, "one recovery, not a capture for every word")
        let old = scene.surface
        scene.current = Surface(pid:old.pid, window:old.window+1, bounds:old.bounds, display:old.display)
        sampler.prepareSpeech()
        try await waitFor("prepare after a window change") { previews == 2 }
        sampler.request(.speechEnd)
        try await waitFor("final speech image") { previews == 3 }
        try check(sampler.takeEvidence()?.surface == scene.current, "only the new window can be clicked")
        scene.current = old
        sampler.prepareSpeech()
        await Task.yield()
        try check(scene.count == 3, "late transcripts cannot reopen a completed turn")
    }

    private static func shortSpeech(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() }, foreground: { scene.current })
        sampler.start(prefs:prefs)
        defer { sampler.stop() }
        var received = 0, events = 0
        var accept = true
        sampler.onFrame = { _ in received += 1; return accept }
        sampler.onMetric = { _, _, _ in events += 1 }
        func end() async throws {
            let count = events
            sampler.request(.speechEnd)
            try await waitFor("speech end frame") { events > count }
        }

        try await end()
        try check(sampler.takeEvidence() == nil, "an end event alone has no authority")
        sampler.request(.speech)
        try await end()
        try check(sampler.takeEvidence() != nil && sampler.takeEvidence() == nil && received == 2,
                  "a coalesced start and end on the same window produce exactly one token")

        scene.pause = true
        sampler.request(.speech)
        try await waitFor("speech capture in progress") { scene.resume != nil }
        let before = received
        sampler.request(.speechEnd)
        scene.resume?.resume()
        try await waitFor("merged final frame delivered") { received > before }
        try check(received == before + 1 && sampler.takeEvidence() != nil,
                  "the start can also be superseded during encoding")

        sampler.request(.speech)
        sampler.request(.window)
        try await end()
        try check(sampler.takeEvidence() == nil, "a window event breaks speech continuity")
        accept = false
        let previous = events
        sampler.request(.speech)
        try await waitFor("first frame rejected") { events > previous }
        accept = true
        try await end()
        try check(sampler.takeEvidence() == nil, "a rejected initial frame is not a coalesced capture")
    }

    private static func clickEvidence(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() }, foreground: { scene.current },
                                       focusClear: { _ in await scene.checkFocus() },
                                       receivesPoint: { _, _ in scene.unobscured })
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
                  LiveControlEvidence.supports("播放图标",at:point,in:noAX,lines:nil) &&
                  LiveControlEvidence.supports("海报",at:point,in:noAX,lines:[]) &&
                  LiveControlEvidence.supports("海报",at:point,in:noAX,lines:[line,line]) &&
                  LiveControlEvidence.supports("海报",at:point,in:noAX,lines:[.init(value:"本月",rect:rect,confidence:0.1)]) &&
                  LiveControlEvidence.supports("海报",at:point,in:noAX,lines:[.init(value:"本月",rect:rect.offsetBy(dx:125,dy:0),confidence:1)]),
                  "missing, ambiguous, low-confidence or neighboring OCR is neutral")
        let icon = AXItem(id:3, role:"AXButton", label:"⌄", frame:rect, canPress:true)
        try check(LiveControlEvidence.supports("展开图标",at:point,in:noAX,hit:icon,lines:nil) &&
                  LiveControlEvidence.controlBounds("展开图标",at:point,in:noAX,hit:icon,lines:nil) == nil &&
                  candidate.candidate(in:noAX,after:nil) == tap,
                  "a neutral icon needs no invented label or OCR delay before a valid tap")
        let password = AXItem.protectedInput(at:point)
        try check(password.isProtectedInput && password.label.isEmpty && !password.canPress &&
                  !password.isEditableInput && !AXItem.sameHit(password,password) &&
                  !AXItem.controlHydrated(nil,password,at:point),
                  "a protected hit has no AX identity or editable/pressable privileges")
        try check(!LiveControlEvidence.supports("海报",at:point,in:noAX,lines:[line]) &&
                  !LiveControlEvidence.supports("图标",at:point,in:noAX,hit:password,lines:nil),
                  "reliable conflicting text and secure fields still veto a direct click")
        let badgeHit = AXItem(id: 4, role: "AXCell", label: "重要 64", frame: rect, canPress: true)
        let mailBadgeHit = AXItem(id: 5, role: "AXCell", label: "重要, 64 封邮件", frame: rect, canPress: true)
        let shortcutHit = AXItem(id: 6, role: "AXButton", label: "搜索 (⇧⌘F)", frame: rect, canPress: true)
        let ep170 = AXItem(id: 7, role: "AXButton", label: "170", frame: rect, canPress: true)
        let cancelBtn = AXItem(id: 8, role: "AXButton", label: "取消", frame: rect, canPress: true)
        try check(LiveControlEvidence.supports("重要", at: point, in: noAX, hit: badgeHit, lines: nil) &&
                  LiveControlEvidence.supports("重要", at: point, in: noAX, hit: mailBadgeHit, lines: nil) &&
                  LiveControlEvidence.supports("搜索", at: point, in: noAX, hit: shortcutHit, lines: nil),
                  "unread count badges and shortcut hints match base label without false conflict")
        try check(!LiveControlEvidence.supports("171", at: point, in: noAX, hit: ep170, lines: nil) &&
                  !LiveControlEvidence.supports("确认", at: point, in: noAX, hit: cancelBtn, lines: nil),
                  "distinct episode numbers and distinct button labels still conflict strictly")
        scene.unobscured = false
        try check(candidate.evaluate(in:noAX,after:nil).reason == "window_obscured",
                  "an overlapping receiver cancels a visually correct proposal")
        scene.unobscured = true
        let blankTap = Action(kind:.click, x:250, y:500)
        try check(first.rejection(of:blankTap,in:noAX) == "blank_patch", "flat empty space is not an icon")
        scene.title = "进度 63%"
        scene.image = try Scene.picture(1024)
        let resized = await scene.read()
        try check(first.permits(tap,in:resized), "a title badge or different encoding scale is not a moved control")
        scene.image = try Scene.picture(1536)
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
        try check(first.stillShowsResult(in:movingVideo), "localized motion preserves the reviewed result")
        scene.image = try Scene.picture(1536, reversed: true)
        let changed = await scene.read()
        try check(!first.permits(tap, in: changed), "the target patch itself changed")
        try check(!first.stillShowsResult(in:changed), "a full redraw requires another review")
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

    private static func operationEvidence(_ prefs: Preferences) async throws {
        let scene = try Scene()
        let sampler = LiveSceneSampler(capture: { _, _, _ in await scene.read() }, foreground: { scene.current },
                                       focusClear: { _ in await scene.checkFocus() },
                                       receivesPoint: { _, _ in scene.unobscured })
        sampler.start(prefs: prefs)
        defer { sampler.stop() }
        var events = 0
        sampler.onFrame = { _ in return true }
        sampler.onMetric = { _, _, _ in events += 1 }
        func sample(_ reason: LiveSceneSampler.Reason) async throws {
            let before = events
            sampler.request(reason)
            try await waitFor("await operation evidence") { events > before }
        }

        // 1. Scroll tolerates title badge update & localized video motion, rejects obscured/outside window
        try await sample(.speech)
        try await sample(.speechEnd)
        guard let scrollEv = sampler.takeEvidence() else { throw Failure.failed("missing scroll evidence") }
        scene.title = "进度 75%"
        scene.image = try Scene.picture(1536, background: true)
        let scrollFrame = await scene.read()
        let scrollAct = Action(kind: .scroll, x: 500, y: 500, dy: -300)
        try check(scrollEv.operationRejection(scrollAct, in: scrollFrame) == nil,
                  "scroll survives minor title badge and background video updates")
        // Major intra-window sub-pane swap must reject scroll even when windowTitle is unchanged
        scene.image = try Scene.picture(1536, reversed: true)
        let swappedScrollFrame = await scene.read()
        try check(scrollEv.operationRejection(scrollAct, in: swappedScrollFrame) == "scene_changed",
                  "scroll rejects major intra-window content change even when windowTitle matches")
        scene.image = try Scene.picture(1536)
        scene.title = ""
        let outsideScroll = Action(kind: .scroll, x: 500, y: 10, dy: -300)
        try check(scrollEv.operationRejection(outsideScroll, in: scrollFrame) == "outside_window",
                  "scroll outside window is rejected")

        let okScroll = LiveRequest(epoch: 1, utterance: "往下滑",
                                   decision: .init(kind: .perform, text: "往下滑", operation: scrollAct),
                                   callID: "s1", anchor: .init())
        let scrollProposal = LiveTapProposal(request: okScroll, source: scrollEv)
        let prevScroll = LiveTapRecord(in: scrollFrame, at: UnitPoint(500, 500).global(in: scrollFrame.bounds), action: scrollAct)
        try check(scrollProposal.evaluate(in: scrollFrame, after: prevScroll).action == scrollAct,
                  "multi-step scroll is not blocked as a repeat")

        // 2. Drag checks BOTH source and supplement (speechEnd) patches
        scene.image = try Scene.picture(1536)
        try await sample(.speech)
        scene.image = try Scene.picture(1536, reversed: true)
        try await sample(.speechEnd)
        guard let dragEv = sampler.takeEvidence() else { throw Failure.failed("missing drag evidence") }
        scene.image = try Scene.picture(1536)
        let dragCheckFrame = await scene.read()
        let dragAct = Action(kind: .drag, from: UnitPoint(300, 500), to: UnitPoint(700, 500), duration_ms: 250)
        try check(dragEv.operationRejection(dragAct, in: dragCheckFrame) == "drag_target_changed",
                  "drag checks speech-end supplement frame so changed target cannot drag")

        // 3. Text requires editable focusedRole and rejects protected/non-editable focus
        let focusBox = CGRect(x: -1000, y: 200, width: 300, height: 36)
        func frameWithFocus(_ role: String, _ rect: CGRect?, items: [AXItem] = [], secure: Bool = false) -> Observation {
            let ax = AXContext(windowTitle: "Editor", windowFrame: scene.surface.bounds, items: items,
                               focusedRole: role, secure: secure, focusedFrame: rect)
            return Observation(pid: scene.surface.pid, bundle: "test.scene", name: "", windowID: scene.surface.window,
                               bounds: scene.surface.display, ax: ax, picture: scene.image, captured: Date(),
                               limitedSharing: false, isDesktop: true, windowBounds: scene.surface.bounds)
        }
        scene.title = "Editor"
        try await sample(.speech)
        guard let textEv = sampler.takeEvidence() else { throw Failure.failed("missing text evidence") }
        let noRoleFrame = frameWithFocus("", focusBox)
        let buttonRoleFrame = frameWithFocus("AXButton", focusBox)
        let protectedItem = AXItem.protectedInput(at: focusBox.center)
        let protectedFrame = frameWithFocus("AXTextField", focusBox, items: [protectedItem])
        let textAct = Action(kind: .text, text: "hello")
        try check(textEv.operationRejection(textAct, in: noRoleFrame) == "focus_changed" &&
                  textEv.operationRejection(textAct, in: buttonRoleFrame) == "focus_changed" &&
                  textEv.operationRejection(textAct, in: protectedFrame) == "protected_control",
                  "text rejects non-editable roles and protected inputs")
        let keyFrame = frameWithFocus("", nil)
        try check(textEv.operationRejection(Action(kind: .key, keys: ["DOWN"]), in: keyFrame) == nil,
                  "nav key allowed when focused role/frame unchanged")
        // Dynamic window title badge update must not falsely reject .key or .activate when stillShowsResult passes
        let badgeKeyAX = AXContext(windowTitle: "Editor · 进度 80%", windowFrame: scene.surface.bounds, items: [],
                                   focusedRole: "", secure: false, focusedFrame: nil)
        let badgeKeyFrame = Observation(pid: scene.surface.pid, bundle: "test.scene", name: "", windowID: scene.surface.window,
                                        bounds: scene.surface.display, ax: badgeKeyAX, picture: scene.image, captured: Date(),
                                        limitedSharing: false, isDesktop: true, windowBounds: scene.surface.bounds)
        try check(textEv.operationRejection(Action(kind: .key, keys: ["DOWN"]), in: badgeKeyFrame) == nil &&
                  textEv.operationRejection(Action(kind: .activate, app: "Notes"), in: badgeKeyFrame) == nil,
                  "dynamic title badge does not cause false rejection when stillShowsResult passes")

        // 4. Kind-aware repeat protection in LiveTapProposal: allows multi-step scroll & nav key, blocks duplicate text
        let navKey = Action(kind: .key, keys: ["DOWN"])
        let okKey = LiveRequest(epoch: 1, utterance: "下一项",
                                decision: .init(kind: .perform, text: "下一项", operation: navKey),
                                callID: "k1", anchor: .init())
        let prevKey = LiveTapRecord(in: keyFrame, at: .zero, action: navKey)
        try check(LiveTapProposal(request: okKey, source: textEv).evaluate(in: keyFrame, after: prevKey).action == navKey,
                  "multi-step navigation key is not blocked as a repeat")
        let returnKey = Action(kind: .key, keys: ["RETURN"])
        let dupReturn = LiveRequest(epoch: 1, utterance: "提交",
                                    decision: .init(kind: .perform, text: "提交", operation: returnKey),
                                    callID: "k2", anchor: .init())
        let prevReturn = LiveTapRecord(in: keyFrame, at: .zero, action: returnKey)
        try check(LiveTapProposal(request: dupReturn, source: textEv).evaluate(in: keyFrame, after: prevReturn).reason == "repeat",
                  "consecutive RETURN key is blocked as a repeat")
    }
}
