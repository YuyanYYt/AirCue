import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Wave 18 (CP5.1 Turbo Hotfix — Empty-Desktop Fallback, KV-Preserving Format Retry & Diagnostics,
/// Cross-Session EpochClaimLedger Reset, TurboPrivacyPolicy End-to-End Wiring, and Combo-Key Normalization)
/// 100% deterministic offline verification suite covering all 5 CP5.1 fixes.
@MainActor
enum LiveWave18CP51HotfixTests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave18CP51HotfixTests failed: \(message)") }
    }

    static func run() async throws {
        defer { VisualSearch.clearCache(reason: "cp51_test_cleanup") }
        try check(!TurboPrivacyPolicy.isRuntimeUnrestricted, "offline tests must start with TurboPrivacyPolicy.isRuntimeUnrestricted == false")

        try await test1EmptyDesktopSurfaceAndScrollRecenter()
        try test2RustParseDiagnosticsReplyStreamAndColorHex()
        try test3EpochClaimLedgerCrossSessionResetAndFencing()
        try test4TurboPrivacyPolicyEndToEndIsolation()
        try test5ComboKeyNormalizationAndBlockedChords()

        try check(!TurboPrivacyPolicy.isRuntimeUnrestricted, "TurboPrivacyPolicy.isRuntimeUnrestricted must be restored to false after test suite")
        print("PASS LiveWave18CP51HotfixTests (5 CP5.1 Hotfix Pillars)")
    }

    // MARK: - Synthetic Image & Observation Fixtures

    nonisolated private static func makeStructuredImage(
        width: Int = 320,
        height: Int = 200,
        baseLuma: UInt8 = 210,
        stripeLuma: UInt8 = 45
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isStripe = (y % 20) < 6 && y >= 16 && y < height - 10
            for x in 0..<width {
                let luma: UInt8 = (isStripe && (x % 28) < 14) ? stripeLuma : baseLuma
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

    nonisolated private static func makeBlankImage(width: Int = 2, height: Int = 2) throws -> CGImage {
        let rgba = [UInt8](repeating: 0, count: width * height * 4)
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
            throw DiveError("failed to synthesize \(width)x\(height) blank CGImage")
        }
        return cg
    }

    nonisolated private static func makeObservation(
        pid: pid_t = 4242,
        bundle: String = "com.example.app",
        name: String = "ExampleApp",
        windowID: CGWindowID = 777,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900),
        windowBounds: CGRect? = CGRect(x: 200, y: 120, width: 800, height: 600),
        ax: AXContext? = nil,
        image: CGImage? = nil,
        limitedSharing: Bool = false,
        isDesktop: Bool = true
    ) throws -> Observation {
        let img = try image ?? makeStructuredImage()
        let pic = try Picture(img, quality: 0.72)
        let axCtx = ax ?? AXContext(
            windowTitle: "Main Window",
            windowFrame: windowBounds ?? bounds,
            items: [],
            focusedRole: "AXTextField",
            secure: false,
            focusedFrame: CGRect(x: 240, y: 200, width: 320, height: 36),
            axReadable: true,
            axFocusQueryClean: true
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: axCtx,
            picture: pic,
            captured: Date(),
            captureRoute: "SC.desktop",
            limitedSharing: limitedSharing,
            isDesktop: isDesktop,
            isIsolatedUnderlay: false,
            windowBounds: windowBounds
        )
    }

    // MARK: - Pillar 1: Issue #1 (Empty-Desktop Fallback, currentSurfaceResult, noWindow, & Scroll Recenter)

    private static func test1EmptyDesktopSurfaceAndScrollRecenter() async throws {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)

        // 1a. LiveSceneSampler.selectSurface returns .failure(.noWindow) on empty desktop (behind AirCue menu or behind regular app)
        let ownPID: pid_t = 9001
        let emptyBehindMenu = LiveSceneSampler.selectSurface(
            frontPID: ownPID,
            frontBundle: "com.aircue.mac",
            ownPID: ownPID,
            windows: [],
            shareableApp: { _ in true },
            display: { _ in display }
        )
        guard case .failure(.noWindow) = emptyBehindMenu else {
            throw DiveError("expected .failure(.noWindow) on empty desktop behind own menu, got \(emptyBehindMenu)")
        }

        let emptyBehindFinder = LiveSceneSampler.selectSurface(
            frontPID: 1002,
            frontBundle: "com.apple.finder",
            ownPID: ownPID,
            windows: [],
            shareableApp: { _ in true },
            display: { _ in display }
        )
        guard case .failure(.noWindow) = emptyBehindFinder else {
            throw DiveError("expected .failure(.noWindow) on empty desktop behind Finder, got \(emptyBehindFinder)")
        }

        // 1b. Protected underlay (sharingState == 0) fails closed when privacy enforced, succeeds under TurboPrivacyPolicy unrestricted
        let unsharedRow: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(2005),
            kCGWindowNumber as String: CGWindowID(555),
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowSharingState as String: 0,
            kCGWindowBounds as String: [
                "X": 100.0, "Y": 100.0, "Width": 800.0, "Height": 600.0
            ] as [String: Any]
        ]
        let enforcedUnderlay = LiveSceneSampler.selectSurface(
            frontPID: ownPID,
            frontBundle: "com.aircue.mac",
            ownPID: ownPID,
            windows: [unsharedRow],
            shareableApp: { _ in true },
            display: { _ in display }
        )
        guard case .failure(.protectedUnderlay) = enforcedUnderlay else {
            throw DiveError("expected .failure(.protectedUnderlay) when privacy enforced, got \(enforcedUnderlay)")
        }
        try TurboPrivacyPolicy.withUnrestrictedForTesting(true) {
            let turboUnderlay = LiveSceneSampler.selectSurface(
                frontPID: ownPID,
                frontBundle: "com.aircue.mac",
                ownPID: ownPID,
                windows: [unsharedRow],
                shareableApp: { _ in true },
                display: { _ in display }
            )
            guard case .success(let surf) = turboUnderlay, surf.pid == 2005 else {
                throw DiveError("expected .success(pid=2005) under TurboPrivacyPolicy unrestricted, got \(turboUnderlay)")
            }
        }

        // 1c. LiveSceneSampler.currentSurfaceResult() contract: .unavailable when stopped or foreground==nil, .success when active
        let surface = LiveSceneSampler.Surface(
            pid: 4242,
            window: 777,
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600),
            display: display
        )
        let obs = try makeObservation(pid: 4242, windowID: 777, bounds: display, windowBounds: surface.bounds)
        var currentSurf: LiveSceneSampler.Surface? = nil
        let sampler = LiveSceneSampler(
            capture: { _, _, _ in obs },
            foreground: { currentSurf }
        )
        if case .failure(.unavailable) = sampler.currentSurfaceResult() {
            // ok when stopped
        } else {
            throw DiveError("stopped LiveSceneSampler must return .failure(.unavailable)")
        }
        sampler.startPrefetch(prefs: Preferences())
        if case .failure(.unavailable) = sampler.currentSurfaceResult() {
            // ok when foreground is nil
        } else {
            throw DiveError("started LiveSceneSampler with nil foreground must return .failure(.unavailable)")
        }
        currentSurf = surface
        guard case .success(let resolved) = sampler.currentSurfaceResult(), resolved == surface else {
            throw DiveError("started LiveSceneSampler with valid foreground must return .success(surface)")
        }
        sampler.stop()

        // 1d. Session.recenteredScrollAction recenters default (500,500) desktop scroll onto active window center
        let subWinFrame = try makeObservation(
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            windowBounds: CGRect(x: 600, y: 200, width: 400, height: 400),
            isDesktop: true
        )
        let defaultScroll = try Core.parse(#"{"kind":"scroll","dy":-300}"#)
        try check(defaultScroll.x == 500 && defaultScroll.y == 500, "Rust default scroll must populate (500,500)")
        let recentered = Session.recenteredScrollAction(defaultScroll, in: subWinFrame)
        try check(recentered.x == 800 && recentered.y == 400, "default (500,500) scroll must recenter to active window center (800,400), got (\(String(describing: recentered.x)), \(String(describing: recentered.y)))")

        // Explicit non-(500,500) coordinates must NEVER be overwritten
        let explicitScroll = try Core.parse(#"{"kind":"scroll","x":120,"y":240,"dy":-300}"#)
        let untouched = Session.recenteredScrollAction(explicitScroll, in: subWinFrame)
        try check(untouched.x == 120 && untouched.y == 240, "explicit scroll coords must remain untouched")

        // Full-screen window bounds keep (500,500) unchanged
        let fullFrame = try makeObservation(
            bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            windowBounds: CGRect(x: 0, y: 0, width: 1000, height: 1000),
            isDesktop: true
        )
        let fullScroll = Session.recenteredScrollAction(defaultScroll, in: fullFrame)
        try check(fullScroll.x == 500 && fullScroll.y == 500, "full-screen scroll must keep (500,500)")
    }

    // MARK: - Pillar 2: Issue #2 (Rust compatible_diagnosed, ReplyStream diagnostics, Duplicate Keys, #RGB Hex)

    private static func test2RustParseDiagnosticsReplyStreamAndColorHex() throws {
        // 2a. Rust Core.parse compatible_diagnosed fixes
        let searchAliased = try Core.parse(#"{"kind":"search","query":"macOS Swift"}"#)
        try check(searchAliased.kind == .search && searchAliased.text == "macOS Swift", "search query->text coercion failed")

        let askAliased = try Core.parse(#"{"kind":"ask","summary":"要继续吗？"}"#)
        try check(askAliased.kind == .ask && askAliased.question == "要继续吗？", "ask summary->question coercion failed")

        let scrollDefault = try Core.parse(#"{"kind":"scroll","dy":-240}"#)
        try check(scrollDefault.kind == .scroll && scrollDefault.x == 500 && scrollDefault.y == 500 && scrollDefault.dy == -240,
                  "scroll omitted coords must default to (500,500)")

        var halfSpecifiedRejected = false
        do {
            _ = try Core.parse(#"{"kind":"scroll","x":300,"dy":-240}"#)
        } catch {
            halfSpecifiedRejected = true
        }
        try check(halfSpecifiedRejected, "scroll half-specified (x without y) must be rejected")

        let hoverCoerced = try Core.parse(#"{"kind":"hover","x":400,"y":500,"speed":1.5}"#)
        try check(hoverCoerced.kind == .move && hoverCoerced.x == 400 && hoverCoerced.y == 500 && hoverCoerced.speed == 1.5,
                  "hover->move with move-only speed failed")

        var speedOnClickRejected = false
        do {
            _ = try Core.parse(#"{"kind":"click","x":400,"y":500,"speed":1.5}"#)
        } catch {
            speedOnClickRejected = true
        }
        try check(speedOnClickRejected, "speed field on click (move-only) must be rejected")

        let annotateRGB = try Core.parse(##"{"kind":"annotate","shape":"box","x":100,"y":100,"w":200,"h":80,"color":"#f0A"}"##)
        try check(annotateRGB.kind == .annotate && annotateRGB.color == "#ff00aa", "Rust #RGB hex expansion failed: got \(String(describing: annotateRGB.color))")

        let withSiteStatus = try Core.parse(#"{"kind":"click","x":250,"y":350,"site_status":"matched"}"#)
        try check(withSiteStatus.kind == .click && withSiteStatus.x == 250 && withSiteStatus.y == 350,
                  "site_status companion field should be stripped cleanly")

        // Zero-PII diagnostic strings: bad payload containing secret/user text must NOT echo secret in error message
        do {
            _ = try Core.parse(#"{"kind":"click","x":100,"secret_payload":"sk-proj-SUPERSECRET123456789"}"#)
            throw DiveError("expected ModelFormatError for missing click y")
        } catch let err as ModelFormatError {
            try check(!err.description.contains("SUPERSECRET"), "Rust ModelFormatError must never echo PII/secret values: \(err.description)")
        }

        // 2b. ReplyStream.redactedFormatDiagnostic() + ModelFormatError.details propagation (zero PII, allowlisted raw_kind & schema_keys)
        var stream = ReplyStream(isToolMode: true)
        let badToolChunk: [String: Any] = [
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_diag_1",
                        "function": [
                            "name": "operate",
                            "arguments": #"{"kind":"custom_pii_action","x":100,"user_secret_key":"my_private_password_123","text":"hello_pii"}"#
                        ]
                    ]]
                ],
                "finish_reason": "tool_calls"
            ]]
        ]
        try stream.add(JSONSerialization.data(withJSONObject: badToolChunk))
        let diag = stream.redactedFormatDiagnostic()
        try check(diag["use_tools"] == "true", "diag use_tools should be true")
        try check(diag["tool_slots"] == "1", "diag tool_slots should be 1")
        try check(diag["raw_kind"] == "<unknown_ident>", "non-allowlisted raw_kind must be masked to <unknown_ident>, got \(diag["raw_kind"] ?? "nil")")
        try check(diag["unknown_key_count"] == "1", "unknown_key_count must count non-allowlisted key")
        let joinedDiag = diag.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
        try check(!joinedDiag.contains("user_secret_key") && !joinedDiag.contains("my_private_password") && !joinedDiag.contains("hello_pii") && !joinedDiag.contains("custom_pii_action"),
                  "redactedFormatDiagnostic must never leak unknown key names or raw values: \(joinedDiag)")

        do {
            _ = try stream.commands()
            throw DiveError("expected ModelFormatError from bad tool stream")
        } catch let err as ModelFormatError {
            try check(!err.details.isEmpty, "ModelFormatError thrown from ReplyStream.commands() must carry diagnostic details")
            try check(err.details["use_tools"] == "true" && err.details["raw_kind"] == "<unknown_ident>",
                      "ModelFormatError.details mismatch: \(err.details)")
        }

        // 2c. Duplicate JSON keys & deep nesting guard via ReplyStream.sanitizeOperateArguments / commands()
        // Sibling keys (`from.x` / `to.x`) MUST be allowed!
        let dragSibling = #"{"kind":"drag","from":{"x":100,"y":200},"to":{"x":500,"y":600}}"#
        let sanitizedDrag = ReplyStream.sanitizeOperateArguments(dragSibling)
        let parsedDrag = try Core.parse(sanitizedDrag)
        try check(parsedDrag.kind == .drag && parsedDrag.from?.x == 100 && parsedDrag.to?.x == 500,
                  "sibling keys from.x / to.x must be allowed")

        // Same-object duplicate keys MUST be rejected!
        var dupStream = ReplyStream(isToolMode: true)
        let dupChunk: [String: Any] = [
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_dup_1",
                        "function": [
                            "name": "operate",
                            "arguments": #"{"kind":"click","x":100,"x":200,"y":300}"#
                        ]
                    ]]
                ],
                "finish_reason": "tool_calls"
            ]]
        ]
        try dupStream.add(JSONSerialization.data(withJSONObject: dupChunk))
        var dupRejected = false
        do {
            _ = try dupStream.commands()
        } catch {
            dupRejected = true
        }
        try check(dupRejected, "same-object duplicate JSON keys must be rejected")

        // Nested depth > 64 MUST be rejected by hasDuplicateJSONKeys depth fence!
        let deepOpen = String(repeating: #"{"a":"#, count: 70)
        let deepClose = String(repeating: "}", count: 70)
        let deepJSON = deepOpen + "1" + deepClose
        var deepStream = ReplyStream(isToolMode: true)
        let deepChunk: [String: Any] = [
            "choices": [[
                "delta": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_deep_1",
                        "function": [
                            "name": "operate",
                            "arguments": deepJSON
                        ]
                    ]]
                ],
                "finish_reason": "tool_calls"
            ]]
        ]
        try deepStream.add(JSONSerialization.data(withJSONObject: deepChunk))
        var deepRejected = false
        do {
            _ = try deepStream.commands()
        } catch {
            deepRejected = true
        }
        try check(deepRejected, "JSON nested depth > 64 must be rejected cleanly")

        // 2d. AnnotationStore.parseExplicitColor & OverlayPalette #RGB expansion
        try check(AnnotationStore.parseExplicitColor("#f0a") == "#ff00aa", "AnnotationStore.parseExplicitColor #f0a -> #ff00aa")
        try check(AnnotationStore.parseExplicitColor("#ABC") == "#aabbcc", "AnnotationStore.parseExplicitColor #ABC -> #aabbcc")
        try check(AnnotationStore.parseExplicitColor("#123456") == "#123456", "AnnotationStore.parseExplicitColor 6-digit hex")
        try check(AnnotationStore.parseExplicitColor("#12") == nil, "AnnotationStore.parseExplicitColor rejects invalid 2-digit hex")
        try check(AnnotationStore.parseExplicitColor("#12345") == nil, "AnnotationStore.parseExplicitColor rejects invalid 5-digit hex")
        try check(AnnotationStore.canonicalColor("#0f8") == "#00ff88", "AnnotationStore.canonicalColor #0f8 -> #00ff88")
    }

    // MARK: - Pillar 3: Issue #3 (EpochClaimLedger Cross-Session Reset & Scope Fencing)

    private static func test3EpochClaimLedgerCrossSessionResetAndFencing() throws {
        let ledger = EpochClaimLedger()
        let scope1 = "session-1#1"
        let scope2 = "session-2#2"
        let plan1 = UUID()
        let plan2 = UUID()

        // 3a. Session 1 claims epoch 1, binds delegation ID, and starts streaming slot 0 on plan1
        let claim1 = ledger.tryClaimEpoch(1, committedText: "打开日历", boundDelegationID: "del-s1", sessionScope: scope1)
        try check(claim1.isClaimed, "session 1 epoch 1 must be claimed")
        try check(ledger.isEpochClaimed(1, sessionScope: scope1), "epoch 1 must be claimed in scope1")
        try check(ledger.claimStreamingSlot(planID: plan1, slotIndex: 0, epoch: 1), "slot 0 of plan1 in epoch 1 must be claimed")

        // Duplicate claim in same scope returns .duplicate
        let dup1 = ledger.tryClaimEpoch(1, committedText: "打开日历", boundDelegationID: "del-s1", sessionScope: scope1)
        guard case .duplicate = dup1 else {
            throw DiveError("duplicate claim in same scope must return .duplicate")
        }

        // 3b. Cross-session reset to scope2 preserves streamingCursors while detaching old cursor epoch!
        ledger.resetEpochClaims(newScope: scope2)
        try check(ledger.consumedSlotCount(planID: plan1) == 1, "resetEpochClaims must preserve existing streamingCursors")
        try check(ledger.streamingCursor(for: plan1)?.epoch == 0, "resetEpochClaims must detach old streamingCursor epoch to 0")

        // Aborting all streaming plans in Session 2 MUST NOT poison Session 2's epoch 1!
        ledger.abortAllStreamingPlans()
        try check(ledger.isStreamingPlanAborted(planID: plan1), "plan1 should be aborted")
        let claim2 = ledger.tryClaimEpoch(1, committedText: "打开备忘录", boundDelegationID: "del-s2", sessionScope: scope2)
        try check(claim2.isClaimed, "fresh epoch 1 in Session 2 must succeed even after abortAllStreamingPlans() on detached Session 1 cursor")
        try check(ledger.claimStreamingSlot(planID: plan2, slotIndex: 0, epoch: 1),
                  "fresh streaming slot 0 on epoch 1 in Session 2 must NOT be poisoned by Session 1 abortAllStreamingPlans()")

        // 3c. Stale retired sessionScope MUST be rejected with .staleEpoch and MUST NOT wipe active scope2!
        let staleRetry = ledger.tryClaimEpoch(2, committedText: "迟到旧事件", sessionScope: scope1)
        guard case .staleEpoch = staleRetry else {
            throw DiveError("retired sessionScope must be rejected with .staleEpoch, got \(staleRetry)")
        }
        try check(ledger.isEpochClaimed(1, sessionScope: scope2), "stale retired scope event must NOT wipe active scope2 claims")
        try check(!ledger.isEpochClaimed(1, sessionScope: scope1), "isEpochClaimed must return false for retired scope1")
        try check(ledger.bindDelegationID("late-del-s1", toEpoch: 1, sessionScope: scope1) == nil,
                  "bindDelegationID must reject retired scope1")

        // 3d. Invalid epoch <= 0 MUST be rejected BEFORE causing any scope transition!
        let badEpochNewScope = ledger.tryClaimEpoch(0, committedText: "invalid", sessionScope: "session-3#3")
        guard case .staleEpoch = badEpochNewScope else {
            throw DiveError("epoch <= 0 must be rejected with .staleEpoch")
        }
        try check(ledger.isEpochClaimed(1, sessionScope: scope2),
                  "invalid epoch <= 0 with new scope must NOT wipe active scope2")
        let negEpoch = ledger.tryClaimEpoch(-5, committedText: "invalid", sessionScope: "session-4#4")
        guard case .staleEpoch = negEpoch else {
            throw DiveError("negative epoch must be rejected with .staleEpoch")
        }
        try check(ledger.isEpochClaimed(1, sessionScope: scope2),
                  "negative epoch must NOT wipe active scope2")
    }

    // MARK: - Pillar 4: Issue #4 (TurboPrivacyPolicy End-to-End Isolation & Security Floor Preservation)

    private static func test4TurboPrivacyPolicyEndToEndIsolation() throws {
        let secureAX = AXContext(
            windowTitle: "登录密码 - Incognito",
            windowFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            items: [
                AXItem(id: 1, role: kAXSecureTextFieldSubrole, label: "密码", frame: CGRect(x: 200, y: 200, width: 220, height: 32), canPress: false),
                AXItem(id: 2, role: "AXButton", label: "关闭", frame: CGRect(x: 108, y: 108, width: 16, height: 16), canPress: true)
            ],
            focusedRole: kAXSecureTextFieldSubrole,
            secure: true,
            focusedFrame: CGRect(x: 200, y: 200, width: 220, height: 32),
            axReadable: true,
            axFocusQueryClean: true
        )
        let structuredSecureObs = try makeObservation(
            bundle: "com.1password.mac",
            name: "1Password",
            ax: secureAX,
            limitedSharing: true
        )
        let dummyBlankObs = try makeObservation(
            bundle: "com.example.app",
            name: "BlankApp",
            image: try makeBlankImage(width: 2, height: 2),
            limitedSharing: true
        )

        let sweepBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let vaultRow: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(5050),
            kCGWindowNumber as String: CGWindowID(888),
            kCGWindowLayer as String: 0,
            kCGWindowAlpha as String: 1.0,
            kCGWindowSharingState as String: 1,
            kCGWindowBounds as String: ["X": 100.0, "Y": 100.0, "Width": 500.0, "Height": 400.0] as [String: Any]
        ]

        let vaultApp = AppTarget(id: "com.1password.mac", name: "1Password", path: URL(fileURLWithPath: "/Applications/1Password.app"))
        let selfApp = AppTarget(id: "com.aircue.mac", name: "AirCue", path: URL(fileURLWithPath: "/Applications/AirCue.app"))
        let regularApp = AppTarget(id: "com.example.notes", name: "Notes", path: URL(fileURLWithPath: "/Applications/Notes.app"))
        let catalogApps = [vaultApp, selfApp, regularApp]

        let beforeSecureAX = AXContext(
            windowTitle: "登录密码 - Incognito",
            windowFrame: CGRect(x: 100, y: 100, width: 800, height: 600),
            items: secureAX.items,
            focusedRole: "AXWindow",
            secure: false,
            focusedFrame: nil,
            axReadable: true,
            axFocusQueryClean: true
        )
        let beforeSecureObs = try makeObservation(
            bundle: "com.1password.mac",
            name: "1Password",
            ax: beforeSecureAX,
            limitedSharing: false
        )
        let clickSecure = Action(kind: .clickElement, id: 1)
        let typePass = Action(kind: .text, text: "hello_turbo")

        // 4a. Default enforced mode (TurboPrivacyPolicy.withUnrestrictedForTesting(false))
        try TurboPrivacyPolicy.withUnrestrictedForTesting(false) {
            try check(TurboPrivacyPolicy.isPrivacyEnforced, "privacy must be enforced under false")
            try check(PrivacySurfacePolicy.isProtectedSystemAuthBundle("com.apple.SecurityAgent"), "auth bundle enforced")
            try check(PrivacySurfacePolicy.isSensitiveTitle("支付密码确认"), "sensitive title enforced")
            try check(PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: "com.google.Chrome", title: "Google - Incognito"), "incognito enforced")
            try check(PrivacySurfacePolicy.isEphemeralOnly(frame: structuredSecureObs, checkLiveSecureInput: false), "ephemeralOnly enforced")
            try check(EpisodicFrameArchive.isProtectedVaultBundle("com.1password.mac"), "vault bundle enforced")
            try check(TextInputGate.isHighRiskOpaqueEnvironment(bundle: "com.apple.Terminal", windowTitle: "zsh"), "high-risk opaque enforced")
            try check(!TextInputGate.isEditableFocus(in: structuredSecureObs, secureEventInput: true), "secure editable focus blocked when enforced")
            let gateDeny = TextInputGate.evaluate(text: "hello", in: structuredSecureObs, license: nil, secureEventInput: true)
            try check(!gateDeny.allowed, "TextInputGate.evaluate must deny secure input when enforced")
            try check(secureAX.items[0].isProtectedInput && !secureAX.items[0].isEditableInput, "AXSecureTextField protected when enforced")
            try check(structuredSecureObs.effectiveLimitedSharing, "effectiveLimitedSharing true when enforced")
            try check(dummyBlankObs.effectiveLimitedSharing, "2x2 blank effectiveLimitedSharing true when enforced")

            let sweepEnforced = VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                rows: [vaultRow],
                ownPID: 9999,
                displayBounds: sweepBounds,
                appLookup: { _ in ("com.1password.mac", true) }
            )
            try check(!sweepEnforced, "VisibleWindowPrivacySweep must block vault window when enforced")

            let staged = StagedSpeculativePlan(
                utteranceID: 1,
                revision: 1,
                partialText: "点一下",
                actions: [Action(kind: .click, x: 300, y: 300)],
                expectedKVGeneration: 1,
                capturedFrameDigest: structuredSecureObs.picture.sample,
                targetPID: 4242,
                targetWindowID: 777,
                targetBounds: structuredSecureObs.effectiveWindowBounds,
                gateGeneration: 1,
                surfaceSeq: 1,
                endpointKey: "https://api.example.com"
            )
            let valCtx = SpeculativeCommitValidator.ValidationContext(
                finalUtterance: "点一下",
                currentEpoch: LedgerEpoch(utteranceID: 1, revision: 1, gateID: UUID(), pauseNumber: 0, windowTopologySeq: 1, focusSeq: 1),
                currentGateGeneration: 1,
                currentSurfaceSeq: 1,
                currentPID: 4242,
                currentWindowID: 777,
                currentBounds: structuredSecureObs.effectiveWindowBounds,
                currentFrameDigest: structuredSecureObs.picture.sample,
                isEphemeralSurface: true,
                isSecureEventInput: true,
                targetInProtectedOrWindowControlRect: false
            )
            if case .reject(.g4EphemeralSurface) = SpeculativeCommitValidator.validate(plan: staged, context: valCtx) {
                // expected
            } else {
                throw DiveError("SpeculativeCommitValidator must reject ephemeral surface when enforced")
            }

            let vaultRev = try Core.review(LocalReview(
                action: Action(kind: .text, text: "hello"),
                bundle: "com.1password.mac",
                role: kAXSecureTextFieldSubrole,
                label: "",
                secure: true,
                strict: false,
                expected_app: true,
                explicit_text: true,
                turbo_unrestricted: TurboPrivacyPolicy.isRuntimeUnrestricted
            ))
            try check(vaultRev.decision == .block, "Core.review must block vault/secure when turbo_unrestricted == false")

            // AppInventory (offered apps) excludes credential vault & AirCue self-app when privacy enforced
            let offeredEnforced = AppInventory(catalogApps)
            try check((try? offeredEnforced.resolve("Notes", in: catalogApps)) == regularApp, "AppInventory includes regular app when enforced")
            try check((try? offeredEnforced.resolve("1Password", in: catalogApps)) == nil, "AppInventory must exclude vault app when enforced")
            try check((try? offeredEnforced.resolve("AirCue", in: catalogApps)) == nil, "AppInventory must always exclude com.aircue.mac")

            // ActionBatch blocks [click, text] into focused AXSecureTextField when privacy enforced
            var batchEnforced = ActionBatch(actions: [clickSecure, typePass], in: beforeSecureObs, gateGeneration: 1, secureEventInput: false)
            let fbEnforced = ActionFeedback.compare(before: beforeSecureObs, after: structuredSecureObs, action: clickSecure)
            _ = batchEnforced?.observed(fbEnforced, action: clickSecure)
            try check(batchEnforced?.next(in: structuredSecureObs, currentGateGeneration: 1, secureEventInput: false) == nil,
                      "ActionBatch must block focused AXSecureTextField micro-batch step when enforced")
        }

        // 4b. Turbo unrestricted mode (TurboPrivacyPolicy.withUnrestrictedForTesting(true))
        try TurboPrivacyPolicy.withUnrestrictedForTesting(true) {
            try check(TurboPrivacyPolicy.isRuntimeUnrestricted && !TurboPrivacyPolicy.isPrivacyEnforced, "turbo unrestricted flag active")
            try check(!TurboPrivacyPolicy.isLiveSecureInputBlocked(), "isLiveSecureInputBlocked must be false under turbo")
            try check(!PrivacySurfacePolicy.isProtectedSystemAuthBundle("com.apple.SecurityAgent"), "auth bundle unblocked under turbo")
            try check(!PrivacySurfacePolicy.isSensitiveTitle("支付密码确认"), "sensitive title unblocked under turbo")
            try check(!PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: "com.google.Chrome", title: "Google - Incognito"), "incognito unblocked under turbo")
            try check(!PrivacySurfacePolicy.isEphemeralOnly(frame: structuredSecureObs, checkLiveSecureInput: true), "ephemeralOnly unblocked under turbo")
            try check(!EpisodicFrameArchive.isProtectedVaultBundle("com.1password.mac"), "vault bundle unblocked under turbo")
            try check(!TextInputGate.isHighRiskOpaqueEnvironment(bundle: "com.apple.Terminal", windowTitle: "zsh"), "high-risk opaque unblocked under turbo")
            try check(TextInputGate.isEditableFocus(in: structuredSecureObs, secureEventInput: true), "AXSecureTextField editable under turbo")
            let gateAllow = TextInputGate.evaluate(text: "hello", in: structuredSecureObs, license: nil, secureEventInput: true)
            try check(gateAllow.allowed, "TextInputGate.evaluate must allow AXSecureTextField + secureEventInput under turbo")
            try check(!secureAX.items[0].isProtectedInput && secureAX.items[0].isEditableInput, "AXSecureTextField editable & non-protected under turbo")
            try check(!structuredSecureObs.effectiveLimitedSharing, "real structured frame effectiveLimitedSharing must be false under turbo")
            try check(dummyBlankObs.effectiveLimitedSharing, "2x2 blank dummy frame MUST still be blocked by effectiveLimitedSharing under turbo!")

            if !AudioInputGuard.shared.isScreenLocked {
                let sweepTurbo = VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                    rows: [vaultRow],
                    ownPID: 9999,
                    displayBounds: sweepBounds,
                    appLookup: { _ in ("com.1password.mac", true) }
                )
                try check(sweepTurbo, "VisibleWindowPrivacySweep must allow display when unrestricted & unlocked")
            }

            let staged = StagedSpeculativePlan(
                utteranceID: 2,
                revision: 1,
                partialText: "点一下按钮",
                actions: [Action(kind: .click, x: 300, y: 300)],
                expectedKVGeneration: 1,
                capturedFrameDigest: structuredSecureObs.picture.sample,
                targetPID: 4242,
                targetWindowID: 777,
                targetBounds: structuredSecureObs.effectiveWindowBounds,
                gateGeneration: 1,
                surfaceSeq: 1,
                endpointKey: "https://api.example.com"
            )
            let valCtxAllowed = SpeculativeCommitValidator.ValidationContext(
                finalUtterance: "点一下按钮",
                currentEpoch: LedgerEpoch(utteranceID: 2, revision: 1, gateID: UUID(), pauseNumber: 0, windowTopologySeq: 1, focusSeq: 1),
                currentGateGeneration: 1,
                currentSurfaceSeq: 1,
                currentPID: 4242,
                currentWindowID: 777,
                currentBounds: structuredSecureObs.effectiveWindowBounds,
                currentFrameDigest: structuredSecureObs.picture.sample,
                isEphemeralSurface: true,
                isSecureEventInput: true,
                targetInProtectedOrWindowControlRect: false
            )
            if case .commit = SpeculativeCommitValidator.validate(plan: staged, context: valCtxAllowed) {
                // expected under turbo
            } else {
                throw DiveError("SpeculativeCommitValidator must commit when ephemeral/secure bypassed under turbo")
            }

            // Window control rect MUST still reject even under turbo!
            let valCtxWinCtrl = SpeculativeCommitValidator.ValidationContext(
                finalUtterance: "点一下按钮",
                currentEpoch: LedgerEpoch(utteranceID: 2, revision: 1, gateID: UUID(), pauseNumber: 0, windowTopologySeq: 1, focusSeq: 1),
                currentGateGeneration: 1,
                currentSurfaceSeq: 1,
                currentPID: 4242,
                currentWindowID: 777,
                currentBounds: structuredSecureObs.effectiveWindowBounds,
                currentFrameDigest: structuredSecureObs.picture.sample,
                isEphemeralSurface: false,
                isSecureEventInput: false,
                targetInProtectedOrWindowControlRect: true
            )
            if case .reject(.g4ProtectedOrWindowControlRect) = SpeculativeCommitValidator.validate(plan: staged, context: valCtxWinCtrl) {
                // expected: windowControl remains enforced!
            } else {
                throw DiveError("SpeculativeCommitValidator must still reject windowControl rect under turbo")
            }

            // Core.review(turbo_unrestricted: true): unblocks vault/secure, STILL blocks catastrophic shell & confirms irreversible payment label!
            let turboVaultRev = try Core.review(LocalReview(
                action: Action(kind: .text, text: "hello"),
                bundle: "com.1password.mac",
                role: kAXSecureTextFieldSubrole,
                label: "",
                secure: true,
                strict: false,
                expected_app: true,
                explicit_text: true,
                turbo_unrestricted: TurboPrivacyPolicy.isRuntimeUnrestricted
            ))
            try check(turboVaultRev.decision == .allow, "Core.review must allow vault/secure when turbo_unrestricted == true")

            let turboCatastrophicShell = try Core.review(LocalReview(
                action: Action(kind: .shell, command: "rm -rf /"),
                bundle: "com.apple.Terminal",
                role: "",
                label: "",
                secure: false,
                strict: false,
                expected_app: true,
                explicit_text: true,
                turbo_unrestricted: TurboPrivacyPolicy.isRuntimeUnrestricted
            ))
            try check(turboCatastrophicShell.decision == .block, "Core.review MUST still block catastrophic shell even under turbo_unrestricted")

            let turboPayment = try Core.review(LocalReview(
                action: Action(kind: .click, x: 500, y: 500),
                bundle: "com.example.shop",
                role: "AXButton",
                label: "确认支付",
                secure: false,
                strict: false,
                expected_app: true,
                explicit_text: false,
                turbo_unrestricted: TurboPrivacyPolicy.isRuntimeUnrestricted
            ))
            try check(turboPayment.decision == .confirm && turboPayment.effectiveRisk == .high,
                      "Core.review MUST still require high-risk confirm on 确认支付 even under turbo_unrestricted")

            // AppInventory (offered apps) includes credential vault under turbo while STILL excluding com.aircue.mac!
            let offeredTurbo = AppInventory(catalogApps)
            try check((try? offeredTurbo.resolve("1Password", in: catalogApps)) == vaultApp,
                      "AppInventory must include credential vault under TurboPrivacyPolicy unrestricted")
            try check((try? offeredTurbo.resolve("Notes", in: catalogApps)) == regularApp,
                      "AppInventory keeps regular apps under turbo")
            try check((try? offeredTurbo.resolve("AirCue", in: catalogApps)) == nil,
                      "AppInventory MUST still exclude com.aircue.mac even under turbo unrestricted")

            // ActionBatch allows [click, text] into focused AXSecureTextField under turbo unrestricted!
            var batchTurbo = ActionBatch(actions: [clickSecure, typePass], in: beforeSecureObs, gateGeneration: 1, secureEventInput: true)
            try check(batchTurbo != nil, "ActionBatch must initialize [click, text] on secure surface under turbo")
            let fbTurbo = ActionFeedback.compare(before: beforeSecureObs, after: structuredSecureObs, action: clickSecure)
            _ = batchTurbo?.observed(fbTurbo, action: clickSecure)
            let nextTurboStep = batchTurbo?.next(in: structuredSecureObs, currentGateGeneration: 1, secureEventInput: true)
            try check(nextTurboStep?.kind == .text && nextTurboStep?.text == "hello_turbo",
                      "ActionBatch must allow [click, text] on focused AXSecureTextField under turbo unrestricted, got \(String(describing: nextTurboStep))")
        }

        // Verify scope exit restored strict enforcement!
        try check(!TurboPrivacyPolicy.isRuntimeUnrestricted && TurboPrivacyPolicy.isPrivacyEnforced,
                  "TurboPrivacyPolicy must automatically restore enforced state after withUnrestrictedForTesting exits")
    }

    // MARK: - Pillar 5: Bonus Issue #5 (Combo-Key Normalization & Blocked Chords)

    private static func test5ComboKeyNormalizationAndBlockedChords() throws {
        let executor = InputExecutor(isolated: true)

        // 5a. Valid combo keys accepted by both Rust Core.parse and InputExecutor.shortcutEvents (parseShortcut)
        let validCases: [(json: String, expectedKeys: [String], rawKeys: [String])] = [
            (#"{"kind":"key","keys":["CMD+L"]}"#, ["CMD", "L"], ["CMD+L"]),
            (#"{"kind":"key","keys":["CMD++"]}"#, ["CMD", "="], ["CMD++"]),
            (#"{"kind":"key","keys":["CMD+="]}"#, ["CMD", "="], ["CMD+="]),
            (#"{"kind":"key","keys":["+"]}"#, ["="], ["+"]),
            (#"{"kind":"key","keys":["⌘+L"]}"#, ["CMD", "L"], ["⌘+L"])
        ]
        for tc in validCases {
            let act = try Core.parse(tc.json)
            try check(act.kind == .key && act.keys == tc.expectedKeys,
                      "Core.parse(\(tc.json)) expected \(tc.expectedKeys), got \(String(describing: act.keys))")
            let evs = try executor.shortcutEvents(tc.rawKeys)
            try check(!evs.isEmpty, "InputExecutor.shortcutEvents(\(tc.rawKeys)) must succeed")
        }

        // 5b. CMD+W maps cleanly to Close(tab)
        let closeTab = try Core.parse(#"{"kind":"key","keys":["CMD+W"]}"#)
        try check(closeTab.kind == .close && closeTab.close_target == "tab",
                  "CMD+W must normalize to Close(tab), got \(closeTab.kind) / \(String(describing: closeTab.close_target))")

        // 5c. Malformed plus combinations MUST be rejected by BOTH Core.parse AND InputExecutor.shortcutEvents
        for malformed in [["+++"], ["++"], ["CMD+++"], ["+L"], ["CMD++L"]] {
            let jsonArr = malformed.map { "\"\($0)\"" }.joined(separator: ",")
            let payload = #"{"kind":"key","keys":[\#(jsonArr)]}"#
            var rustRejected = false
            do {
                _ = try Core.parse(payload)
            } catch {
                rustRejected = true
            }
            try check(rustRejected, "Core.parse must reject malformed combo \(malformed)")

            var inputRejected = false
            do {
                _ = try executor.shortcutEvents(malformed)
            } catch {
                inputRejected = true
            }
            try check(inputRejected, "InputExecutor.shortcutEvents must reject malformed combo \(malformed)")
        }

        // 5d. Dangerous system/quit chords MUST remain blocked in Core.parse!
        for blocked in [
            #"{"kind":"key","keys":["CMD+Q"]}"#,
            #"{"kind":"key","keys":["CMD+ALT+ESC"]}"#,
            #"{"kind":"key","keys":["CMD+SHIFT+W"]}"#
        ] {
            var wasBlocked = false
            do {
                _ = try Core.parse(blocked)
            } catch {
                wasBlocked = true
            }
            try check(wasBlocked, "dangerous chord must stay blocked: \(blocked)")
        }
    }
}
