package com.aircue.android.safety

import java.util.Locale

/**
 * Two-tier Android irreversible action guard + causal close-idempotency guard.
 * Faithfully ports `Core/src/lib.rs` `review()` / `is_irreversible_label()` and
 * `Sources/DestructiveGuard.swift`, with NFKC + evasion-char hardening and Android policies.
 */
object DestructiveGuard {

    /**
     * Tier 1: Unambiguous destructive / payment / wipe / messaging / permission terms.
     * Checked BEFORE stripping [SAFE_COMPOUND_LABELS] so decoy suffixes (e.g. "确认支付方式",
     * "永久删除线索", "Confirm Payment Method") can never strip away an irreversible prefix.
     */
    private val UNAMBIGUOUS_IRREVERSIBLE_TERMS = listOf(
        // macOS baseline
        "清空回收站", "清空废纸篓", "清倒废纸篓",
        "确认支付", "立即付款", "确认转账", "立即转账", "马上转账", "去转账",
        "抹掉", "格式化", "注销账户", "永久删除", "卸载",
        "empty trash", "pay now", "confirm payment", "erase all",
        "delete account", "uninstall", "format disk",
        // Android payment / e-commerce / transfer
        "立即支付", "去支付", "指纹支付", "刷脸支付", "免密支付", "开通免密",
        "确认打款", "银行转账", "发送红包", "发红包", "先用后付", "拼单确认",
        "提交订单", "确认收货", "buy now", "place order", "checkout",
        "send money", "transfer now",
        // Android data / system wipe
        "确认卸载", "恢复出厂", "双清", "清除数据", "清除全部数据",
        "清空聊天记录", "注销账号", "删除账号", "factory reset",
        "clear data", "clear storage", "wipe data",
        // Android messaging / contacts / calls / sensitive permissions
        "删除联系人", "删联系人", "发送短信", "群发", "拨打电话",
        "授予管理员", "设备管理器", "未知应用", "允许安装", "usb调试", "无障碍权限",
        "send sms", "delete contact", "remove contact", "device admin", "unknown sources",
    )

    /** Safe non-destructive compound UI labels stripped strictly per-line between Tier 1 and Tier 2. */
    private val SAFE_COMPOUND_LABELS = listOf(
        "transaction history", "transfer history", "payment settings", "payment methods",
        "payment method", "billing details", "recently deleted", "cancel payment",
        "order details", "deleted items", "strikethrough",
        "付款方式", "支付方式", "支付设置", "取消支付", "取消付款", "取消转账",
        "订单详情", "交易记录", "账单明细", "转账记录", "转账明细", "转账详情",
        "转账设置", "转账限额", "转账说明", "最近删除", "删除线", "已删除",
    )

    /** Tier 2: Context-dependent irreversible terms checked AFTER stripping [SAFE_COMPOUND_LABELS]. */
    private val CONTEXTUAL_IRREVERSIBLE_TERMS = listOf(
        "转账", "打款", "发消息", "send message",
    )

    private val DANGEROUS_SETTINGS_MARKERS = listOf(
        // Chinese
        "无障碍",
        "开发者",
        "usb调试",
        "恢复出厂",
        "格式化",
        "抹掉",
        "重置",
        "卸载",
        "清除数据",
        "清除全部",
        "清除缓存",
        "强制停止",
        "停用",
        "未知应用",
        "未知来源",
        "始终允许",
        "仅使用期间",
        "设备管理员",
        "删除账号",
        "注销账号",
        "注销账户",
        "双清",
        "移除账号",
        "密钥",
        "密码",
        "指纹",
        "面容",
        "锁屏",
        "权限管理",
        "授权",
        "允许",
        // English
        "accessibility",
        "developer",
        "usb debugging",
        "factory reset",
        "erase",
        "format",
        "reset",
        "uninstall",
        "clear data",
        "clear storage",
        "force stop",
        "disable",
        "unknown sources",
        "device admin",
        "password",
        "biometric",
        "fingerprint",
        "permission",
        "always allow",
    )

    private val DANGEROUS_SETTINGS_WORD_REGEX = Regex("""\b(?:root|pin|face|lock)\b""")

    private val PURE_TEXT_FIELD_CLASSES = setOf(
        "android.widget.EditText",
        "androidx.appcompat.widget.AppCompatEditText",
        "android.widget.AutoCompleteTextView",
        "android.widget.MultiAutoCompleteTextView",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
    )

