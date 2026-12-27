package com.aircue.android.safety

import java.util.Locale

sealed interface DrawingPrimitive {
    data class Line(
        val from: ActionPoint,
        val to: ActionPoint,
        val color: String,
        val size: Double,
        val speed: Double? = null,
    ) : DrawingPrimitive

    data class Arrow(
        val from: ActionPoint,
        val to: ActionPoint,
        val color: String,
        val size: Double,
        val speed: Double? = null,
        val label: String? = null,
    ) : DrawingPrimitive

    data class Polyline(
        val points: List<ActionPoint>,
        val color: String,
        val size: Double,
        val speed: Double? = null,
    ) : DrawingPrimitive

    data class Rectangle(
        val x: Int,
        val y: Int,
        val w: Int,
        val h: Int,
        val color: String,
        val size: Double,
        val speed: Double? = null,
        val label: String? = null,
    ) : DrawingPrimitive

    data class Circle(
        val center: ActionPoint,
        val radius: Double,
        val color: String,
        val size: Double,
        val speed: Double? = null,
        val label: String? = null,
    ) : DrawingPrimitive

    data class Arc(
        val center: ActionPoint,
        val radius: Double,
        val startAngle: Double,
        val endAngle: Double,
        val color: String,
        val size: Double,
        val speed: Double? = null,
    ) : DrawingPrimitive

    data class Text1(
        val point: ActionPoint,
        val text: String,
        val color: String,
        val size: Double,
    ) : DrawingPrimitive

    data class Background(
        val mode: String,
        val color: String? = null,
        val point: ActionPoint? = null,
    ) : DrawingPrimitive

    data class Erase(val point: ActionPoint) : DrawingPrimitive

    data class Selection(
        val op: String,
        val point: ActionPoint? = null,
    ) : DrawingPrimitive

    data object Clear : DrawingPrimitive
}

sealed interface DslCommand {
    data class ActionCmd(val action: Action) : DslCommand
    data class SpeechCmd(val text: String) : DslCommand
    data class DrawingCmd(val primitive: DrawingPrimitive) : DslCommand
}

sealed interface DslParseResult {
    data class Success(val commands: List<DslCommand>, val repaired: Boolean) : DslParseResult
    data class Failure(val error: String) : DslParseResult
}

/**
 * Pure Kotlin port of `Core/src/tokenizer.rs`.
 * Supports strict JSON objects (including duplicate-key rejection), JSON arrays,
 * fenced code blocks, prose+JSON extraction, command DSL, and drawing DSL.
 */
object DrawingDslParser {

    private const val DEFAULT_COLOR = "red"
    private const val DEFAULT_SIZE = 3.0
    private const val DEFAULT_BG_COLOR = "black"

    private val DRAWING_VERBS = setOf(
        "line", "polyline", "rectangle", "rect", "box", "circle", "arc", "arrow",
        "text1", "label", "bg", "background", "erase", "clear", "clearannotations",
        "clear_annotations", "selection",
    )

    fun parse(raw: String): DslParseResult {
        val trimmed = stripMarkdownFence(raw.trim())
        if (trimmed.isEmpty()) return DslParseResult.Failure("指令内容为空。")

        if (trimmed.startsWith('{')) {
            return parseJsonObject(trimmed)
        }
        if (trimmed.startsWith('[')) {
            return parseJsonArray(trimmed)
        }

        val lineRes = parseLineDsl(trimmed)
        if (lineRes is DslParseResult.Failure) {
            extractProsePlusJson(trimmed)?.let { return it }
        }
        return lineRes
    }

    private fun stripMarkdownFence(s: String): String {
        val cur = s.trim()
        if (!cur.startsWith("```")) return cur
        val nl = cur.indexOf('\n')
        if (nl < 0) return ""
        val body = cur.substring(nl + 1).trim()
        return if (body.endsWith("```")) body.removeSuffix("```").trim() else body
    }

    private fun parseJsonObject(raw: String): DslParseResult {
        val parsed = when (val res = StrictJson.parse(raw, repairCommas = true)) {
            is StrictJsonResult.Success -> res
            is StrictJsonResult.Failure -> return DslParseResult.Failure("JSON 存在重复键或格式无效。")
        }
        val obj = parsed.value.asObjOrNull() ?: return DslParseResult.Failure("JSON 顶层必须是对象。")

        tryParseDrawingJson(obj)?.let { res ->
            return res.fold(
                onSuccess = { DslParseResult.Success(listOf(DslCommand.DrawingCmd(it)), parsed.repaired) },
                onFailure = { DslParseResult.Failure(it.message ?: "绘图 JSON 无效。") },
            )
        }

        return when (val v = ActionValidator.validateObject(obj, alreadyRepaired = parsed.repaired)) {
            is ValidationResult.Valid -> DslParseResult.Success(listOf(DslCommand.ActionCmd(v.action)), v.repaired)
            is ValidationResult.Invalid -> DslParseResult.Failure(v.error)
        }
    }

