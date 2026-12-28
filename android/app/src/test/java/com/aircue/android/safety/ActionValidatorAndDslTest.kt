package com.aircue.android.safety

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ActionValidatorAndDslTest {

    @Test
    fun validatesCanonicalAndAndroidSpecificActions() {
        val validInputs = listOf(
            """{"kind":"click","x":0,"y":1000}""",
            """{"kind":"long_press","x":500,"y":500,"duration_ms":800}""",
            """{"kind":"click_element","id":2}""",
            """{"kind":"text","text":"你好 ☀️"}""",
            """{"kind":"key","keys":["enter"]}""",
            """{"kind":"key","keys":["CTRL","A"]}""",
            """{"kind":"key","keys":["CTRL","Z"]}""",
            """{"kind":"key","keys":["SHIFT","TAB"]}""",
            """{"kind":"global_action","action":"back"}""",
            """{"kind":"global_action","action":"home"}""",
            """{"kind":"global_action","action":"recents"}""",
            """{"kind":"global_action","action":"quick_settings"}""",
            """{"kind":"drag","from":{"x":1,"y":2},"to":{"x":500,"y":999}}""",
            """{"kind":"stroke","points":[{"x":10,"y":20},{"x":300,"y":400}],"duration_ms":500,"hold_end_ms":40}""",
            """{"kind":"annotate","x":120,"y":240,"w":180,"h":60,"shape":"box","label":"点击这里"}""",
            """{"kind":"annotate","x":900,"y":900,"w":100,"h":100,"shape":"box"}""",
            """{"kind":"clear_annotations"}""",
            """{"kind":"release"}""",
            """{"kind":"done","summary":"Finished","completion":"verified","evidence":"Saved"}""",
            """{"kind":"ask","question":"Which folder?","decision_required":true}""",
        )
        for (raw in validInputs) {
            assertTrue("Expected valid: $raw", ActionValidator.validateJson(raw) is ValidationResult.Valid)
        }
    }

    @Test
    fun rejectsUntrustedFieldsClipboardChordsLockScreenAndUriSchemes() {
        val rejected = listOf(
            // Untrusted self-approval fields
            """{"kind":"click","x":50,"y":50,"confirmed":true}""",
            """{"kind":"click","x":50,"y":50,"userConfirmed":true}""",
            """{"kind":"click","x":50,"y":50,"risk":"low"}""",
            """{"kind":"click","x":50,"y":50,"strict":false}""",
            // Clipboard / close / OS chords removed from whitelist
            """{"kind":"key","keys":["CTRL","C"]}""",
            """{"kind":"key","keys":["CTRL","X"]}""",
            """{"kind":"key","keys":["CTRL","V"]}""",
            """{"kind":"key","keys":["CTRL","W"]}""",
            """{"kind":"key","keys":["CTRL","Q"]}""",
            """{"kind":"key","keys":["CMD","W"]}""",
            """{"kind":"key","keys":["CMD","Q"]}""",
            """{"kind":"key","keys":["CMD","ALT","ESC"]}""",
            """{"kind":"key","keys":["CTRL","CTRL","A"]}""",
            // LOCK_SCREEN forbidden in global_action
            """{"kind":"global_action","action":"lock_screen"}""",
            // Bad bounds & float coords in strict mode
            """{"kind":"click","x":50.3,"y":50}""",
            """{"kind":"click","x":50,"y":1001}""",
            """{"kind":"long_press","x":50,"y":50,"duration_ms":399}""",
            """{"kind":"long_press","x":50,"y":50,"duration_ms":2501}""",
            """{"kind":"stroke","points":[{"x":10,"y":10},{"x":10,"y":10}]}""",
            // Duplicate keys including \uXXXX escape
            """{"kind":"click","x":10,"\u0078":90,"y":50}""",
            // URI scheme / traversal in Activate & Close
            """{"kind":"activate","app":"intent://evil#Intent;end"}""",
            """{"kind":"activate","app":"file:///tmp"}""",
            """{"kind":"close","close_target":"window","app":"../etc/passwd"}""",
            """{"kind":"close","close_target":"all"}""",
            // Secrets & control chars
            """{"kind":"text","text":"sk-proj-secret123456"}""",
            """{"kind":"text","text":"hi\nreturn"}""",
            """{"kind":"annotate","x":10,"y":10,"label":"sk-1234567890abcdef"}""",
            // Annotate bounds must satisfy x + w <= 1000 and y + h <= 1000 (matching DrawingDslParser)
            """{"kind":"annotate","x":1000,"y":10,"w":100,"h":10}""",
            """{"kind":"annotate","x":950,"y":10,"w":51,"h":10}""",
            """{"kind":"annotate","x":10,"y":950,"w":10,"h":51}""",
            """{"kind":"wait","ms":10001}""",
        )
        for (raw in rejected) {
            assertTrue("Expected invalid: $raw", ActionValidator.validateJson(raw) is ValidationResult.Invalid)
        }
    }

    @Test
    fun repairsOnlyUnambiguousCompatibleCallsAndParsesShellForHardBlock() {
        val repaired = listOf(
            """{"kind":"click","x":50.0,"y":"50","count":null,"reason":"定位"}""",
            """{"action":"type_text","text":"hello","id":null}""",
            """{"kind":"key","key":"ENTER"}""",
            """{"kind":"click","x":623,,"y":498}""",
            """{"kind":"click","to":{"x":809,"y":257}}""",
            """{"kind":"click","point":[693,249]}""",
            """{"kind":"tap","x":100,"y":200}""",
            """{"kind":"double_click","x":100,"y":200}""",
            """{"kind":"run_bash","cmd":"ls -la","timeout_ms":1500}""",
        )
        for (raw in repaired) {
            val res = ActionValidator.validateJson(raw) as ValidationResult.Valid
            assertTrue("Expected repaired=true for $raw", res.repaired)
        }
        val keyRes = ActionValidator.validateJson("""{"kind":"key","key":"ENTER"}""") as ValidationResult.Valid
        assertEquals(Action.Key(listOf("RETURN")), keyRes.action)
        val shellRes = ActionValidator.validateJson("""{"kind":"bash","command":"echo hi","timeout_ms":1500}""") as ValidationResult.Valid
        assertEquals(Action.Shell("echo hi", timeoutS = 2, cwd = null), shellRes.action)

        assertNull(ActionValidator.normalizeKeys(listOf("CTRL", "V")))
        assertNotNull(ActionValidator.normalizeKeys(listOf("CTRL", "A")))
    }

    @Test
    fun drawingDslParserParityAndRejections() {
        val dsl = """
            speak 正在为您标注
            move 250,300 1200
            move +40,-20
            long_press 700 400,500
            scroll -300,50 at 500,500
            scroll-150
            sleep450
            global_action back
            line #ff00aa 4 @500 100,200 400,500
            polyline blue 3 10,20 30,40 50,60
            rectangle green 2 100,200 300,400
            circle orange 3 500,500 80
            arc cyan 2 500,500,80,0,180
            arrow red 3 100,100 300,300
            text1 white 14 200,300:点击这里
            clearAnnotations
        """.trimIndent()
        val parsed = DrawingDslParser.parse(dsl) as DslParseResult.Success
        assertEquals(16, parsed.commands.size)
        assertTrue(parsed.commands[0] is DslCommand.SpeechCmd)
        assertEquals(Action.LongPress(400, 500, 700), (parsed.commands[3] as DslCommand.ActionCmd).action)
        assertEquals(Action.GlobalAction(GlobalActionType.BACK), (parsed.commands[7] as DslCommand.ActionCmd).action)
        assertTrue((parsed.commands[14] as DslCommand.DrawingCmd).primitive is DrawingPrimitive.Text1)

        val badInputs = listOf(
            "line red 100,200 300,400:nope",
            "circle blue 500,500 80:nope",
            "move 1001,200",
            "arc red 500,500,50,0,720",
            "line #12345 100,200 300,400",
            "text1 red 100,200:sk-proj-secret123456",
            "speak sk-1234567890abcdef",
            "text1 red 100,200:ok\u202Ebad",
            "key CTRL+V",
            "global_action lock_screen",
            """{"kind":"annotate","shape":"rectangle","x":10,"\u0078":900,"y":10,"w":50,"h":50}""",
        )
        for (bad in badInputs) {
            assertTrue("Expected failure for: $bad", DrawingDslParser.parse(bad) is DslParseResult.Failure)
        }
    }

    @Test
    fun validateModelJsonHandlesRealModelImagePixelPayloadsAndKeepsSecurityStrict() {
        val geom = ScreenGeometry(
            captureWidth = 574,
            captureHeight = 1274,
            sourceWidth = 1220,
            sourceHeight = 2712,
            screenWidth = 1220,
            screenHeight = 2712,
            contentRect = IntRect(0, 0, 1220, 2712),
            rotation = 0,
            geometryEpoch = 1L,
        )
        val normFn: (Action) -> Action? = { raw ->
            CoordinateMapper.normalizeModelAction(raw, CoordinateMode.IMAGE_PIXELS, geom).getOrNull()
        }

        val clickRes = ActionValidator.validateModelJson(
            """{"kind":"click","x":287,"y":637,"summary":"点击屏幕正中间","completion":"verified"}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(501, 500), clickRes.action)

        val clickMetaRes = ActionValidator.validateModelJson(
            """{"kind":"click","x":287,"y":637,"intent":"打开设置","thought":"居中","target":"设置","site_status":"matched","count":null,"button":null}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(501, 500), clickMetaRes.action)

        val scrollSwipeRes = ActionValidator.validateModelJson(
            """{"kind":"scroll","from":{"x":287,"y":800},"to":{"x":287,"y":400},"summary":"向下滑动屏幕"}""",
            normFn,
        ) as ValidationResult.Valid
        assertTrue(scrollSwipeRes.action is Action.Drag)
        val drag = scrollSwipeRes.action as Action.Drag
        assertEquals(501, drag.from.x)
        assertEquals(501, drag.to.x)
        assertTrue("Swipe up (content down) expects to.y < from.y", drag.to.y < drag.from.y)
        assertEquals(300, drag.durationMs)

        val activateRes = ActionValidator.validateModelJson(
            """{"kind":"activate","app":"微信","summary":"打开微信"}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Activate("微信"), activateRes.action)

        // Security invariants remain strict
        val rejected = listOf(
            """{"kind":"click","x":287,"y":637,"confirmed":true}""",
            """{"kind":"click","x":287,"y":637,"userConfirmed":true}""",
            """{"kind":"click","x":287,"y":637,"risk":"low"}""",
            """{"kind":"click","x":9999,"y":637}""",
            """{"kind":"click","x":287,"\u0078":1,"y":637}""",
            """{"kind":"scroll","from":{"x":287,"y":800},"to":{"x":287,"y":400},"dy":-300}""",
            """{"kind":"scroll","from":{"x":287,"y":1500},"to":{"x":287,"y":400}}""",
        )
        for (raw in rejected) {
            assertTrue("Expected invalid: $raw", ActionValidator.validateModelJson(raw, normFn) is ValidationResult.Invalid)
        }
    }
}