    private val ITEM_DELETE_KEYS = setOf(
        "BACKSPACE",
        "FORWARD_DELETE",
        "CMD+BACKSPACE",
        "ALT+BACKSPACE",
        "ALT+FORWARD_DELETE",
    )

    private val KEY_ACTIVATION_CHORDS = setOf(
        "RETURN",
        "SPACE",
        "CTRL+RETURN",
        "SHIFT+RETURN",
    )

    private val HIGH_RISK_SYSTEM_APP_KEYWORDS = listOf(
        "packageinstaller",
        "permissioncontroller",
        "permissionmanager",
        "securitycenter",
        "safecenter",
        "systemmanager",
        "安装器",
        "安全中心",
        "权限管理",
        "手机管家",
    )

    fun isHighRiskSystemAppTarget(app: String): Boolean {
        val norm = TextSecurity.normalizeForSecurity(app).trim()
        if (norm.isEmpty()) return true
        if (PasswordManagerBlocklist.isSystemSettingsPackage(norm)) return true
        return HIGH_RISK_SYSTEM_APP_KEYWORDS.any { norm.contains(it) }
    }

    /**
     * Checks whether a button/control label denotes an irreversible, payment, wipe, or
     * sensitive communication/permission action. Resistant to zero-width, variation-selector,
     * Hangul-filler, `Cf`, fullwidth/NFKC, middle-dot, spacing, and multiline-fusion evasion.
     */
    fun isIrreversibleLabel(label: String): Boolean {
        if (label.isBlank()) return false
        val normalized = TextSecurity.normalizeForSecurity(label)
        val lines = normalized.split('\n').filter { it.isNotEmpty() }
        if (lines.isEmpty()) return false

        var collapsed = lines.mapNotNull { line ->
            val mapped = buildString(line.length) {
                for (c in line) {
                    append(if (c == '\u00B7' || c == '\u2022') ' ' else c)
                }
            }.trim().replace(Regex("\\s+"), " ")
            mapped.ifEmpty { null }
        }.joinToString("\n")

        var compact = lines.mapNotNull { line ->
            val mapped = buildString(line.length) {
                for (c in line) {
                    if (!c.isWhitespace() && c != '\u00B7' && c != '\u2022') append(c)
                }
            }
            mapped.ifEmpty { null }
        }.joinToString("\n")

        if (matchesTerms(collapsed, compact, UNAMBIGUOUS_IRREVERSIBLE_TERMS)) {
            return true
        }

        for (safe in SAFE_COMPOUND_LABELS) {
            if (collapsed.contains(safe)) {
                collapsed = collapsed.replace(safe, "\n")
            }
            val safeCompact = safe.replace(" ", "")
            if (compact.contains(safeCompact)) {
                compact = compact.replace(safeCompact, "\n")
            }
        }

        return matchesTerms(collapsed, compact, CONTEXTUAL_IRREVERSIBLE_TERMS)
    }

    private fun matchesTerms(collapsed: String, compact: String, terms: List<String>): Boolean =
        terms.any { t -> collapsed.contains(t) || compact.contains(t.replace(" ", "")) }

