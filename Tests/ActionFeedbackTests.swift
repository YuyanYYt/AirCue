import AppKit
import CoreGraphics
import Foundation

@MainActor enum ActionFeedbackTests {
    static func run() async throws {
        try testTimerLikeClassification()
        try await testCalculatorSequenceVisualOnly()
        try await testAXReadoutAndRemoteControlFeedback()
        try await testDeadSpaceClicksStillTriggerStagnationGuard()
        try await testBackgroundVideoAndExternalAnimationsRejected()
        try await testCaretBlinkAndTickingTimerRejected()
        try await testDelayedRemoteUpdateAndExistingFeedbackRegression()
        print("PASS ActionFeedback remote display, calculator 101x50=5050, noise filtering and stagnation guard")
    }

    // MARK: - Synthetic Desktop / Calculator / Player Frame Builders

    private static let displayBounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private static let calcWindow = CGRect(x: 620, y: 260, width: 260, height: 420)
    private static let calcDisplayRect = CGRect(x: 636, y: 296, width: 228, height: 58)

    private static func drawString(_ text: String, in ctx: CGContext, rect: CGRect, canvasHeight: Int, fontSize: CGFloat, color: NSColor, rightAligned: Bool = true) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .regular),
            .foregroundColor: color
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
        let lineWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        let x = rightAligned ? max(rect.minX + 6, rect.maxX - lineWidth - 8) : (rect.minX + 8)
        let y = CGFloat(canvasHeight) - rect.maxY + max(4, (rect.height - fontSize) / 2)
        ctx.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, ctx)
    }

    /// Renders a full-desktop screenshot containing a Calculator-like window where keypad buttons
    /// sit 140..300pt below the top readout (outside Region.neighborhood's 85pt upward reach).
    private static func renderCalculatorDesktop(
        displayText: String,
        expressionText: String = "",
        externalAnimPhase: Int = 0,
        includeAXReadouts: Bool = false,
        includeAXButtons: Bool = true,
        clearButtonLabel: String = "AC",
        spinnerAngle: Int? = nil
    ) throws -> Observation {
        let w = 1280, h = 832
        let sx = CGFloat(w) / displayBounds.width
        let sy = CGFloat(h) / displayBounds.height
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw Failure.failed("cannot create calculator test context") }

        func fillQuartz(_ r: CGRect, _ gray: CGFloat) {
            ctx.setFillColor(CGColor(gray: gray, alpha: 1))
            let px = CGRect(
                x: r.minX * sx,
                y: CGFloat(h) - (r.maxY * sy),
                width: r.width * sx,
                height: r.height * sy
            )
            ctx.fill(px)
        }

        // Static desktop wallpaper + optional animated external window on the far left (outside calcWindow)
        fillQuartz(displayBounds, 0.16)
        if externalAnimPhase > 0 {
            let extBox = CGRect(x: 40, y: 120, width: 420, height: 320)
            fillQuartz(extBox, 0.12)
            let stripeX = 60 + CGFloat((externalAnimPhase * 73) % 280)
            fillQuartz(CGRect(x: stripeX, y: 150, width: 90, height: 240), 0.85)
        }

        // Calculator window shell
        fillQuartz(calcWindow, 0.13)
        // Display area at top
        fillQuartz(calcDisplayRect, 0.10)
        if !expressionText.isEmpty {
            let exprPx = CGRect(
                x: calcDisplayRect.minX * sx,
                y: (calcDisplayRect.minY - 18) * sy,
                width: calcDisplayRect.width * sx,
                height: 20 * sy
            )
            drawString(expressionText, in: ctx, rect: exprPx, canvasHeight: h, fontSize: 15, color: .lightGray)
        }
        let dispPx = CGRect(
            x: calcDisplayRect.minX * sx,
            y: calcDisplayRect.minY * sy,
            width: calcDisplayRect.width * sx,
            height: calcDisplayRect.height * sy
        )
        drawString(displayText, in: ctx, rect: dispPx, canvasHeight: h, fontSize: 34, color: .white)

        // Optional small continuously moving spinner inside window (for animation-noise testing)
        if let spinnerAngle {
            let dotX = calcWindow.minX + 24 + CGFloat((spinnerAngle * 14) % 48)
            fillQuartz(CGRect(x: dotX, y: calcWindow.minY + 18, width: 12, height: 12), 0.92)
        }

        // 5x4 Keypad buttons in lower half (130..310pt below display!)
        let cols = 4, rows = 5
        let padTop = calcWindow.minY + 130
        let cellW: CGFloat = 56, cellH: CGFloat = 52
        for r in 0..<rows {
            for c in 0..<cols {
                let bx = calcWindow.minX + 14 + CGFloat(c) * (cellW + 4)
                let by = padTop + CGFloat(r) * (cellH + 4)
                fillQuartz(CGRect(x: bx, y: by, width: cellW, height: cellH), c == 3 ? 0.55 : 0.28)
            }
        }

        guard let cg = ctx.makeImage() else { throw Failure.failed("failed to make calculator image") }
        var items = [AXItem]()
        if includeAXButtons {
            var nextID = 1
            for r in 0..<rows {
                for c in 0..<cols {
                    let bx = calcWindow.minX + 14 + CGFloat(c) * (cellW + 4)
                    let by = padTop + CGFloat(r) * (cellH + 4)
                    let label = (r == 0 && c == 0) ? clearButtonLabel : "K\(r)_\(c)"
                    items.append(AXItem(id: nextID, role: "AXButton", label: label,
                                        frame: CGRect(x: bx, y: by, width: cellW, height: cellH), canPress: true))
                    nextID += 1
                }
            }
        }
        var readouts = [AXReadout]()
        if includeAXReadouts {
            let width = min(calcDisplayRect.width, max(24, CGFloat(displayText.count) * 18))
            let rightAlignedRect = CGRect(x: calcDisplayRect.maxX - width, y: calcDisplayRect.minY, width: width, height: calcDisplayRect.height)
            readouts.append(AXReadout(role: "AXStaticText", frame: rightAlignedRect, text: displayText))
            if !expressionText.isEmpty {
                let exprRect = CGRect(x: calcDisplayRect.maxX - 90, y: calcDisplayRect.minY - 22, width: 90, height: 18)
                readouts.append(AXReadout(role: "AXStaticText", frame: exprRect, text: expressionText))
            }
        }
        let ax = AXContext(
            windowTitle: "计算器",
            windowFrame: calcWindow,
            items: items,
            focusedRole: "AXWindow",
            secure: false,
            focusedFrame: nil,
            readouts: readouts
        )
        return Observation(
            pid: 404,
            bundle: "example.calc.fixture",
            name: "测试计算器",
            windowID: 9001,
            bounds: displayBounds,
            ax: ax,
            picture: try Picture(cg),
            captured: Date(),
            isDesktop: true,
            windowBounds: calcWindow
        )
    }

    private static func calcButtonUnitPoint(row: Int, col: Int) -> (UInt16, UInt16) {
        let padTop = calcWindow.minY + 130
        let cellW: CGFloat = 56, cellH: CGFloat = 52
        let cx = calcWindow.minX + 14 + CGFloat(col) * (cellW + 4) + cellW / 2
        let cy = padTop + CGFloat(row) * (cellH + 4) + cellH / 2
        let ux = UInt16((cx / displayBounds.width * 1000).rounded())
        let uy = UInt16((cy / displayBounds.height * 1000).rounded())
        return (ux, uy)
    }

    // MARK: - 1. Timer Classification

    private static func testTimerLikeClassification() throws {
        let timers = ["01:23", "1:02:45", "12:34:56", "12:34", "12:34 PM", "下午 3:45", "-03:12", "01:23 / 04:56", "45s", "45秒", "01m 23s", "下午 3：45", "−01:23.456"]
        for t in timers {
            try check(AXReadout.looksLikeTimer(t), "expected timer-like: \(t)")
        }
        let nonTimers = ["0", "1", "10", "101", "101×", "101×5", "101×50", "5050", "-42", "3.14159", "1,234.56", "50%", "¥128.00", "2026-12-26", "已保存", "Error"]
        for s in nonTimers {
            try check(!AXReadout.looksLikeTimer(s), "must NOT classify normal value as timer: \(s)")
        }
    }

    // MARK: - 2. Calculator 1 -> 0 -> 1 -> x -> 5 -> 0 -> = = 5050 (Visual-only, zero AX readouts)

    private static func testCalculatorSequenceVisualOnly() async throws {
        let steps: [(row: Int, col: Int, nextDisplay: String, expr: String)] = [
            (3, 0, "1", ""),         // 1
            (4, 1, "10", ""),        // 0
            (3, 0, "101", ""),       // 1
            (1, 3, "101×", ""),      // ×
            (2, 1, "101×5", ""),     // 5
            (4, 1, "101×50", ""),    // 0
            (4, 3, "5050", "101×50") // =
        ]
        var current = try renderCalculatorDesktop(displayText: "0", includeAXReadouts: false)
        var guardState = ProgressGuard()

        for (idx, step) in steps.enumerated() {
            let (ux, uy) = calcButtonUnitPoint(row: step.row, col: step.col)
            let click = Action(kind: .click, x: ux, y: uy, count: 1, button: "left")
            try guardState.before(click, in: current)
            let updated = try renderCalculatorDesktop(
                displayText: step.nextDisplay,
                expressionText: step.expr,
                includeAXReadouts: false
            )
            var now = 0
            let fb = try await ActionFeedback.collect(
                before: current,
                action: click,
                settleMS: 260,
                practice: false,
                nowMS: { now },
                sleep: { ms in now += ms },
                observe: { updated }
            )
            try check(fb.changed && fb.evidence == .output && fb.samples == 2,
                      "step \(idx + 1) (\(step.nextDisplay)) must confirm settled distant readout as .output: got \(fb.route)")
            let accepted = try guardState.accept(fb, before: current, action: click)
            try check(accepted && guardState.ineffective == 0,
                      "ProgressGuard must reset ineffective count on step \(idx + 1)")
            current = fb.frame
        }

        // True zero-AX custom-rendered window (no AX buttons or readouts) also confirms via 160x120 tiled fallback as .output
        let zeroBefore = try renderCalculatorDesktop(displayText: "0", includeAXReadouts: false, includeAXButtons: false)
        let zeroAfter = try renderCalculatorDesktop(displayText: "1", includeAXReadouts: false, includeAXButtons: false)
        let (z1x, z1y) = calcButtonUnitPoint(row: 3, col: 0)
        var zeroNow = 0
        let fbZeroAX = try await ActionFeedback.collect(
            before: zeroBefore, action: Action(kind: .click, x: z1x, y: z1y, count: 1, button: "left"),
            settleMS: 260, practice: false,
            nowMS: { zeroNow }, sleep: { zeroNow += $0 }, observe: { zeroAfter }
        )
        try check(fbZeroAX.changed && fbZeroAX.evidence == .output && fbZeroAX.samples == 2,
                  "zero-AX custom-rendered window must confirm settled readout as .output: got \(fbZeroAX.route)")

        // Blank-space miss in a window exposing pressable AX buttons MUST fail closed even if a remote readout updates
        let blankBefore = try renderCalculatorDesktop(displayText: "0", includeAXReadouts: false, includeAXButtons: true)
        let blankAfter = try renderCalculatorDesktop(displayText: "1", includeAXReadouts: false, includeAXButtons: true)
        let blankX = UInt16(((calcWindow.minX + 4) / displayBounds.width * 1000).rounded())
        let blankY = UInt16(((calcWindow.minY + 112) / displayBounds.height * 1000).rounded())
        var blankNow = 0
        let fbBlank = try await ActionFeedback.collect(
            before: blankBefore, action: Action(kind: .click, x: blankX, y: blankY, count: 1, button: "left"),
            settleMS: 260, practice: false,
            nowMS: { blankNow }, sleep: { blankNow += $0 }, observe: { blankAfter }
        )
        try check(!fbBlank.changed,
                  "blank-space click in window with AX buttons must not credit remote .output: got \(fbBlank.route)")

        // Clicking the same digit twice in a row (e.g. "1" -> "11") must NOT be flagged as uselessRepeat
        let (u1x, u1y) = calcButtonUnitPoint(row: 3, col: 0)
        let click1 = Action(kind: .click, x: u1x, y: u1y, count: 1, button: "left")
        let before11 = try renderCalculatorDesktop(displayText: "1", includeAXReadouts: false)
        let after11 = try renderCalculatorDesktop(displayText: "11", includeAXReadouts: false)
        var repeatGuard = ProgressGuard()
        try repeatGuard.before(click1, in: before11)
        var now = 0
        let fb11 = try await ActionFeedback.collect(
            before: before11, action: click1, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: { after11 }
        )
        _ = try repeatGuard.accept(fb11, before: before11, action: click1)
        try check(!repeatGuard.uselessRepeat(click1, in: after11), "effective repeated digit click must not be blocked by uselessRepeat")
    }

    // MARK: - 3. AXReadout & Distant Stationary Control Label Feedback

    private static func testAXReadoutAndRemoteControlFeedback() async throws {
        let (u1x, u1y) = calcButtonUnitPoint(row: 3, col: 0)
        let click1 = Action(kind: .click, x: u1x, y: u1y, count: 1, button: "left")

        func collect(_ before: Observation, _ mid: Observation, _ after: Observation) async throws -> ActionFeedback {
            var now = 0, samples = 0
            return try await ActionFeedback.collect(
                before: before, action: click1, settleMS: 260, practice: false,
                nowMS: { now }, sleep: { now += $0 }, observe: { samples += 1; return samples == 1 ? mid : after }
            )
        }

        // 3a. Use an identical screenshot to isolate the right-aligned AX readout.

        let beforeAX = try renderCalculatorDesktop(displayText: "1", includeAXReadouts: true)
        func withReadouts(_ rows: [AXReadout]) -> Observation {
            var ax = beforeAX.ax
            ax.readouts = rows
            return Observation(pid: beforeAX.pid, bundle: beforeAX.bundle, name: beforeAX.name,
                               windowID: beforeAX.windowID, bounds: beforeAX.bounds, ax: ax,
                               picture: beforeAX.picture, captured: Date(), isDesktop: true, windowBounds: calcWindow)
        }
        let afterAX = withReadouts(try renderCalculatorDesktop(displayText: "10", includeAXReadouts: true).ax.readouts)
        let fbAX = try await collect(beforeAX, afterAX, afterAX)
        try check(fbAX.evidence == .output && fbAX.samples == 2, "stable AX change must confirm as .output on second sample")
        let transient = try await collect(beforeAX, afterAX, beforeAX)
        try check(!transient.changed, "transient readout must not count as progress")
        let missing = withReadouts([])
        let recovered = try await collect(missing, beforeAX, beforeAX)
        try check(!recovered.changed, "recovering a truncated AX scan must not count as progress")

        // 3b. A newly appearing expression needs corroborating visual evidence.
        let beforeExpr = try renderCalculatorDesktop(displayText: "5050", expressionText: "", includeAXReadouts: true)
        let afterExpr = try renderCalculatorDesktop(displayText: "5050", expressionText: "101×50", includeAXReadouts: true)
        let fbExpr = try await collect(beforeExpr, afterExpr, afterExpr)
        try check(fbExpr.changed && fbExpr.evidence == .output,
                  "newly appeared non-timer readout must report .output: got \(fbExpr.route)")

        // 3c. Distant stationary button label change (e.g. "AC" -> "C") while pressing a real button confirms .output
        let samePic = beforeAX.picture
        let digit1Frame = CGRect(x: calcWindow.minX + 14, y: calcWindow.minY + 130 + 3 * 56, width: 56, height: 52)
        let beforeAC = Observation(
            pid: 404, bundle: "example.calc.fixture", name: "测试", windowID: 9001, bounds: displayBounds,
            ax: AXContext(windowTitle: "计算器", windowFrame: calcWindow,
                          items: [
                              AXItem(id: 1, role: "AXButton", label: "AC", frame: CGRect(x: 634, y: 390, width: 56, height: 52), canPress: true),
                              AXItem(id: 2, role: "AXButton", label: "1", frame: digit1Frame, canPress: true)
                          ],
                          focusedRole: "AXWindow", secure: false, focusedFrame: nil),
            picture: samePic, captured: Date(), isDesktop: true, windowBounds: calcWindow
        )
        let afterC = Observation(
            pid: 404, bundle: "example.calc.fixture", name: "测试", windowID: 9001, bounds: displayBounds,
            ax: AXContext(windowTitle: "计算器", windowFrame: calcWindow,
                          items: [
                              AXItem(id: 1, role: "AXButton", label: "C", frame: CGRect(x: 634, y: 390, width: 56, height: 52), canPress: true),
                              AXItem(id: 2, role: "AXButton", label: "1", frame: digit1Frame, canPress: true)
                          ],
                          focusedRole: "AXWindow", secure: false, focusedFrame: nil),
            picture: samePic, captured: Date(), isDesktop: true, windowBounds: calcWindow
        )
        let fbAC = try await collect(beforeAC, afterC, afterC)
        try check(fbAC.changed && fbAC.evidence == .output,
                  "distant stationary button label AC->C must report .output: got \(fbAC.route)")

        // 3d. BFS truncation (readout missing in after without replacement) must NOT false-positive
        let fbTrunc = try await collect(beforeAX, missing, missing)
        try check(!fbTrunc.changed && fbTrunc.evidence == .unchanged,
                  "BFS readout truncation must not false-positive: got \(fbTrunc.route)")

        // 3e. Ticking timer in BOTH readouts & textRegions must be rejected even when pressing a real AXButton
        let timerBox = CGRect(x: calcDisplayRect.minX, y: calcDisplayRect.minY, width: 90, height: 32)
        func timerFrame(_ label: String) throws -> Observation {
            let base = try renderCalculatorDesktop(displayText: label, includeAXReadouts: false, includeAXButtons: true)
            var ax = base.ax
            ax.readouts = [AXReadout(role: "AXStaticText", frame: calcDisplayRect, text: label)]
            ax.textRegions = [calcDisplayRect, timerBox]
            return Observation(pid: base.pid, bundle: base.bundle, name: base.name, windowID: base.windowID,
                               bounds: base.bounds, ax: ax, picture: base.picture, captured: Date(),
                               isDesktop: true, windowBounds: calcWindow)
        }
        let tf0 = try timerFrame("01:23")
        let tf1 = try timerFrame("01:24")
        let fbTimerBtn = try await collect(tf0, tf1, tf1)
        try check(!fbTimerBtn.changed,
                  "1Hz timer inside textRegions+readouts must stay rejected even after pressing AXButton: got \(fbTimerBtn.route)")
    }

    // MARK: - 4. Dead-Space Clicks Still Pause After 5 Ineffective Attempts

    private static func testDeadSpaceClicksStillTriggerStagnationGuard() async throws {
        let staticFrame = try renderCalculatorDesktop(displayText: "101", includeAXReadouts: false)
        var guardState = ProgressGuard()
        var pausedOnFifth = false
        for i in 0..<5 {
            let (ux, uy) = calcButtonUnitPoint(row: i % 5, col: (i + 1) % 4)
            let click = Action(kind: .click, x: ux, y: uy, count: 1, button: "left")
            try guardState.before(click, in: staticFrame)
            var now = 0
            let fb = try await ActionFeedback.collect(
                before: staticFrame, action: click, settleMS: 260, practice: false,
                nowMS: { now }, sleep: { now += $0 }, observe: { staticFrame }
            )
            try check(!fb.changed && fb.evidence == .unchanged, "static dead click must report .unchanged: \(fb.route)")
            do {
                _ = try guardState.accept(fb, before: staticFrame, action: click)
            } catch let err as DiveError where err.message.contains("连续多步没有可见变化") {
                try check(i == 4, "stagnation guard fired too early")
                pausedOnFifth = true
            }
        }
        try check(pausedOnFifth, "5 consecutive ineffective clicks must still trigger stagnation pause guard")
    }

    // MARK: - 5. Continuous Video, Uniform Flash, External Window Motion & Spinners Rejected

    private static func renderVideoWindow(frameIndex: Int, uniformBrightness: CGFloat? = nil) throws -> Observation {
        let win = CGRect(x: 100, y: 80, width: 960, height: 640)
        let w = 960, h = 640
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw Failure.failed("video test context failed") }

        if let b = uniformBrightness {
            // Static top half (toolbar + header) with broad uniform brightness flash in lower 60% (>220pt below toolbar click)
            ctx.setFillColor(CGColor(gray: 0.19, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(CGColor(gray: b, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h - 260))
            ctx.setFillColor(CGColor(gray: 0.88, alpha: 1))
            ctx.fill(CGRect(x: 360, y: h - 56, width: 220, height: 34))
        } else {
            ctx.setFillColor(CGColor(gray: 0.14, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            // Top toolbar
            ctx.setFillColor(CGColor(gray: 0.22, alpha: 1))
            ctx.fill(CGRect(x: 0, y: h - 60, width: w, height: 60))
            // Playing video canvas in the middle/bottom with continuous frame-to-frame motion
            let videoRect = CGRect(x: 80, y: 80, width: 640, height: 420)
            ctx.setFillColor(CGColor(gray: 0.08, alpha: 1))
            ctx.fill(videoRect)
            for k in 0..<5 {
                let bx = 100 + ((frameIndex * 87 + k * 110) % 520)
                let by = 110 + ((frameIndex * 53 + k * 75) % 300)
                ctx.setFillColor(CGColor(gray: k % 2 == 0 ? 0.92 : 0.45, alpha: 1))
                ctx.fill(CGRect(x: bx, y: by, width: 96, height: 72))
            }
        }
        guard let cg = ctx.makeImage() else { throw Failure.failed("video image failed") }
        let ax = AXContext(windowTitle: "播放器", windowFrame: win, items: [], focusedRole: "", secure: false, focusedFrame: nil)
        return Observation(pid: 505, bundle: "example.player", name: "播放器", windowID: 777,
                           bounds: win, ax: ax, picture: try Picture(cg), captured: Date(),
                           isDesktop: false, windowBounds: win)
    }

    private static func testBackgroundVideoAndExternalAnimationsRejected() async throws {
        // 5a. Continuous video playback inside foreground window while clicking static top toolbar
        let v0 = try renderVideoWindow(frameIndex: 0)
        let vFrames = try (1...4).map { try renderVideoWindow(frameIndex: $0) }
        var sampleIdx = 0
        var now = 0
        let toolbarClick = Action(kind: .click, x: 120, y: 40, count: 1, button: "left")
        let fbVideo = try await ActionFeedback.collect(
            before: v0, action: toolbarClick, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 },
            observe: {
                let f = vFrames[min(sampleIdx, vFrames.count - 1)]
                sampleIdx += 1
                return f
            }
        )
        try check(!fbVideo.changed && fbVideo.evidence == .background,
                  "continuous video playback must remain .background: got \(fbVideo.route)")

        // 5b. Broad uniform background brightness flash rejected even if static after flash
        let light = try renderVideoWindow(frameIndex: 0, uniformBrightness: 0.9)
        let dark = try renderVideoWindow(frameIndex: 1, uniformBrightness: 0.1)
        let flashClick = Action(kind: .click, x: 472, y: 55)
        now = 0
        let fbFlash = try await ActionFeedback.collect(
            before: light, action: flashClick, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: { dark }
        )
        try check(!fbFlash.changed && fbFlash.evidence == .background,
                  "uniform broad background brightness flash must remain .background: got \(fbFlash.route)")

        // 5c. Motion in ANOTHER window on desktop outside foreground window bounds rejected
        let extBefore = try renderCalculatorDesktop(displayText: "101", externalAnimPhase: 1)
        let extMid = try renderCalculatorDesktop(displayText: "101", externalAnimPhase: 2)
        let extAfter = try renderCalculatorDesktop(displayText: "101", externalAnimPhase: 2)
        let (ux, uy) = calcButtonUnitPoint(row: 3, col: 0)
        var extStep = 0
        now = 0
        let fbExt = try await ActionFeedback.collect(
            before: extBefore, action: Action(kind: .click, x: ux, y: uy), settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 },
            observe: {
                extStep += 1
                return extStep == 1 ? extMid : extAfter
            }
        )
        try check(!fbExt.changed && fbExt.evidence == .background,
                  "changes outside foreground effectiveWindowBounds must never confirm click: got \(fbExt.route)")

        // 5d. Small continuously moving spinner inside foreground window rejected
        let spin0 = try renderCalculatorDesktop(displayText: "101", spinnerAngle: 0)
        let spin1 = try renderCalculatorDesktop(displayText: "101", spinnerAngle: 1)
        let spin2 = try renderCalculatorDesktop(displayText: "101", spinnerAngle: 2)
        let spin3 = try renderCalculatorDesktop(displayText: "101", spinnerAngle: 3)
        var spinStep = 0
        now = 0
        let fbSpin = try await ActionFeedback.collect(
            before: spin0, action: Action(kind: .click, x: ux, y: uy), settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 },
            observe: {
                spinStep += 1
                return spinStep == 1 ? spin1 : (spinStep == 2 ? spin2 : spin3)
            }
        )
        try check(!fbSpin.changed && fbSpin.evidence == .background,
                  "continuously moving spinner must remain .background: got \(fbSpin.route)")
    }

    // MARK: - 6. Blinking Caret & Ticking Playback Timer Rejected

    private static func renderEditorWithCaret(caretVisible: Bool, timerText: String? = nil) throws -> Observation {
        let win = CGRect(x: 120, y: 100, width: 640, height: 480)
        let editorRect = CGRect(x: 160, y: 160, width: 320, height: 34)
        let timerRect = CGRect(x: 560, y: 120, width: 120, height: 28)
        let w = 640, h = 480
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw Failure.failed("caret context failed") }

        ctx.setFillColor(CGColor(gray: 0.96, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Focused input box
        ctx.setFillColor(CGColor(gray: 1.0, alpha: 1))
        ctx.fill(CGRect(x: 40, y: h - 94, width: 320, height: 34))
        ctx.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
        ctx.stroke(CGRect(x: 40, y: h - 94, width: 320, height: 34))
        if caretVisible {
            ctx.setFillColor(CGColor(gray: 0.05, alpha: 1))
            ctx.fill(CGRect(x: 52, y: h - 86, width: 2, height: 18))
        }
        var readouts = [AXReadout]()
        if let timerText {
            let localTimer = CGRect(x: timerRect.minX - win.minX, y: timerRect.minY - win.minY, width: timerRect.width, height: timerRect.height)
            drawString(timerText, in: ctx, rect: localTimer, canvasHeight: h, fontSize: 18, color: .black)
            readouts.append(AXReadout(role: "AXStaticText", frame: timerRect, text: timerText))
        }
        guard let cg = ctx.makeImage() else { throw Failure.failed("caret image failed") }
        let ax = AXContext(
            windowTitle: "编辑器",
            windowFrame: win,
            items: [AXItem(id: 1, role: "AXTextField", label: "输入", frame: editorRect, canPress: false)],
            focusedRole: "AXTextField",
            secure: false,
            focusedFrame: editorRect,
            focusedIsEmpty: true,
            readouts: readouts
        )
        return Observation(pid: 606, bundle: "example.editor", name: "编辑器", windowID: 888,
                           bounds: win, ax: ax, picture: try Picture(cg), captured: Date(),
                           isDesktop: false, windowBounds: win)
    }

    private static func testCaretBlinkAndTickingTimerRejected() async throws {
        // 6a. Blinking caret inside unrelated focused editor when clicking dead area far below
        let caretOff = try renderEditorWithCaret(caretVisible: false)
        let caretOn = try renderEditorWithCaret(caretVisible: true)
        let deadClick = Action(kind: .click, x: 500, y: 820, count: 1, button: "left")
        var now = 0
        let fbCaret = try await ActionFeedback.collect(
            before: caretOff, action: deadClick, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: { caretOn }
        )
        try check(!fbCaret.changed, "blinking caret inside unrelated focused editor must not confirm dead click: got \(fbCaret.route)")

        // 6b. Ticking playback timer ("01:23" -> "01:24") in static audio player rejected by both AX & visual checks
        let tBefore = try renderEditorWithCaret(caretVisible: false, timerText: "01:23")
        let tAfter = try renderEditorWithCaret(caretVisible: false, timerText: "01:24")
        now = 0
        let fbTimer = try await ActionFeedback.collect(
            before: tBefore, action: deadClick, settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: { tAfter }
        )
        try check(!fbTimer.changed, "ticking playback timer 01:23->01:24 must not confirm dead click: got \(fbTimer.route)")
    }

    // MARK: - 7. Delayed Remote Update & Existing Feedback Mechanisms Unchanged

    private static func testDelayedRemoteUpdateAndExistingFeedbackRegression() async throws {
        // 7a. Distant UI update arriving after Sample 1 settles by Sample 3
        let before = try renderCalculatorDesktop(displayText: "101", includeAXReadouts: false)
        let after = try renderCalculatorDesktop(displayText: "101×5", includeAXReadouts: false)
        let (ux, uy) = calcButtonUnitPoint(row: 2, col: 1)
        var step = 0
        var now = 0
        let fbDelayed = try await ActionFeedback.collect(
            before: before, action: Action(kind: .click, x: ux, y: uy), settleMS: 260, practice: false,
            nowMS: { now }, sleep: { now += $0 },
            observe: {
                step += 1
                return step == 1 ? before : after
            }
        )
        try check(fbDelayed.changed && fbDelayed.evidence == .output && fbDelayed.samples == 3,
                  "delayed distant update must settle as .output on sample 3: got \(fbDelayed.route)")

        // 7b. Existing typing (.editor) and scrolling (.viewport) feedback intact
        let pBefore = try Practice(focused: true, draft: "").render()
        let pAfter = try Practice(focused: true, draft: "hello").render()
        let fbText = ActionFeedback.compare(before: pBefore, after: pAfter, action: Action(kind: .text, text: "hello"))
        try check(fbText.changed && fbText.evidence == .editor, "typing feedback must remain .editor: got \(fbText.route)")

        let scrollBefore = try renderVideoWindow(frameIndex: 0)
        let scrollAfter = try renderVideoWindow(frameIndex: 1)
        let fbScroll = ActionFeedback.compare(before: scrollBefore, after: scrollAfter, action: Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -300))
        try check(fbScroll.changed && fbScroll.evidence == .viewport, "scrolling feedback must remain .viewport: got \(fbScroll.route)")
    }
}
