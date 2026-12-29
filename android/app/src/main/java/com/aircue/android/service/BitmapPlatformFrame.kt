package com.aircue.android.service

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Rect
import com.aircue.android.safety.CoordinateMapper
import com.aircue.android.safety.PlatformFrame
import com.aircue.android.safety.RedCrossSpec
import com.aircue.android.safety.ScreenGeometry
import java.io.ByteArrayOutputStream
import java.util.concurrent.atomic.AtomicInteger

/**
 * Android Bitmap-backed [PlatformFrame] with reference-counted, idempotent [close].
 *
 * Avoids allocating multi-megabyte full-frame IntArrays:
 * - [computeDownsampledLuma] reads directly into a fixed `gridW * gridH` byte buffer (default 4KB).
 * - [cropAndAnnotateToJpeg] resizes (14px ViT alignment), draws the optional red crosshair onto a
 *   mutable copy, and encodes JPEG ONCE in memory before immediately recycling the scratch bitmap.
 */
class BitmapPlatformFrame(
    private val bitmap: Bitmap,
    override val geometry: ScreenGeometry,
    override val captureNanos: Long,
    override val generation: Long,
    override val source: String,
    initialRefCount: Int = 1,
) : PlatformFrame {

    override val width: Int = bitmap.width
    override val height: Int = bitmap.height

    private val refCount = AtomicInteger(initialRefCount.coerceAtLeast(1))
    private val lock = Any()

    @Volatile
    private var recycled: Boolean = false

    @Volatile
    private var cachedLuma64: ByteArray? = null

    /** Increments reference count when sharing across concurrent readers; returns false if closed. */
    fun retain(): Boolean {
        while (true) {
            val cur = refCount.get()
            if (cur <= 0) return false
            if (refCount.compareAndSet(cur, cur + 1)) return true
        }
    }

    fun isClosed(): Boolean = refCount.get() <= 0 || recycled

    override fun computeDownsampledLuma(gridW: Int, gridH: Int): ByteArray {
        val safeW = gridW.coerceIn(1, 256)
        val safeH = gridH.coerceIn(1, 256)
        if (safeW == 64 && safeH == 64) {
            cachedLuma64?.let { return it }
        }
        synchronized(lock) {
            if (safeW == 64 && safeH == 64) {
                cachedLuma64?.let { return it }
            }
            val out = ByteArray(safeW * safeH)
            if (recycled || bitmap.isRecycled || width <= 0 || height <= 0) {
                return out
            }
            // Single downscale + single getPixels read avoids 64 full-width JNI row copies on 1220x2712 frames.
            val scaled = if (width == safeW && height == safeH) {
                bitmap
            } else {
                Bitmap.createScaledBitmap(bitmap, safeW, safeH, true)
            }
            val pixels = IntArray(safeW * safeH)
            try {
                scaled.getPixels(pixels, 0, safeW, 0, 0, safeW, safeH)
            } finally {
                if (scaled !== bitmap && !scaled.isRecycled) {
                    scaled.recycle()
                }
            }
            for (i in pixels.indices) {
                val argb = pixels[i]
                val r = (argb shr 16) and 0xFF
                val g = (argb shr 8) and 0xFF
                val b = argb and 0xFF
                // Integer ITU-R BT.601 luma approximation in [0, 255].
                out[i] = ((77 * r + 150 * g + 29 * b) shr 8).toByte()
            }
            if (safeW == 64 && safeH == 64) {
                cachedLuma64 = out
            }
            return out
        }
    }

    /**
     * Heuristic helper used alongside `WindowSnapshot.isSecureWindow` to detect `MediaProjection`
     * silent black frames on FLAG_SECURE windows.
     */
    fun isEffectivelyUniformBlack(luma: ByteArray = computeDownsampledLuma()): Boolean {
        if (luma.isEmpty()) return false
        var nonBlack = 0
        for (b in luma) {
            val v = b.toInt() and 0xFF
            if (v > 8) {
                nonBlack++
                if (nonBlack > luma.size / 100) return false
            }
        }
        return true
    }

    override fun cropAndAnnotateToJpeg(
        maxEdge: Int,
        quality: Int,
        redCross: RedCrossSpec?,
    ): ByteArray {
        val safeQuality = quality.coerceIn(10, 100)
        val (targetW, targetH) = CoordinateMapper.scaledDimensions(
            sourceWidth = width,
            sourceHeight = height,
            maxEdge = maxEdge.coerceAtLeast(14),
            alignment = 14,
        )
        var scratch: Bitmap? = null
        try {
            synchronized(lock) {
                check(!recycled && !bitmap.isRecycled) { "PlatformFrame already closed" }
                scratch = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(scratch!!)
                val srcRect = Rect(0, 0, width, height)
                val dstRect = Rect(0, 0, targetW, targetH)
                val paint = Paint(Paint.FILTER_BITMAP_FLAG)
                canvas.drawBitmap(bitmap, srcRect, dstRect, paint)
            }
            if (redCross != null) {
                drawRedCrossOnCanvas(Canvas(scratch!!), redCross, width, height, targetW, targetH)
            }
            val stream = ByteArrayOutputStream(32 * 1024)
            scratch!!.compress(Bitmap.CompressFormat.JPEG, safeQuality, stream)
            return stream.toByteArray()
        } finally {
            scratch?.let {
                if (!it.isRecycled) it.recycle()
            }
        }
    }

    /**
     * Single-allocation, single-resize encoder matching [PlatformFrame.encodeCleanAndAnnotatedJpeg].
     */
    override fun encodeCleanAndAnnotatedJpeg(
        maxEdge: Int,
        quality: Int,
        redCross: RedCrossSpec,
    ): Pair<ByteArray, ByteArray> = encodeCleanAndAnnotatedJpeg(
        cropLeftPx = 0,
        cropTopPx = 0,
        cropRightPx = width,
        cropBottomPx = height,
        maxLongSidePx = maxEdge,
        quality = quality,
        crossXPx = redCross.xPx,
        crossYPx = redCross.yPx,
        redCrossRadiusPx = redCross.radiusPx,
        redCrossArmPx = redCross.armPx,
    )

    /**
     * Single-allocation, single-resize encoder producing `(cleanJpeg, annotatedJpeg)` in one pass:
     * resizes the cropped region into `scratch` once, compresses `cleanJpeg`, draws the red crosshair
     * in place onto `scratch`, compresses `annotatedJpeg`, and recycles `scratch` immediately.
     */
    fun encodeCleanAndAnnotatedJpeg(
        cropLeftPx: Int,
        cropTopPx: Int,
        cropRightPx: Int,
        cropBottomPx: Int,
        maxLongSidePx: Int,
        quality: Int,
        crossXPx: Int,
        crossYPx: Int,
        redCrossRadiusPx: Int = 14,
        redCrossArmPx: Int = 21,
    ): Pair<ByteArray, ByteArray> {
        val safeQuality = quality.coerceIn(10, 100)
        val safeLeft = cropLeftPx.coerceIn(0, (width - 1).coerceAtLeast(0))
        val safeTop = cropTopPx.coerceIn(0, (height - 1).coerceAtLeast(0))
        val safeRight = cropRightPx.coerceIn(safeLeft + 1, width.coerceAtLeast(safeLeft + 1))
        val safeBottom = cropBottomPx.coerceIn(safeTop + 1, height.coerceAtLeast(safeTop + 1))
        val srcW = (safeRight - safeLeft).coerceAtLeast(1)
        val srcH = (safeBottom - safeTop).coerceAtLeast(1)
        val (targetW, targetH) = CoordinateMapper.scaledDimensions(
            sourceWidth = srcW,
            sourceHeight = srcH,
            maxEdge = maxLongSidePx.coerceAtLeast(14),
            alignment = 14,
        )
        var scratch: Bitmap? = null
        try {
            synchronized(lock) {
                check(!recycled && !bitmap.isRecycled) { "PlatformFrame already closed" }
                scratch = Bitmap.createBitmap(targetW, targetH, Bitmap.Config.ARGB_8888)
                val canvas = Canvas(scratch!!)
                val srcRect = Rect(safeLeft, safeTop, safeRight, safeBottom)
                val dstRect = Rect(0, 0, targetW, targetH)
                val paint = Paint(Paint.FILTER_BITMAP_FLAG)
                canvas.drawBitmap(bitmap, srcRect, dstRect, paint)
            }
            val cleanStream = ByteArrayOutputStream(32 * 1024)
            scratch!!.compress(Bitmap.CompressFormat.JPEG, safeQuality, cleanStream)
            val cleanJpeg = cleanStream.toByteArray()

            drawRedCrossOnCanvas(
                Canvas(scratch!!),
                RedCrossSpec(
                    xPx = crossXPx - safeLeft,
                    yPx = crossYPx - safeTop,
                    radiusPx = redCrossRadiusPx,
                    armPx = redCrossArmPx,
                ),
                srcW,
                srcH,
                targetW,
                targetH,
            )
            val annotatedStream = ByteArrayOutputStream(32 * 1024)
            scratch!!.compress(Bitmap.CompressFormat.JPEG, safeQuality, annotatedStream)
            val annotatedJpeg = annotatedStream.toByteArray()

            return cleanJpeg to annotatedJpeg
        } finally {
            scratch?.let {
                if (!it.isRecycled) it.recycle()
            }
        }
    }

    override fun close() {
        while (true) {
            val cur = refCount.get()
            if (cur <= 0) return
            if (refCount.compareAndSet(cur, cur - 1)) {
                if (cur == 1) {
                    synchronized(lock) {
                        if (!recycled) {
                            recycled = true
                            if (!bitmap.isRecycled) {
                                bitmap.recycle()
                            }
                        }
                    }
                }
                return
            }
        }
    }

    /**
     * Scales `redCross` from source bitmap pixel space (`[0, width) x [0, height)`) onto the
     * resized target canvas (`targetW x targetH`). Callers MUST build `RedCrossSpec` against
     * `frame.width x frame.height`, never against the already-downscaled `captureWidth x captureHeight`.
     */
    private fun drawRedCrossOnCanvas(
        canvas: Canvas,
        spec: RedCrossSpec,
        srcW: Int,
        srcH: Int,
        dstW: Int,
        dstH: Int,
    ) {
        if (srcW <= 0 || srcH <= 0) return
        val sx = dstW.toFloat() / srcW.toFloat()
        val sy = dstH.toFloat() / srcH.toFloat()
        val cx = (spec.xPx * sx).coerceIn(0f, (dstW - 1).toFloat())
        val cy = (spec.yPx * sy).coerceIn(0f, (dstH - 1).toFloat())
        // Draw tightened hollow ring (14px -> 10px scaled) + crosshair arms + solid 3px center red dot
        // directly in output JPEG pixel space so downsampling preserves exact target readability.
        val radius = (spec.radiusPx * 10f / 14f).coerceIn(8f, 18f)
        val arm = (spec.armPx * 10f / 14f).coerceIn(radius + 5f, 28f)
        val gap = (radius * 0.50f).coerceAtLeast(4.5f)

        val haloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.STROKE
            strokeWidth = 4.5f
        }
        val redPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(255, 59, 48)
            style = Paint.Style.STROKE
            strokeWidth = 2.4f
        }
        for (p in arrayOf(haloPaint, redPaint)) {
            canvas.drawCircle(cx, cy, radius, p)
            canvas.drawLine(cx - arm, cy, cx - gap, cy, p)
            canvas.drawLine(cx + gap, cy, cx + arm, cy, p)
            canvas.drawLine(cx, cy - arm, cx, cy - gap, p)
            canvas.drawLine(cx, cy + gap, cx, cy + arm, p)
        }
        val dotHaloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.WHITE
            style = Paint.Style.FILL
        }
        val dotRedPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = Color.rgb(255, 59, 48)
            style = Paint.Style.FILL
        }
        canvas.drawCircle(cx, cy, 3.8f, dotHaloPaint)
        canvas.drawCircle(cx, cy, 3f, dotRedPaint)
    }
}
