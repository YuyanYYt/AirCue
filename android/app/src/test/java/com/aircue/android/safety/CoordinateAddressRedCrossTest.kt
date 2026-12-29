package com.aircue.android.safety

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CoordinateAddressRedCrossTest {

    @Test
    fun cptMapAnd14PxAlignmentMatchRustSemantics() {
        assertEquals(-720.0, CoordinateMapper.cptMap(500, -1440.0, 1440.0), 1e-9)
        assertEquals(499.0, CoordinateMapper.cptMap(1000, 100.0, 400.0), 1e-9)
        assertTrue(CoordinateMapper.cptMap(1001, 0.0, 640.0).isNaN())
        assertTrue(CoordinateMapper.cptMap(-1, 0.0, 640.0).isNaN())
        assertTrue(CoordinateMapper.cptMap(500, 0.0, 0.5).isNaN())

        val (w, h) = CoordinateMapper.scaledDimensions(1080, 2400, maxEdge = 1280, alignment = 14)
        assertEquals(0, w % 14)
        assertEquals(0, h % 14)
        assertTrue(maxOf(w, h) <= 1280)

        // Aspect-ratio optimization matching macOS DesktopCapture.dimensions (<1.2% AR error)
        val cases = listOf(
            Triple(1080, 2340, 1120),
            Triple(1080, 2400, 1280),
            Triple(1220, 2712, 1280),
            Triple(1920, 1080, 1280),
            Triple(1000, 500, 1280),
        )
        for ((sw, sh, maxEdge) in cases) {
            val (tw, th) = CoordinateMapper.scaledDimensions(sw, sh, maxEdge = maxEdge, alignment = 14)
            assertEquals(0, tw % 14)
            assertEquals(0, th % 14)
            assertTrue(maxOf(tw, th) <= maxEdge)
            assertTrue("Must not upscale $sw x $sh -> $tw x $th", tw <= sw && th <= sh)
            val err = kotlin.math.abs((tw.toDouble() / th.toDouble()) / (sw.toDouble() / sh.toDouble()) - 1.0)
            assertTrue("AR error too large for ${sw}x$sh@$maxEdge -> ${tw}x$th: $err", err < 0.012)
        }
        assertEquals(504 to 1092, CoordinateMapper.scaledDimensions(1080, 2340, maxEdge = 1120, alignment = 14))
        assertEquals(980 to 490, CoordinateMapper.scaledDimensions(1000, 500, maxEdge = 1280, alignment = 14))

        // toPhysicalPoint rounds to nearest pixel instead of flooring.
        val tinyGeo = ScreenGeometry(
            captureWidth = 100,
            captureHeight = 100,
            sourceWidth = 100,
            sourceHeight = 100,
            screenWidth = 100,
            screenHeight = 100,
            contentRect = IntRect(0, 0, 100, 100),
            rotation = 0,
            geometryEpoch = 1L,
        )
        // 100 * 509 / 1000 = 50.9 -> roundToInt() = 51 (floor would yield 50)
        assertEquals(PhysicalPoint(51, 50), CoordinateMapper.toPhysicalPoint(509, 504, tinyGeo))
    }

    @Test
    fun contentRectRotationAndGeometryEpochFailClosed() {
        // Split-screen / single-app capture covering bottom half of 1080x2400 screen.
        val splitGeo = ScreenGeometry(
            captureWidth = 574,
            captureHeight = 644,
            sourceWidth = 1080,
            sourceHeight = 1200,
            screenWidth = 1080,
            screenHeight = 2400,
            contentRect = IntRect(0, 1200, 1080, 2400),
            rotation = 0,
            geometryEpoch = 7L,
        )
        val pt = CoordinateMapper.toPhysicalPoint(500, 500, splitGeo, expectedGeometryEpoch = 7L)
        assertEquals(PhysicalPoint(540, 1800), pt)

        // Stale geometryEpoch MUST fail closed (null).
        assertNull(CoordinateMapper.toPhysicalPoint(500, 500, splitGeo, expectedGeometryEpoch = 6L))

        // Invalid contentRect outside physical screen MUST fail closed.
        val badGeo = splitGeo.copy(contentRect = IntRect(0, 1200, 1200, 2400))
        assertNull(CoordinateMapper.toPhysicalPoint(500, 500, badGeo))

        // Round-trip physicalToUnit within contentRect.
        val unit = CoordinateMapper.physicalToUnit(PhysicalPoint(540, 1800), splitGeo)
        assertNotNull(unit)
        assertTrue(kotlin.math.abs(unit!!.x - 500) <= 2)
        assertTrue(kotlin.math.abs(unit.y - 500) <= 2)
        // Point outside contentRect returns null.
        assertNull(CoordinateMapper.physicalToUnit(PhysicalPoint(540, 100), splitGeo))

        // IMAGE_PIXELS normalization bounds check.
        val normOk = CoordinateMapper.normalizeModelAction(
            Action.Click(287, 322),
            CoordinateMode.IMAGE_PIXELS,
            splitGeo,
        ).getOrThrow() as Action.Click
        assertTrue(normOk.x in 498..502 && normOk.y in 498..502)

        // Slight edge overshoot (px == captureWidth, within +40px tolerance) clamps safely to 1000.
        val edgeClamped = CoordinateMapper.normalizeModelAction(
            Action.Click(574, 10),
            CoordinateMode.IMAGE_PIXELS,
            splitGeo,
        ).getOrThrow() as Action.Click
        assertEquals(1000, edgeClamped.x)

        // Far out-of-bounds pixels (> captureWidth + 40) still fail closed.
        assertTrue(
            CoordinateMapper.normalizeModelAction(
                Action.Click(615, 10),
                CoordinateMode.IMAGE_PIXELS,
                splitGeo,
            ).isFailure,
        )

        // NORMALIZED_1000 fallback: coordinates > 1000 that fit within captureWidth+40 x captureHeight+40 convert as pixels.
        val tallGeo = ScreenGeometry(
            captureWidth = 574,
            captureHeight = 1274,
            sourceWidth = 1080,
            sourceHeight = 2400,
            screenWidth = 1080,
            screenHeight = 2400,
            contentRect = IntRect(0, 0, 1080, 2400),
            rotation = 0,
            geometryEpoch = 1L,
        )
        val fallbackClick = CoordinateMapper.normalizeModelAction(
            Action.Click(287, 1150),
            CoordinateMode.NORMALIZED_1000,
            tallGeo,
        ).getOrThrow() as Action.Click
        assertEquals(501, fallbackClick.x)
        assertEquals(903, fallbackClick.y)

        val fallbackDrag = CoordinateMapper.normalizeModelAction(
            Action.Drag(ActionPoint(287, 1150), ActionPoint(287, 200)),
            CoordinateMode.NORMALIZED_1000,
            tallGeo,
        ).getOrThrow() as Action.Drag
        assertEquals(501, fallbackDrag.from.x)
        assertEquals(903, fallbackDrag.from.y)
        assertEquals(501, fallbackDrag.to.x)
        assertEquals(157, fallbackDrag.to.y)

        // Out-of-capture coordinates in NORMALIZED_1000 mode stay untouched so ActionValidator rejects them.
        val untouched = CoordinateMapper.normalizeModelAction(
            Action.Click(1200, 500),
            CoordinateMode.NORMALIZED_1000,
            tallGeo,
        ).getOrThrow() as Action.Click
        assertEquals(1200, untouched.x)

        // Slight 1001..1050 overshoots and captureWidth+tolerance edge overshoots in NORMALIZED_1000 mode stay untouched.
        val wideGeo = ScreenGeometry(
            captureWidth = 1280,
            captureHeight = 720,
            sourceWidth = 1920,
            sourceHeight = 1080,
            screenWidth = 1920,
            screenHeight = 1080,
            contentRect = IntRect(0, 0, 1920, 1080),
            rotation = 0,
            geometryEpoch = 1L,
        )
        val slightOvershoot = CoordinateMapper.normalizeModelAction(
            Action.Click(1020, 500),
            CoordinateMode.NORMALIZED_1000,
            wideGeo,
        ).getOrThrow() as Action.Click
        assertEquals(1020, slightOvershoot.x)

        val beyondCapture = CoordinateMapper.normalizeModelAction(
            Action.Click(1290, 500),
            CoordinateMode.NORMALIZED_1000,
            wideGeo,
        ).getOrThrow() as Action.Click
        assertEquals(1290, beyondCapture.x)

        val slightAnnotate = CoordinateMapper.normalizeModelAction(
            Action.Annotate(x = 900, y = 10, w = 120, h = 50),
            CoordinateMode.NORMALIZED_1000,
            wideGeo,
        ).getOrThrow() as Action.Annotate
        assertEquals(900, slightAnnotate.x)
        assertEquals(120, slightAnnotate.w)

        // Annotate IMAGE_PIXELS mode must fail closed on negative or oversized w/h (no silent coerceIn).
        assertTrue(
            CoordinateMapper.normalizeModelAction(
                Action.Annotate(x = 100, y = 100, w = -5, h = 50),
                CoordinateMode.IMAGE_PIXELS,
                wideGeo,
            ).isFailure
        )
        assertTrue(
            CoordinateMapper.normalizeModelAction(
                Action.Annotate(x = 100, y = 100, w = 1300, h = 50),
                CoordinateMode.IMAGE_PIXELS,
                wideGeo,
            ).isFailure
        )
        assertTrue(
            CoordinateMapper.normalizeModelAction(
                Action.Annotate(x = 100, y = 100, w = 50, h = 800),
                CoordinateMode.IMAGE_PIXELS,
                wideGeo,
            ).isFailure
        )
    }

    @Test
    fun addressBarGuardHandlesTrailingAutocompleteAndEmojiSurrogates() {
        assertTrue(AddressBarGuard.queryMatches("  openai\u200B ", "openai"))

        val stripped = AddressBarGuard.stripTrailingAutocompleteIfSafe(
            value = "git" + "hub.com",
            selectionStart = 3,
            selectionEnd = 10,
            expected = "git",
        )
        assertEquals("git", stripped)

        // BUG-019: trailing invisible edge chars (\u200B / \uFEFF) must be trimmed after slicing.
        assertEquals(
            "git",
            AddressBarGuard.stripTrailingAutocompleteIfSafe("git\u200Bhub.com", 4, 11, "git"),
        )
        assertEquals(
            "git",
            AddressBarGuard.stripTrailingAutocompleteIfSafe("git\uFEFFhub.com", 4, 11, "git"),
        )

        // Scheme expansion rejected.
        assertEquals(
            "scheme_prefix",
            AddressBarGuard.inspectTrailingAutocomplete("https://example.com", 11, 19, "example").reason,
        )
        // Case drift rejected.
        assertEquals(
            "case_diff",
            AddressBarGuard.inspectTrailingAutocomplete("GitHub.com", 6, 10, "github").reason,
        )
        // Mid-surrogate split inside 😀 MUST be rejected!
        val withEmoji = "a😀xyz" // indices: 'a'=0, high=1, low=2, 'x'=3, 'y'=4, 'z'=5
        val splitCheck = AddressBarGuard.inspectTrailingAutocomplete(withEmoji, 2, 6, "a")
        assertFalse(splitCheck.canStrip)
        assertEquals("split_boundary", splitCheck.reason)
        // Whole emoji prefix succeeds.
        assertEquals("a😀", AddressBarGuard.stripTrailingAutocompleteIfSafe(withEmoji, 3, 6, "a😀"))
    }

    @Test
    fun redCrossAnnotatorDrawsOntoCopyWithoutMutatingOriginal() {
        val w = 80
        val h = 80
        val bg = 0xFF202020.toInt()
        val original = IntArray(w * h) { bg }
        val spec = RedCrossAnnotator.buildSpec(500, 500, w, h)!!
        assertEquals(40, spec.xPx)
        assertEquals(40, spec.yPx)

        val annotated = RedCrossAnnotator.annotateArgbCopy(original, w, h, spec)
        // Original buffer MUST remain untouched.
        assertTrue(original.all { it == bg })
        // Center dot is bright red.
        assertEquals(RedCrossAnnotator.COLOR_RED_ARGB, annotated[40 * w + 40])
        // Crosshair arm pixel is bright red.
        assertEquals(RedCrossAnnotator.COLOR_RED_ARGB, annotated[40 * w + (40 + 20)])
        // Ring pixel at radius 14 is red.
        assertEquals(RedCrossAnnotator.COLOR_RED_ARGB, annotated[40 * w + (40 + 14)])
        // Far corner pixel untouched.
        assertEquals(bg, annotated[0])
        assertNotEquals(original[40 * w + 40], annotated[40 * w + 40])
    }
}