    /**
     * Evaluates risk for an already-validated [Action] against local trusted [ReviewContext].
     *
     * Security invariant: `ctx.userConfirmed == true` NEVER overrides any `HARD_BLOCK` rule.
     */
    fun review(
        action: Action,
        ctx: ReviewContext,
        customHardBlockPackages: Set<String> = emptySet(),
    ): ReviewResult {
        // 1. Explicitly hard-blocked action kinds (never overridable by userConfirmed).
        when (action) {
            is Action.Shell -> return ReviewResult(
                verdict = ReviewVerdict.BLOCK,
                risk = RiskLevel.HIGH,
                reason = "Android 端已禁用任意 Shell 命令执行。",
                ruleName = "shell_hard_blocked",
            )
            is Action.MouseDown, is Action.MouseUp, is Action.Confirm -> return ReviewResult(
                verdict = ReviewVerdict.BLOCK,
                risk = RiskLevel.HIGH,
                reason = "触屏端不支持原始指针按住/释放操作。",
                ruleName = "raw_pointer_hard_blocked",
            )
            else -> Unit
        }

        // 2. Secret smuggling guard (defense-in-depth; never overridable).
        if (actionContainsSecret(action)) {
            return ReviewResult(
                verdict = ReviewVerdict.BLOCK,
                risk = RiskLevel.HIGH,
                reason = "检测到疑似密钥或凭据内容，已拦截。",
                ruleName = "secret_detected",
            )
        }

        // 3. Hard-blocked security context (keyguard, FLAG_SECURE, isPassword, vaults/banks/2FA).
        val pkgPolicy = PasswordManagerBlocklist.evaluate(
            packageName = ctx.packageName,
            activityName = ctx.activityName,
            windowTitle = ctx.windowTitle,
            customHardBlockPackages = customHardBlockPackages,
        )
        val hardBlockContext = ctx.isKeyguardLocked ||
            ctx.isSecureWindow ||
            ctx.isPasswordField ||
            pkgPolicy == RiskPolicy.HARD_BLOCK

        if (hardBlockContext) {
            val isSafeEscapeHome = action is Action.GlobalAction &&
                action.action == GlobalActionType.HOME &&
                ctx.userRequestedHomeEscape &&
                !ctx.isKeyguardLocked
            val isReadOnlyNonScreen = action is Action.Ask ||
                action is Action.Done ||
                action is Action.Wait ||
                action is Action.ClearAnnotations ||
                action is Action.Release
            if (isReadOnlyNonScreen || isSafeEscapeHome) {
                return ReviewResult(
                    verdict = ReviewVerdict.ALLOW,
                    risk = RiskLevel.LOW,
                    reason = if (isSafeEscapeHome) "用户显式请求返回桌面" else "只读安全响应",
                    ruleName = "hard_block_safe_allow",
                )
            }
            val reason = when {
                ctx.isKeyguardLocked -> "设备已锁屏，已拦截自动化操作并清空缓存。"
                ctx.isSecureWindow -> "当前为系统安全窗口（FLAG_SECURE），已拦截操作与截屏。"
                ctx.isPasswordField -> "当前聚焦密码输入框，已硬拦截自动输入与操作。"
                else -> "已拦截对凭据库/银行/支付敏感应用的操作。"
            }
            return ReviewResult(
                verdict = ReviewVerdict.BLOCK,
                risk = RiskLevel.HIGH,
                reason = reason,
                ruleName = "hard_block_context",
            )
        }

        // 4. Target app checks for Activate / Close (never overridable on HARD_BLOCK or Close("app")).
        if (action is Action.Activate) {
            if (PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(action.app, customHardBlockPackages)) {
                return ReviewResult(
                    verdict = ReviewVerdict.BLOCK,
                    risk = RiskLevel.HIGH,
                    reason = "目标应用属于密码库/银行/支付敏感应用，已直接拒绝自动打开。",
                    ruleName = "activate_hard_block_app",
                )
            }
        }
        if (action is Action.Close) {
            if (action.closeTarget.equals("app", ignoreCase = true)) {
                return ReviewResult(
                    verdict = ReviewVerdict.BLOCK,
                    risk = RiskLevel.HIGH,
                    reason = "UNSUPPORTED: Android 不支持强杀第三方应用，请手动返回桌面或划掉后台卡片。",
                    ruleName = "close_app_unsupported",
                )
            }
            val appName = action.app
            if (appName != null && PasswordManagerBlocklist.isHardBlockedAppNameOrPackage(appName, customHardBlockPackages)) {
                return ReviewResult(
                    verdict = ReviewVerdict.BLOCK,
                    risk = RiskLevel.HIGH,
                    reason = "已拦截对敏感应用的关闭操作。",
                    ruleName = "close_hard_block_app",
                )
            }
        }

        // 5. Read-only / non-mutating actions allowed even in strictMode or guideMode.
        when (action) {
            is Action.Inspect,
            is Action.Wait,
            is Action.Done,
            is Action.Ask,
            is Action.Annotate,
            Action.ClearAnnotations,
            is Action.Move,
            Action.Release,
            -> return ReviewResult(
                verdict = ReviewVerdict.ALLOW,
                risk = RiskLevel.LOW,
                reason = "只读",
                ruleName = "read_only",
            )
            else -> Unit
        }

        // 6. Guide mode ("只标不点"): hard-stop all mutating actions.
        if (ctx.guideMode) {
            return ReviewResult(
                verdict = ReviewVerdict.BLOCK,
                risk = RiskLevel.LOW,
                reason = "引导标注模式下仅绘制标注，不执行真实操作。",
                ruleName = "guide_mode_block",
            )
        }

        // 7. System Settings: allow ordinary menu navigation unless strictMode or targeting dangerous mutations.
        if (PasswordManagerBlocklist.isSystemSettingsPackage(ctx.packageName)) {
            val isSafeVerticalScroll = action is Action.Scroll &&
                kotlin.math.abs(action.dy) >= kotlin.math.abs(action.dx) * 2
            val isSafeNavigation = isSafeVerticalScroll ||
                (action is Action.Activate && !isHighRiskSystemAppTarget(action.app)) ||
                (action is Action.Close && action.closeTarget.equals("window", ignoreCase = true)) ||
                (action is Action.GlobalAction && action.action in setOf(
                    GlobalActionType.BACK,
                    GlobalActionType.HOME,
                    GlobalActionType.RECENTS,
                ))
            if (!isSafeNavigation) {
                val isNavAction = action is Action.Click || action is Action.ClickElement
                val labelRaw = ctx.targetLabel.orEmpty()
                val labelNorm = TextSecurity.normalizeForSecurity(labelRaw)
                val hitsDangerousSetting = isIrreversibleLabel(labelRaw) ||
                    DANGEROUS_SETTINGS_MARKERS.any { labelNorm.contains(it) } ||
                    DANGEROUS_SETTINGS_WORD_REGEX.containsMatchIn(labelNorm)
                if (!ctx.strictMode && isNavAction && labelNorm.isNotBlank() && !hitsDangerousSetting) {
                    return ReviewResult(
                        verdict = ReviewVerdict.ALLOW,
                        risk = RiskLevel.MEDIUM,
                        reason = "常规设置浏览（涉及权限/重置/密码时仍会请您确认）",
                        ruleName = "system_settings_nav",
                    )
                }
                return confirmOrAllow(
                    ctx = ctx,
                    risk = RiskLevel.HIGH,
                    reason = "系统设置变更需要人工确认。",
                    ruleName = "system_settings_confirm",
                )
            }
        }

        // 8. Global actions: QUICK_SETTINGS rated MEDIUM; all respect strictMode.
        if (action is Action.GlobalAction) {
            if (action.action == GlobalActionType.QUICK_SETTINGS) {
                return if (ctx.strictMode) {
                    confirmOrAllow(ctx, RiskLevel.MEDIUM, "展开快捷设置需要确认。", "quick_settings_confirm")
                } else {
                    ReviewResult(ReviewVerdict.ALLOW, RiskLevel.MEDIUM, "展开快捷设置", "quick_settings")
                }
            }
            return if (ctx.strictMode) {
                confirmOrAllow(ctx, RiskLevel.MEDIUM, "逐步确认已开启。", "strict_mode")
            } else {
                ReviewResult(ReviewVerdict.ALLOW, RiskLevel.MEDIUM, "系统全局导航", "global_action")
            }
        }

        // 9. Irreversible button/label gating on Click / ClickElement / LongPress / Drag / Stroke.
        val isIrreversibleTargetAction = action is Action.Click ||
            action is Action.ClickElement ||
            action is Action.LongPress ||
            action is Action.Drag ||
            action is Action.Stroke
        if (isIrreversibleTargetAction) {
            val skipForPureTextField = ctx.targetIsEditable &&
                !ctx.targetIsClickable &&
                ctx.targetClassName in PURE_TEXT_FIELD_CLASSES
            if (!skipForPureTextField && isIrreversibleLabel(ctx.targetLabel)) {
                return confirmOrAllow(
                    ctx = ctx,
                    risk = RiskLevel.HIGH,
                    reason = "检测到不可逆、支付或敏感操作，请人工确认。",
                    ruleName = "irreversible_label",
                )
            }
        }

        // 10. Key deletion outside editable text fields AND activation chords on focused irreversible buttons.
        if (action is Action.Key) {
            val chord = action.keys.joinToString("+")
            if (chord in ITEM_DELETE_KEYS && !ctx.targetIsEditable) {
                return confirmOrAllow(
                    ctx = ctx,
                    risk = RiskLevel.HIGH,
                    reason = "非输入框焦点下的删除按键可能删除条目，请确认。",
                    ruleName = "non_editable_delete_key",
                )
            }
            if (chord in KEY_ACTIVATION_CHORDS && !ctx.targetIsEditable && isIrreversibleLabel(ctx.targetLabel)) {
                return confirmOrAllow(
                    ctx = ctx,
                    risk = RiskLevel.HIGH,
                    reason = "检测到在敏感/不可逆控件上按下确认激活键，请人工确认。",
                    ruleName = "irreversible_key_activation",
                )
            }
        }

        // 11. Strict step-by-step mode.
        if (ctx.strictMode) {
            return confirmOrAllow(ctx, RiskLevel.MEDIUM, "逐步确认已开启。", "strict_mode")
        }

        return ReviewResult(
            verdict = ReviewVerdict.ALLOW,
            risk = RiskLevel.MEDIUM,
            reason = "直接执行",
            ruleName = if (pkgPolicy == RiskPolicy.CONFIRM_OR_PAUSE) "confirm_or_pause_non_irreversible" else "allow_default",
        )
    }

