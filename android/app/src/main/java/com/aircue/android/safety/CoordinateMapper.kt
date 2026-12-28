package com.aircue.android.safety

import kotlin.math.floor
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * Pure Kotlin coordinate mapping ported from `Core/src/lib.rs` `cpt_map`,
 * extended with Android `contentRect`, `geometryEpoch`, `rotation`, and 14px ViT patch alignment.
 */
object CoordinateMapper {

    private val NAMED_COLORS = setOf(
        "red", "blue", "green", "yellow", "orange", "purple", "white", "black", "cyan",
    )

    /**
     * Exact port of Rust `cpt_map(unit, origin, span)`.
     * Returns `Double.NaN` on out-of-bounds unit or degenerate/non-finite span.
     */
    fun cptMap(unit: Int, origin: Double, span: Double): Double {
        if (unit !in 0..1000 || !origin.isFinite() || !span.isFinite() || span < 1.0) {
            return Double.NaN
        }
        return origin + min(span * unit.toDouble() / 1000.0, span - 1.0)
    }

    /** Rounds a dimension to a positive multiple of [alignment] (default 14px for ViT grids). */
    fun alignDown(size: Int, alignment: Int = 14): Int {
        require(alignment >= 1) { "alignment must be >= 1" }
        if (size <= alignment) return alignment
        return (size / alignment) * alignment
    }

    /**
     * Computes scaled dimensions bounded by [maxEdge] and aligned to multiples of [alignment] (14px).
     */
    fun scaledDimensions(
        sourceWidth: Int,
        sourceHeight: Int,
        maxEdge: Int = 1280,
        alignment: Int = 14,
    ): Pair<Int, Int> {
        if (sourceWidth <= 0 || sourceHeight <= 0 || maxEdge < alignment) {
            return alignment to alignment
        }
        val longest = maxOf(sourceWidth, sourceHeight)
        val scale = if (longest > maxEdge) maxEdge.toDouble() / longest.toDouble() else 1.0
        val rawW = (sourceWidth * scale).roundToInt().coerceAtLeast(alignment)
        val rawH = (sourceHeight * scale).roundToInt().coerceAtLeast(alignment)
        return alignDown(rawW, alignment) to alignDown(rawH, alignment)
    }

    /** Converts a pixel index `[0, span)` into normalized `0..1000`. Returns null if out of bounds. */
    fun pixelToUnit(px: Int, span: Int): Int? {
        if (span < 1 || px !in 0 until span) return null
        if (span == 1) return 0
        val unit = (px.toDouble() * 1000.0 / (span - 1).toDouble()).roundToInt()
        return unit.coerceIn(0, 1000)
    }

    /**
     * Model-facing variant tolerating slight right/bottom edge overshoot (`[0, span + edgeTolerance]`)
     * by clamping to `span - 1`, matching macOS `Connection.swift`.
     */
    fun pixelToUnitClamped(px: Int, span: Int, edgeTolerance: Int = 40): Int? {
        if (span < 1 || px < 0 || px > span + edgeTolerance) return null
        return pixelToUnit(px.coerceIn(0, span - 1), span)
    }

    /**
     * Converts a physical screen rect into the model's active coordinate space (`0..1000` or
     * `captureWidth x captureHeight`) so `<screen_context>` never leaks mismatched physical pixels.
     */
    fun physicalRectToModelRect(rect: IntRect, mode: CoordinateMode, geometry: ScreenGeometry): IntRect? {
        if (!geometry.isValid() || rect.isEmpty) return null
        val content = geometry.contentRect
        val l = (rect.left - content.left).coerceIn(0, content.width)
        val t = (rect.top - content.top).coerceIn(0, content.height)
        val r = (rect.right - content.left).coerceIn(0, content.width)
        val b = (rect.bottom - content.top).coerceIn(0, content.height)
        if (r <= l || b <= t) return null
        return if (mode == CoordinateMode.IMAGE_PIXELS) {
            val sx = geometry.captureWidth.toDouble() / content.width.toDouble()
            val sy = geometry.captureHeight.toDouble() / content.height.toDouble()
            IntRect(
                left = (l * sx).roundToInt().coerceIn(0, geometry.captureWidth - 1),
                top = (t * sy).roundToInt().coerceIn(0, geometry.captureHeight - 1),
                right = (r * sx).roundToInt().coerceIn(1, geometry.captureWidth),
                bottom = (b * sy).roundToInt().coerceIn(1, geometry.captureHeight),
            )
        } else {
            val maxW = (content.width - 1).coerceAtLeast(1).toDouble()
            val maxH = (content.height - 1).coerceAtLeast(1).toDouble()
            IntRect(
                left = (l * 1000.0 / maxW).roundToInt().coerceIn(0, 1000),
                top = (t * 1000.0 / maxH).roundToInt().coerceIn(0, 1000),
                right = (r * 1000.0 / maxW).roundToInt().coerceIn(0, 1000),
                bottom = (b * 1000.0 / maxH).roundToInt().coerceIn(0, 1000),
            )
        }
    }

    /** Converts a pixel distance `[0, span]` into normalized delta `0..1000`. Returns null if out of bounds. */
    fun pixelExtentToUnit(extent: Int, span: Int): Int? {
        if (span < 1 || extent !in 0..span) return null
        val unit = (extent.toDouble() * 1000.0 / span.toDouble()).roundToInt()
        return unit.coerceIn(0, 1000)
    }

