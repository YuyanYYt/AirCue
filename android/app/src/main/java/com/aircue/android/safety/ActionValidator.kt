package com.aircue.android.safety

import java.util.Locale

sealed interface ValidationResult {
    data class Valid(val action: Action, val repaired: Boolean) : ValidationResult
    data class Invalid(val error: String) : ValidationResult
}

/**
 * Strict boundary validator & unambiguous compatibility repairer ported from
 * `Core/src/lib.rs` (`Action::validate`, `compatible`, `normalize_keys`, `validated`).
 *
 * Security invariants:
 * - Rejects duplicate keys (including `\uXXXX` escaped equivalents), lone surrogates,
 *   integer overflows, trailing junk, oversized payloads, and unknown/untrusted fields
 *   (e.g. `confirmed`, `userConfirmed`, `risk`, `strict`, `trust`).
 * - Removes `CTRL+C`, `CTRL+X`, `CTRL+V`, `CTRL+W`, `CTRL+Q` from the key whitelist.
 * - Rejects URI schemes and traversal sequences in `Activate(app)` / `Close(app)`.
 */
object ActionValidator {

    private const val ERR_PARAMS = "动作参数不符合本机限制，请换一种操作方式。"
    private const val ERR_FORMAT = "动作格式不明确，需要重新定位。"

    private val ALLOWED_BUTTONS = setOf("left", "right", "middle")
    private val ALLOWED_SEARCH_SCOPES = setOf("app", "page", "web", "navigate")
    private val ALLOWED_CLOSE_TARGETS = setOf("tab", "window", "app")
    private val ALLOWED_COMPLETIONS = setOf("verified", "progress", "replan", "unverified", "ambient_ignored")
    private val ALLOWED_ANNOTATE_SHAPES = setOf(
        "box", "rectangle", "circle", "arc", "line", "polyline", "arrow", "text1", "label",
    )

    // Android-safe keyboard whitelist: explicitly omits CTRL+C/X/V, CTRL+W/Q, and OS lock/power chords.
    private val ALLOWED_KEY_CHORDS = setOf(
        "RETURN", "TAB", "SHIFT+TAB", "ESC", "SPACE",
        "UP", "DOWN", "LEFT", "RIGHT",
        "BACKSPACE", "FORWARD_DELETE",
        "HOME", "END", "PAGEUP", "PAGEDOWN",
        "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
        "SHIFT+UP", "SHIFT+DOWN", "SHIFT+LEFT", "SHIFT+RIGHT", "SHIFT+HOME", "SHIFT+END", "SHIFT+SPACE",
        "ALT+LEFT", "ALT+RIGHT", "ALT+UP", "ALT+DOWN", "ALT+BACKSPACE", "ALT+FORWARD_DELETE",
        "ALT+SHIFT+LEFT", "ALT+SHIFT+RIGHT",
        "CTRL+A", "CTRL+Z", "CTRL+SHIFT+Z", "CTRL+F", "CTRL+L", "CTRL+RETURN", "SHIFT+RETURN",
        "CTRL+TAB", "CTRL+SHIFT+TAB",
    )

    private val STRICT_POINT_KEYS = setOf("x", "y")

    private val ALLOWED_COMPAT_KEYS = setOf(
        "kind", "action", "type",
        "x", "y", "w", "h", "shape", "label", "color",
        "id", "element_id", "count", "button",
        "from", "to", "points", "smooth", "hold_end_ms",
        "point", "coordinate", "coordinates", "position", "location", "bbox",
        "duration_ms", "ms",
        "cmd", "command", "timeout_sec", "timeout", "timeout_s", "timeout_ms", "cwd",
        "dx", "dy", "relative", "speed",
        "key", "keys", "text", "scope", "site", "app",
        "close_target", "global_action",
        "summary", "completion", "evidence", "remaining",
        "question", "decision_required",
        // Harmless explanatory fields stripped safely (never trusted security fields!)
        "reason", "thought", "explanation", "description", "note", "intent", "intent_tag", "target", "site_status",
    )

    private val STRICT_FIELDS_BY_KIND: Map<String, Set<String>> = mapOf(
        "click" to setOf("kind", "x", "y", "count", "button"),
        "long_press" to setOf("kind", "x", "y", "duration_ms"),
        "click_element" to setOf("kind", "id"),
        "move" to setOf("kind", "x", "y", "relative", "dx", "dy", "speed"),
        "drag" to setOf("kind", "from", "to", "duration_ms"),
        "stroke" to setOf("kind", "points", "duration_ms", "button", "smooth", "hold_end_ms"),
        "scroll" to setOf("kind", "x", "y", "dx", "dy"),
        "inspect" to setOf("kind", "x", "y"),
        "key" to setOf("kind", "keys"),
        "global_action" to setOf("kind", "action"),
        "text" to setOf("kind", "text"),
        "search" to setOf("kind", "text", "scope", "site"),
        "activate" to setOf("kind", "app"),
        "close" to setOf("kind", "close_target", "target", "app"),
        "wait" to setOf("kind", "ms"),
        "done" to setOf("kind", "summary", "completion", "evidence", "remaining"),
        "ask" to setOf("kind", "question", "decision_required"),
        "annotate" to setOf("kind", "x", "y", "w", "h", "shape", "label", "color"),
        "clear_annotations" to setOf("kind"),
        "release" to setOf("kind"),
        "shell" to setOf("kind", "command", "timeout_s", "cwd"),
        "mouse_down" to setOf("kind", "x", "y", "button"),
        "mouse_up" to setOf("kind", "x", "y", "button"),
        "confirm" to setOf("kind", "x", "y", "ms", "button"),
    )

    private val FORBIDDEN_APP_CHARS = charArrayOf('/', ':', '\\', ';', '|', '\u0000')
    private val URI_SCHEME_PREFIX = Regex("(?i)^[a-z][a-z0-9+.-]*://")
    private val PACKED_XY_PATTERN = Regex("""^\s*(\d+(?:\.\d+)?)(?:\s*[,;]\s*|\s+)(\d+(?:\.\d+)?)\s*$""")

    fun validateJson(raw: String): ValidationResult {
        val parsed = when (val res = StrictJson.parse(raw, repairCommas = true)) {
            is StrictJsonResult.Success -> res
            is StrictJsonResult.Failure -> return ValidationResult.Invalid(ERR_FORMAT)
        }
        val obj = parsed.value.asObjOrNull() ?: return ValidationResult.Invalid(ERR_FORMAT)
        return validateObject(obj, alreadyRepaired = parsed.repaired)
    }

