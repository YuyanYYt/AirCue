package com.aircue.android.safety

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class DestructiveGuardAndBlocklistTest {

    private fun normalCtx(
        pkg: String = "com.example.app",
        activity: String = "MainActivity",
        title: String = "Demo",
        label: String = "",
        targetClass: String = "android.widget.Button",
        editable: Boolean = false,
        clickable: Boolean = true,
        isPassword: Boolean = false,
        isSecure: Boolean = false,
        keyguard: Boolean = false,
        strict: Boolean = false,
        guide: Boolean = false,
        userConfirmed: Boolean = false,
        homeEscape: Boolean = false,
    ) = ReviewContext(
        packageName = pkg,
        activityName = activity,
        windowTitle = title,
        focusedClassName = targetClass,
        targetClassName = targetClass,
        targetIsEditable = editable,
        targetIsClickable = clickable,
        targetLabel = label,
        isPasswordField = isPassword,
        isSecureWindow = isSecure,
        isKeyguardLocked = keyguard,
        strictMode = strict,
        guideMode = guide,
        userConfirmed = userConfirmed,
        userRequestedHomeEscape = homeEscape,
    )

    @Test
    fun twoTierIrreversibleLabelsDefeatNfkcZeroWidthVariationAndDecoyBypass() {
        val bypassLabels = listOf(
            // Fullwidth / mathematical alphanumeric NFKC bypasses (new hardening vs Rust)
            "Ｐａｙ Ｎｏｗ",
            "ｃｏｎｆｉｒｍ ｐａｙｍｅｎｔ",
            "ｕｎｉｎｓｔａｌｌ",
            "𝐅𝐚𝐜𝐭𝐨𝐫𝐲 𝐑𝐞𝐬𝐞𝐭",
            "确\u200B认\uFE0F支\u034F付",
            "永久删除线索",
            "确认支付方式",
            "立即付款方式",
            "确认转账记录",
            "向张三转账·说明：房租",
            "向张三转账\n说明：房租",
            "转账\r\n记录",
            "Confirm Payment\nMethod: Visa",
            "卸\u3164载",
            "Delete\uFFA0 Account",
            // UTF-16 surrogate pair for Unicode variation selector U+E0100.
            "Erase\uDB40\uDD00 All",
            // Android-specific sensitive labels
            "恢复出厂设置",
            "清除全部数据",
            "删除联系人",
            "发送短信",
            "发送红包",
            "立即支付",
            "提交订单",
            "先用后付",
            "授予管理员权限",
            "允许安装未知应用",
        )
        // LongPress, Drag, and Stroke receive identical irreversible gating (BUG-012).
        for (lbl in bypassLabels) {
            assertTrue("Must catch irreversible label: $lbl", DestructiveGuard.isIrreversibleLabel(lbl))
            val res = DestructiveGuard.review(Action.Click(500, 500), normalCtx(label = lbl))
            assertEquals("Must require CONFIRM for $lbl", ReviewVerdict.CONFIRM, res.verdict)
            assertEquals(RiskLevel.HIGH, res.risk)

            val lpRes = DestructiveGuard.review(Action.LongPress(500, 500, 700), normalCtx(label = lbl))
            assertEquals(ReviewVerdict.CONFIRM, lpRes.verdict)
        }
        val dragRes = DestructiveGuard.review(
            Action.Drag(ActionPoint(100, 100), ActionPoint(500, 500)),
            normalCtx(label = "确认支付"),
        )
        assertEquals(ReviewVerdict.CONFIRM, dragRes.verdict)
        val strokeRes = DestructiveGuard.review(
            Action.Stroke(listOf(ActionPoint(10, 10), ActionPoint(200, 200))),
            normalCtx(label = "确认转账"),
        )
        assertEquals(ReviewVerdict.CONFIRM, strokeRes.verdict)

        val safeLabels = listOf(
            "付款方式", "支付方式", "支付设置", "取消支付", "取消付款", "取消转账",
            "转账记录", "转\u200B·账\u200B·记\u200B·录", "转\uFE0E·账\u034F·记\uFE0F·录",
            "删除线", "已删除", "最近删除", "Payment Method", "Transfer History",
            "Order Details", "Cancel Payment", "Strikethrough",
        )
        for (lbl in safeLabels) {
            assertFalse("Safe compound label must NOT trigger: $lbl", DestructiveGuard.isIrreversibleLabel(lbl))
            assertEquals(
                ReviewVerdict.ALLOW,
                DestructiveGuard.review(Action.Click(500, 500), normalCtx(label = lbl)).verdict,
            )
        }
    }

    @Test
    fun userConfirmedNeverOverridesHardBlockRules() {
        val hardBlocks = listOf(
            Action.Shell("rm -rf /") to normalCtx(userConfirmed = true),
            Action.MouseDown(100, 100) to normalCtx(userConfirmed = true),
            Action.Click(100, 100) to normalCtx(isPassword = true, userConfirmed = true),
            Action.Text("abc") to normalCtx(isSecure = true, userConfirmed = true),
            Action.Click(100, 100) to normalCtx(keyguard = true, userConfirmed = true),
            Action.Click(100, 100) to normalCtx(pkg = "com.eg.android.AlipayGphone", userConfirmed = true),
            Action.Click(100, 100) to normalCtx(pkg = "com.twofasapp", userConfirmed = true),
            Action.Click(100, 100) to normalCtx(pkg = "keepass2android.keepass2android", userConfirmed = true),
            Action.Activate("支付宝") to normalCtx(userConfirmed = true),
            Action.Close("app") to normalCtx(userConfirmed = true),
        )
        for ((action, ctx) in hardBlocks) {
            val res = DestructiveGuard.review(action, ctx)
            assertEquals("HARD_BLOCK must ignore userConfirmed for $action / $ctx", ReviewVerdict.BLOCK, res.verdict)
            assertEquals(RiskLevel.HIGH, res.risk)
        }
    }

    @Test
    fun passwordManagerBlocklistTiersAndSharedSystemHostRule() {
        // Hard blocks
        for (pkg in listOf(
            "com.agilebits.onepassword",
            "com.x8bit.bitwarden",
            "com.kunzisoft.keepass.pro",
            "keepass2android.keepass2android",
            "com.google.android.apps.credentialmanager",
            "com.miui.passwords",
            "com.huawei.keychain",
            "com.vivo.cipherchain",
            "com.coloros.encryption",
            "com.google.android.apps.authenticator2",
            "com.twofasapp",
            "com.eg.android.AlipayGphone",
            "com.unionpay",
            "cn.gov.pbc.dcep",
            "cmb.pb",
            "io.metamask",
        )) {
            assertEquals("Expected HARD_BLOCK for $pkg", RiskPolicy.HARD_BLOCK, PasswordManagerBlocklist.evaluate(pkg))
            assertTrue(PasswordManagerBlocklist.shouldDisableTimelineCache(pkg))
        }

        // CONFIRM_OR_PAUSE disables timeline cache and escalates cashier/pay subscreens to HARD_BLOCK.
        assertEquals(RiskPolicy.CONFIRM_OR_PAUSE, PasswordManagerBlocklist.evaluate("com.tencent.mm", "LauncherUI"))
        assertTrue(PasswordManagerBlocklist.shouldDisableTimelineCache("com.tencent.mm", "LauncherUI"))
        assertEquals(
            RiskPolicy.HARD_BLOCK,
            PasswordManagerBlocklist.evaluate("com.tencent.mm", "com.tencent.mm.plugin.wallet.pay.ui.WalletPayUI"),
        )
        assertEquals(
            RiskPolicy.HARD_BLOCK,
            PasswordManagerBlocklist.evaluate("com.taobao.taobao", "CashierActivity", "收银台"),
        )

        // Shared system account hosts MUST NOT be blanket-blocked.
        assertEquals(RiskPolicy.ALLOW, PasswordManagerBlocklist.evaluate("com.google.android.gms", "MapsActivity"))
        assertEquals(RiskPolicy.ALLOW, PasswordManagerBlocklist.evaluate("com.huawei.hwid", "AccountCenter"))
        assertEquals(
            RiskPolicy.HARD_BLOCK,
            PasswordManagerBlocklist.evaluate("com.google.android.gms", "AutofillDialogActivity"),
        )

        // Custom additive blocklist entry works without replacing defaults.
        assertEquals(
            RiskPolicy.HARD_BLOCK,
            PasswordManagerBlocklist.evaluate("com.custom.bank", customHardBlockPackages = setOf("com.custom.bank")),
        )

        // BUG-016: expanded sensitive activity markers & wallet/pay app names.
        for (marker in listOf("remittance", "luckymoney", "hongbao", "redpacket")) {
            assertEquals(
                "Expected HARD_BLOCK for activity marker $marker",
                RiskPolicy.HARD_BLOCK,
                PasswordManagerBlocklist.evaluate("com.tencent.mm", "com.tencent.mm.$marker.PayUI"),
            )
        }
        for (name in listOf("钱包", "wallet", "抖音支付", "samsung pass", "mipay", "samsung pay", "google wallet")) {
            assertTrue(
                "Expected HARD_BLOCK app name marker for $name",
                PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(name),
            )
        }
    }

    @Test
    fun hardBlockAllowsOnlySafeReadOnlyAndExplicitHomeEscape() {
        val vaultCtx = normalCtx(pkg = "com.x8bit.bitwarden")
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Ask("请手动解锁"), vaultCtx).verdict)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Done("已暂停"), vaultCtx).verdict)
        assertEquals(ReviewVerdict.BLOCK, DestructiveGuard.review(Action.Inspect(500, 500), vaultCtx).verdict)
        assertEquals(
            ReviewVerdict.BLOCK,
            DestructiveGuard.review(Action.GlobalAction(GlobalActionType.HOME), vaultCtx).verdict,
        )
        assertEquals(
            ReviewVerdict.ALLOW,
            DestructiveGuard.review(
                Action.GlobalAction(GlobalActionType.HOME),
                normalCtx(pkg = "com.x8bit.bitwarden", homeEscape = true),
            ).verdict,
        )
        // Even explicit homeEscape is blocked while keyguard locked.
        assertEquals(
            ReviewVerdict.BLOCK,
            DestructiveGuard.review(
                Action.GlobalAction(GlobalActionType.HOME),
                normalCtx(keyguard = true, homeEscape = true),
            ).verdict,
        )
    }

    @Test
    fun deleteKeyRequiresEditableAndGuideModeBlocksMutations() {
        val nonEditable = normalCtx(targetClass = "android.widget.ListView", editable = false)
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Key(listOf("BACKSPACE")), nonEditable).verdict)
        // BUG-015: ALT+BACKSPACE and ALT+FORWARD_DELETE outside editable fields require CONFIRM.
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Key(listOf("ALT", "BACKSPACE")), nonEditable).verdict)
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Key(listOf("ALT", "FORWARD_DELETE")), nonEditable).verdict)
        val editable = normalCtx(targetClass = "android.widget.EditText", editable = true, clickable = false)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Key(listOf("BACKSPACE")), editable).verdict)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Key(listOf("ALT", "BACKSPACE")), editable).verdict)

        // BUG-015: activation chords on focused non-editable irreversible buttons require CONFIRM.
        val irreversibleBtn = normalCtx(label = "确认支付", targetClass = "android.widget.Button", editable = false)
        for (chord in listOf(listOf("RETURN"), listOf("SPACE"), listOf("CTRL", "RETURN"), listOf("SHIFT", "RETURN"))) {
            assertEquals(
                "Expected CONFIRM for chord $chord on irreversible button",
                ReviewVerdict.CONFIRM,
                DestructiveGuard.review(Action.Key(chord), irreversibleBtn).verdict,
            )
        }
        assertEquals(
            ReviewVerdict.ALLOW,
            DestructiveGuard.review(Action.Key(listOf("RETURN")), normalCtx(label = "下一步", editable = false)).verdict,
        )

        // Editable-looking clickable button must NOT bypass irreversible label check!
        val fakeEditableBtn = normalCtx(
            label = "确认支付",
            targetClass = "android.widget.EditText",
            editable = true,
            clickable = true,
        )
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Click(100, 100), fakeEditableBtn).verdict)

        // Guide mode blocks mutations while allowing annotations.
        val guideCtx = normalCtx(guide = true)
        assertEquals(ReviewVerdict.BLOCK, DestructiveGuard.review(Action.Click(100, 100), guideCtx).verdict)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Annotate(10, 10, 50, 50), guideCtx).verdict)

        // Close("app") always returns UNSUPPORTED BLOCK.
        val closeApp = DestructiveGuard.review(Action.Close("app"), normalCtx())
        assertEquals(ReviewVerdict.BLOCK, closeApp.verdict)
        assertTrue(closeApp.reason.contains("UNSUPPORTED"))
    }

    @Test
    fun closeIdempotencyGuardHandlesRetrySameTurnAndCausalCascade() {
        val guard = CloseIdempotencyGuard()
        val tab1 = CloseSnapshot("com.browser", windowId = 1, title = "Page 1", tabCount = 3)
        val tab2 = CloseSnapshot("com.browser", windowId = 1, title = "Page 2", tabCount = 2)

        guard.recordClose("tab", tab1, verified = true, voiceEpoch = 10L, speechStartedNanos = 1_000L, completedNanos = 5_000_000_000L)

        // Same target still open -> allow retry.
        assertEquals(
            CloseGuardDecision.Allow,
            guard.evaluateClose(tab1, named = false, utterance = "关闭", voiceEpoch = 10L, speechStartedNanos = 5_100_000_000L),
        )
        // Same voice epoch on newly exposed tab -> block duplicate turn.
        assertTrue(
            guard.evaluateClose(tab2, named = false, utterance = "关闭", voiceEpoch = 10L, speechStartedNanos = 5_100_000_000L)
                is CloseGuardDecision.BlockDuplicateTurn,
        )
        // New turn speaking within 800ms reaction window -> block causal cascade.
        assertTrue(
            guard.evaluateClose(tab2, named = false, utterance = "关闭", voiceEpoch = 11L, speechStartedNanos = 5_700_000_000L)
                is CloseGuardDecision.BlockCausalCascade,
        )
        // Explicit repeat phrasing -> allow.
        assertEquals(
            CloseGuardDecision.Allow,
            guard.evaluateClose(tab2, named = false, utterance = "再关一个", voiceEpoch = 11L, speechStartedNanos = 5_700_000_000L),
        )
        // Speaking after 800ms reaction window -> allow.
        assertEquals(
            CloseGuardDecision.Allow,
            guard.evaluateClose(tab2, named = false, utterance = "关闭", voiceEpoch = 11L, speechStartedNanos = 6_000_000_000L),
        )
        // Overflow-safe check near Long.MAX_VALUE (newly exposed window id=2).
        guard.recordClose("window", tab1, verified = true, voiceEpoch = 20L, speechStartedNanos = 1L, completedNanos = Long.MAX_VALUE - 10L)
        assertTrue(
            guard.evaluateClose(tab2.copy(windowId = 2), named = false, utterance = "关闭", voiceEpoch = 21L, speechStartedNanos = Long.MAX_VALUE - 1L)
                is CloseGuardDecision.BlockCausalCascade,
        )
        // Stutter folding preserves explicit progression and quotes.
        assertEquals("关掉这个页面", CloseIdempotencyGuard.collapseStutteredVerbs("关掉，呃关掉这个页面"))
        assertEquals("关闭“关闭关闭”", CloseIdempotencyGuard.collapseStutteredVerbs("关闭“关闭关闭”"))
    }

    @Test
    fun systemSettingsAllowsNavigationWhileStillGuardingSensitiveClicks() {
        val secCtx = normalCtx(pkg = "com.miui.securitycenter", title = "应用管理")
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Scroll(500, 500, dy = -300), secCtx).verdict)
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Scroll(500, 500, dx = 400, dy = 0), secCtx).verdict)
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Drag(ActionPoint(500, 800), ActionPoint(500, 300)), secCtx).verdict,
        )
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.GlobalAction(GlobalActionType.BACK), secCtx).verdict)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.GlobalAction(GlobalActionType.HOME), secCtx).verdict)
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.GlobalAction(GlobalActionType.RECENTS), secCtx).verdict)
        assertEquals(ReviewVerdict.CONFIRM, DestructiveGuard.review(Action.Click(500, 500), secCtx).verdict)
        assertEquals(
            ReviewVerdict.ALLOW,
            DestructiveGuard.review(Action.Click(500, 500), secCtx.copy(targetLabel = "显示与亮度")).verdict,
        )
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Click(500, 500), secCtx.copy(targetLabel = "无障碍")).verdict,
        )
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Click(500, 500), secCtx.copy(targetLabel = "允许")).verdict,
        )
        // English & expanded Chinese dangerous Settings labels + irreversible check before system_settings_nav.
        for (danger in listOf(
            "Accessibility", "Developer options", "USB debugging", "Factory reset",
            "Clear storage", "Force stop", "Uninstall", "Unknown sources",
            "Screen lock", "Set PIN", "Face unlock", "Permissions", "Always allow",
            "删除账号", "注销账号", "注销账户", "双清", "移除账号", "清除缓存", "确认支付",
        )) {
            assertEquals(
                "Expected CONFIRM for dangerous Settings label: $danger",
                ReviewVerdict.CONFIRM,
                DestructiveGuard.review(Action.Click(500, 500), secCtx.copy(targetLabel = danger)).verdict,
            )
        }
        // Safe English Settings navigation labels remain allowed (no false positives from "lock"/"face").
        for (safe in listOf("Display", "Sound", "About phone", "Clock", "Interface")) {
            assertEquals(
                "Expected ALLOW for safe Settings label: $safe",
                ReviewVerdict.ALLOW,
                DestructiveGuard.review(Action.Click(500, 500), secCtx.copy(targetLabel = safe)).verdict,
            )
        }
        // Leaving Settings / Security Center to open an everyday app needs no extra "允许" popup
        // (hard-blocked apps stay BLOCK and strictMode still confirms).
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Activate("高德地图"), secCtx).verdict)
        assertEquals(
            ReviewVerdict.ALLOW,
            DestructiveGuard.review(Action.Activate("微信"), normalCtx(pkg = "com.android.settings")).verdict,
        )
        assertEquals(ReviewVerdict.BLOCK, DestructiveGuard.review(Action.Activate("支付宝"), secCtx).verdict)
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Activate("高德地图"), secCtx.copy(strictMode = true)).verdict,
        )
        // High-risk system/installer/permission/security-center targets from Settings MUST require CONFIRM.
        for (risky in listOf(
            "com.android.settings",
            "com.android.packageinstaller",
            "com.google.android.permissioncontroller",
            "com.vivo.permissionmanager",
            "com.miui.securitycenter",
            "com.coloros.safecenter",
            "com.huawei.systemmanager",
            "安装器",
            "安全中心",
            "权限管理",
            "手机管家",
        )) {
            assertTrue("Expected high-risk system app target: $risky", DestructiveGuard.isHighRiskSystemAppTarget(risky))
            assertEquals(
                "Expected CONFIRM for Activate($risky) from Settings",
                ReviewVerdict.CONFIRM,
                DestructiveGuard.review(Action.Activate(risky), secCtx).verdict,
            )
        }
        assertFalse(DestructiveGuard.isHighRiskSystemAppTarget("高德地图"))
        assertFalse(DestructiveGuard.isHighRiskSystemAppTarget("com.tencent.mm"))

        // Close("window") behaves like BACK: allowed in normal mode, confirmed in strictMode, blocked in guideMode.
        assertEquals(ReviewVerdict.ALLOW, DestructiveGuard.review(Action.Close("window"), secCtx).verdict)
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Close("window"), secCtx.copy(strictMode = true)).verdict,
        )
        assertEquals(
            ReviewVerdict.BLOCK,
            DestructiveGuard.review(Action.Close("window"), secCtx.copy(guideMode = true)).verdict,
        )
        assertEquals(
            ReviewVerdict.CONFIRM,
            DestructiveGuard.review(Action.Close("tab"), secCtx).verdict,
        )
    }
}
