import AppKit
import CoreGraphics
import Foundation

@MainActor
enum LiveWave2Tests {
    // MARK: - Helpers

    private static func makeImage(width: Int = 200, height: Int = 160, seed: Int = 0) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8((x * 7 + y * 3 + seed * 37) % 255)
                pixels[i + 1] = UInt8((x * 5 + y * 11 + seed * 53) % 255)
                pixels[i + 2] = UInt8((x * 13 + y * 2 + seed * 19) % 255)
                pixels[i + 3] = 255
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let img = ctx.makeImage() else {
            throw Failure.failed("failed to synthesize CGImage")
        }
        return img
    }

    private static func makeObs(
        pid: pid_t = 888,
        bundle: String = "com.test.Wave2",
        windowID: CGWindowID = 88,
        windowTitle: String = "Form",
        focusedRole: String = "AXTextField",
        focusedFrame: CGRect? = CGRect(x: 100, y: 100, width: 220, height: 32),
        items: [AXItem] = [],
        secure: Bool = false,
        isDesktop: Bool = false,
        picture: Picture,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 800)
    ) -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: bounds,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: "Wave2App",
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: picture,
            captured: Date(),
            isDesktop: isDesktop,
            windowBounds: bounds
        )
    }

    private final class MockDuplexSocket: RealtimePlannerSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var sentEvents: [[String: Any]] = []
        private var inboundQueue: [[String: Any]]
        private var waiters: [CheckedContinuation<[String: Any], Error>] = []
        private var closedFlag = false

        init(initialEvents: [[String: Any]] = [["type": "session.created"]]) {
            self.inboundQueue = initialEvents
        }

        var sent: [[String: Any]] { lock.withLock { sentEvents } }
        var wasClosed: Bool { lock.withLock { closedFlag } }

        func pushInbound(_ event: [String: Any]) {
            let waiter: CheckedContinuation<[String: Any], Error>? = lock.withLock {
                if !waiters.isEmpty {
                    return waiters.removeFirst()
                }
                inboundQueue.append(event)
                return nil
            }
            waiter?.resume(returning: event)
        }

        func connect() {}
        func sendCancelBestEffort() {
            lock.withLock { sentEvents.append(["type": "response.cancel"]) }
        }

        func close() {
            let pending: [CheckedContinuation<[String: Any], Error>] = lock.withLock {
                closedFlag = true
                let w = waiters
                waiters.removeAll()
                return w
            }
            for w in pending { w.resume(throwing: CancellationError()) }
        }

        func sendJSON(_ object: [String: Any]) async throws {
            let type = object["type"] as? String ?? ""
            lock.withLock { sentEvents.append(object) }
            if type == "session.update" {
                pushInbound([
                    "type": "session.updated",
                    "session": [
                        "id": "sess_ws_mock",
                        "tools": (object["session"] as? [String: Any])?["tools"] ?? []
                    ]
                ])
            }
        }

        func receiveJSON(timeoutSec: Double) async throws -> [String: Any] {
            _ = timeoutSec
            return try await withCheckedThrowingContinuation { cont in
                let immediate: Result<[String: Any], Error>? = lock.withLock {
                    if closedFlag { return .failure(CancellationError()) }
                    if !inboundQueue.isEmpty {
                        return .success(inboundQueue.removeFirst())
                    }
                    waiters.append(cont)
                    return nil
                }
                if let immediate { cont.resume(with: immediate) }
            }
        }
    }

    // MARK: - Entrypoint

    static func run() async throws {
        try testShortcutsDirectPolicyIgnoreAndCanFinish()
        try await testLiveSceneSamplerCoordinateFreeStability()
        try testActionBatchFiveGuardFormTab()
        try testReplyStreamMicroBatchAndGenericImagePixels()
        try await testDuplexOmniWSPeerAndTransportPrefs()
        print("PASS Wave 2 (v0.6.1) keyboard-first, ActionBatch TAB, generic CoordinateSpace & Realtime WS suite")
    }

    // MARK: - 1. Layer 0 Shortcuts, LiveDirectPolicy, ignore_ambient & LiveClickReview.canFinish

    private static func testShortcutsDirectPolicyIgnoreAndCanFinish() throws {
        // New unambiguous ShortcutRequest.parse entries
        let cases: [(String, [String])] = [
            ("回车", ["RETURN"]),
            ("按enter", ["RETURN"]),
            ("按回车键", ["RETURN"]),
            ("按esc", ["ESC"]),
            ("退出键", ["ESC"]),
            ("按tab", ["TAB"]),
            ("下一格", ["TAB"]),
            ("上一格", ["SHIFT", "TAB"]),
            ("下一个标签页", ["CTRL", "TAB"]),
            ("上一个标签页", ["CTRL", "SHIFT", "TAB"]),
            ("进入全屏", ["CMD", "CTRL", "F"]),
            ("退出全屏", ["CMD", "CTRL", "F"])
        ]
        for (phrase, expected) in cases {
            guard case .chord(let keys) = ShortcutRequest.parse(phrase) else {
                throw Failure.failed("ShortcutRequest.parse failed for \(phrase)")
            }
            try check(keys == expected, "ShortcutRequest(\(phrase)) == \(expected), got \(keys)")
        }

        // LiveDirectPolicy.keyboardSafe tool exposure & schema stripping
        let ksKinds = LiveDecision.advertisedKinds(guide: false, policy: .keyboardSafe)
        try check(!ksKinds.contains(.click) && !ksKinds.contains(.finish) && !ksKinds.contains(.observe),
                  "keyboardSafe hides locate_click, finish_task, observe_again")
        try check(ksKinds.contains(.perform) && ksKinds.contains(.delegate) && ksKinds.contains(.ignore),
                  "keyboardSafe keeps perform_action, delegate_task, ignore_ambient")

        let ksTool = LiveOperation.tool(allowedKinds: LiveDirectPolicy.keyboardSafe.allowedOperationKinds)
        let ksParams = (ksTool["parameters"] as? [String: Any])?["properties"] as? [String: Any] ?? [:]
        let kindEnum = ((ksParams["kind"] as? [String: Any])?["enum"] as? [String]) ?? []
        try check(Set(kindEnum) == Set(["key", "text", "close", "activate"]),
                  "keyboardSafe perform_action enum restricted to non-coordinate kinds")
        for bannedField in ["x", "y", "to_x", "to_y", "dx", "dy", "duration_ms", "scope", "site"] {
            try check(ksParams[bannedField] == nil, "keyboardSafe schema omits coordinate/search field \(bannedField)")
        }

        // ignore_ambient decoding
        let ignEmpty = LiveDecision.decode("{}", function: "ignore_ambient")
        try check(ignEmpty?.kind == .ignore, "ignore_ambient decodes empty JSON object")
        let ignNull = LiveDecision.decode("null", function: "ignore_ambient")
        try check(ignNull?.kind == .ignore, "ignore_ambient decodes null")
        let ignReason = LiveDecision.decode(#"{"reason":"视频台词"}"#, function: "ignore_ambient")
        try check(ignReason?.kind == .ignore, "ignore_ambient decodes reason")

        // LiveOperation 2-tier key & RETURN intent guards
        try check(!LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "W"]) &&
                  !LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "Q"]) &&
                  !LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "RETURN"]) &&
                  !LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "BACKSPACE"]) &&
                  !LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "SHIFT", "D"]),
                  "high-risk/close/send chords blocked in keyboardSafe")
        try check(LiveOperation.isKeyAllowedInKeyboardSafe(["SPACE"]) &&
                  LiveOperation.isKeyAllowedInKeyboardSafe(["ESC"]) &&
                  LiveOperation.isKeyAllowedInKeyboardSafe(["TAB"]) &&
                  LiveOperation.isKeyAllowedInKeyboardSafe(["RETURN"]) &&
                  LiveOperation.isKeyAllowedInKeyboardSafe(["CMD", "Z"]),
                  "safe navigation/edit/RETURN chords permitted for Tier 2 check")
        try check(LiveOperation.isSubmitReturnKey(["RETURN"]) && LiveOperation.isSubmitReturnKey(["enter"]),
                  "isSubmitReturnKey recognizes RETURN/enter")
        try check(LiveOperation.utteranceExplicitlyRequestsReturn("按回车确认") &&
                  LiveOperation.utteranceExplicitlyRequestsReturn("press enter now") &&
                  LiveOperation.utteranceExplicitlyRequestsReturn("提交发送"),
                  "explicit return intent recognized")
        for blockedReturnPhrase in [
            "别按回车", "不要提交", "不能按回车", "不能发送", "不确定", "还没确认",
            "换行", "帮我搜索一下文件", "don't press enter", "do not press return",
            "never hit enter", "stop press enter", "don't stop keep printing", "继续打印"
        ] {
            try check(!LiveOperation.utteranceExplicitlyRequestsReturn(blockedReturnPhrase),
                      "utteranceExplicitlyRequestsReturn must reject: \(blockedReturnPhrase)")
        }
        try check(LiveOperation.isSilentSafeKey(["CMD", "C"]) &&
                  LiveOperation.isSilentSafeKey(["CMD", "S"]) &&
                  !LiveOperation.isSilentSafeKey(["SPACE"]) &&
                  !LiveOperation.isSilentSafeKey(["ESC"]),
                  "isSilentSafeKey restricted strictly to CMD+C and CMD+S")
        try check(SkydiveRealtimeCoordinator.isBlockedKeyboardSafeChord(["BACKSPACE"]) &&
                  SkydiveRealtimeCoordinator.isBlockedKeyboardSafeChord(["CMD", "W"]) &&
                  SkydiveRealtimeCoordinator.isBlockedKeyboardSafeChord(["CMD", "Q"]) &&
                  SkydiveRealtimeCoordinator.isBlockedKeyboardSafeChord(["CMD", "BACKSPACE"]),
                  "Coordinator blocks delete & close chords in keyboardSafe")

        // LiveClickReview.canFinish allows .focus/.focusReady for TAB/CMD+L/CMD+F only, not clicks
        let finishDecision = LiveDecision(kind: .finish, text: "已切换焦点", evidence: "输入框已获得焦点")
        try check(LiveClickReview.canFinish(finishDecision, evidence: .focus, refreshed: false, multiStep: false,
                                            action: Action(kind: .key, keys: ["TAB"])),
                  "canFinish allows .focus for TAB key")
        try check(LiveClickReview.canFinish(finishDecision, evidence: .focusReady, refreshed: false, multiStep: false,
                                            action: Action(kind: .key, keys: ["CMD", "L"])),
                  "canFinish allows .focusReady for CMD+L")
        try check(!LiveClickReview.canFinish(finishDecision, evidence: .focus, refreshed: false, multiStep: false,
                                             action: Action(kind: .click, x: 500, y: 500)),
                  "canFinish still rejects .focus for visual clicks")
    }

    // MARK: - 2. LiveSceneSampler coordinate-free pixel tolerance

    private static func testLiveSceneSamplerCoordinateFreeStability() async throws {
        func splitPic(reversed: Bool) throws -> Picture {
            guard let ctx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else {
                throw Failure.failed("gray ctx")
            }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
            ctx.setFillColor(gray: 1, alpha: 1)
            ctx.fill(CGRect(x: reversed ? 160 : 0, y: 0, width: 160, height: 200))
            guard let img = ctx.makeImage() else { throw Failure.failed("split img") }
            return try Picture(img)
        }
        let pic1 = try splitPic(reversed: false)
        let pic2 = try splitPic(reversed: true) // 100% reversed pixels (e.g. playing video)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let surface = LiveSceneSampler.Surface(pid: 888, window: 88, bounds: bounds, display: bounds)
        let obs1 = makeObs(isDesktop: true, picture: pic1, bounds: bounds)
        let obs2 = makeObs(isDesktop: true, picture: pic2, bounds: bounds)

        let sampler = LiveSceneSampler(
            capture: { _, _, _ in obs1 },
            foreground: { surface },
            focusClear: { _ in true },
            receivesPoint: { _, _ in true }
        )
        sampler.onFrame = { _ in true }
        var prefs = Preferences()
        prefs.activeProvider.apiProtocol = .webrtc
        prefs.allowWebRTCScreen = true
        sampler.start(prefs: prefs, allowDirectClicks: false)
        sampler.request(.speech)
        for _ in 0..<40 {
            if let ev = sampler.takeEvidence() {
                let keyRejection = ev.operationRejection(Action(kind: .key, keys: ["SPACE"]), in: obs2)
                try check(keyRejection == nil, "coordinate-free key succeeds even when video pixels change (got \(keyRejection ?? "nil"))")
                let textRejection = ev.operationRejection(Action(kind: .text, text: "hello"), in: obs2)
                try check(textRejection == nil, "coordinate-free text succeeds in same editable focus when pixels change (got \(textRejection ?? "nil"))")
                let scrollRejection = ev.operationRejection(Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -200), in: obs2)
                try check(scrollRejection == "scene_changed", "coordinate-bound scroll still rejects scene_changed (got \(scrollRejection ?? "nil"))")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw Failure.failed("LiveSceneSampler did not produce evidence")
    }

    // MARK: - 3. ActionBatch 5-Guard Form TAB + maxTotalSteps = 4

    private static func testActionBatchFiveGuardFormTab() throws {
        let pic = try Picture(makeImage(seed: 1))
        let picChanged = try Picture(makeImage(seed: 7))
        let box1 = CGRect(x: 100, y: 120, width: 220, height: 32)
        let box2 = CGRect(x: 100, y: 180, width: 220, height: 32)
        let fUnfocused = makeObs(focusedRole: "", focusedFrame: nil, picture: pic)
        let f1 = makeObs(focusedRole: "AXTextField", focusedFrame: box1, picture: pic)
        let f1Typed = makeObs(focusedRole: "AXTextField", focusedFrame: box1, picture: picChanged)
        let f2 = makeObs(focusedRole: "AXTextField", focusedFrame: box2, picture: pic)
        let f2Flicker = makeObs(focusedRole: "AXTextField", focusedFrame: box2, picture: picChanged)

        let click1 = Action(kind: .click, x: 200, y: 150)
        let type1 = Action(kind: .text, text: "alice")
        let tabKey = Action(kind: .key, keys: ["TAB"])
        let type2 = Action(kind: .text, text: "alice@example.com")
        let retKey = Action(kind: .key, keys: ["RETURN"])

        // Static bans: TAB+RETURN, >1 TAB, SHIFT+TAB, TAB->wait bypass, dangerous first keys & malformed aliases
        try check(ActionBatch(actions: [type1, tabKey, retKey], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans TAB + RETURN in same batch")
        try check(ActionBatch(actions: [type1, tabKey, tabKey, type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans >1 TAB in same batch")
        try check(ActionBatch(actions: [type1, Action(kind: .key, keys: ["SHIFT", "TAB"]), type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans SHIFT+TAB in batch")
        try check(ActionBatch(actions: [tabKey, Action(kind: .wait, ms: 200), Action(kind: .key, keys: ["CMD", "A"]), type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans [TAB, wait, CMD+A, text] bypass")
        try check(ActionBatch(actions: [type1, tabKey, Action(kind: .wait, ms: 200), type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans [text, TAB, wait, text] bypass")
        try check(ActionBatch(actions: [Action(kind: .key, keys: ["CTRL", "RETURN"]), tabKey, type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch bans CTRL+RETURN first key")
        try check(ActionBatch(actions: [Action(kind: .key, keys: ["ENTER"]), tabKey, type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch normalizes ENTER alias and bans TAB+RETURN")
        try check(ActionBatch(actions: [Action(kind: .key, keys: [" TAB "]), tabKey, type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch normalizes whitespace TAB alias and bans >1 TAB")
        try check(ActionBatch(actions: [Action(kind: .key, keys: ["TAB", "SHIFT"]), type2], in: f1, gateGeneration: 1) == nil,
                  "ActionBatch rejects malformed modifier order")

        // Negative secondary display (x: -1440) + first == TAB happy path & out-of-bounds reject
        let negWin = CGRect(x: -1440, y: 0, width: 1000, height: 800)
        let negBox1 = CGRect(x: -1300, y: 120, width: 220, height: 32)
        let negBox2 = CGRect(x: -1300, y: 180, width: 220, height: 32)
        let negOutside = CGRect(x: -300, y: 180, width: 220, height: 32)
        let fNeg1 = makeObs(focusedRole: "AXTextField", focusedFrame: negBox1, picture: pic, bounds: negWin)
        let fNeg2 = makeObs(focusedRole: "AXTextField", focusedFrame: negBox2, picture: pic, bounds: negWin)
        let fNegOut = makeObs(focusedRole: "AXTextField", focusedFrame: negOutside, picture: pic, bounds: negWin)
        guard var negBatch = ActionBatch(actions: [tabKey, type2], in: fNeg1, gateGeneration: 3) else {
            throw Failure.failed("ActionBatch should accept [TAB, text] on negative secondary display")
        }
        negBatch.observed(ActionFeedback.compare(before: fNeg1, after: fNeg2, action: tabKey), action: tabKey)
        try check(negBatch.next(in: fNeg2, currentGateGeneration: 3, secureEventInput: false) == type2,
                  "Post-TAB succeeds on negative secondary display with real displacement")
        guard var negOutBatch = ActionBatch(actions: [tabKey, type2], in: fNeg1, gateGeneration: 3) else {
            throw Failure.failed("construct negOutBatch")
        }
        negOutBatch.observed(ActionFeedback.compare(before: fNeg1, after: fNegOut, action: tabKey), action: tabKey)
        try check(negOutBatch.next(in: fNegOut, currentGateGeneration: 3, secureEventInput: false) == nil,
                  "Post-TAB rejects focusedFrame outside windowBounds")

        let clickFocusFB = ActionFeedback.compare(before: fUnfocused, after: f1, action: click1)
        let typedFB = ActionFeedback.compare(before: f1, after: f1Typed, action: type1)
        let tabFocusFB = ActionFeedback.compare(before: f1, after: f2, action: tabKey)
        try check(tabFocusFB.evidence == .focus, "real ActionFeedback.compare returns .focus on TAB displacement")

        // Happy 4-step [click, text, TAB, text]
        guard var happy = ActionBatch(actions: [click1, type1, tabKey, type2], in: f1, gateGeneration: 7) else {
            throw Failure.failed("ActionBatch should accept 4-step [click, text, TAB, text]")
        }
        happy.observed(clickFocusFB, action: click1)
        try check(happy.next(in: f1, currentGateGeneration: 7, secureEventInput: false) == type1, "step 2 is type1")
        happy.observed(typedFB, action: type1)
        try check(happy.next(in: f1, currentGateGeneration: 7, secureEventInput: false) == tabKey, "step 3 is TAB")
        happy.observed(tabFocusFB, action: tabKey)
        try check(happy.next(in: f2, currentGateGeneration: 7, secureEventInput: false) == type2, "step 4 is type2 after displaced .focus")

        // Pre-TAB rejects AXTextArea (multiline editor)
        let fArea = makeObs(focusedRole: "AXTextArea", focusedFrame: box1, picture: pic)
        let fAreaTyped = makeObs(focusedRole: "AXTextArea", focusedFrame: box1, picture: picChanged)
        guard var areaBatch = ActionBatch(actions: [type1, tabKey, type2], in: fArea, gateGeneration: 1) else {
            throw Failure.failed("construct areaBatch")
        }
        areaBatch.observed(ActionFeedback.compare(before: fArea, after: fAreaTyped, action: type1), action: type1)
        try check(areaBatch.next(in: fArea, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "Pre-TAB guard rejects AXTextArea")

        // Post-TAB rejects real tiny/zero displacement (<4pt, e.g. IME swallowed TAB) & jumping into AXTextArea
        let box1TinyShift = CGRect(x: 102, y: 121, width: 220, height: 32)
        let f1TinyShift = makeObs(focusedRole: "AXTextField", focusedFrame: box1TinyShift, picture: picChanged)
        let tinyTabFB = ActionFeedback.compare(before: f1, after: f1TinyShift, action: tabKey)
        guard var imeBatch = ActionBatch(actions: [type1, tabKey, type2], in: f1, gateGeneration: 1) else {
            throw Failure.failed("construct imeBatch")
        }
        imeBatch.observed(typedFB, action: type1)
        try check(imeBatch.next(in: f1, currentGateGeneration: 1, secureEventInput: false) == tabKey, "TAB dispatched")
        imeBatch.observed(tinyTabFB, action: tabKey)
        try check(imeBatch.next(in: f1TinyShift, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "Post-TAB guard rejects <=4pt displacement (IME swallowed TAB)")

        let f2TextArea = makeObs(focusedRole: "AXTextArea", focusedFrame: box2, picture: pic)
        let tabToAreaFB = ActionFeedback.compare(before: f1, after: f2TextArea, action: tabKey)
        guard var tabAreaBatch = ActionBatch(actions: [type1, tabKey, type2], in: f1, gateGeneration: 1) else {
            throw Failure.failed("construct tabAreaBatch")
        }
        tabAreaBatch.observed(typedFB, action: type1)
        _ = tabAreaBatch.next(in: f1, currentGateGeneration: 1, secureEventInput: false)
        tabAreaBatch.observed(tabToAreaFB, action: tabKey)
        try check(tabAreaBatch.next(in: f2TextArea, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "Post-TAB guard rejects jumping from AXTextField into multiline AXTextArea")

        // Post-TAB rejects non-.focus feedback (e.g. .screen flicker without focus change)
        let screenOnlyFB = ActionFeedback.compare(before: f1, after: f1Typed, action: tabKey)
        try check(screenOnlyFB.evidence != .focus, "setup produces non-.focus feedback")
        guard var screenBatch = ActionBatch(actions: [type1, tabKey, type2], in: f1, gateGeneration: 1) else {
            throw Failure.failed("construct screenBatch")
        }
        screenBatch.observed(typedFB, action: type1)
        _ = screenBatch.next(in: f1, currentGateGeneration: 1, secureEventInput: false)
        screenBatch.observed(screenOnlyFB, action: tabKey)
        try check(screenBatch.next(in: f2Flicker, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "Post-TAB guard requires .focus evidence, rejects non-.focus flicker")

        // CB3 rejects focusedFrame intersecting isProtectedInput item (Web/Electron password field)
        let pwdItem = AXItem.protectedInput(at: box2.center)
        let fPwd = makeObs(focusedRole: "AXTextField", focusedFrame: box2, items: [pwdItem], secure: false, picture: pic)
        let tabToPwdFB = ActionFeedback.compare(before: f1, after: fPwd, action: tabKey)
        guard var pwdBatch = ActionBatch(actions: [type1, tabKey, type2], in: f1, gateGeneration: 1) else {
            throw Failure.failed("construct pwdBatch")
        }
        pwdBatch.observed(typedFB, action: type1)
        _ = pwdBatch.next(in: f1, currentGateGeneration: 1, secureEventInput: false)
        pwdBatch.observed(tabToPwdFB, action: tabKey)
        try check(pwdBatch.next(in: fPwd, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "CB3 blocks TAB into Web/Electron protected password field")
    }

    // MARK: - 4. ReplyStream(allowMicroBatch:) + Generic CoordinateSpace (.norm1000 default, zero model-name hardcoding)

    private static func testReplyStreamMicroBatchAndGenericImagePixels() throws {
        // Default ReplyStream() still rejects 2 calls
        let twoCallsChat = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "delta": [
                    "tool_calls": [
                        ["index": 0, "id": "c0", "function": ["name": "operate", "arguments": #"{"kind":"click","x":200,"y":300}"#]],
                        ["index": 1, "id": "c1", "function": ["name": "operate", "arguments": #"{"kind":"text","text":"abc"}"#]]
                    ]
                ],
                "finish_reason": "tool_calls"
            ]]
        ])
        var strictStream = ReplyStream()
        var strictThrew = false
        do { try strictStream.add(twoCallsChat) } catch { strictThrew = true }
        try check(strictThrew, "default ReplyStream() still rejects 2 tool calls")

        // Micro-batch enabled parses 3-step sequence cleanly
        let threeCallsChat = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "delta": [
                    "tool_calls": [
                        ["index": 0, "id": "c0", "function": ["name": "operate", "arguments": #"{"kind":"click","x":200,"y":300}"#]],
                        ["index": 1, "id": "c1", "function": ["name": "operate", "arguments": #"{"kind":"text","text":"abc"}"#]],
                        ["index": 2, "id": "c2", "function": ["name": "operate", "arguments": #"{"kind":"key","keys":["RETURN"]}"#]]
                    ]
                ],
                "finish_reason": "tool_calls"
            ]]
        ])
        var batchStream = ReplyStream(allowMicroBatch: true)
        try batchStream.add(threeCallsChat)
        let batchCmds = try batchStream.commands()
        try check(batchCmds.count == 3, "ReplyStream(allowMicroBatch: true) parses 3 tool calls")

        // ModelClient.request with allowMicroBatch sends parallel_tool_calls=true + tool_choice="auto" (never named object)
        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "v-batch", name: "Volces", baseURL: "https://ark.cn-beijing.volces.com/api/plan/v3",
            apiProtocol: .chat, model: "doubao-seed-2.1-lite", useToolCalls: true, thinking: .off
        )
        let client = ModelClient()
        let req = try client.request(provider: try Provider(prefs, token: "tok"), input: "hi", image: nil, allowMicroBatch: true)
        let reqBody = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
        try check((reqBody["parallel_tool_calls"] as? Bool) == true, "allowMicroBatch sets parallel_tool_calls=true")
        try check((reqBody["tool_choice"] as? String) == "auto", "allowMicroBatch uses tool_choice=auto to avoid forced named conflict")

        // Fail-closed on missing index/id in multi-slot streaming Chat chunk & unstreamed extra Responses item
        var missingIndexStream = ReplyStream(allowMicroBatch: true)
        let firstTwo = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "delta": ["tool_calls": [
                    ["index": 0, "id": "c0", "function": ["name": "operate", "arguments": #"{"kind":"click","#]],
                    ["index": 1, "id": "c1", "function": ["name": "operate", "arguments": #"{"kind":"text","#]]
                ]]
            ]]
        ])
        let ambiguousDelta = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "delta": ["tool_calls": [["function": ["arguments": #""x":10}"#]]]]
            ]]
        ])
        try missingIndexStream.add(firstTwo)
        var missingIdxRejected = false
        do { try missingIndexStream.add(ambiguousDelta) } catch is ModelFormatError { missingIdxRejected = true }
        try check(missingIdxRejected, "ReplyStream rejects multi-slot delta missing both index and id")

        var smuggledResp = ReplyStream(allowMicroBatch: true)
        try smuggledResp.add(Data(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":100}"}}"#.utf8))
        var smuggledRejected = false
        do {
            try smuggledResp.add(Data(#"{"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"fc_1","call_id":"call_1","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":100}"},{"type":"function_call","id":"fc_2","call_id":"call_2","name":"operate","arguments":"{\"kind\":\"key\",\"keys\":[\"RETURN\"]}"}]}}"#.utf8))
        } catch is ModelFormatError { smuggledRejected = true }
        try check(smuggledRejected, "Responses API rejects unstreamed extra function_call smuggled into response.completed")

        // Generic coordinateSpace: zero model-name hardcoding (all models default to .norm1000; explicit .imagePixels works generically)
        try check(ProviderCapabilities.inferredCoordinateSpace(model: "glm-5.4") == .norm1000,
                  "glm-5.4 must NOT get model-specific coordinate override; defaults to .norm1000")
        try check(ProviderCapabilities.inferredCoordinateSpace(model: "doubao-seed-2.1-lite") == .norm1000,
                  "doubao infers .norm1000")

        let persistedNormJSON = Data(#"{"id":"g1","name":"Custom","baseURL":"https://example.com/v1","apiProtocol":"chat_completions","model":"glm-5.4","capabilities":{"coordinateSpace":"norm1000"}}"#.utf8)
        let decodedNorm = try JSONDecoder().decode(ProviderPreset.self, from: persistedNormJSON)
        try check(decodedNorm.capabilities.coordinateSpace == .norm1000,
                  "persisted preset with norm1000 is never overridden by model name")

        let explicitPixelJSON = Data(#"{"id":"g2","name":"CustomPx","baseURL":"https://example.com/v1","apiProtocol":"chat_completions","model":"any-vlm","capabilities":{"coordinateSpace":"imagePixels"}}"#.utf8)
        let decodedPixel = try JSONDecoder().decode(ProviderPreset.self, from: explicitPixelJSON)
        try check(decodedPixel.capabilities.coordinateSpace == .imagePixels,
                  "explicit capability coordinateSpace=imagePixels is respected generically for any model")

        let sanitized = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","x":640,"y":400}"#,
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800)
        )
        let parsedGLM = try Core.parse(sanitized)
        try check(parsedGLM.x == 500 && parsedGLM.y == 500,
                  "imagePixels unconditionally scales (640,400) on 1280x800 to (500,500), got (\(String(describing: parsedGLM.x)),\(String(describing: parsedGLM.y)))")

        // Out-of-bounds Retina 2x (2560 > 1280+40) & huge 1e300 must fail validation (never clamp to 1000 or trap!)
        let oobSanitized = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","x":2560,"y":400}"#,
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800)
        )
        try check((try? Core.parse(oobSanitized)) == nil, "imagePixels rejects Retina 2x out-of-range x=2560 instead of clamping to edge")
        let hugeSanitized = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","x":1e300,"y":400}"#,
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800)
        )
        try check((try? Core.parse(hugeSanitized)) == nil, "imagePixels handles 1e300 safely without fatal trap")

        // Full-width annotate clamping (x+w <= 1000) & circle radius/guide keys preserved
        let boxSanitized = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"annotate","shape":"box","x":16,"y":0,"w":1264,"h":800,"label":"框"}"#,
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800)
        )
        let boxObj = try JSONSerialization.jsonObject(with: Data(boxSanitized.utf8)) as! [String: Any]
        let bx = boxObj["x"] as? Int ?? 9999
        let bw = boxObj["w"] as? Int ?? 9999
        try check(bx + bw <= 1000, "imagePixels annotate clamps x+w <= 1000 (got \(bx)+\(bw))")
        let arcSanitized = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"annotate","shape":"arc","x":640,"y":400,"radius":128,"startAngle":0,"endAngle":180,"strokeWidth":3}"#,
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800)
        )
        let arcObj = try JSONSerialization.jsonObject(with: Data(arcSanitized.utf8)) as! [String: Any]
        try check((arcObj["radius"] as? Int) == 160 && arcObj["startAngle"] != nil && arcObj["strokeWidth"] != nil,
                  "imagePixels preserves and scales annotate arc/circle extended fields against min(W,H)")

        // Pixel-space modelContext vs norm1000 byte stability
        let ctxPic = try Picture(makeImage(width: 1568, height: 980, seed: 2))
        let btnItem = AXItem(id: 1, role: "AXButton", label: "确定", frame: CGRect(x: 500, y: 400, width: 100, height: 40), canPress: true)
        let ctxObs = makeObs(items: [btnItem], isDesktop: true, picture: ctxPic, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        try check(ctxObs.modelContext == ctxObs.modelContext(coordinateSpace: .norm1000),
                  "norm1000 modelContext stays byte-identical")
        let pxCtx = ctxObs.modelContext(coordinateSpace: .imagePixels)
        try check(pxCtx.contains("1568x980") && !pxCtx.contains("0..1000"),
                  "imagePixels modelContext advertises pixel dimensions instead of 0..1000")

        let glmTool = ModelClient.chatTool(guideMode: false, withElements: false, siteEvidence: false, coordinateSpace: .imagePixels)
        let glmProps = (((glmTool["function"] as? [String: Any])?["parameters"] as? [String: Any])?["properties"] as? [String: Any]) ?? [:]
        try check((glmProps["x"] as? [String: Any])?["maximum"] == nil,
                  "imagePixels tool schema omits maximum: 1000 on x")
    }

    // MARK: - 5. DuplexOmniWSPeer (Audio-Before-Image, <=120KB Adaptive Encode, Idle-Only Rollover)

    private static func testDuplexOmniWSPeerAndTransportPrefs() async throws {
        // Preferences realtimeVoiceTransport default, legacy decode & ModelProfile multi-profile persistence
        let defPrefs = Preferences()
        try check(defPrefs.realtimeVoiceTransport == .auto, "realtimeVoiceTransport defaults to .auto")
        let legacyDecoded = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        try check(legacyDecoded.realtimeVoiceTransport == .auto, "legacy Preferences JSON decodes realtimeVoiceTransport as .auto")

        var profileA = Preferences()
        profileA.profileName = "方案A"
        profileA.activeProvider.baseURL = "https://ws-demo.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"
        profileA.activeProvider.apiProtocol = .webrtc
        profileA.activeProvider.model = "qwen3.8-omni-flash-realtime"
        profileA.realtimeVoiceTransport = .realtimeWS
        var profileB = profileA.newProfile(copy: false)
        try check(profileB.realtimeVoiceTransport == .auto, "newProfile(copy: false) resets realtimeVoiceTransport to .auto")
        profileB.profileName = "方案B"
        profileB.activeProvider.baseURL = "https://ark.cn-beijing.volces.com/api/plan/v3"
        profileB.activeProvider.apiProtocol = .chat
        profileB.activeProvider.model = "doubao-seed-2.1-lite"
        profileB.realtimeVoiceTransport = .webrtc
        let backToA = try profileB.switchingProfile(to: "方案A")
        try check(backToA.realtimeVoiceTransport == .realtimeWS, "switchingProfile preserves profile A realtimeVoiceTransport == .realtimeWS")
        let backToB = try backToA.switchingProfile(to: "方案B")
        try check(backToB.realtimeVoiceTransport == .webrtc, "switchingProfile preserves profile B realtimeVoiceTransport == .webrtc")

        // v0.6.0 legacy ModelProfile JSON without realtimeVoiceTransport field must decode cleanly
        let encodedProfile = try JSONEncoder().encode(ModelProfile(profileA))
        var rawProfileDict = try JSONSerialization.jsonObject(with: encodedProfile) as! [String: Any]
        rawProfileDict.removeValue(forKey: "realtimeVoiceTransport")
        let legacyProfileData = try JSONSerialization.data(withJSONObject: rawProfileDict)
        let decodedLegacyProfile = try JSONDecoder().decode(ModelProfile.self, from: legacyProfileData)
        try check(decodedLegacyProfile.realtimeVoiceTransport == .auto, "v0.6.0 legacy ModelProfile JSON decodes realtimeVoiceTransport as .auto")

        final class SocketDispenser: @unchecked Sendable {
            private let lock = NSLock()
            private let sockets: [MockDuplexSocket]
            private var index = 0
            init(_ sockets: [MockDuplexSocket]) { self.sockets = sockets }
            func next() -> MockDuplexSocket {
                lock.withLock {
                    let s = sockets[min(index, sockets.count - 1)]
                    index += 1
                    return s
                }
            }
        }
        let sock1 = MockDuplexSocket()
        let sock2 = MockDuplexSocket()
        let dispenser = SocketDispenser([sock1, sock2])
        let peer = DuplexOmniWSPeer(
            endpoint: "https://ws-demo.cn-beijing.maas.aliyuncs.com/compatible-mode/v1",
            model: "qwen3.8-omni-flash-realtime",
            socketFactory: { _, _, _, _ in dispenser.next() }
        )
        defer { peer.close() }

        try await peer.connect(apiKey: "test-key")
        let cfg = WebRTCReservationPool.sessionConfig(
            guideMode: false, voiceReply: false, apps: [], route: .liveTools, directPolicy: .keyboardSafe
        )
        try await peer.updateSessionAndAwaitAck(cfg, timeoutMs: 2000)

        // Push dense image BEFORE any mic audio -> must send silent PCM16 append BEFORE image append, <= 120KB raw!
        let denseImg = try makeImage(width: 1280, height: 800, seed: 3)
        try check(peer.pushFrame(denseImg), "pushFrame accepted")
        var sawAudioBeforeImage = false
        for _ in 0..<40 {
            let sent = sock1.sent
            let audioIdx = sent.firstIndex(where: { ($0["type"] as? String) == "input_audio_buffer.append" })
            let imageIdx = sent.firstIndex(where: { ($0["type"] as? String) == "input_image_buffer.append" })
            if let a = audioIdx, let i = imageIdx {
                try check(a < i, "audio_buffer.append must precede image_buffer.append")
                let b64 = sent[i]["image"] as? String ?? ""
                let rawBytes = Data(base64Encoded: b64)?.count ?? 0
                try check(rawBytes > 0 && rawBytes <= BailianRealtimeSocket.retryMaxRawImageBytes,
                          "adaptive WS frame raw bytes <= 120KB (got \(rawBytes))")
                sawAudioBeforeImage = true
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(sawAudioBeforeImage, "DuplexOmniWSPeer enforced audio-before-image ordering")
        let flushed = await peer.awaitPendingFrames(timeoutMs: 350)
        try check(flushed, "DuplexOmniWSPeer.awaitPendingFrames returns true once queued image drains")

        // Idle-only rollover: simulate 12 completed turns
        for turn in 1...12 {
            sock1.pushInbound(["type": "response.done", "response": ["id": "r_\(turn)", "status": "completed"]])
        }
        for _ in 0..<40 {
            if peer.completedTurnCount >= 12 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try check(peer.completedTurnCount == 12, "completedTurnCount tracked 12 turns")
        try check(!peer.shouldRolloverWhenIdle(maxTurns: 12, minIdleSeconds: 60),
                  "rollover blocked when idle time < minIdleSeconds")
        try check(peer.shouldRolloverWhenIdle(maxTurns: 12, minIdleSeconds: 0),
                  "rollover allowed once idle & >= 12 turns")

        try await peer.rolloverIfIdle(apiKey: "test-key", sessionConfig: cfg, maxTurns: 12, minIdleSeconds: 0)
        try check(sock1.wasClosed && peer.completedTurnCount == 0 && peer.audioFramesSent == 0,
                  "idle rollover swapped cleanly to socket 2, closed socket 1, and reset counters")
    }
}