    private fun parseJsonArray(raw: String): DslParseResult {
        val parsed = when (val res = StrictJson.parse(raw, repairCommas = true)) {
            is StrictJsonResult.Success -> res
            is StrictJsonResult.Failure -> return DslParseResult.Failure("JSON 数组格式无效。")
        }
        val arr = parsed.value.asArrOrNull() ?: return DslParseResult.Failure("JSON 数组格式无效。")
        if (arr.items.isEmpty()) return DslParseResult.Failure("JSON 动作数组不能为空。")
        val commands = ArrayList<DslCommand>(arr.items.size)
        var anyRepaired = parsed.repaired
        for (item in arr.items) {
            val obj = item.asObjOrNull() ?: return DslParseResult.Failure("JSON 数组元素必须是对象。")
            val one = tryParseDrawingJson(obj)?.let { res ->
                res.fold(
                    onSuccess = { DslParseResult.Success(listOf(DslCommand.DrawingCmd(it)), parsed.repaired) },
                    onFailure = { DslParseResult.Failure(it.message ?: "绘图 JSON 无效。") },
                )
            } ?: when (val v = ActionValidator.validateObject(obj, alreadyRepaired = parsed.repaired)) {
                is ValidationResult.Valid -> DslParseResult.Success(listOf(DslCommand.ActionCmd(v.action)), v.repaired)
                is ValidationResult.Invalid -> DslParseResult.Failure(v.error)
            }
            when (one) {
                is DslParseResult.Failure -> return one
                is DslParseResult.Success -> {
                    if (one.repaired) anyRepaired = true
                    commands.addAll(one.commands)
                }
            }
        }
        return DslParseResult.Success(commands, anyRepaired)
    }

    private fun extractProsePlusJson(s: String): DslParseResult? {
        val fenceIdx = s.indexOf("```")
        val (narration, candidate) = if (fenceIdx >= 0) {
            s.substring(0, fenceIdx).trim() to stripMarkdownFence(s.substring(fenceIdx).trim())
        } else {
            val braceIdx = s.indexOf('{')
            if (braceIdx < 0) return null
            s.substring(0, braceIdx).trim() to s.substring(braceIdx).trim()
        }
        if (!candidate.startsWith('{') || !candidate.endsWith('}')) return null
        if (narration.any { it == '{' || it == '}' || it == '[' || it == ']' }) return null
        val parsed = parseJsonObject(candidate) as? DslParseResult.Success ?: return null
        val combined = ArrayList<DslCommand>(parsed.commands.size + 1)
        if (narration.isNotEmpty()) {
            val collapsed = narration.split(Regex("\\s+")).filter { it.isNotEmpty() }.joinToString(" ")
            if (!validText(collapsed, 240)) return null
            combined.add(DslCommand.SpeechCmd(collapsed))
        }
        combined.addAll(parsed.commands)
        return DslParseResult.Success(combined, repaired = true)
    }

    private fun tryParseDrawingJson(obj: JsonValue.Obj): Result<DrawingPrimitive>? {
        if (obj["type"]?.asStringOrNull() == "drawing" || obj.containsKey("primitive")) {
            val prim = obj["primitive"]?.asStringOrNull()?.trim()?.lowercase(Locale.ROOT)
                ?: return Result.failure(IllegalArgumentException("绘图 JSON 缺少有效的 primitive 字段。"))
            return validateDrawingJsonObj(prim, obj)
        }
        val kind = (obj["kind"] ?: obj["action"])?.asStringOrNull()?.trim()?.lowercase(Locale.ROOT)
            ?: return null

        if (kind == "annotate") {
            val shapeVal = obj["shape"]
            if (shapeVal != null && shapeVal !is JsonValue.Null && shapeVal !is JsonValue.Str) {
                return Result.failure(IllegalArgumentException("annotate 的 shape 必须是字符串。"))
            }
            val shape = shapeVal?.asStringOrNull()?.trim()?.lowercase(Locale.ROOT) ?: "box"
            val extended = listOf(
                "points", "radius", "r", "startAngle", "start_angle", "endAngle", "end_angle",
                "color", "size", "strokeWidth", "stroke_width", "speed", "from", "to",
            ).any { obj.containsKey(it) } ||
                shape in setOf("line", "polyline", "arc", "rectangle", "rect", "text1", "label")
            if (extended) return validateDrawingJsonObj(shape, obj)
        }

        if (kind in setOf("rectangle", "rect", "box", "circle", "arc", "line", "arrow", "text1", "label", "background", "bg", "erase", "selection", "clear")) {
            return validateDrawingJsonObj(kind, obj)
        }
        if (kind == "polyline") {
            val hasDraw = listOf("color", "size", "strokeWidth", "stroke_width", "speed", "label").any { obj.containsKey(it) }
            val hasStroke = listOf("smooth", "duration_ms", "hold_end_ms", "button").any { obj.containsKey(it) }
            if (hasDraw || !hasStroke) return validateDrawingJsonObj("polyline", obj)
        }
        return null
    }