    /**
     * Single canonical parser for model-emitted action JSON in both `NORMALIZED_1000` and `IMAGE_PIXELS` modes.
     * Runs strict/unambiguous-compat parsing (rejecting untrusted security fields, duplicate keys, lone surrogates),
     * invokes [normalizer] once to convert pixel coordinates to `0..1000`, and finally enforces [validate].
     */
    fun validateModelJson(
        raw: String,
        normalizer: (Action) -> Action?,
        allowMultilineText: Boolean = false,
    ): ValidationResult {
        val parsed = when (val res = StrictJson.parse(raw, repairCommas = true)) {
            is StrictJsonResult.Success -> res
            is StrictJsonResult.Failure -> return ValidationResult.Invalid(ERR_FORMAT)
        }
        val obj = parsed.value.asObjOrNull() ?: return ValidationResult.Invalid(ERR_FORMAT)
        val strict = parseStrict(obj)
        val (rawAction, repaired) = if (strict != null) {
            strict to parsed.repaired
        } else {
            val compat = parseCompatible(obj) ?: return ValidationResult.Invalid(ERR_FORMAT)
            compat to true
        }
        val normalizedRaw = normalizer(rawAction) ?: return ValidationResult.Invalid(ERR_PARAMS)
        // Preserve explicit `scroll` semantics after pixel->unit normalization so Settings safety
        // guards and FastBurstCycleDetector treat `scroll(from,to)` identically to `scroll(x,y,dx,dy)`.
        val rawKind = (nonEmpty(obj["kind"]) ?: nonEmpty(obj["action"]) ?: nonEmpty(obj["type"]))
            ?.asStringOrNull()?.trim()?.lowercase(Locale.ROOT)
        val normalized = if (rawKind == "scroll" && normalizedRaw is Action.Drag) {
            val dx = (normalizedRaw.to.x - normalizedRaw.from.x).coerceIn(-1000, 1000)
            val dy = (normalizedRaw.to.y - normalizedRaw.from.y).coerceIn(-1000, 1000)
            if (dx == 0 && dy == 0) return ValidationResult.Invalid(ERR_PARAMS)
            Action.Scroll(x = normalizedRaw.from.x, y = normalizedRaw.from.y, dx = dx, dy = dy)
        } else {
            normalizedRaw
        }
        // Check secrets across line breaks BEFORE single-line stripping or Done/Ask folding
        // so split tokens cannot bypass even when allowMultilineText == true.
        val hasSplitSecret = when (normalized) {
            is Action.Text -> TextSecurity.containsSecretAcrossLineBreaks(normalized.text)
            is Action.Done -> TextSecurity.containsSecretAcrossLineBreaks(normalized.summary) ||
                (normalized.evidence != null && TextSecurity.containsSecretAcrossLineBreaks(normalized.evidence)) ||
                (normalized.remaining != null && TextSecurity.containsSecretAcrossLineBreaks(normalized.remaining))
            is Action.Ask -> TextSecurity.containsSecretAcrossLineBreaks(normalized.question)
            else -> false
        }
        if (hasSplitSecret) {
            return ValidationResult.Invalid(ERR_PARAMS)
        }
        val prepared = if (!allowMultilineText && normalized is Action.Text) {
            normalized.copy(text = TextSecurity.stripLineBreaksForSingleLine(normalized.text))
        } else {
            normalized
        }
        return validate(prepared, allowMultilineText = allowMultilineText).let { res ->
            when (res) {
                is ValidationResult.Valid -> ValidationResult.Valid(res.action, repaired || res.repaired)
                is ValidationResult.Invalid -> res
            }
        }
    }

    internal fun validateObject(obj: JsonValue.Obj, alreadyRepaired: Boolean = false): ValidationResult {
        val strict = parseStrict(obj)
        val (action, repaired) = if (strict != null) {
            strict to alreadyRepaired
        } else {
            val compat = parseCompatible(obj) ?: return ValidationResult.Invalid(ERR_FORMAT)
            compat to true
        }
        return validate(action).let { res ->
            when (res) {
                is ValidationResult.Valid -> ValidationResult.Valid(res.action, repaired || res.repaired)
                is ValidationResult.Invalid -> res
            }
        }
    }

