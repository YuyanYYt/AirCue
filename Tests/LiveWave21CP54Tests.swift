import AppKit
import Carbon
import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// Wave 21 (CP5.4 Verification Suite)
/// 100% deterministic, offline verification covering all 5 CP5.4 pillars:
/// 0. Click-Lock & Toggle-Repeat Invariants (`wouldWarnToggleRepeat`, `ProgressCarryover`, 1-click probationary re-lock, zombie AX lock pruning, AX topology invalidation, click count carryover, `TaskExecutionCarryover`)
/// 1. Stealth Sub-Frame Pointer Click (`StealthClickEligibility`, `StealthClickTimingBudget`, `StealthFallbackCache`, `StealthPointerRestore`, `StealthSubFramePulseRunner` with mock `Environment`, `InputExecutor.shouldProbeHydratedLink`)
/// 2. Confirm Capsule, Classifier, Voice Isolation, Fingerprint & Hotkeys (`IrreversibleActionClassifier`, `hasDeleteIntent`, `DestructiveGuard.isItemDeleteAction`, `ConfirmCapsuleVoiceEvaluator`, `LiveLocalPreRouter`, `ConfirmTargetFingerprint`, `ConfirmCapsuleController.layoutFrame`, `GlobalHotkeys`)
/// 3. Minimalist UI Retirement (`ExecutionProgressPanelController` default disabled state, `ExecutionCue.isSafeForOBSDisplay`, `layoutFrame`)
/// 4. Native Auto-Updater (`SemanticVersion`, `UpdateManifest.validate`, `AutoUpdaterIsolation.evaluate`, `UpdateVerifier`, `AutoUpdateHelper`, `Preferences.autoUpdateAutoInstall`)
@MainActor
enum LiveWave21CP54Tests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave21CP54Tests failed: \(message)") }
    }

    static func runAll() async throws {
        try test1Pillar0ClickLockAndToggleRepeatInvariants()
        try await test2Pillar1StealthSubFramePointerClick()
        try test3Pillar2ConfirmCapsuleClassifierVoiceAndHotkeys()
        try test4Pillar3MinimalistUIRetirement()
        try test5Pillar4NativeAutoUpdater()

        print("PASS LiveWave21CP54Tests (5 CP5.4 Click-Lock, Stealth-Click, ConfirmCapsule, UI-Retirement & AutoUpdater Pillars)")
    }

    // MARK: - Synthetic Fixtures

    nonisolated private static func makePatternImage(
        width: Int = 240,
        height: Int = 160,
        seed: UInt8 = 0
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let band = ((y + Int(seed) * 11) % 24) < 8
            for x in 0..<width {
                let block = ((x + Int(seed) * 17) % 32) < 16
                let luma: UInt8 = (band && block) ? UInt8(35 &+ (seed &* 19) % 120) : UInt8(215 &- (seed &* 7) % 40)
                let off = (y * width + x) * 4
                rgba[off] = luma
                rgba[off + 1] = luma
                rgba[off + 2] = luma
                rgba[off + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw DiveError("failed to synthesize \(width)x\(height) CGImage")
        }
        return cg
    }

    nonisolated private static func makeObservation(
        pid: pid_t = 7101,
        bundle: String = "com.example.WorkspaceApp",
        name: String = "WorkspaceApp",
        windowID: CGWindowID = 1001,
        windowTitle: String = "Workspace Document",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1200, height: 800),
        windowBounds: CGRect? = CGRect(x: 40, y: 40, width: 1120, height: 720),
        items: [AXItem] = [],
        focusedRole: String = "",
        focusedFrame: CGRect? = nil,
        axReadable: Bool = true,
        axTraversalComplete: Bool = true,
        axFocusQueryClean: Bool = true,
        hasNonShellAXNode: Bool = true,
        hasModalOrSheet: Bool = false,
        modalSignature: Int = 0,
        nonWindowControlCount: Int? = nil,
        seed: UInt8 = 1
    ) throws -> Observation {
        let img = try makePatternImage(seed: seed)
        let picture = try Picture(img, quality: 0.72)
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: windowBounds ?? bounds,
            items: items,
            focusedRole: focusedRole,
            secure: false,
            focusedFrame: focusedFrame,
            axReadable: axReadable,
            axTraversalComplete: axTraversalComplete,
            axFocusQueryClean: axFocusQueryClean,
            hasNonShellAXNode: hasNonShellAXNode,
            hasModalOrSheet: hasModalOrSheet,
            modalSignature: modalSignature,
            nonWindowControlCount: nonWindowControlCount
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: picture,
            captured: Date(),
            captureRoute: "test.cp54.synthetic",
            limitedSharing: false,
            isDesktop: true,
            isIsolatedUnderlay: false,
            windowBounds: windowBounds
        )
    }

    // MARK: - Pillar 0: Click-Lock & Toggle-Repeat Invariants

    private static func test1Pillar0ClickLockAndToggleRepeatInvariants() throws {
        // 1A. wouldWarnToggleRepeat catches 2nd AND 3rd+ clicks while preserving exclusions
        do {
            let playItem = AXItem(
                id: 1,
                role: "AXButton",
                label: "播放",
                frame: CGRect(x: 200, y: 200, width: 60, height: 32),
                canPress: true
            )
            let stepperItem = AXItem(
                id: 2,
                role: "AXStepper",
                label: "数量",
                frame: CGRect(x: 340, y: 200, width: 40, height: 32),
                canPress: true
            )
            let frame = try makeObservation(items: [playItem, stepperItem], seed: 2)
            let playPt = CGPoint(x: 230, y: 216)
            let playUnit = UnitPoint(playPt, in: frame.bounds)
            let playAct = Action(kind: .click, x: playUnit.x, y: playUnit.y)

            var guardObj = ProgressGuard()
            try check(!guardObj.wouldWarnToggleRepeat(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放"),
                      "1st click must not pre-warn toggle repeat")
            let warn1 = guardObj.toggleRepeatWarningIfNeeded(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放")
            try check(warn1 == nil, "1st click must return nil warning")

            // Before 2nd click
            try check(guardObj.wouldWarnToggleRepeat(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放"),
                      "wouldWarnToggleRepeat must catch 2nd click (count >= 1)")
            let warn2 = guardObj.toggleRepeatWarningIfNeeded(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放")
            try check(warn2 != nil, "2nd click must emit toggle-repeat warning")

            // Before 3rd+ click
            try check(guardObj.wouldWarnToggleRepeat(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放"),
                      "wouldWarnToggleRepeat must still catch 3rd+ clicks (count >= 1)")
            let warn3 = guardObj.toggleRepeatWarningIfNeeded(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放")
            try check(warn3 == nil, "3rd click must not spam duplicate banner while wouldWarnToggleRepeat remains true")
            try check(guardObj.wouldWarnToggleRepeat(for: playAct, in: frame, goal: "点击按钮", targetLabel: "播放"),
                      "wouldWarnToggleRepeat must catch 4th+ clicks as well")

            // Exclusion 1: explicit multi-click goal
            try check(!guardObj.wouldWarnToggleRepeat(for: playAct, in: frame, goal: "连点两次这个按钮", targetLabel: "播放"),
                      "explicit multi-click goal must suppress toggle-repeat warning")

            // Exclusion 2: repeatable edit shortcut
            let undoKey = Action(kind: .key, keys: ["CMD", "Z"])
            try check(!guardObj.wouldWarnToggleRepeat(for: undoKey, in: frame, goal: "撤销"),
                      "repeatable edit shortcut must never warn")

            // Exclusion 3: AXStepper control
            let stepPt = CGPoint(x: 360, y: 216)
            let stepUnit = UnitPoint(stepPt, in: frame.bounds)
            let stepAct = Action(kind: .click, x: stepUnit.x, y: stepUnit.y)
            _ = guardObj.toggleRepeatWarningIfNeeded(for: stepAct, in: frame, goal: "加一", targetLabel: "数量")
            try check(!guardObj.wouldWarnToggleRepeat(for: stepAct, in: frame, goal: "加一", targetLabel: "数量"),
                      "AXStepper must be excluded from toggle-repeat warning")

            // Exclusion 4: Calculator app
            let calcBtn = AXItem(id: 3, role: "AXButton", label: "5", frame: CGRect(x: 120, y: 300, width: 48, height: 48), canPress: true)
            let calcFrame = try makeObservation(
                pid: 7102,
                bundle: "com.apple.calculator",
                name: "计算器",
                windowTitle: "计算器",
                items: [calcBtn],
                seed: 3
            )
            let calcAct = Action(kind: .click, x: UnitPoint(CGPoint(x: 144, y: 324), in: calcFrame.bounds).x,
                                 y: UnitPoint(CGPoint(x: 144, y: 324), in: calcFrame.bounds).y)
            _ = guardObj.toggleRepeatWarningIfNeeded(for: calcAct, in: calcFrame, goal: "算一下", targetLabel: "5")
            try check(!guardObj.wouldWarnToggleRepeat(for: calcAct, in: calcFrame, goal: "算一下", targetLabel: "5"),
                      "isCalculatorApp must exclude toggle-repeat warning")
        }

        // 1B. ProgressCarryover.clearingTransientLocksForFreshUserTurn()
        do {
            let lowFrame = CGRect(x: 100, y: 120, width: 120, height: 32)
            let lockFrame = CGRect(x: 400, y: 120, width: 220, height: 36)
            let protectedFrame = CGRect(x: 800, y: 600, width: 90, height: 36)

            let lowSpot = ProgressCarryover.Spot(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 140, y: 136),
                unit: UnitPoint(117, 170),
                hitFrame: lowFrame,
                riskLevel: .low,
                isHighRiskOrToggle: false,
                role: "AXButton",
                label: "筛选",
                recordedStateRevision: 1,
                triggerPoint: nil,
                actualClicks: 1,
                failedAfterNonClickContextCount: 0,
                priorTurnClicks: 0
            )
            let protectedSpot = ProgressCarryover.Spot(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 845, y: 618),
                unit: UnitPoint(704, 772),
                hitFrame: protectedFrame,
                riskLevel: .high,
                isHighRiskOrToggle: true,
                role: "AXButton",
                label: "发送",
                recordedStateRevision: 1,
                triggerPoint: nil,
                actualClicks: 2,
                failedAfterNonClickContextCount: 0,
                priorTurnClicks: 1
            )
            let pair = ProgressCarryover.Pair(
                pid: 7101,
                window: 1001,
                triggerPoint: CGPoint(x: 300, y: 300),
                stagnantPoint: CGPoint(x: 140, y: 136)
            )
            let lockedTransient = ProgressCarryover.LockedPoint(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 450, y: 138),
                lockedAtRevision: 2,
                hitFrame: lockFrame,
                role: "AXTextField",
                isProbationRelocked: false
            )
            let lockedProtectedDup = ProgressCarryover.LockedPoint(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 845, y: 618),
                lockedAtRevision: 2,
                hitFrame: protectedFrame,
                role: "AXButton",
                isProbationRelocked: false
            )

            let carryover = ProgressCarryover(
                interactionStateRevision: 2,
                stagnantClicks: [lowSpot],
                protectedStagnantClicks: [protectedSpot],
                pingPongPairs: [pair],
                pingPongLockedPoints: [lockedTransient, lockedProtectedDup],
                probationaryReleasedSpots: []
            )
            let fresh = carryover.clearingTransientLocksForFreshUserTurn()
            try check(fresh.stagnantClicks.isEmpty, "clearingTransientLocksForFreshUserTurn must clear low-risk stagnantClicks")
            try check(fresh.pingPongPairs.isEmpty, "clearingTransientLocksForFreshUserTurn must clear pingPongPairs")
            try check(fresh.pingPongLockedPoints.isEmpty, "clearingTransientLocksForFreshUserTurn must clear non-relocked pingPongLockedPoints")
            try check(fresh.protectedStagnantClicks.count == 1
                      && fresh.protectedStagnantClicks[0].actualClicks == 0
                      && fresh.protectedStagnantClicks[0].priorTurnClicks == 3,
                      "clearingTransientLocksForFreshUserTurn must preserve protectedStagnantClicks and roll actualClicks into priorTurnClicks")
            try check(fresh.probationaryReleasedSpots.count == 2,
                      "clearingTransientLocksForFreshUserTurn must move released low-risk & locked spots into probationaryReleasedSpots without duplicating protected spot (got \(fresh.probationaryReleasedSpots.count))")
            let hasLowWithMeta = fresh.probationaryReleasedSpots.contains {
                $0.role == "AXButton" && $0.hitFrame == lowFrame && hypot($0.x - 140, $0.y - 136) < 1
            }
            let hasLockedWithMeta = fresh.probationaryReleasedSpots.contains {
                $0.role == "AXTextField" && $0.hitFrame == lockFrame && hypot($0.x - 450, $0.y - 138) < 1
            }
            try check(hasLowWithMeta && hasLockedWithMeta,
                      "probationaryReleasedSpots must carry exact role and hitFrame metadata")
        }

        // 1C. 1-click probationary anti-runaway re-lock (+95pt compact-control match!)
        do {
            let wideInputRect = CGRect(x: 100, y: 120, width: 320, height: 36)
            let inputItem = AXItem(id: 10, role: "AXTextField", label: "SearchInput", frame: wideInputRect, canPress: true)
            let controlItem = AXItem(id: 11, role: "AXButton", label: "切换视图", frame: CGRect(x: 700, y: 120, width: 80, height: 32), canPress: true)
            let substantiveItem = AXItem(id: 12, role: "AXButton", label: "打开详情", frame: CGRect(x: 700, y: 500, width: 100, height: 36), canPress: true)

            let f1 = try makeObservation(items: [inputItem, controlItem, substantiveItem], nonWindowControlCount: 3, seed: 10)
            let fControl = try makeObservation(windowTitle: "Workspace Document", items: [inputItem, controlItem, substantiveItem], nonWindowControlCount: 3, seed: 11)
            let fSubstantive = try makeObservation(windowTitle: "Detail View", items: [inputItem, controlItem, substantiveItem], nonWindowControlCount: 5, seed: 12)

            let pt1 = CGPoint(x: 130, y: 138)
            let act1 = Action(kind: .click, x: UnitPoint(pt1, in: f1.bounds).x, y: UnitPoint(pt1, in: f1.bounds).y)
            var g1 = ProgressGuard()
            try g1.before(act1, in: f1)
            _ = try g1.accept(
                ActionFeedback.compare(before: f1, after: f1, action: act1, practice: true),
                before: f1,
                action: act1,
                targetRole: "AXTextField",
                hitFrame: wideInputRect
            )

            // Fresh user turn carryover moves pt1 into probationaryReleasedSpots carrying role & hitFrame
            var g2 = ProgressGuard()
            g2.hydrateForFreshUserTurn(from: g1.exportCarryover())
            try check(g2.exportCarryover().probationaryReleasedSpots.count == 1,
                      "fresh user turn must place stagnant spot onto probation")

            // Click +95pt away inside the same compact AXTextField frame (225 - 130 = 95pt > 15pt)
            let pt2 = CGPoint(x: 225, y: 138)
            let act2 = Action(kind: .click, x: UnitPoint(pt2, in: f1.bounds).x, y: UnitPoint(pt2, in: f1.bounds).y)
            try check(!g2.uselessRepeat(act2, in: f1), "first click on probationary spot must be permitted once")
            try g2.before(act2, in: f1)
            _ = try g2.accept(
                ActionFeedback.compare(before: f1, after: f1, action: act2, practice: true),
                before: f1,
                action: act2,
                targetRole: "AXTextField",
                hitFrame: wideInputRect
            )
            let relockedState = g2.exportCarryover()
            try check(relockedState.probationaryReleasedSpots.isEmpty
                      && relockedState.pingPongLockedPoints.count == 1
                      && relockedState.pingPongLockedPoints[0].isProbationRelocked == true
                      && relockedState.pingPongLockedPoints[0].lockedAtRevision == relockedState.interactionStateRevision,
                      "first .unchanged click on +95pt probationary compact-control spot must immediately re-lock with isProbationRelocked=true and lockedAtRevision=interactionStateRevision")

            // Immediate retry blocked
            try check(g2.uselessRepeat(act2, in: f1) && g2.isBlockedPingPong(act2, in: f1),
                      "probation re-lock must block immediate retry at pt2")
            try check(g2.uselessRepeat(act1, in: f1) && g2.isBlockedPingPong(act1, in: f1),
                      "probation re-lock must block retry at pt1 inside compact control frame")

            // .controlOnly advance elsewhere must NOT unlock probation re-lock
            let ctrlPt = CGPoint(x: 740, y: 136)
            let ctrlAct = Action(kind: .click, x: UnitPoint(ctrlPt, in: f1.bounds).x, y: UnitPoint(ctrlPt, in: f1.bounds).y)
            var ctrlFb = ActionFeedback.compare(before: f1, after: fControl, action: ctrlAct)
            ctrlFb.progressTier = .controlOnly
            try g2.before(ctrlAct, in: f1)
            _ = try g2.accept(ctrlFb, before: f1, action: ctrlAct, targetRole: "AXButton", progressTier: .controlOnly)
            try check(g2.uselessRepeat(act2, in: f1) && g2.isBlockedPingPong(act2, in: f1),
                      ".controlOnly advance must NOT unlock probation re-locked point")

            // Consecutive .question turn (retainProbationary: true, releaseProbationRelocked: false) must preserve re-lock
            let afterQuestionTurn = g2.exportCarryover().clearingTransientLocksForFreshUserTurn()
            try check(afterQuestionTurn.pingPongLockedPoints.count == 1
                      && afterQuestionTurn.pingPongLockedPoints[0].isProbationRelocked,
                      "consecutive .question turn must preserve isProbationRelocked lock")

            // Genuine .substantive advance unlocks cleanly!
            let subPt = CGPoint(x: 750, y: 518)
            let subAct = Action(kind: .click, x: UnitPoint(subPt, in: f1.bounds).x, y: UnitPoint(subPt, in: f1.bounds).y)
            var subFb = ActionFeedback.compare(before: f1, after: fSubstantive, action: subAct)
            subFb.progressTier = .substantive
            try g2.before(subAct, in: f1)
            _ = try g2.accept(subFb, before: f1, action: subAct, targetRole: "AXButton", progressTier: .substantive)
            try check(!g2.uselessRepeat(act2, in: fSubstantive) && !g2.isBlockedPingPong(act2, in: fSubstantive),
                      "genuine .substantive advance must unlock probation re-locked point cleanly")

            // Explicit clearProgressLocksOnSubstantiveAdvance(retainProbationary: false, releaseProbationRelocked: true)
            let fullyCleared = relockedState.clearingTransientLocksForFreshUserTurn(
                retainProbationary: false,
                releaseProbationRelocked: true
            )
            try check(fullyCleared.pingPongLockedPoints.isEmpty && fullyCleared.probationaryReleasedSpots.isEmpty,
                      "clearingTransientLocksForFreshUserTurn(retainProbationary: false, releaseProbationRelocked: true) must clear re-locked & probationary points")
        }

        // 1D. Zombie AX-topology lock pruning in recordStagnantClick
        do {
            let topo1 = try makeObservation(
                windowTitle: "View 1",
                items: [AXItem(id: 1, role: "AXButton", label: "Target", frame: CGRect(x: 200, y: 200, width: 80, height: 32), canPress: true)],
                focusedRole: "AXTextField",
                nonWindowControlCount: 5,
                seed: 20
            )
            let topo2 = try makeObservation(
                windowTitle: "View 2",
                items: [AXItem(id: 1, role: "AXButton", label: "Target", frame: CGRect(x: 200, y: 200, width: 80, height: 32), canPress: true)],
                focusedRole: "AXTextField",
                nonWindowControlCount: 9,
                seed: 21
            )
            let pt = CGPoint(x: 240, y: 216)
            let act = Action(kind: .click, x: UnitPoint(pt, in: topo1.bounds).x, y: UnitPoint(pt, in: topo1.bounds).y)
            var g = ProgressGuard()
            g.lockOscillatingCycle(points: [pt], in: topo1)
            try check(g.isBlockedPingPong(act, in: topo1), "lock active on Topology 1")
            try check(!g.isBlockedPingPong(act, in: topo2) && !g.uselessRepeat(act, in: topo2),
                      "Topology 1 lock invalidated on Topology 2 (|9 - 5| = 4 >= 2)")

            // Now fail at P on Topology 2 -> recordStagnantClick must prune zombie Topology 1 lock!
            try g.before(act, in: topo2)
            _ = try g.accept(
                ActionFeedback.compare(before: topo2, after: topo2, action: act, practice: true),
                before: topo2,
                action: act
            )
            try check(g.exportCarryover().pingPongLockedPoints.isEmpty,
                      "recordStagnantClick on Topology 2 must prune zombie Topology 1 lock entry")
            try check(g.uselessRepeat(act, in: topo2) && g.deadZoneSummary(for: topo2) != nil,
                      "re-failing on Topology 2 must NOT be bypassed by stale Topology 1 lock entry")
        }

        // 1E. AX topology invalidation rules
        do {
            let btn = AXItem(id: 1, role: "AXButton", label: "Btn", frame: CGRect(x: 300, y: 300, width: 80, height: 32), canPress: true)
            let base = try makeObservation(
                items: [btn],
                focusedRole: "AXTextField",
                axReadable: true,
                axFocusQueryClean: true,
                hasModalOrSheet: false,
                modalSignature: 0,
                nonWindowControlCount: 10,
                seed: 30
            )
            let pt = CGPoint(x: 340, y: 316)
            let act = Action(kind: .click, x: UnitPoint(pt, in: base.bounds).x, y: UnitPoint(pt, in: base.bounds).y)
            var g = ProgressGuard()
            g.lockOscillatingCycle(points: [pt], in: base)

            // Electron +/-1 ax_count jitter ignored
            let jitterMinus1 = try makeObservation(items: [btn], focusedRole: "AXTextField", nonWindowControlCount: 9, seed: 30)
            let jitterPlus1 = try makeObservation(items: [btn], focusedRole: "AXTextField", nonWindowControlCount: 11, seed: 30)
            try check(g.isBlockedPingPong(act, in: jitterMinus1) && g.isBlockedPingPong(act, in: jitterPlus1),
                      "Electron +-1 nonWindowControlCount jitter must NOT invalidate lock")

            // |Delta| >= 2 invalidates
            let deltaPlus2 = try makeObservation(items: [btn], focusedRole: "AXTextField", nonWindowControlCount: 12, seed: 30)
            let deltaMinus2 = try makeObservation(items: [btn], focusedRole: "AXTextField", nonWindowControlCount: 8, seed: 30)
            try check(!g.isBlockedPingPong(act, in: deltaPlus2) && !g.isBlockedPingPong(act, in: deltaMinus2),
                      "|Delta| >= 2 nonWindowControlCount must invalidate lock")

            // !axReadable write/read corruption ignored
            let corruptFrame = try makeObservation(
                items: [btn],
                focusedRole: "AXMenu",
                axReadable: false,
                axFocusQueryClean: true,
                hasModalOrSheet: true,
                modalSignature: 999,
                nonWindowControlCount: 999,
                seed: 30
            )
            try check(g.isBlockedPingPong(act, in: corruptFrame),
                      "!axReadable frame must NOT invalidate lock")

            // Combo/menu focus transition when axFocusQueryClean == true invalidates; when false does NOT
            let menuOpenClean = try makeObservation(
                items: [btn],
                focusedRole: "AXMenu",
                axReadable: true,
                axFocusQueryClean: true,
                nonWindowControlCount: 10,
                seed: 30
            )
            let menuOpenDirty = try makeObservation(
                items: [btn],
                focusedRole: "AXMenu",
                axReadable: true,
                axFocusQueryClean: false,
                nonWindowControlCount: 10,
                seed: 30
            )
            try check(!g.isBlockedPingPong(act, in: menuOpenClean),
                      "combo/menu focus transition with axFocusQueryClean == true must invalidate lock")
            try check(g.isBlockedPingPong(act, in: menuOpenDirty),
                      "focus transition with axFocusQueryClean == false must NOT invalidate lock")

            // Self-focused AXComboBox blur does NOT invalidate
            let comboItem = AXItem(id: 2, role: "AXComboBox", label: "选择项", frame: CGRect(x: 400, y: 200, width: 140, height: 32), canPress: true)
            let comboFocused = try makeObservation(
                items: [comboItem],
                focusedRole: "AXComboBox",
                axReadable: true,
                axFocusQueryClean: true,
                nonWindowControlCount: 10,
                seed: 31
            )
            let comboBlurred = try makeObservation(
                items: [comboItem],
                focusedRole: "AXWindow",
                axReadable: true,
                axFocusQueryClean: true,
                nonWindowControlCount: 10,
                seed: 31
            )
            let comboPt = CGPoint(x: 470, y: 216)
            let comboAct = Action(kind: .click, x: UnitPoint(comboPt, in: comboFocused.bounds).x, y: UnitPoint(comboPt, in: comboFocused.bounds).y)
            var gCombo = ProgressGuard()
            gCombo.lockOscillatingCycle(points: [comboPt], in: comboFocused)
            try check(gCombo.isBlockedPingPong(comboAct, in: comboBlurred),
                      "self-focused AXComboBox blur must NOT invalidate lock")

            // Modal A -> B switch invalidates
            let modalA = try makeObservation(
                items: [btn],
                focusedRole: "AXTextField",
                axReadable: true,
                axFocusQueryClean: true,
                hasModalOrSheet: true,
                modalSignature: 101,
                nonWindowControlCount: 10,
                seed: 32
            )
            let modalB = try makeObservation(
                items: [btn],
                focusedRole: "AXTextField",
                axReadable: true,
                axFocusQueryClean: true,
                hasModalOrSheet: true,
                modalSignature: 202,
                nonWindowControlCount: 10,
                seed: 32
            )
            var gModal = ProgressGuard()
            gModal.lockOscillatingCycle(points: [pt], in: modalA)
            try check(gModal.isBlockedPingPong(act, in: modalA), "Modal A lock active")
            try check(!gModal.isBlockedPingPong(act, in: modalB), "Modal A -> B signature switch must invalidate lock")
        }

        // 1F. actualClicks & priorTurnSpotClicks accuracy on inheritedSteer after clicking unrelated spot Y
        do {
            let f1 = try makeObservation(seed: 40)
            let f2 = try makeObservation(windowTitle: "Changed View", seed: 41)
            let ptX = CGPoint(x: 200, y: 250)
            let ptY = CGPoint(x: 700, y: 550)
            let actX = Action(kind: .click, x: UnitPoint(ptX, in: f1.bounds).x, y: UnitPoint(ptX, in: f1.bounds).y)
            let actY = Action(kind: .click, x: UnitPoint(ptY, in: f1.bounds).x, y: UnitPoint(ptY, in: f1.bounds).y)

            var turn1 = ProgressGuard()
            try turn1.before(actX, in: f1)
            _ = try turn1.accept(ActionFeedback.compare(before: f1, after: f1, action: actX, practice: true), before: f1, action: actX)
            try check(turn1.actualClicks(near: ptX, in: f1) == 1 && turn1.priorTurnSpotClicks(near: ptX, in: f1) == 0,
                      "Turn 1 spot X must report actualClicks=1, priorTurnSpotClicks=0")

            // Simulate inheritedSteer carryover without clearing transient locks
            var turn2 = ProgressGuard()
            turn2.hydrate(from: turn1.exportCarryover())
            try check(turn2.actualClicks(near: ptX, in: f1) == 0 && turn2.priorTurnSpotClicks(near: ptX, in: f1) == 1,
                      "inheritedSteer before any Turn 2 click must report actualClicks=0, priorTurnSpotClicks=1")

            // Click unrelated spot Y in Turn 2 (raises actualClickCount from 0 -> 1)
            try turn2.before(actY, in: f1)
            _ = try turn2.accept(ActionFeedback.compare(before: f1, after: f2, action: actY), before: f1, action: actY)
            try check(turn2.actualClicks(near: ptX, in: f1) == 0 && turn2.priorTurnSpotClicks(near: ptX, in: f1) == 1,
                      "after clicking unrelated spot Y, spot X must STILL report actualClicks=0 and priorTurnSpotClicks=1")
            let desc = turn2.blockedRepeatSpotDescription(
                actualClicks: turn2.actualClicks(near: ptX, in: f1),
                priorTurnClicks: turn2.priorTurnSpotClicks(near: ptX, in: f1),
                blockedRepeats: 1
            )
            try check(desc.contains("上轮曾点击 1 次"), "blockedRepeatSpotDescription must attribute click to prior turn: '\(desc)'")
        }

        // 1G. TaskExecutionCarryover.resetPrepStreakForQuestionTurn() & clearProgressLocksOnSubstantiveAdvance()
        do {
            let carryover = TaskExecutionCarryover()
            carryover.distinctPrepStreak = 4
            var cycle = FastBurstCycleDetector()
            let frame = try makeObservation(seed: 45)
            let navPt = CGPoint(x: 200, y: 80)
            _ = cycle.record(
                Action(kind: .click, x: UnitPoint(navPt, in: frame.bounds).x, y: UnitPoint(navPt, in: frame.bounds).y),
                progressed: true,
                windowKey: FastBurstCycleDetector.windowKey(of: frame),
                axDigest: 1,
                visualSample: frame.picture.sample,
                progressTier: .substantive,
                point: navPt,
                evidence: .title,
                strokeBounds: frame.bounds,
                isNavigationChromePrep: true
            )
            carryover.cycleCarryover = cycle.exportCarryover()

            let protected = ProgressCarryover.Spot(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 900, y: 700),
                unit: UnitPoint(750, 875),
                hitFrame: CGRect(x: 860, y: 684, width: 80, height: 32),
                riskLevel: .high,
                isHighRiskOrToggle: true,
                role: "AXButton",
                label: "发送",
                recordedStateRevision: 1,
                triggerPoint: nil,
                actualClicks: 1,
                failedAfterNonClickContextCount: 0
            )
            let transient = ProgressCarryover.Spot(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 220, y: 300),
                unit: UnitPoint(183, 375),
                hitFrame: nil,
                riskLevel: .low,
                isHighRiskOrToggle: false,
                role: "AXButton",
                label: "更多",
                recordedStateRevision: 1,
                triggerPoint: nil,
                actualClicks: 1,
                failedAfterNonClickContextCount: 0
            )
            let relocked = ProgressCarryover.LockedPoint(
                pid: 7101,
                window: 1001,
                point: CGPoint(x: 500, y: 300),
                lockedAtRevision: 2,
                hitFrame: CGRect(x: 460, y: 284, width: 80, height: 32),
                role: "AXButton",
                isProbationRelocked: true
            )
            carryover.progressCarryover = ProgressCarryover(
                interactionStateRevision: 2,
                stagnantClicks: [transient],
                protectedStagnantClicks: [protected],
                pingPongPairs: [ProgressCarryover.Pair(pid: 7101, window: 1001, triggerPoint: CGPoint(x: 100, y: 100), stagnantPoint: CGPoint(x: 220, y: 300))],
                pingPongLockedPoints: [relocked],
                probationaryReleasedSpots: []
            )

            carryover.resetPrepStreakForQuestionTurn()
            try check(carryover.distinctPrepStreak == 0
                      && carryover.cycleCarryover?.distinctPrepStreak == 0
                      && carryover.progressCarryover?.stagnantClicks.isEmpty == true
                      && carryover.progressCarryover?.pingPongPairs.isEmpty == true
                      && carryover.progressCarryover?.protectedStagnantClicks.count == 1
                      && carryover.progressCarryover?.pingPongLockedPoints.count == 1,
                      "resetPrepStreakForQuestionTurn must zero prep streak & transient locks while preserving protectedStagnantClicks and probation-relocked points")

            carryover.clearProgressLocksOnSubstantiveAdvance()
            try check(carryover.cycleCarryover == nil
                      && carryover.progressCarryover?.stagnantClicks.isEmpty == true
                      && carryover.progressCarryover?.pingPongPairs.isEmpty == true
                      && carryover.progressCarryover?.pingPongLockedPoints.isEmpty == true
                      && carryover.progressCarryover?.probationaryReleasedSpots.isEmpty == true
                      && carryover.progressCarryover?.protectedStagnantClicks.count == 1,
                      "clearProgressLocksOnSubstantiveAdvance must clear all transient/probationary/relocked locks while STILL preserving protectedStagnantClicks")
        }
    }

    // MARK: - Pillar 1: Stealth Sub-Frame Pointer Click

    private static func test2Pillar1StealthSubFramePointerClick() async throws {
        // 2A. StealthClickEligibility.isEligible
        do {
            try check(StealthClickEligibility.menuTrackingRoles == [
                "AXMenuItem", "AXMenu", "AXPopUpButton", "AXMenuBarItem", "AXMenuButton", "AXMenuBar", "NSMenu"
            ], "menuTrackingRoles must contain all 7 menu tracking roles")

            for kind in [Kind.click, Kind.clickElement] {
                try check(StealthClickEligibility.isEligible(
                    kind: kind,
                    clicks: 1,
                    button: "left",
                    isolated: true,
                    shouldSyncHardwareCursor: true,
                    hasHeldMouseButton: false,
                    hitRole: "AXButton",
                    isHydratedLink: false,
                    fallbackPromoted: false
                ), "single isolated left-click (\(kind.rawValue)) must be eligible")
            }

            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 2, button: "left", isolated: true,
                shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false
            ), "double click (clicks >= 2) must be rejected")

            for btn in ["right", "middle"] {
                try check(!StealthClickEligibility.isEligible(
                    kind: .click, clicks: 1, button: btn, isolated: true,
                    shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                    hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false
                ), "\(btn) button must be rejected")
            }

            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: false,
                shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false
            ), "!isolated must be rejected")

            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: true,
                shouldSyncHardwareCursor: true, hasHeldMouseButton: true,
                hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: false
            ), "hasHeldMouseButton must be rejected")

            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: true,
                shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                hitRole: "AXLink", isHydratedLink: true, fallbackPromoted: false
            ), "isHydratedLink must be rejected")

            try check(!StealthClickEligibility.isEligible(
                kind: .click, clicks: 1, button: "left", isolated: true,
                shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                hitRole: "AXButton", isHydratedLink: false, fallbackPromoted: true
            ), "fallbackPromoted must be rejected")

            for role in StealthClickEligibility.menuTrackingRoles {
                try check(!StealthClickEligibility.isEligible(
                    kind: .click, clicks: 1, button: "left", isolated: true,
                    shouldSyncHardwareCursor: true, hasHeldMouseButton: false,
                    hitRole: role, isHydratedLink: false, fallbackPromoted: false
                ), "menuTrackingRole '\(role)' must be rejected")
            }

            try check(StealthClickEligibility.isPhysicalMouseStill(secondsSinceMouseMove: 0.035, leftButtonDown: false)
                      && !StealthClickEligibility.isPhysicalMouseStill(secondsSinceMouseMove: 0.034, leftButtonDown: false)
                      && !StealthClickEligibility.isPhysicalMouseStill(secondsSinceMouseMove: 0.5, leftButtonDown: true),
                      "isPhysicalMouseStill boundary checks")
        }

        // 2B. StealthClickTimingBudget & machTicks monotonicity / overflow safety
        do {
            let native = StealthClickTimingBudget.budget(isWebOrElectron: false, fallbackPromoted: false)
            let web = StealthClickTimingBudget.budget(isWebOrElectron: true, fallbackPromoted: false)
            let fallback = StealthClickTimingBudget.budget(isWebOrElectron: true, fallbackPromoted: true)
            try check(native.mode == .subFramePulse && native.totalNs == 5_500_000,
                      "native budget must be 5.5ms subFramePulse (got \(native.totalNs))")
            try check(web.mode == .subFramePulse && web.totalNs == 7_000_000,
                      "web budget must be 7.0ms subFramePulse (got \(web.totalNs))")
            try check(fallback.mode == .hoverPrimedWeb && fallback.totalNs == 58_000_000,
                      "fallback budget must be 58ms hoverPrimedWeb (got \(fallback.totalNs))")

            try check(StealthSubFramePulseRunner.machTicks(forNanoseconds: 0) == 0, "0ns -> 0 ticks")
            let samples: [UInt64] = [1, 1_000, 1_000_000, 5_500_000, 58_000_000]
            var prev: UInt64 = 0
            for ns in samples {
                let t = StealthSubFramePulseRunner.machTicks(forNanoseconds: ns)
                try check(t > prev, "machTicks must be strictly increasing across ns=\(ns)")
                prev = t
            }
            let maxTicks = StealthSubFramePulseRunner.machTicks(forNanoseconds: UInt64.max)
            try check(maxTicks >= prev, "machTicks(UInt64.max) must be overflow-safe")
        }

        // 2C. StealthFallbackCache
        do {
            let cache = StealthFallbackCache(ttl: 30.0, maxEntries: 3)
            let pid: pid_t = 9001
            let win: CGWindowID = 42

            // Reject destructive clicks strictly
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 100, y: 100), isNonDestructive: false, now: 1000)
            try check(cache.count == 0 && !cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 100, y: 100), now: 1001),
                      "StealthFallbackCache must strictly reject isNonDestructive == false")

            // Extreme coordinates >= 1e15 safe nil
            try check(StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: 1e15, y: 0)) == nil
                      && StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: -1e15, y: 10)) == nil
                      && StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: CGFloat.nan, y: 10)) == nil,
                      "extreme/non-finite coordinates must safely yield nil cellKey")
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 1e15, y: 10), isNonDestructive: true, now: 1000)
            try check(cache.count == 0, "extreme coordinates must never enter cache")

            // Negative secondary-monitor coordinates & 24pt cell quantization
            let kNeg1 = StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: -1, y: -1))
            let kNeg24 = StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: -24, y: -24))
            let kNeg25 = StealthFallbackCache.cellKey(pid: pid, windowID: win, point: CGPoint(x: -25, y: -25))
            try check(kNeg1 == kNeg24 && kNeg1?.cellX == -1 && kNeg1?.cellY == -1
                      && kNeg25?.cellX == -2 && kNeg25?.cellY == -2 && kNeg25 != kNeg1,
                      "negative secondary-monitor coordinates (-1,-1) and (-25,-25) must quantize cleanly across 24pt cells")

            // 30s TTL expiry
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: -1, y: -1), isNonDestructive: true, now: 1000)
            try check(cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: -18, y: -18), now: 1029.9),
                      "same 24pt negative cell must hit before 30s TTL")
            try check(!cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: -1, y: -1), now: 1030.0),
                      "cache entry must expire at 30s TTL")

            // LRU cap (capacity = 3)
            cache.clear()
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 10, y: 10), isNonDestructive: true, now: 2000)
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 100, y: 10), isNonDestructive: true, now: 2001)
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 200, y: 10), isNonDestructive: true, now: 2002)
            // Touch first entry so (100, 10) becomes LRU
            try check(cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 10, y: 10), now: 2003), "touch A")
            cache.recordUnchangedSubFrameClick(pid: pid, windowID: win, point: CGPoint(x: 300, y: 10), isNonDestructive: true, now: 2004)
            try check(cache.count == 3
                      && cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 10, y: 10), now: 2005)
                      && !cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 100, y: 10), now: 2005)
                      && cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 200, y: 10), now: 2005)
                      && cache.shouldUseStandardDwell(pid: pid, windowID: win, point: CGPoint(x: 300, y: 10), now: 2005),
                      "LRU cap must evict least recently used cell (100,10)")
        }

        // 2D. StealthPointerRestore.shouldRestore
        do {
            let saved = CGPoint(x: 123.375, y: 456.625)
            let target = CGPoint(x: 500.25, y: 300.75)
            try check(StealthPointerRestore.shouldRestore(
                saved: saved,
                current: CGPoint(x: 503.25, y: 301.25), // hypot(3, 0.5) = 3.04 <= 3.5
                after: target,
                hasHeldMouseButton: false,
                physicalButtonDown: false
            ), "shouldRestore must admit <= 3.5pt drift with fractional saved")
            try check(!StealthPointerRestore.shouldRestore(
                saved: saved,
                current: CGPoint(x: 503.85, y: 300.75), // hypot = 3.6 > 3.5
                after: target,
                hasHeldMouseButton: false,
                physicalButtonDown: false
            ), "shouldRestore must yield when hypot > 3.5pt")
            try check(!StealthPointerRestore.shouldRestore(
                saved: saved,
                current: target,
                after: target,
                hasHeldMouseButton: true,
                physicalButtonDown: false
            ), "shouldRestore must yield when hasHeldMouseButton == true")
            try check(!StealthPointerRestore.shouldRestore(
                saved: saved,
                current: target,
                after: target,
                hasHeldMouseButton: false,
                physicalButtonDown: true
            ), "shouldRestore must yield when physicalButtonDown == true")
        }

        // 2E. StealthSubFramePulseRunner.execute with injected mock Environment (0 real hardware events!)
        do {
            final class MockState: @unchecked Sendable {
                private let lock = NSLock()
                var clockNs: UInt64 = 10_000_000
                var cursor: CGPoint = CGPoint(x: 123.375, y: 456.625)
                var events: [String] = []
                var downCount = 0
                var upCount = 0
                func reset(cursor: CGPoint = CGPoint(x: 123.375, y: 456.625)) {
                    lock.withLock {
                        clockNs = 10_000_000
                        self.cursor = cursor
                        events.removeAll()
                        downCount = 0
                        upCount = 0
                    }
                }
                func now() -> UInt64 { lock.withLock { clockNs } }
                func advance(_ ns: UInt64) { lock.withLock { clockNs &+= ns } }
                func getCursor() -> CGPoint { lock.withLock { cursor } }
                func warp(_ pt: CGPoint, label: String) {
                    lock.withLock {
                        cursor = pt
                        events.append("\(label)(\(pt.x),\(pt.y))")
                    }
                }
                func append(_ ev: String, isDown: Bool = false, isUp: Bool = false) {
                    lock.withLock {
                        events.append(ev)
                        if isDown { downCount += 1 }
                        if isUp { upCount += 1 }
                    }
                }
                func snapshot() -> (events: [String], cursor: CGPoint, downs: Int, ups: Int) {
                    lock.withLock { (events, cursor, downCount, upCount) }
                }
            }

            let mock = MockState()
            let bus = RealtimeInterruptBus()
            let env = StealthSubFramePulseRunner.Environment(
                nowNs: { mock.now() },
                waitNs: { mock.advance($0) },
                cursorLocation: { mock.getCursor() },
                warpCursor: { pt in
                    let isRestore = hypot(pt.x - 123.375, pt.y - 456.625) < 0.001
                    mock.warp(pt, label: isRestore ? "restore" : "warp")
                },
                isPhysicalButtonDown: { false },
                interruptBus: bus
            )
            let runner = StealthSubFramePulseRunner(environment: env, queueLabel: "com.aircue.test.stealth")
            let target = CGPoint(x: 640.5, y: 360.25)

            // Normal click order: warp -> move -> down -> up -> restore
            let heldNormal = HeldInputState()
            let timing = ClickTiming(start: mock.now())
            let res = try await runner.execute(
                at: target,
                budget: .nativeSubFrame,
                heldState: heldNormal,
                clickTiming: timing,
                postMove: { mock.append("move") },
                postDown: { mock.append("down", isDown: true) },
                postUp: { mock.append("up", isUp: true) }
            )
            let snap1 = mock.snapshot()
            try check(snap1.events == [
                "warp(640.5,360.25)", "move", "down", "up", "restore(123.375,456.625)"
            ], "normal pulse must follow warp -> move -> down -> up -> restore (got \(snap1.events))")
            try check(snap1.cursor == CGPoint(x: 123.375, y: 456.625)
                      && res.downPosted && res.upPosted && res.restoredCursor
                      && !heldNormal.hasHeldMouseButton,
                      "normal pulse must restore exact fractional cursor and release held state")
            try check(res.hoverAtNs < res.beforeDownAtNs
                      || (res.hoverAtNs <= res.beforeDownAtNs && res.beforeDownAtNs < res.pressedAtNs && res.pressedAtNs < res.settleAtNs),
                      "PulseResult phase timestamps must be monotonic")
            try check(timing.usedStealthSubFrame == true
                      && timing.stealthTimingMode == .subFramePulse
                      && abs((timing.milliseconds["hover"] ?? 0) - 2.0) < 0.01
                      && abs((timing.milliseconds["pressed"] ?? 0) - 2.0) < 0.01
                      && abs((timing.milliseconds["settle"] ?? 0) - 1.5) < 0.01,
                      "ClickTiming must record exact monotonic sub-frame durations")

            // Pre-downEv abort via isolated interruptBus inside postMove -> 0 downEv, 0 bogus upEv, cursor restored
            mock.reset()
            let heldPreAbort = HeldInputState()
            var preAbortErr: Error?
            do {
                _ = try await runner.execute(
                    at: target,
                    budget: .nativeSubFrame,
                    heldState: heldPreAbort,
                    postMove: {
                        mock.append("move")
                        _ = bus.signalVoiceInterrupt(atTicks: DispatchTime.now().uptimeNanoseconds)
                    },
                    postDown: { mock.append("down", isDown: true) },
                    postUp: { mock.append("up", isUp: true) }
                )
            } catch {
                preAbortErr = error
            }
            let snapPreAbort = mock.snapshot()
            try check(preAbortErr is TargetMoved
                      && snapPreAbort.downs == 0 && snapPreAbort.ups == 0
                      && snapPreAbort.cursor == CGPoint(x: 123.375, y: 456.625)
                      && snapPreAbort.events == ["warp(640.5,360.25)", "move", "restore(123.375,456.625)"],
                      "pre-down abort must post 0 downEv, 0 bogus upEv, and restore cursor (got \(snapPreAbort.events))")

            // Mid-dwell interrupt via HeldInputState.releaseHeldMouseButtons -> no duplicate upEv, balanced via takePress, cursor restored
            bus.clearVoiceInterrupt(ifMatching: bus.currentVoiceInterruptEpoch)
            mock.reset()
            let heldMidInterrupt = HeldInputState()
            let mockVirtual = VirtualInput(cgPoster: { _ in true }, transport: { _ in 0 })
            var midErr: Error?
            let midEnv = StealthSubFramePulseRunner.Environment(
                nowNs: { mock.now() },
                waitNs: { ns in
                    mock.advance(ns)
                    if heldMidInterrupt.hasHeldMouseButton {
                        _ = heldMidInterrupt.releaseHeldMouseButtons(using: mockVirtual, origin: nil)
                    }
                },
                cursorLocation: { mock.getCursor() },
                warpCursor: { pt in
                    let isRestore = hypot(pt.x - 123.375, pt.y - 456.625) < 0.001
                    mock.warp(pt, label: isRestore ? "restore" : "warp")
                },
                isPhysicalButtonDown: { false },
                interruptBus: RealtimeInterruptBus()
            )
            let midRunner = StealthSubFramePulseRunner(environment: midEnv, queueLabel: "com.aircue.test.stealth.mid")
            do {
                _ = try await midRunner.execute(
                    at: target,
                    budget: .nativeSubFrame,
                    heldState: heldMidInterrupt,
                    postMove: { mock.append("move") },
                    postDown: { mock.append("down", isDown: true) },
                    postUp: { mock.append("up", isUp: true) }
                )
            } catch {
                midErr = error
            }
            let snapMid = mock.snapshot()
            try check(midErr is LiveDispatchGate.InterruptedDrag
                      && snapMid.downs == 1 && snapMid.ups == 0
                      && !heldMidInterrupt.hasHeldMouseButton
                      && snapMid.cursor == CGPoint(x: 123.375, y: 456.625),
                      "mid-dwell external release via HeldInputState.takePress must throw InterruptedDrag without bogus duplicate upEv and restore cursor")

            // Verify direct HeldInputState.takePress single-owner guarantee
            let directHeld = HeldInputState()
            let pressOwner = directHeld.recordMouseDown(.left, at: target)
            try check(directHeld.hasHeldMouseButton, "recordMouseDown must mark held")
            try check(directHeld.takePress(.left, owner: pressOwner)
                      && !directHeld.takePress(.left, owner: pressOwner)
                      && !directHeld.hasHeldMouseButton,
                      "HeldInputState.takePress must succeed exactly once per pressOwner")
        }

        // 2F. InputExecutor.shouldProbeHydratedLink
        do {
            let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
            let point = CGPoint(x: 400, y: 400)
            let link = AXItem(id: 1, role: "AXLink", label: "详情", frame: CGRect(x: 360, y: 380, width: 80, height: 40), canPress: true)
            let other = AXItem(id: 2, role: "AXButton", label: "其他", frame: CGRect(x: 360, y: 380, width: 80, height: 40), canPress: true)

            try check(InputExecutor.shouldProbeHydratedLink(
                expected: nil, first: link, second: link, at: point, bounds: bounds, verifyLinkProvided: false
            ), "shouldProbeHydratedLink must allow expected == nil with verifyLinkProvided: false")
            try check(InputExecutor.shouldProbeHydratedLink(
                expected: nil, first: link, second: link, at: point, bounds: bounds, verifyLinkProvided: true
            ), "shouldProbeHydratedLink must allow expected == nil with verifyLinkProvided: true")
            try check(!InputExecutor.shouldProbeHydratedLink(
                expected: other, first: link, second: link, at: point, bounds: bounds, verifyLinkProvided: false
            ), "shouldProbeHydratedLink must reject expected != nil mismatch (verifyLinkProvided: false)")
            try check(!InputExecutor.shouldProbeHydratedLink(
                expected: other, first: link, second: link, at: point, bounds: bounds, verifyLinkProvided: true
            ), "shouldProbeHydratedLink must reject expected != nil mismatch (verifyLinkProvided: true)")
        }
    }

    // MARK: - Pillar 2: Confirm Capsule, Classifier, Voice Isolation, Fingerprint & Hotkeys

    private static func test3Pillar2ConfirmCapsuleClassifierVoiceAndHotkeys() throws {
        // 3A. IrreversibleActionClassifier.classify — Tier 0 / Tier 1 / Tier 2
        do {
            // Tier 0 (0ms)
            try check(IrreversibleActionClassifier.classify(actionKind: .click, label: "下一步", role: "AXButton") == .fastPass,
                      "normal click must be Tier 0")
            for role in ["AXComboBox", "AXPopUpButton", "AXTab", "AXRadioButton", "AXCheckBox"] {
                try check(IrreversibleActionClassifier.classify(actionKind: .click, label: "发送", role: role) == .fastPass,
                          "dropdown/tab role \(role) must stay Tier 0")
            }
            for replyLabel in ["回复", "reply"] {
                try check(IrreversibleActionClassifier.classify(actionKind: .click, label: replyLabel, role: "AXButton", isSending: true) == .fastPass,
                          "'\(replyLabel)' must stay Tier 0 even with isSending: true")
            }
            try check(IrreversibleActionClassifier.classify(
                actionKind: .key, keys: ["RETURN"], label: "", role: "AXSearchField", isSending: true, isSearchOrComboContext: true
            ) == .fastPass, "search/combo RETURN must stay Tier 0 even with isSending: true")
            for chord in [["SHIFT", "RETURN"], ["ALT", "RETURN"]] {
                try check(IrreversibleActionClassifier.classify(
                    actionKind: .key, keys: chord, label: "", role: "AXTextArea", isSending: true
                ) == .fastPass, "\(chord.joined(separator: "+")) with isSending: true must stay Tier 0")
            }
            try check(IrreversibleActionClassifier.classify(
                actionKind: .click, label: "submit", role: "AXButton", isSearchOrComboContext: true
            ) == .fastPass, "search/filter 'submit' must stay Tier 0")
            for safeDel in ["最近删除", "已删除", "删除线", "添加删除线", "取消删除", "撤回删除"] {
                try check(IrreversibleActionClassifier.classify(actionKind: .click, label: safeDel, role: "AXButton") == .fastPass,
                          "safe delete compound '\(safeDel)' must be Tier 0")
            }
            for realDelCompound in ["删除线索", "删除线上数据"] {
                try check(IrreversibleActionClassifier.classify(
                    actionKind: .click, label: realDelCompound, role: "AXButton", authorizationSource: "删掉"
                ) != .fastPass, "'\(realDelCompound)' with delete intent must NOT return .fastPass")
                try check(IrreversibleActionClassifier.classify(
                    actionKind: .click, label: realDelCompound, role: "AXButton", authorizationSource: ""
                ) != .fastPass, "'\(realDelCompound)' without delete intent must NOT return .fastPass")
            }
            for safePay in ["支付方式", "订单详情", "取消付款"] {
                try check(IrreversibleActionClassifier.classify(actionKind: .click, label: safePay, role: "AXButton") == .fastPass,
                          "safe payment compound '\(safePay)' must be Tier 0")
            }
            try check(IrreversibleActionClassifier.classify(actionKind: .click, label: "取消发送", role: "AXButton") == .fastPass,
                      "'取消发送' must be Tier 0")
            try check(IrreversibleActionClassifier.classify(actionKind: .click, label: "前端开发 · 布局", role: "AXStaticText") == .fastPass,
                      "breadcrumb '前端开发 · 布局' must not fuse into '发布'")

            // Tier 1 (4.5s) — dynamic verb verification
            let expectedTier1Verbs: [(label: String, verb: String)] = [
                ("发送", "发送"),
                ("发 送", "发送"),
                ("提 交", "提交"),
                ("发布", "发布"),
                ("批准", "批准")
            ]
            for (label, expectedVerb) in expectedTier1Verbs {
                let tier = IrreversibleActionClassifier.classify(actionKind: .click, label: label, role: "AXButton")
                try check(tier == .softCountdownCapsule(verb: expectedVerb, countdownSeconds: 4.5),
                          "'\(label)' must route to Tier 1 with exact dynamic verb '\(expectedVerb)' (got \(tier))")
            }
            let cmdShiftD = IrreversibleActionClassifier.classify(
                actionKind: .key, keys: ["CMD", "SHIFT", "D"], label: "", role: "AXTextArea", isSending: true
            )
            try check(cmdShiftD == .softCountdownCapsule(verb: "发送", countdownSeconds: 4.5),
                      "CMD+SHIFT+D with isSending: true must route to Tier 1")

            let trashMove = IrreversibleActionClassifier.classify(
                actionKind: .click,
                label: "移到废纸篓",
                role: "AXMenuItem",
                isItemDelete: true,
                authorizationSource: "把这个文件移到废纸篓",
                itemDeletesCompleted: 0
            )
            try check(trashMove == .softCountdownCapsule(verb: "删除", countdownSeconds: 4.5),
                      "recoverable '移到废纸篓' with itemDeletesCompleted == 0 must route to Tier 1")

            let authSingleDelete = IrreversibleActionClassifier.classify(
                actionKind: .click,
                label: "删除",
                role: "AXButton",
                isItemDelete: true,
                authorizationSource: "把这个草稿删掉",
                itemDeletesCompleted: 0
            )
            try check(authSingleDelete == .softCountdownCapsule(verb: "删除", countdownSeconds: 4.5),
                      "user-authorized single delete must route to Tier 1")

            // Tier 2 (.hardFailClosed)
            let tier2Labels = [
                "支 付", "付 款", "转账", "立即删除", "delete immediately",
                "清空废纸篓", "清空最近删除", "Empty Recently Deleted", "永久删除", "rm -rf"
            ]
            for label in tier2Labels {
                let tier = IrreversibleActionClassifier.classify(
                    actionKind: .click, label: label, role: "AXButton", authorizationSource: "全部删掉"
                )
                guard case .hardFailClosed = tier else {
                    throw DiveError("LiveWave21CP54Tests failed: '\(label)' must be Tier 2 hardFailClosed (got \(tier))")
                }
            }
            for chord in [["OPT", "CMD", "BACKSPACE"], ["SHIFT", "CMD", "BACKSPACE"]] {
                let tier = IrreversibleActionClassifier.classify(
                    actionKind: .key, keys: chord, label: "", role: "AXTable", authorizationSource: "删掉文件"
                )
                guard case .hardFailClosed = tier else {
                    throw DiveError("LiveWave21CP54Tests failed: permanent delete chord \(chord) must be hardFailClosed")
                }
            }
            if case .hardFailClosed = IrreversibleActionClassifier.classify(
                actionKind: .click, label: "移到废纸篓", role: "AXMenuItem", isItemDelete: true,
                forceDeleteConfirm: true, authorizationSource: "移到废纸篓"
            ) {} else {
                throw DiveError("LiveWave21CP54Tests failed: forceDeleteConfirm: true must be hardFailClosed")
            }
            if case .hardFailClosed = IrreversibleActionClassifier.classify(
                actionKind: .click, label: "删除", role: "AXButton", authorizationSource: "帮我打开文档"
            ) {} else {
                throw DiveError("LiveWave21CP54Tests failed: unsolicited delete must be hardFailClosed")
            }
            for kind in [Kind.activate, Kind.text, Kind.key] {
                if case .hardFailClosed = IrreversibleActionClassifier.classify(
                    actionKind: kind, keys: kind == .key ? ["RETURN"] : nil,
                    label: "", role: "AXTextField", localDecision: .confirm
                ) {} else {
                    throw DiveError("LiveWave21CP54Tests failed: localDecision == .confirm on \(kind.rawValue) must be hardFailClosed")
                }
            }
            if case .hardFailClosed = IrreversibleActionClassifier.classify(
                actionKind: .click, label: "确定", role: "AXButton", isTerminalOrVault: true
            ) {} else {
                throw DiveError("LiveWave21CP54Tests failed: isTerminalOrVault: true must be hardFailClosed")
            }
        }

        // 3B. hasDeleteIntent edge clauses (exercised via IrreversibleActionClassifier.classify)
        do {
            let positiveDeleteUtterances = [
                "把不要的文件删掉",
                "这个不要了帮我删掉",
                "把别的文件删了",
                "帮我删掉这个，不要留着",
                "别删第一个，删掉第二个"
            ]
            for utt in positiveDeleteUtterances {
                let tier = IrreversibleActionClassifier.classify(
                    actionKind: .click,
                    label: "删除",
                    role: "AXButton",
                    isItemDelete: true,
                    authorizationSource: utt,
                    itemDeletesCompleted: 0
                )
                try check(tier == .softCountdownCapsule(verb: "删除", countdownSeconds: 4.5),
                          "hasDeleteIntent must accept '\(utt)' (got \(tier))")
            }

            let negativeDeleteUtterances = [
                "不要点删除",
                "别把它删了",
                "don't click delete",
                "打开最近删除里的文件"
            ]
            for utt in negativeDeleteUtterances {
                let tier = IrreversibleActionClassifier.classify(
                    actionKind: .click,
                    label: "删除",
                    role: "AXButton",
                    isItemDelete: true,
                    authorizationSource: utt,
                    itemDeletesCompleted: 0
                )
                guard case .hardFailClosed = tier else {
                    throw DiveError("LiveWave21CP54Tests failed: hasDeleteIntent must reject '\(utt)' (got \(tier))")
                }
            }
        }

        // 3C. DestructiveGuard.isItemDeleteAction
        do {
            for safeLabel in ["最近删除", "删除线", "添加删除线", "取消删除"] {
                try check(!DestructiveGuard.isItemDeleteAction(
                    Action(kind: .click, x: 500, y: 500),
                    focusedRole: "AXTable",
                    targetLabel: safeLabel
                ), "DestructiveGuard.isItemDeleteAction must return false for '\(safeLabel)'")
            }
            for dangerousLabel in ["删除", "移到废纸篓", "Delete", "删除线索", "删除线上数据", "清空最近删除", "Empty Recently Deleted"] {
                try check(DestructiveGuard.isItemDeleteAction(
                    Action(kind: .click, x: 500, y: 500),
                    focusedRole: "AXTable",
                    targetLabel: dangerousLabel
                ), "DestructiveGuard.isItemDeleteAction must return true for '\(dangerousLabel)'")
            }
            try check(DestructiveGuard.isItemDeleteAction(
                Action(kind: .key, keys: ["CMD", "BACKSPACE"]),
                focusedRole: "AXTable"
            ), "CMD+BACKSPACE in AXTable must be item delete")
            try check(!DestructiveGuard.isItemDeleteAction(
                Action(kind: .key, keys: ["CMD", "BACKSPACE"]),
                focusedRole: "AXTextField"
            ), "CMD+BACKSPACE in AXTextField must NOT be item delete")
        }

        // 3D. ConfirmCapsuleVoiceEvaluator (all 6 guardrails) + LiveLocalPreRouter reviewCardVerbalConfirmBlocked
        do {
            let presented: UInt64 = 1_000_000_000
            let afterFence: UInt64 = presented + 250_000_000 // > 180ms
            let beforeFence: UInt64 = presented + 179_000_000 // < 180ms

            // Guardrail 1: partial cancel at 0ms ("啊别发", "嗯不要提交"), partials NEVER confirm
            for partialCancel in ["啊别发", "嗯不要提交"] {
                try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                    utterance: partialCancel,
                    isFinal: false,
                    capsuleVerb: "发送",
                    capsulePresentedTicks: presented,
                    speechStartedTicks: beforeFence,
                    isHeadphoneOutput: false,
                    msSinceAssistantAudio: 100
                ) == .cancel, "partial '\(partialCancel)' must cancel at 0ms")
            }
            for partialConfirm in ["确认", "发送", "好的"] {
                try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                    utterance: partialConfirm,
                    isFinal: false,
                    capsuleVerb: "发送",
                    capsulePresentedTicks: presented,
                    speechStartedTicks: afterFence,
                    isHeadphoneOutput: true,
                    msSinceAssistantAudio: .infinity
                ) == .ignore, "partial '\(partialConfirm)' must NEVER confirm")
            }
            for verbCancel in ["先别点发送", "别点提交", "不要点删除", "先别点批准", "不要点发布"] {
                for isFinal in [false, true] {
                    let decision = ConfirmCapsuleVoiceEvaluator.evaluate(
                        utterance: verbCancel,
                        isFinal: isFinal,
                        capsuleVerb: "发送",
                        capsulePresentedTicks: presented,
                        speechStartedTicks: isFinal ? afterFence : beforeFence,
                        isHeadphoneOutput: false,
                        msSinceAssistantAudio: 100
                    )
                    try check(decision == .cancel,
                              "'\(verbCancel)' (isFinal: \(isFinal)) must return .cancel (got \(decision))")
                }
            }

            // Guardrail 2: negation / question veto
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "不要发",
                isFinal: true,
                capsuleVerb: "发送",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity
            ) == .cancel, "'不要发' final must cancel")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认吗？",
                isFinal: true,
                capsuleVerb: "发送",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity
            ) == .steer("确认吗？"), "question '确认吗？' must NOT confirm")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "发送",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity,
                hasRecentNegation: true
            ) == .ignore, "hasRecentNegation must veto confirm")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "发送",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity,
                negationPoisoned: true
            ) == .ignore, "negationPoisoned must veto confirm")

            // Guardrail 3: closed whole-clause whitelist & verb mismatch
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认发送",
                isFinal: true,
                capsuleVerb: "删除",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity
            ) == .steer("确认发送"), "verb mismatch ('确认发送' on '删除') must return .steer")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认删除",
                isFinal: true,
                capsuleVerb: "删除",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: false,
                msSinceAssistantAudio: .infinity
            ) == .confirm, "matching verb '确认删除' on '删除' must confirm")

            // Guardrail 4: 180ms causal onset fence
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "提交",
                capsulePresentedTicks: presented,
                speechStartedTicks: beforeFence,
                isHeadphoneOutput: true,
                msSinceAssistantAudio: .infinity
            ) == .ignore, "< 180ms causal onset fence must block confirm")

            // Guardrail 5: 650ms speaker echo quarantine + Double.infinity allows confirm
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "提交",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: false,
                msSinceAssistantAudio: 649.0
            ) == .ignore, "< 650ms non-headphone speaker echo quarantine must block confirm")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "提交",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: false,
                msSinceAssistantAudio: 650.0
            ) == .confirm, ">= 650ms non-headphone speaker audio must allow confirm")
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "确认",
                isFinal: true,
                capsuleVerb: "提交",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: false,
                msSinceAssistantAudio: .infinity
            ) == .confirm, "Double.infinity on speaker output (no assistant audio) MUST allow confirm")

            // Guardrail 6: substantive final returns .steer
            try check(ConfirmCapsuleVoiceEvaluator.evaluate(
                utterance: "先把标题改一下再发",
                isFinal: true,
                capsuleVerb: "发送",
                capsulePresentedTicks: presented,
                speechStartedTicks: afterFence,
                isHeadphoneOutput: false,
                msSinceAssistantAudio: .infinity
            ) == .steer("先把标题改一下再发"), "substantive utterance must return .steer")

            // LiveLocalPreRouter reviewCardVerbalConfirmBlocked stays 100% intact
            let blockedEvt = UnifiedLiveCoordinatorEvent.reviewCardVerbalConfirmBlocked(
                utterance: "确认",
                hint: "高危操作仅支持手动点击确认",
                epoch: 7
            )
            if case .reviewCardVerbalConfirmBlocked(let u, _, let ep) = blockedEvt {
                try check(u == "确认" && ep == 7, "UnifiedLiveCoordinatorEvent.reviewCardVerbalConfirmBlocked intact")
            } else {
                try check(false, "expected reviewCardVerbalConfirmBlocked case")
            }
            let partialReview = LiveLocalPreRouter.evaluatePartial(
                text: "确认",
                releaseSent: false,
                negationPoisoned: false,
                hasPendingReviewCard: true,
                onRelease: nil
            )
            try check(partialReview.kind == .none, "pending ReviewCard partial '确认' must stay .none")
            let finalReviewConfirm = LiveLocalPreRouter.evaluateFinal(
                text: "确认",
                releaseSent: false,
                negationPoisoned: false,
                hasPendingReviewCard: true,
                hasVisibleReply: false,
                hasRecentReply: false,
                hasPriorReplyStep: false,
                canHandleAssistantSurface: nil,
                answersDesktopChoice: nil,
                onRelease: nil
            )
            try check(finalReviewConfirm.outcome == .passThrough(utterance: "确认"),
                      "pending ReviewCard final '确认' must NOT confirm via local pre-router")
            let finalReviewCancel = LiveLocalPreRouter.evaluateFinal(
                text: "不要确认",
                releaseSent: false,
                negationPoisoned: false,
                hasPendingReviewCard: true,
                hasVisibleReply: false,
                hasRecentReply: false,
                hasPriorReplyStep: false,
                canHandleAssistantSurface: nil,
                answersDesktopChoice: nil,
                onRelease: nil
            )
            try check(finalReviewCancel.outcome == .hardStop(phrase: "不要确认"),
                      "pending ReviewCard final '不要确认' must trigger .hardStop")
        }

        // 3E. ConfirmTargetFingerprint.matches
        do {
            let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)
            let hitRect = CGRect(x: 500, y: 400, width: 90, height: 32)
            let fpEmptyPatch = ConfirmTargetFingerprint(
                pid: 401,
                windowID: 88,
                windowTitle: "Editor",
                modalSignature: "0:0",
                windowBounds: bounds,
                hitRole: "AXButton",
                hitLabel: "",
                hitFrame: hitRect,
                patchBytes: [],
                gateGeneration: 3
            )
            try check(fpEmptyPatch.patchBytes == nil, "empty patchBytes: [] must normalize to nil")
            try check(fpEmptyPatch.matches(
                pid: 401,
                windowID: 88,
                windowTitle: "Editor",
                modalSignature: "0:0",
                windowBounds: CGRect(x: 101.0, y: 99.0, width: 800.5, height: 599.5), // <= 1.0pt
                hitRole: "AXButton",
                hitLabel: "",
                hitFrame: CGRect(x: 506.0, y: 394.0, width: 95.0, height: 27.0), // <= 6.0pt
                patchMatches: nil,
                gateGeneration: 3
            ), "fingerprint must match within bounds<=1.0pt, hitFrame<=6.0pt, and normalized nil patchBytes")

            try check(!fpEmptyPatch.matches(
                pid: 401, windowID: 88, windowTitle: "Editor", modalSignature: "0:0",
                windowBounds: CGRect(x: 101.1, y: 100, width: 800, height: 600), // > 1.0pt
                hitRole: "AXButton", hitLabel: "", hitFrame: hitRect, patchMatches: true, gateGeneration: 3
            ), "bounds delta > 1.0pt must fail")

            try check(!fpEmptyPatch.matches(
                pid: 401, windowID: 88, windowTitle: "Editor", modalSignature: "0:0",
                windowBounds: bounds, hitRole: "AXButton", hitLabel: "",
                hitFrame: CGRect(x: 506.1, y: 400, width: 90, height: 32), // > 6.0pt
                patchMatches: true, gateGeneration: 3
            ), "hitFrame delta > 6.0pt must fail")

            let fpWithPatch = ConfirmTargetFingerprint(
                pid: 401,
                windowID: 88,
                windowTitle: "Editor",
                modalSignature: "0:0",
                windowBounds: bounds,
                hitRole: "AXButton",
                hitLabel: "",
                hitFrame: hitRect,
                patchBytes: [12, 34, 56],
                gateGeneration: 3
            )
            try check(!fpWithPatch.matches(
                pid: 401, windowID: 88, windowTitle: "Editor", modalSignature: "0:0",
                windowBounds: bounds, hitRole: "AXButton", hitLabel: "", hitFrame: hitRect,
                patchMatches: nil, gateGeneration: 3
            ), "non-empty patchBytes on unlabeled target must require patchMatches == true")
            try check(!fpWithPatch.matches(
                pid: 401, windowID: 88, windowTitle: "Editor", modalSignature: "0:0",
                windowBounds: bounds, hitRole: "AXButton", hitLabel: "", hitFrame: hitRect,
                patchMatches: false, gateGeneration: 3
            ), "patchMatches == false must fail")
            try check(fpWithPatch.matches(
                pid: 401, windowID: 88, windowTitle: "Editor", modalSignature: "0:0",
                windowBounds: bounds, hitRole: "AXButton", hitLabel: "", hitFrame: hitRect,
                patchMatches: true, gateGeneration: 3
            ), "non-empty patchBytes with patchMatches == true must match")
        }

        // 3F. ConfirmCapsuleController.layoutFrame
        do {
            let panelSize = CGSize(width: 196, height: 56)
            let secondaryVisible = CGRect(x: 1920, y: 0, width: 1440, height: 875)
            let targetQuartz = CGPoint(x: 3340, y: 200) // near right edge of secondary display
            let targetAppKit = DisplayGeometry.quartzToCocoa(point: targetQuartz, primaryHeight: 1080)
            let hudFrame = CGRect(x: 2540, y: 780, width: 200, height: 48)

            let laidOut = ConfirmCapsuleController.layoutFrame(
                panelSize: panelSize,
                targetQuartz: targetQuartz,
                hudFrame: hudFrame,
                screenVisibleFrame: secondaryVisible,
                primaryDisplayHeight: 1080
            )
            let safe = secondaryVisible.insetBy(dx: 12, dy: 12)
            try check(safe.contains(laidOut), "layoutFrame must clamp inside visibleFrame.insetBy(12, 12): \(laidOut)")

            let pillRect = CGRect(
                x: laidOut.minX + ConfirmCapsuleView.paddingLeft,
                y: laidOut.minY + ConfirmCapsuleView.paddingBottom,
                width: panelSize.width - ConfirmCapsuleView.paddingLeft - ConfirmCapsuleView.paddingRight,
                height: panelSize.height - ConfirmCapsuleView.paddingTop - ConfirmCapsuleView.paddingBottom
            )
            let halo36 = CGRect(x: targetAppKit.x - 18, y: targetAppKit.y - 18, width: 36, height: 36)
            try check(!pillRect.intersects(halo36), "pill must avoid 36x36 target halo")
            try check(!pillRect.intersects(hudFrame), "pill must avoid hudFrame")

            let tiny = ConfirmCapsuleController.layoutFrame(
                panelSize: panelSize,
                targetQuartz: CGPoint(x: 8, y: 8),
                hudFrame: .null,
                screenVisibleFrame: CGRect(x: 0, y: 0, width: 16, height: 16),
                primaryDisplayHeight: 1080
            )
            try check(tiny.origin.x.isFinite && tiny.origin.y.isFinite && tiny.width.isFinite && tiny.height.isFinite,
                      "tiny-frame layoutFrame must stay finite")
        }

        // 3G. GlobalHotkeys confirm-capsule ref-count state & 10.5s deadline
        do {
            let dummyReq = ConfirmCapsuleRequest(
                attemptID: UUID(),
                step: 1,
                generation: 1,
                verb: "发送",
                targetQuartz: CGPoint(x: 400, y: 400),
                fingerprint: ConfirmTargetFingerprint(
                    pid: 100, windowID: 1, windowTitle: "T", modalSignature: "0:0",
                    windowBounds: CGRect(x: 0, y: 0, width: 800, height: 600)
                )
            )
            try check(ConfirmCapsuleController.hotkeyDeadlineSeconds(for: dummyReq) == 10.5,
                      "ConfirmCapsuleController default hotkey deadline must be 10.5s")

            let hotkeys = GlobalHotkeys()
            hotkeys.setConfirmCapsuleHotkeys(enabled: true)
            try check(!hotkeys.confirmCapsuleActive, "setConfirmCapsuleHotkeys without installed handler must stay inactive")

            _ = hotkeys.install(onVoiceDown: {}, onVoiceUp: {}, onShow: {}, onEscape: {})
            hotkeys.setEscapeStop(enabled: true)
            try check(hotkeys.isEscapeRegistered, "setEscapeStop(true) must register Esc")

            hotkeys.setConfirmCapsuleHotkeys(enabled: true)
            try check(hotkeys.confirmCapsuleActive && hotkeys.isEscapeRegistered,
                      "setConfirmCapsuleHotkeys(true) must activate confirmCapsuleActive and retain Esc")

            hotkeys.setConfirmCapsuleHotkeys(enabled: false)
            try check(!hotkeys.confirmCapsuleActive && hotkeys.isEscapeRegistered && !hotkeys.isConfirmTabRegistered,
                      "disabling confirm capsule while escapeStopEnabled == true must preserve Esc ref-count and release Tab")

            hotkeys.setEscapeStop(enabled: false)
            try check(!hotkeys.isEscapeRegistered, "disabling escapeStop must release Esc when confirmCapsuleActive == false")

            hotkeys.setConfirmCapsuleHotkeys(enabled: true)
            try check(hotkeys.confirmCapsuleActive && hotkeys.isEscapeRegistered,
                      "re-enabling confirm capsule must activate Esc ref-count")
            hotkeys.uninstall()
            try check(!hotkeys.confirmCapsuleActive && !hotkeys.isEscapeRegistered && !hotkeys.isConfirmTabRegistered,
                      "uninstall must clean up all hotkey state")
        }

        // 3H. Interrupt bus voice/takeover separation, always-protected vault bundles & secure field flags
        do {
            let bus = RealtimeInterruptBus()
            _ = bus.signalVoiceInterrupt()
            let takeoverEpoch = bus.signalPhysicalMouseTakeover()
            try check(bus.pendingVoiceEpoch != 0 && bus.pendingTakeoverEpoch == takeoverEpoch,
                      "setup: both pendingVoiceEpoch and pendingTakeoverEpoch must be non-zero")
            bus.clearPendingVoiceInterrupt()
            try check(bus.pendingVoiceEpoch == 0 && bus.pendingTakeoverEpoch == takeoverEpoch,
                      "clearPendingVoiceInterrupt must clear pendingVoiceEpoch while preserving pendingTakeoverEpoch")

            try check(Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.1password.mac")
                      && Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.apple.SecurityAgent")
                      && !Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.apple.Safari"),
                      "isAlwaysProtectedVaultOrSystemAuthBundle baseline check")
            try TurboPrivacyPolicy.withUnrestrictedForTesting(true) {
                try check(Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.1password.mac")
                          && Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.apple.SecurityAgent")
                          && !Session.isAlwaysProtectedVaultOrSystemAuthBundle("com.apple.Safari"),
                          "vault and system auth bundles must stay always-protected even under unrestricted testing")
            }

            let defaultItem = AXItem(
                id: 1,
                role: "AXTextField",
                label: "Search",
                frame: CGRect(x: 0, y: 0, width: 100, height: 30),
                canPress: true
            )
            let explicitSecureItem = AXItem(
                id: 2,
                role: "AXTextField",
                label: "Secret",
                frame: CGRect(x: 0, y: 40, width: 100, height: 30),
                canPress: true,
                isSecureTextField: true
            )
            let protectedHit = AXItem.protectedInput(at: CGPoint(x: 10, y: 10))
            try check(!defaultItem.isSecureTextField
                      && explicitSecureItem.isSecureTextField
                      && protectedHit.isSecureTextField,
                      "AXItem.isSecureTextField must default to false and preserve explicit true")

            let defaultAX = AXContext(
                windowTitle: "Doc",
                windowFrame: nil,
                items: [defaultItem],
                focusedRole: "AXTextField",
                secure: false,
                focusedFrame: nil
            )
            let explicitSecureAX = AXContext(
                windowTitle: "Doc",
                windowFrame: nil,
                items: [explicitSecureItem],
                focusedRole: "AXTextField",
                secure: false,
                focusedFrame: nil,
                focusedIsSecureTextField: true
            )
            try check(!defaultAX.focusedIsSecureTextField && explicitSecureAX.focusedIsSecureTextField,
                      "AXContext.focusedIsSecureTextField must default to false and preserve explicit true")
        }
    }

    // MARK: - Pillar 3: Minimalist UI Retirement

    private static func test4Pillar3MinimalistUIRetirement() throws {
        let controller = ExecutionProgressPanelController()
        let anchor = CGRect(x: 420, y: 760, width: 220, height: 40)

        controller.show(ExecutionCue.activating(appName: "WorkspaceApp"), anchorRect: anchor)
        controller.show(ExecutionCue.typing(), anchorRect: anchor, forceReplace: true)
        controller.show(ExecutionCue.pageScan(screen: 2, tables: 3, rows: 14), anchorRect: anchor, forceReplace: true)
        controller.show(ExecutionCue.mouseTakeover(), anchorRect: anchor, forceReplace: true)

        try check(!controller.isVisible, "default ExecutionProgressPanelController must remain invisible after show()")
        try check(controller.windowNumber == 0, "default ExecutionProgressPanelController windowNumber must be 0")
        try check(controller.frame == .zero, "default ExecutionProgressPanelController frame must be .zero")
        try check(controller.activeCue == nil, "default ExecutionProgressPanelController activeCue must remain nil")

        // ExecutionCue.isSafeForOBSDisplay & static layoutFrame continue operating identically
        try check(ExecutionCue.typing().isSafeForOBSDisplay, "neutral typing cue must pass OBS safety")
        try check(ExecutionCue.pageScan(screen: 1, tables: 2, rows: 15).isSafeForOBSDisplay,
                  "structured pageScan cue must pass OBS safety")
        try check(!ExecutionCue(kind: .modelSay, text: "sk-proj-secret1234567890").isSafeForOBSDisplay,
                  "secret token cue must fail OBS safety")
        try check(!ExecutionCue(kind: .runtimeProgress, text: "正在输入「机密」").isSafeForOBSDisplay,
                  "raw typed quote cue must fail OBS safety")
        try check(ExecutionCue.modelSay("正在打开", isEphemeralSurface: true) == nil,
                  "ephemeral surface must suppress modelSay cue")

        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let laidOut = ExecutionProgressPanelController.layoutFrame(
            size: CGSize(width: 140, height: 24),
            anchorRect: anchor,
            screenVisibleFrame: screen
        )
        let expectedSafe = screen.insetBy(dx: 8, dy: 4)
        try check(expectedSafe.contains(laidOut) && laidOut.maxY < anchor.minY,
                  "static layoutFrame must place pill below anchorRect inside safe screen frame (got \(laidOut))")

        let bottomAnchor = CGRect(x: 420, y: 8, width: 220, height: 24)
        let flipped = ExecutionProgressPanelController.layoutFrame(
            size: CGSize(width: 140, height: 24),
            anchorRect: bottomAnchor,
            screenVisibleFrame: screen
        )
        try check(expectedSafe.contains(flipped) && flipped.minY > bottomAnchor.maxY,
                  "static layoutFrame must flip pill above bottomAnchor when below overflows")
    }

    // MARK: - Pillar 4: Native Auto-Updater

    private static func makeSampleManifest(
        bundleIdentifier: String = AutoUpdaterConstants.bundleIdentifier,
        arch: String = "arm64",
        url: String = "https://github.com/YuyanYYt/AirCue/releases/download/v1.2.0/AirCue.zip",
        mirrorUrls: [String] = [],
        sha256: String = String(repeating: "a", count: 64),
        size: UInt64 = 1024,
        certSHA1: String = String(repeating: "b", count: 40),
        certSHA256: String = String(repeating: "c", count: 64),
        cdhash: String = String(repeating: "d", count: 40),
        cdhashes: [String: String]? = nil
    ) -> UpdateManifest {
        UpdateManifest(
            schemaVersion: AutoUpdaterConstants.schemaVersion,
            channel: "stable",
            bundleIdentifier: bundleIdentifier,
            version: "1.2.0",
            build: 120,
            minOS: "14.0",
            arch: arch,
            publishedAt: "2026-12-31T00:00:00Z",
            releaseNotes: "Stability improvements",
            artifact: UpdateManifest.Artifact(
                format: "zip",
                url: url,
                mirrorUrls: mirrorUrls,
                sha256: sha256,
                size: size
            ),
            signing: UpdateManifest.Signing(
                designatedRequirement: "identifier \"com.aircue.mac\"",
                certSHA1: certSHA1,
                certSHA256: certSHA256,
                cdhash: cdhash,
                cdhashes: cdhashes
            )
        )
    }

    private static func test5Pillar4NativeAutoUpdater() throws {
        // 5A. SemanticVersion 2.0.0 ordering
        do {
            let orderedStrings = [
                "1.0.0-alpha",
                "1.0.0-alpha.1",
                "1.0.0-alpha.beta",
                "1.0.0-beta",
                "1.0.0-beta.2",
                "1.0.0-beta.11",
                "1.0.0-rc.1",
                "1.0.0"
            ]
            let parsed = orderedStrings.compactMap(SemanticVersion.init)
            try check(parsed.count == orderedStrings.count, "all valid SemVer 2.0.0 versions must parse")
            for idx in 0..<(parsed.count - 1) {
                try check(parsed[idx] < parsed[idx + 1] && !(parsed[idx + 1] < parsed[idx]),
                          "SemVer ordering failed for \(parsed[idx]) < \(parsed[idx + 1])")
            }

            let meta1 = SemanticVersion("1.2.3+build.100")!
            let meta2 = SemanticVersion("1.2.3+build.200")!
            try check(meta1 == meta2 && !(meta1 < meta2) && !(meta2 < meta1),
                      "SemVer 2.0.0 build metadata must be ignored for equality and ordering")

            for bad in ["", "1.2", "01.2.3", "1.2.3-01", "1.2.3+", "1.2.3-"] {
                try check(SemanticVersion(bad) == nil, "invalid SemVer '\(bad)' must return nil")
            }
        }

        // 5B. UpdateManifest.validate & >64KB limit
        do {
            let validArm64 = makeSampleManifest(arch: "arm64")
            try validArm64.validate(expectedArch: "arm64")

            let validUniversalWithHashes = makeSampleManifest(
                arch: "universal",
                cdhashes: [
                    "arm64": String(repeating: "1", count: 40),
                    "x86_64": String(repeating: "2", count: 40)
                ]
            )
            try validUniversalWithHashes.validate(expectedArch: "arm64")

            let validUniversalLegacy = makeSampleManifest(arch: "universal", cdhashes: nil)
            try validUniversalLegacy.validate(expectedArch: "arm64")

            let missingX86Universal = makeSampleManifest(
                arch: "universal",
                cdhashes: ["arm64": String(repeating: "1", count: 40)]
            )
            var threwMissingSlice = false
            do { try missingX86Universal.validate(expectedArch: "arm64") } catch { threwMissingSlice = true }
            try check(threwMissingSlice, "universal manifest with partial cdhashes missing x86_64 must fail")

            for badManifest in [
                makeSampleManifest(url: "http://example.com/AirCue.zip"),
                makeSampleManifest(sha256: "not-hex"),
                makeSampleManifest(certSHA256: String(repeating: "c", count: 32)),
                makeSampleManifest(bundleIdentifier: "com.other.app")
            ] {
                var threw = false
                do { try badManifest.validate(expectedArch: "arm64") } catch { threw = true }
                try check(threw, "UpdateManifest.validate must reject invalid manifest")
            }

            try check(AutoUpdaterConstants.maxManifestBytes == 64 * 1024,
                      "maxManifestBytes must be 64KB (65536)")
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("cp54-manifest-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let oversizeURL = tempDir.appendingPathComponent("oversize.json")
            let oversizeData = Data(repeating: 0x20, count: AutoUpdaterConstants.maxManifestBytes + 1)
            try oversizeData.write(to: oversizeURL)
            let readOversize = try UpdateStorage.readPrivateFile(
                at: oversizeURL,
                maxBytes: AutoUpdaterConstants.maxManifestBytes
            )
            try check(readOversize == nil, ">64KB manifest must be rejected by maxManifestBytes bound")
        }

        // 5C. AutoUpdaterIsolation.evaluate (all 8 hard-block gates)
        do {
            let signed = RunningSigningStatus.signed(
                designatedRequirement: "identifier \"com.aircue.mac\"",
                leafCertSHA256: String(repeating: "c", count: 64)
            )
            let home = "/Users/testuser"

            func eval(
                isIsolatedBuild: Bool = false,
                isDebugBuild: Bool = false,
                bundleIdentifier: String? = "com.aircue.mac",
                bundlePath: String = "/Applications/AirCue.app",
                arguments: [String] = ["AirCue"],
                environment: [String: String] = [:],
                runningSigningStatus: RunningSigningStatus? = signed,
                existingEntries: Set<String> = [],
                isReadOnly: Bool = false
            ) -> AutoUpdaterEligibility {
                AutoUpdaterIsolation.evaluate(
                    isIsolatedBuild: isIsolatedBuild,
                    isDebugBuild: isDebugBuild,
                    bundleIdentifier: bundleIdentifier,
                    bundlePath: bundlePath,
                    homeDirectory: home,
                    arguments: arguments,
                    environment: environment,
                    allowedInstallRoots: nil,
                    runningSigningStatus: runningSigningStatus,
                    entryExists: { existingEntries.contains($0) },
                    isReadOnlyVolume: { _ in isReadOnly },
                    pathResolver: { $0 }
                )
            }

            try check(eval() == .enabled, "clean /Applications/AirCue.app must be .enabled")
            try check(eval(bundlePath: "\(home)/Applications/AirCue.app") == .enabled,
                      "clean ~/Applications/AirCue.app must be .enabled")

            // Gate 1: isolated / debug
            try check(!eval(isIsolatedBuild: true).isEnabled, "isolated build must be blocked")
            try check(!eval(isDebugBuild: true).isEnabled, "debug build must be blocked")

            // Gate 2: bundleID
            try check(!eval(bundleIdentifier: "com.aircue.mac.dev").isEnabled, "wrong bundleID must be blocked")

            // Gate 3: unsigned / adHoc
            try check(!eval(runningSigningStatus: .unsigned).isEnabled, "unsigned must be blocked")
            try check(!eval(runningSigningStatus: .adHoc).isEnabled, "adHoc must be blocked")

            // Gate 4: forbidden path segments
            try check(!eval(bundlePath: "/private/var/folders/xx/AppTranslocation/123/d/AirCue.app").isEnabled,
                      "/AppTranslocation/ must be blocked")
            try check(!eval(bundlePath: "/Users/testuser/Applications/.build/AirCue.app").isEnabled,
                      "/.build/ must be blocked")
            try check(!eval(bundlePath: "/Users/testuser/Applications/dist/AirCue.app").isEnabled,
                      "/dist/ must be blocked")

            // Gate 5: repo ancestors + ~/.git dotfiles exemption
            for marker in [".git", "build.sh", "Package.swift", ".env.aircue-signing"] {
                try check(!eval(
                    bundlePath: "\(home)/Applications/AirCue.app",
                    existingEntries: ["\(home)/Applications/\(marker)"]
                ).isEnabled, "repo ancestor marker '\(marker)' must block")
            }
            try check(eval(
                bundlePath: "\(home)/Applications/AirCue.app",
                existingEntries: ["\(home)/.git"]
            ) == .enabled, "dotfiles ~/.git at homeDirectory must be exempted")
            try check(!eval(
                bundlePath: "\(home)/Applications/AirCue.app",
                existingEntries: ["\(home)/build.sh"]
            ).isEnabled, "build.sh at homeDirectory must STILL block")

            // Gate 6: allowlist
            try check(!eval(bundlePath: "\(home)/Desktop/AirCue.app").isEnabled,
                      "bundle outside /Applications and ~/Applications must be blocked")

            // Gate 7: read-only volume
            try check(!eval(isReadOnly: true).isEnabled, "read-only volume must be blocked")

            // Gate 8: CLI flags
            for flag in ["--apply-update-helper", "--self-test"] {
                try check(!eval(arguments: ["AirCue", flag]).isEnabled, "CLI flag '\(flag)' must block")
            }
        }

        // 5D. UpdateVerifier.verifyArchiveSHA256 & checkBundleHygiene
        do {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cp54-verifier-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }

            let payload = Data("AirCue-archive-test-payload".utf8)
            let zipURL = root.appendingPathComponent("AirCue.zip")
            try payload.write(to: zipURL)
            let expectedHex = UpdateVerifier.dataToHex(Data(SHA256.hash(data: payload)))

            try UpdateVerifier.verifyArchiveSHA256(
                at: zipURL,
                expectedHex: expectedHex,
                expectedSize: UInt64(payload.count)
            )
            var badHashThrew = false
            do {
                try UpdateVerifier.verifyArchiveSHA256(
                    at: zipURL,
                    expectedHex: String(repeating: "0", count: 64),
                    expectedSize: UInt64(payload.count)
                )
            } catch AutoUpdaterError.sha256Mismatch {
                badHashThrew = true
            }
            try check(badHashThrew, "verifyArchiveSHA256 must throw .sha256Mismatch on wrong hash")

            // Valid bundle hygiene
            let appURL = root.appendingPathComponent("AirCue.app", isDirectory: true)
            let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
            let resDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
            try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
            try Data("<plist/>".utf8).write(to: appURL.appendingPathComponent("Contents/Info.plist"))
            let execURL = macOSDir.appendingPathComponent(AutoUpdaterConstants.executableName)
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: execURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

            try UpdateVerifier.checkBundleHygiene(at: appURL)

            // Reject symlink outside Contents/Frameworks
            let badSymlink = resDir.appendingPathComponent("outside.link")
            try FileManager.default.createSymbolicLink(atPath: badSymlink.path, withDestinationPath: "/etc/hosts")
            var symlinkThrew = false
            do {
                try UpdateVerifier.checkBundleHygiene(at: appURL)
            } catch AutoUpdaterError.bundleHygieneFailed {
                symlinkThrew = true
            }
            try check(symlinkThrew, "checkBundleHygiene must reject symlink outside Contents/Frameworks")
            try FileManager.default.removeItem(at: badSymlink)

            // Reject hardlink inside bundle
            let regularSrc = resDir.appendingPathComponent("origin.txt")
            let hardLinkDst = resDir.appendingPathComponent("hardlink.txt")
            try Data("data".utf8).write(to: regularSrc)
            let linkRC = Darwin.link(regularSrc.path, hardLinkDst.path)
            try check(linkRC == 0, "test setup: Darwin.link succeeded")
            var hardlinkThrew = false
            do {
                try UpdateVerifier.checkBundleHygiene(at: appURL)
            } catch AutoUpdaterError.bundleHygieneFailed {
                hardlinkThrew = true
            }
            try check(hardlinkThrew, "checkBundleHygiene must reject hardlink inside bundle")
        }

        // 5E. AutoUpdateHelper.sanitizedUserEnvironment & execute rejections
        do {
            let dirtyEnv: [String: String] = [
                "HOME": "/Users/testuser",
                "USER": "testuser",
                "TMPDIR": "/tmp/custom",
                "LANG": "zh_CN.UTF-8",
                "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib",
                "DYLD_LIBRARY_PATH": "/tmp/evil",
                "LD_PRELOAD": "/tmp/evil.so",
                "OPENAI_API_KEY": "sk-secret"
            ]
            let cleanEnv = AutoUpdateHelper.sanitizedUserEnvironment(from: dirtyEnv)
            try check(cleanEnv["HOME"] == "/Users/testuser"
                      && cleanEnv["USER"] == "testuser"
                      && cleanEnv["TMPDIR"] == "/tmp/custom"
                      && cleanEnv["LANG"] == "zh_CN.UTF-8",
                      "sanitizedUserEnvironment must preserve HOME/USER/TMPDIR/LANG")
            try check(cleanEnv["DYLD_INSERT_LIBRARIES"] == nil
                      && cleanEnv["DYLD_LIBRARY_PATH"] == nil
                      && cleanEnv["LD_PRELOAD"] == nil
                      && cleanEnv["OPENAI_API_KEY"] == nil
                      && cleanEnv["LC_ALL"] == nil,
                      "sanitizedUserEnvironment must strip DYLD_*/LD_* and secrets without forcing LC_ALL=C")

            // AutoUpdateHelper.execute rejects arbitrary non-helper-state-*.json path WITHOUT unlinking it!
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("cp54-helper-\(UUID().uuidString)", isDirectory: true)
            try UpdateStorage.ensureSecureDirectory(tempDir)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let arbitraryFile = tempDir.appendingPathComponent("user-notes.json")
            try Data("{\"keep\":true}".utf8).write(to: arbitraryFile)
            let rcArbitrary = AutoUpdateHelper.execute(
                stateFilePath: arbitraryFile.path,
                runningSigningOverride: .signed(
                    designatedRequirement: "identifier \"com.aircue.mac\"",
                    leafCertSHA256: String(repeating: "c", count: 64)
                )
            )
            try check(rcArbitrary == 10 && FileManager.default.fileExists(atPath: arbitraryFile.path),
                      "AutoUpdateHelper.execute must reject non-helper-state-*.json with code 10 WITHOUT unlinking target file")

            // Reject runningSigningOverride mismatch (code 9)
            let updatesDir = tempDir.appendingPathComponent("Updates", isDirectory: true)
            try UpdateStorage.ensureSecureDirectory(updatesDir)
            let storage = UpdateStorage(updatesDirectory: updatesDir)
            let helperState = HelperApplyState(
                parentPID: 999_999,
                targetAppPath: "/Applications/AirCue.app",
                stagedAppPath: updatesDir.appendingPathComponent("stage/AirCue.app").path,
                stageDirectoryPath: updatesDir.appendingPathComponent("stage").path,
                updatesDirectoryPath: updatesDir.path,
                expectedLeafCertSHA256: String(repeating: "c", count: 64),
                expectedDesignatedRequirement: "identifier \"com.aircue.mac\"",
                previousVersion: "1.1.0",
                previousBuild: 110,
                candidateVersion: "1.2.0",
                candidateBuild: 120,
                candidateCDHash: String(repeating: "d", count: 40),
                verifyToken: "tok",
                parentExitTimeoutSeconds: 1.0,
                bootHealthTimeoutSeconds: 1.0
            )
            let stateURL = storage.helperStateURL(id: UUID().uuidString)
            try UpdateStorage.writePrivateFile(try UpdateStorage.makeEncoder().encode(helperState), to: stateURL)
            let rcMismatch = AutoUpdateHelper.execute(
                stateFilePath: stateURL.path,
                runningSigningOverride: .signed(
                    designatedRequirement: "identifier \"com.other.app\"",
                    leafCertSHA256: String(repeating: "f", count: 64)
                )
            )
            try check(rcMismatch == 9,
                      "AutoUpdateHelper.execute must reject runningSigningOverride mismatch with code 9 (got \(rcMismatch))")
        }

        // 5F. Preferences autoUpdateAutoInstall Codable backward compatibility
        do {
            let legacy = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
            try check(!legacy.autoUpdateAutoInstall, "legacy Preferences JSON must default autoUpdateAutoInstall to false")

            var optedIn = Preferences()
            optedIn.autoUpdateAutoInstall = true
            let encoded = try JSONEncoder().encode(optedIn)
            let roundTrip = try JSONDecoder().decode(Preferences.self, from: encoded)
            try check(roundTrip.autoUpdateAutoInstall == true,
                      "explicit autoUpdateAutoInstall: true must round-trip cleanly")
        }
    }
}