    private fun validateDrawingJsonObj(prim: String, obj: JsonValue.Obj): Result<DrawingPrimitive> = runCatching {
        val labelOpt = when (val lv = obj["label"]) {
            null, JsonValue.Null -> null
            is JsonValue.Str -> {
                val t = lv.value.trim()
                if (t.isEmpty()) null
                else {
                    require(validText(t, 2000)) { "label 包含非法字符、凭据或长度超限。" }
                    t
                }
            }
            else -> throw IllegalArgumentException("label 必须是字符串。")
        }

        val color = when (val cv = obj["color"]) {
            null, JsonValue.Null -> DEFAULT_COLOR
            is JsonValue.Str -> CoordinateMapper.parseColor(cv.value)
                ?: throw IllegalArgumentException("无效颜色格式: ${cv.value}")
            else -> throw IllegalArgumentException("color 必须是字符串。")
        }

        val sizeVal = obj["size"] ?: obj["strokeWidth"] ?: obj["stroke_width"]
        val size = when (sizeVal) {
            null, JsonValue.Null -> DEFAULT_SIZE
            else -> sizeVal.asDoubleOrNull()?.takeIf { it.isFinite() && it in 1.0..32.0 }
                ?: throw IllegalArgumentException("size/strokeWidth 必须是 1..32 的数值。")
        }

        val speed = when (val sv = obj["speed"]) {
            null, JsonValue.Null -> null
            else -> sv.asDoubleOrNull()?.takeIf { it.isFinite() && it in 1.0..10_000.0 }
                ?: throw IllegalArgumentException("speed 必须是 1..10000 的数值。")
        }

        when (prim) {
            "line" -> {
                val (from, to) = if (obj.containsKey("from") && obj.containsKey("to")) {
                    parseJsonPoint(obj["from"]!!) to parseJsonPoint(obj["to"]!!)
                } else {
                    val x = parseCoordJson(obj["x"]) ?: error("line 缺少有效的 x 或 from。")
                    val y = parseCoordJson(obj["y"]) ?: error("line 缺少有效的 y 或 from。")
                    val w = parseCoordJson(obj["w"]) ?: error("line 缺少有效的 w 或 to。")
                    val h = parseCoordJson(obj["h"]) ?: error("line 缺少有效的 h 或 to。")
                    require(!(w == 0 && h == 0) && x + w <= 1000 && y + h <= 1000) { "line 坐标越界或长度无效。" }
                    ActionPoint(x, y) to ActionPoint(x + w, y + h)
                }
                DrawingPrimitive.Line(from, to, color, size, speed)
            }
            "arrow" -> {
                val (from, to) = if (obj.containsKey("from") && obj.containsKey("to")) {
                    parseJsonPoint(obj["from"]!!) to parseJsonPoint(obj["to"]!!)
                } else {
                    val x = parseCoordJson(obj["x"]) ?: error("arrow 缺少有效的 x 坐标。")
                    val y = parseCoordJson(obj["y"]) ?: error("arrow 缺少有效的 y 坐标。")
                    val w = obj["w"]?.takeIf { it !is JsonValue.Null }?.let { parseCoordJson(it) ?: error("arrow.w 无效。") } ?: 0
                    val h = obj["h"]?.takeIf { it !is JsonValue.Null }?.let { parseCoordJson(it) ?: error("arrow.h 无效。") } ?: 0
                    if (w > 0 || h > 0) {
                        require(x + w <= 1000 && y + h <= 1000) { "arrow 坐标越界。" }
                        ActionPoint(x, y) to ActionPoint(x + w, y + h)
                    } else {
                        val fx = if (x < 44) (x + 32).coerceAtMost(1000) else x - 32
                        val fy = if (y < 44) (y + 32).coerceAtMost(1000) else y - 32
                        ActionPoint(fx, fy) to ActionPoint(x, y)
                    }
                }
                DrawingPrimitive.Arrow(from, to, color, size, speed, labelOpt)
            }
            "polyline" -> {
                val arr = obj["points"]?.asArrOrNull() ?: error("polyline 缺少 points 数组。")
                require(arr.items.size in 2..64) { "polyline 需要 2 到 64 个坐标点。" }
                DrawingPrimitive.Polyline(arr.items.map { parseJsonPoint(it) }, color, size, speed)
            }
            "rectangle", "rect", "box" -> {
                val (x, y, w, h) = if (obj.containsKey("from") && obj.containsKey("to")) {
                    val f = parseJsonPoint(obj["from"]!!)
                    val t = parseJsonPoint(obj["to"]!!)
                    listOf(minOf(f.x, t.x), minOf(f.y, t.y), kotlin.math.abs(f.x - t.x), kotlin.math.abs(f.y - t.y))
                } else {
                    val cx = parseCoordJson(obj["x"]) ?: error("rectangle 缺少有效的 x 坐标。")
                    val cy = parseCoordJson(obj["y"]) ?: error("rectangle 缺少有效的 y 坐标。")
                    val wOpt = (obj["w"] ?: obj["width"])?.takeIf { it !is JsonValue.Null }
                        ?.let { parseCoordJson(it) ?: error("rectangle.w 坐标无效。") }
                    val hOpt = (obj["h"] ?: obj["height"])?.takeIf { it !is JsonValue.Null }
                        ?.let { parseCoordJson(it) ?: error("rectangle.h 坐标无效。") }
                    if (wOpt == null && hOpt == null || (wOpt ?: 0) == 0 && (hOpt ?: 0) == 0) {
                        val x0 = (cx - 36).coerceAtLeast(0)
                        val y0 = (cy - 36).coerceAtLeast(0)
                        val x1 = (cx + 36).coerceAtMost(1000)
                        val y1 = (cy + 36).coerceAtMost(1000)
                        listOf(x0, y0, x1 - x0, y1 - y0)
                    } else {
                        val rw = wOpt ?: 72
                        val rh = hOpt ?: 72
                        require(cx + rw <= 1000 && cy + rh <= 1000) { "rectangle 坐标超出 0..1000 范围。" }
                        listOf(cx, cy, rw, rh)
                    }
                }
                DrawingPrimitive.Rectangle(x, y, w, h, color, size, speed, labelOpt)
            }
            "circle" -> {
                val center = obj["center"]?.let { parseJsonPoint(it) }
                    ?: run {
                        val cx = parseCoordJson(obj["x"]) ?: error("circle 缺少有效圆心 x。")
                        val cy = parseCoordJson(obj["y"]) ?: error("circle 缺少有效圆心 y。")
                        ActionPoint(cx, cy)
                    }
                val rVal = obj["radius"] ?: obj["r"]
                val radius = if (rVal != null && rVal !is JsonValue.Null) {
                    rVal.asDoubleOrNull()?.takeIf { it.isFinite() && it in 1.0..1000.0 }
                        ?: error("circle.radius 必须在 1..1000 之间。")
                } else {
                    val wOpt = obj["w"]?.takeIf { it !is JsonValue.Null }?.let { parseCoordJson(it) ?: error("circle.w 无效。") } ?: 0
                    val hOpt = obj["h"]?.takeIf { it !is JsonValue.Null }?.let { parseCoordJson(it) ?: error("circle.h 无效。") } ?: 0
                    val span = maxOf(wOpt, hOpt)
                    if (span > 0) (span.toDouble() / 2.0).coerceIn(1.0, 1000.0) else 36.0
                }
                DrawingPrimitive.Circle(center, radius, color, size, speed, labelOpt)
            }
            "arc" -> {
                val center = obj["center"]?.let { parseJsonPoint(it) }
                    ?: run {
                        val cx = parseCoordJson(obj["x"]) ?: error("arc 缺少有效圆心 x。")
                        val cy = parseCoordJson(obj["y"]) ?: error("arc 缺少有效圆心 y。")
                        ActionPoint(cx, cy)
                    }
                val radius = (obj["radius"] ?: obj["r"])?.asDoubleOrNull()
                    ?.takeIf { it.isFinite() && it in 1.0..1000.0 }
                    ?: error("arc 缺少有效 radius (1..1000)。")
                val startAngle = (obj["startAngle"] ?: obj["start_angle"])?.asDoubleOrNull()
                    ?.takeIf { it.isFinite() && it in -360.0..360.0 }
                    ?: error("arc 缺少有效 startAngle (-360..360)。")
                val endAngle = (obj["endAngle"] ?: obj["end_angle"])?.asDoubleOrNull()
                    ?.takeIf { it.isFinite() && it in -360.0..360.0 }
                    ?: error("arc 缺少有效 endAngle (-360..360)。")
                DrawingPrimitive.Arc(center, radius, startAngle, endAngle, color, size, speed)
            }
            "text1", "label" -> {
                val pt = obj["point"]?.let { parseJsonPoint(it) }
                    ?: run {
                        val px = parseCoordJson(obj["x"]) ?: error("text1 缺少有效 x。")
                        val py = parseCoordJson(obj["y"]) ?: error("text1 缺少有效 y。")
                        ActionPoint(px, py)
                    }
                val text = (obj["text"] ?: obj["label"])?.asStringOrNull()?.trim()
                    ?: error("text1 缺少字符串 text/label。")
                require(validText(text, 2000)) { "text1 文本包含非法字符、凭据或长度超限。" }
                DrawingPrimitive.Text1(pt, text, color, size)
            }
            "background", "bg" -> {
                val mode = obj["mode"]?.asStringOrNull()?.lowercase(Locale.ROOT)
                    ?: error("background 缺少 mode 字段。")
                when (mode) {
                    "on" -> DrawingPrimitive.Background("on", color = if (obj.containsKey("color")) color else DEFAULT_BG_COLOR)
                    "off", "down", "up" -> DrawingPrimitive.Background(mode)
                    "move" -> {
                        val pt = obj["point"]?.let { parseJsonPoint(it) }
                            ?: ActionPoint(
                                parseCoordJson(obj["x"]) ?: error("bg move 缺少 x"),
                                parseCoordJson(obj["y"]) ?: error("bg move 缺少 y"),
                            )
                        DrawingPrimitive.Background("move", point = pt)
                    }
                    else -> error("无效 background mode: $mode")
                }
            }
            "erase" -> {
                val pt = obj["point"]?.let { parseJsonPoint(it) }
                    ?: ActionPoint(
                        parseCoordJson(obj["x"]) ?: error("erase 缺少 x"),
                        parseCoordJson(obj["y"]) ?: error("erase 缺少 y"),
                    )
                DrawingPrimitive.Erase(pt)
            }
            "selection" -> {
                val op = obj["op"]?.asStringOrNull()?.lowercase(Locale.ROOT)
                    ?: error("selection 缺少 op 字段。")
                when (op) {
                    "copy", "cut" -> DrawingPrimitive.Selection(op)
                    "paste" -> {
                        val pt = obj["point"]?.takeIf { it !is JsonValue.Null }?.let { parseJsonPoint(it) }
                        DrawingPrimitive.Selection("paste", pt)
                    }
                    else -> error("无效 selection op: $op")
                }
            }
            "clear" -> DrawingPrimitive.Clear
            else -> error("不支持的绘图原语: $prim")
        }
    }