    /**
     * Maps normalized `(unitX, unitY)` inside `0..1000` into physical screen pixels using
     * `geometry.contentRect` (handles single-app capture, split-screen, insets, and rotation).
     * Returns null (fail-closed) on stale `geometryEpoch`, invalid geometry, or out-of-bounds units.
     */
    fun toPhysicalPoint(
        unitX: Int,
        unitY: Int,
        geometry: ScreenGeometry,
        expectedGeometryEpoch: Long? = null,
    ): PhysicalPoint? {
        if (!geometry.isValid()) return null
        if (expectedGeometryEpoch != null && geometry.geometryEpoch != expectedGeometryEpoch) {
            return null
        }
        val mappedX = cptMap(unitX, geometry.contentRect.left.toDouble(), geometry.contentRect.width.toDouble())
        val mappedY = cptMap(unitY, geometry.contentRect.top.toDouble(), geometry.contentRect.height.toDouble())
        if (!mappedX.isFinite() || !mappedY.isFinite()) return null

        val maxScreenX = geometry.screenWidth - 1
        val maxScreenY = geometry.screenHeight - 1
        val clampedX = floor(mappedX).toInt()
            .coerceIn(geometry.contentRect.left, geometry.contentRect.right - 1)
            .coerceIn(0, maxScreenX)
        val clampedY = floor(mappedY).toInt()
            .coerceIn(geometry.contentRect.top, geometry.contentRect.bottom - 1)
            .coerceIn(0, maxScreenY)
        return PhysicalPoint(clampedX, clampedY)
    }

    /**
     * Converts a physical screen point back into normalized `0..1000` relative to `geometry.contentRect`.
     */
    fun physicalToUnit(point: PhysicalPoint, geometry: ScreenGeometry): ActionPoint? {
        if (!geometry.isValid()) return null
        if (!geometry.contentRect.contains(point.x, point.y)) return null
        val ux = pixelToUnit(point.x - geometry.contentRect.left, geometry.contentRect.width) ?: return null
        val uy = pixelToUnit(point.y - geometry.contentRect.top, geometry.contentRect.height) ?: return null
        return ActionPoint(ux, uy)
    }

    /**
     * Normalizes model-emitted coordinates to the canonical `0..1000` representation used inside `Action`.
     * When `mode == IMAGE_PIXELS`, strictly checks `[0, captureWidth)` x `[0, captureHeight)` and converts.
     * Fails closed on invalid geometry or out-of-bounds pixels.
     */
    fun normalizeModelAction(
        action: Action,
        mode: CoordinateMode,
        geometry: ScreenGeometry,
    ): Result<Action> {
        if (mode == CoordinateMode.NORMALIZED_1000) {
            return Result.success(action)
        }
        if (!geometry.isValid()) {
            return Result.failure(IllegalArgumentException("屏幕几何信息无效，无法转换图像像素坐标"))
        }
        val cw = geometry.captureWidth
        val ch = geometry.captureHeight
        fun mapX(px: Int): Int = pixelToUnitClamped(px, cw, edgeTolerance = 40)
            ?: throw IllegalArgumentException("模型 x 坐标越界: $px (0..${cw - 1})")
        fun mapY(py: Int): Int = pixelToUnitClamped(py, ch, edgeTolerance = 40)
            ?: throw IllegalArgumentException("模型 y 坐标越界: $py (0..${ch - 1})")
        fun mapPt(pt: ActionPoint): ActionPoint = ActionPoint(mapX(pt.x), mapY(pt.y))

        return runCatching {
            when (action) {
                is Action.Click -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.LongPress -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.Move -> if (action.relative == true) {
                    val ndx = action.dx?.let { scaleSignedDelta(it, cw) }
                    val ndy = action.dy?.let { scaleSignedDelta(it, ch) }
                    action.copy(x = 0, y = 0, dx = ndx, dy = ndy)
                } else {
                    action.copy(
                        x = mapX(action.x),
                        y = mapY(action.y),
                        dx = action.dx?.let { scaleSignedDelta(it, cw) },
                        dy = action.dy?.let { scaleSignedDelta(it, ch) },
                    )
                }
                is Action.Drag -> action.copy(from = mapPt(action.from), to = mapPt(action.to))
                is Action.Stroke -> action.copy(points = action.points.map(::mapPt))
                is Action.Scroll -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.Inspect -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.Annotate -> {
                    val nx = mapX(action.x)
                    val ny = mapY(action.y)
                    val nw = (pixelExtentToUnit(action.w.coerceIn(0, cw), cw)
                        ?: throw IllegalArgumentException("模型 w 越界: ${action.w} (0..$cw)"))
                        .coerceAtMost(1000 - nx)
                    val nh = (pixelExtentToUnit(action.h.coerceIn(0, ch), ch)
                        ?: throw IllegalArgumentException("模型 h 越界: ${action.h} (0..$ch)"))
                        .coerceAtMost(1000 - ny)
                    action.copy(x = nx, y = ny, w = nw, h = nh)
                }
                is Action.MouseDown -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.MouseUp -> action.copy(x = mapX(action.x), y = mapY(action.y))
                is Action.Confirm -> action.copy(x = mapX(action.x), y = mapY(action.y))
                else -> action
            }
        }
    }

    private fun scaleSignedDelta(delta: Int, span: Int): Int {
        if (delta !in -span..span) {
            throw IllegalArgumentException("相对像素偏移越界: $delta")
        }
        return (delta.toDouble() * 1000.0 / span.toDouble()).roundToInt().coerceIn(-1000, 1000)
    }

    /** Exact port of Rust `parse_color`. */
    fun parseColor(tok: String): String? {
        val trimmed = tok.trim()
        if (trimmed.startsWith('#')) {
            val hex = trimmed.substring(1)
            if ((hex.length == 6 || hex.length == 8) && hex.all { it in '0'..'9' || it in 'a'..'f' || it in 'A'..'F' }) {
                return "#${hex.lowercase()}"
            }
            return null
        }
        val lower = trimmed.lowercase()
        return if (lower in NAMED_COLORS) lower else null
    }
}
