import CoreGraphics
import Foundation

/// Wave 5 regression suite:
/// - Positive, window/focus-scoped `TextInputGate` & `TextInputLicense` (normal, ActionBatch, live)
/// - Anti-blind-typing guards (Mail sidebar AXCell, AX timeout, ordinary button click, window switch, hotkey app)
/// - Context-scoped, risk-aware `ProgressGuard` (10-region coloring, A<->B ping-pong, send/delete/submit/toggle lock)
/// - Tri-state history (`EXECUTED` / `UNCONFIRMED` / `BLOCKED`) & honest click/intercept counters
/// - P0 local deterministic `ArithmeticVerificationGuard` (Chinese numerals, thousand separators, mismatch rejection)
/// - Prompt keyboard-first policy & user explicit click-by-click deference
@MainActor enum LiveWave5Tests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave5Tests failed: \(msg)") }
    }

    private static let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)

    private static func makeImage(width: Int = 256, height: Int = 160, seed: UInt8 = 40) throws -> CGImage {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let checker: UInt8 = ((x / 16 + y / 16) % 2 == 0) ? 20 : 190
                pixels[idx] = UInt8((Int(checker) + Int(seed)) % 256)
                pixels[idx + 1] = UInt8((Int(checker) + Int(seed) * 2) % 256)
                pixels[idx + 2] = UInt8((Int(checker) + 90) % 256)
                pixels[idx + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw DiveError("LiveWave5Tests failed to synthesize CGImage")
        }
        return cg
    }

    private static func makeObs(
        pid: pid_t = 500,
        bundle: String = "example.app",
        name: String = "TestApp",
        windowID: CGWindowID = 1001,
        windowTitle: String = "Workspace",
        windowFrame: CGRect? = CGRect(x: 0, y: 0, width: 1280, height: 800),
        focusedRole: String = "AXWindow",
        focusedFrame: CGRect? = nil,
        focusedIsEditable: Bool? = nil,
        secure: Bool = false,
        items: [AXItem] = [],
        readouts: [AXReadout] = [],
        textRegions: [CGRect] = [],
        seed: UInt8 = 40
    ) throws -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
            scrollAreas: [],
            focusedIsEmpty: nil,
            focusedIsEditable: focusedIsEditable,
            textRegions: textRegions,
            readouts: readouts
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: try Picture(try makeImage(seed: seed)),
            captured: Date(),
            isDesktop: true,
            windowBounds: windowFrame
        )
    }

    private static func keypadItems() -> [AXItem] {
        var items = [AXItem]()
        var id = 1
        let labels = ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "+", "−", "×", "÷", "=", "AC"]
        for (idx, lbl) in labels.enumerated() {
            let col = idx % 4
            let row = idx / 4
            items.append(AXItem(
                id: id,
                role: "AXButton",
                label: lbl,
                frame: CGRect(x: 800 + CGFloat(col * 60), y: 260 + CGFloat(row * 56), width: 52, height: 48),
                canPress: true
            ))
            id += 1
        }
        return items
    }

    static func run() async throws {
        try testTextInputGatePositiveCapabilityAndAntiBlindTyping()
        try testTextInputLicenseLifecycleAndActionBatchUnification()
        try testTenRegionColoringAndPingPongProtection()
        try testHighRiskAndToggleNeverAutoRelease()
        try testPassiveBackgroundAndWebNotificationDoNotUnlockOrFalsePass()
        try testBlockedRepeatCountersAndHonestDiagnostics()
        try testArithmeticVerificationGuard()
        try testPromptAndIncrementalKVTriState()
        try await testVoiceInterruptionAndNormalPathZeroExtraCalls()
        try testOutputTokenBudgetAndTruncationError()
        try testLiveEarlyClauseGateAndAdditiveSpeech()
        print("PASS LiveWave5Tests (TextInputGate, scoped license, ProgressGuard, arithmetic verifier, output budget/recovery, Live early-clause & tri-state KV)")
    }

    // MARK: - 1. Positive TextInputGate & All Anti-Blind-Typing Counterexamples

    private static func testTextInputGatePositiveCapabilityAndAntiBlindTyping() throws {
        // 1a. Mail sidebar AXCell MUST NOT be treated as editable input
        let sidebarRect = CGRect(x: 24, y: 220, width: 180, height: 28)
        let mailSidebarCell = AXItem(id: 12, role: "AXCell", label: "重要, 64 封邮件", frame: sidebarRect, canPress: false)
        let mailObs = try makeObs(
            bundle: "com.apple.mail",
            windowTitle: "收件箱",
            focusedRole: "AXCell",
            focusedFrame: sidebarRect,
            focusedIsEditable: false,
            items: [mailSidebarCell]
        )
        try check(!TextInputGate.isEditableFocus(in: mailObs, secureEventInput: false),
                  "Mail sidebar AXCell must not be editable")
        try check(TextInputGate.evaluate(text: "hello", in: mailObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "TextInputGate strictMode denies typing into Mail sidebar AXCell")
        // Even if focusedIsEditable is nil (unknown), generic AXCell is not editable focus
        let unknownCellObs = try makeObs(focusedRole: "AXCell", focusedFrame: sidebarRect, focusedIsEditable: nil, items: [mailSidebarCell])
        try check(!TextInputGate.isEditableFocus(in: unknownCellObs, secureEventInput: false) &&
                  TextInputGate.evaluate(text: "123", in: unknownCellObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "AXCell without positive settable value stays non-editable")
        // Even if a sidebar cell somehow reports settable, sidebar mailbox hint is not editable focus
        let sneakySidebarObs = try makeObs(focusedRole: "AXCell", focusedFrame: sidebarRect, focusedIsEditable: true, items: [mailSidebarCell])
        try check(!TextInputGate.isEditableFocus(in: sneakySidebarObs, secureEventInput: false) &&
                  TextInputGate.evaluate(text: "123", in: sneakySidebarObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Sidebar mailbox AXCell stays non-editable")
        // Positively editable spreadsheet cell (non-sidebar + focusedIsEditable == true) IS allowed
        let sheetCellRect = CGRect(x: 260, y: 200, width: 90, height: 24)
        let sheetObs = try makeObs(
            windowTitle: "Budget.xlsx",
            focusedRole: "AXCell",
            focusedFrame: sheetCellRect,
            focusedIsEditable: true,
            items: [AXItem(id: 1, role: "AXCell", label: "B2", frame: sheetCellRect, canPress: false)]
        )
        try check(TextInputGate.evaluate(text: "64614", in: sheetObs, license: nil, secureEventInput: false) == .allow(.editableFocus, numericOnly: false),
                  "Positively editable spreadsheet AXCell is allowed")

        // 1b. AX timeout / unavailable empty snapshot MUST fail closed even for numeric payload!
        let axTimeoutObs = try makeObs(
            windowTitle: "",
            windowFrame: nil,
            focusedRole: "",
            focusedFrame: nil,
            items: []
        )
        try check(TextInputGate.evaluate(text: "363*178", in: axTimeoutObs, license: nil, secureEventInput: false) == .deny(.axUnavailable),
                  "AX timeout empty snapshot must NEVER allow blind text input")

        // 1c. App where digits/symbols are hotkeys (no positive numeric keypad cluster, e.g. video player / editor / empty window)
        let videoWebObs = try makeObs(
            bundle: "com.google.Chrome",
            windowTitle: "Video Player",
            focusedRole: "AXWebArea",
            items: [AXItem(id: 1, role: "AXButton", label: "播放", frame: CGRect(x: 200, y: 600, width: 44, height: 32), canPress: true)]
        )
        try check(TextInputGate.evaluate(text: "363*178", in: videoWebObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Strict mode denies unverified focus in video/web windows lacking a positive keypad")

        let hotkeyDesktopObs = try makeObs(
            bundle: "example.editor",
            windowTitle: "Timeline",
            focusedRole: "AXWindow",
            items: [
                AXItem(id: 1, role: "AXButton", label: "Export", frame: CGRect(x: 900, y: 60, width: 80, height: 30), canPress: true),
                AXItem(id: 2, role: "AXButton", label: "Trim", frame: CGRect(x: 800, y: 60, width: 60, height: 30), canPress: true)
            ]
        )
        try check(TextInputGate.evaluate(text: "123", in: hotkeyDesktopObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Strict mode denies window with zero eligible inputs and no keypad cluster")

        // 1d. Positive numeric keypad window (zero app-name hardcoding: bundle is arbitrary "example.numpad")
        let keypadObs = try makeObs(
            bundle: "example.numpad",
            name: "GenericPad",
            windowTitle: "Panel",
            focusedRole: "AXUnknown",
            items: keypadItems()
        )
        try check(TextInputGate.hasPositiveNumericKeypad(in: keypadObs),
                  "Positive keypad cluster detected structurally without app-name hardcoding")
        try check(TextInputGate.evaluate(text: "363*178", in: keypadObs, license: nil, secureEventInput: false) == .allow(.positiveKeypadWindow, numericOnly: true),
                  "Strict numeric expression allowed on positive keypad window")
        try check(!TextInputGate.isStrictKeypadPayload("rm -rf /") &&
                  TextInputGate.evaluate(text: "rm -rf /", in: keypadObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Non-numeric letters denied on keypad window in strict mode")

        // 1e. Secure / password field always denied
        let secureObs = try makeObs(focusedRole: "AXTextField", secure: true)
        try check(TextInputGate.evaluate(text: "secret", in: secureObs, license: nil, secureEventInput: false) == .deny(.secureInput),
                  "Secure input always denied")

        // 1f. Non-text AppKit controls whose AXValue is settable (AXCheckBox, AXSlider, AXSwitch) MUST NEVER be editable focus
        for nonTextRole in ["AXCheckBox", "AXSwitch", "AXSlider", "AXRadioButton"] {
            let ctrlObs = try makeObs(focusedRole: nonTextRole, focusedIsEditable: true)
            try check(!TextInputGate.isEditableFocus(in: ctrlObs, secureEventInput: false),
                      "\(nonTextRole) with settable AXValue must NOT be treated as editable text focus")
            try check(TextInputGate.evaluate(text: "abc", in: ctrlObs, license: nil, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                      "\(nonTextRole) denies text input in strict mode")
        }

        // 1g. Custom HTML/Electron div button inside AXWebArea (hit == nil) with .target change must NOT grant TextInputLicense
        let webBefore = try makeObs(bundle: "com.google.Chrome", windowID: 205, focusedRole: "AXWebArea", seed: 10)
        let webAfter = try makeObs(bundle: "com.google.Chrome", windowID: 205, focusedRole: "AXWebArea", seed: 150)
        let webClick = Action(kind: .click, x: 500, y: 400, count: 1, button: "left")
        let webFb = ActionFeedback.compare(before: webBefore, after: webAfter, action: webClick)
        let webLic = TextInputGate.updatedLicense(previous: nil, after: webClick, before: webBefore, after: webAfter, feedback: webFb, hit: nil, secureEventInput: false)
        try check(webLic == nil, "Clicking custom HTML div button (hit == nil) in AXWebArea must NOT grant TextInputLicense")

        // 1h. Read-only AXTextField (focusedIsEditable == false) must NEVER grant or allow text
        let roRect = CGRect(x: 100, y: 100, width: 200, height: 28)
        let roItem = AXItem(id: 5, role: "AXTextField", label: "只读", frame: roRect, canPress: false)
        let roObs = try makeObs(focusedRole: "AXTextField", focusedFrame: roRect, focusedIsEditable: false, items: [roItem])
        try check(!TextInputGate.isEditableFocus(in: roObs, secureEventInput: false), "Read-only AXTextField is not editable")
        let roLic = TextInputGate.updatedLicense(previous: nil, after: webClick, before: webBefore, after: roObs, feedback: webFb, hit: roItem, secureEventInput: false)
        try check(roLic == nil, "Clicking read-only AXTextField must NOT mint TextInputLicense")
    }

    // MARK: - 2. Scoped TextInputLicense Lifecycle & ActionBatch Unification

    private static func testTextInputLicenseLifecycleAndActionBatchUnification() throws {
        let btnRect = CGRect(x: 120, y: 120, width: 80, height: 32)
        let ordinaryBtn = AXItem(id: 1, role: "AXButton", label: "设置", frame: btnRect, canPress: true)
        let beforeBtn = try makeObs(windowID: 201, windowTitle: "App", focusedRole: "AXWindow", items: [ordinaryBtn], seed: 10)
        let afterBtn = try makeObs(windowID: 201, windowTitle: "App", focusedRole: "AXButton", focusedFrame: btnRect, items: [ordinaryBtn], seed: 80)
        let clickBtn = Action(kind: .click, x: 125, y: 170, count: 1, button: "left")
        let fbBtn = ActionFeedback.compare(before: beforeBtn, after: afterBtn, action: clickBtn)

        // Clicking an ordinary button MUST NOT grant TextInputLicense!
        let licAfterBtn = TextInputGate.updatedLicense(
            previous: nil, after: clickBtn, before: beforeBtn, after: afterBtn, feedback: fbBtn, hit: ordinaryBtn, secureEventInput: false
        )
        try check(licAfterBtn == nil, "Clicking an ordinary AXButton must NEVER grant TextInputLicense")
        try check(TextInputGate.evaluate(text: "abc", in: afterBtn, license: licAfterBtn, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Strict mode denies typing after ordinary button click")

        // Clicking an editable input grants a scoped license; switching window immediately invalidates it
        let inputRect = CGRect(x: 200, y: 100, width: 240, height: 32)
        let textField = AXItem(id: 2, role: "AXTextField", label: "搜索", frame: inputRect, canPress: false)
        let afterInput = try makeObs(windowID: 201, windowTitle: "App", focusedRole: "AXTextField", focusedFrame: inputRect, focusedIsEditable: true, items: [textField])
        let fbInput = ActionFeedback.compare(before: beforeBtn, after: afterInput, action: clickBtn)
        let licInput = TextInputGate.updatedLicense(
            previous: nil, after: clickBtn, before: beforeBtn, after: afterInput, feedback: fbInput, hit: textField, secureEventInput: false
        )
        try check(licInput != nil && licInput!.matches(afterInput), "Clicking editable field grants scoped license")

        let switchedWindow = try makeObs(pid: 501, windowID: 202, windowTitle: "OtherWindow", focusedRole: "AXWindow", items: [])
        try check(licInput?.matches(switchedWindow) == false, "Window switch immediately revokes TextInputLicense")
        try check(TextInputGate.evaluate(text: "abc", in: switchedWindow, license: licInput, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
                  "Strict mode stops typing after window switch")

        // ActionBatch unification: rejects text on Mail sidebar AXCell, allows text+RETURN on positive keypad window
        let sidebarRect = CGRect(x: 24, y: 220, width: 180, height: 28)
        let mailObs = try makeObs(
            windowID: 301, windowTitle: "Mail", focusedRole: "AXCell", focusedFrame: sidebarRect, focusedIsEditable: false,
            items: [AXItem(id: 12, role: "AXCell", label: "重要, 64 封邮件", frame: sidebarRect, canPress: false)]
        )
        var mailBatch = ActionBatch(
            actions: [Action(kind: .click, x: 100, y: 300, count: 1, button: "left"), Action(kind: .text, text: "hello")],
            in: mailObs, gateGeneration: 1
        )
        try check(mailBatch != nil, "batch initialized")
        mailBatch?.observed(ActionFeedback.compare(before: mailObs, after: mailObs, action: Action(kind: .click, x: 100, y: 300, count: 1, button: "left")),
                            action: Action(kind: .click, x: 100, y: 300, count: 1, button: "left"))
        try check(mailBatch?.next(in: mailObs, currentGateGeneration: 1, secureEventInput: false) == nil,
                  "ActionBatch rejects queued text on non-editable Mail AXCell")

        let keypadObs = try makeObs(windowID: 302, windowTitle: "Pad", focusedRole: "AXUnknown", items: keypadItems())
        let keypadObsAfter = try makeObs(windowID: 302, windowTitle: "Pad", focusedRole: "AXUnknown", items: keypadItems(), seed: 120)
        var keypadBatch = ActionBatch(
            actions: [Action(kind: .text, text: "363*178"), Action(kind: .key, keys: ["RETURN"])],
            in: keypadObs, gateGeneration: 1
        )
        try check(keypadBatch != nil, "ActionBatch accepts text -> RETURN")
        keypadBatch?.observed(ActionFeedback.compare(before: keypadObs, after: keypadObsAfter, action: Action(kind: .text, text: "363*178")),
                              action: Action(kind: .text, text: "363*178"))
        try check(keypadBatch?.next(in: keypadObsAfter, currentGateGeneration: 1, secureEventInput: false)?.keys == ["RETURN"],
                  "ActionBatch advances RETURN after verified text on keypad")
    }

    // MARK: - 3. Ten-Region Coloring & A<->B Ping-Pong Loop Detection

    private static func testTenRegionColoringAndPingPongProtection() throws {
        let baseObs = try makeObs(windowID: 401, windowTitle: "Sketchpad", focusedRole: "AXWebArea", seed: 20)
        let changedObs = try makeObs(windowID: 401, windowTitle: "Sketchpad", focusedRole: "AXWebArea", seed: 140)
        let pinkSwatch = Action(kind: .click, x: 30, y: 260, count: 1, button: "left")
        var guardState = ProgressGuard()

        // Paint 10 DIFFERENT regions (petals 1..10) with the SAME pink swatch, simulating accidental extra swatch click on EVERY petal!
        for i in 0..<10 {
            let petalX = UInt16(250 + (i % 5) * 120)
            let petalY = UInt16(250 + (i / 5) * 180)
            let selectPetal = Action(kind: .click, x: petalX, y: petalY, count: 1, button: "left")

            try guardState.before(selectPetal, in: baseObs)
            let fbPetal = ActionFeedback.compare(before: baseObs, after: changedObs, action: selectPetal)
            _ = try guardState.accept(fbPetal, before: baseObs, action: selectPetal, riskLevel: .low, targetRole: "AXWebArea", targetLabel: "")

            // Even though pinkSwatch was stagnant on previous petal, selecting a NEW petal allows reusing pinkSwatch!
            try check(!guardState.uselessRepeat(pinkSwatch, in: baseObs),
                      "Petal #\(i + 1) must be allowed to reuse low-risk pink swatch after selecting a new object")

            // Click pink swatch (succeeds)
            try guardState.before(pinkSwatch, in: baseObs)
            let fbColor = ActionFeedback.compare(before: baseObs, after: changedObs, action: pinkSwatch)
            _ = try guardState.accept(fbColor, before: baseObs, action: pinkSwatch, riskLevel: .low, targetRole: "AXWebArea", targetLabel: "")

            // Model mistakenly clicks already-selected pink swatch again (no change -> stagnant for current state)
            try guardState.before(pinkSwatch, in: baseObs)
            let fbDup = ActionFeedback.compare(before: baseObs, after: baseObs, action: pinkSwatch)
            _ = try guardState.accept(fbDup, before: baseObs, action: pinkSwatch, riskLevel: .low, targetRole: "AXWebArea", targetLabel: "")

            // Immediately repeating pinkSwatch WITHOUT selecting a new petal MUST stay blocked!
            try check(guardState.uselessRepeat(pinkSwatch, in: baseObs),
                      "Immediate duplicate click on already-selected pink swatch must stay blocked before switching object")
        }

        // Now verify A <-> B ping-pong protection: clicking the SAME A then failing at SAME B triggers ping-pong lock!
        var ppGuard = ProgressGuard()
        let spotA = Action(kind: .click, x: 600, y: 400, count: 1, button: "left")
        let spotB = Action(kind: .click, x: 100, y: 200, count: 1, button: "left")
        // Cycle 1: A succeeds -> B fails (records trigger pair A -> B)
        try ppGuard.before(spotA, in: baseObs)
        _ = try ppGuard.accept(ActionFeedback.compare(before: baseObs, after: changedObs, action: spotA), before: baseObs, action: spotA)
        try ppGuard.before(spotB, in: baseObs)
        _ = try ppGuard.accept(ActionFeedback.compare(before: baseObs, after: baseObs, action: spotB), before: baseObs, action: spotB)
        // Cycle 2: A succeeds AGAIN at the SAME coordinate -> B MUST remain blocked as A<->B ping-pong!
        try ppGuard.before(spotA, in: baseObs)
        _ = try ppGuard.accept(ActionFeedback.compare(before: baseObs, after: changedObs, action: spotA), before: baseObs, action: spotA)
        try check(ppGuard.uselessRepeat(spotB, in: baseObs),
                  "A<->B ping-pong on same pair must NOT release spot B")
        let ppVerdict = ppGuard.recordBlockedRepeat(spotB, in: baseObs)
        if case .pingPongDetected = ppVerdict {
            // expected
        } else {
            throw DiveError("Expected .pingPongDetected on A<->B oscillation, got \(ppVerdict)")
        }
    }

    // MARK: - 4. High-Risk, Send, Submit, Delete & Toggle Controls Never Auto-Release

    private static func testHighRiskAndToggleNeverAutoRelease() throws {
        let sendBtn = AXItem(id: 1, role: "AXButton", label: "发送", frame: CGRect(x: 900, y: 700, width: 80, height: 36), canPress: true)
        let toggleBtn = AXItem(id: 2, role: "AXSwitch", label: "自动播放", frame: CGRect(x: 900, y: 200, width: 60, height: 30), canPress: true)
        let otherField = AXItem(id: 3, role: "AXTextField", label: "备注", frame: CGRect(x: 200, y: 300, width: 200, height: 32), canPress: false)
        let baseObs = try makeObs(windowID: 501, items: [sendBtn, toggleBtn, otherField], seed: 30)
        let changedObs = try makeObs(windowID: 501, items: [sendBtn, toggleBtn, otherField], seed: 150)

        var guardState = ProgressGuard()
        let clickSend = Action(kind: .clickElement, id: 1)
        let clickToggle = Action(kind: .clickElement, id: 2)
        let clickOther = Action(kind: .click, x: 200, y: 400, count: 1, button: "left")

        // Send click with delayed response (no visible change yet)
        try guardState.before(clickSend, in: baseObs)
        _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: baseObs, action: clickSend),
                                  before: baseObs, action: clickSend, riskLevel: .high, targetRole: "AXButton", targetLabel: "发送")
        // Toggle click with no visible change
        try guardState.before(clickToggle, in: baseObs)
        _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: baseObs, action: clickToggle),
                                  before: baseObs, action: clickToggle, riskLevel: .medium, targetRole: "AXSwitch", targetLabel: "自动播放")

        // Click another object & type text (substantive state changes!)
        try guardState.before(clickOther, in: baseObs)
        _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: changedObs, action: clickOther),
                                  before: baseObs, action: clickOther, riskLevel: .low)
        let typeNote = Action(kind: .text, text: "补充说明")
        try guardState.before(typeNote, in: baseObs)
        _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: changedObs, action: typeNote),
                                  before: baseObs, action: typeNote, riskLevel: .low)

        // Both send and toggle MUST STILL BE BLOCKED even after 6+ low-risk stagnant clicks (no FIFO eviction)
        // AND even when shifting >=15pt horizontally inside the same wide "发送" button!
        for k in 0..<7 {
            let lowAct = Action(kind: .click, x: UInt16(80 + k * 70), y: 500, count: 1, button: "left")
            try guardState.before(lowAct, in: baseObs)
            _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: baseObs, action: lowAct),
                                      before: baseObs, action: lowAct, riskLevel: .low)
            // Reset ineffective via harmless unrelated edit so loop stays below stagnation limit
            let edit = Action(kind: .text, text: "x")
            try guardState.before(edit, in: baseObs)
            _ = try guardState.accept(ActionFeedback.compare(before: baseObs, after: changedObs, action: edit),
                                      before: baseObs, action: edit, riskLevel: .low)
        }
        try check(guardState.uselessRepeat(clickSend, in: baseObs, currentHit: sendBtn),
                  "Send button must NEVER be evicted by 7 subsequent low-risk stagnant clicks")
        let shiftedSendClick = Action(kind: .click, x: UInt16((970.0 / 1280.0 * 1000).rounded()), y: UInt16((718.0 / 800.0 * 1000).rounded()), count: 1, button: "left")
        try check(guardState.uselessRepeat(shiftedSendClick, in: baseObs, currentHit: sendBtn),
                  "Shifting >=15pt inside the same wide Send button frame must remain blocked")
        try check(guardState.uselessRepeat(clickToggle, in: baseObs, currentHit: toggleBtn),
                  "Toggle switch must NEVER auto-release after unrelated edits")
    }

    // MARK: - 5. Passive Background / Video / Web Async Notification Never Unlock or False-Pass

    private static func testPassiveBackgroundAndWebNotificationDoNotUnlockOrFalsePass() throws {
        // Synthesize Chrome web page with an AXButton in top bar + AXStaticText + distant static toast popup
        let topBtn = AXItem(id: 1, role: "AXButton", label: "刷新", frame: CGRect(x: 40, y: 40, width: 32, height: 28), canPress: true)
        let staticTextRect = CGRect(x: 120, y: 120, width: 200, height: 28)
        let beforeWeb = try makeObs(
            bundle: "com.google.Chrome", windowID: 601, focusedRole: "AXWebArea",
            items: [topBtn], textRegions: [staticTextRect], seed: 50
        )
        // Only a distant notification pixel area changes far from click point (200, 500)
        var afterWeb = beforeWeb
        let w = 256, h = 160
        var pixels = [UInt8](repeating: 30, count: w * h * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) { pixels[i + 3] = 255 }
        guard let p0 = CGDataProvider(data: Data(pixels) as CFData),
              let cg0 = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: p0, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw DiveError("failed to create base web cg")
        }
        // Paint a high-contrast settled white toast in top-right corner (far from click at bottom-left)
        for y in 4..<44 {
            for x in 176..<252 {
                let idx = (y * w + x) * 4
                pixels[idx] = 250; pixels[idx + 1] = 250; pixels[idx + 2] = 250; pixels[idx + 3] = 255
            }
        }
        guard let p1 = CGDataProvider(data: Data(pixels) as CFData),
              let cg1 = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                provider: p1, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw DiveError("failed to create toast web cg")
        }
        let obsBeforeToast = Observation(pid: 500, bundle: "com.google.Chrome", name: "Chrome", windowID: 601, bounds: bounds,
                                         ax: beforeWeb.ax, picture: try Picture(cg0), captured: Date(), isDesktop: true, windowBounds: bounds)
        afterWeb = Observation(pid: 500, bundle: "com.google.Chrome", name: "Chrome", windowID: 601, bounds: bounds,
                               ax: beforeWeb.ax, picture: try Picture(cg1), captured: Date(), isDesktop: true, windowBounds: bounds)

        let clickBlank = Action(kind: .click, x: 150, y: 750, count: 1, button: "left")
        let fbToast = ActionFeedback.compare(before: obsBeforeToast, after: afterWeb, action: clickBlank)
        try check(!fbToast.changed && fbToast.evidence == .background,
                  "Distant web async toast must remain .background (auxiliary only), NOT changed=true; got \(fbToast.evidence)")

        // Verify .background never advances interactionStateRevision or unlocks dead spots
        var guardState = ProgressGuard()
        let revBefore = guardState.interactionStateRevision
        try guardState.before(clickBlank, in: obsBeforeToast)
        _ = try guardState.accept(fbToast, before: obsBeforeToast, action: clickBlank)
        try check(guardState.interactionStateRevision == revBefore,
                  "Passive .background change must NEVER advance interactionStateRevision")
        try check(guardState.uselessRepeat(clickBlank, in: afterWeb),
                  "Dead spot remains blocked after distant web toast")
    }

    // MARK: - 6. Independent Actual-Click vs Blocked-Repeat Counters

    private static func testBlockedRepeatCountersAndHonestDiagnostics() throws {
        let obs = try makeObs(windowID: 701, seed: 60)
        var guardState = ProgressGuard()
        let click = Action(kind: .click, x: 400, y: 400, count: 1, button: "left")
        try guardState.before(click, in: obs)
        _ = try guardState.accept(ActionFeedback.compare(before: obs, after: obs, action: click), before: obs, action: click)

        try check(guardState.actualClickCount == 1 && guardState.blockedRepeatCount == 0,
                  "1 real click dispatched, 0 blocked repeats")
        let v1 = guardState.recordBlockedRepeat(click, in: obs, maxConsecutiveLimit: 3)
        let v2 = guardState.recordBlockedRepeat(click, in: obs, maxConsecutiveLimit: 3)
        let v3 = guardState.recordBlockedRepeat(click, in: obs, maxConsecutiveLimit: 3)
        try check(v1 == .firstIntercept(actualClicks: 1, blockedRepeats: 1), "first intercept reports 1 actual click, 1 blocked")
        try check(v2 == .repeatedIntercept(actualClicks: 1, blockedRepeats: 2), "second intercept reports 1 actual click, 2 blocked")
        try check(v3 == .exhausted(actualClicks: 1, blockedRepeats: 3), "third consecutive intercept exhausts cleanly")
        try check(guardState.actualClickCount == 1 && guardState.blockedRepeatCount == 3,
                  "actual clicks and blocked repeats stay strictly separated")

        // Obeying [BLOCKED] and switching to a DIFFERENT blocked spot X2 starts consecutive counter fresh (1, not exhausted!)
        let click2 = Action(kind: .click, x: 700, y: 400, count: 1, button: "left")
        try guardState.before(click2, in: obs)
        _ = try guardState.accept(ActionFeedback.compare(before: obs, after: obs, action: click2), before: obs, action: click2)
        let vX2 = guardState.recordBlockedRepeat(click2, in: obs, maxConsecutiveLimit: 3)
        try check(vX2 == .firstIntercept(actualClicks: 1, blockedRepeats: 1),
                  "First block on a distinct spot X2 must start at blockedRepeats=1, got \(vX2)")
    }

    // MARK: - 7. P0 Deterministic Arithmetic Verification Guard

    private static func testArithmeticVerificationGuard() throws {
        // 7a. Real regression from logs: Chinese spoken goal "三百六十三乘以一百七十八", screen "36×768× = 27,648", summary "363 × 178 = 27,648"
        let logCase = ArithmeticVerificationGuard.verify(
            goal: "三百六十三乘以一百七十八。",
            evidence: "计算器显示算式 36×768×，结果为 27,648。",
            summary: "计算器算得 363 × 178 = 27,648。"
        )
        if case .mismatch(_, let expr, let val) = logCase {
            try check(expr == "363 * 178" && abs(val - 64614) < 1e-6, "parsed 363 * 178 = 64614")
        } else {
            throw DiveError("Must reject logged 363×178 = 27,648 mismatch, got \(logCase)")
        }

        // 7b. Wrong expression that is self-consistent (36 × 768 = 27,648 in both evidence and summary)
        let selfConsistentWrong = ArithmeticVerificationGuard.verify(
            goal: "三百六十三乘以一百七十八",
            evidence: "计算器显示算式 36×768，结果为 27,648",
            summary: "计算结果为 27,648"
        )
        if case .mismatch = selfConsistentWrong {} else {
            throw DiveError("Must reject wrong expression even when self-consistent, got \(selfConsistentWrong)")
        }

        // 7c. Correct expression but wrong final result (64,615)
        let rightExprWrongVal = ArithmeticVerificationGuard.verify(
            goal: "帮我算 363 × 178",
            evidence: "计算器显示算式 363×178，结果为 64,615",
            summary: "363 × 178 = 64,615"
        )
        if case .mismatch = rightExprWrongVal {} else {
            throw DiveError("Must reject correct expression with wrong numeric result, got \(rightExprWrongVal)")
        }

        // 7d. Correct Chinese numeral calculation with thousand separator passes
        let correctChinese = ArithmeticVerificationGuard.verify(
            goal: "三百六十三乘以一百七十八。",
            evidence: "计算器显示算式 363×178，结果为 64,614。",
            summary: "计算器算得 363 × 178 = 64,614。"
        )
        try check(correctChinese == .verified(expression: "363 * 178", expected: 64614),
                  "Correct Chinese calculation verified cleanly: \(correctChinese)")

        // 7e. Thousand separators, decimals, negatives, and operator precedence
        let decimalCase = ArithmeticVerificationGuard.verify(
            goal: "计算 1,314 × 2,560",
            evidence: "显示 1314×2560 = 3,363,840",
            summary: "1,314 × 2,560 = 3,363,840"
        )
        try check(decimalCase == .verified(expression: "1314 * 2560", expected: 3363840),
                  "Thousand-separated multiplication verified: \(decimalCase)")

        let negDecimal = ArithmeticVerificationGuard.verify(
            goal: "负十二点五加上二十点五",
            evidence: "-12.5 + 20.5 = 8",
            summary: "结果是 8"
        )
        try check(negDecimal == .verified(expression: "-12.5 + 20.5", expected: 8),
                  "Negative + decimal Chinese expression verified: \(negDecimal)")

        // Carbon P0 #2 regressions: 零十X, X万Y shorthand, %, 去除以, parenthesized （64,614）, prose "一致"/"一下", parenthetical notes
        try check(ArithmeticVerificationGuard.parseChineseNumber("一千零十五") == 1015, "一千零十五 = 1015")
        try check(ArithmeticVerificationGuard.parseChineseNumber("一万零十二") == 10012, "一万零十二 = 10012")
        try check(ArithmeticVerificationGuard.parseChineseNumber("一万五") == 15000, "一万五 = 15000")
        try check(ArithmeticVerificationGuard.verify(goal: "帮我算 200 × 15%", evidence: "200×15% = 30", summary: "30") == .verified(expression: "200 * 0.15", expected: 30),
                  "Percentage calculation 200 * 15% = 30 verified")
        try check(ArithmeticVerificationGuard.verify(goal: "10 去除以 2", evidence: "10 / 2 = 5", summary: "5") == .verified(expression: "10 / 2", expected: 5),
                  "'去除以' parses cleanly as division")
        try check(ArithmeticVerificationGuard.verify(goal: "计算 363 × 178（用计算器）", evidence: "计算器显示 64,614，与目标一致", summary: "最终结果为（64,614）") == .verified(expression: "363 * 178", expected: 64614),
                  "Parenthetical notes, full-width （64,614）, and prose '一致' do not cause false mismatch")
        // Carbon Round-2 regression: 1-char Chinese operands adjacent to CJK verb ('算'/'是') + math op must NOT be truncated!
        try check(ArithmeticVerificationGuard.verify(goal: "帮我算五加三百六十三乘以一百七十八", evidence: "5 + 363 × 178 = 64,619", summary: "64,619") == .verified(expression: "5 + 363 * 178", expected: 64619),
                  "Leading 1-char Chinese operand adjacent to '算' preserved: 5 + 363 * 178 = 64619")
        try check(ArithmeticVerificationGuard.verify(goal: "三百六十三乘以一百七十八加五是多少", evidence: "363 × 178 + 5 = 64,619", summary: "64,619") == .verified(expression: "363 * 178 + 5", expected: 64619),
                  "Trailing 1-char Chinese operand adjacent to '是' preserved: 363 * 178 + 5 = 64619")
        try check(ArithmeticVerificationGuard.verify(goal: "帮我算五加三", evidence: "5 + 3 = 8", summary: "结果是 8") == .verified(expression: "5 + 3", expected: 8),
                  "Two 1-char Chinese operands '帮我算五加三' = 8 verified")

        // 7f. Unconfirmed claim with no numeric result rejected
        let missingResult = ArithmeticVerificationGuard.verify(
            goal: "512 × 137",
            evidence: "已点击等号",
            summary: "已经计算完成。"
        )
        if case .mismatch = missingResult {} else {
            throw DiveError("Must reject unconfirmed completion lacking numeric result")
        }

        // 7g. Non-arithmetic GUI goals (dates, ranges, URLs, CIDRs, phones, versions, product names, multi-expr) MUST be .notApplicable
        let nonMathGoals = [
            "打开 2026-12-28 报告",
            "打开2026-12-28报告",
            "查看 2026/12/28 账单",
            "导出 2026-12 报表",
            "打开优酷，切到 101-120 集",
            "筛选 100-200 元商品",
            "打印第 1-5 页",
            "预约 12:30-13:30 会议室",
            "下载 v1.2-3 安装包",
            "拨打 400-820-8820",
            "配置 192.168.1.0/24 路由",
            "打开 https://example.com/2026/05/post",
            "搜索 iPhone 15 Plus 256G",
            "点击第 3 个商品",
            "帮我计算一加二加三加四加五一直加到十",
            "先算 363 × 178 填入备忘录，最后关闭计算器",
            "计算 10 + 20 和 30 + 40"
        ]
        for g in nonMathGoals {
            let v = ArithmeticVerificationGuard.verify(goal: g, evidence: "已完成画面操作", summary: "已完成")
            try check(v == .notApplicable, "Non-math / multi-step goal '\(g)' must be .notApplicable, got \(v)")
        }
    }

    // MARK: - 8. Prompt Keyboard-First Policy, Explicit Click Deference & Tri-State KV Preservation

    private static func testPromptAndIncrementalKVTriState() throws {
        let prompt = ModelClient.directive(coordinateSpace: .imagePixels)
        try check(prompt.contains("优先一次性调用 text 键入完整内容"),
                  "Prompt includes continuous one-shot keyboard typing rule")
        try check(prompt.contains("用户明确要求逐个点击或指定某种操作方式，严格遵循用户要求"),
                  "Prompt explicitly preserves user-requested click-by-click mode")
        try check(prompt.contains("文档/聊天原文则严格按用户原样输入"),
                  "Prompt confines ASCII math operator guidance to calculation interfaces, preserving raw text in docs/chats")

        // Verify incrementalKVContext retains [EXECUTED, [BLOCKED, and 【结果核验 tri-state records cleanly
        let history = [
            "第1步 [EXECUTED · 已确认生效]：Sketchpad / click (804, 578) · 操作位置的画面有变化",
            "第2步 [EXECUTED · 未检测到变化]：Sketchpad / click (37, 220) · 暂未检测到变化",
            "【无效落点禁区】本窗口以下坐标在当前状态下已验证点击未生效，严禁重复点击：(37,220)",
            "[BLOCKED · 未执行] 你刚才提议 click (37, 220) 已被本机拦截未点击（该位置已实际点击 1 次，连续拦截重复提议 1 次）。"
        ]
        let delta = ModelClient.incrementalKVContext(from: history)
        try check(delta.contains(where: { $0.hasPrefix("[BLOCKED · 未执行]") }) &&
                  delta.contains(where: { $0.hasPrefix("【无效落点禁区】") }),
                  "incrementalKVContext preserves BLOCKED and deadZone directives: \(delta)")

        let arithHistory = [
            "第9步 [EXECUTED · 已确认生效]：计算器 / click (1239, 572)",
            "【结果核验拦截】屏幕核验算式（36 * 768）与用户目标算式（363 * 178）不一致"
        ]
        let arithDelta = ModelClient.incrementalKVContext(from: arithHistory)
        try check(arithDelta.contains(where: { $0.hasPrefix("【结果核验拦截】") }),
                  "incrementalKVContext preserves arithmetic verification veto: \(arithDelta)")
    }

    // MARK: - 9. Voice Interruption During Typing/Reflection & Normal Path Zero Extra Calls

    private static func testVoiceInterruptionAndNormalPathZeroExtraCalls() async throws {
        // Verify LiveDispatchGate immediately pauses and bumps generation (invalidating stale reflections & queued batches)
        let gate = LiveDispatchGate()
        let gen0 = gate.generation
        try check(!gate.isPaused, "gate starts open")
        let didPause = gate.pause()
        try check(didPause && gate.isPaused && gate.generation == gen0 + 1,
                  "Voice barge-in immediately pauses gate and bumps generation so stale reflections/batches are discarded")
        // Verify ActionBatch rejects continuation after voice barge-in generation bump
        let obs = try makeObs(windowID: 801, focusedRole: "AXTextField", focusedIsEditable: true)
        var batch = ActionBatch(
            actions: [Action(kind: .text, text: "hello"), Action(kind: .key, keys: ["RETURN"])],
            in: obs, gateGeneration: gen0
        )
        batch?.observed(ActionFeedback.compare(before: obs, after: try makeObs(windowID: 801, focusedRole: "AXTextField", focusedIsEditable: true, seed: 120), action: Action(kind: .text, text: "hello")),
                        action: Action(kind: .text, text: "hello"))
        try check(batch?.next(in: obs, currentGateGeneration: gate.generation, secureEventInput: false) == nil,
                  "ActionBatch immediately invalidates when voice barge-in bumps gate generation")
        gate.resume()

        // Verify normal healthy sequence of 6 distinct effective clicks accumulates 0 blocked repeats and 0 ineffective count
        var healthyGuard = ProgressGuard()
        let baseObs = try makeObs(windowID: 802, seed: 10)
        let nextObs = try makeObs(windowID: 802, seed: 130)
        for i in 0..<6 {
            let act = Action(kind: .click, x: UInt16(150 + i * 110), y: 400, count: 1, button: "left")
            try check(!healthyGuard.uselessRepeat(act, in: baseObs), "normal step \(i) never blocked")
            try healthyGuard.before(act, in: baseObs)
            let fb = ActionFeedback.compare(before: baseObs, after: nextObs, action: act)
            _ = try healthyGuard.accept(fb, before: baseObs, action: act)
        }
        try check(healthyGuard.actualClickCount == 6 && healthyGuard.blockedRepeatCount == 0 && healthyGuard.ineffective == 0,
                  "Healthy continuous execution has 0 blocked repeats and 0 stagnation/reflection triggers")
    }

    // MARK: - 10. Dynamic Output Token Budget & Truncation Error Recovery

    private static func testOutputTokenBudgetAndTruncationError() throws {
        // Normal fast click keeps 1024 tokens
        try check(OutputTokenBudget.resolve(thinking: .off, input: "目标：点击左上角按钮") == 1024,
                  "Ordinary click keeps 1024 fast output budget")
        // Structured table/Excel/openpyxl task gets 4096 even with thinking == .off
        try check(OutputTokenBudget.resolve(thinking: .off, input: "目标：把当前屏幕中的表格原封不动地搬到 Excel，已检查 openpyxl") == 4096,
                  "Structured Excel/openpyxl task gets 4096 budget without turning on thinking")
        // Deterministic escalation chain: 600/1024 -> 4096 -> 8192 -> nil
        try check(OutputTokenBudget.nextEscalatedBudget(after: 600) == 4096, "600 rescue escalates to 4096")
        try check(OutputTokenBudget.nextEscalatedBudget(after: 1024) == 4096, "1024 escalates to 4096")
        try check(OutputTokenBudget.nextEscalatedBudget(after: 4096) == 8192, "4096 escalates to 8192")
        try check(OutputTokenBudget.nextEscalatedBudget(after: 8192) == nil, "8192 caps escalation")
        try check(OutputTokenBudget.resolve(thinking: .off, input: "点击", override: 8192) == 8192,
                  "Explicit override respected up to 8192")
        // ThinkRescue stays compact (600) for ordinary GUI steps, expands to 4096 for structured content,
        // and follows escalated overrides up to 8192.
        try check(OutputTokenBudget.resolveThinkRescue(input: "目标：剪辑", override: nil) == 600,
                  "Normal non-escalated ThinkRescue stays compact at 600 tokens")
        try check(OutputTokenBudget.resolveThinkRescue(input: "目标：把表格原封不动搬到 Excel", override: nil) == 4096,
                  "Structured Excel/script ThinkRescue expands to 4096 tokens")
        try check(OutputTokenBudget.resolveThinkRescue(input: "目标：剪辑", override: 8192) == 8192,
                  "Escalated retry ThinkRescue honors 8192 override")

        // Verify ReplyStream surfaces max_output_tokens DiveError cleanly (upgraded to OutputTruncatedError by nextStreamingCore)
        var stream = ReplyStream()
        let incompleteJSON = #"{"type":"response.incomplete","response":{"status":"incomplete","incomplete_details":{"reason":"max_output_tokens"},"output":[]}}"#
        var caughtTruncated = false
        do {
            try stream.add(Data(incompleteJSON.utf8))
        } catch let err as DiveError {
            caughtTruncated = err.message.contains("max_output_tokens")
        }
        try check(caughtTruncated, "response.incomplete(max_output_tokens) surfaces truncation reason for auto-recovery")
    }

    // MARK: - 11. Live True Incremental "边说边做" Early-Clause Gate & Additive Speech Non-Freeze

    private static func testLiveEarlyClauseGateAndAdditiveSpeech() throws {
        // Safe reversible leading clause extracted cleanly while rest of sentence is still being spoken!
        let videoPartial = "帮我播放这个视频，然后你帮我盯着画面"
        try check(LiveEarlyClauseGate.safeLeadingClause(from: videoPartial) == "帮我播放这个视频",
                  "Extracts safe reversible leading clause '帮我播放这个视频' while user keeps speaking")

        // Conditional / deferred / multi-verb / negated-tail / irreversible leading clauses MUST NEVER trigger early!
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "当出现三九九的时候就暂停，然后告诉我") == nil,
                  "Conditional leading clause must NOT fire early")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我播放这个视频，如果没登录就先别放") == nil,
                  "Conditional '如果' tail must NOT trigger early clause")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我播放这个视频，然后算了不要放了") == nil,
                  "Negated tail '然后算了不要' must NOT trigger early clause")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我打开微信把钱转给张三然后退出") == nil,
                  "Multi-verb transfer lead must NOT trigger early clause")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我播放这个视频再点赞，然后切下一个") == nil,
                  "Multi-verb lead with '再点赞' must NOT trigger early clause")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我删掉这个文件，然后清空废纸篓") == nil,
                  "Irreversible delete clause must NOT fire early")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我发送给张三，然后关掉微信") == nil,
                  "Irreversible send clause must NOT fire early")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我播放这个视频") == nil,
                  "Single clause without continuation connector waits for normal end-of-turn")

        // Additive / status partials allow unfreezing low-risk execution; bare 2-char prefixes & stop/correction stay frozen!
        try check(LiveEarlyClauseGate.isAdditiveOrStatusPartial("然后看到三九九就暂停"),
                  "Multi-word additive follow-up partial classified safe to unfreeze low-risk execution")
        try check(LiveEarlyClauseGate.isAdditiveOrStatusPartial("你在找什么呀"),
                  "Status inquiry classified safe to unfreeze low-risk execution")
        try check(!LiveEarlyClauseGate.isAdditiveOrStatusPartial("等下"),
                  "Bare 2-char '等下' must stay frozen (could precede '等下别点了')")
        try check(!LiveEarlyClauseGate.isAdditiveOrStatusPartial("然后"),
                  "Bare 2-char '然后' must stay frozen (could precede '然后删掉')")
        try check(!LiveEarlyClauseGate.isAdditiveOrStatusPartial("不对，点左边那个"),
                  "Correction partial must stay frozen")
        try check(!LiveEarlyClauseGate.isAdditiveOrStatusPartial("停一下别点了"),
                  "Stop partial must stay frozen")
        try check(!LiveEarlyClauseGate.isAdditiveOrStatusPartial("然后帮我删掉这个"),
                  "Additive partial containing destructive verb must stay frozen")

        // LiveTurnRouter end-to-end: emits onEarlyClause while speech open, preserves active.end != nil response guard!
        let router = LiveTurnRouter()
        var earlyFired = [(Int, String)]()
        var routedRequests = [LiveRequest]()
        router.onEarlyClause = { epoch, clause, _ in earlyFired.append((epoch, clause)) }
        router.onRequest = { routedRequests.append($0) }
        router.ingest(["type": "input_audio_buffer.speech_started", "item_id": "item_live_1"])
        router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "item_live_1", "delta": "帮我播放这个视频，然后你帮我盯着画面"])
        try check(earlyFired.count == 1 && earlyFired[0].1 == "帮我播放这个视频",
                  "LiveTurnRouter emitted safe early clause before speech_stopped: \(earlyFired)")
        // A late response.created while speech is STILL open must still be ignored (cross-turn isolation preserved!)
        router.ingest(["type": "response.created", "response": ["id": "resp_stale_before_end"]])
        router.ingest(["type": "response.done", "response": ["id": "resp_stale_before_end", "status": "completed", "output": []]])
        try check(routedRequests.isEmpty, "Cross-turn active.end != nil isolation remains strictly enforced")
        // Additional partial deltas in the same turn must not emit a duplicate early clause
        router.ingest(["type": "conversation.item.input_audio_transcription.delta", "item_id": "item_live_1", "delta": "出现399就暂停"])
        try check(earlyFired.count == 1, "Same turn emits at most 1 early clause")
    }
}