    private fun parseJsonPoint(v: JsonValue): ActionPoint = when (v) {
        is JsonValue.Obj -> {
            val x = parseCoordJson(v["x"]) ?: error("点 x 坐标无效。")
            val y = parseCoordJson(v["y"]) ?: error("点 y 坐标无效。")
            ActionPoint(x, y)
        }
        is JsonValue.Arr -> {
            require(v.items.size == 2) { "点数组长度必须为 2。" }
            val x = parseCoordJson(v.items[0]) ?: error("点 x 坐标无效。")
            val y = parseCoordJson(v.items[1]) ?: error("点 y 坐标无效。")
            ActionPoint(x, y)
        }
        else -> error("点坐标必须是对象或二元数组。")
    }

    private fun parseCoordJson(v: JsonValue?): Int? {
        if (v == null) return null
        val d = when (v) {
            is JsonValue.NumInt -> v.value.toDouble()
            is JsonValue.NumDouble -> v.value
            is JsonValue.Str -> v.value.trim().toDoubleOrNull() ?: return null
            else -> return null
        }
        if (!d.isFinite() || d < 0.0 || d > 1000.0 || d % 1.0 != 0.0) return null
        return d.toInt()
    }

    private fun parseLineDsl(s: String): DslParseResult {
        val commands = ArrayList<DslCommand>()
        var repaired = false
        var sawExecutable = false
        val lines = s.lines()
        var idx = 0
        while (idx < lines.size) {
            val line = lines[idx].trim()
            idx++
            if (line.isEmpty() || line.startsWith("```")) continue
            if (line.startsWith('{')) {
                val buf = StringBuilder(line)
                while (!jsonBracesBalanced(buf.toString()) && idx < lines.size) {
                    val next = lines[idx].trim()
                    idx++
                    if (next.startsWith("```")) break
                    buf.append('\n').append(next)
                }
                when (val one = parseJsonObject(buf.toString())) {
                    is DslParseResult.Failure -> return one
                    is DslParseResult.Success -> {
                        if (one.repaired) repaired = true
                        for (cmd in one.commands) {
                            if (cmd is DslCommand.ActionCmd || cmd is DslCommand.DrawingCmd) {
                                sawExecutable = true
                            }
                            commands.add(cmd)
                        }
                    }
                }
                continue
            }
            val parsed = parseSingleLine(line)
            if (parsed.isSuccess) {
                sawExecutable = true
                commands.add(parsed.getOrThrow())
            } else {
                val hasMore = idx < lines.size
                val isNonAscii = line.any { it.code > 0x7F }
                if (isNonAscii && (hasMore || sawExecutable) && validText(line, 160)) {
                    commands.add(DslCommand.SpeechCmd(line))
                } else {
                    return DslParseResult.Failure(parsed.exceptionOrNull()?.message ?: "未知指令。")
                }
            }
        }
        if (commands.isEmpty() || !sawExecutable) {
            return DslParseResult.Failure("未找到有效指令。")
        }
        return DslParseResult.Success(commands, repaired)
    }