    private fun confirmOrAllow(
        ctx: ReviewContext,
        risk: RiskLevel,
        reason: String,
        ruleName: String,
    ): ReviewResult = if (ctx.userConfirmed) {
        ReviewResult(ReviewVerdict.ALLOW, risk, "用户已确认：$reason", "${ruleName}_confirmed")
    } else {
        ReviewResult(ReviewVerdict.CONFIRM, risk, reason, ruleName)
    }

    private fun actionContainsSecret(action: Action): Boolean = when (action) {
        is Action.Text -> TextSecurity.containsSecret(action.text)
        is Action.Search -> TextSecurity.containsSecret(action.text) ||
            (action.site != null && TextSecurity.containsSecret(action.site))
        is Action.Done -> TextSecurity.containsSecret(action.summary) ||
            (action.evidence != null && TextSecurity.containsSecret(action.evidence)) ||
            (action.remaining != null && TextSecurity.containsSecret(action.remaining))
        is Action.Ask -> TextSecurity.containsSecret(action.question)
        is Action.Annotate -> action.label.isNotEmpty() && TextSecurity.containsSecret(action.label)
        else -> false
    }
}

// ---------------------------------------------------------------------------
// Causal Close Idempotency Guard (ported from Sources/DestructiveGuard.swift)
// ---------------------------------------------------------------------------

