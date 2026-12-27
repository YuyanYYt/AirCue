package com.aircue.android.safety

import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.roundToInt
import kotlin.math.sqrt

/**
 * Pure Kotlin offscreen red-crosshair annotator ported from `SharedKVMemory.swift`
 * (`PointerMarkerAnnotation`, adapted from MiniSkydive's `_annotate_pointer_marker`).
 *
 * - Produces pure geometry specs ([buildSpec]) for Android `PlatformFrame.cropAndAnnotateToJpeg()`
 *   so native code renders the crosshair in a SINGLE Canvas + JPEG pass (no double JPEG decode).
 * - Also provides a zero-dependency ARGB pixel-buffer rasterizer ([annotateArgbCopy]) that NEVER
 *   mutates the input buffer, enabling deterministic pure-JVM unit tests without Robolectric.
 */
object RedCrossAnnotator {

    const val DEFAULT_RADIUS_PX = 14
    const val DEFAULT_ARM_PX = 21

    const val COLOR_RED_ARGB: Int = 0xFFFF2020.toInt()
    const val COLOR_WHITE_HALO_ARGB: Int = 0xF2FFFFFF.toInt() // alpha ~0.95

    /** Builds a [RedCrossSpec] clamped inside `[0, width) x [0, height)` from normalized `0..1000` units. */
    fun buildSpec(
        unitX: Int,
        unitY: Int,
        width: Int,
        height: Int,
        radiusPx: Int = DEFAULT_RADIUS_PX,
        armPx: Int = DEFAULT_ARM_PX,
    ): RedCrossSpec? {
        if (width < 1 || height < 1 || radiusPx < 1 || armPx < 1) return null
        val mx = CoordinateMapper.cptMap(unitX, 0.0, width.toDouble())
        val my = CoordinateMapper.cptMap(unitY, 0.0, height.toDouble())
        if (!mx.isFinite() || !my.isFinite()) return null
        val cx = floor(mx).toInt().coerceIn(0, width - 1)
        val cy = floor(my).toInt().coerceIn(0, height - 1)
        return RedCrossSpec(xPx = cx, yPx = cy, radiusPx = radiusPx, armPx = armPx)
    }

    /**
     * Renders the white outer halo, crisp red ring, crosshair arms, and center dot onto a
     * FRESH copy of [sourcePixels] (ARGB_8888, row-major `width * height`).
     * The input array is guaranteed untouched.
     */
    fun annotateArgbCopy(
        sourcePixels: IntArray,
        width: Int,
        height: Int,
        spec: RedCrossSpec,
    ): IntArray {
        require(width > 0 && height > 0) { "Invalid image dimensions: ${width}x$height" }
        require(sourcePixels.size == width * height) {
            "Pixel buffer size mismatch: ${sourcePixels.size} != ${width * height}"
        }
        val out = sourcePixels.copyOf()
        val cx = spec.xPx.coerceIn(0, width - 1)
        val cy = spec.yPx.coerceIn(0, height - 1)
        val r = spec.radiusPx.toDouble()
        val haloR = r + 1.5
        val arm = spec.armPx

        // 1. White outer halo ring (radius + 1.5, thickness ~2px, alpha 0.95)
        drawRing(out, width, height, cx, cy, haloR, halfWidth = 1.0, argb = COLOR_WHITE_HALO_ARGB)

        // 2. Red ring (radius, thickness ~3px, opaque)
        drawRing(out, width, height, cx, cy, r, halfWidth = 1.5, argb = COLOR_RED_ARGB)

        // 3. Crosshair arms (horizontal & vertical, thickness 2px)
        for (dx in -arm..arm) {
            val px = cx + dx
            if (px !in 0 until width) continue
            for (dy in 0..1) {
                val py = cy + dy
                if (py in 0 until height) blendPixel(out, py * width + px, COLOR_RED_ARGB)
            }
        }
        for (dy in -arm..arm) {
            val py = cy + dy
            if (py !in 0 until height) continue
            for (dx in 0..1) {
                val px = cx + dx
                if (px in 0 until width) blendPixel(out, py * width + px, COLOR_RED_ARGB)
            }
        }

        // 4. Center dot (radius 3px)
        val dotR = 3.0
        for (py in (cy - 3)..(cy + 3)) {
            if (py !in 0 until height) continue
            for (px in (cx - 3)..(cx + 3)) {
                if (px !in 0 until width) continue
                val d = sqrt(((px - cx) * (px - cx) + (py - cy) * (py - cy)).toDouble())
                if (d <= dotR) {
                    blendPixel(out, py * width + px, COLOR_RED_ARGB)
                }
            }
        }

        return out
    }

    private fun drawRing(
        pixels: IntArray,
        width: Int,
        height: Int,
        cx: Int,
        cy: Int,
        radius: Double,
        halfWidth: Double,
        argb: Int,
    ) {
        val bound = (radius + halfWidth + 1.0).roundToInt()
        val yMin = (cy - bound).coerceAtLeast(0)
        val yMax = (cy + bound).coerceAtMost(height - 1)
        val xMin = (cx - bound).coerceAtLeast(0)
        val xMax = (cx + bound).coerceAtMost(width - 1)
        for (py in yMin..yMax) {
            val dy = (py - cy).toDouble()
            for (px in xMin..xMax) {
                val dx = (px - cx).toDouble()
                val dist = sqrt(dx * dx + dy * dy)
                if (abs(dist - radius) <= halfWidth) {
                    blendPixel(pixels, py * width + px, argb)
                }
            }
        }
    }

    private fun blendPixel(pixels: IntArray, idx: Int, srcArgb: Int) {
        val sa = (srcArgb ushr 24) and 0xFF
        if (sa == 255) {
            pixels[idx] = srcArgb
            return
        }
        val dst = pixels[idx]
        val da = (dst ushr 24) and 0xFF
        val inv = 255 - sa
        val outA = (sa + (da * inv + 127) / 255).coerceIn(0, 255)
        val sr = (srcArgb ushr 16) and 0xFF
        val sg = (srcArgb ushr 8) and 0xFF
        val sb = srcArgb and 0xFF
        val dr = (dst ushr 16) and 0xFF
        val dg = (dst ushr 8) and 0xFF
        val db = dst and 0xFF
        val r = ((sr * sa + dr * inv + 127) / 255).coerceIn(0, 255)
        val g = ((sg * sa + dg * inv + 127) / 255).coerceIn(0, 255)
        val b = ((sb * sa + db * inv + 127) / 255).coerceIn(0, 255)
        pixels[idx] = (outA shl 24) or (r shl 16) or (g shl 8) or b
    }
}