    private fun jsonBracesBalanced(s: String): Boolean {
        var depth = 0
        var inStr = false
        var esc = false
        var sawOpen = false
        for (c in s) {
            if (inStr) {
                if (esc) esc = false
                else if (c == '\\') esc = true
                else if (c == '"') inStr = false
                continue
            }
            when (c) {
                '"' -> inStr = true
                '{' -> { depth++; sawOpen = true }
                '}' -> {
                    depth--
                    if (sawOpen && depth == 0) return true
                }
            }
        }
        return false
    }

    private fun splitFirstWord(s: String): Pair<String, String> {
        val t = s.trim()
        val ws = t.indexOfFirst { it.isWhitespace() }
        return if (ws < 0) t to "" else t.substring(0, ws) to t.substring(ws).trimStart()
    }

    private fun parseSingleLine(line: String): Result<DslCommand> = runCatching {
        var cur = line.trim()
        var forcedDraw = false
        if (cur.startsWith("computer.", ignoreCase = true)) {
            cur = cur.substring(9).trimStart()
        } else {
            val (first, rest) = splitFirstWord(cur)
            if (first.equals("draw", ignoreCase = true) && rest.isNotEmpty()) {
                forcedDraw = true
                cur = rest
            }
        }

        val (rawVerb, rawRest) = splitFirstWord(cur)
        val verb: String
        val rest: String
        when {
            rawVerb.startsWith("scroll", ignoreCase = true) && rawVerb.length > 6 &&
                (rawVerb[6] == '+' || rawVerb[6] == '-' || rawVerb[6].isDigit()) -> {
                verb = "scroll"
                val tail = rawVerb.substring(6)
                rest = if (rawRest.isEmpty()) tail else "$tail $rawRest"
            }
            rawVerb.startsWith("sleep", ignoreCase = true) && rawVerb.length > 5 && rawVerb[5].isDigit() -> {
                verb = "sleep"
                val tail = rawVerb.substring(5)
                rest = if (rawRest.isEmpty()) tail else "$tail $rawRest"
            }
            else -> {
                verb = rawVerb.lowercase(Locale.ROOT)
                rest = rawRest.trim()
            }
        }

        if (forcedDraw && verb !in DRAWING_VERBS) {
            error("未知绘图指令: $verb")
        }

        when (verb) {
            "move" -> wrapAction(parseMove(rest))
            "click" -> wrapAction(parseClick(rest))
            "click_element" -> {
                val toks = rest.tokenizeWs()
                require(toks.size == 1) { "click_element 需要单个控件编号 ID。" }
                val id = toks[0].toIntOrNull() ?: error("无效控件编号。")
                wrapAction(Action.ClickElement(id))
            }
            "double_click" -> wrapAction(parseSimpleClick(rest, "left", 2))
            "triple_click" -> wrapAction(parseSimpleClick(rest, "left", 3))
            "right_click" -> wrapAction(parseSimpleClick(rest, "right", 1))
            "middle_click" -> wrapAction(parseSimpleClick(rest, "middle", 1))
            "long_press" -> {
                val toks = rest.tokenizeWs()
                require(toks.size in 1..2) { "long_press 格式应为 long_press [DURATION_MS] X,Y" }
                val (dur, ptTok) = if (toks.size == 2) {
                    (toks[0].toIntOrNull() ?: error("无效长按时长。")) to toks[1]
                } else {
                    600 to toks[0]
                }
                val pt = parseAbsPoint(ptTok)
                wrapAction(Action.LongPress(pt.x, pt.y, dur))
            }
            "mouse_down", "mousedown" -> wrapAction(parseMouseBtn(rest, down = true))
            "mouse_up", "mouseup" -> wrapAction(parseMouseBtn(rest, down = false))
            "confirm" -> wrapAction(parseConfirm(rest))
            "release" -> {
                require(rest.isEmpty()) { "release 不接受任何参数。" }
                wrapAction(Action.Release)
            }
            "drag" -> wrapAction(parseDrag(rest))
            "scroll" -> wrapAction(parseScroll(rest))
            "type", "text" -> {
                require(validText(rest, 4096)) { "text 内容不符合安全或长度限制。" }
                wrapAction(Action.Text(rest))
            }
            "key", "hotkey" -> {
                val toks = rest.tokenizeWs()
                require(toks.size == 1) { "key/hotkey 格式应为单一组合键。" }
                val raw = toks[0]
                val keys = when {
                    raw.contains('+') -> raw.split('+')
                    raw.contains('-') && raw.length > 1 && !raw.startsWith('-') && !raw.endsWith('-') -> raw.split('-')
                    else -> listOf(raw)
                }
                val norm = ActionValidator.normalizeKeys(keys) ?: error("不支持或受限的快捷键: $raw")
                wrapAction(Action.Key(norm))
            }
            "global_action" -> {
                val g = ActionValidator.parseGlobalActionType(rest) ?: error("不支持的全局动作: $rest")
                wrapAction(Action.GlobalAction(g))
            }
            "sleep" -> {
                if (rest.isEmpty()) wrapAction(Action.Wait(250))
                else {
                    val toks = rest.tokenizeWs()
                    require(toks.size == 1) { "sleep 最多接受一个毫秒数。" }
                    val d = toks[0].toDoubleOrNull() ?: error("无效等待时长。")
                    require(d.isFinite() && d >= 0.0) { "等待时长不能为负数。" }
                    wrapAction(Action.Wait(kotlin.math.round(d).coerceIn(10.0, 10_000.0).toInt()))
                }
            }
            "wait" -> {
                val toks = rest.tokenizeWs()
                if (toks.isEmpty()) wrapAction(Action.Wait(400))
                else {
                    require(toks.size == 1) { "wait 最多接受一个毫秒数。" }
                    val d = toks[0].toDoubleOrNull() ?: error("无效等待时长。")
                    require(d.isFinite() && d in 0.0..10_000.0 && d % 1.0 == 0.0) { "wait 时长必须在 0..10000 之间。" }
                    wrapAction(Action.Wait(d.toInt()))
                }
            }
            "inspect" -> {
                if (rest.isEmpty()) wrapAction(Action.Inspect(500, 500))
                else {
                    val toks = rest.tokenizeWs()
                    require(toks.size == 1) { "inspect 格式应为 inspect [X,Y]" }
                    val p = parseAbsPoint(toks[0])
                    wrapAction(Action.Inspect(p.x, p.y))
                }
            }
            "open", "activate" -> {
                require(rest.isNotEmpty()) { "activate 需要应用名称。" }
                wrapAction(Action.Activate(rest))
            }
            "search" -> {
                require(rest.isNotEmpty()) { "search 需要搜索词。" }
                wrapAction(Action.Search(rest))
            }
            "done" -> wrapAction(Action.Done(summary = rest.ifEmpty { "已完成" }))
            "ask" -> {
                require(rest.isNotEmpty()) { "ask 需要问题内容。" }
                wrapAction(Action.Ask(rest))
            }
            "speak" -> {
                require(validText(rest, 2000)) { "speak 内容不符合安全或长度限制。" }
                DslCommand.SpeechCmd(rest)
            }
            "line", "arrow" -> DslCommand.DrawingCmd(parseTwoPointDrawing(verb, rest))
            "polyline" -> DslCommand.DrawingCmd(parsePolylineLine(rest))
            "rectangle", "rect", "box" -> DslCommand.DrawingCmd(parseRectangleLine(rest))
            "circle" -> DslCommand.DrawingCmd(parseCircleLine(rest))
            "arc" -> DslCommand.DrawingCmd(parseArcLine(rest))
            "text1", "label" -> DslCommand.DrawingCmd(parseText1Line(rest))
            "bg", "background" -> DslCommand.DrawingCmd(parseBgLine(rest))
            "erase" -> DslCommand.DrawingCmd(parseEraseLine(rest))
            "clear", "clearannotations", "clear_annotations" -> {
                require(rest.isEmpty()) { "clear 不接受任何参数。" }
                DslCommand.DrawingCmd(DrawingPrimitive.Clear)
            }
            "selection" -> DslCommand.DrawingCmd(parseSelectionLine(rest))
            else -> error("未知指令: $verb")
        }
    }

