package com.aircue.android.model

import com.aircue.android.safety.Action
import com.aircue.android.safety.GlobalActionType
import com.aircue.android.safety.IntRect
import com.aircue.android.safety.ScreenNode
import com.aircue.android.safety.WindowSnapshot
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.concurrent.atomic.AtomicLong

class LocalActionPlannerTest {

    private fun node(
        id: Int,
        text: String,
        clickable: Boolean = true,
        editable: Boolean = false,
        focused: Boolean = false,
        isPassword: Boolean = false
    ) = ScreenNode(
        id = id,
        className = if (editable) "android.widget.EditText" else "android.widget.Button",
        text = text,
        contentDescription = "",
        viewId = "id_$id",
        bounds = IntRect(10, 10, 200, 100),
        clickable = clickable,
        editable = editable,
        scrollable = false,
        focused = focused,
        isPassword = isPassword
    )

    private fun snapshot(
        pkg: String = "com.example.app",
        sig: String = "win_1",
        nodes: List<ScreenNode> = emptyList(),
        isSecure: Boolean = false
    ) = WindowSnapshot(
        packageName = pkg,
        activityName = ".MainActivity",
        className = "MainActivity",
        title = "示例",
        windowId = 1,
        nodes = nodes,
        truncatedByBudget = false,
        timestampNanos = 1000L,
        signature = sig,
        isSecureWindow = isSecure
    )