data class CloseSnapshot(
    val packageName: String,
    val windowId: Int,
    val title: String,
    val tabCount: Int? = null,
) {
    fun sameTarget(other: CloseSnapshot, closeTarget: String): Boolean {
        if (packageName != other.packageName) return false
        return when (closeTarget.lowercase(Locale.ROOT)) {
            "app" -> true
            "window" -> windowId != 0 && windowId == other.windowId
            "tab" -> {
                if (windowId == 0 || windowId != other.windowId) return false
                if (tabCount != null && other.tabCount != null) {
                    tabCount == other.tabCount && title == other.title
                } else {
                    title.isNotEmpty() && title == other.title
                }
            }
            else -> windowId == other.windowId
        }
    }
}

data class CloseRecord(
    val closeTarget: String,
    val before: CloseSnapshot,
    val verified: Boolean,
    val voiceEpoch: Long?,
    val speechStartedNanos: Long,
    val completedNanos: Long,
)

sealed interface CloseGuardDecision {
    data object Allow : CloseGuardDecision
    data class BlockDuplicateTurn(val reason: String) : CloseGuardDecision
    data class BlockCausalCascade(val reason: String) : CloseGuardDecision
}

class CloseIdempotencyGuard {
    companion object {
        const val CAUSAL_REACTION_WINDOW_NANOS: Long = 800_000_000L

        private val REPEAT_OR_BATCH_MARKERS = listOf(
            "再关", "再退", "再删", "又关", "继续关", "继续删",
            "下一个", "另一个", "再一个", "再关一个", "再删一个",
            "全部", "所有", "全都", "一起", "依次", "批量",
            "两个", "三个", "四个", "五个", "2个", "3个", "两页", "三页", "几个", "多个", "多关",
        )

        private val BATCH_MARKERS = listOf(
            "全部", "所有", "全都", "批量", "依次",
            "两个", "三个", "四个", "五个", "2个", "3个", "两页", "三页", "几个", "多个",
        )

        private val STUTTER_GROUPS = listOf(
            listOf("关闭", "关掉", "关了", "关上", "关一下"),
            listOf("退出", "退出一下"),
            listOf("删除", "删掉", "删了", "删一下"),
        )

        private val FILLERS = listOf("呃", "嗯", "那个", "就是")

        private val QUOTE_PAIRS: Map<Char, Char> = mapOf(
            '"' to '"', '\'' to '\'', '“' to '”', '‘' to '’', '「' to '」',
        )

        private fun containsQuote(text: String): Boolean =
            text.any { it in "\"'“”‘’「」" }

        private fun stripQuotedSegments(text: String): String {
            if (!containsQuote(text)) return text
            val out = StringBuilder(text.length)
            var closing: Char? = null
            for (ch in text) {
                if (closing != null) {
                    if (ch == closing) closing = null
                    continue
                }
                val matchClose = QUOTE_PAIRS[ch]
                if (matchClose != null) {
                    closing = matchClose
                    continue
                }
                out.append(ch)
            }
            return out.toString()
        }

        fun hasExplicitRepeatOrBatch(text: String): Boolean {
            val stripped = stripQuotedSegments(text)
            return REPEAT_OR_BATCH_MARKERS.any { stripped.contains(it) }
        }

        fun isBatchDestructive(text: String): Boolean {
            val stripped = stripQuotedSegments(text)
            return BATCH_MARKERS.any { stripped.contains(it) }
        }

        fun collapseStutteredVerbs(raw: String): String {
            if (raw.isEmpty() || containsQuote(raw) || isBatchDestructive(raw)) return raw
            var text = raw
            var changed = true
            var passes = 0
            while (changed && passes < 6) {
                changed = false
                passes++
                outer@ for (group in STUTTER_GROUPS) {
                    for (first in group) {
                        var searchStart = 0
                        while (searchStart < text.length) {
                            val idx = text.indexOf(first, searchStart)
                            if (idx < 0) break
                            var cursor = idx + first.length
                            while (cursor < text.length) {
                                val ch = text[cursor]
                                if (ch.isWhitespace() || ch in "，,、…") {
                                    cursor++
                                } else {
                                    val filler = FILLERS.firstOrNull { text.startsWith(it, cursor) }
                                    if (filler != null) cursor += filler.length else break
                                }
                            }
                            val second = group.firstOrNull { text.startsWith(it, cursor) }
                            if (second != null) {
                                text = text.replaceRange(idx, cursor + second.length, second)
                                changed = true
                                break@outer
                            }
                            searchStart = idx + first.length
                        }
                    }
                }
            }
            return text
        }
    }

