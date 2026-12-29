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
            // Bad bounds in strict mode (finite floats are rounded in compat mode by council design)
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
    fun parsesStrictSchemaNullAndEmptyPlaceholdersFromSiwcResponses() {
        // Exact shape captured from Redmi K60 Ultra running gpt-6.1-terra via OpenAI SIWC Responses API.
        val dummyFields = """
            "action":"BACK","close_target":"window","completion":"verified","count":1,
            "decision_required":true,"duration_ms":0,"dx":0,"dy":0,"evidence":"",
            "from":{"x":0,"y":0},"hold_end_ms":0,"id":1,"intent":"打开设置",
            "keys":[],"ms":0,"points":[{"x":0,"y":0},{"x":0,"y":0}],
            "question":"","remaining":"","smooth":true,"summary":"","target":"","text":"","to":{"x":0,"y":0}
        """.trimIndent()
        val actJson = """{"kind":"activate","app":"设置","x":0,"y":0,$dummyFields}"""
        val actRes = ActionValidator.validateJson(actJson)
        assertTrue(actRes is ValidationResult.Valid)
        assertEquals(Action.Activate("设置"), (actRes as ValidationResult.Valid).action)

        val clickJson = """{"kind":"click","app":"","x":512,"y":380,$dummyFields}"""
        val clickRes = ActionValidator.validateJson(clickJson)
        assertTrue(clickRes is ValidationResult.Valid)
        assertEquals(Action.Click(x = 512, y = 380), (clickRes as ValidationResult.Valid).action)

        val doneJson = """{"kind":"done","app":"","completion":"verified","evidence":"已打开","summary":"已完成","text":"","x":0,"y":0,"action":"BACK","close_target":"window","count":1,"decision_required":false,"duration_ms":0,"dx":0,"dy":0,"from":{"x":0,"y":0},"hold_end_ms":0,"id":1,"intent":"完成","keys":[],"ms":0,"points":[{"x":0,"y":0},{"x":0,"y":0}],"question":"","remaining":"","smooth":true,"target":"","to":{"x":0,"y":0}}"""
        val doneRes = ActionValidator.validateJson(doneJson)
        assertTrue(doneRes is ValidationResult.Valid)
        assertEquals(Action.Done(summary = "已完成", completion = "verified", evidence = "已打开"), (doneRes as ValidationResult.Valid).action)

        // Security invariants remain strict: untrusted keys and cross-kind shell payloads are ALWAYS rejected.
        assertTrue(ActionValidator.validateJson("""{"kind":"click","x":10,"y":10,"confirmed":null}""") is ValidationResult.Invalid)
        assertTrue(ActionValidator.validateJson("""{"kind":"click","x":10,"y":10,"command":"ls"}""") is ValidationResult.Invalid)
        val askRes = ActionValidator.validateJson("""{"kind":"ask","question":"确认?","decision_required":true}""")
        assertTrue(askRes is ValidationResult.Valid)
        assertEquals(true, ((askRes as ValidationResult.Valid).action as Action.Ask).decisionRequired)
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
        assertTrue(scrollSwipeRes.action is Action.Scroll)
        val scroll = scrollSwipeRes.action as Action.Scroll
        assertEquals(501, scroll.x)
        assertEquals(628, scroll.y)
        assertEquals(0, scroll.dx)
        assertTrue("Swipe up (content down) expects dy < 0", scroll.dy < 0)

        val activateRes = ActionValidator.validateModelJson(
            """{"kind":"activate","app":"微信","summary":"打开微信"}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Activate("微信"), activateRes.action)

        // Float coords, 4-element bbox, id+x,y cleanup, multiline done/ask folding, edge clamp
        val floatRes = ActionValidator.validateModelJson(
            """{"kind":"click","x":287.4,"y":637.6}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(501, 501), floatRes.action)

        val bboxRes = ActionValidator.validateModelJson(
            """{"kind":"click","bbox":[200,600,374,674]}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(501, 500), bboxRes.action)

        val idAndXyRes = ActionValidator.validateModelJson(
            """{"kind":"click","id":5,"x":287,"y":637}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(501, 500), idAndXyRes.action)

        val doneMultiline = ActionValidator.validateModelJson(
            """{"kind":"done","summary":"已完成\n已打开设置"}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals("已完成 已打开设置", (doneMultiline.action as Action.Done).summary)

        val edgeClamp = ActionValidator.validateModelJson(
            """{"kind":"click","x":574,"y":1275}""",
            normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(1000, 1000), edgeClamp.action)

        val multiLineText = ActionValidator.validateModelJson(
            """{"kind":"text","text":"第一行\n第二行"}""",
            allowMultilineText = true,
            normalizer = normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Text("第一行\n第二行"), multiLineText.action)

        // Single-line Action.Text trims edge line breaks and folds internal breaks to space (R3-N04 / R4-SECRET-STRIP)
        val singleLineText = ActionValidator.validateModelJson(
            """{"kind":"text","text":"咖啡\n"}""",
            allowMultilineText = false,
            normalizer = normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Text("咖啡"), singleLineText.action)

        val internalBreakText = ActionValidator.validateModelJson(
            """{"kind":"text","text":"hello\nworld"}""",
            allowMultilineText = false,
            normalizer = normFn,
        ) as ValidationResult.Valid
        assertEquals(Action.Text("hello world"), internalBreakText.action)

        // Doubao packed string coordinates {"x":"842 935"} unpacked cleanly when y is omitted (R3-LIVE-DOUBAO)
        val unitNorm: (Action) -> Action? = { it }
        val doubaoSpace = ActionValidator.validateModelJson(
            """{"kind":"click","x":"842 935","target":"诊断"}""",
            unitNorm,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(842, 935), doubaoSpace.action)

        val doubaoComma = ActionValidator.validateModelJson(
            """{"kind":"click","x":"810, 501"}""",
            unitNorm,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(810, 501), doubaoComma.action)

        // Qwen-style array coordinates {"x":[px,py]} and bbox {"x":[x1,y1,x2,y2]} when y is omitted
        val qwenPair = ActionValidator.validateModelJson(
            """{"kind":"click","x":[320,640]}""",
            unitNorm,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(320, 640), qwenPair.action)

        val qwenBbox = ActionValidator.validateModelJson(
            """{"kind":"click","x":[200,600,400,680]}""",
            unitNorm,
        ) as ValidationResult.Valid
        assertEquals(Action.Click(300, 640), qwenBbox.action)

        // Security invariants remain strict (including malformed packed coords & bbox overflow)
        val rejected = listOf(
            """{"kind":"click","x":287,"y":637,"confirmed":true}""",
            """{"kind":"click","x":287,"y":637,"userConfirmed":true}""",
            """{"kind":"click","x":287,"y":637,"risk":"low"}""",
            """{"kind":"click","x":9999,"y":637}""",
            """{"kind":"click","x":"842 935","y":100}""",
            """{"kind":"click","x":[320,640],"y":100}""",
            """{"kind":"click","x":[100,200,300]}""",
            """{"kind":"click","x":[400,600,200,700]}""",
            """{"kind":"click","x":"842 935 111"}""",
            """{"kind":"click","x":"1200 935"}""",
            """{"kind":"click","x":"842 935","point":[100,200]}""",
            """{"kind":"click","bbox":[2000000000,0,2000000010,10]}""",
            """{"kind":"click","bbox":[-50,0,100,100]}""",
            """{"kind":"click","bbox":[0,0,100001,100]}""",
            """{"kind":"text","text":"a\nsk-1234567890abcdef"}""",
            """{"kind":"text","text":"sk-\n1234567890abcdef"}""",
            """{"kind":"text","text":"sk-\u000B1234567890abcdef"}""",
            """{"kind":"done","summary":"sk-\n1234567890abcdef"}""",
            """{"kind":"ask","question":"sk-\u000C1234567890abcdef"}""",
            """{"kind":"text","text":"hello\u0000world"}""",
            """{"kind":"text","text":"hello\u202Eworld"}""",
            """{"kind":"click","x":287,"\u0078":1,"y":637}""",
            """{"kind":"scroll","from":{"x":287,"y":800},"to":{"x":287,"y":400},"dy":-300}""",
            """{"kind":"scroll","from":{"x":287,"y":1500},"to":{"x":287,"y":400}}""",
        )
        for (raw in rejected) {
            assertTrue("Expected invalid: $raw", ActionValidator.validateModelJson(raw, normFn) is ValidationResult.Invalid)
        }
        // Split secrets MUST also be rejected when allowMultilineText == true.
        assertTrue(
            ActionValidator.validateModelJson(
                """{"kind":"text","text":"sk-\n1234567890abcdef"}""",
                normalizer = normFn,
                allowMultilineText = true,
            ) is ValidationResult.Invalid
        )
        // Empty `kind` must fall through to `action` cleanly when preserving scroll semantics.
        val emptyKindScroll = ActionValidator.validateModelJson(
            """{"kind":"","action":"scroll","from":{"x":287,"y":800},"to":{"x":287,"y":400}}""",
            normFn,
        ) as ValidationResult.Valid
        assertTrue(emptyKindScroll.action is Action.Scroll)
    }

    @Test
    fun normalizesTouchRightClickToLongPressRejectsMiddleAndDoubleRightAndRemovesButtonFromSchema() {
        val rightClick = ActionValidator.validateJson("""{"kind":"right_click","x":120,"y":240}""") as ValidationResult.Valid
        assertTrue(rightClick.repaired)
        assertEquals(Action.LongPress(120, 240, 600), rightClick.action)

        val strictRight = ActionValidator.validateJson("""{"kind":"click","x":120,"y":240,"button":"right","count":1}""") as ValidationResult.Valid
        assertTrue(strictRight.repaired)
        assertEquals(Action.LongPress(120, 240, 600), strictRight.action)

        val modelRight = ActionValidator.validateModelJson("""{"kind":"click","x":120,"y":240,"button":"right"}""", { it }) as ValidationResult.Valid
        assertTrue(modelRight.repaired)
        assertEquals(Action.LongPress(120, 240, 600), modelRight.action)

        assertTrue(ActionValidator.validateJson("""{"kind":"middle_click","x":10,"y":20}""") is ValidationResult.Invalid)
        assertTrue(ActionValidator.validateJson("""{"kind":"click","x":10,"y":20,"button":"middle"}""") is ValidationResult.Invalid)
        assertTrue(ActionValidator.validateJson("""{"kind":"click","x":10,"y":20,"button":"right","count":2}""") is ValidationResult.Invalid)

        val toolsJson = com.aircue.android.model.ModelPromptBuilder.deterministicToolsString(
            apiProtocol = com.aircue.android.model.ApiProtocol.CHAT,
            guideMode = false,
            withElements = true,
            siteEvidence = false,
            coordinateMode = CoordinateMode.NORMALIZED_1000,
        )
        assertTrue("button field must be removed from Android operate schema", !toolsJson.contains("\"button\""))
        assertTrue("long_press hint must mention context menu", toolsJson.contains("上下文菜单请使用 long_press"))

        // ADV-C17-05: Action.Stroke allows only button == "left"
        assertTrue(
            ActionValidator.validate(Action.Stroke(listOf(ActionPoint(10, 10), ActionPoint(200, 200)), button = "left")) is ValidationResult.Valid
        )
        assertTrue(
            ActionValidator.validate(Action.Stroke(listOf(ActionPoint(10, 10), ActionPoint(200, 200)), button = "right")) is ValidationResult.Invalid
        )
        assertTrue(
            ActionValidator.validate(Action.Stroke(listOf(ActionPoint(10, 10), ActionPoint(200, 200)), button = "middle")) is ValidationResult.Invalid
        )

        val rectCompat = ActionValidator.validateJson("""{"kind":"annotate","x":10,"y":20,"w":100,"h":50,"shape":"rect"}""") as ValidationResult.Valid
        assertEquals("rectangle", (rectCompat.action as Action.Annotate).shape)
    }
}
