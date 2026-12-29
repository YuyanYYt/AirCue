package com.aircue.android.service

import com.aircue.android.engine.SessionPhase
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.RiskPolicy
import com.aircue.android.safety.ScreenNode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ServiceHardeningTest {

    // ---- P1-5 / ADV-He05: SegmentedGesturePlanner ----

    @Test
    fun scrollAndShortDragsUpTo550msRemainSingleSegmentForNativeFling() {
        for (dur in listOf(180L, 280L, 380L, 480L, 550L)) {
            val segs = SegmentedGesturePlanner.planDrag(500f, 1600f, 500f, 700f, dur)
            assertEquals("Expected single segment for ${dur}ms scroll/drag", 1, segs.size)
            assertEquals(dur, segs[0].durationMs)
            assertFalse(segs[0].willContinue)
        }
        val longDrag = SegmentedGesturePlanner.planDrag(500f, 1600f, 500f, 700f, 560L)
        assertTrue("Expected segmented drag above 550ms", longDrag.size >= 2)
        assertEquals(560L, longDrag.sumOf { it.durationMs })
    }

    @Test
    fun longPress400msAndAboveSlicesIntoMax180msSegments() {
        for (dur in listOf(400L, 450L, 600L, 1000L, 2500L)) {
            val segs = SegmentedGesturePlanner.planLongPress(540f, 960f, dur)
            assertTrue("Expected multiple segments for ${dur}ms long press", segs.size >= 2)
            assertEquals("Total duration mismatch for ${dur}ms", dur, segs.sumOf { it.durationMs })
            for (i in segs.indices) {
                assertTrue("Segment $i exceeds 180ms: ${segs[i].durationMs}", segs[i].durationMs <= 180L)
                assertEquals(i < segs.lastIndex, segs[i].willContinue)
                assertEquals(GesturePointF(540f, 960f), segs[i].startPoint)
                assertEquals(GesturePointF(540f, 960f), segs[i].endPoint)
            }
        }
    }

    @Test
    fun dragAndStrokeSegmentsPreserveExactContinuityAndVertices() {
        val drag = SegmentedGesturePlanner.planDrag(100f, 200f, 100f, 1100f, 600L)
        assertEquals(4, drag.size)
        assertEquals(600L, drag.sumOf { it.durationMs })
        assertEquals(GesturePointF(100f, 200f), drag.first().startPoint)
        assertEquals(GesturePointF(100f, 1100f), drag.last().endPoint)
        for (i in 1 until drag.size) {
            assertEquals(drag[i - 1].endPoint, drag[i].startPoint)
            assertTrue(drag[i - 1].willContinue)
        }
        assertFalse(drag.last().willContinue)

        val lShape = listOf(
            GesturePointF(0f, 0f),
            GesturePointF(300f, 0f),
            GesturePointF(300f, 300f),
        )
        val stroke = SegmentedGesturePlanner.planStroke(lShape, 600L)
        assertEquals(4, stroke.size)
        assertEquals(600L, stroke.sumOf { it.durationMs })
        assertEquals(lShape.first(), stroke.first().startPoint)
        assertEquals(lShape.last(), stroke.last().endPoint)
        for (i in 1 until stroke.size) {
            assertEquals(stroke[i - 1].endPoint, stroke[i].startPoint)
        }
        val allPts = stroke.flatMap { it.points }
        assertTrue("Corner vertex must be retained", allPts.any { it == GesturePointF(300f, 0f) })
    }

    @Test
    fun degenerateStrokeInputsHandledSafely() {
        assertTrue(SegmentedGesturePlanner.planStroke(emptyList(), 500L).isEmpty())
        assertTrue(SegmentedGesturePlanner.planStroke(listOf(GesturePointF(1f, 2f)), 500L).isEmpty())
        val zeroLen = SegmentedGesturePlanner.planStroke(
            listOf(GesturePointF(50f, 60f), GesturePointF(50f, 60f)),
            450L,
        )
        assertEquals(3, zeroLen.size)
        assertEquals(450L, zeroLen.sumOf { it.durationMs })
    }

    // ---- P1-5 / ADV-C04 / ADV-C06② / ADV-He08: PillGeometryHelper & PillLayoutHelper ----

    @Test
    fun pillExpandAndOverlapDetectPointsAndCrossingSegments() {
        val pill = PillGeometryHelper.PixelRect(left = 780, top = 120, right = 1050, bottom = 210)
        val expanded = PillGeometryHelper.expandRect(pill, 24)
        assertEquals(PillGeometryHelper.PixelRect(756, 96, 1074, 234), expanded)

        assertFalse(PillGeometryHelper.pathOverlapsRect(listOf(540 to 1500), expanded))
        assertTrue(PillGeometryHelper.pathOverlapsRect(listOf(760 to 150), expanded))
        assertTrue(PillGeometryHelper.pathOverlapsRect(listOf(900 to 900, 900 to 10), expanded))
        assertFalse(PillGeometryHelper.pathOverlapsRect(listOf(200 to 900, 200 to 10), expanded))
    }

    @Test
    fun pillRelocatesToPhysicalOppositeSideThenVertically() {
        val flipped = PillGeometryHelper.chooseRelocatedPlacement(
            pillWidth = 260,
            pillHeight = 90,
            currentY = 120,
            currentAlignRight = true,
            screenWidth = 1080,
            screenHeight = 2400,
            marginPx = 24,
            edgeMarginX = 30,
            minTopY = 120,
            bottomMarginY = 240,
            targetPoints = listOf(920 to 160),
            allowStartOnlyFallback = true,
            edgeMarginLeftPx = 45,
            edgeMarginRightPx = 30,
        )
        assertNotNull(flipped)
        assertFalse(flipped!!.alignRight)
        assertEquals(45, flipped.x)
        assertEquals(120, flipped.y)

        val shiftedDown = PillGeometryHelper.chooseRelocatedPlacement(
            pillWidth = 260,
            pillHeight = 90,
            currentY = 120,
            currentAlignRight = true,
            screenWidth = 1080,
            screenHeight = 2400,
            marginPx = 24,
            edgeMarginX = 30,
            minTopY = 120,
            bottomMarginY = 240,
            targetPoints = listOf(50 to 160, 1030 to 160),
            allowStartOnlyFallback = true,
        )
        assertNotNull(shiftedDown)
        assertTrue(shiftedDown!!.y > 1500)

        val sweepAll = listOf(920 to 160, 120 to 160, 120 to 2100, 920 to 2100)
        assertNotNull(
            PillGeometryHelper.chooseRelocatedPlacement(
                260, 90, 120, true, 1080, 2400, 24, 30, 120, 240, sweepAll, true,
            ),
        )
        assertNull(
            PillGeometryHelper.chooseRelocatedPlacement(
                260, 90, 120, true, 1080, 2400, 24, 30, 120, 240, sweepAll, false,
            ),
        )
    }

    @Test
    fun pillLayoutHelperUsesPhysicalSidesRespectsInsetsAndSkipsRelocationWhileDragging() {
        assertEquals(PillLayoutHelper.GRAVITY_TOP or PillLayoutHelper.GRAVITY_RIGHT, PillLayoutHelper.gravityForSide(true))
        assertEquals(PillLayoutHelper.GRAVITY_TOP or PillLayoutHelper.GRAVITY_LEFT, PillLayoutHelper.gravityForSide(false))

        assertTrue(PillLayoutHelper.shouldSkipRelocation(isUserDragging = true))
        assertFalse(PillLayoutHelper.shouldSkipRelocation(isUserDragging = false))

        // ADV-C04: Pure listening state keeps compact "收起"; active phases show red "终止"
        assertFalse(PillLayoutHelper.isPillTaskActive(SessionPhase.IDLE, false))
        assertFalse(PillLayoutHelper.isPillTaskActive(SessionPhase.LISTENING, false))
        assertTrue(PillLayoutHelper.isPillTaskActive(SessionPhase.LISTENING, true))
        assertTrue(PillLayoutHelper.isPillTaskActive(SessionPhase.THINKING, false))
        assertTrue(PillLayoutHelper.isPillTaskActive(SessionPhase.EXECUTING, false))
        assertTrue(PillLayoutHelper.isPillTaskActive(SessionPhase.REFLECTING, false))

        // Landscape cutout on left (88px) + right nav bar (40px)
        val safe = PillLayoutHelper.resolveSafePillBounds(
            screenWidth = 2400,
            screenHeight = 1080,
            insets = PillLayoutHelper.SafeInsets(left = 88, top = 72, right = 40, bottom = 36),
            extraEdgeMarginX = 20,
            extraTopMarginY = 12,
            extraBottomMarginY = 16,
        )
        assertEquals(108, safe.minLeft)
        assertEquals(2340, safe.maxRight)
        assertEquals(84, safe.minTop)
        assertEquals(1028, safe.maxBottom)

        // Right-aligned offset below inset is clamped up to rightOffsetMin (60); overflow clamped cleanly.
        val clampedRightLow = PillLayoutHelper.clampPillCoords(0, 10, 240, 80, true, safe)
        assertEquals(60 to 84, clampedRightLow)
        val clampedRightHigh = PillLayoutHelper.clampPillCoords(5000, 5000, 240, 80, true, safe)
        assertEquals((2400 - 108 - 240) to (1028 - 80), clampedRightHigh)

        // Left-aligned stays inside [108, 2340 - 240]
        val clampedLeftLow = PillLayoutHelper.clampPillCoords(10, 20, 240, 80, false, safe)
        assertEquals(108 to 84, clampedLeftLow)
        val clampedLeftHigh = PillLayoutHelper.clampPillCoords(5000, 200, 240, 80, false, safe)
        assertEquals((2340 - 240) to 200, clampedLeftHigh)
    }

    // ---- S-2 / H-03 / ADV-He02 / ADV-He09: Split-screen privacy & live-node consistency ----

    @Test
    fun splitScreenEvaluationFailsClosedAndTracksConfirmOrPauseWindows() {
        val activeNormal = WindowPrivacyMetadata(
            windowId = 10,
            type = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
            packageName = "com.example.reader",
            title = "Reader",
            className = "MainActivity",
            isActive = true,
            isSecure = false,
            hasPasswordFocus = false,
            riskPolicy = RiskPolicy.ALLOW,
        )
        val secondaryConfirm = activeNormal.copy(
            windowId = 15,
            packageName = "com.tencent.mm",
            title = "微信",
            isActive = false,
            riskPolicy = RiskPolicy.CONFIRM_OR_PAUSE,
        )
        val imeConfirm = secondaryConfirm.copy(
            windowId = 16,
            type = WindowPrivacyHelper.WINDOW_TYPE_INPUT_METHOD,
        )
        val secondaryPay = activeNormal.copy(
            windowId = 20,
            packageName = "com.eg.android.AlipayGphone",
            title = "支付宝",
            isActive = false,
            riskPolicy = RiskPolicy.HARD_BLOCK,
        )

        val normalEval = WindowPrivacyHelper.evaluateVisibleWindows(listOf(activeNormal))
        assertFalse(normalEval.shouldHardBlockFullFrame)
        assertFalse(normalEval.hasConfirmOrPauseWindow)

        val confirmEval = WindowPrivacyHelper.evaluateVisibleWindows(listOf(activeNormal, secondaryConfirm))
        assertFalse(confirmEval.shouldHardBlockFullFrame)
        assertTrue(confirmEval.hasConfirmOrPauseWindow)

        // IME window should not trigger CONFIRM_OR_PAUSE app flag
        val imeEval = WindowPrivacyHelper.evaluateVisibleWindows(listOf(activeNormal, imeConfirm))
        assertFalse(imeEval.hasConfirmOrPauseWindow)

        val payEval = WindowPrivacyHelper.evaluateVisibleWindows(listOf(activeNormal, secondaryConfirm, secondaryPay))
        assertTrue(payEval.shouldHardBlockFullFrame)
        assertTrue(payEval.hasConfirmOrPauseWindow)
        assertEquals(20, payEval.blockingWindowId)
    }

    @Test
    fun opaqueFocusedAppWindowDetectionOnlyFlagsKnownHardBlockPackages() {
        assertTrue(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = false,
                knownPackage = "com.eg.android.AlipayGphone",
                selfPackage = "com.aircue.android",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = false,
                knownPackage = "com.android.settings",
                selfPackage = "com.aircue.android",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = false,
                knownPackage = "",
                selfPackage = "com.aircue.android",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = false,
                knownPackage = WindowPrivacyHelper.SYSTEM_UI_PACKAGE,
                selfPackage = "com.aircue.android",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = false,
                knownPackage = "com.aircue.android",
                selfPackage = "com.aircue.android",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.isOpaqueFocusedAppWindow(
                windowType = WindowPrivacyHelper.WINDOW_TYPE_APPLICATION,
                isFocused = true,
                hasRoot = true,
                knownPackage = "com.eg.android.AlipayGphone",
                selfPackage = "com.aircue.android",
            ),
        )
    }

    @Test
    fun onlyActiveApplicationWindowNodesAreTraversed() {
        assertTrue(WindowPrivacyHelper.shouldTraverseWindowNodes(WindowPrivacyHelper.WINDOW_TYPE_APPLICATION, true, false))
        assertFalse(WindowPrivacyHelper.shouldTraverseWindowNodes(WindowPrivacyHelper.WINDOW_TYPE_APPLICATION, false, false))
        assertFalse(WindowPrivacyHelper.shouldTraverseWindowNodes(WindowPrivacyHelper.WINDOW_TYPE_INPUT_METHOD, true, false))
        assertFalse(WindowPrivacyHelper.shouldTraverseWindowNodes(WindowPrivacyHelper.WINDOW_TYPE_APPLICATION, true, true))
    }

    @Test
    fun matchesLiveNodeEnforcesEnabledRoleAndStrongIdConsistencyWith24pxTolerance() {
        val bounds = IntRect(100, 1200, 500, 1320)

        // Same viewId, text changed from "加购" -> "确认支付" MUST be rejected
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "加购", "确认支付", "", "",
                true, true, false, false, true, bounds, bounds,
            ),
        )

        // Strong ID with disabled node (liveEnabled = false) MUST be rejected (ADV-He09)
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "加购", "加购", "", "",
                true, true, false, false, false, bounds, bounds,
            ),
        )

        // Strong ID with flipped clickable/editable role MUST be rejected (ADV-He09)
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "加购", "加购", "", "",
                true, false, false, false, true, bounds, bounds,
            ),
        )

        // Minor layout shift (20px <= 24px default tolerance) passes
        assertTrue(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "加购", "加购", "加入购物车", "加入购物车",
                true, true, false, false, true, bounds, IntRect(120, 1218, 518, 1338),
            ),
        )

        // Shift > 24px rejected
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "加购", "加购", "", "",
                true, true, false, false, true, bounds, IntRect(126, 1200, 500, 1320),
            ),
        )

        // WindowId or package mismatch MUST be rejected
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 11, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "id/btn", "id/btn", "确定", "确定", "", "",
                true, true, false, false, true, bounds, bounds,
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.evil.app",
                "android.widget.Button", "android.widget.Button",
                "id/btn", "id/btn", "确定", "确定", "", "",
                true, true, false, false, true, bounds, bounds,
            ),
        )

        // Strong ID with unexpected non-empty live text/desc when target field is empty MUST be rejected.
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "", "确认支付", "", "",
                true, true, false, false, true, bounds, bounds,
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.widget.Button", "android.widget.Button",
                "com.shop.app:id/primary_btn", "com.shop.app:id/primary_btn",
                "确定", "确定", "", "确认转账",
                true, true, false, false, true, bounds, bounds,
            ),
        )

        // Weak ID disabled vs enabled
        assertFalse(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.view.View", "android.view.View",
                "", "", "", "", "", "",
                true, true, false, false, false, bounds, bounds,
            ),
        )
        assertTrue(
            WindowPrivacyHelper.matchesLiveNode(
                10, 10, "com.shop.app", "com.shop.app",
                "android.view.View", "android.view.View",
                "", "", "", "", "", "",
                true, true, false, false, true, bounds, bounds,
            ),
        )
    }

    @Test
    fun windowMatchHelperRejectsFallbackClickOnWindowSwitch() {
        assertTrue(WindowMatchHelper.matchesTargetWindow("com.a", 10, 10, "com.a", 10))
        assertFalse(WindowMatchHelper.matchesTargetWindow("com.a", 10, 10, "com.b", 10))
        assertFalse(WindowMatchHelper.matchesTargetWindow("com.a", 10, 10, "com.a", 11))
        assertFalse(WindowMatchHelper.matchesTargetWindow("com.a", 10, 9, "com.a", 10))
        assertFalse(WindowMatchHelper.matchesTargetWindow("com.a", 10, 10, null, 10))
        assertFalse(WindowMatchHelper.matchesTargetWindow("com.a", 10, 10, "com.a", null))
    }

    // ---- P0-3 / ADV-He06: ServiceRuntimeBridge callbacks ----

    @Test
    fun serviceRuntimeBridgeCallbacksAreIndependentlyInvocable() {
        val prevStop = ServiceRuntimeBridge.onNotificationEmergencyStop
        val prevVoice = ServiceRuntimeBridge.onNotificationStopVoice
        val prevDestroyed = ServiceRuntimeBridge.onVoiceServiceDestroyed
        try {
            var stopCalls = 0
            var voiceCalls = 0
            var destroyedCalls = 0
            ServiceRuntimeBridge.onNotificationEmergencyStop = { stopCalls++ }
            ServiceRuntimeBridge.onNotificationStopVoice = { voiceCalls++ }
            ServiceRuntimeBridge.onVoiceServiceDestroyed = { destroyedCalls++ }
            ServiceRuntimeBridge.onNotificationEmergencyStop?.invoke()
            ServiceRuntimeBridge.onNotificationStopVoice?.invoke()
            ServiceRuntimeBridge.onVoiceServiceDestroyed?.invoke()
            assertEquals(1, stopCalls)
            assertEquals(1, voiceCalls)
            assertEquals(1, destroyedCalls)
        } finally {
            ServiceRuntimeBridge.onNotificationEmergencyStop = prevStop
            ServiceRuntimeBridge.onNotificationStopVoice = prevVoice
            ServiceRuntimeBridge.onVoiceServiceDestroyed = prevDestroyed
        }
    }

    // ---- A02: Focused editable validation without Y-coordinate pinning ----

    @Test
    fun matchesFocusedEditableValidatesIdentityWithoutPinningYCoordinate() {
        assertTrue(
            WindowPrivacyHelper.matchesFocusedEditable(
                nodePackage = "com.example.chat",
                selfPackage = "com.aircue.android",
                isPassword = false,
                isEnabled = true,
                isVisibleToUser = true,
                liveWindowId = 42,
                liveViewId = "com.example.chat:id/input",
                liveClassName = "android.widget.EditText",
                expectedPackage = "com.example.chat",
                expectedWindowId = 42,
                expectedViewId = "com.example.chat:id/input",
                expectedClassName = "android.widget.EditText",
            ),
        )
        // Reject self package, password, disabled, hidden, window/package/viewId/class mismatch
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.aircue.android", "com.aircue.android", false, true, true, 42, "id/in", "EditText",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", true, true, true, 42, "id/in", "EditText",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", false, false, true, 42, "id/in", "EditText",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", false, true, false, 42, "id/in", "EditText",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.other.app", "com.aircue.android", false, true, true, 42, "id/in", "EditText",
                expectedPackage = "com.example.chat", expectedWindowId = 42,
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", false, true, true, 99, "id/in", "EditText",
                expectedPackage = "com.example.chat", expectedWindowId = 42,
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", false, true, true, 42, "id/other", "EditText",
                expectedViewId = "id/in",
            ),
        )
        assertFalse(
            WindowPrivacyHelper.matchesFocusedEditable(
                "com.example.chat", "com.aircue.android", false, true, true, 42, "id/in", "android.widget.TextView",
                expectedClassName = "android.widget.EditText",
            ),
        )
    }

    // ---- A09: ControlledClipboardHelper nonce & rich-clip restore guard ----

    @Test
    fun clipboardRestoreGuardProtectsUserNewClipsIncludingUriIntentAndHtml() {
        val nonce = "nonce-123"
        val hash = "abc123"
        assertTrue(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, false, false, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, null, hash, 1, false, false, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, "other-nonce", hash, 1, false, false, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 2, false, false, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, true, false, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, false, true, false, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, false, false, true, hash))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, false, false, false, "different"))
        assertFalse(ClipboardRestoreGuard.shouldRestore(nonce, nonce, hash, 1, false, false, false, null))
    }

    // ---- A16: ServiceRuntimeBridge.clearActiveProjection notifies only on non-null -> null ----

    @Test
    fun clearActiveProjectionDoesNotNotifyWhenAlreadyNull() {
        val prevStopped = ServiceRuntimeBridge.onProjectionStopped
        try {
            var calls = 0
            ServiceRuntimeBridge.onProjectionStopped = { calls++ }
            ServiceRuntimeBridge.clearActiveProjection()
            ServiceRuntimeBridge.clearActiveProjection()
            assertEquals(0, calls)
        } finally {
            ServiceRuntimeBridge.onProjectionStopped = prevStopped
        }
    }

    // ---- Codex Review Round 2: unlock app window, host payment activity, layout change clamp ----

    @Test
    fun hasVerifiableAppWindowRejectsEmptyAndSystemOnlyTransitions() {
        assertFalse(WindowPrivacyHelper.hasVerifiableAppWindow(emptyList()))
        assertFalse(WindowPrivacyHelper.hasVerifiableAppWindow(listOf(3, WindowPrivacyHelper.WINDOW_TYPE_INPUT_METHOD)))
        assertTrue(WindowPrivacyHelper.hasVerifiableAppWindow(listOf(3, WindowPrivacyHelper.WINDOW_TYPE_APPLICATION)))
    }

    @Test
    fun liveHostBlockedChecksSurfaceActivityOnlyForMatchingPackage() {
        // Host app (WeChat) on WalletPayUI MUST be hard-blocked when surface matches live package
        assertTrue(
            WindowMatchHelper.isLiveHostBlocked(
                livePackage = "com.tencent.mm",
                surfacePackage = "com.tencent.mm",
                surfaceActivity = "com.tencent.mm.plugin.wallet.pay.ui.WalletPayUI",
                surfaceTitle = "支付",
            ),
        )
        // Normal LauncherUI in WeChat is NOT hard-blocked
        assertFalse(
            WindowMatchHelper.isLiveHostBlocked(
                livePackage = "com.tencent.mm",
                surfacePackage = "com.tencent.mm",
                surfaceActivity = "com.tencent.mm.ui.LauncherUI",
                surfaceTitle = "微信",
            ),
        )
        // Stale surface from WeChat WalletPayUI must NOT falsely block Feishu once livePackage changed
        assertFalse(
            WindowMatchHelper.isLiveHostBlocked(
                livePackage = "com.ss.android.lark",
                surfacePackage = "com.tencent.mm",
                surfaceActivity = "com.tencent.mm.plugin.wallet.pay.ui.WalletPayUI",
                surfaceTitle = "支付",
            ),
        )
        // Empty livePackage falls back conservatively to surfacePackage + activity
        assertTrue(
            WindowMatchHelper.isLiveHostBlocked(
                livePackage = "",
                surfacePackage = "com.taobao.taobao",
                surfaceActivity = "CashierActivity",
                surfaceTitle = "收银台",
            ),
        )
        // Dedicated payment package is always blocked regardless of surface details
        assertTrue(
            WindowMatchHelper.isLiveHostBlocked(
                livePackage = "com.eg.android.AlipayGphone",
                surfacePackage = "com.ss.android.lark",
                surfaceActivity = "MainActivity",
                surfaceTitle = "飞书",
            ),
        )
    }

    @Test
    fun shouldClampOnLayoutChangeTriggersOnlyWhenSizeChangesAndNotDragging() {
        assertTrue(PillLayoutHelper.shouldClampOnLayoutChange(false, 0, 0, 300, 140, 0, 0, 200, 80))
        assertTrue(PillLayoutHelper.shouldClampOnLayoutChange(false, 0, 0, 200, 140, 0, 0, 200, 80))
        assertFalse(PillLayoutHelper.shouldClampOnLayoutChange(false, 10, 20, 210, 100, 0, 0, 200, 80))
        assertFalse(PillLayoutHelper.shouldClampOnLayoutChange(true, 0, 0, 300, 140, 0, 0, 200, 80))
    }

    // ---- Phase 1: lazy metadata gate, secure-clear race guard, host-app pill suppression ----

    @Test
    fun shouldReadExtraNodeMetadataSkipsEmptyNonInteractiveContainers() {
        assertFalse(WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive = false, text = "", contentDesc = "   "))
        assertTrue(WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive = true, text = "", contentDesc = ""))
        assertTrue(WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive = false, text = "确认支付", contentDesc = ""))
        assertTrue(WindowPrivacyHelper.shouldReadExtraNodeMetadata(isInteractive = false, text = "", contentDesc = "关闭"))
    }

    @Test
    fun shouldClearSecureFlagGuardsAgainstActiveSecureOrPasswordWindows() {
        assertTrue(WindowPrivacyHelper.shouldClearSecureFlagOnScreenshotSuccess(false, false))
        assertFalse(WindowPrivacyHelper.shouldClearSecureFlagOnScreenshotSuccess(true, false))
        assertFalse(WindowPrivacyHelper.shouldClearSecureFlagOnScreenshotSuccess(false, true))
        assertFalse(WindowPrivacyHelper.shouldClearSecureFlagOnScreenshotSuccess(true, true))
    }

    @Test
    fun shouldShowPillHidesIdlePillOnHostAppWhileKeepingActiveAndConfirmVisible() {
        assertFalse(PillLayoutHelper.shouldShowPill(false, false, SessionPhase.EXECUTING, false))
        assertFalse(PillLayoutHelper.shouldShowPill(true, true, SessionPhase.IDLE, false))
        assertFalse(PillLayoutHelper.shouldShowPill(true, true, SessionPhase.LISTENING, false))
        assertFalse(PillLayoutHelper.shouldShowPill(true, true, SessionPhase.EMERGENCY_STOP, false))
        assertTrue(PillLayoutHelper.shouldShowPill(true, true, SessionPhase.EXECUTING, false))
        assertTrue(PillLayoutHelper.shouldShowPill(true, true, SessionPhase.IDLE, true))
        assertTrue(PillLayoutHelper.shouldShowPill(true, false, SessionPhase.IDLE, false))
        assertTrue(PillLayoutHelper.shouldShowPill(true, false, SessionPhase.LISTENING, false))
    }

    // ---- Author C: ScreenNode fields, badge normalization, balanced IDs, IME labels, contentRect ----

    @Test
    fun screenNodeDefaultsRemainBackwardCompatibleAndExposeNewFields() {
        val defNode = ScreenNode(
            id = 1,
            className = "android.widget.CheckBox",
            text = "同意",
            contentDescription = "",
            viewId = "cb",
            bounds = IntRect(0, 0, 100, 100),
            clickable = true,
            editable = false,
            scrollable = false,
            focused = false,
            isPassword = false,
        )
        assertFalse(defNode.checked)
        assertFalse(defNode.selected)
        assertFalse(defNode.hasClickableAncestor)
        assertNull(defNode.clickableAncestorBounds)

        val anc = IntRect(0, 0, 1080, 180)
        val child = defNode.copy(checked = true, selected = true, hasClickableAncestor = true, clickableAncestorBounds = anc)
        assertTrue(child.checked)
        assertTrue(child.selected)
        assertTrue(child.hasClickableAncestor)
        assertEquals(anc, child.clickableAncestorBounds)
    }

    @Test
    fun textsMatchNormalizedHandlesBadgesWhitespaceAndRejectsSymbolsOrSemanticChange() {
        assertTrue(WindowPrivacyHelper.textsMatchNormalized("消息 (12)", "消息 (15)"))
        assertTrue(WindowPrivacyHelper.textsMatchNormalized("通知[99+]", "通知"))
        assertTrue(WindowPrivacyHelper.textsMatchNormalized("会话（3）", "会话"))
        assertTrue(WindowPrivacyHelper.textsMatchNormalized("  Hello, World! ", "hello world"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("加购", "确认支付"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("+", "-"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("余额 -100", "余额 +100"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("¥100", "$100"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("¥100", "€100"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("50%", "50"))
        assertTrue(WindowPrivacyHelper.textsMatchNormalized("余额 －100", "余额 -100"))
        assertFalse(WindowPrivacyHelper.textsMatchNormalized("选项 1", "选项 2"))
    }

    @Test
    fun passwordNodesAndContainersWithPasswordChildrenNeverMergeLabels() {
        assertFalse(WindowPrivacyHelper.shouldMergeDescendantLabel(true, true, false, false, "", ""))
        assertTrue(WindowPrivacyHelper.shouldMergeDescendantLabel(false, true, false, false, "", ""))
        assertTrue(WindowPrivacyHelper.shouldMergeDescendantLabel(false, false, true, false, "", ""))
        assertTrue(WindowPrivacyHelper.shouldMergeDescendantLabel(false, false, false, true, "", ""))
        assertFalse(WindowPrivacyHelper.shouldMergeDescendantLabel(false, true, false, false, "已有", ""))
        assertEquals("", WindowPrivacyHelper.mergeDescendantSegments(listOf("登录密码", "123456"), sawPasswordChild = true))
        assertEquals("设置 显示", WindowPrivacyHelper.mergeDescendantSegments(listOf("设置", "显示"), sawPasswordChild = false))
    }

    @Test
    fun scrollableContainerDetectionMatchesFlagAndCommonClasses() {
        assertTrue(WindowPrivacyHelper.isScrollableContainer("android.view.View", true))
        assertTrue(WindowPrivacyHelper.isScrollableContainer("androidx.recyclerview.widget.RecyclerView", false))
        assertTrue(WindowPrivacyHelper.isScrollableContainer("android.widget.ListView", false))
        assertTrue(WindowPrivacyHelper.isScrollableContainer("androidx.core.widget.NestedScrollView", false))
        assertFalse(WindowPrivacyHelper.isScrollableContainer("android.widget.LinearLayout", false))
    }

    @Test
    fun selectBalancedNodesPreventsEmptyIconsFromStarvingLabels() {
        fun mk(cls: String, label: String, clickable: Boolean) = ScreenNode(
            id = 0,
            className = cls,
            text = label,
            contentDescription = "",
            viewId = "",
            bounds = IntRect(0, 0, 64, 64),
            clickable = clickable,
            editable = false,
            scrollable = false,
            focused = false,
            isPassword = false,
        )
        val labeled = (1..20).map { mk("Row", "陈韬$it", true) }
        val labels = (1..80).map { mk("TextView", "消息$it", false) }
        val icons = (1..200).map { mk("ImageView", "", true) }

        val selected = WindowPrivacyHelper.selectBalancedNodes(labeled, labels, icons, maxTotal = 255)
        assertEquals(255, selected.size)
        assertEquals(20, selected.count { it.className == "Row" })
        assertEquals(80, selected.count { it.className == "TextView" })
        assertEquals(155, selected.count { it.className == "ImageView" })
        assertEquals((1..255).toList(), selected.map { it.id })

        assertTrue(WindowPrivacyHelper.isReasonablePureIconBounds(IntRect(10, 10, 90, 90), 1080, 2400))
        assertFalse(WindowPrivacyHelper.isReasonablePureIconBounds(IntRect(10, 10, 20, 20), 1080, 2400))
        assertFalse(WindowPrivacyHelper.isReasonablePureIconBounds(IntRect(0, 0, 1000, 1000), 1080, 2400))
    }

    @Test
    fun imeActionLabelMatchesSafeActionsAndRejectsPaymentOrSubstrings() {
        assertTrue(WindowPrivacyHelper.isImeActionLabel("发送", ""))
        assertTrue(WindowPrivacyHelper.isImeActionLabel("", "搜索"))
        assertTrue(WindowPrivacyHelper.isImeActionLabel("搜\u200B索", ""))
        assertTrue(WindowPrivacyHelper.isImeActionLabel("Ｓｅａｒｃｈ", ""))
        assertTrue(WindowPrivacyHelper.isImeActionLabel("Go", ""))
        assertTrue(WindowPrivacyHelper.isImeActionLabel("Enter", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认支付", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认支\u200B付", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("点击发送", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认提交", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("发送", "确认支\u200B付"))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("发红包", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("发送红包", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认收货", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认卸载", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("发送短信", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("确认打款", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("拼单确认", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("提交订单", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("群发", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("拨打", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("清除", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("清空", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("恢复出厂", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("格式化", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("send money", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("send\u200Bsms", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("send message", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("Delete", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("Google", ""))
        assertFalse(WindowPrivacyHelper.isImeActionLabel("Center", ""))

        // Sibling button helper allows ONLY safe search/go labels aligned horizontally to the right.
        assertTrue(WindowPrivacyHelper.isSafeSiblingSearchLabel("搜索", ""))
        assertTrue(WindowPrivacyHelper.isSafeSiblingSearchLabel("前往", ""))
        assertTrue(WindowPrivacyHelper.isSafeSiblingSearchLabel("Search", ""))
        assertTrue(WindowPrivacyHelper.isSafeSiblingSearchLabel("Go", ""))
        assertFalse(WindowPrivacyHelper.isSafeSiblingSearchLabel("发送", ""))
        assertFalse(WindowPrivacyHelper.isSafeSiblingSearchLabel("确认", ""))
        assertFalse(WindowPrivacyHelper.isSafeSiblingSearchLabel("Send", ""))
        assertFalse(WindowPrivacyHelper.isSafeSiblingSearchLabel("Done", ""))
        assertFalse(WindowPrivacyHelper.isSafeSiblingSearchLabel("搜索", "确认支付"))

        val input = IntRect(40, 120, 820, 220)
        assertTrue(WindowPrivacyHelper.isHorizontalSiblingSearchBounds(input, IntRect(836, 130, 1020, 210)))
        assertFalse(WindowPrivacyHelper.isHorizontalSiblingSearchBounds(input, IntRect(40, 260, 1020, 360)))
        assertFalse(WindowPrivacyHelper.isHorizontalSiblingSearchBounds(input, IntRect(10, 130, 38, 210)))
        assertFalse(WindowPrivacyHelper.isHorizontalSiblingSearchBounds(input, input))
    }

    @Test
    fun screenContentRectHelperDerivesFullscreenActiveSplitLetterboxAndRejectsRotationTransition() {
        // Fullscreen exact and scaled same-aspect
        assertEquals(IntRect(0, 0, 1220, 2712), ScreenContentRectHelper.deriveContentRect(1220, 2712, 1220, 2712))
        assertEquals(IntRect(0, 0, 1220, 2712), ScreenContentRectHelper.deriveContentRect(1220, 2712, 610, 1356))
        // Split-screen with matching active window bounds (top half)
        val topHalf = IntRect(0, 0, 1220, 1356)
        assertEquals(topHalf, ScreenContentRectHelper.deriveContentRect(1220, 2712, 1220, 1356, activeWindowBounds = topHalf))
        // Mismatched aspect without active window bounds -> centered letterbox
        val letterbox = ScreenContentRectHelper.deriveContentRect(1220, 2712, 1220, 1356, activeWindowBounds = null)
        assertNotNull(letterbox)
        assertEquals(0, letterbox!!.left)
        assertEquals(1220, letterbox.right)
        assertEquals(678, letterbox.top)
        assertEquals(2034, letterbox.bottom)
        // Pillarbox case (square source inside landscape screen)
        val pillarbox = ScreenContentRectHelper.deriveContentRect(2400, 1080, 1080, 1080, activeWindowBounds = null)
        assertNotNull(pillarbox)
        assertEquals(660, pillarbox!!.left)
        assertEquals(1740, pillarbox.right)
        assertEquals(0, pillarbox.top)
        assertEquals(1080, pillarbox.bottom)
        // Rotation transition frames (opposite orientation without matching active window) MUST return null
        assertNull(ScreenContentRectHelper.deriveContentRect(2400, 1080, 1080, 2400, activeWindowBounds = null))
        assertNull(ScreenContentRectHelper.deriveContentRect(1080, 2400, 2400, 1080, activeWindowBounds = IntRect(0, 0, 1080, 2400)))
        // Landscape split-screen pane with matching active window bounds remains valid
        val topSplit = IntRect(0, 0, 1080, 900)
        assertEquals(topSplit, ScreenContentRectHelper.deriveContentRect(1080, 2400, 1080, 900, activeWindowBounds = topSplit))
    }

    // ---- Batch 1B & 2C: projection scaling/cache, window secure dialog, clipboard session, annotation direction, grant race ----

    @Test
    fun projectionFrameCachePolicyScalesEvenAlignedAndValidatesReuse() {
        val (projW, projH) = ProjectionFrameCachePolicy.computeProjectionDimensions(1220, 2712, maxEdge = 1280)
        assertTrue(projW > 0 && projW % 2 == 0)
        assertTrue(projH > 0 && projH % 2 == 0)
        assertTrue(projW <= 1280 && projH <= 1280)
        assertEquals(
            IntRect(0, 0, 1220, 2712),
            ScreenContentRectHelper.deriveContentRect(1220, 2712, projW, projH),
        )
        assertTrue(ProjectionFrameCachePolicy.isSameAspectAsScreen(1220, 2712, projW, projH))
        assertFalse(ProjectionFrameCachePolicy.isSameAspectAsScreen(1220, 2712, 1220, 1356))

        val baseTime = 10_000_000_000L
        assertTrue(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                cachedGeneration = 7L,
                requestedGeneration = 7L,
                cachedGeometryEpoch = 2L,
                currentGeometryEpoch = 2L,
                isKeyguardLocked = false,
                isWindowSecure = false,
                cachedAtNanos = baseTime,
                nowNanos = baseTime + 200_000_000L,
                lastUiEventNanos = baseTime - 500_000_000L,
                overlayHidden = true,
                requireOverlayHidden = true,
            ),
        )
        // Rejects non-hidden overlay when clean frame is required
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 2L, 2L, false, false,
                baseTime, baseTime + 100_000_000L, baseTime,
                overlayHidden = false, requireOverlayHidden = true,
            ),
        )
        // Rejects stale privacy generation, geometry epoch, lockscreen, secure window, expired age, or newer UI event
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                6L, 7L, 2L, 2L, false, false, baseTime, baseTime + 100_000_000L, baseTime, true, true,
            ),
        )
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 1L, 2L, false, false, baseTime, baseTime + 100_000_000L, baseTime, true, true,
            ),
        )
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 2L, 2L, true, false, baseTime, baseTime + 100_000_000L, baseTime, true, true,
            ),
        )
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 2L, 2L, false, true, baseTime, baseTime + 100_000_000L, baseTime, true, true,
            ),
        )
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 2L, 2L, false, false, baseTime,
                baseTime + ProjectionFrameCachePolicy.MAX_STATIC_REUSE_AGE_NANOS + 1L,
                baseTime, true, true,
            ),
        )
        assertFalse(
            ProjectionFrameCachePolicy.canReuseCachedFrame(
                7L, 7L, 2L, 2L, false, false, baseTime,
                baseTime + 200_000_000L,
                baseTime + ProjectionFrameCachePolicy.UI_EVENT_SKEW_TOLERANCE_NANOS + 1L,
                true, true,
            ),
        )
    }

    @Test
    fun shouldClearWindowSecurePreservesFlagForInAppDialogInSameWindow() {
        assertFalse(
            WindowPrivacyHelper.shouldClearWindowSecureOnStateChange(
                eventWindowId = 12,
                prevWindowId = 12,
                eventPackage = "com.bank.app",
                prevPackage = "com.bank.app",
            ),
        )
        assertTrue(
            WindowPrivacyHelper.shouldClearWindowSecureOnStateChange(
                eventWindowId = 12,
                prevWindowId = 12,
                eventPackage = "com.example.launcher",
                prevPackage = "com.bank.app",
            ),
        )
        assertTrue(
            WindowPrivacyHelper.shouldClearWindowSecureOnStateChange(
                eventWindowId = 15,
                prevWindowId = 12,
                eventPackage = "com.example.launcher",
                prevPackage = "com.bank.app",
            ),
        )
    }

    @Test
    fun clipboardSessionHashGuardRejectsMismatchedOrEmptyHashes() {
        assertTrue(ClipboardRestoreGuard.matchesExpectedSessionHash("abc123", "abc123"))
        assertFalse(ClipboardRestoreGuard.matchesExpectedSessionHash("abc123", "xyz789"))
        assertFalse(ClipboardRestoreGuard.matchesExpectedSessionHash(null, "abc123"))
        assertFalse(ClipboardRestoreGuard.matchesExpectedSessionHash("", ""))
    }

    @Test
    fun annotationGeometryHelperPreservesSegmentDirectionAndNormalizesBoxes() {
        val rtlUp = AnnotationGeometryHelper.clampSegment(800, 1800, 200, 400, 1080, 2400)
        assertEquals(800f, rtlUp.x1, 0.01f)
        assertEquals(1800f, rtlUp.y1, 0.01f)
        assertEquals(200f, rtlUp.x2, 0.01f)
        assertEquals(400f, rtlUp.y2, 0.01f)

        val clamped = AnnotationGeometryHelper.clampSegment(-50, 2600, 1500, -20, 1080, 2400)
        assertEquals(0f, clamped.x1, 0.01f)
        assertEquals(2400f, clamped.y1, 0.01f)
        assertEquals(1080f, clamped.x2, 0.01f)
        assertEquals(0f, clamped.y2, 0.01f)

        val box = AnnotationGeometryHelper.clampBox(700, 900, 100, 300, 1080, 2400)
        assertEquals(100f, box.left, 0.01f)
        assertEquals(300f, box.top, 0.01f)
        assertEquals(700f, box.right, 0.01f)
        assertEquals(900f, box.bottom, 0.01f)
    }

    @Test
    fun pillSafeBoundsRespectsImeInsetHeight() {
        val safe = PillLayoutHelper.resolveSafePillBounds(
            screenWidth = 1080,
            screenHeight = 2400,
            insets = PillLayoutHelper.SafeInsets(left = 0, top = 80, right = 0, bottom = 920),
            extraEdgeMarginX = 20,
            extraTopMarginY = 16,
            extraBottomMarginY = 24,
        )
        assertEquals(2400 - 920 - 24, safe.maxBottom)
        val (_, clampedY) = PillLayoutHelper.clampPillCoords(20, 2000, 260, 100, true, safe)
        assertEquals(safe.maxBottom - 100, clampedY)
    }

    @Test
    fun projectionGrantGuardDoesNotClearNewerGrantOrAdvanceEpochUnexpectedly() {
        val grant1 = MediaProjectionGrant(1, android.content.Intent(), 100L)
        val grant2 = MediaProjectionGrant(2, android.content.Intent(), 200L)
        try {
            ServiceRuntimeBridge.stageProjectionGrant(grant2)
            ServiceRuntimeBridge.clearPendingProjectionGrant(grant1)
            val epochBefore = ServiceRuntimeBridge.currentProjectionEpoch()
            ServiceRuntimeBridge.clearActiveProjection(clearPendingGrant = false)
            assertTrue(ServiceRuntimeBridge.currentProjectionEpoch() > epochBefore)
            val consumed = ServiceRuntimeBridge.consumeProjectionGrant()
            assertEquals(grant2, consumed)
        } finally {
            ServiceRuntimeBridge.clearPendingProjectionGrant()
        }
    }
}
