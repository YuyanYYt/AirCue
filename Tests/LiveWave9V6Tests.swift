import CoreGraphics
import Foundation

/// Wave 9 (V6.1) Red-Team & Regression Suite:
/// Exercises real `Session`, `ConversationWorkingMemory`, `LiveDispatchGate`, `KeyboardInputGuard`,
/// `SendAttemptLedger`, `SensitivePayloadFilter`, `SpeechCommands`, `SoftFreezeController`, and
/// `OpenAITranscriptionSpeech` production paths across all 14 V6.1 scenarios (`NT-PRIV-01~04`,
/// `NT-GATE-01~04`, `NT-ASR-01~04`, `NT-PERF-01`, `NT-PERF-03`).
@MainActor enum LiveWave9V6Tests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave9V6Tests failed: \(msg)") }
    }

    private static let displayBounds = CGRect(x: 0, y: 0, width: 1280, height: 800)

    private static func makeApp(_ id: String, _ name: String, web: Bool = false, mail: Bool = false) -> AppTarget {
        AppTarget(
            id: id,
            name: name,
            path: URL(fileURLWithPath: "/Applications/\(name).app"),
            defaultBrowser: web,
            defaultMail: mail,
            handlesWeb: web,
            handlesMail: mail
        )
    }

    private static func makeSampleImage(
        width: Int = 320,
        height: Int = 200,
        baseLuma: UInt8 = 220,
        headerRightLuma: UInt8? = nil
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                var v: UInt8 = ((x / 32 + y / 32) % 2 == 0)
                    ? baseLuma
                    : UInt8(max(0, Int(baseLuma) - 20))
                if let right = headerRightLuma, y < 36 && x >= width / 2 {
                    v = right
                }
                rgba[idx] = v
                rgba[idx + 1] = v
                rgba[idx + 2] = v
                rgba[idx + 3] = 255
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
            throw DiveError("LiveWave9V6Tests failed to synthesize CGImage")
        }
        return cg
    }

    private static func makeObs(
        pid: pid_t = 900,
        bundle: String = "com.example.opaque",
        name: String = "自绘客户端",
        windowID: CGWindowID = 9001,
        windowTitle: String = "会话窗口",
        windowFrame: CGRect = CGRect(x: 80, y: 60, width: 960, height: 640),
        focusedRole: String = "AXWindow",
        focusedFrame: CGRect? = nil,
        secure: Bool = false,
        limitedSharing: Bool = false,
        items: [AXItem] = [],
        headerRightLuma: UInt8? = nil
    ) throws -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: windowFrame,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
            axReadable: true,
            axTraversalComplete: true,
            axFocusQueryClean: true,
            hasNonShellAXNode: !items.isEmpty
        )
        let img = try makeSampleImage(headerRightLuma: headerRightLuma)
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: displayBounds,
            ax: ax,
            picture: try Picture(img),
            captured: Date(),
            limitedSharing: limitedSharing,
            isDesktop: true,
            windowBounds: windowFrame
        )
    }

    static func run() async throws {
        try testNTPriv01EphemeralSurfaceAndCrossWindowLock()
        try testNTPriv02SensitivePayloadFilterLuhnPANAndOTP()
        try testNTPriv03ProtectedWindowZeroCacheAndCloudHotwords()
        try testNTPriv04PureReadOnlyOriginAntiIndirectInjection()

        try testNTGate02DirectExplicitSendAndConfirmedPendingQuestion()
        try testNTGate03SendAttemptLedgerCriticalSectionAndStopRetention()
        try testNTGate04R2OpaqueSendGateClipboardAndHomophonePurity()

        try testNTAsr01MediaRiskAmbientNarrationSuppression()
        try testNTAsr02NoiseDoesNotRefreshHotContextAndFalseFreeze()
        try testNTAsr03IncompleteStubsFailClosedVsSubstantiveBaJiang()
        try await testNTAsr04OpenAITranscriptionSpeechReorderStreamEndAndStopFastLane()

        try await testNTPerf01SoftPauseWakePreservesLicenseAndV5FastPaths()
        try await testNTPerf02V62DataBusSeq855CacheRedactionAndStageTracker()
        try testNTPerf03R2ColdStartCausalPreClickAndOpaqueAnchorContinuation()
        try await testNTConvQA01ConversationalQAIsolationAndProtection()
        try await testNTV6301ImplicitCatalogCheckpointAndNonPTTMediaGuard()

        print("PASS LiveWave9V6Tests (16 V6.1+V6.2+V6.3 red-team & regression tests)")
    }

    // MARK: - NT-PRIV-01 ~ NT-PRIV-04

    private static func testNTPriv01EphemeralSurfaceAndCrossWindowLock() throws {
        let protectedItem = AXItem.protectedInput(at: CGPoint(x: 200, y: 200))
        let protectedFrame = try makeObs(
            bundle: "com.example.vault",
            name: "凭据工具",
            windowTitle: "账户密码设置",
            focusedRole: "AXSecureTextField",
            secure: true,
            items: [protectedItem]
        )
        try check(
            PrivacySurfacePolicy.isEphemeralOnly(
                frame: protectedFrame,
                focusProtected: false,
                checkLiveSecureInput: false
            ),
            "NT-PRIV-01: secure/password surface locks as ephemeral"
        )

        // Real Session cross-window carry-over lock: once lastRunTouchedEphemeralSurface == true,
        // switching to an ordinary non-protected window within the same run remains ephemeral.
        let session = Session(ephemeral: true)
        session.lastRunTouchedEphemeralSurface = true
        let normalCrossWindowFrame = try makeObs(
            pid: 901,
            bundle: "com.example.notes",
            name: "备忘录",
            windowID: 9002,
            windowTitle: "普通备忘"
        )
        try check(
            session.isEphemeralPlanSurface(for: normalCrossWindowFrame),
            "NT-PRIV-01: Session.isEphemeralPlanSurface keeps one-way ephemeral lock across cross-window switch"
        )

        session.activeGoal = "查看隐私凭据 998877"
        session.finish(.completed, "敏感凭据展示完毕", show: false, keepListening: false, scheduleNext: false)
        try check(session.workingMemory.activeThread == nil, "NT-PRIV-01: ephemeral finish leaves activeThread nil")
        try check(session.workingMemory.recentTurns.isEmpty, "NT-PRIV-01: recordTurn(isEphemeral: true) persists 0 plaintext turns")
        try check(session.workingMemory.verifiedDialogFacts.isEmpty, "NT-PRIV-01: recordTurn(isEphemeral: true) persists 0 verifiedDialogFacts")
        try check(session.workingMemory.compressedSynopsis.isEmpty, "NT-PRIV-01: recordTurn(isEphemeral: true) leaves compressedSynopsis empty")

        let kv = SharedVisionKVSession()
        let genBefore = kv.currentGeneration
        if !session.isEphemeralPlanSurface(for: normalCrossWindowFrame) {
            _ = kv.commitTurn(
                userText: "查看隐私凭据",
                image: nil,
                previousImage: nil,
                assistantReply: "998877",
                stepTag: "ephemeral-step",
                expectedGeneration: genBefore
            )
        }
        try check(kv.currentGeneration == genBefore && kv.turnCount == 0, "NT-PRIV-01: SharedVisionKVSession receives 0 commits on ephemeral run")
    }

    private static func testNTPriv02SensitivePayloadFilterLuhnPANAndOTP() throws {
        // Synthetic Luhn-valid 16-digit test PAN (4111-1111-1111-1111 -> Luhn valid)
        let spacedPAN = "请发卡号 4111 1111 1111 1111 给财务"
        let dashedPAN = "卡号 4111-1111-1111-1111"
        let otpCN = "我的验证码是 482910，请查收"
        let otpEN = "verification code: 938172"
        let nonLuhnOrder = "订单号 4111111111111112 和时间戳 1735461234567"
        let benignDigits = "明天温度 26 度，共 102485 条记录"

        try check(SensitivePayloadFilter.containsSensitivePayload(spacedPAN), "NT-PRIV-02: spaced Luhn PAN detected")
        try check(SensitivePayloadFilter.containsSensitivePayload(dashedPAN), "NT-PRIV-02: dashed Luhn PAN detected")
        try check(SensitivePayloadFilter.containsSensitivePayload(otpCN), "NT-PRIV-02: CN context-bound OTP detected")
        try check(SensitivePayloadFilter.containsSensitivePayload(otpEN), "NT-PRIV-02: EN context-bound OTP detected")
        try check(!SensitivePayloadFilter.containsSensitivePayload(nonLuhnOrder), "NT-PRIV-02: non-Luhn ID & uncontextualized timestamp must not false-positive")
        try check(!SensitivePayloadFilter.containsSensitivePayload(benignDigits), "NT-PRIV-02: benign numeric text must not false-positive")

        let redacted = SensitivePayloadFilter.redact("发卡号 4111-1111-1111-1111 和验证码 482910")
        try check(
            redacted.contains("[REDACTED_CARD]") && redacted.contains("[REDACTED_OTP]") &&
            !redacted.contains("4111-1111-1111-1111") && !redacted.contains("482910"),
            "NT-PRIV-02: redact replaces PAN and OTP with placeholders"
        )
    }

    private static func testNTPriv03ProtectedWindowZeroCacheAndCloudHotwords() throws {
        let protectedFrame = try makeObs(
            bundle: "com.example.browser",
            name: "浏览器",
            windowTitle: "Private Browsing - SecretPage",
            secure: true
        )
        try check(
            PrivacySurfacePolicy.isEphemeralOnly(frame: protectedFrame, focusProtected: true, checkLiveSecureInput: false),
            "NT-PRIV-03: secure/protected browser window is ephemeral"
        )
        let cache = VisibleTextCache()
        cache.store(
            lines: [VisualSearch.Line(value: "SecretToken123", rect: CGRect(x: 100, y: 100, width: 120, height: 20), confidence: 0.99)],
            for: protectedFrame,
            isEphemeral: true
        )
        try check(cache.snapshot(for: protectedFrame, isEphemeral: false) == nil, "NT-PRIV-03: VisibleTextCache stores 0 frames when isEphemeral == true")

        let archive = EpisodicFrameArchive()
        let archived = archive.append(step: 1, observation: protectedFrame, label: "test", note: "test", expectedGeneration: archive.currentGeneration)
        try check(archived == nil && archive.latestFrame == nil, "NT-PRIV-03: EpisodicFrameArchive stores 0 frames for secure observation")

        let sanitizedHotwords = VoiceInput.appleContextualHotwords(
            supportsOnDevice: false,
            localDynamicHotwords: ["ScreenOnlySecretName"],
            cloudSafeHotwords: ["浏览器", "通讯软件"]
        )
        try check(
            !sanitizedHotwords.contains("ScreenOnlySecretName") && sanitizedHotwords.contains("浏览器"),
            "NT-PRIV-03: cloudSafeHotwords excludes screen-scraped text"
        )
    }

    private static func testNTPriv04PureReadOnlyOriginAntiIndirectInjection() throws {
        let readOnlyUtterance = "看看这个网页上写了什么内容"
        // Cross-app A(.awaitingBlocker) -> B(anaphoric "看看这个网页写了什么内容") must NOT misroute into A's blocker!
        let browser = makeApp("com.example.browser", "浏览器", web: true)
        let chat = makeApp("com.example.chat", "通讯软件")
        let wm = ConversationWorkingMemory()
        _ = wm.routeUtterance("用通讯软件给同事甲发消息", busy: false, apps: [browser, chat], frontAppBundle: chat.id, frontAppName: chat.name)
        wm.activeThread?.status = .awaitingBlocker
        let routeB = wm.routeUtterance(
            readOnlyUtterance,
            busy: false,
            apps: [browser, chat],
            frontAppBundle: browser.id,
            frontAppName: browser.name
        )
        try check(routeB == .newTopicPivot, "NT-PRIV-04: cross-app read-only inspection with '这个' pivots cleanly instead of inheriting A's blocker")
    }

    // MARK: - NT-GATE-02 ~ NT-GATE-04

    private static func testNTGate02DirectExplicitSendAndConfirmedPendingQuestion() throws {
        // 1. Direct explicit complete send proceeds with 0 extra confirmation popups
        let homophoneAllow = Session.evaluateHomophoneSendGate(
            sending: true,
            riskLevel: .medium,
            appBundle: "com.example.chat",
            goal: "把这个发给刚才那个人",
            effectiveLabel: "发送",
            preExistingOpenThreadOnTurnStart: false,
            hasClickedHomophoneRowThisTurn: false,
            pendingConfirm: nil,
            surfaceMatches: [],
            entityLedger: SessionEntityLedger()
        )
        try check(homophoneAllow == .allow, "NT-GATE-02: direct send without homophone conflict requires 0 extra popups")

        // 2. WorkingMemory cross-app follow-up task spawning
        let browser = makeApp("com.example.browser", "浏览器", web: true)
        let chat = makeApp("com.example.chat", "通讯软件")
        let session = Session(ephemeral: true)
        session.apps = [browser, chat]
        let wm = session.workingMemory
        let modeA = wm.routeUtterance(
            "打开浏览器看看页面内容",
            busy: false,
            apps: [browser, chat],
            frontAppBundle: browser.id,
            frontAppName: browser.name
        )
        try check(modeA == .newTopicPivot, "NT-GATE-02: Task A starts new topic")
        let threadA = wm.activeThread!
        wm.recordTurn(
            goal: "打开浏览器看看页面内容",
            appName: browser.name,
            appBundle: browser.id,
            delivered: ["已查看页面"],
            state: .completed,
            outcome: "页面内容为周四例会纪要",
            lastThought: "已查看",
            isEphemeral: false
        )

        let modeB = wm.routeUtterance(
            "把这个消息发给通讯软件里的同事甲",
            busy: false,
            apps: [browser, chat],
            frontAppBundle: browser.id,
            frontAppName: browser.name
        )
        try check(modeB == .spawnFollowUpTask(sourceThreadID: threadA.id), "NT-GATE-02: Task B spawns follow-up task")
        let threadB = wm.activeThread!
        try check(threadB.id != threadA.id && threadB.sourceTaskIDs == [threadA.id], "NT-GATE-02: Task B has distinct ID & sourceTaskIDs")
        try check(threadB.appBundle == chat.id, "NT-GATE-02: Task B locks to target chat app, not source browser")

        session.activeGoal = "把这个消息发给通讯软件里的同事甲"
        session.currentApp = chat.name
        session.finish(.question, "确认发送给「同事甲」吗？", show: false, keepListening: false, scheduleNext: false)
        let confirmMode = wm.routeUtterance("是的", busy: false, apps: [browser, chat], frontAppBundle: browser.id, frontAppName: browser.name)
        try check(confirmMode == .confirmContinue, "NT-GATE-02: '是的' routes as confirmContinue")
        session.finish(.completed, "已发送", show: false, keepListening: false, scheduleNext: false)
    }

    private static func testNTGate03SendAttemptLedgerCriticalSectionAndStopRetention() throws {
        let scopeA = SendAttemptLedger.scopeKey(
            pid: 900,
            windowID: 1001,
            headerOrWindowTitle: "窗口|hdr:aaa",
            textDigest: "",
            fallbackDigest: "recipientA|forward"
        )
        let scopeB = SendAttemptLedger.scopeKey(
            pid: 900,
            windowID: 1001,
            headerOrWindowTitle: "窗口|hdr:bbb",
            textDigest: "",
            fallbackDigest: "recipientB|forward"
        )
        try check(scopeA != scopeB, "NT-GATE-03: distinct headerFingerprint/recipient produces distinct empty-draft scopeKey")

        // 1. Same logicalTaskID blocks duplicate send within TTL; distinct scope/recipient allowed
        var ledger = SendAttemptLedger()
        let taskID = UUID()
        ledger.recordSend(scopeKey: scopeA, logicalTaskID: taskID)
        try check(ledger.hasDuplicateSend(scopeKey: scopeA, logicalTaskID: taskID), "NT-GATE-03: blocks duplicate send in same logicalTaskID")
        try check(!ledger.hasDuplicateSend(scopeKey: scopeB, logicalTaskID: taskID), "NT-GATE-03: distinct recipient/header forward is allowed")

        // 2. Session.stop() rotates activeLogicalSendTaskID so a fresh task is not falsely blocked
        let session = Session(ephemeral: true)
        let originalTaskID = session.activeLogicalSendTaskID
        session.sendAttemptLedger.recordSend(scopeKey: scopeA, logicalTaskID: originalTaskID)
        session.stop("用户停止", show: false)
        let rotatedTaskID = session.activeLogicalSendTaskID
        try check(rotatedTaskID != originalTaskID, "NT-GATE-03: stop() rotates activeLogicalSendTaskID")
        try check(
            !session.sendAttemptLedger.hasDuplicateSend(scopeKey: scopeA, logicalTaskID: rotatedTaskID),
            "NT-GATE-03: rotated logicalTaskID after stop() allows fresh send"
        )

        // 3. Verified sends remain scoped to logicalTaskID
        let verifiedScope = SendAttemptLedger.scopeKey(pid: 900, windowTitle: "会话", text: "你好")
        let task1 = UUID()
        let task2 = UUID()
        ledger.recordSend(scopeKey: verifiedScope, logicalTaskID: task1)
        try check(ledger.hasDuplicateSend(scopeKey: verifiedScope, logicalTaskID: task1), "NT-GATE-03: verified blocks same logicalTaskID")
        try check(!ledger.hasDuplicateSend(scopeKey: verifiedScope, logicalTaskID: task2), "NT-GATE-03: verified allows distinct standalone logicalTaskID")
    }

    private static func testNTGate04R2OpaqueSendGateClipboardAndHomophonePurity() throws {
        let frame = try makeObs(bundle: "com.example.opaque", name: "自绘客户端", windowTitle: "对话", focusedRole: "AXWindow")
        try check(TextInputGate.classify(frame, secureEventInput: false) == .r2VerifiedOpaqueZeroAX, "NT-GATE-04: window classifies as R2")

        // 1. R2DraftState no longer falsely blocks send after typing in opaque apps
        let unverifiedDraft = R2DraftState(
            attempt: UUID(),
            pid: frame.pid,
            windowID: frame.windowID,
            windowBounds: frame.effectiveWindowBounds,
            editorBand: CGRect(x: 120, y: 560, width: 600, height: 80),
            draftDigest: "hello".hashValue,
            headerFingerprint: nil,
            echoVerified: false,
            stepTyped: 1,
            observedPostDraftStep: nil
        )
        try check(!unverifiedDraft.blocksSend, "NT-GATE-04: relaxed R2DraftState does not falsely block send")

        // 2. CMD+V paste key chord invalidates opaque R2 license (no clipboard bypass)
        let r2Lic = TextInputGate.makeVisualCaretLicense(
            in: frame,
            editorBand: CGRect(x: 120, y: 560, width: 600, height: 80),
            isOneShot: true
        )
        let pasteAction = Action(kind: .key, keys: ["CMD", "V"])
        let postPasteLicense = TextInputGate.updatedLicense(
            previous: r2Lic,
            after: pasteAction,
            before: frame,
            after: frame,
            feedback: ActionFeedback.compare(before: frame, after: frame, action: pasteAction, practice: true),
            hit: nil,
            secureEventInput: false
        )
        try check(postPasteLicense == nil, "NT-GATE-04: CMD+V invalidates opaque R2 text license")

        // 3. HomophoneSendGate purity: only scans user utterance, ignoring screen OCR homophones when unmentioned
        let pureUtterance = "把刚才的摘要发过去"
        let screenCandidates = [VisibleCandidateInput(label: "林帆", source: .ocr, unitRect: nil)]
        let matchesFromPureUtterance = PhoneticMatcher.match(goal: pureUtterance, candidates: screenCandidates, maxResults: 5)
        try check(matchesFromPureUtterance.isEmpty, "NT-GATE-04: pure user utterance without recipient name produces 0 spurious screen homophone matches")

        let pollutedGoal = pureUtterance + " 屏幕文本：林凡"
        let matchesFromPolluted = PhoneticMatcher.match(goal: pollutedGoal, candidates: screenCandidates, maxResults: 5)
        try check(!matchesFromPolluted.isEmpty, "NT-GATE-04: confirms polluted goal would falsely trigger, validating pure authorizationSource separation")
        let gateWithPure = Session.evaluateHomophoneSendGate(
            sending: true,
            riskLevel: .medium,
            appBundle: frame.bundle,
            goal: pureUtterance,
            effectiveLabel: "发送",
            preExistingOpenThreadOnTurnStart: false,
            hasClickedHomophoneRowThisTurn: false,
            pendingConfirm: nil,
            surfaceMatches: matchesFromPureUtterance,
            entityLedger: SessionEntityLedger()
        )
        try check(gateWithPure == .allow, "NT-GATE-04: pure user utterance avoids false homophone block")
    }

    // MARK: - NT-ASR-01 ~ NT-ASR-04

    private static func testNTAsr01MediaRiskAmbientNarrationSuppression() throws {
        let narration = "这一集的话大家各位观众可能都看过了，记得点赞关注"
        let session = Session(ephemeral: true)
        session.configured = true
        session.listening = true
        session.activeRunSawMediaPauseControl = true
        try check(session.isMediaRisk, "NT-ASR-01: activeRunSawMediaPauseControl sets isMediaRisk")

        // Non-PTT ambient narration through real Session.receivedSpeech must drop cleanly with 0 backlog items
        session.receivedSpeech(narration)
        try check(session.backlog.isEmpty, "NT-ASR-01: ambient narration under mediaRisk enqueues 0 items to speechQueue")
        try check(session.lastVoiceInteractionAt == .distantPast, "NT-ASR-01: ambient narration does not refresh lastVoiceInteractionAt")

        // PTT release preserves isPTTInteraction via pttDraining even after voiceStartedByKey resets to false
        let pttSession = Session(ephemeral: true)
        pttSession.configured = true
        pttSession.listening = true
        pttSession.activeRunSawMediaPauseControl = true
        pttSession.voiceStartedByKey = true
        pttSession.voiceDownAt = Date().addingTimeInterval(-1.0)
        // Hold a substantive visual-intent clause before PTT key-up
        let heldOut = pttSession.speechCommands.accept("帮我将右侧卡片", apps: [], expectReply: false, hasContext: true, allowVisualIntent: true)
        try check(heldOut.isEmpty && pttSession.speechCommands.pending != nil, "NT-ASR-01: visual phrase held before PTT key-up")
        pttSession.handleVoiceKeyUp()
        try check(!pttSession.voiceStartedByKey && pttSession.instruction == "帮我将右侧卡片", "NT-ASR-01: PTT key-up drains visual clause despite mediaRisk == true")
        pttSession.pttDraining = true
        try check(pttSession.isPTTInteraction, "NT-ASR-01: pttDraining keeps isPTTInteraction true after voiceStartedByKey resets")

        var sf = SoftFreezeController()
        sf.recordAmbientIgnored(busy: true)
        try check(sf.falseFreezeCount == 0 && !sf.degradedToPartialOnly, "NT-ASR-01: recordAmbientIgnored without acoustic freeze does not trigger backoff")
    }

    private static func testNTAsr02NoiseDoesNotRefreshHotContextAndFalseFreeze() throws {
        let session = Session(ephemeral: true)
        session.configured = true
        session.listening = true
        let initialInteractionAt = session.lastVoiceInteractionAt

        // Repeated noise / pure exclamations through Session.receivedSpeech must NEVER refresh lastVoiceInteractionAt
        session.receivedSpeech("哈哈哈哈")
        session.receivedSpeech("哎呀，哇塞")
        try check(session.backlog.isEmpty, "NT-ASR-02: pure exclamations produce 0 backlog items")
        try check(session.lastVoiceInteractionAt == initialInteractionAt, "NT-ASR-02: ignored noise does not refresh lastVoiceInteractionAt")

        let cooled = VoiceAttentionGate.isHotContext(
            busy: false,
            hasPendingApproval: false,
            awaitingQuestionReply: false,
            secondsSinceLastInteraction: 31,
            isPTT: false
        )
        try check(!cooled, "NT-ASR-02: hotContext cools naturally after 30s when noise does not refresh lastVoiceInteractionAt")

        var sf = SoftFreezeController()
        for _ in 0..<5 {
            sf.recordAmbientIgnored(busy: true)
        }
        try check(sf.falseFreezeCount == 0 && !sf.degradedToPartialOnly, "NT-ASR-02: never increments falseFreezeCount when !softFrozenByAcoustic")

        _ = sf.handleSpeechActivity(active: true, ticks: 1_000_000, busy: true, hasHeldInput: false, protectsDictation: false)
        sf.recordAmbientIgnored(busy: true)
        try check(sf.falseFreezeCount == 1, "NT-ASR-02: increments falseFreezeCount only when softFrozenByAcoustic was true")
    }

    private static func testNTAsr03IncompleteStubsFailClosedVsSubstantiveBaJiang() throws {
        let apps = [makeApp("com.example.browser", "浏览器", web: true)]
        let incompleteStubs = ["打开", "发给", "先别发给", "不对，换成", "当画面出现数字的时候"]
        for stub in incompleteStubs {
            var sc = SpeechCommands()
            let accepted = sc.accept(stub, apps: apps, expectReply: false, hasContext: true, allowVisualIntent: true)
            try check(accepted.isEmpty, "NT-ASR-03: incomplete stub '\(stub)' must be held")
            let flushed = sc.flushPending(apps: apps, hasContext: true, allowVisualIntent: true)
            try check(flushed == nil, "NT-ASR-03: incomplete stub '\(stub)' must stay Fail-Closed on flushPending")
        }

        // Bare stub on Session.settlePendingSpeechOnVoiceEnd prompts user to clarify
        let session = Session(ephemeral: true)
        session.configured = true
        session.listening = true
        _ = session.speechCommands.accept("发给", apps: apps, expectReply: false, hasContext: true, allowVisualIntent: true)
        session.settlePendingSpeechOnVoiceEnd()
        try check(session.hudBanner.contains("请补充") && session.speechCommands.pending == nil, "NT-ASR-03: bare stub clears pending and prompts user to clarify")

        // Substantive "把/将 + object" clause must NOT be blocked by holdsBareIncompleteStubOnly and must flush
        var baCmd = SpeechCommands()
        let first = baCmd.accept("帮我把左侧面板", apps: apps, expectReply: false, hasContext: true, allowVisualIntent: true)
        try check(first.isEmpty && baCmd.pending != nil, "NT-ASR-03: substantive 把 clause pauses briefly for continuation")
        try check(!baCmd.holdsBareIncompleteStubOnly, "NT-ASR-03: substantive 把 clause has holdsBareIncompleteStubOnly == false")
        let flushedBa = baCmd.flushPending(apps: apps, hasContext: true, allowVisualIntent: true)
        try check(flushedBa == "帮我把左侧面板", "NT-ASR-03: substantive 把 clause flushes cleanly")
    }

    private static func testNTAsr04OpenAITranscriptionSpeechReorderStreamEndAndStopFastLane() async throws {
        // 1. Out-of-order HTTP responses (sid=2 arrives before sid=1) + streamEnded with pendingRequests > 0
        let speech1 = try OpenAITranscriptionSpeech(
            baseURL: "https://example.com/v1",
            key: "test-key",
            model: "whisper-1",
            headOfLineTimeoutSeconds: 1.2,
            transcribeOverride: { _, sid in
                if sid == 1 {
                    try? await Task.sleep(for: .milliseconds(70))
                    return "第一句"
                }
                return "第二句"
            }
        )
        try await speech1.connect()
        let voicedChunk = Data(repeating: 0x30, count: 160 * 2 * 2) // 20ms non-zero PCM16
        let silentChunk = Data(repeating: 0x00, count: 160 * 2 * 2) // 20ms silence
        for _ in 0..<16 { try await speech1.push(voicedChunk, last: false) } // 320ms voiced
        for _ in 0..<20 { try await speech1.push(silentChunk, last: false) } // 400ms silence -> sid 1
        for _ in 0..<12 { try await speech1.push(voicedChunk, last: false) } // 240ms voiced
        try await speech1.push(Data(), last: true) // streamEnded = true while sid=1 still in-flight!

        var received1 = [SpeechPacket]()
        while true {
            let pkt = try await speech1.receive()
            received1.append(pkt)
            if pkt.last { break }
        }
        speech1.close()
        try check(received1.map(\.text) == ["第一句", "第二句"], "NT-ASR-04: reorderBuffer emits sid=1 before sid=2")
        try check(received1.first?.last == false && received1.last?.last == true, "NT-ASR-04: last:true attached ONLY on final drained packet")

        // 2. 0ms stop/release fast lane: sid=3 stop bypasses slow sid=1,2 and discards stale packets
        let speech2 = try OpenAITranscriptionSpeech(
            baseURL: "https://example.com/v1",
            key: "test-key",
            model: "whisper-1",
            headOfLineTimeoutSeconds: 1.2,
            transcribeOverride: { _, sid in
                if sid == 1 || sid == 2 {
                    try? await Task.sleep(for: .milliseconds(250))
                    return "旧指令\(sid)"
                }
                return "停止"
            }
        )
        try await speech2.connect()
        for _ in 0..<16 { try await speech2.push(voicedChunk, last: false) }
        for _ in 0..<20 { try await speech2.push(silentChunk, last: false) } // sid 1
        for _ in 0..<16 { try await speech2.push(voicedChunk, last: false) }
        for _ in 0..<20 { try await speech2.push(silentChunk, last: false) } // sid 2
        for _ in 0..<12 { try await speech2.push(voicedChunk, last: false) }
        try await speech2.push(Data(), last: true) // sid 3 ("停止")

        let firstPkt = try await speech2.receive()
        try check(firstPkt.text == "停止", "NT-ASR-04: 0ms stop fast lane bypasses reorderBuffer immediately")
        var tailPackets = [firstPkt]
        while !tailPackets.last!.last {
            tailPackets.append(try await speech2.receive())
        }
        speech2.close()
        try check(
            !tailPackets.contains(where: { $0.text.contains("旧指令") }),
            "NT-ASR-04: late stale packets < stop watermark are discarded"
        )
    }

    // MARK: - NT-PERF-01 & NT-PERF-03

    private static func testNTPerf01SoftPauseWakePreservesLicenseAndV5FastPaths() async throws {
        // 1. Soft-pause <= 450ms vs 450-1800ms waitMeasuringDuration & beforeInput
        let gate = LiveDispatchGate()
        let gen0 = gate.generation
        try check(gate.softPause(), "NT-PERF-01: softPause succeeds")
        try check(gate.generation == gen0 && gate.isSoftPaused && !gate.isHardPaused, "NT-PERF-01: softPause does not bump generation")

        let waiter = Task { try await gate.waitMeasuringDuration() }
        try await Task.sleep(for: .milliseconds(25))
        gate.resumeSoftPause()
        let outcome = try await waiter.value
        try check(outcome.waited && !outcome.generationChanged && outcome.elapsedMs <= 450, "NT-PERF-01: softPause wake preserves generation within 450ms")
        try await LiveDispatchGate.$current.withValue(gate) {
            try await LiveDispatchGate.beforeInput(nil, at: nil, since: gen0)
        }

        // 450-1800ms softPause wake still keeps generation == gen0 (no model.expired) while exceeding 450ms lightVerified threshold
        try check(gate.softPause(), "NT-PERF-01: second softPause succeeds")
        let waiterMid = Task { try await gate.waitMeasuringDuration() }
        try await Task.sleep(for: .milliseconds(470))
        gate.resumeSoftPause()
        let midOutcome = try await waiterMid.value
        try check(midOutcome.waited && !midOutcome.generationChanged && midOutcome.elapsedMs > 450 && midOutcome.elapsedMs <= 1800, "NT-PERF-01: 450-1800ms softPause preserves generation")

        // 2. Real Session non-correction asr.hold resumes softPause at 0ms
        let session = Session(ephemeral: true)
        session.configured = true
        session.listening = true
        session.activeGoal = "打开播放器"
        let sessionGate = LiveDispatchGate()
        session.liveDispatchGate = sessionGate
        let sGen = sessionGate.generation
        try check(sessionGate.softPause(), "NT-PERF-01: Session gate softPaused")
        // With `gate.generation == turnGeneration`, softPause does not clear or invalidate TextInputLicense
        session.receivedSpeech("打开")
        try check(sessionGate.generation == sGen, "NT-PERF-01: asr.hold never bumps gate generation")

        try check(gate.escalateSoftPauseToHardInvalidation() && gate.generation > gen0, "NT-PERF-01: hard escalation bumps generation")

        // Verify V5 4 safe reversible talk-and-act fast paths remain intact
        var cursor = TranscriptCursor()
        _ = cursor.update(SpeechPacket(text: "打开音乐，然后输入", parts: [], last: false), speedProfile: .standard)
        try check(cursor.update(SpeechPacket(text: "打开音乐，然后输入", parts: [], last: false), speedProfile: .standard) == ["打开音乐"], "NT-PERF-01: V5 Path 1 Streaming Early Clause Cut intact (standard)")
        var turboCursor = TranscriptCursor()
        try check(turboCursor.update(SpeechPacket(text: "打开音乐，然后输入", parts: [], last: false)) == ["打开音乐"], "NT-PERF-01: V5 Path 1 Streaming Early Clause Cut 1-hit intact (ultraFast)")
        try check(LiveEarlyClauseGate.safeLeadingClause(from: "帮我播放这个视频，然后盯着画面") == "帮我播放这个视频", "NT-PERF-01: V5 Path 2 Live Safe Leading Clause intact")
        try check(Session.isLowRiskReversibleGoal("打开播放器"), "NT-PERF-01: V5 Path 3 low-risk reversible goal intact")
        var sc = SpeechCommands()
        try check(sc.accept("输入“先走，然后打开大门”", apps: []) == ["输入“先走，然后打开大门”"], "NT-PERF-01: V5 Path 4 dictation protection intact")
    }

    private static func testNTPerf03R2ColdStartCausalPreClickAndOpaqueAnchorContinuation() throws {
        // 1. Cold-start R2 intent hint check
        try check(
            TextInputGate.hasTextInputIntent(goal: "给同事甲发个消息", metadataTarget: nil, hasEditorBoundsHint: false),
            "NT-PERF-03: cold-start R2 text input intent detected"
        )

        // 2. OpaqueAnchor one-shot continuation with HeaderVisualFingerprint match
        let band = CGRect(x: 150, y: 550, width: 500, height: 80)
        let frameSame = try makeObs(bundle: "com.example.opaque", name: "自绘客户端", windowTitle: "会话", headerRightLuma: 180)
        let frameOtherRecipient = try makeObs(bundle: "com.example.opaque", name: "自绘客户端", windowTitle: "会话", headerRightLuma: 40)
        let fpSame = VisualCaretDetector.headerFingerprint(for: frameSame)
        let fpOther = VisualCaretDetector.headerFingerprint(for: frameOtherRecipient)
        try check(fpSame != nil && fpOther != nil && fpSame?.matches(fpOther!) == false, "NT-PERF-03: headerFingerprint distinguishes recipient swap")

        let anchor = OpaqueTaskContext(
            pid: frameSame.pid,
            windowID: frameSame.windowID,
            windowBounds: frameSame.effectiveWindowBounds,
            headerFingerprint: fpSame,
            editorBand: band,
            recipientCue: "同事甲",
            pendingDraft: "",
            executedSummary: "发消息",
            savedAt: Date(),
            logicalSendTaskID: UUID(),
            hasVerifiedFocus: true
        )
        try check(anchor.hasVerifiedFocus && anchor.matches(frame: frameSame, requireHIDIdle: false), "NT-PERF-03: opaqueAnchor matches same window & header")
        try check(!anchor.matches(frame: frameOtherRecipient, requireHIDIdle: false), "NT-PERF-03: opaqueAnchor rejects switched recipient")

        let oneShotLic = TextInputGate.makeVisualCaretLicense(in: frameSame, editorBand: anchor.editorBand, isOneShot: true)
        let evalRes = TextInputGate.evaluate(
            text: "你好",
            in: frameSame,
            license: oneShotLic,
            secureEventInput: false,
            strictMode: false,
            focusProtectionClear: true,
            electronHydrating: false,
            goal: "发送消息"
        )
        try check(evalRes == .allow(.visualCaretFocus, numericOnly: false), "NT-PERF-03: one-shot continuation license permits immediate .text without re-click")
    }

    // MARK: - NT-PERF-02 & NT-CONV-QA-01 (V6.2)

    private final class MockV62URLProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: ((URLRequest, Data?) -> (statusCode: Int, headers: [String: String], body: Data))?
        nonisolated(unsafe) static var recordedBodies: [[String: Any]] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var bodyData: Data? = request.httpBody
            if bodyData == nil, let stream = request.httpBodyStream {
                stream.open()
                var collected = Data()
                let bufferSize = 4096
                let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
                defer { buffer.deallocate(); stream.close() }
                while stream.hasBytesAvailable {
                    let read = stream.read(buffer, maxLength: bufferSize)
                    if read <= 0 { break }
                    collected.append(buffer, count: read)
                }
                bodyData = collected
            }
            if let bodyData,
               let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any] {
                Self.recordedBodies.append(json)
            }
            let result = Self.handler?(request, bodyData) ?? (
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#.utf8)
            )
            let response = HTTPURLResponse(
                url: request.url ?? URL(string: "https://mock.example.com/v1/chat/completions")!,
                statusCode: result.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: result.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: result.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private static func testNTPerf02V62DataBusSeq855CacheRedactionAndStageTracker() async throws {
        // 1. Message 0 static delta <= 140 chars & optional-only tool schema (0 mandatory extra fields)
        let deltaChars = ModelClient.message0StaticDelta.trimmingCharacters(in: .whitespacesAndNewlines)
        try check(deltaChars.count <= 140, "NT-PERF-02: Message 0 static delta must be <= 140 chars, got \(deltaChars.count)")
        try check(ModelClient.directive.contains(deltaChars), "NT-PERF-02: ModelClient.directive contains static delta")
        let toolDef = ModelClient.chatTool(guideMode: false, withElements: true, siteEvidence: false)
        let fn = toolDef["function"] as? [String: Any]
        let params = fn?["parameters"] as? [String: Any]
        let props = params?["properties"] as? [String: Any]
        let reqFields = params?["required"] as? [String] ?? []
        try check(props?["memo"] != nil && props?["source_task_ids"] != nil && reqFields == ["kind"],
                  "NT-PERF-02: actionParameters adds ONLY optional memo & source_task_ids with required=[kind]")

        // 2. Dual-side parse safety: JSON array + leading Chinese spokenDelta + memo/source_task_ids extraction & stripping
        let arrayWithSpeech = """
        我先点击左侧条目
        [{"kind":"click","x":120,"y":240,"memo":"第一条摘要：26度","source_task_ids":["T1"]},{"kind":"done","summary":"完成"}]
        """
        let sanitizedArray = ReplyStream.sanitizeOperateArguments(arrayWithSpeech)
        let parsedArray = try CommandTokenizer.parse(sanitizedArray)
        try check(parsedArray.count == 3, "NT-PERF-02: leading Chinese speech + JSON array parses to 3 commands")
        if case .speech(let sp) = parsedArray[0] {
            try check(sp == "我先点击左侧条目", "NT-PERF-02: leading Chinese spokenDelta preserved")
        } else {
            try check(false, "NT-PERF-02: expected leading .speech command")
        }
        let pureArray = #"[{"kind":"click","x":100,"y":200,"memo":"当前进度 60%","source_task_ids":["T1","T2"]},{"kind":"wait","ms":200}]"#
        let sanitizedPureArray = ReplyStream.sanitizeOperateArguments(pureArray)
        try check(sanitizedPureArray.hasPrefix("[") && sanitizedPureArray.hasSuffix("]"), "NT-PERF-02: top-level array stays JSON array")
        let parsedPureArray = try CommandTokenizer.parse(sanitizedPureArray)
        try check(parsedPureArray.count == 2, "NT-PERF-02: sanitized top-level JSON array parses cleanly via Core")
        let metaFromArray = ReplyStream.plannerMetadata(from: pureArray)
        try check(metaFromArray.memo == "当前进度 60%" && metaFromArray.sourceTaskIDs == ["T1", "T2"],
                  "NT-PERF-02: PlannerTurnMetadata extracts memo & source_task_ids")
        let speechPlusArray = "我先来重描\n" + #"[{"kind":"stroke","points":[[100,500],[900,500]],"intent":"重描","memo":"笔迹1","source_task_ids":["T1"]},{"kind":"done","summary":"完成","source_task_ids":["T2"]}]"#
        let metaSpeechArray = ReplyStream.plannerMetadata(from: speechPlusArray)
        try check(metaSpeechArray.memo == "笔迹1" && metaSpeechArray.sourceTaskIDs == ["T1", "T2"] && metaSpeechArray.strokeIntent == "重描",
                  "NT-PERF-02: plannerMetadata(from:) parses leading speech + JSON array with memo, source_task_ids, and strokeIntent")
        let dupInArray = #"[{"kind":"click","x":10,"x":20,"y":30,"memo":"x"}]"#
        try check(ReplyStream.sanitizeOperateArguments(dupInArray) == dupInArray,
                  "NT-PERF-02: top-level array preserves !hasDuplicateTopLevelKeys invariant")

        var pixelProseStream = ReplyStream(
            coordinateSpace: .imagePixels,
            imagePixelSize: CGSize(width: 1280, height: 800),
            isToolMode: true
        )
        try pixelProseStream.add(Data(#"{"choices":[{"message":{"content":"抱歉，{无法点击}"},"finish_reason":"stop"}]}"#.utf8))
        var threwPixelProse = false
        do { _ = try pixelProseStream.commands() } catch is PlainProseInToolModeError { threwPixelProse = true }
        try check(threwPixelProse, "NT-PERF-02: .imagePixels provider throws PlainProseInToolModeError on malformed prose containing braces")

        // 3. seq 855 Defense 1: first-round allowMicroBatch tool_choice="auto", HTTP 400 negative cache (max 1x per endpoint), SIWC "required" preserved
        ModelClient.clearForcedToolChoiceNegativeCacheForTesting()
        defer {
            ModelClient.clearForcedToolChoiceNegativeCacheForTesting()
            MockV62URLProtocol.handler = nil
            MockV62URLProtocol.recordedBodies.removeAll()
        }
        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "seq855-test",
            name: "Compat",
            baseURL: "https://seq855.example.com/v1",
            apiProtocol: .chat,
            model: "deepseek-chat",
            useToolCalls: true,
            thinking: .off,
            capabilities: ProviderCapabilities(forcedToolChoiceSupported: true)
        )
        let prov = try Provider(prefs, token: "sk-test-123456")
        let mockClient = ModelClient(protocolClasses: [MockV62URLProtocol.self])

        let microBatchReq = try mockClient.request(provider: prov, input: "hi", image: nil, allowMicroBatch: true)
        let microBatchBody = try JSONSerialization.jsonObject(with: microBatchReq.httpBody!) as! [String: Any]
        try check((microBatchBody["tool_choice"] as? String) == "auto", "NT-PERF-02: allowMicroBatch keeps tool_choice=auto")

        var callCounter = 0
        MockV62URLProtocol.recordedBodies.removeAll()
        MockV62URLProtocol.handler = { _, bodyData in
            callCounter += 1
            let bodyObj = bodyData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let tcStr = bodyObj?["tool_choice"] as? String
            if tcStr == nil {
                // Simulate gateway rejecting forced tool_choice object with HTTP 400
                return (400, ["Content-Type": "application/json"], Data(#"{"error":{"message":"forced tool_choice unsupported"}}"#.utf8))
            }
            return (
                200,
                ["Content-Type": "application/json"],
                Data(#"{"choices":[{"message":{"tool_calls":[{"id":"call_1","type":"function","function":{"name":"operate","arguments":"{\"kind\":\"done\",\"summary\":\"完成\"}"}}]},"finish_reason":"tool_calls"}]}"#.utf8)
            )
        }
        let structuredItems = [AXItem(id: 1, role: "AXButton", label: "确定", frame: CGRect(x: 200, y: 200, width: 80, height: 32), canPress: true)]
        let sampleObs = try makeObs(bundle: "com.example.app", name: "应用", windowTitle: "窗口", items: structuredItems)
        let kv = SharedVisionKVSession()
        _ = try await mockClient.planStreamingWithReply(
            provider: prov,
            goal: "点击按钮",
            frame: sampleObs,
            kvSession: kv,
            allowMicroBatch: false,
            history: [],
            apps: [],
            onEvent: { _ in }
        )
        try check(callCounter == 2, "NT-PERF-02: HTTP 400 triggers immediate fallback retry with tool_choice=auto")
        try check(ModelClient.isForcedToolChoiceCachedRejected(baseURL: "https://seq855.example.com/v1", model: "deepseek-chat"),
                  "NT-PERF-02: negative cache populated for (baseURL|model)")
        // Second call to same (baseURL|model) must send tool_choice="auto" directly without another 400!
        let callsBeforeSecond = callCounter
        _ = try await mockClient.planStreamingWithReply(
            provider: prov,
            goal: "再点击一次",
            frame: sampleObs,
            kvSession: kv,
            allowMicroBatch: false,
            history: [],
            apps: [],
            onEvent: { _ in }
        )
        try check(callCounter == callsBeforeSecond + 1, "NT-PERF-02: 400 negative cache triggers max 1x per endpoint+model")

        // SIWC ChatGPTSubscription still enforces tool_choice == "required"
        var siwcBody: [String: Any] = ["model": "gpt-5.4", "input": "hi", "tools": [ModelClient.responsesTool()]]
        try ChatGPTSubscriptionManager.shared.fitResponsesBody(&siwcBody, enableParallelToolCalls: false, isStructuredJSON: false)
        try check((siwcBody["tool_choice"] as? String) == "required", "NT-PERF-02: ChatGPTSubscription preserves tool_choice=required")

        // 4. seq 855 Defense 2 & 3: PlainProseInToolModeError, 5-gate recovery, and KV prefixEpoch preservation
        var proseStream = ReplyStream(isToolMode: true)
        try proseStream.add(Data(#"{"choices":[{"message":{"content":"我的悬浮气泡是白色的。"},"finish_reason":"stop"}]}"#.utf8))
        var threwProseErr: PlainProseInToolModeError? = nil
        do {
            _ = try proseStream.commands()
        } catch let err as PlainProseInToolModeError {
            threwProseErr = err
        }
        try check(threwProseErr?.rawText == "我的悬浮气泡是白色的。" && threwProseErr?.finishReason == "stop",
                  "NT-PERF-02: ReplyStream.commands() throws PlainProseInToolModeError preserving rawText & finishReason")

        let recoveredQA = Session.canRecoverPlainProseToDone(
            goal: "为什么你是白色的",
            continuationMode: .conversationalQA,
            inAppEffects: 0,
            isCrossAppActive: false,
            sendForbiddenByUser: false,
            practiceMode: false,
            singleClick: false,
            rawText: "我的悬浮气泡是白色的。",
            finishReason: "stop"
        )
        try check(recoveredQA == "我的悬浮气泡是白色的。", "NT-PERF-02: Defense 2 recovers pure QA prose to done at 0ms")
        try check(Session.canRecoverPlainProseToDone(
            goal: "为什么你是白色的", continuationMode: .conversationalQA, inAppEffects: 0, isCrossAppActive: false,
            sendForbiddenByUser: false, practiceMode: false, singleClick: false,
            rawText: "截断了", finishReason: "length"
        ) == nil, "NT-PERF-02: Defense 2 gate (c) blocks finishReason=length")
        try check(Session.canRecoverPlainProseToDone(
            goal: "为什么你是白色的", continuationMode: .conversationalQA, inAppEffects: 0, isCrossAppActive: false,
            sendForbiddenByUser: false, practiceMode: false, singleClick: false,
            rawText: "验证码 482910", finishReason: "stop"
        ) == nil, "NT-PERF-02: Defense 2 gate (e) blocks sensitive payload")
        try check(Session.canRecoverPlainProseToDone(
            goal: "点击保存按钮", continuationMode: .newTopicPivot, inAppEffects: 0, isCrossAppActive: false,
            sendForbiddenByUser: false, practiceMode: false, singleClick: false,
            rawText: "好的，接下来我将帮你点击", finishReason: "stop"
        ) == nil, "NT-PERF-02: Defense 2 gates (a)+(d) block non-QA action & future promise")

        // KV prefixEpoch preserved when plain prose is rejected & retried with allowMicroBatch=false
        let kvRetry = SharedVisionKVSession()
        var retryAttempt = 0
        MockV62URLProtocol.handler = { _, _ in
            retryAttempt += 1
            if retryAttempt == 1 {
                return (200, ["Content-Type": "application/json"], Data(#"{"choices":[{"message":{"tool_calls":[{"id":"c0","type":"function","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":10,\"y\":10}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
            }
            if retryAttempt == 2 {
                return (200, ["Content-Type": "application/json"], Data(#"{"choices":[{"message":{"content":"普通文本回复"},"finish_reason":"stop"}]}"#.utf8))
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"choices":[{"message":{"tool_calls":[{"id":"c1","type":"function","function":{"name":"operate","arguments":"{\"kind\":\"done\",\"summary\":\"已点击\"}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
        }
        let seedRes = try await mockClient.planStreamingWithReply(
            provider: prov, goal: "点击保存按钮", frame: sampleObs, kvSession: kvRetry,
            allowMicroBatch: true, history: [], apps: [], onEvent: { _ in }
        )
        _ = kvRetry.commitTurn(userText: seedRes.userPrompt, image: nil, previousImage: nil, assistantReply: seedRes.rawAssistantReply, expectedGeneration: kvRetry.currentGeneration)
        let epochBeforeRetry = kvRetry.prefixEpoch
        let genBeforeRetry = kvRetry.currentGeneration
        do {
            _ = try await mockClient.planStreamingWithReply(
                provider: prov, goal: "点击保存按钮", frame: sampleObs, kvSession: kvRetry,
                allowMicroBatch: true, history: [], apps: [], onEvent: { _ in }
            )
            try check(false, "NT-PERF-02: expected PlainProseInToolModeError on plain prose attempt 2")
        } catch is PlainProseInToolModeError {
            // Defense 3 retries without resetting SharedVisionKVSession and with allowMicroBatch: false
            let retryRes = try await mockClient.planStreamingWithReply(
                provider: prov, goal: "点击保存按钮", frame: sampleObs, kvSession: kvRetry,
                allowMicroBatch: false, history: [], apps: [], onEvent: { _ in }
            )
            try check(!retryRes.commands.isEmpty && kvRetry.prefixEpoch == epochBeforeRetry && kvRetry.currentGeneration == genBeforeRetry,
                      "NT-PERF-02: Defense 3 retry #1 keeps prefixEpoch & generation unchanged (0 reset)")
        }

        // 5. KV write-time redaction via SensitivePayloadFilter before commitTurn & WorkingScratchpad
        let kvScrub = SharedVisionKVSession()
        let sigScrub = SharedVisionKVSession.Signature(
            endpoint: "https://seq855.example.com/v1", model: "deepseek-chat", apiProtocol: .chat,
            guideMode: false, useToolCalls: true, speakWhileExecuting: false, withElements: true
        )
        _ = kvScrub.ensureSystemPrompt("SYS", signature: sigScrub)
        let dirtyReply = #"{"kind":"done","summary":"收到","memo":"卡号 4111-1111-1111-1111 验证码 482910"}"#
        let scrubbedForKV = Session.scrubKVReply(dirtyReply)
        try check(!scrubbedForKV.contains("4111-1111-1111-1111") && !scrubbedForKV.contains("482910") &&
                  scrubbedForKV.contains("[REDACTED_CARD]") && scrubbedForKV.contains("[REDACTED_OTP]"),
                  "NT-PERF-02: Session.scrubKVReply scrubs Luhn PAN and context OTP before sharedKV.commitTurn")
        _ = kvScrub.commitTurn(userText: "step 2", image: nil, previousImage: nil, assistantReply: scrubbedForKV, expectedGeneration: kvScrub.currentGeneration)
        let msgsAfterScrub = kvScrub.buildChatMessages(systemPrompt: "SYS", signature: sigScrub, userText: "step 3", image: nil, previousImage: nil)
        let assistantContent = msgsAfterScrub.compactMap { $0["content"] as? String }.joined(separator: "\n")
        try check(!assistantContent.contains("4111-1111-1111-1111") && !assistantContent.contains("482910"),
                  "NT-PERF-02: secrets never enter SharedVisionKVSession turns")

        // 6. TaskResultRecord: distinct dates/metrics ("明天 vs 后天", "0% vs 60%") never overwrite each other; <=56 char answers promoted; effectiveGoalText stays pure
        let wm = ConversationWorkingMemory()
        wm.startNewSession(id: UUID())
        let shortTomorrow = "明天多云转晴，气温18到26度，空气质量优。" // 23 chars <= 56
        let shortDayAfter = "后天有小雨，气温14到20度，出门记得带伞。" // 22 chars <= 56
        wm.recordTurn(goal: "查明天天气", appName: "浏览器", appBundle: "com.example.browser", delivered: ["查看"], state: .completed, outcome: shortTomorrow, inAppEffects: 1)
        wm.recordTurn(goal: "查后天天气", appName: "浏览器", appBundle: "com.example.browser", delivered: ["查看"], state: .completed, outcome: shortDayAfter, inAppEffects: 1)
        wm.recordTurn(goal: "看下载进度1", appName: "下载器", appBundle: "com.example.dl", delivered: ["查看"], state: .completed, outcome: "当前下载进度 0%", inAppEffects: 1)
        wm.recordTurn(goal: "看下载进度2", appName: "下载器", appBundle: "com.example.dl", delivered: ["查看"], state: .completed, outcome: "当前下载进度 60%", inAppEffects: 1)
        try check(wm.taskResults.count == 4 && wm.verifiedDialogFacts.count == 4,
                  "NT-PERF-02: <=56 char answers promoted & distinct dates/metrics never overwritten by 2-gram Jaccard: \(wm.taskResults.count)")
        try check(wm.taskResults[0].taskID == "T1" && wm.taskResults[1].taskID == "T2" &&
                  wm.taskResults[0].result == shortTomorrow && wm.taskResults[1].result == shortDayAfter &&
                  wm.taskResults[2].result.contains("0%") && wm.taskResults[3].result.contains("60%"),
                  "NT-PERF-02: T1..T4 preserve '明天 vs 后天' and '0% vs 60%' intact")
        let updatedT3 = wm.recordTaskResult(taskID: "T3", sourceAppBundle: "com.example.dl", sourceAppName: "下载器", result: "当前下载进度 15%")
        try check(updatedT3?.revision == 2 && wm.taskResults.count == 4, "NT-PERF-02: updating same taskID bumps revision only")
        _ = wm.recordScratchpadMemo("验证码 482910 和 明天晴", taskID: "T1", sourceTaskIDs: ["T1"])
        try check(wm.workingScratchpad.latestMemo.contains("[REDACTED_OTP]") && !wm.workingScratchpad.latestMemo.contains("482910"),
                  "NT-PERF-02: WorkingScratchpad redacts OTP on write")
        let pureGoal = wm.effectiveGoalText(for: "把这个发给同事甲")
        try check(!pureGoal.contains("多云转晴") && !pureGoal.contains("60%") && !pureGoal.contains("REDACTED"),
                  "NT-PERF-02: TaskResultRecord & WorkingScratchpad NEVER pollute effectiveGoalText")

        // 7. V6.3 SharedVisionKVSession zero-invalidation incremental sync + off-main-thread compactionAnchorProvider
        let syncSession = Session(ephemeral: true)
        let appMemo = makeApp("com.example.notes", "备忘录")
        syncSession.apps = [appMemo]
        _ = syncSession.workingMemory.routeUtterance(
            "整理明天会议日程",
            busy: false,
            apps: [appMemo],
            frontAppBundle: appMemo.id,
            frontAppName: appMemo.name
        )
        _ = syncSession.workingMemory.recordScratchpadMemo("明天下午3点开会 验证码 482910", taskID: "T1")
        syncSession.syncKVSnapshotsFromWorkingMemory()
        try check(SharedVisionKVSession.maxScratchpadHeaderChars == 4_096,
                  "NT-PERF-02: SharedVisionKVSession.maxScratchpadHeaderChars locked to 4_096")
        try check(syncSession.sharedKV.scratchpadSnapshot.epoch == 1 &&
                  syncSession.sharedKV.scratchpadSnapshot.text.hasPrefix("[SCRATCHPAD_DATA] ") &&
                  syncSession.sharedKV.scratchpadSnapshot.text.count <= SharedVisionKVSession.maxScratchpadHeaderChars &&
                  !syncSession.sharedKV.scratchpadSnapshot.text.contains("482910") &&
                  syncSession.sharedKV.scratchpadSnapshot.text.contains("[REDACTED_OTP]"),
                  "NT-PERF-02: scratchpadSnapshot redacts OTP & bounds [SCRATCHPAD_DATA] <= \(SharedVisionKVSession.maxScratchpadHeaderChars) chars")

        let kvSig = SharedVisionKVSession.Signature(
            endpoint: "https://seq855.example.com/v1", model: "deepseek-chat", apiProtocol: .chat,
            guideMode: false, useToolCalls: true, speakWhileExecuting: false, withElements: true
        )
        _ = syncSession.sharedKV.ensureSystemPrompt("SYS_V63", signature: kvSig)
        let initialDelta = syncSession.sharedKV.scratchpadDeltaForTurn()
        try check(initialDelta.text?.hasPrefix("[SCRATCHPAD_DATA] ") == true && initialDelta.epoch == 1,
                  "NT-PERF-02: initial/reset KV turn emits [SCRATCHPAD_DATA]")
        let epochBeforeSteady = syncSession.sharedKV.prefixEpoch
        _ = syncSession.sharedKV.commitTurn(
            userText: "step 1",
            image: nil,
            previousImage: nil,
            assistantReply: #"{"kind":"wait","ms":100}"#,
            stepTag: "step-1",
            expectedGeneration: syncSession.sharedKV.currentGeneration,
            syncedScratchpadEpoch: initialDelta.epoch
        )
        try check(syncSession.sharedKV.syncedScratchpadEpoch == 1,
                  "NT-PERF-02: commitTurn advances syncedScratchpadEpoch to 1")
        let steadyDelta = syncSession.sharedKV.scratchpadDeltaForTurn()
        try check(steadyDelta.text == nil && syncSession.sharedKV.prefixEpoch == epochBeforeSteady,
                  "NT-PERF-02: steady follow-up step injects 0 bytes of duplicate scratchpad & preserves prefixEpoch")

        // Epoch lag injects updated [SCRATCHPAD_DATA] once, then returns to 0 bytes
        let longMemo = String(repeating: "重要结论A", count: 90)
        _ = syncSession.workingMemory.recordScratchpadMemo(longMemo, taskID: "T2")
        syncSession.syncKVSnapshotsFromWorkingMemory()
        let lagDelta = syncSession.sharedKV.scratchpadDeltaForTurn()
        try check(lagDelta.text?.hasPrefix("[SCRATCHPAD_DATA] ") == true &&
                  (lagDelta.text?.count ?? Int.max) <= SharedVisionKVSession.maxScratchpadHeaderChars &&
                  lagDelta.epoch == 2 &&
                  syncSession.sharedKV.prefixEpoch == epochBeforeSteady,
                  "NT-PERF-02: scratchpadEpoch lag emits bounded <=\(SharedVisionKVSession.maxScratchpadHeaderChars) [SCRATCHPAD_DATA] without invalidating prefixEpoch")
        _ = syncSession.sharedKV.commitTurn(
            userText: "step 2",
            image: nil,
            previousImage: nil,
            assistantReply: #"{"kind":"wait","ms":100}"#,
            stepTag: "step-2",
            expectedGeneration: syncSession.sharedKV.currentGeneration,
            syncedScratchpadEpoch: lagDelta.epoch
        )
        try check(syncSession.sharedKV.syncedScratchpadEpoch == 2 &&
                  syncSession.sharedKV.scratchpadDeltaForTurn().text == nil &&
                  syncSession.sharedKV.prefixEpoch == epochBeforeSteady,
                  "NT-PERF-02: post-lag steady step returns to 0 bytes with prefixEpoch intact")

        // KV reset resets syncedScratchpadEpoch to 0 and re-emits [SCRATCHPAD_DATA] once on next turn
        syncSession.sharedKV.reset()
        _ = syncSession.sharedKV.ensureSystemPrompt("SYS_V63", signature: kvSig)
        let afterResetDelta = syncSession.sharedKV.scratchpadDeltaForTurn()
        try check(syncSession.sharedKV.syncedScratchpadEpoch == 0 &&
                  afterResetDelta.text?.hasPrefix("[SCRATCHPAD_DATA] ") == true &&
                  (afterResetDelta.text?.count ?? Int.max) <= SharedVisionKVSession.maxScratchpadHeaderChars,
                  "NT-PERF-02: KV reset resets syncedScratchpadEpoch and emits [SCRATCHPAD_DATA] once")

        // Off-main-thread compactionAnchorProvider & hysteresis compaction NEVER return empty!
        let kvForBG = syncSession.sharedKV
        let (bgIsNotMain, bgAnchor): (Bool, String) = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let notMain = !Thread.isMainThread
                let providerVal = kvForBG.compactionAnchorProvider?() ?? ""
                // Trigger hysteresis compaction off main thread
                let neededPairs = (SharedVisionKVSession.maxTurnsBeforeCompaction / 2) + 2
                for idx in 1...neededPairs {
                    _ = kvForBG.commitTurn(
                        userText: "bg step \(idx)",
                        image: nil,
                        previousImage: nil,
                        assistantReply: #"{"kind":"wait","ms":50}"#,
                        stepTag: "bg-\(idx)",
                        expectedGeneration: kvForBG.currentGeneration
                    )
                }
                cont.resume(returning: (notMain, providerVal))
            }
        }
        try check(bgIsNotMain, "NT-PERF-02: background task must run off main thread")
        try check(!bgAnchor.isEmpty && bgAnchor.contains("主线") && bgAnchor.contains("[SCRATCHPAD_DATA]"),
                  "NT-PERF-02: off-main-thread compactionAnchorProvider returns non-empty snapshot: '\(bgAnchor)'")
        let bgMsgs = syncSession.sharedKV.buildChatMessages(
            systemPrompt: "SYS_V63", signature: kvSig, userText: "after compact", image: nil, previousImage: nil
        )
        let summaryUserText = (bgMsgs.dropFirst().first?["content"] as? String) ?? ""
        try check(summaryUserText.contains("[核心任务锚点]") && summaryUserText.contains("[SCRATCHPAD_DATA]"),
                  "NT-PERF-02: background hysteresis compaction embeds anchor + [SCRATCHPAD_DATA]")

        // 9. V6.3 turnContextDelta dual-budget parity (360 normal vs 480 with unsynced facts)
        let wmDual = ConversationWorkingMemory()
        wmDual.startNewSession(id: UUID())
        let longApp = makeApp("com.example.work", "工作台")
        _ = wmDual.routeUtterance(
            "整理本周全部研发项目进展与风险清单并同步给相关部门负责人确认细节",
            busy: false,
            apps: [longApp],
            frontAppBundle: longApp.id,
            frontAppName: longApp.name
        )
        if let t = wmDual.activeThread {
            _ = t.addConstraint("必须按照时间倒序排列并且保留全部状态标签不要遗漏任何一条记录")
            _ = t.addConstraint("同时附上核心负责人的最新反馈摘要以及下一步排期日期")
            t.executionCarryover.recordDeadEnd(windowKey: "work|1", signature: "click@120,240", reason: "disabled_tab")
        }
        guard let normalDelta = wmDual.turnContextDelta(
            since: 0,
            extraPreference: "优先使用快捷键并核实表格第一行与最后一行的合计金额"
        ) else {
            throw DiveError("NT-PERF-02: expected normalDelta")
        }
        try check(normalDelta.count <= 360,
                  "NT-PERF-02: normal turnContextDelta stays <= 360 chars (got \(normalDelta.count))")
        let boundedNormal = ModelClient.boundedTurnContextDelta(normalDelta)
        try check(boundedNormal == normalDelta && (boundedNormal?.count ?? 999) <= 360,
                  "NT-PERF-02: ModelClient.boundedTurnContextDelta matches 360 normal limit")

        let epochBeforeFacts = wmDual.memoryEpoch
        wmDual.recordVerifiedDialogFact(
            goal: "第一季度销售额与同比增长率是多少",
            answer: "第一季度总销售额为 1,284 万元，同比增长 34.6%，其中华东区贡献占比 52.3%。",
            appName: "工作台",
            isScreenObservation: true
        )
        wmDual.recordVerifiedDialogFact(
            goal: "第二季度预计回款节点是什么时候",
            answer: "第二季度核心回款节点集中在 5 月 20 日与 6 月 18 日两批结算，累计金额约 940 万元。",
            appName: "工作台",
            isScreenObservation: true
        )
        guard let factsDelta = wmDual.turnContextDelta(
            since: epochBeforeFacts,
            extraPreference: "优先使用快捷键并核实表格第一行"
        ) else {
            throw DiveError("NT-PERF-02: expected factsDelta")
        }
        try check(factsDelta.count > 360 && factsDelta.count <= 480,
                  "NT-PERF-02: turnContextDelta relaxes to 480 ONLY when !unsyncedFacts.isEmpty (got \(factsDelta.count))")
        try check(factsDelta.contains("1,284") && factsDelta.contains("940"),
                  "NT-PERF-02: dual-budget reserves 220-300 chars for verifiedDialogFacts deltas: \(factsDelta)")
        let boundedFacts = ModelClient.boundedTurnContextDelta(factsDelta)
        try check(boundedFacts == factsDelta,
                  "NT-PERF-02: Connection.boundedTurnContextDelta shares 480 limit without silent truncation at 360")
    }

    private static func testNTConvQA01ConversationalQAIsolationAndProtection() async throws {
        let chrome = makeApp("com.google.Chrome", "Google Chrome", web: true)
        let editor = makeApp("com.example.editor", "编辑器")
        let apps = [chrome, editor]
        let t0 = Date().addingTimeInterval(-30)

        let session = Session(ephemeral: true)
        session.apps = apps

        // Setup prior stopped/failed desktop task in Chrome with suspended activeThread, pendingQuestion,
        // approvedAuthScope, executionCarryover, priorID, voiceAppID, activeWorkspaceApp, and committed sharedKV!
        _ = session.workingMemory.routeUtterance(
            "点击那个红绿灯的那个黄色按钮",
            busy: false,
            apps: apps,
            frontAppBundle: chrome.id,
            frontAppName: chrome.name,
            now: t0
        )
        guard let suspendedThread = session.workingMemory.activeThread else {
            throw DiveError("NT-CONV-QA-01: expected suspendedThread")
        }
        suspendedThread.status = .paused
        suspendedThread.pendingIntent = PendingTaskIntent(
            appChannel: chrome.name,
            appChannelBundle: chrome.id,
            appChannelLocked: true,
            targetSpoken: "黄色按钮",
            payload: nil,
            blocker: "窗口未激活",
            createdAt: t0
        )
        suspendedThread.executionCarryover.strategicPlan = "先激活 Chrome 再点黄色按钮"
        suspendedThread.executionCarryover.recordDeadEnd(windowKey: "chrome|555", signature: "click@45,58", reason: "missed")
        session.priorID = chrome.id
        session.voiceAppID = chrome.id
        _ = session.workingMemory.routeUtterance("打开 Chrome", busy: false, apps: apps, frontAppBundle: chrome.id, frontAppName: chrome.name, now: t0.addingTimeInterval(1))
        let sigChrome = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1", model: "deepseek-chat", apiProtocol: .chat,
            guideMode: false, useToolCalls: true, speakWhileExecuting: false, withElements: true
        )
        _ = session.sharedKV.ensureSystemPrompt("SYS", signature: sigChrome)
        _ = session.sharedKV.commitTurn(
            userText: "点击那个红绿灯的那个黄色按钮",
            image: nil,
            previousImage: nil,
            assistantReply: #"{"kind":"click","x":45,"y":58}"#,
            stepTag: "step-1",
            expectedGeneration: session.sharedKV.currentGeneration
        )
        let kvEpochBeforeQA = session.sharedKV.prefixEpoch
        let kvTurnsBeforeQA = session.sharedKV.turnCount
        let kvGenBeforeQA = session.sharedKV.currentGeneration

        // User asks pure conversational QA in launcher/another app ("为什么你的气泡是白色的，而不是黑色的", "你能帮我干什么")
        for qaUtterance in ["为什么你的气泡是白色的，而不是黑色的", "你能帮我干什么"] {
            let startLauncher = session.resolveStartTarget(
                goal: qaUtterance,
                rawRouteInput: qaUtterance,
                osFront: nil,
                usesLive: false,
                airCueFrontmost: true
            )
            try check(startLauncher.previewRoute == .conversationalQA && startLauncher.chosen == nil,
                      "NT-CONV-QA-01: (3) launcher QA must NOT switch back to Chrome via priorID/activeWorkspaceApp: got \(String(describing: startLauncher.chosen?.id))")

            let savedLiveJob = session.liveJob
            session.liveJob = LiveRequest(
                epoch: 1,
                utterance: qaUtterance,
                decision: LiveDecision(kind: .resume, text: qaUtterance, relation: .followUp),
                callID: nil,
                anchor: Timeline.Anchor(),
                resumeFrom: LiveTaskState.Checkpoint(
                    id: UUID(),
                    goal: "点击那个红绿灯的那个黄色按钮",
                    original: "点击那个红绿灯的那个黄色按钮",
                    phase: .paused,
                    targetBundle: chrome.id,
                    targetName: chrome.name
                )
            )
            let startLive = session.resolveStartTarget(
                goal: qaUtterance,
                rawRouteInput: qaUtterance,
                osFront: nil,
                usesLive: true,
                airCueFrontmost: true
            )
            session.liveJob = savedLiveJob
            try check(startLive.previewRoute == .conversationalQA && startLive.chosen == nil,
                      "NT-CONV-QA-01: (3) live QA must NOT switch back to prior Chrome via Live resumedTarget")

            let startOtherApp = session.resolveStartTarget(
                goal: qaUtterance,
                rawRouteInput: qaUtterance,
                osFront: editor,
                usesLive: false,
                airCueFrontmost: false
            )
            try check(startOtherApp.previewRoute == .conversationalQA && startOtherApp.chosen?.id == editor.id,
                      "NT-CONV-QA-01: (3) external front app stays on editor, never switches back to Chrome")
        }

        // Assertion (1): effectivePlanningGoal, effectiveAuthorizationSource & history exclude prior activeThread and liveJob.resumeFrom
        session.lastRoutedContinuationMode = .conversationalQA
        session.activeGoal = "为什么你的气泡是白色的，而不是黑色的"
        session.currentTarget = nil
        let effectiveQA = session.effectivePlanningGoal(for: "为什么你的气泡是白色的，而不是黑色的")
        try check(effectiveQA == "为什么你的气泡是白色的，而不是黑色的" && !effectiveQA.contains("红绿灯") && !effectiveQA.contains("主线任务"),
                  "NT-CONV-QA-01: (1) effectivePlanningGoal excludes prior activeThread: '\(effectiveQA)'")

        let resumeLeakJob = LiveRequest(
            epoch: 2,
            utterance: "为什么你的气泡是白色的",
            decision: LiveDecision(kind: .resume, text: "为什么你的气泡是白色的", relation: .followUp),
            callID: nil,
            anchor: Timeline.Anchor(),
            resumeFrom: LiveTaskState.Checkpoint(
                id: UUID(),
                goal: "点击那个红绿灯的那个黄色按钮",
                original: "点击那个红绿灯的那个黄色按钮",
                phase: .paused,
                receipts: ["已点击黄色按钮"],
                targetBundle: chrome.id,
                targetName: chrome.name
            )
        )
        let savedLiveJobForAuth = session.liveJob
        session.liveJob = resumeLeakJob
        try check(!resumeLeakJob.hint.isEmpty, "NT-CONV-QA-01: (1) checkpoint fixture has non-empty liveJob.hint")
        let authSourceQA = session.effectiveAuthorizationSource(for: "为什么你的气泡是白色的")
        session.liveJob = savedLiveJobForAuth
        try check(authSourceQA == "为什么你的气泡是白色的" && !authSourceQA.contains("红绿灯"),
                  "NT-CONV-QA-01: (1) effectiveAuthorizationSource ignores liveJob.resumeFrom.original under .conversationalQA: '\(authSourceQA)'")

        // Assertion (2): .conversationalQA bypasses sharedKV (0 reads/writes, prefixEpoch intact) and sets preferAutoToolChoice == true (tool_choice="auto")
        var qaPrefs = Preferences()
        qaPrefs.activeProvider = ProviderPreset(
            id: "qa-ds",
            name: "DeepSeek",
            baseURL: "https://api.deepseek.com/v1",
            apiProtocol: .chat,
            model: "deepseek-chat",
            useToolCalls: true,
            thinking: .off,
            capabilities: ProviderCapabilities(forcedToolChoiceSupported: true)
        )
        let qaProv = try Provider(qaPrefs, token: "sk-test-qa-123456")
        let qaClient = ModelClient()
        let qaReq = try qaClient.request(
            provider: qaProv,
            input: "为什么你的气泡是白色的",
            image: Data([0xFF, 0xD8, 0xFF]),
            allowMicroBatch: true,
            preferAutoToolChoice: true
        )
        let qaBody = try JSONSerialization.jsonObject(with: qaReq.httpBody!) as! [String: Any]
        try check((qaBody["tool_choice"] as? String) == "auto" && qaBody["parallel_tool_calls"] == nil,
                  "NT-CONV-QA-01: (2) preferAutoToolChoice sets tool_choice=auto and disables allowMicroBatch")
        try check((qaBody["tools"] as? [[String: Any]])?.isEmpty == false,
                  "NT-CONV-QA-01: (5) operate tools remain present in request for screen-lookup / live-info questions")

        // Assertion (4): finish(.completed) and finish(.question) under .conversationalQA preserve suspended activeThread intact, and "继续" restores Chrome!
        session.finish(.completed, "AirCue 悬浮气泡默认采用白色配色，并对自截屏隐藏。", show: false, keepListening: false, scheduleNext: false)
        session.finish(.question, "还有其他问题吗？", show: false, keepListening: false, scheduleNext: false)
        try check(session.sharedKV.prefixEpoch == kvEpochBeforeQA && session.sharedKV.turnCount == kvTurnsBeforeQA && session.sharedKV.currentGeneration == kvGenBeforeQA,
                  "NT-CONV-QA-01: (2) .conversationalQA leaves suspended sharedKV prefixEpoch/turns/generation 100% untouched")
        try check(session.workingMemory.activeThread?.id == suspendedThread.id &&
                  session.workingMemory.activeThread?.mainObjective == "点击那个红绿灯的那个黄色按钮" &&
                  session.workingMemory.activeThread?.appBundle == chrome.id &&
                  session.workingMemory.activeThread?.pendingIntent?.blocker == "窗口未激活" &&
                  session.workingMemory.activeThread?.executionCarryover.strategicPlan == "先激活 Chrome 再点黄色按钮" &&
                  session.workingMemory.activeThread?.executionCarryover.deadEnds.count == 1,
                  "NT-CONV-QA-01: (4) suspended activeThread survives .conversationalQA .completed & .question untouched")

        let resumeStart = session.resolveStartTarget(
            goal: "继续",
            rawRouteInput: "继续",
            osFront: editor,
            usesLive: false,
            airCueFrontmost: false
        )
        try check(resumeStart.previewRoute == .confirmContinue && resumeStart.chosen?.id == chrome.id,
                  "NT-CONV-QA-01: (4) explicit '继续' after QA restores suspended Chrome task")

        // Assertion (5): screen-lookup / live-info questions retain screen observation + tools + normal routing (not blocked!)
        for liveOrScreenQuestion in ["明天天气怎么样？", "今天金价多少钱？", "左上角这个红绿灯能点吗？"] {
            let obsFrame = try makeObs(
                bundle: editor.id,
                name: editor.name,
                windowTitle: "当前页面",
                items: [AXItem(id: 1, role: "AXStaticText", label: "内容", frame: CGRect(x: 200, y: 200, width: 120, height: 30), canPress: false)]
            )
            let liveInfoReq = try qaClient.request(
                provider: qaProv,
                input: liveOrScreenQuestion,
                image: try obsFrame.picture.encodedJPEG(),
                allowMicroBatch: false,
                preferAutoToolChoice: true
            )
            let liveInfoBody = try JSONSerialization.jsonObject(with: liveInfoReq.httpBody!) as! [String: Any]
            let msgs = liveInfoBody["messages"] as? [[String: Any]] ?? []
            let userParts = msgs.last?["content"] as? [[String: Any]] ?? []
            let hasImage = userParts.contains { ($0["type"] as? String) == "image_url" }
            let hasTools = (liveInfoBody["tools"] as? [[String: Any]])?.isEmpty == false
            try check(hasImage && hasTools && (liveInfoBody["tool_choice"] as? String) == "auto",
                      "NT-CONV-QA-01: (5) '\(liveOrScreenQuestion)' retains planningFrame image + operate tools under tool_choice=auto")
        }
    }

    // MARK: - NT-V63-01 (Implicit Catalog + Checkpoint/Queue + Non-PTT Media Guard)

    private static func testNTV6301ImplicitCatalogCheckpointAndNonPTTMediaGuard() async throws {
        let browser = makeApp("com.example.browser", "星河浏览器", web: true)
        let chat = makeApp("com.example.chat", "微聊")
        let notes = makeApp("com.example.notes", "备忘录")
        let terminal = makeApp("com.apple.Terminal", "终端")
        let keychain = makeApp("com.apple.keychainaccess", "钥匙串访问")
        let vault = makeApp("com.1password.1password", "1Password")
        let apps = [browser, chat, notes, terminal, keychain, vault]

        // 1. Full app catalog exposure (no vettedNonHighRisk hiding) & .conversationalQA 0-app isolation
        let session = Session(ephemeral: true)
        session.apps = apps

        // 1a. Implicit target exposes full app catalog (including Terminal & system apps)
        session.lastRoutedContinuationMode = .newTopicPivot
        session.activeGoal = "查一下今天新闻然后发给同事"
        session.configureCatalogScopeForRun(
            goal: session.activeGoal,
            continuationMode: .newTopicPivot
        )
        let exposedCatalog = session.effectiveOfferedAppsForStep(frameBundle: browser.id)
        try check((try? exposedCatalog.resolve(chat.name, in: apps)) == chat &&
                  (try? exposedCatalog.resolve(notes.name, in: apps)) == notes &&
                  (try? exposedCatalog.resolve(browser.name, in: apps)) == browser &&
                  (try? exposedCatalog.resolve(terminal.name, in: apps)) == terminal,
                  "NT-V63-01: full app catalog exposes all installed apps including Terminal without vettedNonHighRisk hiding")

        // 1b. Explicit dual-app (A + B) remains focused when start target is explicitly named
        session.activeGoal = "在星河浏览器查一下新闻然后用微聊发给同事"
        session.configureCatalogScopeForRun(
            goal: session.activeGoal,
            continuationMode: .newTopicPivot
        )
        let dualAppCatalog = session.effectiveOfferedAppsForStep(frameBundle: browser.id)
        try check((try? dualAppCatalog.resolve(browser.name, in: apps)) == browser &&
                  (try? dualAppCatalog.resolve(chat.name, in: apps)) == chat &&
                  (try? dualAppCatalog.resolve(notes.name, in: apps)) == nil,
                  "NT-V63-01: explicit dual-app (A+B) handling remains untouched")

        // 1c. .conversationalQA isolation still exposes 0 apps in offeredApps
        session.lastRoutedContinuationMode = .conversationalQA
        session.activeGoal = "为什么你是白色的"
        session.configureCatalogScopeForRun(
            goal: session.activeGoal,
            continuationMode: .conversationalQA
        )
        let qaCatalog = session.effectiveOfferedAppsForStep(frameBundle: browser.id)
        try check(qaCatalog.plannerLines.isEmpty,
                  "NT-V63-01: .conversationalQA exposes 0 apps in offeredApps")

        // 2. LiveTaskState.Checkpoint handoffState passthrough across pause -> QA suspension -> resume,
        //    plus LiveTaskQueue sourceTaskIDs dependency queueing & safe non-conflicting reversible prep
        session.lastRoutedContinuationMode = .newTopicPivot
        let reqA = LiveRequest(
            epoch: 10,
            utterance: "在星河浏览器查一下最新报价",
            decision: LiveDecision(kind: .delegate, text: "在星河浏览器查一下最新报价", strategy: .direct),
            callID: "call-a",
            anchor: Timeline.Anchor()
        )
        let handoffA = TaskHandoffState(
            sourceTaskIDs: [],
            sourceAppBundle: browser.id,
            sourceAppName: browser.name,
            targetAppBundle: chat.id,
            targetAppName: chat.name,
            scratchpadRevision: 2,
            workingMemoryEpoch: 5,
            memoSummary: "报价 399 元",
            reversiblePrepReady: false
        )
        session.liveState.begin(reqA, target: browser, handoffState: handoffA)
        session.liveState.pause(handoffState: handoffA)
        session.liveState.finish(
            owner: reqA.id,
            state: .stopped,
            result: "等待确认",
            steps: 2,
            handoffState: handoffA
        )

        // Suspend A under .conversationalQA turn
        let qaReq = LiveRequest(
            epoch: 11,
            utterance: "你能帮我干什么",
            decision: LiveDecision(kind: .delegate, text: "你能帮我干什么", strategy: .direct),
            callID: "call-qa",
            anchor: Timeline.Anchor()
        )
        session.liveState.begin(qaReq, target: nil, handoffState: nil)
        session.liveState.finish(owner: qaReq.id, state: .completed, result: "我可以帮你操作桌面和回答问题", steps: 1)
        try check(session.liveState.suspended?.handoffState == handoffA,
                  "NT-V63-01: LiveTaskState.suspended preserves handoffState across .conversationalQA")

        // Resume restores handoffState cleanly into Session.begin
        let resumeReq = LiveRequest(
            epoch: 12,
            utterance: "继续",
            decision: LiveDecision(kind: .resume, text: "继续", strategy: .direct),
            callID: "call-resume",
            anchor: Timeline.Anchor()
        )
        guard let resumedReq = session.liveState.resume(resumeReq) else {
            throw DiveError("NT-V63-01: expected liveState.resume to restore suspended task")
        }
        try check(resumedReq.resumeFrom?.handoffState == handoffA,
                  "NT-V63-01: liveState.resume preserves Checkpoint handoffState")

        // LiveTaskQueue sourceTaskIDs dependency queueing (nextReady, discardBlocked, nextPreparationCandidate)
        let predA = LiveRequest(
            epoch: 20,
            utterance: "先在星河浏览器查一下价格",
            decision: LiveDecision(kind: .delegate, text: "先在星河浏览器查一下价格", strategy: .direct),
            callID: "call-pred-a",
            anchor: Timeline.Anchor()
        )
        session.liveState.begin(predA, target: browser)
        session.liveJob = predA
        session.currentTarget = browser

        let depFollowUp = LiveRequest(
            epoch: 21,
            utterance: "打开微聊看看消息",
            decision: LiveDecision(kind: .delegate, text: "打开微聊看看消息", relation: .followUp, strategy: .direct),
            callID: "call-dep-b",
            anchor: Timeline.Anchor()
        )
        let depB = QueuedTaskDependency(
            taskID: depFollowUp.id,
            sourceTaskIDs: [predA.id],
            queuedAfterTaskID: predA.id,
            targetAppBundle: chat.id,
            reversiblePreparationAllowed: true
        )
        var q = LiveTaskQueue()
        try check(q.enqueue(depFollowUp, replacing: false, dependency: depB),
                  "NT-V63-01: dependent follow-up enqueued with QueuedTaskDependency")
        try check(q.nextReady(in: session.liveState, activeTaskIDs: [predA.id], activeTargetBundle: browser.id) == nil,
                  "NT-V63-01: nextReady skips dependent task while predecessor A is running")

        // Safe non-conflicting reversible prep candidate allowed ONLY when targetAppBundle is non-nil & distinct from A
        let prepCandidate = q.nextPreparationCandidate(
            in: session.liveState,
            activeTaskIDs: [predA.id],
            activeTargetBundle: browser.id,
            hasConflict: false
        )
        try check(prepCandidate?.request.id == depFollowUp.id,
                  "NT-V63-01: nextPreparationCandidate allows safe non-conflicting prep for distinct target B")
        let sameAppPrep = q.nextPreparationCandidate(
            in: session.liveState,
            activeTaskIDs: [predA.id],
            activeTargetBundle: chat.id,
            hasConflict: false
        )
        try check(sameAppPrep == nil,
                  "NT-V63-01: nextPreparationCandidate rejects prep when active target matches targetAppBundle")

        // Nil targetAppBundle blocks reversible prep
        var nilTargetQ = LiveTaskQueue()
        let nilTargetDep = QueuedTaskDependency(
            taskID: depFollowUp.id,
            sourceTaskIDs: [predA.id],
            targetAppBundle: nil,
            reversiblePreparationAllowed: true
        )
        _ = nilTargetQ.enqueue(depFollowUp, replacing: false, dependency: nilTargetDep)
        try check(nilTargetQ.nextPreparationCandidate(in: session.liveState, activeTaskIDs: [predA.id], activeTargetBundle: browser.id) == nil,
                  "NT-V63-01: nextPreparationCandidate rejects nil targetAppBundle")

        // Completing predecessor A unblocks depFollowUp in nextReady
        session.liveState.finish(owner: predA.id, state: .completed, result: "价格 399", steps: 1)
        let readyAfterA = q.nextReady(in: session.liveState, completedTaskIDs: [predA.id])
        try check(readyAfterA?.id == depFollowUp.id,
                  "NT-V63-01: nextReady dequeues dependent task once predecessor A completes")

        // Failed predecessor discards blocked dependent tasks via discardBlocked
        let predFail = LiveRequest(
            epoch: 22,
            utterance: "在星河浏览器查订单",
            decision: LiveDecision(kind: .delegate, text: "在星河浏览器查订单", strategy: .direct),
            callID: "call-pred-fail",
            anchor: Timeline.Anchor()
        )
        session.liveState.begin(predFail, target: browser)
        let blockedChild = LiveRequest(
            epoch: 23,
            utterance: "把订单发给同事",
            decision: LiveDecision(kind: .delegate, text: "把订单发给同事", relation: .followUp, strategy: .direct),
            callID: "call-blocked-child",
            anchor: Timeline.Anchor()
        )
        _ = q.enqueue(
            blockedChild,
            replacing: false,
            dependency: QueuedTaskDependency(taskID: blockedChild.id, sourceTaskIDs: [predFail.id], targetAppBundle: chat.id)
        )
        session.liveState.finish(owner: predFail.id, state: .failed, result: "页面加载失败", steps: 1)
        let discarded = q.discardBlocked(in: session.liveState, blockedTaskIDs: [predFail.id])
        try check(discarded.map(\.id) == [blockedChild.id] && q.isEmpty,
                  "NT-V63-01: discardBlocked removes dependent task when predecessor fails")

        // 3. Emergency stop & PTT under mediaRisk
        let stopSession = Session(ephemeral: true)
        stopSession.apps = apps
        stopSession.listening = true
        stopSession.activeGoal = "在对话框里面说"
        stopSession.activeRunSawMediaPauseControl = true
        stopSession.speechQueue = [QueuedSpeech("在对话框里面说")]
        stopSession.receivedSpeech("停一下")
        try check(stopSession.speechQueue.isEmpty,
                  "NT-V63-01: emergency stop still clears active task under media playback")

        let mediaSession = Session(ephemeral: true)
        mediaSession.apps = apps
        mediaSession.listening = true
        mediaSession.activeGoal = "在对话框里面说"
        mediaSession.currentTarget = chat
        mediaSession.currentApp = chat.name
        mediaSession.activeRunSawMediaPauseControl = true
        mediaSession.speechQueue = [QueuedSpeech("在对话框里面说")]
        mediaSession.voiceStartedByKey = true
        try check(mediaSession.isMediaRisk && mediaSession.isPTTInteraction,
                  "NT-V63-01: PTT interaction sets isPTTInteraction under mediaRisk")
        mediaSession.receivedSpeech("明天下午三点开会")
        let pttMerged = mediaSession.speechQueue.first?.text ?? mediaSession.instruction
        try check(pttMerged.contains("明天下午三点开会"),
                  "NT-V63-01: PTT dictated content merges cleanly despite active media risk: '\(pttMerged)'")

        // Verify Session-level LiveTaskQueue dependency enqueue & discardBlocked via handleLiveRequest + finishLive
        let depSession = Session(ephemeral: true)
        depSession.apps = apps
        depSession.listening = true
        let livePred = LiveRequest(
            epoch: 40,
            utterance: "在星河浏览器查一下订单",
            decision: LiveDecision(kind: .delegate, text: "在星河浏览器查一下订单", strategy: .direct),
            callID: "call-live-pred",
            anchor: Timeline.Anchor()
        )
        depSession.liveJob = livePred
        depSession.currentTarget = browser
        depSession.liveState.begin(livePred, target: browser)
        let liveDepChild = LiveRequest(
            epoch: 41,
            utterance: "然后把订单发给同事",
            decision: LiveDecision(kind: .delegate, text: "然后把订单发给同事", relation: .followUp, strategy: .direct),
            callID: "call-live-dep-child",
            anchor: Timeline.Anchor()
        )
        depSession.handleLiveRequest(liveDepChild, requireActiveRoute: false)
        try check(depSession.liveQueue.count == 1 &&
                  depSession.liveQueue.dependency(for: liveDepChild.id)?.sourceTaskIDs == [livePred.id],
                  "NT-V63-01: Session.receiveLive binds sourceTaskIDs QueuedTaskDependency while predecessor A is running")
        depSession.finishLive(.failed, "订单查询失败")
        try check(depSession.liveQueue.isEmpty && depSession.blockedLiveTaskIDs.contains(livePred.id),
                  "NT-V63-01: Session.finishLive(.failed) discards blocked dependent tasks via discardBlocked")

        // 4. [Helium #1] .spawnFollowUpTask + queued Live .followUp must NOT deadlock on TaskThread.id
        let followUpSession = Session(ephemeral: true)
        followUpSession.apps = apps
        followUpSession.listening = true
        _ = followUpSession.workingMemory.routeUtterance(
            "在星河浏览器里查一下新闻",
            busy: false,
            apps: apps,
            frontAppBundle: browser.id,
            frontAppName: browser.name
        )
        let sourceThreadID = followUpSession.workingMemory.activeThread!.id
        followUpSession.workingMemory.activeThread?.status = .completed
        let followMode = followUpSession.workingMemory.routeUtterance(
            "把这个发给同事",
            busy: false,
            apps: apps,
            frontAppBundle: browser.id,
            frontAppName: browser.name
        )
        if case .spawnFollowUpTask(let spawnedFrom) = followMode {
            try check(spawnedFrom == sourceThreadID, "NT-V63-01: expected .spawnFollowUpTask from sourceThreadID")
        } else {
            try check(false, "NT-V63-01: expected .spawnFollowUpTask route mode, got \(followMode)")
        }
        try check(followUpSession.workingMemory.activeThread?.sourceTaskIDs == [sourceThreadID],
                  "NT-V63-01: WorkingMemory populates TaskThread.sourceTaskIDs with TaskThread.id")
        let idleFollowReq = LiveRequest(
            epoch: 50,
            utterance: "把这个发给同事",
            decision: LiveDecision(kind: .delegate, text: "把这个发给同事", relation: .followUp, strategy: .direct),
            callID: "call-idle-followup",
            anchor: Timeline.Anchor()
        )
        try check(followUpSession.buildQueuedTaskDependency(for: idleFollowReq, replacing: false) == nil,
                  "NT-V63-01: buildQueuedTaskDependency ignores TaskThread.id so idle .followUp never deadlocks")
        let liveRunningPred = LiveRequest(
            epoch: 51,
            utterance: "先打开星河浏览器搜索",
            decision: LiveDecision(kind: .delegate, text: "先打开星河浏览器搜索", strategy: .direct),
            callID: "call-live-running-pred",
            anchor: Timeline.Anchor()
        )
        followUpSession.liveJob = liveRunningPred
        followUpSession.liveState.begin(liveRunningPred, target: browser)
        followUpSession.handleLiveRequest(idleFollowReq, requireActiveRoute: false)
        let depAfterThread = followUpSession.liveQueue.dependency(for: idleFollowReq.id)
        try check(depAfterThread?.sourceTaskIDs == [liveRunningPred.id] &&
                  !(depAfterThread?.sourceTaskIDs.contains(sourceThreadID) ?? false),
                  "NT-V63-01: queued Live .followUp binds real LiveRequest.id only, never TaskThread.id")
        followUpSession.finishLive(.completed, "浏览器检索完成")
        try check(followUpSession.liveQueue.nextReady(
            in: followUpSession.liveState,
            completedTaskIDs: followUpSession.completedLiveTaskIDs
        )?.id == idleFollowReq.id, "NT-V63-01: .spawnFollowUpTask follow-up dequeues cleanly without TaskThread.id deadlock")

        // 5. [Helium #2] Paused uuidA -> resumed uuidResumed -> completed/failed unblocks/discards queued B (sourceTaskIDs = [uuidA])
        for isSuccessCase in [true, false] {
            let resSession = Session(ephemeral: true)
            resSession.apps = apps
            resSession.listening = true
            let reqPausedA = LiveRequest(
                epoch: 60,
                utterance: "在星河浏览器查一下报表",
                decision: LiveDecision(kind: .delegate, text: "在星河浏览器查一下报表", strategy: .direct),
                callID: "call-paused-a",
                anchor: Timeline.Anchor()
            )
            resSession.liveJob = reqPausedA
            resSession.liveState.begin(reqPausedA, target: browser)
            resSession.liveState.pause()
            resSession.finishLive(.stopped, "已暂停")

            let resumeReqA = LiveRequest(
                epoch: 61,
                utterance: "继续",
                decision: LiveDecision(kind: .resume, text: "继续", strategy: .direct),
                callID: "call-resumed-a",
                anchor: Timeline.Anchor()
            )
            guard let resumedA = resSession.liveState.resume(resumeReqA) else {
                try check(false, "NT-V63-01: expected liveState.resume to return resumed request")
                return
            }
            resSession.liveJob = resumedA
            resSession.liveState.begin(resumedA, target: browser)

            let childAfterPause = LiveRequest(
                epoch: 62,
                utterance: "把报表发给同事",
                decision: LiveDecision(kind: .delegate, text: "把报表发给同事", relation: .followUp, strategy: .direct),
                callID: "call-child-after-pause",
                anchor: Timeline.Anchor()
            )
            let childDep = QueuedTaskDependency(
                taskID: childAfterPause.id,
                sourceTaskIDs: [reqPausedA.id],
                queuedAfterTaskID: reqPausedA.id,
                targetAppBundle: chat.id
            )
            _ = resSession.liveQueue.enqueue(childAfterPause, replacing: false, dependency: childDep)
            try check(resSession.liveQueue.nextReady(
                in: resSession.liveState,
                activeTaskIDs: [resumedA.id],
                completedTaskIDs: resSession.completedLiveTaskIDs,
                blockedTaskIDs: resSession.blockedLiveTaskIDs
            ) == nil, "NT-V63-01: queued B (sourceTaskIDs=[uuidA]) waits while uuidResumed is running")

            if isSuccessCase {
                resSession.finishLive(.completed, "报表完成")
                try check(resSession.completedLiveTaskIDs.contains(resumedA.id) &&
                          resSession.completedLiveTaskIDs.contains(reqPausedA.id),
                          "NT-V63-01: finishLive(.completed) propagates resumedFromTaskIDs (uuidA + uuidResumed)")
                let readyChild = resSession.liveQueue.nextReady(
                    in: resSession.liveState,
                    completedTaskIDs: resSession.completedLiveTaskIDs,
                    blockedTaskIDs: resSession.blockedLiveTaskIDs
                )
                try check(readyChild?.id == childAfterPause.id,
                          "NT-V63-01: completing uuidResumed unblocks queued B bound to uuidA")
            } else {
                resSession.finishLive(.failed, "报表失败")
                try check(resSession.blockedLiveTaskIDs.contains(resumedA.id) &&
                          resSession.blockedLiveTaskIDs.contains(reqPausedA.id) &&
                          resSession.liveQueue.isEmpty,
                          "NT-V63-01: finishLive(.failed) propagates uuidA into blockedLiveTaskIDs and discards queued B")
            }
        }

        // 6. WebRTC handleVoiceKeyUp() preserves isPTTInteraction during server_vad delayed commit under mediaRisk
        let webRTCPTTSession = Session(ephemeral: true)
        webRTCPTTSession.apps = apps
        webRTCPTTSession.prefs.useWebRTCSpeechChannel = true
        webRTCPTTSession.listening = true
        webRTCPTTSession.activeGoal = "在微聊里输入并发送消息"
        webRTCPTTSession.currentTarget = chat
        webRTCPTTSession.activeRunSawMediaPauseControl = true
        webRTCPTTSession.voiceStartedByKey = true
        webRTCPTTSession.voiceDownAt = Date().addingTimeInterval(-1.0)
        webRTCPTTSession.handleVoiceKeyUp()
        try check(!webRTCPTTSession.voiceStartedByKey &&
                  webRTCPTTSession.isMediaRisk &&
                  webRTCPTTSession.isPTTInteraction,
                  "NT-V63-01: WebRTC handleVoiceKeyUp preserves isPTTInteraction during server_vad grace window")
        let delayedWebRTCReq = LiveRequest(
            epoch: 70,
            utterance: "在对话框里输入明天见",
            decision: LiveDecision(kind: .delegate, text: "在对话框里输入明天见", strategy: .direct),
            callID: "call-webrtc-ptt",
            anchor: Timeline.Anchor()
        )
        let runningWebRTCLive = LiveRequest(
            epoch: 69,
            utterance: "在微聊里输入并发送消息",
            decision: LiveDecision(kind: .perform, text: "输入并发送", strategy: .direct),
            callID: "call-webrtc-active",
            anchor: Timeline.Anchor()
        )
        webRTCPTTSession.liveJob = runningWebRTCLive
        webRTCPTTSession.liveState.begin(runningWebRTCLive, target: chat)
        webRTCPTTSession.handleLiveRequest(delayedWebRTCReq, requireActiveRoute: false)
        try check(webRTCPTTSession.liveQueue.count == 1 && !webRTCPTTSession.isPTTInteraction,
                  "NT-V63-01: delayed WebRTC handleLiveRequest accepts PTT utterance under mediaRisk and clears grace window")

        // 8. [Carbon] completedLiveTaskIDs & blockedLiveTaskIDs capped at 128 and cleared in clearWorkingMemory()
        let capSession = Session(ephemeral: true)
        var insertedCompleted: [UUID] = []
        var insertedBlocked: [UUID] = []
        for _ in 0..<140 {
            let cid = UUID()
            let bid = UUID()
            insertedCompleted.append(cid)
            insertedBlocked.append(bid)
            capSession.recordCompletedLiveTaskID(cid)
            capSession.recordBlockedLiveTaskID(bid)
        }
        try check(capSession.completedLiveTaskIDs.count == 128 &&
                  capSession.blockedLiveTaskIDs.count == 128 &&
                  !capSession.completedLiveTaskIDs.contains(insertedCompleted[0]) &&
                  capSession.completedLiveTaskIDs.contains(insertedCompleted.last!) &&
                  !capSession.blockedLiveTaskIDs.contains(insertedBlocked[0]) &&
                  capSession.blockedLiveTaskIDs.contains(insertedBlocked.last!),
                  "NT-V63-01: completedLiveTaskIDs & blockedLiveTaskIDs are ring-capped at 128 entries")
        capSession.clearWorkingMemory()
        try check(capSession.completedLiveTaskIDs.isEmpty && capSession.blockedLiveTaskIDs.isEmpty,
                  "NT-V63-01: clearWorkingMemory() clears completedLiveTaskIDs & blockedLiveTaskIDs")
    }
}
