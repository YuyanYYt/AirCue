import AppKit
import Carbon
import CoreGraphics
import CoreVideo
import Foundation

/// Wave 22 (CP5.4.2 / CP5.4.3 / CP5.4.4 Verification Suite)
/// Offline, deterministic regression tests covering all 6 pillars:
/// 1. Zero-Tap Cursor Restore & Smooth Glide (`StealthClickEligibility`, `StealthPointerRestore`, `ClickTiming`, `InputExecutor.magneticSmallControlSnap`)
/// 2. Confirm Gate Precision (`ConfirmKeyTapStateMachine` G1–G4, `IrreversibleActionClassifier`, `ConfirmTargetFingerprint.verify`, `Session.isBrowserAddressBarNavigation`, `Session.SurfaceCommitContext`)
/// 3. Real Dropdown Fixes (`ActionFeedback.isEditableTextTarget`, `Evidence.canAdvanceImmediately`, `ActionFeedback.collect`, `detectComboboxBlurWithoutSelection`, `DropdownOptionSnap.snapLeftPaddingIfEligible`, `ProgressGuard`)
/// 4. Non-Fabrication Prompt & DualBrain Gate (`ModelClient.directive`, `ModelClient.berserkSlimDirective`, `ModelClient.message0StaticDelta`, `DirectorBrainClient.isProtectedUserGateQuestion`)
/// 5. CP5.4.3 Luma Parity, Confirmed-Commit Settle & Pre-Capsule Freshness (`Picture.luma`, `DisplayFrameRing.extractLuma320x200`, `ActionFeedback.collect(..., isConfirmedCommit:)`, `ConfirmTargetFingerprint.isPreCapsuleControlCompatible`, `ConfirmTargetFingerprint.verify`)
/// 6. CP5.4.4 Calculator Keyboard-First, Letterbox Crop, Cross-Route Guard, Goal App-List, WorkingMemory Carryover & Semantic RETURN Gate (`WindowFrames.stripBlackLetterboxIfNeeded`, `DisplayFrameRing`, `ActionFeedback.isCrossStreamDesktopRoute`, `InputExecutor`, `StealthClickTimingBudget`, `ModelClient`, `AppTarget`, `ConversationWorkingMemory`, `Session.shouldClassifyPlainReturnAsSending`)
@MainActor
enum LiveWave22CP542Tests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave22CP542Tests failed: \(message)") }
    }

    static func runAll() async throws {
        try test1Pillar1StealthRestoreAndMagneticSnap()
        try test2Pillar2ConfirmKeyTapClassifierFingerprintAndSurface()
        try await test3Pillar3DropdownAndProgressGuardFixes()
        try test4Pillar4NonFabricationPromptAndDualBrainGate()
        try await test5Pillar5LumaParityCommitSettleAndPreCapsuleFreshness()
        try test6Pillar6CP544CalculatorKeyboardSemanticGateAndMemory()
        try test7Pillar7V073KeypadPromptESCBatchAndManifestContract()
        print("PASS LiveWave22CP542Tests (7 CP5.4.2/CP5.4.3/CP5.4.4/v0.7.3 Stealth-Restore, Confirm-Gate, Dropdown, Non-Fabrication, Luma/Commit/Freshness, Calculator/Semantic-RETURN/Memory & Keypad/Prompt/ESC-Batch Pillars)")
    }

    // MARK: - Synthetic Observation & Image Helpers

    nonisolated private static func makeImage(
        width: Int = 1200,
        height: Int = 800,
        baseLuma: UInt8 = 232,
        patches: [(rect: CGRect, luma: UInt8)] = []
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = y * width * 4
            for x in 0..<width {
                let off = row + x * 4
                let luma: UInt8 = (x < 64 && (y % 16) < 8) ? 64 : baseLuma
                rgba[off] = luma; rgba[off + 1] = luma; rgba[off + 2] = luma
            }
        }
        for (rect, luma) in patches {
            let x0 = max(0, Int(rect.minX.rounded(.down))), x1 = min(width, Int(rect.maxX.rounded(.up)))
            let y0 = max(0, Int(rect.minY.rounded(.down))), y1 = min(height, Int(rect.maxY.rounded(.up)))
            guard x0 < x1, y0 < y1 else { continue }
            for y in y0..<y1 {
                let row = y * width * 4
                for x in x0..<x1 {
                    let off = row + x * 4
                    rgba[off] = luma; rgba[off + 1] = luma; rgba[off + 2] = luma
                }
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw DiveError("failed to synthesize \(width)x\(height) CGImage") }
        return cg
    }

    nonisolated private static func makeObservation(
        pid: pid_t = 8201,
        bundle: String = "com.example.WorkspaceApp",
        windowID: CGWindowID = 2001,
        windowTitle: String = "Workspace Form",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 800),
        items: [AXItem] = [],
        focusedRole: String = "",
        focusedFrame: CGRect? = nil,
        focusedIsEditable: Bool? = nil,
        focusedEditableAncestor: Bool = false,
        focusedLabel: String = "",
        focusedInsideWebArea: Bool = false,
        focusedInToolbar: Bool = false,
        webAreaFrame: CGRect? = nil,
        patches: [(rect: CGRect, luma: UInt8)] = []
    ) throws -> Observation {
        let img = try makeImage(width: Int(bounds.width), height: Int(bounds.height), patches: patches)
        let picture = try Picture(img, quality: 0.72)
        let ax = AXContext(
            windowTitle: windowTitle, windowFrame: bounds, items: items, focusedRole: focusedRole,
            secure: false, focusedFrame: focusedFrame, focusedIsEditable: focusedIsEditable,
            axReadable: true, axTraversalComplete: true, axFocusQueryClean: true, hasNonShellAXNode: true,
            focusedEditableAncestor: focusedEditableAncestor, focusedLabel: focusedLabel,
            focusedInsideWebArea: focusedInsideWebArea, focusedInToolbar: focusedInToolbar,
            focusAncestryResolved: true, webAreaFrame: webAreaFrame
        )
        return Observation(
            pid: pid, bundle: bundle, name: "WorkspaceApp", windowID: windowID, bounds: bounds,
            ax: ax, picture: picture, captured: Date(), captureRoute: "test.cp542.synthetic",
            limitedSharing: false, isDesktop: true, isIsolatedUnderlay: false, windowBounds: bounds
        )
    }

    private static func verifyFP(
        _ fp: ConfirmTargetFingerprint,
        pid: pid_t = 901,
        windowID: CGWindowID = 42,
        windowTitle: String = "Credential Settings",
        modalSignature: String = "1:77",
        windowBounds: CGRect = CGRect(x: 80, y: 60, width: 960, height: 680),
        hitRole: String? = "AXButton",
        hitLabel: String = "确认",
        hitFrame: CGRect? = CGRect(x: 500, y: 400, width: 120, height: 36),
        patchMatches: Bool? = true,
        gateGeneration: UInt64? = 7,
        isProtectedTarget: Bool = false
    ) -> ConfirmTargetFingerprint.MatchResult {
        fp.verify(
            pid: pid, windowID: windowID, windowTitle: windowTitle, modalSignature: modalSignature,
            windowBounds: windowBounds, hitRole: hitRole, hitLabel: hitLabel, hitFrame: hitFrame,
            patchMatches: patchMatches, gateGeneration: gateGeneration, isProtectedTarget: isProtectedTarget
        )
    }

    // MARK: - Pillar 1: Zero-Tap Cursor Restore & Smooth Glide

    private static func test1Pillar1StealthRestoreAndMagneticSnap() throws {
        // 1A. StealthClickEligibility exact contract
        try check(StealthClickEligibility.menuTrackingRoles == [
            "AXMenuItem", "AXMenu", "AXPopUpButton", "AXMenuBarItem", "AXMenuButton", "AXMenuBar", "NSMenu"
        ], "menuTrackingRoles must match exact 7 roles")
        try check(StealthClickEligibility.comboboxPostUpNs == 28_000_000, "comboboxPostUpNs must equal 28_000_000")

        for role in StealthClickEligibility.comboBoxRoles {
            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: true, shouldSyncHardwareCursor: true,
                hasHeldMouseButton: false, hitRole: role, isHydratedLink: false, fallbackPromoted: false
            ), "comboBoxRoles hitRole '\(role)' must be excluded")
            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: true, shouldSyncHardwareCursor: true,
                hasHeldMouseButton: false, hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false,
                focusedRole: role
            ), "comboBoxRoles focusedRole '\(role)' must be excluded")
        }
        try check(StealthClickEligibility.isEligible(
            kind: .click, clicks: 1, button: "left", isolated: true, shouldSyncHardwareCursor: true,
            hasHeldMouseButton: false, hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false,
            focusedRole: "AXTextField", isEditorBlurToButton: false
        ), "normal editor-to-button without blur flag must stay eligible")
        try check(!StealthClickEligibility.isEligible(
            kind: .click, clicks: 1, button: "left", isolated: true, shouldSyncHardwareCursor: true,
            hasHeldMouseButton: false, hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false,
            focusedRole: "AXTextField", isEditorBlurToButton: true
        ), "isEditorBlurToButton must exclude stealth click")
        try check(!StealthClickEligibility.isPhysicalMouseStill(secondsSinceMouseMove: 0.1, leftButtonDown: false, rightButtonDown: true)
                  && StealthClickEligibility.isPhysicalMouseStill(secondsSinceMouseMove: 0.035, leftButtonDown: false, rightButtonDown: false),
                  "isPhysicalMouseStill must yield when right button is down")

        // 1B. StealthPointerRestore.shouldRestore
        let saved = CGPoint(x: 110.25, y: 140.5), target = CGPoint(x: 620.75, y: 420.25)
        try check(StealthPointerRestore.shouldRestore(saved: saved, current: CGPoint(x: 623.0, y: 422.0), after: target, hasHeldMouseButton: false, physicalButtonDown: false),
                  "nearTarget within 3.5pt must restore")
        try check(StealthPointerRestore.shouldRestore(saved: saved, current: CGPoint(x: 112.0, y: 141.5), after: target, hasHeldMouseButton: false, physicalButtonDown: false),
                  "staleAtSaved within 3.5pt must restore")
        try check(!StealthPointerRestore.shouldRestore(saved: saved, current: CGPoint(x: 624.5, y: 420.25), after: target, hasHeldMouseButton: false, physicalButtonDown: false),
                  "drift > 3.5pt off both target and saved must yield")
        try check(!StealthPointerRestore.shouldRestore(saved: saved, current: target, after: target, hasHeldMouseButton: false, physicalButtonDown: true),
                  "physicalButtonDown must yield")
        try check(!StealthPointerRestore.shouldRestore(saved: saved, current: target, after: target, hasHeldMouseButton: true, physicalButtonDown: false),
                  "hasHeldMouseButton must yield")

        // 1C. ClickTiming.recordRestoredCursor round-trip
        let timing = ClickTiming()
        try check(timing.restoredCursor == nil, "initial restoredCursor must be nil")
        timing.recordRestoredCursor(false); try check(timing.restoredCursor == false, "recordRestoredCursor(false) round-trip")
        timing.recordRestoredCursor(true); try check(timing.restoredCursor == true, "recordRestoredCursor(true) round-trip")

        // 1D. InputExecutor.magneticSmallControlSnap
        let snapPt = CGPoint(x: 200, y: 200)
        let goodBtn = AXItem(id: 1, role: "AXButton", label: "Next", frame: CGRect(x: 192, y: 190, width: 24, height: 24), canPress: true)
        let secureField = AXItem(id: 2, role: "AXTextField", label: "Pass", frame: CGRect(x: 194, y: 190, width: 24, height: 24), canPress: true, isSecureTextField: true)
        let protectedHit = AXItem.protectedInput(at: CGPoint(x: 201, y: 201))
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: nil, items: [goodBtn, secureField], preferAX: true) == nil,
                  "nearby isSecureTextField must block magnetic snap")
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: protectedHit, items: [goodBtn], preferAX: true) == nil,
                  "protectedInput fresh hit must block magnetic snap")

        let closeStatic = AXItem(id: 3, role: "AXStaticText", label: "Hint", frame: CGRect(x: 190, y: 190, width: 20, height: 20), canPress: false)
        let closeBtn = AXItem(id: 4, role: "AXButton", label: "Go", frame: CGRect(x: 192, y: 192, width: 20, height: 20), canPress: true)
        let marginalBtn = AXItem(id: 6, role: "AXButton", label: "Near", frame: CGRect(x: 198, y: 190, width: 20, height: 20), canPress: true)
        let farBtn = AXItem(id: 5, role: "AXButton", label: "Far", frame: CGRect(x: 201, y: 190, width: 20, height: 20), canPress: true)
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: nil, items: [closeStatic, closeBtn], preferAX: true) == nil,
                  "close non-button candidate (< 4pt margin) must trigger ambiguity guard before screening")
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: nil, items: [closeStatic, farBtn], preferAX: true) == nil,
                  "non-pressable closest candidate must fail role screening without bypassing best.0")
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: nil, items: [goodBtn, marginalBtn], preferAX: false) == nil,
                  "ambiguous second small button (3.53pt < 4pt margin) must reject snap")
        try check(InputExecutor.magneticSmallControlSnap(clickPoint: snapPt, fresh: nil, items: [goodBtn, farBtn], preferAX: false)?.id == 1,
                  "unambiguous small button (6.53pt >= 4pt margin) must snap to best.0")

        // 1E. Session.shouldPromoteStealthFallback
        let fbClick = Action(kind: .click, x: 500, y: 500)
        let webObs = try makeObservation(focusedRole: "AXWebArea", focusedFrame: CGRect(x: 0, y: 88, width: 1200, height: 712))
        let comboObs = try makeObservation(focusedRole: "AXComboBox", focusedFrame: CGRect(x: 500, y: 382, width: 220, height: 36))
        let textObs = try makeObservation(focusedRole: "AXTextField", focusedFrame: CGRect(x: 480, y: 382, width: 240, height: 36), focusedIsEditable: true)
        let smallTargetObs = try makeObservation(focusedRole: "AXWebArea", focusedFrame: webObs.ax.focusedFrame,
                                                 patches: [(rect: CGRect(x: 584, y: 386, width: 32, height: 28), luma: 40)])
        let unchangedFb = ActionFeedback.compare(before: webObs, after: webObs, action: fbClick)
        let comboFb = ActionFeedback.compare(before: webObs, after: comboObs, action: fbClick)
        let targetFb = ActionFeedback.compare(before: webObs, after: smallTargetObs, action: fbClick)
        let focusTextFb = ActionFeedback.compare(before: webObs, after: textObs, action: fbClick)
        let focusReadyFb = ActionFeedback.compare(before: textObs, after: textObs, action: fbClick)
        var popoverFb = unchangedFb; popoverFb.wasCompactPopoverToggle = true
        try check(unchangedFb.evidence == .unchanged && Session.shouldPromoteStealthFallback(for: unchangedFb, before: webObs, after: webObs),
                  ".unchanged non-popover click must promote stealth fallback")
        try check(comboFb.evidence == .focus && comboFb.change < 0.015 && Session.shouldPromoteStealthFallback(for: comboFb, before: webObs, after: comboObs),
                  "AXWebArea -> AXComboBox (<0.015 change) must promote stealth fallback")
        try check(targetFb.evidence == .target && targetFb.change < 0.006 && !Session.shouldPromoteStealthFallback(for: targetFb, before: webObs, after: smallTargetObs),
                  "normal .target click (<0.006 change) must NOT poison StealthFallbackCache")
        try check(focusTextFb.evidence == .focus && focusTextFb.change < 0.006 && !Session.shouldPromoteStealthFallback(for: focusTextFb, before: webObs, after: textObs)
                  && focusReadyFb.evidence == .focusReady && focusReadyFb.change < 0.006 && !Session.shouldPromoteStealthFallback(for: focusReadyFb, before: textObs, after: textObs),
                  "normal .focus/.focusReady text-input clicks (<0.006 change) must NOT poison StealthFallbackCache")
        try check(!Session.shouldPromoteStealthFallback(for: popoverFb, before: webObs, after: webObs),
                  "wasCompactPopoverToggle == true must never promote stealth fallback")
    }

    // MARK: - Pillar 2: Confirm Gate Precision, KeyTap State Machine & Resilient Fingerprint

    private static func test2Pillar2ConfirmKeyTapClassifierFingerprintAndSurface() throws {
        // 2A. ConfirmKeyTapStateMachine (G1-G4)
        var sm = ConfirmKeyTapStateMachine()
        let t0: UInt64 = 1_000_000_000, hardDeadline = t0 + 10_000_000_000
        sm.activate(token: 7, hardDeadlineTicks: hardDeadline)

        let synthUserData = Int64(bitPattern: ConfirmKeyTapStateMachine.syntheticUserDataTag | UInt64(4242))
        try check(sm.process(eventType: .keyDown, keyCode: Int64(kVK_Tab), flags: [], isAutorepeat: false, userData: synthUserData, nowTicks: t0 + 10) == .passThrough
                  && sm.isActive, "G1 synthetic Tab must passThrough while preserving active state")

        for mod in [CGEventFlags.maskCommand, .maskControl, .maskShift, .maskAlternate] {
            try check(sm.process(eventType: .keyDown, keyCode: Int64(kVK_Tab), flags: mod, isAutorepeat: false, userData: 0, nowTicks: t0 + 20) == .passThrough,
                      "G2 modified Tab must passThrough")
        }
        let dTab = sm.process(eventType: .keyDown, keyCode: Int64(kVK_Tab), flags: [.maskAlphaShift, .maskSecondaryFn], isAutorepeat: false, userData: 0, nowTicks: t0 + 100)
        guard case .swallowAndTriggerTab(let tok, let drainDeadline) = dTab, tok == 7, drainDeadline == t0 + 100 + 450_000_000 else {
            throw DiveError("LiveWave22CP542Tests failed: G2/G3 bare Tab with CapsLock+Fn must enter 450ms drain")
        }
        try check(sm.isDrainingUp && sm.deactivate(allowDrainToFinish: true) && sm.isDrainingUp, "G3 deactivate(allowDrainToFinish: true) must keep draining")
        try check(sm.process(eventType: .keyDown, keyCode: Int64(kVK_Tab), flags: [], isAutorepeat: true, userData: 0, nowTicks: t0 + 200_000_000) == .swallow,
                  "G3 auto-repeat Tab keyDown must be swallowed during drain")
        try check(sm.process(eventType: .keyDown, keyCode: Int64(kVK_ANSI_A), flags: [], isAutorepeat: false, userData: 0, nowTicks: t0 + 210_000_000) == .passThrough,
                  "G3 unrelated key must passThrough during drain")
        try check(sm.process(eventType: .tapDisabledByTimeout, keyCode: 0, flags: [], isAutorepeat: false, userData: 0, nowTicks: t0 + 220_000_000) == .reenableTap,
                  "G4 timeout before drain deadline must reenableTap")
        try check(sm.process(eventType: .keyUp, keyCode: Int64(kVK_Tab), flags: [.maskShift], isAutorepeat: false, userData: 0, nowTicks: t0 + 250_000_000) == .swallowAndFinishDrain(token: 7)
                  && sm.state == .inactive, "G3 latched keyUp (even with modifier changes) must finish drain and reset")

        sm.activate(token: 8, hardDeadlineTicks: hardDeadline)
        guard case .swallowAndTriggerEscape(let escTok1, let escDrain1) = sm.process(
            eventType: .keyDown, keyCode: Int64(kVK_Escape), flags: .maskAlphaShift, isAutorepeat: false, userData: 0, nowTicks: t0 + 500
        ), escTok1 == 8 else { throw DiveError("LiveWave22CP542Tests failed: Esc with CapsLock must trigger") }
        try check(sm.process(eventType: .keyUp, keyCode: Int64(kVK_Escape), flags: [], isAutorepeat: false, userData: 0, nowTicks: escDrain1) == .passThroughAndExpire(token: 8)
                  && sm.state == .inactive, "G3 drain deadline expiry must passThroughAndExpire")

        sm.activate(token: 9, hardDeadlineTicks: hardDeadline)
        guard case .swallowAndTriggerEscape(let escTok2, let escDrain2) = sm.process(
            eventType: .keyDown, keyCode: Int64(kVK_Escape), flags: [], isAutorepeat: false, userData: 0, nowTicks: t0 + 600
        ), escTok2 == 9 else { throw DiveError("LiveWave22CP542Tests failed: Esc must trigger") }
        try check(sm.process(eventType: .tapDisabledByTimeout, keyCode: 0, flags: [], isAutorepeat: false, userData: 0, nowTicks: escDrain2) == .disableTap(token: 9),
                  "G4 timeout at/after drain deadline must disableTap")
        sm.activate(token: 10, hardDeadlineTicks: hardDeadline)
        try check(sm.process(eventType: .tapDisabledByTimeout, keyCode: 0, flags: [], isAutorepeat: false, userData: 0, nowTicks: hardDeadline - 1) == .reenableTap,
                  "G4 timeout before hardDeadline must reenableTap")
        try check(sm.process(eventType: .tapDisabledByTimeout, keyCode: 0, flags: [], isAutorepeat: false, userData: 0, nowTicks: hardDeadline) == .disableTap(token: 10),
                  "G4 timeout at hardDeadline must disableTap")
        sm.activate(token: 11, hardDeadlineTicks: hardDeadline)
        try check(sm.process(eventType: .keyDown, keyCode: Int64(kVK_Tab), flags: [], isAutorepeat: false, userData: 0, nowTicks: hardDeadline) == .passThroughAndExpire(token: 11)
                  && sm.state == .inactive, "active keyDown at hardDeadline must passThroughAndExpire")

        // 2B. IrreversibleActionClassifier
        try check(IrreversibleActionClassifier.classify(
            actionKind: .key, keys: ["RETURN"], label: "", role: "AXTextField",
            isSending: true, isBrowserAddressNavigation: true, sensitiveContext: .credentialProvisioning, isModalOrFormCommit: true
        ) == .fastPass, "plain RETURN in browser address bar must fastPass even in sensitive/sending context")
        for gatedReturn in [
            IrreversibleActionClassifier.classify(actionKind: .key, keys: ["CMD", "RETURN"], label: "", role: "AXTextField", isSending: true, isBrowserAddressNavigation: true),
            IrreversibleActionClassifier.classify(actionKind: .key, keys: ["RETURN"], label: "", role: "AXTextArea", isSending: true, isBrowserAddressNavigation: false)
        ] {
            if case .fastPass = gatedReturn { throw DiveError("LiveWave22CP542Tests failed: CMD+RETURN and web chat RETURN must stay gated") }
        }

        try check(IrreversibleActionClassifier.classify(
            actionKind: .click, label: "确认", role: "AXButton", authorizationSource: "帮我创建一个新的 API Key",
            sensitiveContext: .credentialProvisioning, isModalOrFormCommit: true
        ) == .softCountdownCapsule(verb: "创建", countdownSeconds: 4.5), "authorized credential modal commit must yield 创建 capsule")
        if case .hardFailClosed = IrreversibleActionClassifier.classify(
            actionKind: .click, label: "确认", role: "AXButton", authorizationSource: "打开设置看看列表",
            sensitiveContext: .credentialProvisioning, isModalOrFormCommit: true
        ) {} else { throw DiveError("LiveWave22CP542Tests failed: unauthorized credential commit must fail closed") }

        if case .hardFailClosed = IrreversibleActionClassifier.classify(actionKind: .click, label: "轮换密钥", role: "AXButton", authorizationSource: "查看详情") {} else {
            throw DiveError("LiveWave22CP542Tests failed: unauthorized rotate must fail closed")
        }
        if case .softCountdownCapsule = IrreversibleActionClassifier.classify(actionKind: .click, label: "吊销", role: "AXButton", authorizationSource: "请吊销这个 API Key") {} else {
            throw DiveError("LiveWave22CP542Tests failed: authorized revoke must use countdown capsule")
        }
        try check(IrreversibleActionClassifier.classify(
            actionKind: .click, label: "删除密钥", role: "AXButton", isItemDelete: true, authorizationSource: "删除旧的 API Key", isModalOrFormCommit: true
        ) == .softCountdownCapsule(verb: "删除", countdownSeconds: 4.5), "authorized delete must yield 删除 capsule")
        if case .hardFailClosed = IrreversibleActionClassifier.classify(
            actionKind: .click, label: "删除密钥", role: "AXButton", isItemDelete: true, authorizationSource: "新建一个标签页", isModalOrFormCommit: true
        ) {} else { throw DiveError("LiveWave22CP542Tests failed: unauthorized delete must fail closed") }
        try check(!IrreversibleActionClassifier.hasCredentialCreateIntent("创建一个新标签页，查看 API Key 列表"),
                  "benign tab creation must not authorize credential creation")
        for benign in ["新建标签页", "create a new tab", "创建一个新标签页", "取消创建 API key"] {
            try check(IrreversibleActionClassifier.classify(actionKind: .click, label: benign, role: "AXButton", authorizationSource: "") == .fastPass,
                      "'\(benign)' must stay fastPass")
        }
        try check(IrreversibleActionClassifier.maxTier(.softCountdownCapsule(verb: "确认", countdownSeconds: 3.0), .softCountdownCapsule(verb: "创建", countdownSeconds: 4.5))
                  == .softCountdownCapsule(verb: "创建", countdownSeconds: 4.5)
                  && IrreversibleActionClassifier.maxTier(.hardFailClosed(reason: "r"), .fastPass) == .hardFailClosed(reason: "r"),
                  "maxTier must merge monotonically")

        // 2C. ConfirmTargetFingerprint.verify + zero-PII detail
        let secretTitle = "SecretProject-Alpha-991", secretLabel = "Confirm-Vault-Token-77"
        let baseBounds = CGRect(x: 80, y: 60, width: 960, height: 680), baseHitFrame = CGRect(x: 500, y: 400, width: 120, height: 36)
        let fp = ConfirmTargetFingerprint(
            pid: 901, windowID: 42, windowTitle: secretTitle, modalSignature: "1:77", windowBounds: baseBounds,
            targetQuartz: CGPoint(x: 540, y: 418), hitRole: "AXButton", hitLabel: "确认", hitFrame: baseHitFrame, gateGeneration: 7
        )
        try check(verifyFP(fp, windowTitle: secretTitle).ok, "exact verify must succeed")
        try check(verifyFP(fp, windowTitle: secretTitle, hitRole: nil, hitLabel: "", hitFrame: nil, patchMatches: true).ok,
                  "AXButton -> nil with patchMatches == true must succeed")
        try check(verifyFP(fp, windowTitle: secretTitle, hitRole: "AXStaticText", hitFrame: CGRect(x: 522, y: 408, width: 40, height: 20), patchMatches: true).ok,
                  "AXButton -> AXStaticText nested frame with patchMatches == true must succeed")
        try check(verifyFP(fp, windowTitle: secretTitle, windowBounds: CGRect(x: 82, y: 58, width: 962, height: 678), hitFrame: CGRect(x: 508, y: 392, width: 128, height: 28)).ok,
                  "2pt window and 8pt frame jitter must succeed")

        let failures: [(ConfirmTargetFingerprint.MatchResult, String)] = [
            (verifyFP(fp, pid: 902, windowTitle: secretTitle), "pid_mismatch"),
            (verifyFP(fp, windowID: 43, windowTitle: secretTitle), "window_id_mismatch"),
            (verifyFP(fp, windowTitle: "Other Window"), "window_title_changed"),
            (verifyFP(fp, windowTitle: secretTitle, modalSignature: "1:88"), "modal_signature_changed"),
            (verifyFP(fp, windowTitle: secretTitle, gateGeneration: 8), "gate_generation_changed"),
            (verifyFP(fp, windowTitle: secretTitle, windowBounds: CGRect(x: 83, y: 60, width: 960, height: 680)), "window_bounds_drifted"),
            (verifyFP(fp, windowTitle: secretTitle, isProtectedTarget: true), "target_protected"),
            (verifyFP(fp, windowTitle: secretTitle, hitLabel: "确认删除", patchMatches: true), "hit_label_changed"),
            (verifyFP(fp, windowTitle: secretTitle, hitRole: nil, hitLabel: "", hitFrame: nil, patchMatches: false), "hit_disappeared_patch_changed"),
            (verifyFP(fp, windowTitle: secretTitle, hitRole: "AXTextField", patchMatches: true), "hit_role_changed"),
            (verifyFP(fp, windowTitle: secretTitle, hitFrame: CGRect(x: 520, y: 400, width: 120, height: 36)), "hit_frame_drifted"),
            (verifyFP(fp, windowTitle: secretTitle, patchMatches: false), "patch_changed")
        ]
        for (res, expectedReason) in failures {
            try check(!res.ok && res.reason == expectedReason && !res.detail.contains(secretTitle),
                      "expected \(expectedReason) without windowTitle PII (got ok=\(res.ok) reason=\(res.reason))")
        }
        let saveFP = ConfirmTargetFingerprint(pid: 901, windowID: 42, windowTitle: secretTitle, modalSignature: "1:77",
                                            windowBounds: baseBounds, hitRole: "AXButton", hitLabel: "保存", hitFrame: baseHitFrame, gateGeneration: 7)
        let negFlip = verifyFP(saveFP, windowTitle: secretTitle, hitLabel: "不保存", patchMatches: true)
        let secretLabelRes = verifyFP(fp, windowTitle: secretTitle, hitLabel: secretLabel, patchMatches: true)
        try check(!negFlip.ok && negFlip.reason == "hit_label_changed", "保存 -> 不保存 negation flip must fail")
        try check(!secretLabelRes.ok && secretLabelRes.reason == "hit_label_changed" && !secretLabelRes.detail.contains(secretLabel),
                  "hit_label_changed detail must not leak raw hitLabel")

        // 2D. Session.isBrowserAddressBarNavigation & SurfaceCommitContext
        let webArea = CGRect(x: 0, y: 88, width: 1200, height: 712)
        let barFrame = try makeObservation(pid: 600, bundle: "com.example.BrowserApp", windowID: 10,
                                           focusedRole: "AXTextField", focusedFrame: CGRect(x: 240, y: 42, width: 600, height: 32),
                                           focusedLabel: "Address", focusedInsideWebArea: false, focusedInToolbar: true, webAreaFrame: webArea)
        let flickerFrame = try makeObservation(pid: 600, bundle: "com.example.BrowserApp", windowID: 11,
                                               focusedRole: "AXTextField", focusedFrame: CGRect(x: 240, y: 42, width: 600, height: 32),
                                               focusedLabel: "Address", focusedInsideWebArea: false, focusedInToolbar: true, webAreaFrame: webArea)
        let webChatFrame = try makeObservation(pid: 600, bundle: "com.example.BrowserApp", windowID: 11,
                                               focusedRole: "AXTextArea", focusedFrame: CGRect(x: 300, y: 660, width: 520, height: 60),
                                               focusedEditableAncestor: true, focusedInsideWebArea: true, focusedInToolbar: false, webAreaFrame: webArea)
        try check(Session.isBrowserAddressBarNavigation(action: Action(kind: .key, keys: ["RETURN"]), frame: barFrame, isBrowserBundle: true)
                  && !Session.isBrowserAddressBarNavigation(action: Action(kind: .key, keys: ["CMD", "RETURN"]), frame: barFrame, isBrowserBundle: true)
                  && !Session.isBrowserAddressBarNavigation(action: Action(kind: .key, keys: ["RETURN"]), frame: webChatFrame, isBrowserBundle: true),
                  "isBrowserAddressBarNavigation must allow plain top-chrome RETURN and reject CMD+RETURN / web chat")

        var ctx = Session.SurfaceCommitContext()
        ctx.recordDispatchedAction(Action(kind: .key, keys: ["CMD", "L"]), in: barFrame, atStep: 1, point: nil, hit: nil, item: nil, isBrowserBundle: true)
        ctx.reconcileSurface(with: flickerFrame)
        try check(ctx.cmdLPid == 600 && ctx.isCmdLLatchActive(for: flickerFrame, atStep: 2), "cmdLPid must survive windowID flicker")
        ctx.recordDispatchedAction(Action(kind: .key, keys: ["ESC"]), in: flickerFrame, atStep: 2, point: nil, hit: nil, item: nil, isBrowserBundle: true)
        try check(ctx.cmdLPid == 0 && !ctx.isCmdLLatchActive(for: flickerFrame, atStep: 2), "ESC must clear cmdLPid")
        ctx.recordDispatchedAction(Action(kind: .key, keys: ["CMD", "L"]), in: barFrame, atStep: 3, point: nil, hit: nil, item: nil, isBrowserBundle: true)
        ctx.recordDispatchedAction(Action(kind: .key, keys: ["TAB"]), in: flickerFrame, atStep: 3, point: nil, hit: nil, item: nil, isBrowserBundle: true)
        try check(ctx.cmdLPid == 0, "TAB must clear cmdLPid")
        ctx.recordDispatchedAction(Action(kind: .key, keys: ["CMD", "L"]), in: barFrame, atStep: 4, point: nil, hit: nil, item: nil, isBrowserBundle: true)
        ctx.recordDispatchedAction(Action(kind: .click, x: 500, y: 500), in: flickerFrame, atStep: 4, point: CGPoint(x: 600, y: 400), hit: nil, item: nil, isBrowserBundle: true)
        try check(ctx.cmdLPid == 0, "webArea click must clear cmdLPid")
    }

    // MARK: - Pillar 3: Real Dropdown Fixes

    private static func test3Pillar3DropdownAndProgressGuardFixes() async throws {
        // 3A. ActionFeedback.isEditableTextTarget & compare (.focusReady exclusion for dropdowns)
        let comboRect = CGRect(x: 100, y: 200, width: 650, height: 36)
        let comboFrame = try makeObservation(focusedRole: "AXComboBox", focusedFrame: comboRect, focusedIsEditable: true, focusedEditableAncestor: true)
        let popupFrame = try makeObservation(focusedRole: "AXPopUpButton", focusedFrame: comboRect, focusedIsEditable: true)
        let tapCombo = Action(kind: .click, x: UnitPoint(CGPoint(x: 200, y: 218), in: comboFrame.bounds).x,
                              y: UnitPoint(CGPoint(x: 200, y: 218), in: comboFrame.bounds).y)
        try check(!ActionFeedback.isEditableTextTarget(in: comboFrame.ax) && !ActionFeedback.isEditableTextTarget(in: popupFrame.ax),
                  "AXComboBox (even editable) and AXPopUpButton must NOT be editable text targets")
        try check(ActionFeedback.compare(before: comboFrame, after: comboFrame, action: tapCombo).evidence != .focusReady
                  && ActionFeedback.compare(before: popupFrame, after: popupFrame, action: tapCombo).evidence != .focusReady,
                  "dropdown click must NEVER emit .focusReady")
        for textRole in ["AXTextField", "AXTextArea", "AXSearchField"] {
            let tfRect = CGRect(x: 200, y: 260, width: 260, height: 34)
            let tfFrame = try makeObservation(focusedRole: textRole, focusedFrame: tfRect, focusedIsEditable: true)
            let tapTF = Action(kind: .click, x: UnitPoint(tfRect.center, in: tfFrame.bounds).x, y: UnitPoint(tfRect.center, in: tfFrame.bounds).y)
            try check(ActionFeedback.isEditableTextTarget(in: tfFrame.ax)
                      && ActionFeedback.compare(before: tfFrame, after: tfFrame, action: tapTF).evidence == .focusReady,
                      "\(textRole) must still emit .focusReady")
        }

        // 3B. Evidence.canAdvanceImmediately & ActionFeedback.collect sample-1 guard
        try check(!ActionFeedback.Evidence.target.canAdvanceImmediately(after: .click, samples: 1, change: 0.012, isDesktop: true, involvesDropdown: true)
                  && ActionFeedback.Evidence.target.canAdvanceImmediately(after: .click, samples: 1, change: 0.012, isDesktop: true, involvesDropdown: false)
                  && ActionFeedback.Evidence.target.canAdvanceImmediately(after: .click, samples: 2, change: 0.012, isDesktop: true, involvesDropdown: true),
                  "dropdown sample 1 with change < 0.015 must block immediate advance")

        let ddAfter1 = try makeObservation(focusedRole: "AXComboBox", focusedFrame: comboRect,
                                           patches: [(rect: CGRect(x: 184, y: 204, width: 32, height: 28), luma: UInt8(40))])
        let ddAfter2 = try makeObservation(focusedRole: "AXComboBox", focusedFrame: comboRect,
                                           patches: [(rect: CGRect(x: 184, y: 204, width: 180, height: 180), luma: UInt8(40))])
        var clockMS = 0, observeCount = 0
        let collected = try await ActionFeedback.collect(
            before: comboFrame, action: tapCombo, settleMS: 220, practice: false,
            nowMS: { clockMS }, sleep: { ms in clockMS += ms },
            observe: { observeCount += 1; return observeCount == 1 ? ddAfter1 : ddAfter2 }
        )
        try check(collected.samples == 2 && observeCount == 2, "ActionFeedback.collect must advance past sample 1 on dropdown small change")

        // 3C. ActionFeedback.detectComboboxBlurWithoutSelection
        let webBlurSame = try makeObservation(focusedRole: "AXWebArea", focusedFrame: CGRect(x: 0, y: 88, width: 1200, height: 712))
        let webBlurLeftChanged = try makeObservation(focusedRole: "AXWebArea", focusedFrame: CGRect(x: 0, y: 88, width: 1200, height: 712),
                                                     patches: [(rect: CGRect(x: 118, y: 208, width: 96, height: 20), luma: UInt8(36))])
        try check(ActionFeedback.detectComboboxBlurWithoutSelection(before: comboFrame, after: webBlurSame, evidence: .focus, progressTier: .controlOnly),
                  "AXComboBox -> AXWebArea with unchanged interior luma (and empty ax.items) must return true")
        try check(!ActionFeedback.detectComboboxBlurWithoutSelection(before: comboFrame, after: webBlurLeftChanged, evidence: .focus, progressTier: .controlOnly),
                  "left-aligned value change inside 650pt combobox must return false")

        // 3D. DropdownOptionSnap.snapLeftPaddingIfEligible
        let snapBounds = CGRect(x: 0, y: 0, width: 1400, height: 1200)
        let bgGroup = AXItem(id: 1, role: "AXGroup", label: "RowBG", frame: CGRect(x: 160, y: 245, width: 320, height: 48), canPress: false)
        let snapFrame = try makeObservation(bounds: snapBounds, items: [bgGroup], focusedRole: "AXComboBox", focusedFrame: CGRect(x: 240, y: 200, width: 220, height: 34))
        let leftPadClick = Action(kind: .click, x: 135, y: 220) // (189.0, 264.0) left of fRect.minX = 240
        let optLine = VisualSearch.Line(value: "Option Alpha", rect: CGRect(x: 200.4, y: 254.0, width: 90, height: 20), confidence: 0.95)
        var skipReason: String?
        let snapRes = DropdownOptionSnap.snapLeftPaddingIfEligible(leftPadClick, in: snapFrame, completedLines: [optLine], skipReason: &skipReason)
        try check(snapRes != nil && abs((snapRes?.dx ?? 0) - 29.4) < 0.05 && skipReason == nil,
                  "left-padding click must snap +29.4pt without fRect.minX cutoff or ax.items poisoning")

        let farClick = Action(kind: .click, x: 135, y: 950) // y=1140, > 900pt below fRect.maxY=234
        try check(DropdownOptionSnap.snapLeftPaddingIfEligible(farClick, in: snapFrame, completedLines: [optLine], skipReason: &skipReason) == nil
                  && skipReason == "out_of_drop_band", "900pt-away click must reject as out_of_drop_band")
        let tallFrame = try makeObservation(bounds: snapBounds, focusedRole: "AXComboBox", focusedFrame: CGRect(x: 240, y: 120, width: 220, height: 96))
        try check(DropdownOptionSnap.snapLeftPaddingIfEligible(leftPadClick, in: tallFrame, completedLines: [optLine], skipReason: &skipReason) == nil,
                  "tall fRect.height > 88 must be rejected")
        let opt2 = VisualSearch.Line(value: "Option Beta", rect: CGRect(x: 208.0, y: 254.0, width: 90, height: 20), confidence: 0.95)
        try check(DropdownOptionSnap.snapLeftPaddingIfEligible(leftPadClick, in: snapFrame, completedLines: [optLine, opt2], skipReason: &skipReason) == nil
                  && skipReason == "ambiguous_row", "close sibling option (< 16pt delta) must reject as ambiguous_row")
        for modalTok in ["取消", "确认提交", "Save & Close"] {
            let modalLine = VisualSearch.Line(value: modalTok, rect: CGRect(x: 200.4, y: 254.0, width: 100, height: 20), confidence: 0.95)
            try check(DropdownOptionSnap.snapLeftPaddingIfEligible(leftPadClick, in: snapFrame, completedLines: [modalLine], skipReason: &skipReason) == nil
                      && skipReason == "modal_action_token", "modal token '\(modalTok)' must reject as modal_action_token")
        }
        let oneCharLine = VisualSearch.Line(value: "是", rect: CGRect(x: 184, y: 254.0, width: 14, height: 20), confidence: 0.95)
        try check(DropdownOptionSnap.snapLeftPaddingIfEligible(leftPadClick, in: snapFrame, completedLines: [oneCharLine], skipReason: &skipReason) == nil
                  && skipReason == "already_on_text", "1-char hit on '是' must return already_on_text")

        // 3E. ProgressGuard wide combobox (42pt), AXWebArea (15pt), high-risk full-width button, clearTransientLocks
        let comboItem = AXItem(id: 1, role: "AXComboBox", label: "Selector", frame: comboRect, canPress: true)
        let webAreaRect = CGRect(x: 0, y: 360, width: 1200, height: 400)
        let webItem = AXItem(id: 2, role: "AXWebArea", label: "Page", frame: webAreaRect, canPress: false)
        let highBtnRect = CGRect(x: 100, y: 500, width: 520, height: 44)
        let highBtn = AXItem(id: 3, role: "AXButton", label: "提交", frame: highBtnRect, canPress: true)
        let lowBtn = AXItem(id: 4, role: "AXButton", label: "详情", frame: CGRect(x: 100, y: 580, width: 520, height: 44), canPress: true)
        let pgFrame = try makeObservation(items: [comboItem, webItem, highBtn, lowBtn], focusedRole: "AXComboBox", focusedFrame: comboRect)
        func clickAt(_ p: CGPoint) -> Action {
            let u = UnitPoint(p, in: pgFrame.bounds)
            return Action(kind: .click, x: u.x, y: u.y)
        }

        var pg = ProgressGuard()
        _ = try pg.observed(pgFrame, pgFrame, action: clickAt(CGPoint(x: 200, y: 218)), targetRole: "AXComboBox", hitFrame: comboRect)
        try check(pg.uselessRepeat(clickAt(CGPoint(x: 230, y: 218)), in: pgFrame)
                  && !pg.uselessRepeat(clickAt(CGPoint(x: 280, y: 218)), in: pgFrame),
                  "wide AXComboBox (650x36) must lock <= 42pt and unlock > 42pt")

        _ = try pg.observed(pgFrame, pgFrame, action: clickAt(CGPoint(x: 800, y: 420)), targetRole: "AXWebArea", hitFrame: webAreaRect)
        try check(pg.uselessRepeat(clickAt(CGPoint(x: 810, y: 420)), in: pgFrame)
                  && !pg.uselessRepeat(clickAt(CGPoint(x: 825, y: 420)), in: pgFrame),
                  "generic AXWebArea must stay at 15pt")

        pg.clearTransientLocks(overlapping: comboRect, in: pgFrame)
        try check(!pg.uselessRepeat(clickAt(CGPoint(x: 230, y: 218)), in: pgFrame)
                  && pg.uselessRepeat(clickAt(CGPoint(x: 810, y: 420)), in: pgFrame),
                  "clearTransientLocks must clear combobox locks without wiping unrelated page locks")

        var highPG = ProgressGuard()
        _ = try highPG.observed(pgFrame, pgFrame, action: clickAt(CGPoint(x: 150, y: 522)), riskLevel: .high, targetRole: "AXButton", targetLabel: "提交", hitFrame: highBtnRect)
        try check(highPG.uselessRepeat(clickAt(CGPoint(x: 580, y: 522)), in: pgFrame),
                  "high-risk full-width button (520x44) must retain full-frame lock")

        var lowPG = ProgressGuard()
        _ = try lowPG.observed(pgFrame, pgFrame, action: clickAt(CGPoint(x: 150, y: 602)), riskLevel: .low, targetRole: "AXButton", targetLabel: "详情", hitFrame: lowBtn.frame)
        try check(!lowPG.uselessRepeat(clickAt(CGPoint(x: 580, y: 602)), in: pgFrame),
                  "low-risk 520x44 button must not lock 430pt away")
    }

    // MARK: - Pillar 4: Non-Fabrication Prompt & DualBrain Gate

    private static func test4Pillar4NonFabricationPromptAndDualBrainGate() throws {
        let stdPrompt = ModelClient.directive(withElements: true, speakWhileExecuting: false, includeClickTarget: true, coordinateSpace: .imagePixels, dialect: .lenientGuided)
        let slimPrompt = ModelClient.berserkSlimDirective(coordinateSpace: .imagePixels, useToolCalls: true, dialect: .lenientGuided, withElements: true, speakWhileExecuting: false)
        try check(stdPrompt.contains("严禁编造未指定填写内容") && stdPrompt.contains(#""decision_required":true"#) && stdPrompt.contains(#""kind":"ask""#),
                  "ModelClient.directive must enforce non-fabrication ask(..., decision_required: true)")
        try check(slimPrompt.contains("禁编造未指定填写内容") && slimPrompt.contains("decision_required:true") && slimPrompt.contains("ask("),
                  "ModelClient.berserkSlimDirective must enforce non-fabrication ask(..., decision_required: true)")
        try check(ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines).count <= 140,
                  "message0StaticDelta must stay <= 140 chars")

        let stdTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .standard)
        let slimTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .berserkSlim)
        let stdBytes = try JSONSerialization.data(withJSONObject: stdTool, options: [.sortedKeys]).count
        let slimBytes = try JSONSerialization.data(withJSONObject: slimTool, options: [.sortedKeys]).count
        let reduction = 1.0 - Double(slimPrompt.count + slimBytes) / Double(max(1, stdPrompt.count + stdBytes))
        try check(reduction >= 0.45, ".berserkSlim must maintain >= 45% reduction (got \(String(format: "%.1f%%", reduction * 100)))")

        for protectedQ in ["请问 API Key 名称要填什么？", "请补充标题", "Please specify a name"] {
            try check(DirectorBrainClient.isProtectedUserGateQuestion(protectedQ), "missing-input question '\(protectedQ)' must be protected")
        }
        for rescueQ in ["找不到标题输入框", "点击后没反应，不确定是什么原因", "需要先点击区块标题展开吗？"] {
            try check(!DirectorBrainClient.isProtectedUserGateQuestion(rescueQ), "UI feasibility rescue '\(rescueQ)' must NOT be blocked")
        }
    }

    // MARK: - Pillar 5: CP5.4.3 Luma Parity, Confirmed-Commit Settle & Pre-Capsule Freshness

    private static func test5Pillar5LumaParityCommitSettleAndPreCapsuleFreshness() async throws {
        // 5A. Picture.luma vs DisplayFrameRing.extractLuma320x200 sRGB/420f BT.709 color-chart parity
        let chartW = 640, chartH = 400
        var rgba = [UInt8](repeating: 255, count: chartW * chartH * 4)
        @inline(__always) func fill(_ rect: CGRect, r: UInt8, g: UInt8, b: UInt8) {
            let x0 = max(0, Int(rect.minX)), x1 = min(chartW, Int(rect.maxX))
            let y0 = max(0, Int(rect.minY)), y1 = min(chartH, Int(rect.maxY))
            for y in y0..<y1 {
                let row = y * chartW * 4
                for x in x0..<x1 {
                    let off = row + x * 4
                    rgba[off] = r; rgba[off + 1] = g; rgba[off + 2] = b; rgba[off + 3] = 255
                }
            }
        }
        // Top row: pure R, G, B, midgray blocks aligned on even boundaries.
        fill(CGRect(x: 0, y: 0, width: 160, height: 200), r: 255, g: 0, b: 0)
        fill(CGRect(x: 160, y: 0, width: 160, height: 200), r: 0, g: 255, b: 0)
        fill(CGRect(x: 320, y: 0, width: 160, height: 200), r: 0, g: 0, b: 255)
        fill(CGRect(x: 480, y: 0, width: 160, height: 200), r: 128, g: 128, b: 128)
        // Bottom row: light canvas with dark text bars and a midgray block.
        fill(CGRect(x: 0, y: 200, width: 640, height: 200), r: 240, g: 240, b: 240)
        for barY in [232, 272, 312] {
            fill(CGRect(x: 32, y: barY, width: 256, height: 16), r: 28, g: 28, b: 32)
        }
        fill(CGRect(x: 360, y: 224, width: 240, height: 152), r: 128, g: 128, b: 128)

        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let chartProvider = CGDataProvider(data: Data(rgba) as CFData),
              let chartCG = CGImage(
                width: chartW, height: chartH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: chartW * 4,
                space: srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: chartProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw DiveError("LiveWave22CP542Tests failed: unable to build sRGB color chart CGImage") }

        let pbAttrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        var pbOpt: CVPixelBuffer?
        let pbStatus = CVPixelBufferCreate(
            kCFAllocatorDefault, chartW, chartH, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            pbAttrs as CFDictionary, &pbOpt
        )
        guard pbStatus == kCVReturnSuccess, let pixelBuffer = pbOpt else {
            throw DiveError("LiveWave22CP542Tests failed: CVPixelBufferCreate 420f failed (\(pbStatus))")
        }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess else {
            throw DiveError("LiveWave22CP542Tests failed: CVPixelBufferLockBaseAddress failed")
        }
        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
            let yPtr = yBase.assumingMemoryBound(to: UInt8.self)
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            for y in 0..<chartH {
                let srcRow = y * chartW * 4
                let dstRow = y * yStride
                for x in 0..<chartW {
                    let off = srcRow + x * 4
                    let r = Double(rgba[off]), g = Double(rgba[off + 1]), b = Double(rgba[off + 2])
                    let yVal = (0.2126 * r + 0.7152 * g + 0.0722 * b).rounded()
                    yPtr[dstRow + x] = UInt8(max(0, min(255, yVal)))
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
            let uvPtr = uvBase.assumingMemoryBound(to: UInt8.self)
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
            let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)
            for y in 0..<uvH {
                let srcRow = (y * 2) * chartW * 4
                let dstRow = y * uvStride
                for x in 0..<uvW {
                    let off = srcRow + (x * 2) * 4
                    let r = Double(rgba[off]), g = Double(rgba[off + 1]), b = Double(rgba[off + 2])
                    let cb = (128.0 - 0.1146 * r - 0.3854 * g + 0.5000 * b).rounded()
                    let cr = (128.0 + 0.5000 * r - 0.4542 * g - 0.0458 * b).rounded()
                    uvPtr[dstRow + x * 2] = UInt8(max(0, min(255, cb)))
                    uvPtr[dstRow + x * 2 + 1] = UInt8(max(0, min(255, cr)))
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let picLuma = try Picture.luma(chartCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
        guard let pbLuma = DisplayFrameRing.extractLuma320x200(from: pixelBuffer) else {
            throw DiveError("LiveWave22CP542Tests failed: extractLuma320x200 returned nil")
        }
        try check(picLuma.count == Picture.sampleWidth * Picture.sampleHeight && pbLuma.count == picLuma.count,
                  "luma sample dimensions must both equal 320x200")
        let parityDelta = Core.change(picLuma, pbLuma)
        try check(parityDelta < 0.005,
                  "Picture.luma vs extractLuma320x200 BT.709 parity delta must be < 0.005 (got \(String(format: "%.4f", parityDelta)))")

        let swatches: [(name: String, x: Int, y: Int, expectedY: Int)] = [
            ("red", 40, 50, 54), ("green", 120, 50, 182), ("blue", 200, 50, 18),
            ("midgray", 280, 50, 128), ("darkBar", 80, 120, 28), ("lightBg", 80, 180, 240)
        ]
        for s in swatches {
            let idx = s.y * Picture.sampleWidth + s.x
            try check(abs(Int(picLuma[idx]) - s.expectedY) <= 2 && abs(Int(pbLuma[idx]) - s.expectedY) <= 2,
                      "swatch '\(s.name)' must match BT.709 Y'=\(s.expectedY) (pic=\(picLuma[idx]) pb=\(pbLuma[idx]))")
        }

        // Cropped CGImage (strided bytesPerRow == parentWidth * 4 > 88 * 4) parity
        let cropRect = CGRect(x: 120, y: 80, width: 88, height: 48)
        guard let cropCG = chartCG.cropping(to: cropRect) else {
            throw DiveError("LiveWave22CP542Tests failed: cropping chartCG failed")
        }
        try check(cropCG.width == 88 && cropCG.height == 48 && cropCG.bytesPerRow > cropCG.width * 4,
                  "cropped CGImage must exercise strided bytesPerRow > 88 * 4 (got \(cropCG.bytesPerRow))")
        var tightRGBA = [UInt8](repeating: 255, count: 88 * 48 * 4)
        for y in 0..<48 {
            let srcStart = (80 + y) * chartW * 4 + 120 * 4
            let dstStart = y * 88 * 4
            tightRGBA.replaceSubrange(dstStart..<(dstStart + 88 * 4), with: rgba[srcStart..<(srcStart + 88 * 4)])
        }
        guard let tightProvider = CGDataProvider(data: Data(tightRGBA) as CFData),
              let tightCG = CGImage(
                width: 88, height: 48, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 88 * 4,
                space: srgb, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: tightProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw DiveError("LiveWave22CP542Tests failed: unable to build non-cropped 88x48 CGImage") }
        let cropLuma = try Picture.luma(cropCG, width: 88, height: 48)
        let tightLuma = try Picture.luma(tightCG, width: 88, height: 48)
        try check(cropLuma.count == 88 * 48 && tightLuma.count == 88 * 48, "88x48 luma counts must match")
        var maxCropDiff = 0
        for i in cropLuma.indices {
            maxCropDiff = max(maxCropDiff, abs(Int(cropLuma[i]) - Int(tightLuma[i])))
        }
        try check(maxCropDiff <= 1, "cropped CGImage luma must match non-cropped copy within maxDiff <= 1 (got \(maxCropDiff))")

        // DeviceGray 64x64 exact intensity preservation
        let graySize = 64
        var grayPixels = [UInt8](repeating: 0, count: graySize * graySize)
        for y in 0..<graySize {
            for x in 0..<graySize {
                grayPixels[y * graySize + x] = UInt8((x * 3 + y * 2) & 0xFF)
            }
        }
        guard let grayProvider = CGDataProvider(data: Data(grayPixels) as CFData),
              let grayCG = CGImage(
                width: graySize, height: graySize, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: graySize,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0),
                provider: grayProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else { throw DiveError("LiveWave22CP542Tests failed: unable to build DeviceGray 64x64 CGImage") }
        let grayLuma = try Picture.luma(grayCG, width: graySize, height: graySize)
        try check(grayLuma == grayPixels, "DeviceGray 64x64 Picture.luma must preserve exact intensity values")

        // 5B. ActionFeedback.collect(..., isConfirmedCommit:) settle gating
        let commitBtn = AXItem(id: 10, role: "AXButton", label: "确认", frame: CGRect(x: 540, y: 382, width: 120, height: 36), canPress: true)
        let commitBefore = try makeObservation(windowTitle: "Token Setup", items: [commitBtn])
        let commitClick = Action(
            kind: .click,
            x: UnitPoint(CGPoint(x: 600, y: 400), in: commitBefore.bounds).x,
            y: UnitPoint(CGPoint(x: 600, y: 400), in: commitBefore.bounds).y
        )
        // Hollow focus ring patch (~1.17% change) inside 88x48 target patch -> .target with 0.008 <= change < 0.025
        let smallCommitAfter = try makeObservation(
            windowTitle: "Token Setup", items: [commitBtn],
            patches: [
                (rect: CGRect(x: 540, y: 344, width: 144, height: 96), luma: 40),
                (rect: CGRect(x: 580, y: 372, width: 64, height: 40), luma: 232)
            ]
        )
        let modalCommitAfter = try makeObservation(
            windowTitle: "Token Created", items: [commitBtn],
            patches: [(rect: CGRect(x: 300, y: 200, width: 520, height: 340), luma: 48)]
        )
        let windowCommitAfter = try makeObservation(
            windowID: 2002, windowTitle: "Token Setup", items: [commitBtn],
            patches: [(rect: CGRect(x: 300, y: 200, width: 520, height: 340), luma: 48)]
        )
        let smallCmp = ActionFeedback.compare(before: commitBefore, after: smallCommitAfter, action: commitClick)
        let modalCmp = ActionFeedback.compare(before: commitBefore, after: modalCommitAfter, action: commitClick)
        try check(smallCmp.evidence == .target && smallCmp.change >= 0.008 && smallCmp.change < 0.025,
                  "synthetic focus-ring frame must yield .target with 0.008 <= change < 0.025 (got \(smallCmp.evidence), \(smallCmp.change))")
        try check(modalCmp.evidence == .title && modalCmp.change >= 0.04,
                  "synthetic modal frame must yield .title with change >= 0.04 (got \(modalCmp.evidence), \(modalCmp.change))")

        var clockMS = 0, observeCount = 0
        let unconfirmed = try await ActionFeedback.collect(
            before: commitBefore, action: commitClick, settleMS: 220, practice: false,
            isConfirmedCommit: false,
            nowMS: { clockMS }, sleep: { ms in clockMS += ms },
            observe: { observeCount += 1; return smallCommitAfter }
        )
        try check(unconfirmed.samples <= 2 && observeCount <= 2,
                  "isConfirmedCommit: false must exit fast on small .target change (samples=\(unconfirmed.samples))")

        clockMS = 0; observeCount = 0
        let confirmedDelayed = try await ActionFeedback.collect(
            before: commitBefore, action: commitClick, settleMS: 220, practice: false,
            isConfirmedCommit: true,
            nowMS: { clockMS }, sleep: { ms in clockMS += ms },
            observe: { observeCount += 1; return observeCount < 3 ? smallCommitAfter : modalCommitAfter }
        )
        try check(confirmedDelayed.samples == 3 && observeCount == 3
                  && confirmedDelayed.evidence == .title && confirmedDelayed.change >= 0.04,
                  "isConfirmedCommit: true must keep polling past samples 1-2 small .target until sample 3 modal transition (samples=\(confirmedDelayed.samples) ev=\(confirmedDelayed.evidence))")

        clockMS = 0; observeCount = 0
        let confirmedFastTitle = try await ActionFeedback.collect(
            before: commitBefore, action: commitClick, settleMS: 220, practice: false,
            isConfirmedCommit: true,
            nowMS: { clockMS }, sleep: { ms in clockMS += ms },
            observe: { observeCount += 1; return modalCommitAfter }
        )
        try check(confirmedFastTitle.samples == 1 && observeCount == 1 && confirmedFastTitle.evidence == .title,
                  "isConfirmedCommit: true must exit at sample 1 on fast .title transition")

        clockMS = 0; observeCount = 0
        let confirmedFastWindow = try await ActionFeedback.collect(
            before: commitBefore, action: commitClick, settleMS: 220, practice: false,
            isConfirmedCommit: true,
            nowMS: { clockMS }, sleep: { ms in clockMS += ms },
            observe: { observeCount += 1; return windowCommitAfter }
        )
        try check(confirmedFastWindow.samples == 1 && observeCount == 1 && confirmedFastWindow.evidence == .window,
                  "isConfirmedCommit: true must exit at sample 1 on fast .window transition")

        // 5C. ConfirmTargetFingerprint.isPreCapsuleControlCompatible & verify AXButton -> larger unlabeled AXGroup
        let plannedCreate = AXItem(id: 1, role: "AXButton", label: "创建", frame: CGRect(x: 500, y: 400, width: 120, height: 36), canPress: true)
        let liveGroup = AXItem(id: 2, role: "AXGroup", label: "", frame: CGRect(x: 200, y: 180, width: 480, height: 360), canPress: false)
        let liveCopy = AXItem(id: 3, role: "AXButton", label: "复制", frame: CGRect(x: 500, y: 400, width: 120, height: 36), canPress: true)
        let liveCreate = AXItem(id: 4, role: "AXButton", label: "创建", frame: CGRect(x: 500, y: 400, width: 120, height: 36), canPress: true)

        let vanishedRes = ConfirmTargetFingerprint.isPreCapsuleControlCompatible(planned: plannedCreate, live: liveGroup, verb: "创建")
        try check(!vanishedRes.ok && vanishedRes.reason == "planned_button_vanished_to_container",
                  "AXButton('创建') -> larger unlabeled AXGroup must fail as planned_button_vanished_to_container (got ok=\(vanishedRes.ok) reason=\(vanishedRes.reason))")
        let relabeledRes = ConfirmTargetFingerprint.isPreCapsuleControlCompatible(planned: plannedCreate, live: liveCopy, verb: "创建")
        try check(!relabeledRes.ok,
                  "AXButton('创建') -> AXButton('复制') must fail pre-capsule check")
        try check(ConfirmTargetFingerprint.isPreCapsuleControlCompatible(planned: plannedCreate, live: liveCreate, verb: "创建").ok,
                  "identical AXButton('创建') must pass pre-capsule check")
        try check(ConfirmTargetFingerprint.isPreCapsuleControlCompatible(planned: nil, live: liveCreate, verb: "创建").ok,
                  "nil planned AX must pass pre-capsule check (zero false-refresh on Capsule #1)")

        let baseBounds = CGRect(x: 80, y: 60, width: 960, height: 680)
        let createFP = ConfirmTargetFingerprint(
            pid: 901, windowID: 42, windowTitle: "Credential Settings", modalSignature: "1:77",
            windowBounds: baseBounds, targetQuartz: CGPoint(x: 540, y: 418),
            hitRole: "AXButton", hitLabel: "创建", hitFrame: CGRect(x: 500, y: 400, width: 120, height: 36),
            gateGeneration: 7
        )
        let vanishedVerify = verifyFP(
            createFP, hitRole: "AXGroup", hitLabel: "",
            hitFrame: CGRect(x: 200, y: 180, width: 520, height: 380), patchMatches: true
        )
        try check(!vanishedVerify.ok && vanishedVerify.reason == "hit_role_changed",
                  "verify AXButton('创建') -> larger unlabeled AXGroup with patchMatches=true must fail as hit_role_changed (got ok=\(vanishedVerify.ok) reason=\(vanishedVerify.reason))")

        let confirmFP = ConfirmTargetFingerprint(
            pid: 901, windowID: 42, windowTitle: "Credential Settings", modalSignature: "1:77",
            windowBounds: baseBounds, targetQuartz: CGPoint(x: 540, y: 418),
            hitRole: "AXButton", hitLabel: "确认", hitFrame: CGRect(x: 500, y: 400, width: 120, height: 36),
            gateGeneration: 7
        )
        let nestedTextVerify = verifyFP(
            confirmFP, hitRole: "AXStaticText", hitLabel: "确认",
            hitFrame: CGRect(x: 520, y: 408, width: 40, height: 20), patchMatches: true
        )
        try check(nestedTextVerify.ok,
                  "same-size/nested AXButton('确认') -> AXStaticText('确认', 40x20) with patchMatches=true must still succeed")
    }

    // MARK: - Pillar 6: CP5.4.4 Letterbox Crop, Cross-Route Guard, Calculator Keyboard-First, Berserk App-List, Memory Carryover & Semantic RETURN Gate

    private static func test6Pillar6CP544CalculatorKeyboardSemanticGateAndMemory() throws {
        // 6A. Letterbox Crop & 30Hz Ring (WindowFrames & DisplayFrameRing)
        let lbW = 1554, lbH = 1008
        let displaySize = CGSize(width: 1470, height: 956)
        let targetSize = CGSize(width: lbW, height: lbH)
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let rgbaBitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        )

        func makeLetterboxCGImage(fillRightEdgeBlack: Bool) throws -> CGImage {
            var buf = [UInt8](repeating: 255, count: lbW * lbH * 4)
            for y in 0..<lbH {
                let row = y * lbW * 4
                for x in 0..<lbW {
                    let off = row + x * 4
                    if fillRightEdgeBlack && x >= 1550 {
                        buf[off] = 0; buf[off + 1] = 0; buf[off + 2] = 0; buf[off + 3] = 255
                    } else {
                        buf[off] = 64; buf[off + 1] = 148; buf[off + 2] = 224; buf[off + 3] = 255
                    }
                }
            }
            guard let provider = CGDataProvider(data: Data(buf) as CFData),
                  let cg = CGImage(
                    width: lbW, height: lbH, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: lbW * 4,
                    space: srgb, bitmapInfo: rgbaBitmapInfo, provider: provider,
                    decode: nil, shouldInterpolate: false, intent: .defaultIntent
                  ) else {
                throw DiveError("LiveWave22CP542Tests failed: unable to build \(lbW)x\(lbH) CGImage")
            }
            return cg
        }

        func samplePixel(_ image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            guard let dot = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
                throw DiveError("LiveWave22CP542Tests failed: cropping sample pixel (\(x),\(y)) failed")
            }
            var px = [UInt8](repeating: 0, count: 4)
            let ok = px.withUnsafeMutableBytes { raw -> Bool in
                guard let base = raw.baseAddress,
                      let ctx = CGContext(
                        data: base, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                        space: srgb, bitmapInfo: rgbaBitmapInfo.rawValue
                      ) else { return false }
                ctx.interpolationQuality = .none
                ctx.setBlendMode(.copy)
                ctx.draw(dot, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                return true
            }
            guard ok else { throw DiveError("LiveWave22CP542Tests failed: unable to read sample pixel (\(x),\(y))") }
            return (px[0], px[1], px[2])
        }

        let barImage = try makeLetterboxCGImage(fillRightEdgeBlack: true)
        let croppedImage = WindowFrames.stripBlackLetterboxIfNeeded(barImage, displaySize: displaySize, targetSize: targetSize)
        try check(croppedImage.width == lbW && croppedImage.height == lbH,
                  "stripBlackLetterboxIfNeeded must return \(lbW)x\(lbH) image after 4px pillarbar crop")
        for sampleY in [100, 504, 900] {
            let rightPx = try samplePixel(croppedImage, x: lbW - 1, y: sampleY)
            try check(abs(Int(rightPx.r) - 64) <= 4 && abs(Int(rightPx.g) - 148) <= 4 && abs(Int(rightPx.b) - 224) <= 4,
                      "rightmost column x=1553 y=\(sampleY) must match stretched content color (got \(rightPx))")
        }

        let cleanImage = try makeLetterboxCGImage(fillRightEdgeBlack: false)
        let cleanResult = WindowFrames.stripBlackLetterboxIfNeeded(cleanImage, displaySize: displaySize, targetSize: targetSize)
        try check(cleanResult === cleanImage,
                  "clean 1554x1008 image with non-black right edge must take zero-copy fast path untouched")

        try check(DisplayFrameRing.activeTaskRateHz == 30, "DisplayFrameRing.activeTaskRateHz must equal 30")
        let ring = DisplayFrameRing(privacyFloor: { true }, nowNsProvider: { 10_000_000_000 })
        let mainDisplay = CGMainDisplayID()
        let ringBounds = CGRect(x: 0, y: 0, width: 1470, height: 956)
        try check(!ring.canServe(displayID: mainDisplay, bounds: ringBounds, minWidth: 1280, minHeight: 720),
                  "idle DisplayFrameRing without active stream must report canServe == false")

        var ringPBOpt: CVPixelBuffer?
        let ringPBStatus = CVPixelBufferCreate(
            kCFAllocatorDefault, 320, 200, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &ringPBOpt
        )
        guard ringPBStatus == kCVReturnSuccess, let ringPB = ringPBOpt else {
            throw DiveError("LiveWave22CP542Tests failed: CVPixelBufferCreate for ring check failed")
        }
        ring.enqueuePixelBufferForTesting(ringPB, displayID: mainDisplay, bounds: ringBounds, capturedNs: 9_000_000_000)
        ring.enqueuePixelBufferForTesting(ringPB, displayID: mainDisplay, bounds: ringBounds, capturedNs: 9_500_000_000)
        try check(ring.bufferedSlotCount == 2, "ring must retain 2 valid slots before advanceMinTimestamp")
        ring.advanceMinTimestamp(to: 9_200_000_000)
        try check(ring.bufferedSlotCount == 1
                  && ring.pullLatest(displayID: mainDisplay, notBeforeNs: 0, maxAgeNs: 2_000_000_000)?.capturedNs == 9_500_000_000,
                  "advanceMinTimestamp(to:) must evict older slots while preserving >= timestamp slots")
        ring.advanceMinTimestamp(to: 8_000_000_000)
        ring.enqueuePixelBufferForTesting(ringPB, displayID: mainDisplay, bounds: ringBounds, capturedNs: 9_000_000_000)
        try check(ring.bufferedSlotCount == 1,
                  "advanceMinTimestamp(to:) must be monotonic and reject older frames after downgrade attempt")

        // 6B. Cross-Route Guard (ActionFeedback.isCrossStreamDesktopRoute)
        let baseRouteObs = try makeObservation()
        func obsWithRoute(_ route: String) -> Observation {
            var copy = baseRouteObs
            copy.captureRoute = route
            return copy
        }
        let ringObs = obsWithRoute("SC.ring")
        let ringEarlyObs = obsWithRoute("SC.ring.early")
        let desktopObs = obsWithRoute("SC.desktop")
        let cp4Obs = obsWithRoute("test.cp4")
        try check(ActionFeedback.isCrossStreamDesktopRoute(ringObs, desktopObs)
                  && ActionFeedback.isCrossStreamDesktopRoute(desktopObs, ringObs),
                  "SC.ring vs SC.desktop must report cross-stream desktop route")
        try check(ActionFeedback.isCrossStreamDesktopRoute(ringEarlyObs, desktopObs)
                  && ActionFeedback.isCrossStreamDesktopRoute(desktopObs, ringEarlyObs),
                  "SC.ring.early vs SC.desktop must report cross-stream desktop route")
        try check(!ActionFeedback.isCrossStreamDesktopRoute(ringObs, ringObs),
                  "SC.ring vs SC.ring must return false")
        try check(!ActionFeedback.isCrossStreamDesktopRoute(ringObs, ringEarlyObs)
                  && !ActionFeedback.isCrossStreamDesktopRoute(ringEarlyObs, ringObs),
                  "SC.ring vs SC.ring.early must return false")
        try check(!ActionFeedback.isCrossStreamDesktopRoute(desktopObs, desktopObs),
                  "SC.desktop vs SC.desktop must return false")
        try check(!ActionFeedback.isCrossStreamDesktopRoute(cp4Obs, ringObs)
                  && !ActionFeedback.isCrossStreamDesktopRoute(ringObs, cp4Obs),
                  "test.cp4 vs SC.ring must return false")

        // 6C. Calculator Keyboard-First & Native Control Dwell (InputExecutor & StealthClickTimingBudget)
        try check(InputExecutor.normalizeCalculatorMathText("３３１×１４７－５÷２＝", bundle: "com.apple.calculator") == "331*147-5/2=",
                  "normalizeCalculatorMathText must normalize fullwidth/Unicode math for com.apple.calculator")
        try check(InputExecutor.normalizeCalculatorMathText("331×147", bundle: "com.apple.Notes") == "331×147",
                  "normalizeCalculatorMathText must leave com.apple.Notes untouched")

        let expectedKeypadMap: [(Unicode.Scalar, Int)] = [
            ("0", kVK_ANSI_Keypad0), ("1", kVK_ANSI_Keypad1), ("2", kVK_ANSI_Keypad2),
            ("3", kVK_ANSI_Keypad3), ("4", kVK_ANSI_Keypad4), ("5", kVK_ANSI_Keypad5),
            ("6", kVK_ANSI_Keypad6), ("7", kVK_ANSI_Keypad7), ("8", kVK_ANSI_Keypad8),
            ("9", kVK_ANSI_Keypad9), (".", kVK_ANSI_KeypadDecimal), ("*", kVK_ANSI_KeypadMultiply),
            ("+", kVK_ANSI_KeypadPlus), ("-", kVK_ANSI_KeypadMinus), ("/", kVK_ANSI_KeypadDivide),
            ("=", kVK_ANSI_KeypadEquals)
        ]
        for (scalar, expectedCode) in expectedKeypadMap {
            let spec = InputExecutor.nonEditableASCIIKeySpec(for: scalar, preferNumericKeypad: true)
            try check(spec?.code == CGKeyCode(expectedCode) && spec?.flags == [],
                      "nonEditableASCIIKeySpec('\(scalar)') must map to keypad code \(expectedCode) with flags == []")
        }

        let exec = InputExecutor(isolated: true, virtualInput: VirtualInput(cgPoster: { _ in true }, transport: { _ in noErr }))
        let keypadPairs = try exec.nonEditablePerKeyEvents(for: "331 * 147 =", preferNumericKeypad: true)
        let expectedCodes = [
            kVK_ANSI_Keypad3, kVK_ANSI_Keypad3, kVK_ANSI_Keypad1, kVK_ANSI_KeypadMultiply,
            kVK_ANSI_Keypad1, kVK_ANSI_Keypad4, kVK_ANSI_Keypad7, kVK_ANSI_KeypadEquals
        ]
        try check(keypadPairs.count == expectedCodes.count
                  && keypadPairs.allSatisfy { $0.down.type == .keyDown && $0.up.type == .keyUp }
                  && keypadPairs.map { Int($0.down.getIntegerValueField(.keyboardEventKeycode)) } == expectedCodes,
                  "nonEditablePerKeyEvents('331 * 147 =') must skip formatting spaces and emit only keyDown/keyUp keypad events")

        let shiftedPairs = try exec.nonEditablePerKeyEvents(for: "(1+2)%", preferNumericKeypad: true)
        try check(shiftedPairs.count == 6
                  && shiftedPairs.allSatisfy { $0.down.type == .keyDown && $0.up.type == .keyUp && $0.up.flags.isEmpty }
                  && shiftedPairs[0].down.flags.contains(.maskShift)
                  && shiftedPairs[4].down.flags.contains(.maskShift)
                  && shiftedPairs[5].down.flags.contains(.maskShift),
                  "nonEditablePerKeyEvents('(1+2)%') must emit zero flagsChanged and clear every keyUp flags to []")

        let calcNonEditObs = try makeObservation(
            bundle: "com.apple.calculator", focusedRole: "AXGroup", focusedIsEditable: false
        )
        try check(InputExecutor.shouldUseNonEditablePerKeyDispatch(normalizedText: "331*147", in: calcNonEditObs),
                  "non-editable com.apple.calculator with '331*147' must use per-key dispatch")

        let editableTF = try makeObservation(
            bundle: "com.apple.calculator", focusedRole: "AXTextField", focusedIsEditable: true
        )
        let editableCell = try makeObservation(
            bundle: "com.microsoft.Excel", focusedRole: "AXCell", focusedIsEditable: true
        )
        let editableWeb = try makeObservation(
            bundle: "com.google.Chrome", focusedRole: "AXWebArea", focusedIsEditable: true,
            focusedEditableAncestor: true, focusedInsideWebArea: true,
            webAreaFrame: CGRect(x: 0, y: 88, width: 1200, height: 712)
        )
        for (desc, obs) in [("AXTextField", editableTF), ("AXCell", editableCell), ("AXWebArea", editableWeb)] {
            try check(!InputExecutor.shouldUseNonEditablePerKeyDispatch(normalizedText: "331*147", in: obs),
                      "editable \(desc) must NEVER use non-editable per-key dispatch")
        }

        for nonCalcBundle in ["com.tencent.xinWeChat", "com.apple.Notes", "com.google.Chrome"] {
            let nonCalcObs = try makeObservation(bundle: nonCalcBundle, focusedRole: "AXGroup", focusedIsEditable: false)
            for payload in ["2026-01-02", "100"] {
                try check(!InputExecutor.shouldUseNonEditablePerKeyDispatch(normalizedText: payload, in: nonCalcObs),
                          "\(nonCalcBundle) with '\(payload)' must NEVER use non-editable per-key dispatch")
            }
        }

        try check(StealthClickTimingBudget.nativeSubFrame.hoverNs == 2_000_000
                  && StealthClickTimingBudget.nativeSubFrame.dwellNs == 2_000_000
                  && StealthClickTimingBudget.nativeSubFrame.postUpNs == 1_500_000
                  && StealthClickTimingBudget.nativeSubFrame.totalNs == 5_500_000,
                  "nativeSubFrame must preserve 2/2/1.5ms (5_500_000ns)")
        try check(StealthClickTimingBudget.nativeControlSubFrame.hoverNs == 3_000_000
                  && StealthClickTimingBudget.nativeControlSubFrame.dwellNs == 6_000_000
                  && StealthClickTimingBudget.nativeControlSubFrame.postUpNs == 4_000_000
                  && StealthClickTimingBudget.nativeControlSubFrame.totalNs == 13_000_000,
                  "nativeControlSubFrame must be 3/6/4ms (13_000_000ns)")
        try check(StealthClickTimingBudget.budget(isWebOrElectron: false, fallbackPromoted: false, preferExtendedNativeDwell: false)
                  == .nativeSubFrame
                  && StealthClickTimingBudget.budget(isWebOrElectron: false, fallbackPromoted: false, preferExtendedNativeDwell: true)
                  == .nativeControlSubFrame,
                  "budget(preferExtendedNativeDwell:) must toggle between .nativeSubFrame and .nativeControlSubFrame")

        let axBtn = AXItem(id: 1, role: "AXButton", label: "=", frame: CGRect(x: 100, y: 100, width: 44, height: 36), canPress: true)
        let axTF = AXItem(id: 2, role: "AXTextField", label: "Title", frame: CGRect(x: 100, y: 150, width: 200, height: 32), canPress: false)
        let axStatic = AXItem(id: 3, role: "AXStaticText", label: "Label", frame: CGRect(x: 100, y: 200, width: 100, height: 20), canPress: false)
        try check(InputExecutor.shouldPreferExtendedNativeDwell(bundle: "com.apple.calculator", resolvedHit: nil),
                  "Calculator bundle must prefer extended native dwell")
        try check(InputExecutor.shouldPreferExtendedNativeDwell(bundle: "com.apple.Notes", resolvedHit: axBtn),
                  "native AXButton must prefer extended native dwell")
        try check(!InputExecutor.shouldPreferExtendedNativeDwell(bundle: "com.apple.Notes", resolvedHit: axTF)
                  && !InputExecutor.shouldPreferExtendedNativeDwell(bundle: "com.apple.Notes", resolvedHit: axStatic),
                  "native AXTextField and AXStaticText must keep 5.5ms nativeSubFrame dwell")

        // 6D. Berserk Goal App-List & 64-Item Compact Native AX (ModelClient & AppTarget)
        var plannerApps: [String] = []
        for i in 1...85 {
            plannerApps.append("{\"names\":[\"UtilityApp\(i)\"],\"hints\":[]}")
        }
        plannerApps.append("{\"names\":[\"Safari\"],\"id\":\"com.apple.Safari\",\"hints\":[\"default-browser\",\"running\"]}")
        plannerApps.append("{\"names\":[\"Mail\"],\"id\":\"com.apple.mail\",\"hints\":[\"default-mail\",\"running\"]}")
        plannerApps.append("{\"names\":[\"Calculator\"],\"id\":\"com.apple.calculator\",\"hints\":[]}")

        for promoGoal in ["利用计算机帮我算三百三十一乘以一百四十七。", "用计算机帮我计算。"] {
            let promoted = ModelClient.compactAppsLinesForBerserk(plannerApps, goal: promoGoal, maxChars: 760)
            let joined = promoted.joined(separator: "\n")
            try check(joined.count <= 760 && promoted.first == "Calculator",
                      "compactAppsLinesForBerserk('\(promoGoal)') must promote Calculator to top within <=760 chars (got first=\(promoted.first ?? "nil"), len=\(joined.count))")
        }

        let nonCalcGoals = [
            "重启计算机", "关闭计算机", "计算机科学", "预算审批", "核算成本",
            "查看 5/12 会议邮件", "搜索 100-200 元耳机", "查看 v0.7.1-2 更新"
        ]
        for nonMathGoal in nonCalcGoals {
            let lines = ModelClient.compactAppsLinesForBerserk(plannerApps, goal: nonMathGoal, maxChars: 760)
            try check(lines.joined(separator: "\n").count <= 760 && lines.first != "Calculator",
                      "compactAppsLinesForBerserk('\(nonMathGoal)') must NOT promote Calculator")
        }

        let axBoundedNative = AXContext(
            windowTitle: "Calculator", windowFrame: CGRect(x: 0, y: 0, width: 320, height: 480),
            items: [], focusedRole: "AXGroup", secure: false, focusedFrame: nil,
            axReadable: true, axTraversalComplete: true, nonWindowControlCount: 40,
            focusedInsideWebArea: false, webAreaFrame: nil
        )
        let axBoundedEdge64 = AXContext(
            windowTitle: "Calculator", windowFrame: CGRect(x: 0, y: 0, width: 320, height: 480),
            items: [], focusedRole: "AXGroup", secure: false, focusedFrame: nil,
            axReadable: true, axTraversalComplete: true, nonWindowControlCount: 64,
            focusedInsideWebArea: false, webAreaFrame: nil
        )
        let axWeb = AXContext(
            windowTitle: "Browser", windowFrame: CGRect(x: 0, y: 0, width: 1200, height: 800),
            items: [], focusedRole: "AXWebArea", secure: false, focusedFrame: nil,
            axReadable: true, axTraversalComplete: true, nonWindowControlCount: 20,
            focusedInsideWebArea: true, webAreaFrame: CGRect(x: 0, y: 88, width: 1200, height: 712)
        )
        let axIncomplete = AXContext(
            windowTitle: "Panel", windowFrame: CGRect(x: 0, y: 0, width: 600, height: 500),
            items: [], focusedRole: "AXGroup", secure: false, focusedFrame: nil,
            axReadable: true, axTraversalComplete: false, nonWindowControlCount: 20,
            focusedInsideWebArea: false, webAreaFrame: nil
        )
        let axOversized = AXContext(
            windowTitle: "Table", windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600),
            items: [], focusedRole: "AXTable", secure: false, focusedFrame: nil,
            axReadable: true, axTraversalComplete: true, nonWindowControlCount: 65,
            focusedInsideWebArea: false, webAreaFrame: nil
        )
        try check(ModelClient.berserkMaxAXItems(for: axBoundedNative) == 64
                  && ModelClient.berserkMaxAXItems(for: axBoundedEdge64) == 64,
                  "berserkMaxAXItems must return 64 for bounded native non-web AXContext (<=64 controls)")
        try check(ModelClient.berserkMaxAXItems(for: axWeb) == 32
                  && ModelClient.berserkMaxAXItems(for: axIncomplete) == 32
                  && ModelClient.berserkMaxAXItems(for: axOversized) == 32,
                  "berserkMaxAXItems must return 32 for web, incomplete, and >64 oversized AXContext")

        let calcApp = AppTarget(
            id: "com.apple.calculator", name: "Calculator",
            path: URL(fileURLWithPath: "/System/Applications/Calculator.app"), localNames: ["计算器"]
        )
        let notesApp = AppTarget(
            id: "com.apple.Notes", name: "Notes",
            path: URL(fileURLWithPath: "/System/Applications/Notes.app"), localNames: ["备忘录"]
        )
        let finderApp = AppTarget(
            id: "com.apple.finder", name: "Finder",
            path: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"), localNames: ["访达"]
        )
        let wechatApp = AppTarget(
            id: "com.tencent.xinWeChat", name: "WeChat",
            path: URL(fileURLWithPath: "/Applications/WeChat.app"), localNames: ["微信"]
        )
        let appCatalog = [calcApp, notesApp, finderApp, wechatApp]

        for posGoal in ["利用计算机帮我算三百三十一乘以一百四十七。", "用计算机帮我计算。"] {
            try check(AppTarget.calculatorHomophoneMatch(in: posGoal, apps: appCatalog)?.id == calcApp.id
                      && AppTarget.explicitlyRequested(posGoal, apps: appCatalog)?.id == calcApp.id,
                      "calculatorHomophoneMatch & explicitlyRequested must match '\(posGoal)'")
        }
        let negHomophoneGoals = [
            "重启计算机",
            "在计算机里删除文件",
            "在计算机里添加账号",
            "用计算机看看微信有多少条消息",
            "借助计算机系教材学算法"
        ]
        for negGoal in negHomophoneGoals {
            try check(AppTarget.calculatorHomophoneMatch(in: negGoal, apps: appCatalog) == nil
                      && AppTarget.explicitlyRequested(negGoal, apps: appCatalog)?.id != calcApp.id,
                      "'\(negGoal)' must NOT resolve to Calculator")
        }

        // 6E. Cross-Turn Memory & Anti-Completed-Leak (ConversationWorkingMemory & TaskThreadRouter)
        try check(ConversationWorkingMemory.unfinishedCarryoverTTL == 180,
                  "unfinishedCarryoverTTL must equal 180s")
        let t0 = Date(timeIntervalSince1970: 1_760_100_000)
        let wm = ConversationWorkingMemory()
        wm.startNewSession(id: UUID())

        // Turn 1 -> .paused (inAppEffects == 0) -> Turn 2 -> Turn 3 preserves prior without double-nesting
        _ = wm.routeUtterance(
            "利用计算机帮我算三百三十一乘以一百四十七。",
            busy: false, apps: appCatalog, frontAppBundle: finderApp.id, frontAppName: finderApp.name, now: t0
        )
        wm.recordTurn(
            goal: "利用计算机帮我算三百三十一乘以一百四十七。",
            appName: calcApp.name, appBundle: calcApp.id,
            delivered: [], state: .failed, outcome: "未完成计算", inAppEffects: 0,
            rawUtterance: "利用计算机帮我算三百三十一乘以一百四十七。",
            now: t0.addingTimeInterval(2)
        )
        try check(wm.activeThread?.status == .paused && wm.activeThread?.inAppEffects == 0,
                  "Turn 1 failed with 0 effects must land in .paused with inAppEffects == 0")

        let mode2 = wm.routeUtterance(
            "用计算机帮我计算。",
            busy: false, apps: appCatalog, frontAppBundle: finderApp.id, frontAppName: finderApp.name,
            now: t0.addingTimeInterval(5)
        )
        let eff2 = wm.effectiveGoalText(for: "用计算机帮我计算。", now: t0.addingTimeInterval(5))
        try check(mode2 == .refineConstraint
                  && eff2.contains("三百三十一乘以一百四十七")
                  && eff2.components(separatedBy: "（用户补充：").count - 1 == 1,
                  "Turn 2 must carry over Turn 1 operands with single （用户补充： wrapper (got \(eff2))")

        wm.recordTurn(
            goal: eff2, appName: calcApp.name, appBundle: calcApp.id,
            delivered: [], state: .failed, outcome: "未完成计算", inAppEffects: 0,
            rawUtterance: "用计算机帮我计算。", isDisputed: true,
            now: t0.addingTimeInterval(8)
        )
        let mode3 = wm.routeUtterance(
            "用计算器。",
            busy: false, apps: appCatalog, frontAppBundle: finderApp.id, frontAppName: finderApp.name,
            now: t0.addingTimeInterval(12)
        )
        let eff3 = wm.effectiveGoalText(for: "用计算器。", now: t0.addingTimeInterval(12))
        try check(mode3 == .refineConstraint
                  && eff3.contains("三百三十一乘以一百四十七")
                  && eff3.contains("用计算器。")
                  && eff3.components(separatedBy: "（用户补充：").count - 1 == 1,
                  "Turn 3 must preserve Turn 1 operands with ZERO double-nesting of （用户补充： (got \(eff3))")

        // Replacement operands never carry old 331×147
        for repl in ["算 5+6", "用计算器算 5+6"] {
            let effRepl = wm.effectiveGoalText(for: repl, now: t0.addingTimeInterval(15))
            let compRepl = ConversationWorkingMemory.composeCarryoverObjective(
                priorObjective: "帮我算 331×147", followUp: repl, apps: appCatalog
            )
            try check(effRepl == repl && !effRepl.contains("三百三十一") && !effRepl.contains("一百四十七")
                      && compRepl == repl && compRepl?.contains("331") != true && compRepl?.contains("147") != true,
                      "replacement operand '\(repl)' must never carry old operands (eff=\(effRepl))")
        }

        // Completed Turn 1 (.completed) never resurrects 331×147
        let wmCompleted = ConversationWorkingMemory()
        wmCompleted.startNewSession(id: UUID())
        _ = wmCompleted.routeUtterance(
            "利用计算机帮我算三百三十一乘以一百四十七。",
            busy: false, apps: appCatalog, frontAppBundle: finderApp.id, frontAppName: finderApp.name, now: t0
        )
        wmCompleted.recordTurn(
            goal: "利用计算机帮我算三百三十一乘以一百四十七。",
            appName: calcApp.name, appBundle: calcApp.id,
            delivered: ["48657"], state: .completed, outcome: "48657", inAppEffects: 1,
            rawUtterance: "利用计算机帮我算三百三十一乘以一百四十七。",
            now: t0.addingTimeInterval(2)
        )
        try check(wmCompleted.activeThread?.status == .completed
                  && !wmCompleted.canCarryOverObjective(from: wmCompleted.activeThread!, now: t0.addingTimeInterval(5)),
                  "completed thread must never satisfy canCarryOverObjective")
        for follow in ["用计算器", "打开备忘录"] {
            let effDone = wmCompleted.effectiveGoalText(for: follow, now: t0.addingTimeInterval(5))
            try check(effDone == follow && !effDone.contains("三百三十一") && !effDone.contains("331") && !effDone.contains("147"),
                      "completed Turn 1 -> '\(follow)' must NEVER resurrect 331x147 (got \(effDone))")
        }
        let prepNotes = wmCompleted.routeUtterance(
            "打开备忘录", busy: false, apps: appCatalog, frontAppBundle: calcApp.id, frontAppName: calcApp.name,
            now: t0.addingTimeInterval(5)
        )
        try check(prepNotes == .workspacePrep(bundle: notesApp.id, name: notesApp.name)
                  && wmCompleted.effectiveGoalText(for: "打开备忘录", now: t0.addingTimeInterval(6)) == "打开备忘录",
                  "completed Turn 1 -> '打开备忘录' must route as .workspacePrep without resurrecting math prior")

        // Stale .paused (> 180s) never carries over
        let wmStale = ConversationWorkingMemory()
        wmStale.startNewSession(id: UUID())
        _ = wmStale.routeUtterance(
            "利用计算机帮我算三百三十一乘以一百四十七。",
            busy: false, apps: appCatalog, frontAppBundle: finderApp.id, frontAppName: finderApp.name, now: t0
        )
        wmStale.recordTurn(
            goal: "利用计算机帮我算三百三十一乘以一百四十七。",
            appName: calcApp.name, appBundle: calcApp.id,
            delivered: [], state: .failed, outcome: "未完成计算", inAppEffects: 0,
            rawUtterance: "利用计算机帮我算三百三十一乘以一百四十七。",
            now: t0.addingTimeInterval(2)
        )
        let staleNow = t0.addingTimeInterval(183)
        try check(!wmStale.canCarryOverObjective(from: wmStale.activeThread!, now: staleNow)
                  && wmStale.effectiveGoalText(for: "用计算器", now: staleNow) == "用计算器"
                  && TaskThreadRouter.classify(
                    utterance: "用计算器", activeThread: wmStale.activeThread, busy: false,
                    apps: appCatalog, frontAppBundle: finderApp.id, now: staleNow
                  ) == .newTopicPivot,
                  "stale .paused (>180s) must never carry over or classify as .refineConstraint")

        // Cross-domain tool clarification ("用备忘录" after failed "帮我算 331×147") never hijacks math prior
        let wmCross = ConversationWorkingMemory()
        wmCross.startNewSession(id: UUID())
        _ = wmCross.routeUtterance(
            "帮我算 331×147",
            busy: false, apps: appCatalog, frontAppBundle: calcApp.id, frontAppName: calcApp.name, now: t0
        )
        wmCross.recordTurn(
            goal: "帮我算 331×147",
            appName: calcApp.name, appBundle: calcApp.id,
            delivered: [], state: .failed, outcome: "未完成计算", inAppEffects: 0,
            rawUtterance: "帮我算 331×147",
            now: t0.addingTimeInterval(2)
        )
        let crossMode = wmCross.routeUtterance(
            "用备忘录",
            busy: false, apps: appCatalog, frontAppBundle: calcApp.id, frontAppName: calcApp.name,
            now: t0.addingTimeInterval(5)
        )
        let crossGoal = wmCross.effectiveGoalText(for: "用备忘录", now: t0.addingTimeInterval(5))
        let crossComposed = ConversationWorkingMemory.composeCarryoverObjective(
            priorObjective: "帮我算 331×147", followUp: "用备忘录", apps: appCatalog
        )
        try check(crossMode == .newTopicPivot
                  && !crossGoal.contains("331") && !crossGoal.contains("147")
                  && crossComposed?.contains("331") != true && crossComposed?.contains("147") != true,
                  "cross-domain tool clarification ('用备忘录' after failed '帮我算 331×147') must NEVER hijack math prior (mode=\(crossMode), goal=\(crossGoal))")

        // 6F. Semantic RETURN Confirm Gate (Session.shouldClassifyPlainReturnAsSending)
        func checkPlainReturn(
            bundle: String,
            focusedRole: String?,
            focusedIsEditable: Bool,
            isBrowserAddrNav: Bool = false,
            isSearchOrComboContext: Bool = false,
            terminalAllowedKey: Bool = false,
            hasActiveDraft: Bool = false,
            isModalCommit: Bool = false,
            hasSensitiveContext: Bool = false,
            localRequestsConfirm: Bool = false,
            hasExplicitSendOrSubmitIntent: Bool = false
        ) -> Bool {
            Session.shouldClassifyPlainReturnAsSending(
                bundle: bundle,
                focusedRole: focusedRole,
                focusedIsEditable: focusedIsEditable,
                isBrowserAddrNav: isBrowserAddrNav,
                isSearchOrComboContext: isSearchOrComboContext,
                terminalAllowedKey: terminalAllowedKey,
                hasActiveDraft: hasActiveDraft,
                isModalCommit: isModalCommit,
                hasSensitiveContext: hasSensitiveContext,
                localRequestsConfirm: localRequestsConfirm,
                hasExplicitSendOrSubmitIntent: hasExplicitSendOrSubmitIntent
            )
        }

        try check(!checkPlainReturn(bundle: "com.apple.calculator", focusedRole: "AXUnknown", focusedIsEditable: false),
                  "Calculator non-editable AXUnknown plain RETURN must NOT be classified as sending")
        try check(!checkPlainReturn(bundle: "com.apple.finder", focusedRole: "AXOutline", focusedIsEditable: false),
                  "Finder plain RETURN without draft/modal/send intent must NOT be classified as sending")
        try check(!checkPlainReturn(bundle: "com.apple.Notes", focusedRole: "AXTextArea", focusedIsEditable: true),
                  "Notes plain RETURN without draft/modal/send intent must NOT be classified as sending")
        try check(!checkPlainReturn(bundle: "com.microsoft.Excel", focusedRole: "AXCell", focusedIsEditable: true),
                  "Excel plain RETURN without draft/modal/send intent must NOT be classified as sending")

        try check(!checkPlainReturn(bundle: "com.google.Chrome", focusedRole: "AXTextField", focusedIsEditable: true, isBrowserAddrNav: true),
                  "browser address bar RETURN must NOT be classified as sending")
        try check(!checkPlainReturn(bundle: "com.google.Chrome", focusedRole: "AXSearchField", focusedIsEditable: true, isSearchOrComboContext: true),
                  "search box RETURN must NOT be classified as sending")
        try check(!checkPlainReturn(bundle: "com.apple.Terminal", focusedRole: "AXTextArea", focusedIsEditable: false, terminalAllowedKey: true),
                  "terminal allowed RETURN must NOT be classified as sending")

        try check(checkPlainReturn(bundle: "com.apple.MobileSMS", focusedRole: "AXTextField", focusedIsEditable: true),
                  "Messages plain RETURN must be classified as sending")
        try check(checkPlainReturn(bundle: "com.apple.mail", focusedRole: "AXTextArea", focusedIsEditable: true),
                  "Mail plain RETURN must be classified as sending")
        try check(checkPlainReturn(bundle: "com.tencent.xinWeChat", focusedRole: "AXTextArea", focusedIsEditable: true),
                  "WeChat plain RETURN must be classified as sending")
        try check(checkPlainReturn(bundle: "com.google.Chrome", focusedRole: "AXTextArea", focusedIsEditable: true),
                  "browser editable AXTextArea web chat RETURN must be classified as sending")

        try check(checkPlainReturn(bundle: "com.apple.Notes", focusedRole: "AXTextArea", focusedIsEditable: true, hasActiveDraft: true),
                  "hasActiveDraft == true must classify plain RETURN as sending")
        try check(checkPlainReturn(bundle: "com.apple.Notes", focusedRole: "AXTextField", focusedIsEditable: true, isModalCommit: true, hasSensitiveContext: true),
                  "isModalCommit && hasSensitiveContext must classify plain RETURN as sending")
        try check(checkPlainReturn(bundle: "com.apple.Notes", focusedRole: "AXTextField", focusedIsEditable: true, localRequestsConfirm: true),
                  "localRequestsConfirm == true must classify plain RETURN as sending")
        try check(checkPlainReturn(bundle: "com.apple.Notes", focusedRole: "AXTextField", focusedIsEditable: true, hasExplicitSendOrSubmitIntent: true),
                  "hasExplicitSendOrSubmitIntent == true must classify plain RETURN as sending")
    }

    // MARK: - Pillar 7: v0.7.3 Keypad Prompt, Focus Hint, TextInputGate, Synthetic ESC Guard, ActionBatch & Early-Exit

    private static func test7Pillar7V073KeypadPromptESCBatchAndManifestContract() throws {
        // 7A. Prompt & Schema Budget
        try check(ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines).count <= 140,
                  "message0StaticDelta must stay <= 140 chars")
        let stdPrompt = ModelClient.directive(
            withElements: true, speakWhileExecuting: false, includeClickTarget: true,
            coordinateSpace: .imagePixels, dialect: .lenientGuided
        )
        let slimPrompt = ModelClient.berserkSlimDirective(
            coordinateSpace: .imagePixels, useToolCalls: true, dialect: .lenientGuided,
            withElements: true, speakWhileExecuting: false
        )
        try check(slimPrompt.contains("12*34=")
                  && slimPrompt.contains("禁逐个点数字键")
                  && slimPrompt.contains("用户指定逐点除外"),
                  "berserkSlimDirective must include 1-shot calculator text guidance and explicit click override")

        let stdTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .standard)
        let slimTool = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: true, promptProfile: .berserkSlim)
        let slimTextDesc = (((slimTool["function"] as? [String: Any])?["parameters"] as? [String: Any])?["properties"] as? [String: Any])
            .flatMap { ($0["text"] as? [String: Any])?["description"] as? String } ?? ""
        try check(slimTextDesc.contains("12*34="),
                  "berserkSlim tool schema text description must include calculator example 12*34= (got '\(slimTextDesc)')")

        let stdBytes = try JSONSerialization.data(withJSONObject: stdTool, options: [.sortedKeys]).count
        let slimBytes = try JSONSerialization.data(withJSONObject: slimTool, options: [.sortedKeys]).count
        let reduction = 1.0 - Double(slimPrompt.count + slimBytes) / Double(max(1, stdPrompt.count + stdBytes))
        try check(reduction >= 0.45,
                  ".berserkSlim combined prompt + schema reduction must stay >= 45% (got \(String(format: "%.1f%%", reduction * 100)))")

        // 7B. Observation.modelContext Positive Numeric Keypad Focus Hint
        let calcBounds = CGRect(x: 0, y: 0, width: 320, height: 480)
        let keypadLabels = ["7", "8", "9", "÷", "4", "5", "6", "×", "1", "2", "3", "-", "0", "AC", "=", "+"]
        let keypadButtons: [AXItem] = keypadLabels.enumerated().map { idx, label in
            let col = idx % 4
            let row = idx / 4
            return AXItem(
                id: 100 + idx,
                role: "AXButton",
                label: label,
                frame: CGRect(x: 16 + col * 72, y: 168 + row * 72, width: 64, height: 60),
                canPress: true
            )
        }
        let calcScrollFrame = try makeObservation(
            pid: 9101, bundle: "com.apple.calculator", windowID: 7101, windowTitle: "Calculator",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXScrollArea", focusedIsEditable: false
        )
        let calcUnknownFrame = try makeObservation(
            pid: 9101, bundle: "com.apple.calculator", windowID: 7101, windowTitle: "Calculator",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXUnknown", focusedIsEditable: false
        )
        for (roleName, frame) in [("AXScrollArea", calcScrollFrame), ("AXUnknown", calcUnknownFrame)] {
            let ctx = frame.modelContext(coordinateSpace: .imagePixels)
            try check(ctx.contains("数值计算界面已就绪")
                      && ctx.contains(#"text("12*34=")"#)
                      && ctx.contains("不要逐个点击数字键")
                      && ctx.contains("ESC"),
                      "non-editable com.apple.calculator (\(roleName)) must emit keypad text guidance in modelContext")
        }

        let mathNotesFrame = try makeObservation(
            pid: 9101, bundle: "com.apple.calculator", windowID: 7102, windowTitle: "Math Notes",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXTextArea", focusedIsEditable: true
        )
        let mathNotesCtx = mathNotesFrame.modelContext(coordinateSpace: .imagePixels)
        try check(!mathNotesCtx.contains("数值计算界面已就绪")
                  && !mathNotesCtx.contains(#"text("12*34=")"#)
                  && mathNotesCtx.contains("当前输入框已聚焦就绪"),
                  "editable Calculator Math Notes AXTextArea must keep editable textarea guidance and NOT emit keypad hint")

        let safariFrame = try makeObservation(
            pid: 9102, bundle: "com.apple.Safari", windowID: 7103, windowTitle: "Safari",
            bounds: calcBounds, items: [], focusedRole: "AXGroup", focusedIsEditable: false
        )
        let notesFrame = try makeObservation(
            pid: 9103, bundle: "com.apple.Notes", windowID: 7104, windowTitle: "Notes",
            bounds: calcBounds, items: [], focusedRole: "AXTextArea", focusedIsEditable: true
        )
        let excelCellFrame = try makeObservation(
            pid: 9104, bundle: "com.microsoft.Excel", windowID: 7105, windowTitle: "Sheet1",
            bounds: calcBounds, items: [], focusedRole: "AXCell", focusedIsEditable: true
        )
        let webCalcInsideFrame = try makeObservation(
            pid: 9102, bundle: "com.apple.Safari", windowID: 7106, windowTitle: "Web Calculator",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXButton", focusedIsEditable: false,
            focusedInsideWebArea: true
        )
        let webCalcAreaFrame = try makeObservation(
            pid: 9101, bundle: "com.apple.calculator", windowID: 7107, windowTitle: "Calculator Web",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXButton", focusedIsEditable: false,
            webAreaFrame: CGRect(x: 0, y: 88, width: 320, height: 392)
        )
        for (desc, frame) in [
            ("Safari", safariFrame),
            ("Notes", notesFrame),
            ("Excel AXCell", excelCellFrame),
            ("web calculator focusedInsideWebArea", webCalcInsideFrame),
            ("web calculator webAreaFrame", webCalcAreaFrame)
        ] {
            let ctx = frame.modelContext(coordinateSpace: .imagePixels)
            try check(!ctx.contains("数值计算界面已就绪") && !ctx.contains(#"text("12*34=")"#),
                      "\(desc) must NOT emit numeric keypad guidance in modelContext")
        }

        // 7C. TextInputGate Hardening & Calculator Unicode Math Normalization
        try check(TextInputGate.hasPositiveNumericKeypad(in: calcScrollFrame)
                  && TextInputGate.hasPositiveNumericKeypad(in: calcUnknownFrame),
                  "TextInputGate.hasPositiveNumericKeypad must return true for non-editable AXScrollArea/AXUnknown Calculator")
        let webBtnBothFlags = try makeObservation(
            pid: 9102, bundle: "com.apple.Safari", windowID: 7108, windowTitle: "Web Calculator",
            bounds: calcBounds, items: keypadButtons, focusedRole: "AXButton", focusedIsEditable: false,
            focusedInsideWebArea: true, webAreaFrame: CGRect(x: 0, y: 88, width: 320, height: 392)
        )
        try check(!TextInputGate.hasPositiveNumericKeypad(in: webBtnBothFlags)
                  && !TextInputGate.hasPositiveNumericKeypad(in: mathNotesFrame),
                  "TextInputGate.hasPositiveNumericKeypad must reject web-interior AXButton and editable AXTextArea")

        let unicodeEval = TextInputGate.evaluate(
            text: "333×171=", in: calcScrollFrame, license: nil, secureEventInput: false, strictMode: true
        )
        if case .allow(.positiveKeypadWindow, numericOnly: true) = unicodeEval {
            // Expected path
        } else {
            throw DiveError("LiveWave22CP542Tests failed: TextInputGate.evaluate('333×171=') on Calculator must allow .positiveKeypadWindow numericOnly=true (got \(unicodeEval))")
        }

        // 7D. Session Synthetic ESC Streaming Guard
        try check(Session.canonicalizedKeyTokens(["ESCAPE"]) == ["ESC"],
                  "Session.canonicalizedKeyTokens(['ESCAPE']) must normalize to ['ESC']")
        for disallowed in [["ESC"], ["ESCAPE"], ["esc"], ["⎋"]] {
            try check(Session.isStreamingDisallowedKey(disallowed),
                      "Session.isStreamingDisallowedKey(\(disallowed)) must return true to prevent stream self-abort")
        }
        try check(!Session.isStreamingDisallowedKey(["TAB"]),
                  "Session.isStreamingDisallowedKey(['TAB']) must remain false")

        // 7E. ActionBatch Keypad ESC Micro-Batch & Idempotent No-Op
        let escAction = Action(kind: .key, keys: ["ESC"])
        let exprASCII = Action(kind: .text, text: "333*171=")
        let exprUnicode = Action(kind: .text, text: "333×171=")
        let retAction = Action(kind: .key, keys: ["RETURN"])

        guard var escBatch = ActionBatch(
            actions: [escAction, exprASCII], in: calcScrollFrame, gateGeneration: 1, secureEventInput: false
        ) else {
            throw DiveError("LiveWave22CP542Tests failed: ActionBatch must accept [ESC, text('333*171=')] on Calculator keypad")
        }
        try check(ActionBatch(
            actions: [escAction, exprUnicode, retAction], in: calcScrollFrame, gateGeneration: 1, secureEventInput: false
        ) != nil, "ActionBatch must accept [ESC, text('333×171='), RETURN] on Calculator keypad")
        try check(ActionBatch(
            actions: [escAction, Action(kind: .text, text: "hello")], in: notesFrame, gateGeneration: 1, secureEventInput: false
        ) == nil, "ActionBatch must reject [ESC, text('hello')] on non-keypad app (com.apple.Notes)")

        let unchangedEscFeedback = ActionFeedback.compare(before: calcScrollFrame, after: calcScrollFrame, action: escAction)
        try check(!unchangedEscFeedback.changed,
                  "identical before/after frames must produce unchanged ESC feedback")
        let droppedOnNoop = escBatch.observed(unchangedEscFeedback, action: escAction)
        try check(droppedOnNoop.isEmpty && !escBatch.isEmpty,
                  "idempotent unchanged ESC on Calculator keypad must keep text('333*171=') queued")
        let poppedNext = escBatch.next(in: calcScrollFrame, currentGateGeneration: 1, secureEventInput: false)
        try check(poppedNext == exprASCII,
                  "ActionBatch.next after unchanged keypad ESC must emit queued text('333*171=')")

        // 7F. ActionFeedback Calculator .text .screen & .ultraFast Early-Exit
        try check(SpeedProfile.current == .ultraFast,
                  "v0.7.3 Pillar 7F expects SpeedProfile.current == .ultraFast")
        try check(ActionFeedback.Evidence.screen.canAdvanceImmediately(
            after: .text, samples: 1, change: 0.0005, isDesktop: true
        ), "ActionFeedback.Evidence.screen.canAdvanceImmediately must return true for .text in .ultraFast mode")
        try check(!ActionFeedback.Evidence.screen.canAdvanceImmediately(
            after: .key, samples: 1, change: 0.0005, isDesktop: true
        ), "ActionFeedback.Evidence.screen.canAdvanceImmediately must stay false for .key")
    }
}
