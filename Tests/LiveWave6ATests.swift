import CoreGraphics
import Foundation

/// Wave 6A (Track A) offline regression suite:
/// 1. 4-tier `AXSurfaceCapability` classification (R0/R1/R2/R3), incomplete BFS & hydration guards, web `contenteditable`
/// 2. Strict R2 priority order (high-risk GPU terminals / RDP / VMs / password titles & strictMode -> `.confirmRequired`)
/// 3. 1:1 native Retina ROI `VisualCaretDetector` positive & negative controls + 1D divider clamping + local edit state
/// 4. One-Shot R2 license non-escalation, `windowBounds` binding & revocation (`CMD+F`/`ESC`/`TAB`/`RETURN`/scroll/out-of-band click)
/// 5. `ActionBatch` R2 ban, `ActionFeedback` `editorBand` echo isolation, `InputExecutor` newline rejection, `PlannerTurnMetadata` & sanitizer
/// 6. `R2DraftState`, independent `SendAttemptLedger` & cross-turn `OpaqueTaskContext` invalidation + 5-HID event checks
@MainActor enum LiveWave6ATests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave6ATests failed: \(msg)") }
    }

    private static let displayBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
    private static let windowRect = CGRect(x: 100, y: 80, width: 960, height: 640)

    // MARK: - Synthetic Native Pixel Canvas Helper

    private struct Canvas {
        let width: Int
        let height: Int
        var rgba: [UInt8]

        init(width: Int, height: Int, luma: UInt8) {
            self.width = width
            self.height = height
            self.rgba = [UInt8](repeating: 255, count: width * height * 4)
            fillRect(x: 0, y: 0, w: width, h: height, r: luma, g: luma, b: luma)
        }

        mutating func fillRect(x: Int, y: Int, w: Int, h: Int, r: UInt8, g: UInt8, b: UInt8) {
            let x0 = max(0, x)
            let y0 = max(0, y)
            let x1 = min(width, x + w)
            let y1 = min(height, y + h)
            guard x0 < x1, y0 < y1 else { return }
            for py in y0..<y1 {
                for px in x0..<x1 {
                    let idx = (py * width + px) * 4
                    rgba[idx] = r
                    rgba[idx + 1] = g
                    rgba[idx + 2] = b
                    rgba[idx + 3] = 255
                }
            }
        }

        mutating func fillRect(x: Int, y: Int, w: Int, h: Int, luma: UInt8) {
            fillRect(x: x, y: y, w: w, h: h, r: luma, g: luma, b: luma)
        }

        func makeImage() throws -> CGImage {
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
                throw DiveError("LiveWave6ATests failed to synthesize CGImage")
            }
            return cg
        }
    }

    private static func makeTexturedImage(width: Int = 320, height: Int = 200, baseLuma: UInt8 = 235) throws -> CGImage {
        var canvas = Canvas(width: width, height: height, luma: baseLuma)
        // Add structured sidebar + chat bubbles so WindowFrames.hasContent passes
        canvas.fillRect(x: 0, y: 0, w: 60, h: height, luma: 215)
        canvas.fillRect(x: 60, y: 0, w: 2, h: height, luma: 150)
        canvas.fillRect(x: 62, y: 130, w: width - 62, h: 2, luma: 150)
        canvas.fillRect(x: 80, y: 24, w: 120, h: 26, luma: 120)
        return try canvas.makeImage()
    }

    private static func makeObs(
        pid: pid_t = 700,
        bundle: String = "com.tencent.xinWeChat",
        name: String = "WeChat",
        windowID: CGWindowID = 2001,
        windowTitle: String = "微信",
        windowFrame: CGRect? = CGRect(x: 100, y: 80, width: 960, height: 640),
        focusedRole: String = "",
        focusedFrame: CGRect? = nil,
        focusedIsEditable: Bool? = nil,
        secure: Bool = false,
        items: [AXItem] = [],
        scrollAreas: [CGRect] = [],
        textRegions: [CGRect] = [],
        readouts: [AXReadout] = [],
        axReadable: Bool = true,
        axTraversalComplete: Bool = true,
        axFocusQueryClean: Bool = true,
        hasNonShellAXNode: Bool = false,
        focusedEditableAncestor: Bool = false,
        windowControlCount: Int = 3,
        limitedSharing: Bool = false,
        image: CGImage? = nil
    ) throws -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
            scrollAreas: scrollAreas,
            focusedIsEmpty: nil,
            focusedIsEditable: focusedIsEditable,
            textRegions: textRegions,
            readouts: readouts,
            axReadable: axReadable,
            axTraversalComplete: axTraversalComplete,
            axFocusQueryClean: axFocusQueryClean,
            hasNonShellAXNode: hasNonShellAXNode,
            focusedEditableAncestor: focusedEditableAncestor,
            windowControlCount: windowControlCount
        )
        let cg = try image ?? makeTexturedImage()
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: displayBounds,
            ax: ax,
            picture: try Picture(cg),
            captured: Date(),
            limitedSharing: limitedSharing,
            isDesktop: true,
            windowBounds: windowFrame
        )
    }

    static func run() async throws {
        try testFourTierSurfaceClassificationAndContentEditable()
        try testStrictR2PriorityOrderAndHighRiskEnvironments()
        try testVisualCaretDetectorPositiveAndNegativeControls()
        try testVisualCaretDetectorRound1Enhancements()
        try testOneShotLicenseLifecycleRevocationAndWindowBounds()
        try await testActionBatchActionFeedbackNewlineAndMetadata()
        try testR2DraftStateSendLedgerAndCrossTurnOpaqueContext()
        try testPlausibleR2SendClickBoundedFallbackAndEditorBounds()
        print("PASS LiveWave6ATests (4-tier AX classification, high-risk R2 priority, 1:1 Retina caret/divider/edit-state/iso-luminant/blink-OFF/header-fp, one-shot license, ActionBatch/ActionFeedback/Input/metadata/Realtime, R2DraftState/SendAttemptLedger/OpaqueTaskContext, isPlausibleR2SendClick/resolvedModelEditorBounds/windowScopedChange)")
    }

    // MARK: - 1. 4-Tier AXSurfaceCapability Classification & Web ContentEditable

    private static func testFourTierSurfaceClassificationAndContentEditable() throws {
        // 1a. Rich-AX positive focus MUST remain R1 & allowed even when BFS timed out (axTraversalComplete == false)
        // AND limitedSharing == true (complex webpage regression).
        let inputBox = CGRect(x: 260, y: 180, width: 320, height: 34)
        let complexWebObs = try makeObs(
            bundle: "com.google.Chrome",
            name: "Chrome",
            windowTitle: "Complex Web App",
            focusedRole: "AXTextField",
            focusedFrame: inputBox,
            focusedIsEditable: true,
            items: [AXItem(id: 1, role: "AXTextField", label: "Search", frame: inputBox, canPress: false)],
            axReadable: true,
            axTraversalComplete: false,
            axFocusQueryClean: true,
            hasNonShellAXNode: true,
            limitedSharing: true
        )
        try check(
            TextInputGate.classify(complexWebObs, secureEventInput: false) == .r1RichAX,
            "Rich-AX positive focus must classify as R1 even when axTraversalComplete == false and limitedSharing == true"
        )
        try check(
            TextInputGate.evaluate(text: "hello", in: complexWebObs, license: nil, secureEventInput: false) == .allow(.editableFocus, numericOnly: false),
            "Rich-AX positive focus must stay allowed even when BFS traversal was incomplete and limitedSharing == true"
        )

        // 1b. Incomplete BFS, dirty focus query, or active Electron hydration MUST NEVER enter R2!
        let incompleteBFS = try makeObs(
            focusedRole: "",
            axReadable: true,
            axTraversalComplete: false,
            axFocusQueryClean: true,
            hasNonShellAXNode: false,
            windowControlCount: 3
        )
        try check(
            TextInputGate.classify(incompleteBFS, secureEventInput: false) == .r1RichAX,
            "axTraversalComplete == false must NEVER classify as R2"
        )

        let dirtyFocus = try makeObs(
            focusedRole: "",
            axReadable: true,
            axTraversalComplete: true,
            axFocusQueryClean: false,
            hasNonShellAXNode: false,
            windowControlCount: 3
        )
        try check(
            TextInputGate.classify(dirtyFocus, secureEventInput: false) == .r1RichAX,
            "axFocusQueryClean == false must NEVER classify as R2"
        )

        let cleanZeroAX = try makeObs(
            focusedRole: "",
            axReadable: true,
            axTraversalComplete: true,
            axFocusQueryClean: true,
            hasNonShellAXNode: false,
            windowControlCount: 3
        )
        try check(
            TextInputGate.classify(cleanZeroAX, electronHydrating: true, secureEventInput: false) == .r1RichAX,
            "electronHydrating == true must NEVER classify as R2"
        )
        try check(
            TextInputGate.classify(cleanZeroAX, electronHydrating: false, secureEventInput: false) == .r2VerifiedOpaqueZeroAX,
            "Verified pure zero-AX WeChat-like window must classify cleanly as R2"
        )

        // R0 cases: axReadable == false, secure, windowFrame == nil, or focusProtectionClear == false
        let unreadableAX = try makeObs(focusedRole: "", axReadable: false)
        try check(
            TextInputGate.classify(unreadableAX, secureEventInput: false) == .r0ProtectedOrUnavailable,
            "axReadable == false must classify as R0"
        )
        try check(
            TextInputGate.classify(cleanZeroAX, focusProtectionClear: false, secureEventInput: false) == .r0ProtectedOrUnavailable,
            "focusProtectionClear == false must classify as R0"
        )
        // R3 hybrid web area
        let webAreaObs = try makeObs(bundle: "com.google.Chrome", focusedRole: "AXWebArea", hasNonShellAXNode: true)
        try check(
            TextInputGate.classify(webAreaObs, secureEventInput: false) == .r3HybridWebArea,
            "AXWebArea without editable focus must classify as R3"
        )

        // 1c. Unwrapped web contenteditable (`focusedEditableAncestor == true`) allowed in R1;
        // read-only AXTextField & Mail sidebar AXCell STILL denied!
        let contentEditableObs = try makeObs(
            bundle: "com.google.Chrome",
            focusedRole: "AXGroup",
            focusedFrame: CGRect(x: 300, y: 400, width: 420, height: 120),
            focusedIsEditable: nil,
            hasNonShellAXNode: true,
            focusedEditableAncestor: true
        )
        try check(
            TextInputGate.classify(contentEditableObs, secureEventInput: false) == .r1RichAX &&
            TextInputGate.isEditableFocus(in: contentEditableObs, secureEventInput: false) &&
            TextInputGate.evaluate(text: "draft", in: contentEditableObs, license: nil, secureEventInput: false) == .allow(.editableFocus, numericOnly: false),
            "Unwrapped web contenteditable (focusedEditableAncestor == true) must be allowed in R1"
        )

        let readOnlyTF = try makeObs(
            bundle: "com.apple.TextEdit",
            focusedRole: "AXTextField",
            focusedFrame: inputBox,
            focusedIsEditable: false,
            focusedEditableAncestor: false
        )
        try check(
            !TextInputGate.isEditableFocus(in: readOnlyTF, secureEventInput: false) &&
            TextInputGate.evaluate(text: "x", in: readOnlyTF, license: nil, secureEventInput: false) == .deny(.noVerifiedTextTarget),
            "Read-only AXTextField must still be denied"
        )

        let sidebarRect = CGRect(x: 120, y: 200, width: 180, height: 28)
        let mailCell = AXItem(id: 9, role: "AXCell", label: "收件箱, 12 封邮件", frame: sidebarRect, canPress: false)
        let mailSidebarObs = try makeObs(
            bundle: "com.apple.mail",
            focusedRole: "AXCell",
            focusedFrame: sidebarRect,
            focusedIsEditable: true,
            items: [mailCell],
            hasNonShellAXNode: true
        )
        try check(
            TextInputGate.evaluate(text: "x", in: mailSidebarObs, license: nil, secureEventInput: false) == .deny(.nonEditableCell),
            "Mail sidebar AXCell must remain denied"
        )

        // 1d. Honest R2 modelContext wording & custom opaqueInputHint across ALL 5 opaque shell roles
        for opaqueRole in ["AXWindow", "AXGroup", "AXUnknown", "AXApplication", ""] {
            let roleObs = try makeObs(
                focusedRole: opaqueRole,
                axReadable: true,
                axTraversalComplete: true,
                axFocusQueryClean: true,
                hasNonShellAXNode: false,
                windowControlCount: 3
            )
            let defaultCtx = roleObs.modelContext(coordinateSpace: .norm1000)
            try check(defaultCtx.contains("无系统控件焦点信息"),
                      "R2 default modelContext must report honest opaque zero-AX state for role '\(opaqueRole)'")
            let customHintCtx = roleObs.modelContext(coordinateSpace: .norm1000, opaqueInputHint: "自绘窗口：已检测到光标(\(opaqueRole))")
            try check(customHintCtx.contains("自绘窗口：已检测到光标(\(opaqueRole))"),
                      "R2 modelContext must forward custom opaqueInputHint for role '\(opaqueRole)'")
        }
    }

    // MARK: - 2. Strict R2 Priority Order & High-Risk Opaque Environments

    private static func testStrictR2PriorityOrderAndHighRiskEnvironments() throws {
        let band = CGRect(x: 340, y: 540, width: 620, height: 150)

        let highRiskCases: [(bundle: String, title: String, goal: String, label: String)] = [
            ("com.mitchellh.ghostty", "zsh", "输入 ls", "Ghostty terminal"),
            ("org.alacritty", "Alacritty", "输入 pwd", "Alacritty terminal"),
            ("com.microsoft.rdc.macos", "Prod Server", "输入文本", "Microsoft RDP"),
            ("com.realvnc.vncviewer", "Lab Host", "输入文本", "RealVNC"),
            ("com.parallels.desktop.console", "Windows 11", "输入文本", "Parallels VM"),
            ("com.tencent.xinWeChat", "微信 · 支付密码验证", "发消息", "sensitive password title"),
            ("com.example.custom", "安全验证", "输入我的 PIN 码", "sensitive PIN goal")
        ]

        for c in highRiskCases {
            let obs = try makeObs(
                bundle: c.bundle,
                name: c.label,
                windowTitle: c.title,
                focusedRole: "",
                axReadable: true,
                axTraversalComplete: true,
                axFocusQueryClean: true,
                hasNonShellAXNode: false,
                windowControlCount: 3
            )
            let caretLic = TextInputGate.makeVisualCaretLicense(in: obs, editorBand: band, isOneShot: true)
            let decision = TextInputGate.evaluate(
                text: "echo hi",
                in: obs,
                license: caretLic,
                secureEventInput: false,
                strictMode: false,
                goal: c.goal
            )
            try check(
                decision == .deny(.confirmRequired),
                "\(c.label) must return .deny(.confirmRequired) EVEN WITH a visual caret license (got \(decision))"
            )
        }

        // strictMode == true in ordinary R2 MUST also return .deny(.confirmRequired) even with a caret license!
        let wechatObs = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "")
        let wechatLic = TextInputGate.makeVisualCaretLicense(in: wechatObs, editorBand: band, isOneShot: true)
        try check(
            TextInputGate.evaluate(text: "你好", in: wechatObs, license: wechatLic, secureEventInput: false, strictMode: true) == .deny(.confirmRequired),
            "strictMode == true in R2 must return .deny(.confirmRequired) even with a caret license"
        )
        try check(
            TextInputGate.evaluate(text: "你好", in: wechatObs, license: wechatLic, secureEventInput: false, strictMode: false, goal: "发消息给张三") == .allow(.visualCaretFocus, numericOnly: false),
            "Non-strict safe R2 with matching caret license allows typing"
        )

        // hasTextInputIntent zero-overhead gate
        try check(!TextInputGate.hasTextInputIntent(goal: "切换到下一个频道", metadataTarget: "频道列表", hasEditorBoundsHint: false),
                  "Non-input navigation goal returns hasTextInputIntent == false")
        try check(TextInputGate.hasTextInputIntent(goal: "给张三发消息说晚安", metadataTarget: nil, hasEditorBoundsHint: false),
                  "Messaging goal returns hasTextInputIntent == true")
        try check(TextInputGate.hasTextInputIntent(goal: "点击这里", metadataTarget: nil, hasEditorBoundsHint: true),
                  "Explicit editorBounds hint returns hasTextInputIntent == true")
    }

    // MARK: - 3. 1:1 Native Retina ROI VisualCaretDetector Positive & Negative Controls

    private static func testVisualCaretDetectorPositiveAndNegativeControls() throws {
        // Construct a 2x Retina WeChat-like ROI (500x200pt -> 1000x400 native pixels):
        // - Left sidebar: x in [0 ..< 100pt] (0 ..< 200px), separated by vertical divider at x=100pt (200px)
        // - Upper chat message pane: y in [0 ..< 70pt] (0 ..< 140px), separated by horizontal divider at y=70pt (140px)
        // - Bottom-right multiline input pane: x in [101 ..< 500pt], y in [71 ..< 200pt]
        let scale: CGFloat = 2.0
        let roiGlobal = CGRect(x: 200, y: 480, width: 500, height: 200)
        let winBounds = CGRect(x: 100, y: 80, width: 960, height: 640)
        let pixW = Int(roiGlobal.width * scale)   // 1000
        let pixH = Int(roiGlobal.height * scale)  // 400
        // Center click inside the multiline bottom-right editor pane
        let centerClick = CGPoint(x: 490, y: 610) // local: (290pt, 130pt) -> (580px, 260px)

        func makeWeChatBase(dark: Bool) -> Canvas {
            let bg: UInt8 = dark ? 28 : 246
            let sidebarBg: UInt8 = dark ? 40 : 230
            let divider: UInt8 = dark ? 72 : 196
            var c = Canvas(width: pixW, height: pixH, luma: bg)
            // Sidebar on left
            c.fillRect(x: 0, y: 0, w: 200, h: pixH, luma: sidebarBg)
            c.fillRect(x: 200, y: 0, w: 2, h: pixH, luma: divider)
            // Horizontal divider separating chat history (top) from input editor (bottom)
            c.fillRect(x: 202, y: 140, w: pixW - 202, h: 2, luma: divider)
            return c
        }

        // 3a. Light mode 2x Retina multiline top-left caret appearance from center click!
        // Caret appears top-left of the bottom-right editor at local (115pt, 84pt) -> (230px, 168px), size 2x32px (1x16pt)
        let lightBefore = makeWeChatBase(dark: false)
        var lightAfter = lightBefore
        lightAfter.fillRect(x: 230, y: 168, w: 2, h: 32, luma: 30)
        let lightHit = VisualCaretDetector.detectCaretAppearance(
            before: try lightBefore.makeImage(),
            after: try lightAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(lightHit != nil && lightHit?.kind == .appeared,
                  "Light-mode 2x Retina top-left caret must be detected from center click")
        try check(lightHit!.clampedEditorBand.minX >= 298 && lightHit!.clampedEditorBand.minY >= 548,
                  "1D divider clamping must wall off left sidebar and upper chat pane (got \(lightHit!.clampedEditorBand))")

        // 3b. Dark mode 2x Retina caret appearance + blink (0/300/600ms)
        let darkBefore = makeWeChatBase(dark: true)
        var darkAfter = darkBefore
        darkAfter.fillRect(x: 230, y: 168, w: 2, h: 32, luma: 235)
        let darkHit = VisualCaretDetector.detectCaretAppearance(
            before: try darkBefore.makeImage(),
            after: try darkAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(darkHit != nil && darkHit?.kind == .appeared,
                  "Dark-mode 2x Retina caret appearance must be detected")

        let blinkHitOnOff = VisualCaretDetector.detectCaretBlink(
            frameA: try darkAfter.makeImage(),
            frameB: try darkBefore.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(blinkHitOnOff != nil && blinkHitOnOff?.kind == .blinked,
                  "Dark-mode 2x Retina caret blink (ON -> OFF) must be detected")

        // Focus-loss disappearance MUST be rejected by detectCaretAppearance!
        let focusLoss = VisualCaretDetector.detectCaretAppearance(
            before: try lightAfter.makeImage(),
            after: try lightBefore.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(focusLoss == nil, "detectCaretAppearance must reject caret disappearing on focus loss")

        // 3c. Upper-pane incoming chat message + left sidebar unread badge walled off by 1D divider clamping!
        var noisyAfter = lightAfter
        // Huge incoming message bubble in upper chat pane (above y=140px divider)
        noisyAfter.fillRect(x: 240, y: 20, w: 360, h: 90, luma: 110)
        // Red/dark unread badge in left sidebar (left of x=200px divider)
        noisyAfter.fillRect(x: 150, y: 220, w: 28, h: 28, luma: 60)
        let noisyHit = VisualCaretDetector.detectCaretAppearance(
            before: try lightBefore.makeImage(),
            after: try noisyAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(noisyHit != nil,
                  "Incoming upper-pane chat message & sidebar badge must be physically walled off by 1D divider clamping")

        // Fake caret ONLY in upper pane / left sidebar (zero change inside input pane) must NEVER trigger!
        var fakeUpperOnly = lightBefore
        fakeUpperOnly.fillRect(x: 260, y: 40, w: 2, h: 32, luma: 30)
        fakeUpperOnly.fillRect(x: 60, y: 200, w: 2, h: 32, luma: 30)
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try lightBefore.makeImage(),
                after: try fakeUpperOnly.makeImage(),
                roiGlobal: roiGlobal,
                clickPoint: centerClick,
                windowBounds: winBounds,
                backingScale: scale,
                isMessagingGoal: true
            ) == nil,
            "Caret outside divider-clamped sub-pane must be rejected"
        )

        // 3d. Negative control: 6pt right-edge overlay scrollbar thumb (within 18pt of maxX)
        var scrollbarAfter = lightBefore
        scrollbarAfter.fillRect(x: pixW - 16, y: 180, w: 6, h: 64, luma: 140)
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try lightBefore.makeImage(),
                after: try scrollbarAfter.makeImage(),
                roiGlobal: roiGlobal,
                clickPoint: centerClick,
                windowBounds: winBounds,
                backingScale: scale
            ) == nil,
            "Right-edge overlay scrollbar thumb must be rejected"
        )

        // 3e. Negative control: 2x20pt selected-row accent pill with subtle row highlight (>2.5 luma)
        var pillAfter = lightBefore
        pillAfter.fillRect(x: 230, y: 200, w: 4, h: 40, luma: 40)        // 2x20pt accent pill
        pillAfter.fillRect(x: 234, y: 200, w: 200, h: 40, luma: 238)    // subtle 8-luma selected row tint
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try lightBefore.makeImage(),
                after: try pillAfter.makeImage(),
                roiGlobal: roiGlobal,
                clickPoint: centerClick,
                windowBounds: winBounds,
                backingScale: scale
            ) == nil,
            "2x20pt selected-row accent pill with subtle neighbor highlight must be rejected"
        )

        // 3f. Negative control: clock digit tick (mixed polarity: half brightens, half darkens)
        var clockBefore = lightBefore
        var clockAfter = lightBefore
        clockBefore.fillRect(x: 340, y: 200, w: 3, h: 16, luma: 40)
        clockBefore.fillRect(x: 340, y: 216, w: 3, h: 16, luma: 246)
        clockAfter.fillRect(x: 340, y: 200, w: 3, h: 16, luma: 246)  // +206
        clockAfter.fillRect(x: 340, y: 216, w: 3, h: 16, luma: 40)   // -206
        try check(
            VisualCaretDetector.detectCaretBlink(
                frameA: try clockBefore.makeImage(),
                frameB: try clockAfter.makeImage(),
                roiGlobal: roiGlobal,
                clickPoint: centerClick,
                windowBounds: winBounds,
                backingScale: scale
            ) == nil,
            "Clock digit tick (mixed polarity) must be rejected"
        )

        // 3g. Negative control: toolbar icon hover (wide square highlight)
        var iconHoverAfter = lightBefore
        iconHoverAfter.fillRect(x: 260, y: 180, w: 36, h: 36, luma: 195)
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try lightBefore.makeImage(),
                after: try iconHoverAfter.makeImage(),
                roiGlobal: roiGlobal,
                clickPoint: centerClick,
                windowBounds: winBounds,
                backingScale: scale
            ) == nil,
            "Toolbar icon hover must be rejected"
        )

        // 3h. Negative control: messaging search-strip caret veto!
        let searchROI = CGRect(x: 110, y: 90, width: 220, height: 80)
        let searchW = Int(searchROI.width * scale)
        let searchH = Int(searchROI.height * scale)
        let searchClick = CGPoint(x: 190, y: 120) // inside top <68pt strip of winBounds (minY=80 -> <148)
        let sBefore = Canvas(width: searchW, height: searchH, luma: 242)
        var sAfter = sBefore
        sAfter.fillRect(x: 80, y: 36, w: 2, h: 30, luma: 30)
        try check(
            VisualCaretDetector.isSearchStripPoint(searchClick, in: winBounds),
            "Top strip click must be flagged as search strip"
        )
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try sBefore.makeImage(),
                after: try sAfter.makeImage(),
                roiGlobal: searchROI,
                clickPoint: searchClick,
                windowBounds: winBounds,
                backingScale: scale,
                isMessagingGoal: true
            ) == nil,
            "Messaging goal must veto caret inside top search strip"
        )
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: try sBefore.makeImage(),
                after: try sAfter.makeImage(),
                roiGlobal: searchROI,
                clickPoint: searchClick,
                windowBounds: winBounds,
                backingScale: scale,
                isMessagingGoal: false
            ) != nil,
            "Non-messaging search goal must still detect caret in search strip"
        )

        // 3i. detectLocalEditStateChange: admits localized placeholder fade, rejects contact switch & zero-change click
        var placeholderBefore = lightBefore
        // Draw faint placeholder strokes inside the input box (below divider y=140)
        placeholderBefore.fillRect(x: 240, y: 185, w: 120, h: 12, luma: 195)
        let placeholderAfter = lightBefore // placeholder vanished upon focus!
        let localEditHit = VisualCaretDetector.detectLocalEditStateChange(
            before: try placeholderBefore.makeImage(),
            after: try placeholderAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            wholeWindowChange: 0.0008,
            isMessagingGoal: true
        )
        try check(localEditHit != nil, "detectLocalEditStateChange must admit localized placeholder fade (wholeWindowChange < 0.006)")

        let contactSwitchReject = VisualCaretDetector.detectLocalEditStateChange(
            before: try placeholderBefore.makeImage(),
            after: try placeholderAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            wholeWindowChange: 0.0617,
            isMessagingGoal: true
        )
        try check(contactSwitchReject == nil, "detectLocalEditStateChange must reject contact switch (wholeWindowChange = 0.0617)")

        let zeroChangeReject = VisualCaretDetector.detectLocalEditStateChange(
            before: try lightBefore.makeImage(),
            after: try lightBefore.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            wholeWindowChange: 0.0,
            isMessagingGoal: true
        )
        try check(zeroChangeReject == nil, "detectLocalEditStateChange must reject zero-change click")

        // 3j. suggestedCaptureROI covers wide multiline top-left offset (-600pt left reach) and caps <= 720x240pt
        let wideWin = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let suggested = VisualCaretDetector.suggestedCaptureROI(
            around: CGPoint(x: 780, y: 660),
            in: wideWin,
            modelHintGlobal: CGRect(x: 260, y: 520, width: 920, height: 220)
        )
        try check(suggested.width <= 720.5 && suggested.height <= 240.5 && suggested.contains(CGPoint(x: 780, y: 660)),
                  "suggestedCaptureROI stays bounded <= 720x240pt and contains click point (got \(suggested))")
        let farRightClick = CGPoint(x: 920, y: 660)
        let wideLeftReach = VisualCaretDetector.suggestedCaptureROI(around: farRightClick, in: wideWin)
        try check(wideLeftReach.minX <= farRightClick.x - 595 && wideLeftReach.width <= 720.5 && wideLeftReach.height <= 240.5,
                  "suggestedCaptureROI must reach -600pt left for wide multiline compose boxes (got \(wideLeftReach))")
    }

    // MARK: - 3B. Round-1 VisualCaretDetector Enhancements (Iso-Luminant, Mid-Text, Subtle Divider, Local Edit-State Hardening, Blink-OFF, HeaderVisualFingerprint)

    private static func testVisualCaretDetectorRound1Enhancements() throws {
        let scale: CGFloat = 2.0
        let roiGlobal = CGRect(x: 200, y: 480, width: 500, height: 200)
        let winBounds = CGRect(x: 100, y: 80, width: 960, height: 640)
        let pixW = Int(roiGlobal.width * scale)   // 1000
        let pixH = Int(roiGlobal.height * scale)  // 400
        let centerClick = CGPoint(x: 490, y: 610)

        func makeWeChatBase(bg: UInt8 = 246, dividerLuma: UInt8 = 196) -> Canvas {
            var c = Canvas(width: pixW, height: pixH, luma: bg)
            c.fillRect(x: 0, y: 0, w: 200, h: pixH, luma: 230)
            c.fillRect(x: 200, y: 0, w: 2, h: pixH, luma: dividerLuma)
            c.fillRect(x: 202, y: 140, w: pixW - 202, h: 2, luma: dividerLuma)
            return c
        }

        // 3B-1. Iso-luminant WeChat green (#07C160, luma ≈ 126) & macOS blue (#007AFF, luma ≈ 100) carets
        let greenBg = makeWeChatBase(bg: 126, dividerLuma: 90)
        var greenAfter = greenBg
        greenAfter.fillRect(x: 240, y: 180, w: 2, h: 32, r: 7, g: 193, b: 96)
        let greenHit = VisualCaretDetector.detectCaretAppearance(
            before: try greenBg.makeImage(),
            after: try greenAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(greenHit != nil && greenHit?.kind == .appeared,
                  "Iso-luminant WeChat green (#07C160) caret must be detected via RGB delta")

        let blueBg = makeWeChatBase(bg: 100, dividerLuma: 68)
        var blueAfter = blueBg
        blueAfter.fillRect(x: 240, y: 180, w: 2, h: 32, r: 0, g: 122, b: 255)
        let blueHit = VisualCaretDetector.detectCaretAppearance(
            before: try blueBg.makeImage(),
            after: try blueAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(blueHit != nil && blueHit?.kind == .appeared,
                  "Iso-luminant macOS blue (#007AFF) caret must be detected via RGB delta")

        // 3B-2. Caret appearing between existing static characters ("我喜|欢你")
        var midTextBefore = makeWeChatBase()
        // Static character blocks immediately left & right of caret column x=300..302
        midTextBefore.fillRect(x: 268, y: 184, w: 12, h: 24, luma: 35)
        midTextBefore.fillRect(x: 284, y: 184, w: 12, h: 24, luma: 35)
        midTextBefore.fillRect(x: 306, y: 184, w: 12, h: 24, luma: 35)
        midTextBefore.fillRect(x: 322, y: 184, w: 12, h: 24, luma: 35)
        var midTextAfter = midTextBefore
        midTextAfter.fillRect(x: 300, y: 180, w: 2, h: 32, luma: 28)
        let midTextHit = VisualCaretDetector.detectCaretAppearance(
            before: try midTextBefore.makeImage(),
            after: try midTextAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(midTextHit != nil && midTextHit?.kind == .appeared,
                  "Caret appearing between existing static characters ('我喜|欢你') must be detected")

        // 3B-3. Subtle diff=11 WeChat horizontal divider hairline (bg=246, divider=235)
        let subtleBase = makeWeChatBase(bg: 246, dividerLuma: 235)
        var subtleAfter = subtleBase
        // Massive noise above the subtle diff=11 horizontal divider (y=140px)
        subtleAfter.fillRect(x: 240, y: 20, w: 400, h: 90, luma: 100)
        // Crisp caret below the subtle divider
        subtleAfter.fillRect(x: 240, y: 180, w: 2, h: 32, luma: 30)
        let subtleHit = VisualCaretDetector.detectCaretAppearance(
            before: try subtleBase.makeImage(),
            after: try subtleAfter.makeImage(),
            roiGlobal: roiGlobal,
            clickPoint: centerClick,
            windowBounds: winBounds,
            backingScale: scale,
            isMessagingGoal: true
        )
        try check(subtleHit != nil && subtleHit!.clampedEditorBand.minY >= 548,
                  "Subtle diff=11 WeChat divider hairline must wall off upper pane noise and detect caret")

        // 3B-4. Blink-OFF two-phase recovery: already-focused compose box where pre & post1 have caret ON, post2 has caret OFF
        let blinkOffBase = makeWeChatBase()
        var caretOnCanvas = blinkOffBase
        caretOnCanvas.fillRect(x: 230, y: 168, w: 2, h: 32, luma: 30)
        let preImg = try caretOnCanvas.makeImage()
        let post1Img = try caretOnCanvas.makeImage()
        let post2Img = try blinkOffBase.makeImage()
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: preImg, after: post1Img, roiGlobal: roiGlobal, clickPoint: centerClick,
                windowBounds: winBounds, backingScale: scale, isMessagingGoal: true
            ) == nil,
            "Already-focused pre(ON) -> post1(ON) has zero appearance delta"
        )
        try check(
            VisualCaretDetector.detectCaretAppearance(
                before: preImg, after: post2Img, roiGlobal: roiGlobal, clickPoint: centerClick,
                windowBounds: winBounds, backingScale: scale, isMessagingGoal: true
            ) == nil,
            "Already-focused pre(ON) -> post2(OFF) is rejected by detectCaretAppearance"
        )
        let blinkRecovered = VisualCaretDetector.detectCaretBlink(
            frameA: post1Img, frameB: post2Img, roiGlobal: roiGlobal, clickPoint: centerClick,
            windowBounds: winBounds, backingScale: scale, isMessagingGoal: true
        )
        try check(blinkRecovered != nil && blinkRecovered?.kind == .blinked,
                  "Two-phase post1(ON) -> post2(OFF) must recover already-focused caret via detectCaretBlink")

        // 3B-5. Hardened detectLocalEditStateChange negative & positive controls
        let baseLight = makeWeChatBase()
        let baseLightImg = try baseLight.makeImage()

        // 5a) Reject caret disappearance (focus loss)
        var caretBefore = baseLight
        caretBefore.fillRect(x: 240, y: 180, w: 2, h: 32, luma: 30)
        try check(
            VisualCaretDetector.detectLocalEditStateChange(
                before: try caretBefore.makeImage(), after: baseLightImg,
                roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
                backingScale: scale, wholeWindowChange: 0.0005, isMessagingGoal: true
            ) == nil,
            "detectLocalEditStateChange must reject caret disappearance (focus loss)"
        )

        // 5b) Reject 2x20pt sidebar accent pill WITHOUT row tint
        var pillNoTint = baseLight
        pillNoTint.fillRect(x: 230, y: 200, w: 4, h: 40, luma: 40)
        try check(
            VisualCaretDetector.detectLocalEditStateChange(
                before: baseLightImg, after: try pillNoTint.makeImage(),
                roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
                backingScale: scale, wholeWindowChange: 0.0006, isMessagingGoal: true
            ) == nil,
            "detectLocalEditStateChange must reject standalone 2x20pt sidebar accent pill without row tint"
        )

        // 5c) Reject 2x20pt sidebar accent pill WITH row tint (and deselection too!)
        var pillWithTint = pillNoTint
        pillWithTint.fillRect(x: 234, y: 200, w: 200, h: 40, luma: 236)
        try check(
            VisualCaretDetector.detectLocalEditStateChange(
                before: baseLightImg, after: try pillWithTint.makeImage(),
                roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
                backingScale: scale, wholeWindowChange: 0.002, isMessagingGoal: true
            ) == nil,
            "detectLocalEditStateChange must reject 2x20pt sidebar accent pill with row tint"
        )

        // 5d) Reject mixed-polarity clock ticks
        var clockA = baseLight
        var clockB = baseLight
        clockA.fillRect(x: 340, y: 200, w: 6, h: 16, luma: 40)
        clockA.fillRect(x: 340, y: 216, w: 6, h: 16, luma: 246)
        clockB.fillRect(x: 340, y: 200, w: 6, h: 16, luma: 246)
        clockB.fillRect(x: 340, y: 216, w: 6, h: 16, luma: 40)
        try check(
            VisualCaretDetector.detectLocalEditStateChange(
                before: try clockA.makeImage(), after: try clockB.makeImage(),
                roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
                backingScale: scale, wholeWindowChange: 0.0005, isMessagingGoal: true
            ) == nil,
            "detectLocalEditStateChange must reject mixed-polarity clock ticks"
        )

        // 5e) Reject compact square toolbar icon hover
        var squareHover = baseLight
        squareHover.fillRect(x: 260, y: 180, w: 40, h: 40, luma: 190)
        try check(
            VisualCaretDetector.detectLocalEditStateChange(
                before: baseLightImg, after: try squareHover.makeImage(),
                roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
                backingScale: scale, wholeWindowChange: 0.0008, isMessagingGoal: true
            ) == nil,
            "detectLocalEditStateChange must reject compact square icon hover"
        )

        // 5f) Accept hollow focus border activation (180x48pt perimeter ring, untouched interior) & reject deactivation!
        var hollowRingAfter = baseLight
        let rx = 240, ry = 170, rw = 360, rh = 96, t = 4 // 180x48pt box, 2pt focus border
        hollowRingAfter.fillRect(x: rx, y: ry, w: rw, h: t, r: 0, g: 122, b: 255)               // top
        hollowRingAfter.fillRect(x: rx, y: ry + rh - t, w: rw, h: t, r: 0, g: 122, b: 255)      // bottom
        hollowRingAfter.fillRect(x: rx, y: ry, w: t, h: rh, r: 0, g: 122, b: 255)               // left
        hollowRingAfter.fillRect(x: rx + rw - t, y: ry, w: t, h: rh, r: 0, g: 122, b: 255)      // right
        let hollowRingImg = try hollowRingAfter.makeImage()
        let ringAccept = VisualCaretDetector.detectLocalEditStateChange(
            before: baseLightImg, after: hollowRingImg,
            roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
            backingScale: scale, wholeWindowChange: 0.002, isMessagingGoal: true
        )
        try check(ringAccept != nil, "detectLocalEditStateChange must accept hollow focus border activation")

        let ringDeactivateReject = VisualCaretDetector.detectLocalEditStateChange(
            before: hollowRingImg, after: baseLightImg,
            roiGlobal: roiGlobal, clickPoint: centerClick, windowBounds: winBounds,
            backingScale: scale, wholeWindowChange: 0.002, isMessagingGoal: true
        )
        try check(ringDeactivateReject == nil, "detectLocalEditStateChange must reject hollow focus border deactivation (focus loss)")

        // 3B-6. HeaderVisualFingerprint ignores left-sidebar unread badge while rejecting right-header recipient change!
        // Display is 1280x800, canvas is 640x400 (0.5x). Window is (100, 80, 960, 640) -> canvas (50..530, 40..360).
        // Right chat header (x in [0.30..0.92] of window): display x=[388..983] -> canvas x=[194..491], y=[42..68].
        // Left sidebar (x in [0..0.30] of window): display x=[100..388] -> canvas x=[50..194].
        var aliceHeader = Canvas(width: 640, height: 400, luma: 242)
        aliceHeader.fillRect(x: 50, y: 40, w: 140, h: 320, luma: 228) // left sidebar
        aliceHeader.fillRect(x: 215, y: 46, w: 90, h: 16, luma: 35)   // right chat header: "Alice"

        var aliceWithLeftBadge = aliceHeader
        // Bold unread badge + red dot in the LEFT sidebar top area (must be IGNORED by right-header fingerprint!)
        aliceWithLeftBadge.fillRect(x: 70, y: 46, w: 80, h: 20, r: 220, g: 30, b: 30)

        var bobHeader = Canvas(width: 640, height: 400, luma: 242)
        bobHeader.fillRect(x: 50, y: 40, w: 140, h: 320, luma: 228)
        bobHeader.fillRect(x: 340, y: 46, w: 120, h: 18, luma: 40)    // right chat header switched to "Bob"

        let obsA = try makeObs(image: try aliceHeader.makeImage())
        let obsABadge = try makeObs(image: try aliceWithLeftBadge.makeImage())
        let obsB = try makeObs(image: try bobHeader.makeImage())

        let fpA = VisualCaretDetector.headerFingerprint(for: obsA)
        let fpABadge = VisualCaretDetector.headerFingerprint(for: obsABadge)
        let fpB = VisualCaretDetector.headerFingerprint(for: obsB)
        try check(fpA != nil && fpABadge != nil && fpB != nil,
                  "HeaderVisualFingerprint must be computed cleanly for valid windows")
        try check(fpA!.matches(fpABadge!),
                  "HeaderVisualFingerprint must ignore left-sidebar unread badge changes")
        try check(!fpA!.matches(fpB!),
                  "HeaderVisualFingerprint must reject right-header recipient change")
    }

    // MARK: - 4. One-Shot License Non-Escalation, windowBounds Binding & Revocation

    private static func testOneShotLicenseLifecycleRevocationAndWindowBounds() throws {
        let band = CGRect(x: 340, y: 540, width: 620, height: 150)
        let obs1 = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "")
        let obs1ChangedImg = try makeObs(
            bundle: "com.tencent.xinWeChat",
            windowTitle: "微信",
            focusedRole: "",
            image: try makeTexturedImage(baseLuma: 200)
        )
        let oneShot = TextInputGate.makeVisualCaretLicense(in: obs1, editorBand: band, isOneShot: true)
        try check(oneShot.isOneShot && oneShot.isOpaqueR2 && oneShot.matches(obs1), "One-shot caret license matches initial frame")

        // 4a. `case .search:` MUST NOT mint a wildcard license!
        let searchAct = Action(kind: .search, text: "hello")
        let fbSearch = ActionFeedback.compare(before: obs1, after: obs1ChangedImg, action: searchAct)
        let afterSearch = TextInputGate.updatedLicense(
            previous: nil, after: searchAct, before: obs1, after: obs1ChangedImg,
            feedback: fbSearch, hit: nil, secureEventInput: false
        )
        try check(afterSearch == nil, "`case .search` must NEVER mint a wildcard license")

        // 4b. `.text` consumes One-Shot R2 license -> returns nil (NEVER escalates to .verifiedDirectText)!
        let typeAct = Action(kind: .text, text: "你好")
        let fbType = ActionFeedback.compare(before: obs1, after: obs1ChangedImg, action: typeAct, editorBand: band)
        let afterType = TextInputGate.updatedLicense(
            previous: oneShot, after: typeAct, before: obs1, after: obs1ChangedImg,
            feedback: fbType, hit: nil,
            priorDecision: .allow(.visualCaretFocus, numericOnly: false),
            secureEventInput: false
        )
        try check(afterType == nil, "One-Shot R2 license must be consumed by `.text` and NEVER escalate to .verifiedDirectText")

        // Also verify even if `previous` was already cleared before dispatch, `priorDecision == .allow(.visualCaretFocus)` still returns nil!
        let afterPreClearedType = TextInputGate.updatedLicense(
            previous: nil, after: typeAct, before: obs1, after: obs1ChangedImg,
            feedback: fbType, hit: nil,
            priorDecision: .allow(.visualCaretFocus, numericOnly: false),
            secureEventInput: false
        )
        try check(afterPreClearedType == nil, "Pre-consumed R2 visualCaretFocus priorDecision must NEVER escalate to .verifiedDirectText")

        // Round-1 Carbon P0-1: updatedLicense after ReviewCard approval on R2 (`priorDecision: .deny(.confirmRequired)` or `nil`) MUST return nil!
        let afterReviewCardApproval = TextInputGate.updatedLicense(
            previous: nil, after: typeAct, before: obs1, after: obs1ChangedImg,
            feedback: fbType, hit: nil,
            priorDecision: .deny(.confirmRequired),
            secureEventInput: false
        )
        try check(afterReviewCardApproval == nil,
                  "updatedLicense after ReviewCard approval on R2 (.deny(.confirmRequired)) must return nil (no .verifiedDirectText escalation)")

        let afterNilPriorDecision = TextInputGate.updatedLicense(
            previous: nil, after: typeAct, before: obs1, after: obs1ChangedImg,
            feedback: fbType, hit: nil,
            priorDecision: nil,
            secureEventInput: false
        )
        try check(afterNilPriorDecision == nil,
                  "updatedLicense with priorDecision == nil on R2 must return nil (no .verifiedDirectText escalation)")

        // 4c. windowBounds resize/move immediately revokes R2 license!
        let resizedObs = try makeObs(
            bundle: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowFrame: CGRect(x: 100, y: 80, width: 1020, height: 640),
            focusedRole: ""
        )
        let movedObs = try makeObs(
            bundle: "com.tencent.xinWeChat",
            windowTitle: "微信",
            windowFrame: CGRect(x: 130, y: 80, width: 960, height: 640),
            focusedRole: ""
        )
        try check(!oneShot.matches(resizedObs) && !oneShot.matches(movedObs),
                  "Window resize/move (>4pt) must immediately revoke R2 license")

        // 4d. CMD+F / ESC / TAB / RETURN / .scroll / .confirm / .mouseDown / .mouseUp / out-of-band click ALL revoke R2 license!
        let revokingActions: [(Action, String)] = [
            (Action(kind: .key, keys: ["CMD", "F"]), "CMD+F"),
            (Action(kind: .key, keys: ["ESC"]), "ESC"),
            (Action(kind: .key, keys: ["TAB"]), "TAB"),
            (Action(kind: .key, keys: ["RETURN"]), "RETURN"),
            (Action(kind: .scroll, x: 500, y: 400, dx: 0, dy: -120), "scroll"),
            (Action(kind: .confirm, x: 500, y: 600), "confirm"),
            (Action(kind: .mouseDown, x: 500, y: 600, button: "left"), "mouseDown"),
            (Action(kind: .mouseUp, x: 500, y: 600, button: "left"), "mouseUp"),
            (Action(kind: .click, x: 150, y: 200, count: 1, button: "left"), "out-of-band click")
        ]
        for (act, label) in revokingActions {
            let fb = ActionFeedback.compare(before: obs1, after: obs1ChangedImg, action: act)
            let updated = TextInputGate.updatedLicense(
                previous: oneShot, after: act, before: obs1, after: obs1ChangedImg,
                feedback: fb, hit: nil, secureEventInput: false
            )
            try check(updated == nil, "\(label) must immediately revoke R2 one-shot license")
        }

        // BACKSPACE inside matched frame keeps the R2 license
        let backspaceAct = Action(kind: .key, keys: ["BACKSPACE"])
        let fbBS = ActionFeedback.compare(before: obs1, after: obs1ChangedImg, action: backspaceAct)
        let afterBS = TextInputGate.updatedLicense(
            previous: oneShot, after: backspaceAct, before: obs1, after: obs1ChangedImg,
            feedback: fbBS, hit: nil, secureEventInput: false
        )
        try check(afterBS == oneShot, "BACKSPACE in matched frame preserves R2 license")
    }

    // MARK: - 5. ActionBatch R2 Ban + ActionFeedback editorBand + InputExecutor Newline + PlannerTurnMetadata

    private static func testActionBatchActionFeedbackNewlineAndMetadata() async throws {
        // 5a. ActionBatch.init MUST return nil on R2 ([click, text, RETURN] banned!), while R1 stays allowed
        let r2Obs = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "")
        let batchActions = [
            Action(kind: .click, x: 500, y: 780, count: 1, button: "left"),
            Action(kind: .text, text: "你好"),
            Action(kind: .key, keys: ["RETURN"])
        ]
        try check(
            ActionBatch(actions: batchActions, in: r2Obs, gateGeneration: 1, secureEventInput: false) == nil,
            "ActionBatch.init must return nil on R2 verified opaque zero-AX surface"
        )

        let r1Box = CGRect(x: 200, y: 500, width: 400, height: 32)
        let r1Obs = try makeObs(
            bundle: "com.apple.Notes",
            windowTitle: "Notes",
            focusedRole: "AXTextField",
            focusedFrame: r1Box,
            focusedIsEditable: true,
            items: [AXItem(id: 1, role: "AXTextField", label: "Search", frame: r1Box, canPress: false)],
            hasNonShellAXNode: true
        )
        try check(
            ActionBatch(actions: [Action(kind: .text, text: "hello"), Action(kind: .key, keys: ["RETURN"])], in: r1Obs, gateGeneration: 1, secureEventInput: false) != nil,
            "ActionBatch.init must remain enabled on R1 rich-AX surfaces"
        )

        // 5b. ActionFeedback with editorBand isolates text echo from unrelated upper-pane incoming messages!
        // Build full 1280x800 display images:
        // - base: uniform light display with dark frame markers
        // - incomingMsgOnly: huge dark message bubble in upper chat pane (y: 120..260), ZERO change in editorBand (y: 560..700)
        // - typedInEditor: text strokes strictly inside editorBand (y: 560..700), ZERO change outside
        let editorBand = CGRect(x: 340, y: 560, width: 620, height: 140)
        let baseCanvas = Canvas(width: 640, height: 400, luma: 240)
        var baseDecor = baseCanvas
        baseDecor.fillRect(x: 0, y: 0, w: 60, h: 400, luma: 200) // structure

        var incomingCanvas = baseDecor
        // Upper-pane incoming message (outside editorBand: display y=120..260 -> canvas y=60..130)
        incomingCanvas.fillRect(x: 200, y: 60, w: 280, h: 70, luma: 40)

        var editorTypedCanvas = baseDecor
        // Typed glyphs strictly inside editorBand (display x=380..540, y=590..620 -> canvas x=190..270, y=295..310)
        editorTypedCanvas.fillRect(x: 190, y: 295, w: 80, h: 15, luma: 30)

        let obsBase = try makeObs(focusedRole: "", image: try baseDecor.makeImage())
        let obsIncoming = try makeObs(focusedRole: "", image: try incomingCanvas.makeImage())
        let obsTyped = try makeObs(focusedRole: "", image: try editorTypedCanvas.makeImage())
        let textAct = Action(kind: .text, text: "晚上见")

        var fakeNow = 0
        let fbIncoming = try await ActionFeedback.collect(
            before: obsBase,
            action: textAct,
            settleMS: 120,
            practice: false,
            editorBand: editorBand,
            nowMS: { fakeNow },
            sleep: { fakeNow += $0 },
            observe: { obsIncoming }
        )
        try check(!fbIncoming.changed && fbIncoming.evidence == .background,
                  "ActionFeedback with editorBand must ignore unrelated incoming chat messages outside editorBand (got \(fbIncoming.evidence))")

        fakeNow = 0
        let fbTyped = try await ActionFeedback.collect(
            before: obsBase,
            action: textAct,
            settleMS: 120,
            practice: false,
            editorBand: editorBand,
            nowMS: { fakeNow },
            sleep: { fakeNow += $0 },
            observe: { obsTyped }
        )
        try check(fbTyped.changed && fbTyped.evidence == .editor,
                  "ActionFeedback with editorBand must verify typed echo strictly inside editorBand (got \(fbTyped.evidence))")

        // 5b-2. Round-1 ActionFeedback.Region prioritizes editorBand over whole-window AXWindow/AXGroup/AXUnknown/AXWebArea focusedFrame!
        for containerRole in ["AXWindow", "AXGroup", "AXUnknown", "AXWebArea"] {
            let obsBeforeC = try makeObs(
                focusedRole: containerRole,
                focusedFrame: windowRect,
                focusedIsEditable: nil,
                image: try baseDecor.makeImage()
            )
            let obsIncomingC = try makeObs(
                focusedRole: containerRole,
                focusedFrame: windowRect,
                focusedIsEditable: nil,
                image: try incomingCanvas.makeImage()
            )
            let obsTypedC = try makeObs(
                focusedRole: containerRole,
                focusedFrame: windowRect,
                focusedIsEditable: nil,
                image: try editorTypedCanvas.makeImage()
            )
            let fbContainerIncoming = ActionFeedback.compare(
                before: obsBeforeC, after: obsIncomingC, action: textAct, editorBand: editorBand
            )
            try check(!fbContainerIncoming.changed && fbContainerIncoming.evidence == .background,
                      "ActionFeedback.Region must prioritize editorBand over whole-window \(containerRole) focusedFrame (got \(fbContainerIncoming.evidence))")
            let fbContainerTyped = ActionFeedback.compare(
                before: obsBeforeC, after: obsTypedC, action: textAct, editorBand: editorBand
            )
            try check(fbContainerTyped.changed && fbContainerTyped.evidence == .editor,
                      "ActionFeedback.Region must detect editor change inside editorBand for \(containerRole) (got \(fbContainerTyped.evidence))")
        }

        // 5c. InputExecutor newline defense-in-depth rejection (zero HID events posted)
        final class HIDCounter: @unchecked Sendable {
            var count = 0
        }
        let hidCounter = HIDCounter()
        let testVirtual = VirtualInput(
            cgPoster: { _ in false },
            transport: { _ in
                hidCounter.count += 1
                return noErr
            }
        )
        let exec = InputExecutor(isolated: true, pacing: ClickPacing(), heldState: HeldInputState(), virtualInput: testVirtual)
        for badText in ["hello\nworld", "line1\rline2", "para\u{2028}sep", "para\u{2029}sep"] {
            var threwPerform = false
            do {
                _ = try await exec.perform(Action(kind: .text, text: badText), frame: obsBase, hit: nil)
            } catch {
                threwPerform = true
            }
            try check(threwPerform, "InputExecutor.perform(.text) must reject newline payload '\(badText.debugDescription)'")

            var threwDisplay = false
            do {
                _ = try await exec.performOnDisplay(
                    Action(kind: .text, text: badText),
                    displayBounds: displayBounds,
                    ax: obsBase.ax,
                    pid: obsBase.pid
                )
            } catch {
                threwDisplay = true
            }
            try check(threwDisplay, "InputExecutor.performOnDisplay(.text) must reject newline payload '\(badText.debugDescription)'")
        }
        try check(hidCounter.count == 0, "Newline rejection must post ZERO HID events")

        // 5d. PlannerTurnMetadata extraction (norm1000 & imagePixels) + sanitizeOperateArguments -> Rust Core.parse
        let normPayload = #"{"kind":"click","x":450,"y":820,"target":"输入框","editor_bounds":[250,700,900,950],"wait_mode":"condition","verified_recipient":"张三","verified_draft":"晚上七点见"}"#
        let normMeta = ReplyStream.plannerMetadata(from: normPayload, coordinateSpace: .norm1000)
        try check(
            normMeta.target == "输入框" &&
            normMeta.waitMode == "condition" &&
            normMeta.verifiedRecipient == "张三" &&
            normMeta.verifiedDraft == "晚上七点见" &&
            normMeta.editorBoundsNorm != nil &&
            abs(normMeta.editorBoundsNorm!.minX - 0.25) < 0.001 &&
            abs(normMeta.editorBoundsNorm!.minY - 0.70) < 0.001 &&
            abs(normMeta.editorBoundsNorm!.width - 0.65) < 0.001 &&
            abs(normMeta.editorBoundsNorm!.height - 0.25) < 0.001,
            "PlannerTurnMetadata extracts norm1000 editor_bounds + wait_mode + verified_recipient + verified_draft"
        )
        let sanitizedNorm = ReplyStream.sanitizeOperateArguments(normPayload, coordinateSpace: .norm1000)
        let parsedNorm = try Core.parse(sanitizedNorm)
        try check(parsedNorm.kind == .click && parsedNorm.x == 450 && parsedNorm.y == 820,
                  "sanitizeOperateArguments strips metadata fields so Rust Core.parse succeeds (norm1000)")

        let pxSize = CGSize(width: 1280, height: 800)
        let pxPayload = #"{"kind":"click","x":640,"y":600,"editor_bounds":[320,560,960,720],"wait_mode":"normal","verified_recipient":"Alice","verified_draft":"Hi"}"#
        let pxMeta = ReplyStream.plannerMetadata(from: pxPayload, coordinateSpace: .imagePixels, imagePixelSize: pxSize)
        try check(
            pxMeta.editorBoundsNorm != nil &&
            abs(pxMeta.editorBoundsNorm!.minX - 0.25) < 0.001 &&
            abs(pxMeta.editorBoundsNorm!.minY - 0.70) < 0.001 &&
            abs(pxMeta.editorBoundsNorm!.width - 0.50) < 0.001 &&
            abs(pxMeta.editorBoundsNorm!.height - 0.20) < 0.001,
            "PlannerTurnMetadata extracts imagePixels editor_bounds into normalized [0,1] rect"
        )
        let sanitizedPx = ReplyStream.sanitizeOperateArguments(pxPayload, coordinateSpace: .imagePixels, imagePixelSize: pxSize)
        let parsedPx = try Core.parse(sanitizedPx)
        try check(parsedPx.kind == .click && parsedPx.x == 500 && parsedPx.y == 750,
                  "sanitizeOperateArguments converts pixels and strips metadata so Rust Core.parse succeeds")

        // 5e. Round-1 sanitizeJSONCommas + sanitizeOperateArguments + plannerMetadata + RealtimeEventAccumulator.parse with `,,` / `,}`
        let rawWithStringLiteralCommas = #"{"kind":"text",,"text":"hello,, world,}",,"verified_recipient":"张三",}"#
        let repairedLiteral = ReplyStream.sanitizeJSONCommas(rawWithStringLiteralCommas)
        try check(repairedLiteral.contains(#""hello,, world,}""#),
                  "sanitizeJSONCommas must preserve `,,` and `,}` inside double-quoted string literals")
        let sanitizedLiteral = ReplyStream.sanitizeOperateArguments(rawWithStringLiteralCommas, coordinateSpace: .norm1000)
        let parsedLiteral = try Core.parse(sanitizedLiteral)
        try check(parsedLiteral.kind == .text && parsedLiteral.text == "hello,, world,}",
                  "sanitizeOperateArguments + Core.parse must preserve string literal commas and clean outer `,,`/`,}`")

        let malformedMetaPayload = #"{"kind":"click",,"x":480,"y":810,,"target":"输入框","editor_bounds":[250,700,900,950],,"wait_mode":"condition","verified_recipient":"张三","verified_draft":"晚上见",}"#
        let malformedMeta = ReplyStream.plannerMetadata(from: malformedMetaPayload, coordinateSpace: .norm1000)
        try check(
            malformedMeta.target == "输入框" &&
            malformedMeta.waitMode == "condition" &&
            malformedMeta.verifiedRecipient == "张三" &&
            malformedMeta.verifiedDraft == "晚上见" &&
            malformedMeta.editorBoundsNorm != nil,
            "plannerMetadata must parse metadata keys cleanly from JSON with `,,` and trailing `,}`"
        )
        let sanitizedMalformed = ReplyStream.sanitizeOperateArguments(malformedMetaPayload, coordinateSpace: .norm1000)
        let parsedMalformed = try Core.parse(sanitizedMalformed)
        try check(parsedMalformed.kind == .click && parsedMalformed.x == 480 && parsedMalformed.y == 810,
                  "sanitizeOperateArguments must pass Rust Core.parse on malformed `,,`/`,}` with metadata keys")

        var rtAcc = RealtimeEventAccumulator()
        try rtAcc.ingest(["type": "response.output_item.added", "item": ["type": "function_call", "id": "item_1", "call_id": "call_1", "name": "operate"]])
        try rtAcc.ingest(["type": "response.function_call_arguments.delta", "item_id": "item_1", "call_id": "call_1", "name": "operate", "delta": malformedMetaPayload])
        try rtAcc.ingest(["type": "response.done", "response": ["status": "completed"]])
        let (rtAction, rtCallID) = try rtAcc.finish()
        let rtMeta = rtAcc.plannerMetadata()
        try check(rtAction.kind == .click && rtAction.x == 480 && rtAction.y == 810 && rtCallID == "call_1",
                  "RealtimeEventAccumulator.parse must handle `,,`/`,}` with metadata keys and pass Rust Core.parse")
        try check(rtMeta.verifiedRecipient == "张三" && rtMeta.verifiedDraft == "晚上见" && rtMeta.editorBoundsNorm != nil,
                  "RealtimeEventAccumulator.plannerMetadata must extract metadata keys from `,,`/`,}` payload")
    }

    // MARK: - 6. R2DraftState, SendAttemptLedger & Cross-Turn OpaqueTaskContext

    private static func testR2DraftStateSendLedgerAndCrossTurnOpaqueContext() throws {
        // Build frames with distinct right-header chat recipients (Alice vs Bob) plus an Alice frame with a left-sidebar badge
        // Display is 1280x800, canvas is 640x400 (0.5x). Window is (100, 80, 960, 640) -> right header canvas x in [194..491], y in [42..68].
        var headerAlice = Canvas(width: 640, height: 400, luma: 240)
        headerAlice.fillRect(x: 50, y: 40, w: 140, h: 320, luma: 225) // left sidebar
        headerAlice.fillRect(x: 215, y: 46, w: 100, h: 18, luma: 30)  // right header: Alice

        var headerAliceBadge = headerAlice
        headerAliceBadge.fillRect(x: 75, y: 46, w: 70, h: 20, r: 220, g: 40, b: 40) // left-sidebar unread badge only

        var headerBob = Canvas(width: 640, height: 400, luma: 240)
        headerBob.fillRect(x: 50, y: 40, w: 140, h: 320, luma: 225)
        headerBob.fillRect(x: 345, y: 46, w: 130, h: 18, luma: 45)    // right header: Bob

        let obsAlice = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "", image: try headerAlice.makeImage())
        let obsAliceBadge = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "", image: try headerAliceBadge.makeImage())
        let obsBob = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", focusedRole: "", image: try headerBob.makeImage())
        let obsZeroWin = try makeObs(bundle: "com.tencent.xinWeChat", windowTitle: "微信", windowFrame: .zero, focusedRole: "", image: try headerAlice.makeImage())

        let fpAlice = VisualCaretDetector.headerFingerprint(for: obsAlice)
        let fpAliceBadge = VisualCaretDetector.headerFingerprint(for: obsAliceBadge)
        let fpBob = VisualCaretDetector.headerFingerprint(for: obsBob)
        try check(fpAlice != nil && fpAliceBadge != nil && fpBob != nil,
                  "HeaderVisualFingerprint must be computed for valid observations")
        try check(fpAlice!.matches(fpAliceBadge!) && !fpAlice!.matches(fpBob!),
                  "HeaderVisualFingerprint must tolerate left-sidebar badge and reject recipient swap")

        // 6a. R2DraftState: echoVerified == false persists on same surface and blocks sends;
        // observePostDraftFrame only unlocks on fresh post-draft step (> stepTyped); headerFingerprint change invalidates draft!
        let editorBand = CGRect(x: 380, y: 560, width: 540, height: 120)
        var draft = R2DraftState(
            attempt: UUID(),
            pid: obsAlice.pid,
            windowID: obsAlice.windowID,
            windowBounds: obsAlice.effectiveWindowBounds,
            editorBand: editorBand,
            draftDigest: "晚上见".hashValue,
            headerFingerprint: fpAlice,
            echoVerified: true,
            stepTyped: 2,
            observedPostDraftStep: nil
        )
        try check(draft.blocksSend, "R2DraftState must block send before post-draft frame is observed")
        try check(draft.matchesSurface(obsAlice) && draft.matchesSurface(obsAliceBadge),
                  "R2DraftState matches same surface even with left-sidebar badge noise")
        try check(!draft.matchesSurface(obsBob),
                  "R2DraftState.matchesSurface must invalidate immediately on right-header recipient change")
        try check(!draft.matchesSurface(obsZeroWin),
                  "R2DraftState.matchesSurface must fail closed when saved headerFingerprint is non-nil and current is nil")
        try check(!draft.observePostDraftFrame(obsAlice, currentStep: 2),
                  "R2DraftState must NOT unlock on the same step as typing (requires fresh post-draft VLM turn)")
        try check(draft.blocksSend, "R2DraftState must still block send after rejected same-step observation")

        let advancedSameRecipient = draft.observePostDraftFrame(obsAliceBadge, currentStep: 3)
        try check(advancedSameRecipient && !draft.blocksSend && draft.observedPostDraftStep == 3,
                  "R2DraftState unlocks send after fresh post-draft VLM turn with matching headerFingerprint")

        let swappedRecipient = draft.observePostDraftFrame(obsBob, currentStep: 4)
        try check(!swappedRecipient,
                  "R2DraftState must reject observation when headerFingerprint changes (recipient switched)")

        var unverifiedEchoDraft = R2DraftState(
            attempt: UUID(),
            pid: obsAlice.pid,
            windowID: obsAlice.windowID,
            windowBounds: obsAlice.effectiveWindowBounds,
            editorBand: editorBand,
            draftDigest: "晚上见".hashValue,
            headerFingerprint: fpAlice,
            echoVerified: false,
            stepTyped: 2,
            observedPostDraftStep: nil
        )
        try check(unverifiedEchoDraft.matchesSurface(obsAlice),
                  "Failed-echo R2DraftState must persist on the same surface (not wiped prematurely)")
        try check(!unverifiedEchoDraft.matchesSurface(obsBob),
                  "Failed-echo R2DraftState invalidates when surface/recipient changes")
        try check(unverifiedEchoDraft.blocksSend,
                  "Failed-echo R2DraftState must block send when echoVerified == false")
        try check(!unverifiedEchoDraft.observePostDraftFrame(obsAlice, currentStep: 3) && unverifiedEchoDraft.blocksSend,
                  "Failed-echo R2DraftState cannot be unlocked by post-draft observation alone; blocksSend stays true")

        // 6b. Independent SendAttemptLedger survives normal clicks/scrolls, blocks duplicate resend across steered/continuation turns using preserved logicalTaskID!
        var ledger = SendAttemptLedger()
        let taskA = UUID()
        let taskB = UUID()
        let scope = SendAttemptLedger.scopeKey(pid: 700, windowTitle: "微信", text: "晚上见")
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        try check(!ledger.hasDuplicateSend(scopeKey: scope, logicalTaskID: taskA, now: t0),
                  "Fresh SendAttemptLedger allows first send")
        ledger.recordSend(scopeKey: scope, logicalTaskID: taskA, now: t0)
        // Steered continuation preserves `logicalTaskID == taskA` via OpaqueTaskContext / Session.activeLogicalSendTaskID
        let ctx = OpaqueTaskContext(
            pid: obsAlice.pid,
            windowID: obsAlice.windowID,
            windowBounds: obsAlice.effectiveWindowBounds,
            headerFingerprint: fpAlice,
            editorBand: editorBand,
            recipientCue: "张三",
            pendingDraft: "晚上见",
            executedSummary: "给张三发消息说晚上见",
            savedAt: t0,
            logicalSendTaskID: taskA
        )
        try check(ledger.hasDuplicateSend(scopeKey: scope, logicalTaskID: ctx.logicalSendTaskID, now: t0.addingTimeInterval(15)),
                  "SendAttemptLedger must block duplicate send across steered continuation using preserved logicalTaskID")
        try check(!ledger.hasDuplicateSend(scopeKey: scope, logicalTaskID: taskB, now: t0.addingTimeInterval(15)),
                  "SendAttemptLedger allows a brand-new standalone logical send task (rotated logicalTaskID)")
        try check(!ledger.hasDuplicateSend(scopeKey: scope, logicalTaskID: taskA, now: t0.addingTimeInterval(95)),
                  "SendAttemptLedger expires entries after 90s TTL")

        // 6c. Cross-turn OpaqueTaskContext: matches(frame:) validates headerFingerprint, 5-HID idle, AND TTL <= 180s!
        let idleHID: (CGEventType) -> Double = { _ in 999.0 }
        try check(ctx.matches(frame: obsAlice, now: t0.addingTimeInterval(10), secondsSinceEvent: idleHID),
                  "OpaqueTaskContext matches same window, unchanged headerFingerprint, idle HID, within 180s TTL")
        try check(ctx.matches(frame: obsAliceBadge, now: t0.addingTimeInterval(10), secondsSinceEvent: idleHID),
                  "OpaqueTaskContext tolerates left-sidebar badge via HeaderVisualFingerprint")
        try check(!ctx.matches(frame: obsBob, now: t0.addingTimeInterval(10), secondsSinceEvent: idleHID),
                  "OpaqueTaskContext fails to match when right-header recipient changed")
        try check(!ctx.matches(frame: obsAlice, now: t0.addingTimeInterval(185), secondsSinceEvent: idleHID),
                  "OpaqueTaskContext fails to match after 180s TTL expires")
        try check(!ctx.matches(frame: obsZeroWin, now: t0.addingTimeInterval(10), secondsSinceEvent: idleHID),
                  "OpaqueTaskContext fails closed when saved headerFingerprint is non-nil and current is nil")
        for activeType in OpaqueTaskContext.interactiveHIDEventTypes {
            try check(
                !ctx.matches(
                    frame: obsAlice,
                    now: t0.addingTimeInterval(10),
                    secondsSinceEvent: { type in type == activeType ? 1.5 : 999.0 }
                ),
                "OpaqueTaskContext.matches(frame:) must fail when physical HID \(activeType) occurred since savedAt"
            )
        }
        try check(
            ctx.matches(
                frame: obsAlice,
                now: t0.addingTimeInterval(10),
                secondsSinceEvent: { type in type == .mouseMoved ? 0.1 : 999.0 }
            ),
            "OpaqueTaskContext.matches(frame:) must ignore .mouseMoved"
        )
        // Flow B spatial ROI retention (`requireHIDIdle: false`): user manually clicked box / pressed PTT hotkey,
        // still preserves same-recipient editorBand for live Nyquist probe while STILL rejecting recipient swap & TTL expiry!
        let activeClickHID: (CGEventType) -> Double = { type in type == .leftMouseDown ? 1.0 : 999.0 }
        try check(
            ctx.matches(frame: obsAlice, now: t0.addingTimeInterval(10), requireHIDIdle: false, secondsSinceEvent: activeClickHID),
            "Flow B spatial ROI probe (requireHIDIdle: false) must survive user manual click / PTT hotkey on same chat"
        )
        try check(
            !ctx.matches(frame: obsBob, now: t0.addingTimeInterval(10), requireHIDIdle: false, secondsSinceEvent: activeClickHID),
            "Flow B spatial ROI probe (requireHIDIdle: false) MUST still reject recipient swap via HeaderVisualFingerprint"
        )
        try check(
            !ctx.matches(frame: obsAlice, now: t0.addingTimeInterval(185), requireHIDIdle: false, secondsSinceEvent: activeClickHID),
            "Flow B spatial ROI probe (requireHIDIdle: false) MUST still enforce 180s TTL"
        )

        // ConservativeR2SendPoint matches same window + headerFingerprint (tolerating left badge), rejects recipient swap
        let savedSendPt = ConservativeR2SendPoint(
            pid: obsAlice.pid,
            windowID: obsAlice.windowID,
            headerFingerprint: fpAlice,
            point: CGPoint(x: 960, y: 690)
        )
        try check(savedSendPt.matches(frame: obsAlice) && savedSendPt.matches(frame: obsAliceBadge),
                  "ConservativeR2SendPoint matches same chat surface")
        try check(!savedSendPt.matches(frame: obsBob),
                  "ConservativeR2SendPoint rejects recipient swap via headerFingerprint")

        try check(OpaqueTaskContext.isSameTargetContinuation("你直接发就行了，已经点击好了"),
                  "Same-target continuation phrase recognized")
        for swapPhrase in ["等一下，换成小李", "改成发给王五", "换个人发", "不对，算了", "停止"] {
            try check(
                OpaqueTaskContext.shouldDiscard(for: swapPhrase, previousGoal: "给张三发消息说晚上见"),
                "OpaqueTaskContext must discard immediately on '\(swapPhrase)'"
            )
            try check(
                !OpaqueTaskContext.isSameTargetContinuation(swapPhrase),
                "Swap/cancel phrase '\(swapPhrase)' must NEVER be treated as same-target continuation"
            )
        }

        // Verify ALL 5 interactive HID event types are checked and `.mouseMoved` is NEVER included!
        try check(
            OpaqueTaskContext.interactiveHIDEventTypes == [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel] &&
            !OpaqueTaskContext.interactiveHIDEventTypes.contains(.mouseMoved),
            "Hardware HID check must inspect exactly the 5 interactive types and NEVER .mouseMoved"
        )
        for activeType in OpaqueTaskContext.interactiveHIDEventTypes {
            let detected = OpaqueTaskContext.userInteractedViaHardwareHID(
                since: t0,
                now: t0.addingTimeInterval(5),
                secondsSinceEvent: { type in type == activeType ? 1.2 : 99.0 }
            )
            try check(detected, "Hardware HID detector must report interaction for \(activeType)")
        }
        let mouseMoveOnly = OpaqueTaskContext.userInteractedViaHardwareHID(
            since: t0,
            now: t0.addingTimeInterval(5),
            secondsSinceEvent: { type in type == .mouseMoved ? 0.1 : 99.0 }
        )
        try check(!mouseMoveOnly, "Hardware HID detector must ignore .mouseMoved")
    }

    // MARK: - 7. isPlausibleR2SendClick, resolvedModelEditorBounds, boundedComposeFallbackBand & windowScopedChange

    private static func testPlausibleR2SendClickBoundedFallbackAndEditorBounds() throws {
        // 7a. Session.isPlausibleR2SendClick
        let win = CGRect(x: 100, y: 80, width: 960, height: 640)        // x: 100..1060, y: 80..720
        let editorBand = CGRect(x: 380, y: 560, width: 540, height: 120) // x: 380..920,  y: 560..680

        // Positive: right / bottom-right send-button neighborhood
        try check(
            Session.isPlausibleR2SendClick(point: CGPoint(x: 970, y: 695), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: nil),
            "Bottom-right send button outside editorBand must be flagged as plausible R2 send click"
        )
        try check(
            Session.isPlausibleR2SendClick(point: CGPoint(x: 965, y: 620), editorBand: editorBand, windowBounds: win, target: "图标按钮", ocrLabel: "", thought: "点击右下角图标"),
            "Right-of-editor icon click must be flagged as plausible R2 send click"
        )
        // Negative: left-sidebar contact click (x < editorBand.minX)
        try check(
            !Session.isPlausibleR2SendClick(point: CGPoint(x: 240, y: 620), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: nil),
            "Left-sidebar contact click (x < editorBand.minX) must NEVER be flagged as send click"
        )
        // Negative: top search bar / chat header / message history (y < editorBand.minY - 24)
        try check(
            !Session.isPlausibleR2SendClick(point: CGPoint(x: 600, y: 110), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: nil),
            "Top header/search click (y < editorBand.minY - 24) must NEVER be flagged as send click"
        )
        try check(
            !Session.isPlausibleR2SendClick(point: CGPoint(x: 600, y: 400), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: nil),
            "Message history click above editorBand must NEVER be flagged as send click"
        )
        // Negative: inside editorBand
        try check(
            !Session.isPlausibleR2SendClick(point: CGPoint(x: 520, y: 610), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: nil),
            "Click inside editorBand must NEVER be flagged as send click"
        )
        // Negative: non-send UI indicators in target, ocrLabel, or thought
        let nonSendLabels = [
            "contact", "sidebar", "search", "close", "cancel", "emoji", "sticker",
            "attach", "file", "screenshot", "voice", "call", "history",
            "关闭", "取消", "搜索", "表情", "文件", "截图", "语音", "电话",
            "联系人", "聊天记录", "切换", "选择好友", "好友"
        ]
        for label in nonSendLabels {
            try check(
                !Session.isPlausibleR2SendClick(point: CGPoint(x: 970, y: 695), editorBand: editorBand, windowBounds: win, target: label, ocrLabel: nil, thought: nil),
                "target containing '\(label)' must reject isPlausibleR2SendClick"
            )
            try check(
                !Session.isPlausibleR2SendClick(point: CGPoint(x: 970, y: 695), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: label, thought: nil),
                "ocrLabel containing '\(label)' must reject isPlausibleR2SendClick"
            )
            try check(
                !Session.isPlausibleR2SendClick(point: CGPoint(x: 970, y: 695), editorBand: editorBand, windowBounds: win, target: nil, ocrLabel: nil, thought: "点击\(label)按钮"),
                "thought containing '\(label)' must reject isPlausibleR2SendClick"
            )
        }

        // 7b. Session.resolvedModelEditorBounds rejects [0,0,1000,1000], oversized width/height, >= 50% window area, tiny rects; accepts valid compose box!
        let standardObs = try makeObs(windowFrame: win)
        let fullWindowMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":500,"y":600,"editor_bounds":[0,0,1000,1000]}"#, coordinateSpace: .norm1000)
        try check(Session.resolvedModelEditorBounds(from: fullWindowMeta, in: standardObs) == nil,
                  "resolvedModelEditorBounds must reject [0,0,1000,1000] full-window bounds")

        let tooWideMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":500,"y":600,"editor_bounds":[100,700,800,850]}"#, coordinateSpace: .norm1000)
        // width = 0.70 * 1280 = 896 > 760
        try check(Session.resolvedModelEditorBounds(from: tooWideMeta, in: standardObs) == nil,
                  "resolvedModelEditorBounds must reject width > 760pt")

        let tooTallMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":500,"y":600,"editor_bounds":[400,200,700,650]}"#, coordinateSpace: .norm1000)
        // height = 0.45 * 800 = 360 > 280
        try check(Session.resolvedModelEditorBounds(from: tooTallMeta, in: standardObs) == nil,
                  "resolvedModelEditorBounds must reject height > 280pt")

        let smallWinObs = try makeObs(windowFrame: CGRect(x: 100, y: 80, width: 400, height: 300))
        // Clamped rect inside smallWinObs: x in [100..460] (w=360 <= 760), y in [140..340] (h=200 <= 280), area = 72000 >= 60000 (50% of 120000)!
        let halfAreaMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":250,"y":250,"editor_bounds":[78,175,359,425]}"#, coordinateSpace: .norm1000)
        try check(Session.resolvedModelEditorBounds(from: halfAreaMeta, in: smallWinObs) == nil,
                  "resolvedModelEditorBounds must reject rect occupying >= 50% of window area")

        let tinyMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":500,"y":600,"editor_bounds":[500,600,510,610]}"#, coordinateSpace: .norm1000)
        try check(Session.resolvedModelEditorBounds(from: tinyMeta, in: standardObs) == nil,
                  "resolvedModelEditorBounds must reject tiny rect (< 24x14pt)")

        let validMeta = ReplyStream.plannerMetadata(from: #"{"kind":"click","x":500,"y":600,"editor_bounds":[300,700,750,860]}"#, coordinateSpace: .norm1000)
        // width = 0.45 * 1280 = 576 (<= 760), height = 0.16 * 800 = 128 (<= 280), area = 73728 < 307200 (50% of 614400)
        let resolvedValid = Session.resolvedModelEditorBounds(from: validMeta, in: standardObs)
        try check(resolvedValid != nil && resolvedValid!.width <= 760 && resolvedValid!.height <= 280,
                  "resolvedModelEditorBounds must accept bounded valid compose box (got \(String(describing: resolvedValid)))")

        // 7c. Session.boundedComposeFallbackBand never returns full windowBounds and clamps <= 720x240pt
        let wideFallback = Session.boundedComposeFallbackBand(in: win)
        try check(!wideFallback.isEmpty && wideFallback != win && wideFallback.width <= 720.5 && wideFallback.height <= 240.5 &&
                  wideFallback.minX >= win.minX + win.width * 0.29 && wideFallback.maxY <= win.maxY + 0.5,
                  "boundedComposeFallbackBand on wide window must be right 70%, bottom 26%, clamped <= 720x240pt (got \(wideFallback))")
        let hugeWin = CGRect(x: 0, y: 0, width: 1600, height: 1000)
        let hugeFallback = Session.boundedComposeFallbackBand(in: hugeWin)
        try check(hugeFallback.width <= 720.5 && hugeFallback.height <= 240.5,
                  "boundedComposeFallbackBand on ultra-wide window must clamp <= 720x240pt (got \(hugeFallback))")

        // 7d. Session.windowScopedChange ignores noisy background desktop changes outside effectiveWindowBounds!
        let smallWin = CGRect(x: 200, y: 160, width: 480, height: 320) // canvas (100..340, 80..240)
        let desktopBase = Canvas(width: 640, height: 400, luma: 220)
        var desktopOutsideNoise = desktopBase
        desktopOutsideNoise.fillRect(x: 0, y: 0, w: 90, h: 400, luma: 20)    // loud video left of window
        desktopOutsideNoise.fillRect(x: 360, y: 0, w: 280, h: 400, luma: 20) // loud video right of window
        var desktopInsideChange = desktopBase
        desktopInsideChange.fillRect(x: 120, y: 100, w: 180, h: 120, luma: 30) // pane change inside window

        let obsWinBase = try makeObs(windowFrame: smallWin, image: try desktopBase.makeImage())
        let obsWinOutside = try makeObs(windowFrame: smallWin, image: try desktopOutsideNoise.makeImage())
        let obsWinInside = try makeObs(windowFrame: smallWin, image: try desktopInsideChange.makeImage())

        let outsideChange = Session.windowScopedChange(before: obsWinBase, after: obsWinOutside)
        let insideChange = Session.windowScopedChange(before: obsWinBase, after: obsWinInside)
        try check(outsideChange < 0.0005,
                  "windowScopedChange must ignore desktop noise outside effectiveWindowBounds (got \(outsideChange))")
        try check(insideChange > 0.05,
                  "windowScopedChange must detect pane changes inside effectiveWindowBounds (got \(insideChange))")
    }
}