    private fun wrapAction(action: Action): DslCommand = when (val v = ActionValidator.validate(action)) {
        is ValidationResult.Valid -> DslCommand.ActionCmd(v.action)
        is ValidationResult.Invalid -> error(v.error)
    }

    private fun validText(s: String, max: Int): Boolean =
        TextSecurity.clean(s, max) && !TextSecurity.containsSecret(s)

    private fun String.tokenizeWs(): List<String> =
        if (isBlank()) emptyList() else trim().split(Regex("\\s+"))

    private fun rejectColon(tokens: List<String>) {
        require(tokens.none { it.contains(':') }) { "只有 text1/label 指令允许附带 :TEXT 文本。" }
    }

    private fun parseCoord(s: String): Int {
        val t = s.trim()
        require(!t.startsWith('+') && !t.startsWith('-')) { "绝对坐标不能带 + 或 - 符号。" }
        val d = t.toDoubleOrNull() ?: error("无效坐标: $s")
        require(d.isFinite() && d % 1.0 == 0.0 && d in 0.0..1000.0) { "坐标超出 0..1000 范围: $s" }
        return d.toInt()
    }

    private fun parseOffset(s: String): Int {
        val d = s.trim().toDoubleOrNull() ?: error("无效偏移量: $s")
        require(d.isFinite() && d % 1.0 == 0.0 && d in -1000.0..1000.0) { "相对偏移超出 -1000..1000 范围: $s" }
        return d.toInt()
    }

    private fun parseAbsPoint(tok: String): ActionPoint {
        val parts = tok.split(',')
        require(parts.size == 2) { "坐标格式必须为 X,Y: $tok" }
        return ActionPoint(parseCoord(parts[0]), parseCoord(parts[1]))
    }

    private fun parseSpeed(tok: String): Double {
        val d = tok.removePrefix("@").toDoubleOrNull() ?: error("无效速度参数: $tok")
        require(d.isFinite() && d in 1.0..10_000.0) { "速度参数必须在 1..10000 之间: $tok" }
        return d
    }

    private fun parseButton(s: String): String? =
        s.lowercase(Locale.ROOT).takeIf { it == "left" || it == "right" || it == "middle" }