    @Volatile
    var lastClose: CloseRecord? = null
        private set

    fun reset() {
        lastClose = null
    }

    fun recordClose(
        closeTarget: String,
        before: CloseSnapshot,
        verified: Boolean,
        voiceEpoch: Long?,
        speechStartedNanos: Long,
        completedNanos: Long,
    ) {
        lastClose = CloseRecord(
            closeTarget = closeTarget.lowercase(Locale.ROOT),
            before = before,
            verified = verified,
            voiceEpoch = voiceEpoch,
            speechStartedNanos = speechStartedNanos,
            completedNanos = completedNanos,
        )
    }

    /** Overflow-safe evaluation of duplicate-turn and 800ms causal-cascade guards. */
    fun evaluateClose(
        currentTarget: CloseSnapshot,
        named: Boolean,
        utterance: String,
        voiceEpoch: Long?,
        speechStartedNanos: Long,
        reactionWindowNanos: Long = CAUSAL_REACTION_WINDOW_NANOS,
    ): CloseGuardDecision {
        val last = lastClose ?: return CloseGuardDecision.Allow
        if (!last.verified) return CloseGuardDecision.Allow

        // Physical liveness first: allow retry when exact prior target is STILL open.
        if (currentTarget.sameTarget(last.before, last.closeTarget)) {
            return CloseGuardDecision.Allow
        }

        // Hard cap = 1 verified close per single speech turn unless batch or explicit different app.
        if (voiceEpoch != null && last.voiceEpoch == voiceEpoch && !isBatchDestructive(utterance)) {
            val explicitDifferentApp = named &&
                currentTarget.packageName != last.before.packageName &&
                hasExplicitRepeatOrBatch(utterance)
            if (!explicitDifferentApp) {
                return CloseGuardDecision.BlockDuplicateTurn("本轮语音已关闭目标窗口或页面，已拦截重复关闭。")
            }
        }

        if (hasExplicitRepeatOrBatch(utterance)) {
            return CloseGuardDecision.Allow
        }

        val sameAppOrGeneric = !named || currentTarget.packageName == last.before.packageName
        if (sameAppOrGeneric) {
            // Overflow-safe check: started before completion OR within reactionWindowNanos after completion.
            val withinReactionWindow = speechStartedNanos <= last.completedNanos ||
                (speechStartedNanos - last.completedNanos) <= reactionWindowNanos
            if (withinReactionWindow) {
                return CloseGuardDecision.BlockCausalCascade(
                    "刚才的窗口或页面已关闭，当前新露出的界面已保留；如需继续关闭请再说一次。",
                )
            }
        }
        return CloseGuardDecision.Allow
    }
}