    @Test
    fun matchesGlobalActionsAndDeviceControls() {
        val planner = LocalActionPlanner()
        val back = planner.plan("返回", null, epoch = 1)
        assertEquals(Action.GlobalAction(GlobalActionType.BACK), (back as LocalPlanResult.ActionProposal).action)

        val home = planner.plan("回到桌面", null, epoch = 1)
        assertEquals(Action.GlobalAction(GlobalActionType.HOME), (home as LocalPlanResult.ActionProposal).action)

        val vol = planner.plan("调大音量", null, epoch = 1)
        assertEquals(DeviceControlType.VOLUME_UP, (vol as LocalPlanResult.DeviceControl).type)

        assertEquals(DeviceControlType.VOLUME_MUTE, (planner.plan("静音", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.VOLUME_UNMUTE, (planner.plan("取消静音", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.VOLUME_UNMUTE, (planner.plan("解除静音", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.VOLUME_UNMUTE, (planner.plan("恢复声音", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PLAY, (planner.plan("播放", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PLAY, (planner.plan("继续播放", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PLAY, (planner.plan("恢复播放", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PAUSE, (planner.plan("暂停", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PAUSE, (planner.plan("暂停播放", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PLAY_PAUSE, (planner.plan("播放暂停", null, 1) as LocalPlanResult.DeviceControl).type)
        assertEquals(DeviceControlType.MEDIA_PLAY_PAUSE, (planner.plan("切换播放", null, 1) as LocalPlanResult.DeviceControl).type)
    }

    @Test
    fun matchesOpenAppAndRejectsCompoundOrAmbiguous() {
        val planner = LocalActionPlanner()
        val apps = listOf(
            InstalledAppInfo("com.android.settings", "设置", listOf("settings")),
            InstalledAppInfo("com.example.a", "助手"),
            InstalledAppInfo("com.example.b", "助手")
        )
        val open = planner.plan("打开设置", null, epoch = 1, installedApps = apps)
        assertEquals(Action.Activate("com.android.settings"), (open as LocalPlanResult.ActionProposal).action)
        assertNull(planner.plan("打开助手", null, epoch = 1, installedApps = apps))
        assertNull(planner.plan("打开设置然后点击蓝牙", null, epoch = 1, installedApps = apps))
    }

    @Test
    fun continuationScrollExpiresAfter15sOrWindowOrEpochChange() {
        val now = AtomicLong(1_000_000_000L)
        val planner = LocalActionPlanner(nanoClock = { now.get() }, continuationTtlMs = 15_000L)
        val s1 = snapshot(pkg = "com.feed", sig = "list_1")

        val first = planner.plan("往下滑", s1, epoch = 10) as LocalPlanResult.ActionProposal
        assertEquals(Action.Scroll(500, 500, 0, -LocalActionPlanner.DEFAULT_SCROLL_DELTA), first.action)

        // Planning alone MUST NOT prime continuation until recordScrollExecuted is called after dispatch succeeds!
        assertNull(planner.plan("再滚一下", s1, epoch = 10))
        planner.recordScrollExecuted(first.action as Action.Scroll, s1, epoch = 10)

        // Same window, same epoch, +10s -> allowed.
        now.addAndGet(10_000_000_000L)
        val second = planner.plan("再滚一下", s1, epoch = 10) as LocalPlanResult.ActionProposal
        assertEquals(first.action, second.action)
        planner.recordScrollExecuted(second.action as Action.Scroll, s1, epoch = 10)

        // Bare "继续" alone must NOT trigger continuation scrolling.
        assertNull(planner.plan("继续", s1, epoch = 10))

        // Different window signature -> rejected.
        assertNull(planner.plan("再翻一页", snapshot(pkg = "com.feed", sig = "list_2"), epoch = 10))

        // Re-prime and test epoch change invalidation.
        val up = planner.plan("往上滑", s1, epoch = 10) as LocalPlanResult.ActionProposal
        planner.recordScrollExecuted(up.action as Action.Scroll, s1, epoch = 10)
        assertNull(planner.plan("再滑一下", s1, epoch = 11))

        // Re-prime and test TTL expiry (>15s).
        val down = planner.plan("往下滚", s1, epoch = 12) as LocalPlanResult.ActionProposal
        planner.recordScrollExecuted(down.action as Action.Scroll, s1, epoch = 12)
        now.addAndGet(16_000_000_000L)
        assertNull(planner.plan("继续滑", s1, epoch = 12))

        // Re-prime and test explicit resetContinuation().
        val down2 = planner.plan("往下滚", s1, epoch = 13) as LocalPlanResult.ActionProposal
        planner.recordScrollExecuted(down2.action as Action.Scroll, s1, epoch = 13)
        planner.resetContinuation()
        assertNull(planner.plan("再滚一下", s1, epoch = 13))
    }

    @Test
    fun dictationRespectsPasswordAndSecureWindowAndQuotes() {
        val planner = LocalActionPlanner()
        val editableSnap = snapshot(nodes = listOf(node(1, "", clickable = true, editable = true, focused = true)))
        val res = planner.plan("原样输入「你好世界」", editableSnap, epoch = 1)
        assertEquals(Action.Text("你好世界"), (res as LocalPlanResult.ActionProposal).action)

        val pwSnap = snapshot(nodes = listOf(node(1, "", editable = true, focused = true, isPassword = true)))
        assertNull(planner.plan("原样输入 hello", pwSnap, epoch = 1))

        val secureSnap = snapshot(nodes = listOf(node(1, "", editable = true, focused = true)), isSecure = true)
        assertNull(planner.plan("原样输入 hello", secureSnap, epoch = 1))

        // Secret literal must never be fast-pathed.
        assertNull(planner.plan("原样输入 sk-secret1234567890", editableSnap, epoch = 1))
    }

    @Test
    fun namedControlSupportsExactEllipsisAndCountBadgeAndRejectsAmbiguityOrOrdinals() {
        val planner = LocalActionPlanner()
        val snap = snapshot(
            nodes = listOf(
                node(1, "收件箱 (182)"),
                node(2, "保存…"),
                node(3, "确定"),
                node(4, "确定")
            )
        )
        assertEquals(Action.ClickElement(1), (planner.plan("点击收件箱", snap, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.ClickElement(2), (planner.plan("点保存", snap, 1) as LocalPlanResult.ActionProposal).action)
        assertNull("ambiguous duplicate buttons must fall back to L1", planner.plan("点击确定", snap, 1))
        assertNull("ordinal rank must fall back to L1", planner.plan("点击第一个按钮", snap, 1))
        assertNull("section qualifier must fall back to L1", planner.plan("点击谷歌下面的收件箱", snap, 1))
        assertTrue(planner.plan("点击不存在", snap, 1) == null)
    }

    @Test
    fun stripsTrailingParticlesExpandsBackAndShortScrollWithoutBreakingAppNamesOrQuestions() {
        val planner = LocalActionPlanner()
        val apps = listOf(
            InstalledAppInfo("com.android.settings", "设置"),
            InstalledAppInfo("com.baidu.tieba", "贴吧"),
        )
        // Expanded BACK phrases + trailing particles
        for (phrase in listOf("返回上一个页面", "返回上一页", "返回上个页面", "回到上一页", "回到上一个页面", "退回上一页", "退回上一个页面", "返回上一级", "上一级", "返回一下", "返回上一页吧！", "回到桌面呀")) {
            val expected = if (phrase.contains("桌面")) GlobalActionType.HOME else GlobalActionType.BACK
            val res = planner.plan(phrase, null, epoch = 1) as LocalPlanResult.ActionProposal
            assertEquals("phrase=$phrase", Action.GlobalAction(expected), res.action)
        }
        // Short scroll forms + particles
        assertEquals(Action.Scroll(500, 500, 0, LocalActionPlanner.DEFAULT_SCROLL_DELTA), (planner.plan("上滑", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, 0, -LocalActionPlanner.DEFAULT_SCROLL_DELTA), (planner.plan("下滑一下", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, -LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("左滑吧", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("右滑呀", null, 1) as LocalPlanResult.ActionProposal).action)

        // Trailing particle on open app works AND preserves app ending in "吧" (贴吧)
        assertEquals(Action.Activate("com.android.settings"), (planner.plan("打开设置吧", null, 1, apps) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Activate("com.baidu.tieba"), (planner.plan("打开贴吧", null, 1, apps) as LocalPlanResult.ActionProposal).action)

        // Question particle "呢" on named control stays ambiguous (returns null -> L1)
        val snap = snapshot(nodes = listOf(node(1, "确认")))
        assertNull(planner.plan("点确认呢", snap, 1))
        // Dictation keeps trailing particles verbatim
        val editSnap = snapshot(nodes = listOf(node(1, "", editable = true, focused = true)))
        assertEquals(Action.Text("你好呀"), (planner.plan("原样输入你好呀", editSnap, 1) as LocalPlanResult.ActionProposal).action)

        // Question marks block global/device/open/scroll L0 routing, while dictation preserves them.
        assertNull(planner.plan("返回？", null, 1))
        assertNull(planner.plan("静音?", null, 1))
        assertNull(planner.plan("打开设置？", null, 1, apps))
        assertNull(planner.plan("下滑？", null, 1))
        assertEquals(Action.Text("你好吗？"), (planner.plan("原样输入「你好吗？」", editSnap, 1) as LocalPlanResult.ActionProposal).action)

        // Case-insensitive ASCII open/launch verbs with space boundary.
        val enApps = listOf(InstalledAppInfo("com.android.chrome", "Chrome"))
        assertEquals(Action.Activate("com.android.chrome"), (planner.plan("Open Chrome", null, 1, enApps) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Activate("com.android.chrome"), (planner.plan("LAUNCH Chrome", null, 1, enApps) as LocalPlanResult.ActionProposal).action)
        assertNull(planner.plan("OpenChrome", null, 1, enApps))

        // Horizontal scroll sign: finger swipe vs viewport scroll.
        assertEquals(Action.Scroll(500, 500, LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("向左滚", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("scroll left", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, -LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("向右滚", null, 1) as LocalPlanResult.ActionProposal).action)
        assertEquals(Action.Scroll(500, 500, -LocalActionPlanner.DEFAULT_SCROLL_DELTA, 0), (planner.plan("scroll right", null, 1) as LocalPlanResult.ActionProposal).action)
    }
}