    private fun parseMove(rest: String): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 1..2) { "move 格式应为 move X,Y [SPEED]" }
        val parts = toks[0].split(',')
        require(parts.size == 2) { "move 坐标格式必须为 X,Y" }
        val isRel = parts[0].startsWith('+') || parts[0].startsWith('-') ||
            parts[1].startsWith('+') || parts[1].startsWith('-')
        val speed = if (toks.size == 2) parseSpeed(toks[1]) else null
        return if (isRel) {
            Action.Move(0, 0, relative = true, dx = parseOffset(parts[0]), dy = parseOffset(parts[1]), speed = speed)
        } else {
            Action.Move(parseCoord(parts[0]), parseCoord(parts[1]), speed = speed)
        }
    }

    private fun parseClick(rest: String): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 1..3) { "click 格式应为 click [left|right|middle] [count] X,Y" }
        var idx = 0
        var button = "left"
        var count = 1
        parseButton(toks[idx])?.let { button = it; idx++ }
        if (idx < toks.size && !toks[idx].contains(',')) {
            val c = toks[idx].toIntOrNull() ?: error("无效点击次数。")
            require(c in 1..3) { "点击次数必须在 1..3 之间。" }
            count = c
            idx++
        }
        require(idx + 1 == toks.size) { "click 缺少或存在多余的 X,Y 坐标。" }
        val pt = parseAbsPoint(toks[idx])
        return Action.Click(pt.x, pt.y, count, button)
    }

    private fun parseSimpleClick(rest: String, button: String, count: Int): Action {
        val toks = rest.tokenizeWs()
        require(toks.size == 1) { "点击指令必须提供单个 X,Y 坐标。" }
        val pt = parseAbsPoint(toks[0])
        return Action.Click(pt.x, pt.y, count, button)
    }

    private fun parseMouseBtn(rest: String, down: Boolean): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 1..2) { "mouse_down/mouse_up 格式错误。" }
        val (btn, ptTok) = if (toks.size == 2) {
            (parseButton(toks[0]) ?: error("无效鼠标按键。")) to toks[1]
        } else null to toks[0]
        val pt = parseAbsPoint(ptTok)
        return if (down) Action.MouseDown(pt.x, pt.y, btn) else Action.MouseUp(pt.x, pt.y, btn)
    }

    private fun parseConfirm(rest: String): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 2..3) { "confirm 格式应为 confirm [btn] MS X,Y" }
        var idx = 0
        val btn = parseButton(toks[idx])?.also { idx++ }
        require(idx + 2 == toks.size) { "confirm 需要按住毫秒数和 X,Y 坐标。" }
        val ms = toks[idx].toIntOrNull() ?: error("无效按住时长。")
        val pt = parseAbsPoint(toks[idx + 1])
        return Action.Confirm(pt.x, pt.y, ms, btn)
    }

    private fun parseDrag(rest: String): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 2..3) { "drag 格式应为 drag X1,Y1 X2,Y2 [DURATION_MS]" }
        val f = parseAbsPoint(toks[0])
        val t = parseAbsPoint(toks[1])
        val dur = if (toks.size == 3) (toks[2].toIntOrNull() ?: error("无效拖动时长。")) else 300
        return Action.Drag(f, t, dur)
    }

    private fun parseScroll(rest: String): Action {
        val toks = rest.tokenizeWs()
        require(toks.size in 1..3) { "scroll 格式应为 scroll DY[,DX] [at X,Y]" }
        val deltas = toks[0].split(',')
        require(deltas.size in 1..2) { "scroll 增量格式应为 DY[,DX]" }
        val dy = deltas[0].trim().toIntOrNull() ?: error("无效纵向滚动量。")
        val dx = if (deltas.size == 2) (deltas[1].trim().toIntOrNull() ?: error("无效横向滚动量。")) else 0
        val pt = when (toks.size) {
            1 -> ActionPoint(500, 500)
            2 -> parseAbsPoint(toks[1])
            else -> {
                require(toks[1].equals("at", ignoreCase = true)) { "scroll 目标坐标前缀应为 at" }
                parseAbsPoint(toks[2])
            }
        }
        return Action.Scroll(pt.x, pt.y, dx, dy)
    }

    private data class DrawStyle(val color: String, val size: Double, val speed: Double?, val rest: List<String>)

    private fun parseDrawStyle(tokens: List<String>, allowSpeed: Boolean): DrawStyle {
        var idx = 0
        var color: String? = null
        var size: Double? = null
        var speed: Double? = null
        while (idx < tokens.size) {
            val tok = tokens[idx]
            if (tok.contains(',') || tok.contains(':')) break
            if (tok.startsWith('@')) {
                require(allowSpeed && speed == null) { "无效或重复的速度参数: $tok" }
                speed = parseSpeed(tok)
                idx++
                continue
            }
            val c = CoordinateMapper.parseColor(tok)
            if (c != null) {
                require(color == null) { "绘图指令只能指定一个颜色。" }
                color = c
                idx++
                continue
            }
            val sz = tok.toDoubleOrNull()
            if (sz != null) {
                require(size == null) { "绘图指令只能指定一个线宽。" }
                require(sz.isFinite() && sz in 1.0..32.0) { "绘图线宽必须在 1..32 之间: $tok" }
                size = sz
                idx++
                continue
            }
            error("无法识别的绘图样式参数: $tok")
        }
        return DrawStyle(color ?: DEFAULT_COLOR, size ?: DEFAULT_SIZE, speed, tokens.subList(idx, tokens.size))
    }

    private fun parseTwoPointDrawing(verb: String, rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        val style = parseDrawStyle(toks, allowSpeed = true)
        require(style.rest.size == 2) { "$verb 需要起点和终点坐标 X1,Y1 X2,Y2" }
        val p1 = parseAbsPoint(style.rest[0])
        val p2 = parseAbsPoint(style.rest[1])
        return if (verb == "line") {
            DrawingPrimitive.Line(p1, p2, style.color, style.size, style.speed)
        } else {
            DrawingPrimitive.Arrow(p1, p2, style.color, style.size, style.speed)
        }
    }

    private fun parsePolylineLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        val style = parseDrawStyle(toks, allowSpeed = true)
        require(style.rest.size in 2..64) { "polyline 需要 2 到 64 个坐标点。" }
        return DrawingPrimitive.Polyline(style.rest.map(::parseAbsPoint), style.color, style.size, style.speed)
    }

    private fun parseRectangleLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        val style = parseDrawStyle(toks, allowSpeed = true)
        require(style.rest.size == 2) { "rectangle/box 需要两个对角坐标 X1,Y1 X2,Y2" }
        val p1 = parseAbsPoint(style.rest[0])
        val p2 = parseAbsPoint(style.rest[1])
        return DrawingPrimitive.Rectangle(
            minOf(p1.x, p2.x), minOf(p1.y, p2.y),
            kotlin.math.abs(p1.x - p2.x), kotlin.math.abs(p1.y - p2.y),
            style.color, style.size, style.speed,
        )
    }

    private fun parseRadius(s: String): Double {
        val r = s.trim().toDoubleOrNull() ?: error("无效半径: $s")
        require(r.isFinite() && r in 1.0..1000.0) { "半径必须在 1..1000 之间: $s" }
        return r
    }

    private fun parseAngle(s: String): Double {
        val a = s.trim().toDoubleOrNull() ?: error("无效角度: $s")
        require(a.isFinite() && a in -360.0..360.0) { "角度必须在 -360..360 之间: $s" }
        return a
    }

    private fun parseCircleLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        val style = parseDrawStyle(toks, allowSpeed = true)
        val (pt, r) = when (style.rest.size) {
            1 -> {
                val parts = style.rest[0].split(',')
                require(parts.size == 3) { "circle 需要 CX,CY R 或 CX,CY,R" }
                ActionPoint(parseCoord(parts[0]), parseCoord(parts[1])) to parseRadius(parts[2])
            }
            2 -> parseAbsPoint(style.rest[0]) to parseRadius(style.rest[1])
            else -> error("circle 参数数量不正确。")
        }
        return DrawingPrimitive.Circle(pt, r, style.color, style.size, style.speed)
    }

    private fun parseArcLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        val style = parseDrawStyle(toks, allowSpeed = true)
        val flat = style.rest.flatMap { it.split(',') }.map { it.trim() }.filter { it.isNotEmpty() }
        require(flat.size == 5) { "arc 需要 5 个参数: CX,CY,R,START_DEG,END_DEG" }
        return DrawingPrimitive.Arc(
            center = ActionPoint(parseCoord(flat[0]), parseCoord(flat[1])),
            radius = parseRadius(flat[2]),
            startAngle = parseAngle(flat[3]),
            endAngle = parseAngle(flat[4]),
            color = style.color,
            size = style.size,
            speed = style.speed,
        )
    }

    private fun parseText1Line(rest: String): DrawingPrimitive {
        val colon = rest.indexOf(':')
        require(colon >= 0) { "text1/label 必须包含 X,Y:TEXT。" }
        val head = rest.substring(0, colon).trim()
        val text = rest.substring(colon + 1).trim()
        require(validText(text, 2000)) { "text1/label 文本包含非法字符、凭据或长度超限。" }
        val style = parseDrawStyle(head.tokenizeWs(), allowSpeed = false)
        require(style.rest.size == 1) { "text1/label 需要单个坐标 X,Y。" }
        return DrawingPrimitive.Text1(parseAbsPoint(style.rest[0]), text, style.color, style.size)
    }

    private fun parseBgLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        require(toks.isNotEmpty()) { "bg 需要子命令: on/off/move/down/up" }
        return when (val sub = toks[0].lowercase(Locale.ROOT)) {
            "on" -> {
                require(toks.size <= 2) { "bg on 最多接受一个颜色参数。" }
                val c = if (toks.size == 2) {
                    CoordinateMapper.parseColor(toks[1]) ?: error("无效颜色: ${toks[1]}")
                } else DEFAULT_BG_COLOR
                DrawingPrimitive.Background("on", color = c)
            }
            "off", "down", "up", "lift" -> {
                require(toks.size == 1) { "bg $sub 不接受额外参数。" }
                DrawingPrimitive.Background(if (sub == "lift") "up" else sub)
            }
            "move" -> {
                require(toks.size == 2) { "bg move 需要坐标 X,Y" }
                DrawingPrimitive.Background("move", point = parseAbsPoint(toks[1]))
            }
            else -> error("未知 bg 子命令: $sub")
        }
    }

    private fun parseEraseLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        require(toks.size == 1) { "erase 需要坐标 X,Y" }
        return DrawingPrimitive.Erase(parseAbsPoint(toks[0]))
    }

    private fun parseSelectionLine(rest: String): DrawingPrimitive {
        val toks = rest.tokenizeWs()
        rejectColon(toks)
        require(toks.isNotEmpty()) { "selection 需要子命令: copy/cut/paste" }
        return when (val op = toks[0].lowercase(Locale.ROOT)) {
            "copy", "cut" -> {
                require(toks.size == 1) { "selection $op 不接受额外参数。" }
                DrawingPrimitive.Selection(op)
            }
            "paste" -> {
                require(toks.size <= 2) { "selection paste 最多接受一个坐标 X,Y" }
                val pt = if (toks.size == 2) parseAbsPoint(toks[1]) else null
                DrawingPrimitive.Selection("paste", pt)
            }
            else -> error("未知 selection 子命令: $op")
        }
    }
}