    /** Normalizes and validates an already-parsed [Action] (used by both JSON and DSL paths). */
    fun validate(rawAction: Action, allowMultilineText: Boolean = false): ValidationResult {
        var touchRepaired = false
        val normalized: Action = when (rawAction) {
            is Action.Click -> {
                val btn = rawAction.button.trim().lowercase(Locale.ROOT)
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    rawAction.count in 1..3 &&
                    btn in ALLOWED_BUTTONS
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                when {
                    btn == "middle" -> return ValidationResult.Invalid(ERR_PARAMS)
                    btn == "right" && rawAction.count > 1 -> return ValidationResult.Invalid(ERR_PARAMS)
                    btn == "right" -> {
                        touchRepaired = true
                        Action.LongPress(x = rawAction.x, y = rawAction.y, durationMs = 600)
                    }
                    else -> rawAction.copy(button = btn)
                }
            }
            is Action.LongPress -> {
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    rawAction.durationMs in 400..2500
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.ClickElement -> {
                if (rawAction.id !in 1..256) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Move -> {
                val coordsOk = if (rawAction.relative == true) {
                    rawAction.x in 0..1000 &&
                        rawAction.y in 0..1000 &&
                        (rawAction.dx != null || rawAction.dy != null) &&
                        (rawAction.dx == null || rawAction.dx in -1000..1000) &&
                        (rawAction.dy == null || rawAction.dy in -1000..1000)
                } else {
                    rawAction.x in 0..1000 &&
                        rawAction.y in 0..1000 &&
                        (rawAction.dx == null || rawAction.dx in -1000..1000) &&
                        (rawAction.dy == null || rawAction.dy in -1000..1000)
                }
                val speedOk = rawAction.speed == null ||
                    (rawAction.speed.isFinite() && rawAction.speed in 1.0..10_000.0)
                if (!coordsOk || !speedOk) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Drag -> {
                val ok = rawAction.from.isNormalizedValid() &&
                    rawAction.to.isNormalizedValid() &&
                    rawAction.durationMs in 0..5000
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Stroke -> {
                val btn = rawAction.button.trim().lowercase(Locale.ROOT)
                var arcLen = 0L
                for (i in 1 until rawAction.points.size) {
                    val a = rawAction.points[i - 1]
                    val b = rawAction.points[i]
                    arcLen += kotlin.math.abs(a.x - b.x).toLong() + kotlin.math.abs(a.y - b.y).toLong()
                }
                val ok = rawAction.points.size in 2..64 &&
                    rawAction.points.all { it.isNormalizedValid() } &&
                    rawAction.durationMs in 60..8000 &&
                    btn == "left" &&
                    arcLen > 0L &&
                    (rawAction.holdEndMs == null || rawAction.holdEndMs in 0..1000)
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(button = btn)
            }
            is Action.Scroll -> {
                val dxAbs = kotlin.math.abs(rawAction.dx.toLong())
                val dyAbs = kotlin.math.abs(rawAction.dy.toLong())
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    dxAbs <= 2400L &&
                    dyAbs <= 2400L &&
                    (rawAction.dx != 0 || rawAction.dy != 0)
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Inspect -> {
                if (rawAction.x !in 0..1000 || rawAction.y !in 0..1000) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                rawAction
            }
            is Action.Key -> {
                val normKeys = normalizeKeys(rawAction.keys) ?: return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(keys = normKeys)
            }
            is Action.GlobalAction -> rawAction
            is Action.Text -> {
                val textOk = if (allowMultilineText) {
                    TextSecurity.cleanMultiline(rawAction.text, 4096)
                } else {
                    TextSecurity.clean(rawAction.text, 4096)
                }
                if (!textOk || TextSecurity.containsSecretAcrossLineBreaks(rawAction.text)) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                rawAction
            }
            is Action.Search -> {
                val scopeOk = rawAction.scope == null || rawAction.scope in ALLOWED_SEARCH_SCOPES
                val siteOk = rawAction.site == null ||
                    (rawAction.scope == "page" &&
                        TextSecurity.clean(rawAction.site, 100) &&
                        !TextSecurity.containsSecret(rawAction.site))
                if (!TextSecurity.clean(rawAction.text, 200) ||
                    TextSecurity.containsSecret(rawAction.text) ||
                    !scopeOk || !siteOk
                ) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                rawAction
            }
            is Action.Activate -> {
                val app = rawAction.app
                if (!isSafeAppIdentifier(app)) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Close -> {
                val target = rawAction.closeTarget.trim().lowercase(Locale.ROOT)
                val appNorm = rawAction.app?.trim()?.takeIf { it.isNotEmpty() }
                if (target !in ALLOWED_CLOSE_TARGETS) return ValidationResult.Invalid(ERR_PARAMS)
                if (appNorm != null && !isSafeAppIdentifier(appNorm)) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                rawAction.copy(closeTarget = target, app = appNorm)
            }
            is Action.Wait -> {
                if (rawAction.ms !in 0..10_000) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.Done -> {
                if (TextSecurity.containsSecretAcrossLineBreaks(rawAction.summary) ||
                    (rawAction.evidence != null && TextSecurity.containsSecretAcrossLineBreaks(rawAction.evidence)) ||
                    (rawAction.remaining != null && TextSecurity.containsSecretAcrossLineBreaks(rawAction.remaining))
                ) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                val summary = TextSecurity.foldLineBreaksToSpace(rawAction.summary)
                val ev = rawAction.evidence?.let { folded -> if (folded.isBlank()) "" else TextSecurity.foldLineBreaksToSpace(folded) }
                val rem = rawAction.remaining?.let { folded -> if (folded.isBlank()) "" else TextSecurity.foldLineBreaksToSpace(folded) }
                val isAmbient = rawAction.completion == "ambient_ignored"
                val summaryOk = if (isAmbient) {
                    summary.isBlank() ||
                        (TextSecurity.clean(summary, 500) && !TextSecurity.containsSecret(summary))
                } else {
                    TextSecurity.clean(summary, 4096) && !TextSecurity.containsSecret(summary)
                }
                val compOk = rawAction.completion == null || rawAction.completion in ALLOWED_COMPLETIONS
                val evOk = ev == null || ev.isEmpty() || (TextSecurity.clean(ev, 600) && !TextSecurity.containsSecret(ev))
                val remOk = rem == null || rem.isEmpty() || (TextSecurity.clean(rem, 600) && !TextSecurity.containsSecret(rem))
                if (!summaryOk || !compOk || !evOk || !remOk) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(summary = summary, evidence = ev, remaining = rem)
            }
            is Action.Ask -> {
                if (TextSecurity.containsSecretAcrossLineBreaks(rawAction.question)) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                val question = TextSecurity.foldLineBreaksToSpace(rawAction.question)
                if (!TextSecurity.clean(question, 500) ||
                    TextSecurity.containsSecret(question)
                ) {
                    return ValidationResult.Invalid(ERR_PARAMS)
                }
                rawAction.copy(question = question)
            }
            is Action.Annotate -> {
                val rawShape = rawAction.shape.trim().lowercase(Locale.ROOT)
                val shape = if (rawShape == "rect") {
                    touchRepaired = true
                    "rectangle"
                } else {
                    rawShape
                }
                val color = rawAction.color?.let {
                    CoordinateMapper.parseColor(it) ?: return ValidationResult.Invalid(ERR_PARAMS)
                }
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    rawAction.w in 0..1000 &&
                    rawAction.h in 0..1000 &&
                    rawAction.x + rawAction.w <= 1000 &&
                    rawAction.y + rawAction.h <= 1000 &&
                    shape in ALLOWED_ANNOTATE_SHAPES &&
                    (rawAction.label.isEmpty() ||
                        (TextSecurity.clean(rawAction.label, 120) && !TextSecurity.containsSecret(rawAction.label)))
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(shape = shape, color = color)
            }
            Action.ClearAnnotations -> Action.ClearAnnotations
            Action.Release -> Action.Release
            is Action.Shell -> {
                val ok = rawAction.command.isNotBlank() &&
                    TextSecurity.codePointCount(rawAction.command) <= 8192 &&
                    !rawAction.command.contains('\u0000') &&
                    (rawAction.timeoutS == null || rawAction.timeoutS in 1..120) &&
                    (rawAction.cwd == null || (TextSecurity.clean(rawAction.cwd, 1024) && !rawAction.cwd.contains("..")))
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction
            }
            is Action.MouseDown -> {
                val btn = rawAction.button?.trim()?.lowercase(Locale.ROOT)
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    (btn == null || btn in ALLOWED_BUTTONS)
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(button = btn)
            }
            is Action.MouseUp -> {
                val btn = rawAction.button?.trim()?.lowercase(Locale.ROOT)
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    (btn == null || btn in ALLOWED_BUTTONS)
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(button = btn)
            }
            is Action.Confirm -> {
                val btn = rawAction.button?.trim()?.lowercase(Locale.ROOT)
                val ok = rawAction.x in 0..1000 &&
                    rawAction.y in 0..1000 &&
                    rawAction.ms in 1..10_000 &&
                    (btn == null || btn in ALLOWED_BUTTONS)
                if (!ok) return ValidationResult.Invalid(ERR_PARAMS)
                rawAction.copy(button = btn)
            }
        }
        return ValidationResult.Valid(normalized, repaired = touchRepaired)
    }

    private fun isSafeAppIdentifier(app: String): Boolean {
        if (!TextSecurity.clean(app, 90)) return false
        if (URI_SCHEME_PREFIX.containsMatchIn(app.trim())) return false
        if (app.contains("..")) return false
        if (app.any { it in FORBIDDEN_APP_CHARS }) return false
        return true
    }

    /**
     * Normalizes key aliases, canonicalizes modifier order, rejects duplicate modifiers,
     * and enforces the Android-safe keyboard chord whitelist (no CTRL+C/X/V, CTRL+W/Q).
     */
    fun normalizeKeys(rawKeys: List<String>): List<String>? {
        if (rawKeys.isEmpty() || rawKeys.size > 3) return null
        val mapped = rawKeys.map { raw ->
            when (val k = raw.trim().uppercase(Locale.ROOT)) {
                "COMMAND", "⌘" -> "CMD"
                "ENTER", "↩" -> "RETURN"
                "ESCAPE", "⎋" -> "ESC"
                "OPTION", "⌥" -> "ALT"
                "CONTROL", "⌃" -> "CTRL"
                "⇧" -> "SHIFT"
                "DELETE", "⌫" -> "BACKSPACE"
                "FORWARDDELETE", "⌦" -> "FORWARD_DELETE"
                "COMMA" -> ","
                "PERIOD", "DOT" -> "."
                "SLASH" -> "/"
                "PLUS", "EQUAL", "EQUALS" -> "="
                "MINUS", "HYPHEN" -> "-"
                "LEFTBRACKET" -> "["
                "RIGHTBRACKET" -> "]"
                "SEMICOLON" -> ";"
                "QUOTE", "APOSTROPHE" -> "'"
                "BACKSLASH" -> "\\"
                "BACKTICK", "GRAVE" -> "`"
                "PAGE_UP" -> "PAGEUP"
                "PAGE_DOWN" -> "PAGEDOWN"
                else -> k
            }
        }.toMutableList()

        if (mapped.size >= 2) {
            val isMod: (String) -> Boolean = { it == "CMD" || it == "SHIFT" || it == "ALT" || it == "CTRL" }
            val modCount = mapped.size - 1
            if (mapped.subList(0, modCount).all(isMod) && !isMod(mapped[modCount])) {
                val sortedMods = mapped.subList(0, modCount).sortedBy {
                    when (it) {
                        "CMD" -> 0
                        "CTRL" -> 1
                        "ALT" -> 2
                        "SHIFT" -> 3
                        else -> 4
                    }
                }
                for (i in 1 until sortedMods.size) {
                    if (sortedMods[i - 1] == sortedMods[i]) return null
                }
                for (i in sortedMods.indices) mapped[i] = sortedMods[i]
            }
        }
        val chord = mapped.joinToString("+")
        return if (chord in ALLOWED_KEY_CHORDS) mapped else null
    }

    internal fun parseGlobalActionType(raw: String): GlobalActionType? =
        when (raw.trim().lowercase(Locale.ROOT)) {
            "back", "global_action_back" -> GlobalActionType.BACK
            "home", "global_action_home" -> GlobalActionType.HOME
            "recents", "recent", "overview", "global_action_recents" -> GlobalActionType.RECENTS
            "notifications", "notification_shade", "global_action_notifications" -> GlobalActionType.NOTIFICATIONS
            "quick_settings", "quicksettings", "global_action_quick_settings" -> GlobalActionType.QUICK_SETTINGS
            // LOCK_SCREEN deliberately excluded.
            else -> null
        }

    private fun parseStrict(obj: JsonValue.Obj): Action? {
        val kind = obj["kind"]?.asStringOrNull() ?: return null
        val allowed = STRICT_FIELDS_BY_KIND[kind] ?: return null
        if (!allowed.containsAll(obj.fields.keys)) return null

        return when (kind) {
            "click" -> Action.Click(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                count = obj["count"]?.let { it.asExactIntOrNull() ?: return null } ?: 1,
                button = obj["button"]?.let { it.asStringOrNull() ?: return null } ?: "left",
            )
            "long_press" -> Action.LongPress(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                durationMs = obj["duration_ms"]?.let { it.asExactIntOrNull() ?: return null } ?: 600,
            )
            "click_element" -> Action.ClickElement(
                id = obj["id"]?.asExactIntOrNull() ?: return null,
            )
            "move" -> Action.Move(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                relative = obj["relative"]?.let { it.asBoolOrNull() ?: return null },
                dx = obj["dx"]?.let { it.asExactIntOrNull() ?: return null },
                dy = obj["dy"]?.let { it.asExactIntOrNull() ?: return null },
                speed = obj["speed"]?.let { it.asDoubleOrNull() ?: return null },
            )
            "drag" -> Action.Drag(
                from = parseStrictPoint(obj["from"] ?: return null) ?: return null,
                to = parseStrictPoint(obj["to"] ?: return null) ?: return null,
                durationMs = obj["duration_ms"]?.let { it.asExactIntOrNull() ?: return null } ?: 300,
            )
            "stroke" -> {
                val arr = obj["points"]?.asArrOrNull() ?: return null
                val pts = arr.items.map { parseStrictPoint(it) ?: return null }
                Action.Stroke(
                    points = pts,
                    durationMs = obj["duration_ms"]?.let { it.asExactIntOrNull() ?: return null } ?: 450,
                    button = obj["button"]?.let { it.asStringOrNull() ?: return null } ?: "left",
                    smooth = obj["smooth"]?.let { it.asBoolOrNull() ?: return null } ?: true,
                    holdEndMs = obj["hold_end_ms"]?.let { it.asExactIntOrNull() ?: return null },
                )
            }
            "scroll" -> Action.Scroll(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                dx = obj["dx"]?.let { it.asExactIntOrNull() ?: return null } ?: 0,
                dy = obj["dy"]?.let { it.asExactIntOrNull() ?: return null } ?: 0,
            )
            "inspect" -> Action.Inspect(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
            )
            "key" -> {
                val arr = obj["keys"]?.asArrOrNull() ?: return null
                val keys = arr.items.map { it.asStringOrNull() ?: return null }
                Action.Key(keys)
            }
            "global_action" -> {
                val act = obj["action"]?.asStringOrNull() ?: return null
                Action.GlobalAction(parseGlobalActionType(act) ?: return null)
            }
            "text" -> Action.Text(obj["text"]?.asStringOrNull() ?: return null)
            "search" -> Action.Search(
                text = obj["text"]?.asStringOrNull() ?: return null,
                scope = obj["scope"]?.let { it.asStringOrNull() ?: return null },
                site = obj["site"]?.let { it.asStringOrNull() ?: return null },
            )
            "activate" -> Action.Activate(obj["app"]?.asStringOrNull() ?: return null)
            "close" -> {
                if (obj.containsKey("close_target") && obj.containsKey("target")) return null
                val t = (obj["close_target"] ?: obj["target"])?.asStringOrNull() ?: return null
                Action.Close(
                    closeTarget = t,
                    app = obj["app"]?.let { it.asStringOrNull() ?: return null },
                )
            }
            "wait" -> Action.Wait(
                ms = obj["ms"]?.let { it.asExactIntOrNull() ?: return null } ?: 400,
            )
            "done" -> Action.Done(
                summary = obj["summary"]?.let { it.asStringOrNull() ?: return null } ?: "",
                completion = obj["completion"]?.let { it.asStringOrNull() ?: return null },
                evidence = obj["evidence"]?.let { it.asStringOrNull() ?: return null },
                remaining = obj["remaining"]?.let { it.asStringOrNull() ?: return null },
            )
            "ask" -> Action.Ask(
                question = obj["question"]?.asStringOrNull() ?: return null,
                decisionRequired = obj["decision_required"]?.let { it.asBoolOrNull() ?: return null },
            )
            "annotate" -> Action.Annotate(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                w = obj["w"]?.let { it.asExactIntOrNull() ?: return null } ?: 0,
                h = obj["h"]?.let { it.asExactIntOrNull() ?: return null } ?: 0,
                shape = obj["shape"]?.let { it.asStringOrNull() ?: return null } ?: "box",
                label = obj["label"]?.let { it.asStringOrNull() ?: return null } ?: "",
                color = obj["color"]?.let { it.asStringOrNull() ?: return null },
            )
            "clear_annotations" -> Action.ClearAnnotations
            "release" -> Action.Release
            "shell" -> Action.Shell(
                command = obj["command"]?.asStringOrNull() ?: return null,
                timeoutS = obj["timeout_s"]?.let { it.asExactIntOrNull() ?: return null },
                cwd = obj["cwd"]?.let { it.asStringOrNull() ?: return null },
            )
            "mouse_down" -> Action.MouseDown(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                button = obj["button"]?.let { it.asStringOrNull() ?: return null },
            )
            "mouse_up" -> Action.MouseUp(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                button = obj["button"]?.let { it.asStringOrNull() ?: return null },
            )
            "confirm" -> Action.Confirm(
                x = obj["x"]?.asExactIntOrNull() ?: return null,
                y = obj["y"]?.asExactIntOrNull() ?: return null,
                ms = obj["ms"]?.asExactIntOrNull() ?: return null,
                button = obj["button"]?.let { it.asStringOrNull() ?: return null },
            )
            else -> null
        }
    }

    private fun parseStrictPoint(v: JsonValue): ActionPoint? {
        val o = v.asObjOrNull() ?: return null
        if (!STRICT_POINT_KEYS.containsAll(o.fields.keys) || o.fields.size != 2) return null
        val x = o["x"]?.asExactIntOrNull() ?: return null
        val y = o["y"]?.asExactIntOrNull() ?: return null
        return ActionPoint(x, y)
    }

    private fun parseCompatInt(v: JsonValue): Int? = when (v) {
        is JsonValue.NumInt -> if (v.value in Int.MIN_VALUE..Int.MAX_VALUE) v.value.toInt() else null
        is JsonValue.NumDouble -> {
            val d = v.value
            if (!d.isFinite() || kotlin.math.abs(d) > Int.MAX_VALUE.toDouble()) null
            else kotlin.math.round(d).toInt()
        }
        is JsonValue.Str -> v.value.trim().toDoubleOrNull()?.takeIf { it.isFinite() && kotlin.math.abs(it) <= Int.MAX_VALUE.toDouble() }?.let { kotlin.math.round(it).toInt() }
        else -> null
    }

    private fun parseCompatBool(v: JsonValue): Boolean? = when (v) {
        is JsonValue.Bool -> v.value
        is JsonValue.Str -> when {
            v.value.equals("true", ignoreCase = true) -> true
            v.value.equals("false", ignoreCase = true) -> false
            else -> null
        }
        else -> null
    }

    private fun parseCompatPoint(v: JsonValue): ActionPoint? = when (v) {
        is JsonValue.Obj -> {
            if (v.fields.size != 2) null
            else {
                val x = parseCompatInt(v["x"] ?: return null) ?: return null
                val y = parseCompatInt(v["y"] ?: return null) ?: return null
                ActionPoint(x, y)
            }
        }
        is JsonValue.Arr -> when (v.items.size) {
            2 -> {
                val x = parseCompatInt(v.items[0]) ?: return null
                val y = parseCompatInt(v.items[1]) ?: return null
                ActionPoint(x, y)
            }
            4 -> {
                // Treat 4-element bbox [x1, y1, x2, y2] as its center point (Long arithmetic prevents Int overflow).
                val x1 = parseCompatInt(v.items[0]) ?: return null
                val y1 = parseCompatInt(v.items[1]) ?: return null
                val x2 = parseCompatInt(v.items[2]) ?: return null
                val y2 = parseCompatInt(v.items[3]) ?: return null
                if (x1 < 0 || y1 < 0 || x2 < x1 || y2 < y1 || x2 > 100_000 || y2 > 100_000) null
                else ActionPoint(((x1.toLong() + x2.toLong()) / 2L).toInt(), ((y1.toLong() + y2.toLong()) / 2L).toInt())
            }
            else -> null
        }
        else -> null
    }

    private fun firstPresentNonNull(obj: JsonValue.Obj, vararg keys: String): Pair<String, JsonValue>? {
        var found: Pair<String, JsonValue>? = null
        for (k in keys) {
            val v = obj[k] ?: continue
            if (v is JsonValue.Null) continue
            if (v is JsonValue.Str && v.value.isBlank()) continue
            if (found != null) return null // conflicting aliases!
            found = k to v
        }
        return found
    }

    private fun nonNull(v: JsonValue?): JsonValue? = if (v == null || v is JsonValue.Null) null else v

    private fun isEmptyDefault(v: JsonValue?): Boolean = when (v) {
        null, JsonValue.Null -> true
        is JsonValue.Str -> v.value.isBlank()
        is JsonValue.Arr -> v.items.isEmpty()
        is JsonValue.Obj -> v.fields.isEmpty()
        else -> false
    }

    private fun nonEmpty(v: JsonValue?): JsonValue? = if (isEmptyDefault(v)) null else v

    private fun parseCompatible(obj: JsonValue.Obj): Action? {
        // Strictly reject ANY unknown/untrusted field (e.g. confirmed, userConfirmed, risk, strict).
        if (!ALLOWED_COMPAT_KEYS.containsAll(obj.fields.keys)) return null

        // When `kind` is explicitly provided (e.g. strict-schema Responses models emitting all props),
        // `kind` is canonical and `action` is reserved for `global_action`'s enum payload rather than a conflicting alias.
        val explicitKind = nonEmpty(obj["kind"])
        val kindPair = if (explicitKind != null) {
            "kind" to explicitKind
        } else {
            firstPresentNonNull(obj, "action", "type") ?: return null
        }
        val kindKey = kindPair.first
        val rawKind = kindPair.second.asStringOrNull()?.trim()?.lowercase(Locale.ROOT) ?: return null

        val rawXField = nonNull(obj["x"])
        val rawYField = nonNull(obj["y"])
        val hasDirectXY = rawXField != null && rawYField != null
        val idVal = when {
            nonNull(obj["id"]) != null && nonNull(obj["element_id"]) != null -> return null
            else -> nonNull(obj["id"]) ?: nonNull(obj["element_id"])
        }
        val hasAnnotatePayload = listOf("x", "y", "w", "h", "shape", "label").any { nonNull(obj[it]) != null }

        val impliedButton: String?
        val impliedCount: Int?
        var kind: String
        when (rawKind) {
            "type_text", "input_text", "type" -> { kind = "text"; impliedButton = null; impliedCount = null }
            "press", "press_key", "hotkey" -> { kind = "key"; impliedButton = null; impliedCount = null }
            "activate_app", "open_app", "switch_app", "open" -> { kind = "activate"; impliedButton = null; impliedCount = null }
            "close_tab", "close_window", "close_app", "quit_app" -> { kind = "close"; impliedButton = null; impliedCount = null }
            "finish", "complete", "progress", "replan", "noop", "no_op", "ignore", "ambient_ignored" -> {
                kind = "done"; impliedButton = null; impliedCount = null
            }
            "draw", "highlight" -> {
                if (!hasAnnotatePayload) return null
                kind = "annotate"; impliedButton = null; impliedCount = null
            }
            "clear_annotations", "clear_annotate", "clear" -> {
                kind = "clear_annotations"; impliedButton = null; impliedCount = null
            }
            "click" -> {
                kind = if (idVal != null && !hasDirectXY) "click_element" else "click"
                impliedButton = null; impliedCount = null
            }
            "click_point", "tap", "left_click" -> { kind = "click"; impliedButton = null; impliedCount = null }
            "double_click" -> { kind = "click"; impliedButton = null; impliedCount = 2 }
            "triple_click" -> { kind = "click"; impliedButton = null; impliedCount = 3 }
            "right_click" -> { kind = "click"; impliedButton = "right"; impliedCount = null }
            "middle_click" -> { kind = "click"; impliedButton = "middle"; impliedCount = null }
            "longpress" -> { kind = "long_press"; impliedButton = null; impliedCount = null }
            "mouse_move", "move_mouse" -> { kind = "move"; impliedButton = null; impliedCount = null }
            "mousedown" -> { kind = "mouse_down"; impliedButton = null; impliedCount = null }
            "mouseup" -> { kind = "mouse_up"; impliedButton = null; impliedCount = null }
            "sleep" -> { kind = "wait"; impliedButton = null; impliedCount = null }
            "run_bash", "bash" -> { kind = "shell"; impliedButton = null; impliedCount = null }
            "polyline", "path", "drag_path" -> { kind = "stroke"; impliedButton = null; impliedCount = null }
            else -> { kind = rawKind; impliedButton = null; impliedCount = null }
        }

        // Strict-schema Responses models (e.g. gpt-6.1-terra via SIWC namespace tools) fill every property
        // in the flat operate schema with dummy values matching enum/minimum/minItems constraints.
        // Mirror macOS `Connection.swift` by projecting only fields belonging to `kind` (while keeping
        // `ALLOWED_COMPAT_KEYS` + shell isolation strictly enforced above).
        val isClickKind = kind == "click" || kind == "click_element"
        val isStrokeKind = kind == "stroke"
        val isScrollKind = kind == "scroll"
        val isMoveKind = kind == "move"
        val isDragKind = kind == "drag"
        val isAnnotateKind = kind == "annotate"
        val isLongPressKind = kind == "long_press"
        val isKeyKind = kind == "key"
        val isShellKind = kind == "shell"
        val isDoneKind = kind == "done"
        val isAskKind = kind == "ask"
        val isSearchKind = kind == "search"
        val isCloseKind = kind == "close"
        val isActivateKind = kind == "activate"
        val isGlobalActionKind = kind == "global_action"
        val isMouseBtnKind = kind in setOf("click", "mouse_down", "mouse_up", "confirm", "stroke")
        val coordTakesXY = kind in setOf(
            "click", "long_press", "move", "mouse_down", "mouse_up", "confirm", "inspect", "scroll", "annotate",
        )

        val out = LinkedHashMap<String, JsonValue>()
        out["kind"] = JsonValue.Str(kind)

        if (isDoneKind) {
            var completion = nonNull(obj["completion"])?.let { it.asStringOrNull() ?: return null }
            if (rawKind == "progress" || rawKind == "replan") {
                if (completion != null && completion != rawKind) return null
                completion = rawKind
            } else if (rawKind in setOf("noop", "no_op", "ignore", "ambient_ignored")) {
                if (completion != null && completion != "ambient_ignored") return null
                completion = "ambient_ignored"
            }
            val evidence = nonNull(obj["evidence"])?.let { it.asStringOrNull() ?: return null }
            val remaining = nonNull(obj["remaining"])?.let { it.asStringOrNull() ?: return null }
            if (!completion.isNullOrBlank()) out["completion"] = JsonValue.Str(completion)
            if (!evidence.isNullOrBlank()) out["evidence"] = JsonValue.Str(evidence)
            if (!remaining.isNullOrBlank()) out["remaining"] = JsonValue.Str(remaining)
        }

        if (isAskKind) {
            nonNull(obj["decision_required"])?.let { v ->
                out["decision_required"] = JsonValue.Bool(v.asBoolOrNull() ?: return null)
            }
        }

        if (impliedButton != null) out["button"] = JsonValue.Str(impliedButton)
        if (impliedCount != null) out["count"] = JsonValue.NumInt(impliedCount.toLong())

        var packedXVal: JsonValue? = null
        var packedYVal: JsonValue? = null
        val isPointKind = kind in setOf("click", "long_press", "move", "mouse_down", "mouse_up", "confirm", "inspect", "scroll")
        if (isPointKind && rawYField == null) {
            when (rawXField) {
                is JsonValue.Str -> if (rawXField.value.length <= 64) {
                    val m = PACKED_XY_PATTERN.matchEntire(rawXField.value)
                    if (m != null) {
                        val px = m.groupValues[1].toDoubleOrNull()
                        val py = m.groupValues[2].toDoubleOrNull()
                        if (px != null && py != null && px.isFinite() && py.isFinite() &&
                            px <= Int.MAX_VALUE.toDouble() && py <= Int.MAX_VALUE.toDouble()
                        ) {
                            packedXVal = JsonValue.NumInt(kotlin.math.round(px).toLong())
                            packedYVal = JsonValue.NumInt(kotlin.math.round(py).toLong())
                        }
                    }
                }
                is JsonValue.Arr -> {
                    val pt = parseCompatPoint(rawXField) ?: return null
                    packedXVal = JsonValue.NumInt(pt.x.toLong())
                    packedYVal = JsonValue.NumInt(pt.y.toLong())
                }
                else -> Unit
            }
        }

        if (coordTakesXY) {
            (packedXVal ?: rawXField)?.takeIf { !isEmptyDefault(it) }?.let {
                out["x"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong())
            }
            (packedYVal ?: rawYField)?.takeIf { !isEmptyDefault(it) }?.let {
                out["y"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong())
            }
        }
        if (isAnnotateKind) {
            nonEmpty(obj["w"])?.let { out["w"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
            nonEmpty(obj["h"])?.let { out["h"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
        }
        if (kind == "click_element") {
            idVal?.takeIf { !isEmptyDefault(it) }?.let {
                out["id"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong())
            }
        }
        if (kind == "click" && impliedCount == null) {
            nonEmpty(obj["count"])?.let {
                val n = parseCompatInt(it) ?: return null
                if (n != 1) out["count"] = JsonValue.NumInt(n.toLong())
            }
        }
        if (kind == "wait" || kind == "confirm") {
            nonEmpty(obj["ms"])?.let { out["ms"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
        }
        if (isDragKind || isStrokeKind || isLongPressKind) {
            nonEmpty(obj["duration_ms"])?.let { out["duration_ms"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
        }
        if (isScrollKind || isMoveKind) {
            nonEmpty(obj["dx"])?.let { out["dx"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
            nonEmpty(obj["dy"])?.let { out["dy"] = JsonValue.NumInt((parseCompatInt(it) ?: return null).toLong()) }
        }

        if (isMoveKind) {
            nonNull(obj["relative"])?.let { relV ->
                val b = parseCompatBool(relV) ?: return null
                out["relative"] = JsonValue.Bool(b)
                if (b) {
                    out.putIfAbsent("x", JsonValue.NumInt(0))
                    out.putIfAbsent("y", JsonValue.NumInt(0))
                }
            }
            nonNull(obj["speed"])?.let { spdV ->
                val d = when (spdV) {
                    is JsonValue.NumInt -> spdV.value.toDouble()
                    is JsonValue.NumDouble -> spdV.value
                    is JsonValue.Str -> spdV.value.trim().toDoubleOrNull() ?: return null
                    else -> return null
                }
                if (!d.isFinite()) return null
                out["speed"] = JsonValue.NumDouble(d)
            }
        }

        if (isKeyKind) {
            val keysVal = when {
                nonEmpty(obj["keys"]) != null && nonEmpty(obj["key"]) != null -> return null
                else -> nonEmpty(obj["keys"]) ?: nonEmpty(obj["key"])
            }
            if (keysVal != null) {
                val arr = when (keysVal) {
                    is JsonValue.Str -> JsonValue.Arr(keysVal.value.split('+').map { JsonValue.Str(it) })
                    is JsonValue.Arr -> keysVal
                    else -> return null
                }
                out["keys"] = arr
            }
        }

        // Handle point aliases (`from`, `to`, `point`, `coordinate`, `coordinates`, `position`, `location`, `bbox`).
        val pointAlias = listOfNotNull(
            nonEmpty(obj["point"]),
            nonEmpty(obj["coordinate"]),
            nonEmpty(obj["coordinates"]),
            nonEmpty(obj["position"]),
            nonEmpty(obj["location"]),
            nonEmpty(obj["bbox"]),
        )
        val singlePoint = if (pointAlias.size == 1) pointAlias.first() else if (pointAlias.size > 1 && coordTakesXY) return null else null
        val fromVal = nonEmpty(obj["from"])
        val toVal = nonEmpty(obj["to"])
        val hasNonZeroDelta = (out["dx"]?.asExactIntOrNull() ?: 0) != 0 || (out["dy"]?.asExactIntOrNull() ?: 0) != 0

        if (isScrollKind && !hasNonZeroDelta && fromVal != null && toVal != null && singlePoint == null) {
            val pf = parseCompatPoint(fromVal)
            val pt = parseCompatPoint(toVal)
            if (pf != null && pt != null && (pf.x != pt.x || pf.y != pt.y)) {
                // Vision models occasionally emit `scroll` with `from`+`to` swipe endpoints instead of dx/dy.
                kind = "drag"
                out["kind"] = JsonValue.Str("drag")
                out.remove("x"); out.remove("y"); out.remove("dx"); out.remove("dy")
                out["from"] = StrictJson.objOf("x" to JsonValue.NumInt(pf.x.toLong()), "y" to JsonValue.NumInt(pf.y.toLong()))
                out["to"] = StrictJson.objOf("x" to JsonValue.NumInt(pt.x.toLong()), "y" to JsonValue.NumInt(pt.y.toLong()))
                out.putIfAbsent("duration_ms", JsonValue.NumInt(300L))
            }
        } else if (isDragKind) {
            if (fromVal != null) {
                val p = parseCompatPoint(fromVal) ?: return null
                out["from"] = StrictJson.objOf("x" to JsonValue.NumInt(p.x.toLong()), "y" to JsonValue.NumInt(p.y.toLong()))
            }
            if (toVal != null) {
                val p = parseCompatPoint(toVal) ?: return null
                out["to"] = StrictJson.objOf("x" to JsonValue.NumInt(p.x.toLong()), "y" to JsonValue.NumInt(p.y.toLong()))
            }
        } else if (isPointKind && (!out.containsKey("x") || !out.containsKey("y"))) {
            val provided = listOfNotNull(fromVal, toVal, singlePoint)
            if (provided.size == 1) {
                val p = parseCompatPoint(provided[0]) ?: return null
                out["x"] = JsonValue.NumInt(p.x.toLong())
                out["y"] = JsonValue.NumInt(p.y.toLong())
            } else if (provided.size > 1) {
                return null
            }
        }

        if (isStrokeKind) {
            nonEmpty(obj["points"])?.let { ptsVal ->
                val arr = ptsVal.asArrOrNull() ?: return null
                val pts = arr.items.map { item ->
                    val p = parseCompatPoint(item) ?: return null
                    StrictJson.objOf("x" to JsonValue.NumInt(p.x.toLong()), "y" to JsonValue.NumInt(p.y.toLong()))
                }
                out["points"] = JsonValue.Arr(pts)
            }
            nonNull(obj["smooth"])?.let { sm ->
                out["smooth"] = JsonValue.Bool(parseCompatBool(sm) ?: return null)
            }
            nonEmpty(obj["hold_end_ms"])?.let { hold ->
                val n = parseCompatInt(hold) ?: return null
                if (n < 0 || n > 65535) return null
                out["hold_end_ms"] = JsonValue.NumInt(n.toLong())
            }
        }

        // Shell aliases (still parsed strictly so DestructiveGuard HARD_BLOCKs them cleanly).
        val cmdVal = when {
            nonNull(obj["command"]) != null && nonNull(obj["cmd"]) != null -> return null
            else -> nonNull(obj["command"]) ?: nonNull(obj["cmd"])
        }
        if (cmdVal != null) {
            if (!isShellKind) return null
            out["command"] = JsonValue.Str(cmdVal.asStringOrNull() ?: return null)
        }
        val tsVal = listOfNotNull(nonNull(obj["timeout_s"]), nonNull(obj["timeout_sec"]), nonNull(obj["timeout"]))
        val tmVal = nonNull(obj["timeout_ms"])
        if (tsVal.size > 1 || (tsVal.isNotEmpty() && tmVal != null)) return null
        if (tsVal.isNotEmpty()) {
            if (!isShellKind) return null
            val n = parseCompatInt(tsVal[0]) ?: return null
            if (n < 0 || n > 65535) return null
            out["timeout_s"] = JsonValue.NumInt(n.toLong())
        }
        if (tmVal != null) {
            if (!isShellKind) return null
            val n = parseCompatInt(tmVal) ?: return null
            if (n <= 0) return null
            val secs = (n.toLong() + 999L) / 1000L
            if (secs > 65535L) return null
            out["timeout_s"] = JsonValue.NumInt(secs)
        }
        nonNull(obj["cwd"])?.let { dir ->
            if (!isShellKind) return null
            out["cwd"] = JsonValue.Str(dir.asStringOrNull() ?: return null)
        }

        if (isMouseBtnKind) {
            nonNull(obj["button"])?.let { btnV ->
                val b = (btnV.asStringOrNull() ?: return null).trim().lowercase(Locale.ROOT)
                if (b.isNotEmpty()) out["button"] = JsonValue.Str(b)
            }
        }

        if (isGlobalActionKind) {
            val gAct = nonEmpty(obj["global_action"])?.asStringOrNull()
                ?: if (kindKey != "action") nonEmpty(obj["action"])?.asStringOrNull() else null
            if (gAct != null) out["action"] = JsonValue.Str(gAct)
        }

        if (isCloseKind) {
            val inferred = when (rawKind) {
                "close_tab" -> "tab"
                "close_window" -> "window"
                "close_app", "quit_app" -> "app"
                else -> null
            }
            val explicit = (nonEmpty(obj["close_target"]) ?: nonEmpty(obj["target"]))
                ?.let { it.asStringOrNull() ?: return null }
                ?.trim()?.lowercase(Locale.ROOT)?.takeIf { it.isNotEmpty() }
            val resolved = explicit ?: inferred
            if (resolved != null) out["close_target"] = JsonValue.Str(resolved)
        }

        if (isAnnotateKind) {
            nonNull(obj["shape"])?.let { sv ->
                val s = (sv.asStringOrNull() ?: return null).trim().lowercase(Locale.ROOT)
                if (s.isNotEmpty()) out["shape"] = JsonValue.Str(if (s == "rect") "rectangle" else s)
            }
            nonNull(obj["label"])?.let { lv ->
                val l = (lv.asStringOrNull() ?: return null).trim()
                if (l.isNotEmpty()) out["label"] = JsonValue.Str(l)
            }
            nonNull(obj["color"])?.let { cv ->
                val s = cv.asStringOrNull() ?: return null
                val norm = CoordinateMapper.parseColor(s) ?: return null
                out["color"] = JsonValue.Str(norm)
            }
        }

        if (isSearchKind) {
            nonEmpty(obj["scope"])?.let { sv ->
                val s = (sv.asStringOrNull() ?: return null).trim().lowercase(Locale.ROOT)
                if (s.isNotEmpty()) out["scope"] = JsonValue.Str(s)
            }
            nonEmpty(obj["site"])?.let { sv ->
                val s = (sv.asStringOrNull() ?: return null).trim()
                if (s.isNotEmpty()) out["site"] = JsonValue.Str(s)
            }
        }

        if (isActivateKind || isCloseKind) {
            nonEmpty(obj["app"])?.let { out["app"] = JsonValue.Str(it.asStringOrNull() ?: return null) }
        }
        if (kind == "text" || isSearchKind) {
            nonEmpty(obj["text"])?.let { out["text"] = JsonValue.Str(it.asStringOrNull() ?: return null) }
        } else if (isDoneKind) {
            val s = nonEmpty(obj["summary"])?.asStringOrNull() ?: nonEmpty(obj["text"])?.asStringOrNull()
            if (s != null) out["summary"] = JsonValue.Str(s)
        } else if (isAskKind) {
            val q = nonEmpty(obj["question"])?.asStringOrNull() ?: nonEmpty(obj["text"])?.asStringOrNull()
            if (q != null) out["question"] = JsonValue.Str(q)
        }

        if (isClickKind && kind == "click" && out.containsKey("x") && out.containsKey("y")) {
            out.remove("id")
        }
        return parseStrict(JsonValue.Obj(out))
    }
}
