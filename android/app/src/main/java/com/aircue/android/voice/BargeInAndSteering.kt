package com.aircue.android.voice

/**
 * Lightweight spoken-prefix stripper avoiding heavy regexes and keeping code-point boundaries intact.
 */
internal object SpokenPrefixHelper {
    private val fillerPrefixes = listOf("那个，", "那个,", "那个", "这个，", "这个,", "这个", "嗯，", "嗯,", "呃，", "呃,", "啊，", "啊,")

    fun clean(raw: String): String {
        var s = raw.trim()
        var changed = true
        while (changed && s.isNotEmpty()) {
            changed = false
            for (p in fillerPrefixes) {
                if (s.startsWith(p) && s.length > p.length) {
                    s = s.substring(p.length).trim()
                    changed = true
                    break
                }
            }
        }
        return s
    }
}

/**
 * Exact-phrase barge-in detector (no sprawling regexes).
 *
 * Excludes words inside quotes, dictated text, or media instructions like `"暂停播放"`.
 */
object SpeechBargeIn {
    data class StopSplit(val stop: String, val remainder: String)

    private val edgePunct = setOf(
        '，'.code, ','.code, '。'.code, '.'.code, '!'.code, '?'.code,
        '！'.code, '？'.code, '；'.code, ';'.code, ' '.code, '\t'.code, '\n'.code, '\r'.code,
    )

    private val liveStops: Set<String> = setOf(
        "停下", "停一下", "停下来", "停止", "停止操作", "停止执行", "先停", "先停下", "先停一下",
        "帮我停下", "帮我停一下", "请停一下", "请停下", "帮我取消", "请取消", "麻烦停一下", "麻烦停下",
        "别动", "别点", "别点了", "别发", "别发了", "别做了", "别继续", "别继续了", "别执行", "别执行了",
        "先别动", "先别点", "不要了", "不用了", "算了",
        "取消操作", "取消任务", "取消上一条", "等一下", "先等一下",
        "stop", "cancel",
    )

    private val finalOnlyStops: Set<String> = setOf("停", "取消", "等等", "先别")

    private val liveTtsOnlyStops: Set<String> = setOf(
        "别读了", "别念了", "别说了", "别播了",
        "不用读了", "不用念了", "不用说了",
        "停止播报", "停播", "闭嘴", "安静", "停停", "停停停",
    )

    private val finalOnlyTtsOnlyStops: Set<String> = setOf(
        "别读", "别念", "别说", "够了", "行了", "知道了",
    )

    fun isStop(phrase: String, partial: Boolean, dictationProtected: Boolean = false): Boolean {
        if (dictationProtected) return false
        val cleaned = DefaultVoiceTextSanitizer.stripInvisibleChars(phrase)
        val trimmed = UnicodeCodePointUtils.trimEdges(cleaned, edgePunct)
        if (trimmed.isEmpty() || containsQuoteWrapper(trimmed)) return false
        val word = UnicodeCodePointUtils.lowercaseRoot(trimmed)
        return word in liveStops || (!partial && word in finalOnlyStops)
    }

    /**
     * Detects TTS-only stop phrases that should immediately silence playback without triggering
     * a task-level emergency stop.
     */
    fun isTtsOnlyStop(text: String, partial: Boolean): Boolean =
        isTtsOnlyStop(text, partial, dictationProtected = false)

    fun isTtsOnlyStop(text: String, partial: Boolean, dictationProtected: Boolean): Boolean {
        if (dictationProtected) return false
        val cleaned = DefaultVoiceTextSanitizer.stripInvisibleChars(text)
        val trimmed = UnicodeCodePointUtils.trimEdges(cleaned, edgePunct)
        if (trimmed.isEmpty() || containsQuoteWrapper(trimmed)) return false
        val word = UnicodeCodePointUtils.lowercaseRoot(trimmed)
        return word in liveTtsOnlyStops || (!partial && word in finalOnlyTtsOnlyStops)
    }

    fun splitStop(phrase: String, partial: Boolean = false, dictationProtected: Boolean = false): StopSplit? {
        if (dictationProtected) return null
        val cleaned = DefaultVoiceTextSanitizer.stripInvisibleChars(phrase)
        val line = UnicodeCodePointUtils.trimEdges(cleaned, edgePunct)
        if (line.isEmpty() || startsWithOpeningQuote(line)) return null
        val cps = UnicodeCodePointUtils.toCodePoints(line)
        var cut = cps.size
        for (i in cps.indices) {
            val cp = cps[i]
            if (UnicodeCodePointUtils.isClauseSeparator(cp) || cp == '.'.code || cp == '\n'.code) {
                cut = i
                break
            }
        }
        val head = UnicodeCodePointUtils.fromCodePoints(cps, 0, cut).trim()
        if (!isStop(head, partial = partial, dictationProtected = false)) return null
        val remainder = UnicodeCodePointUtils.trimEdges(UnicodeCodePointUtils.fromCodePoints(cps, cut, cps.size), edgePunct)
        return StopSplit(stop = head, remainder = remainder)
    }

    private fun startsWithOpeningQuote(s: String): Boolean {
        if (s.isEmpty()) return false
        val first = Character.codePointAt(s, 0)
        return first == '"'.code || first == '“'.code || first == '‘'.code ||
            first == '「'.code || first == '『'.code || first == '《'.code
    }

    private fun containsQuoteWrapper(s: String): Boolean {
        if (s.isEmpty()) return false
        val first = Character.codePointAt(s, 0)
        return first == '"'.code || first == '“'.code || first == '‘'.code ||
            first == '「'.code || first == '『'.code || first == '《'.code
    }
}

/**
 * Coordinates [SpeechBargeIn] with live dictation-protection state and busy/queued state.
 */
class BargeInDetector(
    private val isBusyOrQueuedProvider: () -> Boolean,
    private val isDictationProtectedProvider: () -> Boolean = { false },
) {
    fun shouldTriggerPartialStop(phrase: String): Boolean =
        isBusyOrQueuedProvider() &&
            !isDictationProtectedProvider() &&
            SpeechBargeIn.isStop(phrase, partial = true, dictationProtected = false)

    fun isFinalStop(phrase: String, dictationProtected: Boolean = isDictationProtectedProvider()): Boolean =
        SpeechBargeIn.isStop(phrase, partial = false, dictationProtected = dictationProtected)
}

/**
 * Detects spoken cancellation / replacement corrections superseding the immediately preceding command.
 */
sealed interface SpeechRevision {
    data object Cancel : SpeechRevision
    data class Replace(val goal: String) : SpeechRevision

    companion object {
        private val cancelExact = setOf("取消上一条", "取消刚才的操作", "取消刚才的指令", "撤掉上一条指令")
        private val correctionMarkers = listOf("不对不对", "不对", "说错了", "我说错了", "刚才说错了", "纠正一下")
        private val actionStarters = listOf("点击", "点开", "搜索", "搜一下", "播放", "往下滑", "往上滑", "切换到", "打开", "启动")
        private val searchReplaceVerbs = listOf("改为搜索", "换成搜索", "改成搜索", "改搜一下", "改搜索", "改搜", "改成", "换成", "改为")

        fun parse(
            source: String,
            previous: String,
            previousIsSearch: Boolean = false,
            activeAppName: String? = null,
            isExplicitLaunch: Boolean = false,
            sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
        ): SpeechRevision? {
            if (previous.isEmpty() || source.isEmpty() || source != sanitizer.redactSensitive(source)) return null
            var s = UnicodeCodePointUtils.trimEdges(source)
            if (s in cancelExact) return Cancel

            val marker = correctionMarkers.firstOrNull { s.startsWith(it) }
            if (marker != null) {
                s = UnicodeCodePointUtils.trimEdges(s.substring(marker.length))
            }
            if (s.isEmpty()) return if (marker == null) null else Cancel

            if (marker != null && (isExplicitLaunch || actionStarters.any { s.startsWith(it) })) {
                return Replace(s)
            }
            val verb = searchReplaceVerbs.firstOrNull { s.startsWith(it) } ?: return null
            s = UnicodeCodePointUtils.trimEdges(s.substring(verb.length))
            if (!previousIsSearch) return null
            if (s.isEmpty()) return Cancel
            val next = "搜索$s"
            return Replace(if (activeAppName.isNullOrBlank()) next else "在${activeAppName}里$next")
        }
    }
}

/**
 * DAG-clean speech steering classifier (`Stop` / `Duplicate` / `Queue` / `Steer`) and
 * utterance continuity utilities ported from AirCue `SpeechSteering.swift`, `SpeechCommands.swift`,
 * and `LiveSpeechContinuity.swift`.
 */
object SpeechSteering {
    private val connectors = listOf(
        "然后", "接着", "接下来", "之后", "完了", "下一步",
        "再打开", "再切换", "再搜索", "再点", "再输入", "再关闭", "再退出",
        "并且", "继续向", "再帮我",
    )
    private val corrections = listOf(
        "不对", "不是", "说错了", "我说错了", "改成", "改为", "改搜", "换成",
        "纠正", "不要", "不用", "先别", "别再", "改一下", "重新",
    )
    private val leadPrefixes = listOf("然后", "接着", "接下来", "之后", "再", "请你", "请", "麻烦你", "麻烦", "帮我", "替我", "给我")
    private val prefaces = listOf(
        "然后", "接下来", "接着", "现在", "再", "麻烦你", "麻烦", "请你", "请", "帮我", "替我", "给我",
        "你能不能", "能不能", "能否", "试着", "尝试一下", "尝试", "试试",
    )
    private val fillers = listOf("那个", "这个", "嗯", "呃", "啊")
    private val dictationLeads = listOf("输入", "写入", "写下", "内容是", "粘贴文字", "填写内容")
    private val dialogInputLeadIns = setOf(
        "在对话框里面说", "在对话框里说", "在对话框中说", "在对话框说",
        "在对话框里面输入", "在对话框里输入", "在对话框中输入", "在对话框输入",
        "在对话框里面写", "在对话框里写", "在对话框中写",
        "在输入框里面说", "在输入框里说", "在输入框里面输入", "在输入框里输入", "在输入框中输入", "在输入框输入", "在输入框里写",
        "在聊天框里面说", "在聊天框里说", "在聊天框里输入", "在消息框里输入", "在编辑框里输入",
        "在里面说", "在里面输入", "在里面写", "往里面输入", "往对话框里输入", "往输入框里输入",
        "输入提示词", "写一段提示词", "输入内容", "输入文字",
        "跟他说", "跟它说", "对他说", "对它说", "向它提问", "问一下它", "问它",
    )
    private val danglingDisposalPredicates = listOf(
        "拖动到", "拖到", "拖进", "拖入", "拖出来", "拖出",
        "移动到", "移到", "移进", "移入", "移出",
        "放到", "放入", "放进", "复制到", "拷贝到", "发送到", "动到",
    )
    private val trailingIncompleteVerbs = listOf(
        "点击", "点一下", "点开", "输入", "写入", "切换到", "切换至", "切到",
        "搜索一下", "搜一下", "搜一搜", "搜索", "检索", "查找", "帮我找一下", "搜索一个",
        "请打开", "帮我打开", "打开我的", "打开一下", "打开一个", "给我打开", "打开这个", "打开",
        "发送给", "我想看", "我要看", "我需要看", "帮我看", "给我看", "替我看", "想看", "要看",
        "我要播放", "我想播放", "点播", "帮我搜", "我想搜", "我要搜",
        "帮我将", "帮我把", "请将", "请把", "替我将", "替我把", "给我将", "给我把", "将", "把",
        "拖动", "拖到", "移动到", "移到", "放到",
        "我想在", "我要在", "我需要在", "帮我在", "请你在", "请在", "在", "通过",
    )
    private val baPredicateMarkers = listOf(
        "拖", "移", "动到", "放", "扔", "丢", "拉", "拽", "拿", "取", "存", "保", "发", "送", "复", "拷", "粘", "贴",
        "剪", "删", "清", "改", "换", "设", "调", "转", "导", "传", "下", "开", "关", "退", "缩", "置", "藏",
        "显", "选", "点", "按", "搜", "查", "输", "写", "填", "回", "提", "标", "排", "整", "合", "拆", "压",
        "解", "播", "停", "切", "加", "添", "插", "重命名", "归档", "分享", "打印", "固定", "取消",
    )
    private val baNounExclusions = listOf("把握", "把手", "把柄", "把戏", "将来", "将军", "将近")
    private val sequentialStarters = listOf(
        "点击", "点开", "点一下", "选择", "选第", "播放", "点播", "我想看", "我要看", "我需要看", "看第",
        "搜索", "搜一下", "查找", "找", "在", "向下", "往下", "向上", "往上", "新建",
        "拖动", "拖到", "拖进", "移动", "移到", "放到", "打开", "复制", "粘贴", "保存",
    )
    private val explicitClarificationTokens = listOf("字旁", "偏旁", "部首", "同音", "写成", "打成", "不对", "不是", "说错", "改成", "换成", "重新")
    private val dictatedKeepPunctTokens = listOf("输入", "听写", "写下", "写入", "回复", "发送", "粘贴", "发给")
    private val ambientMarkers = listOf("大家", "各位", "观众", "小伙伴", "看过了", "欢迎来到", "本期视频", "点赞关注", "一键三连", "我跟你说", "跟你讲", "作词", "作曲", "编曲", "歌词")
    private val visualVerificationMarkers = listOf(
        "画面", "屏幕", "页面", "网页", "窗口", "图里", "上面", "里面",
        "报错", "错误", "显示", "看到", "写着", "写了", "写的",
        "对吗", "对不对", "点到", "成功了吗", "好了吗", "完了吗",
        "多少", "多少钱", "价格", "进度", "第几", "哪一集", "多长",
        "百分比", "百分之", "卡在", "右上角", "左上角", "右下角", "左下角",
    )
    private val chatMarkers = listOf(
        "？", "?", "吗", "呢", "多少", "什么", "怎么", "为什么", "哪", "谁",
        "你好", "您好", "嗨", "在吗", "你是", "你能", "你会", "能做", "可以帮",
        "能看", "看到", "屏幕", "界面", "计算", "算一", "几乘", "几加", "乘以", "除以", "加上", "减去", "等于",
        "聊聊", "说说", "告诉我", "请问", "解释", "总结", "翻译", "介绍", "建议", "觉得",
    )
    private val quotePairs = mapOf(
        '“'.code to '”'.code,
        '‘'.code to '’'.code,
        '「'.code to '」'.code,
        '『'.code to '』'.code,
        '《'.code to '》'.code,
        '"'.code to '"'.code,
    )
    private val chineseDigits = setOf('一', '二', '三', '四', '五', '六', '七', '八', '九', '十', '百', '千', '万', '零', '两')
    private val TRAILING_USE_NOUN_SUFFIXES = listOf(
        "应用", "使用", "实用", "有用", "可用", "常用", "作用", "费用", "通用", "专用",
        "备用", "启用", "禁用", "调用", "引用", "复用", "重用", "占用", "采用", "利用",
        "食用", "服用", "饮用", "日用",
    )
    private val trimColonEdges = setOf(
        '。'.code, '，'.code, ','.code, '；'.code, ';'.code, '：'.code, ':'.code,
        '！'.code, '？'.code, '!'.code, '?'.code, '…'.code, ' '.code, '\t'.code, '\n'.code, '\r'.code,
    )

    fun classify(
        phrase: String,
        context: SteeringContext,
        sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    ): SpeechDecision {
        val current = context.queuedGoal ?: context.activeGoal
        val recentLastGoal = if (context.lastTurnAgeMs < 45_000L) context.lastTurnGoal else null

        if (!context.dictationProtected) {
            if (SpeechBargeIn.isStop(phrase, partial = false, dictationProtected = false)) {
                return SpeechDecision.Stop
            }
            val revision = SpeechRevision.parse(
                source = phrase,
                previous = current ?: recentLastGoal.orEmpty(),
                previousIsSearch = context.activeGoalIsSearchOrOpen,
                isExplicitLaunch = context.isExplicitLaunch,
                sanitizer = sanitizer,
            )
            when (revision) {
                is SpeechRevision.Cancel -> return SpeechDecision.Stop
                is SpeechRevision.Replace -> return SpeechDecision.Steer(revision.goal)
                null -> Unit
            }
        }

        val retry = phrase.startsWith("再") || phrase.startsWith("继续") || phrase.startsWith("重新")
        if (!context.dictationProtected && !retry && !context.isScrollOrMediaCommand) {
            if (listOfNotNull(context.activeGoal, context.queuedGoal).any { equivalent(phrase, it) }) {
                return SpeechDecision.Duplicate
            }
            if (current == null && recentLastGoal != null && context.lastTurnCompleted &&
                context.lastTurnAgeMs < 4_500L && !context.isCloseCommand &&
                equivalent(phrase, recentLastGoal)
            ) {
                return SpeechDecision.Duplicate
            }
        }

        if (current == null) return SpeechDecision.Queue
        if (incompleteDialogInputLeadIn(phrase)) return SpeechDecision.Queue
        if (continuation(phrase)) return SpeechDecision.Queue

        val correcting = corrections.any { phrase.startsWith(it) }
        if (!correcting && context.activeAppIsLaunchOnly &&
            (!context.targetsDifferentApp || context.matchesActiveApp || context.nextGoalIsSearchInActiveBrowser)
        ) {
            return SpeechDecision.Queue
        }
        if (!correcting) {
            if (context.activeGoalIsSearchOrOpen && usesResults(phrase)) return SpeechDecision.Queue
            if (context.activeAndNextShareBrowserSite) return SpeechDecision.Queue
            if (context.nextGoalIsSearchInActiveBrowser && !context.targetsDifferentApp) return SpeechDecision.Queue

            val isExplicitClarification = explicitClarificationTokens.any { phrase.contains(it) }
            if (!isExplicitClarification && !context.targetsDifferentApp) {
                val cleanNext = SpokenPrefixHelper.clean(phrase)
                if (sequentialStarters.any { cleanNext.startsWith(it) } || usesResults(phrase)) {
                    return SpeechDecision.Queue
                }
            }
        }
        return SpeechDecision.Steer(phrase)
    }

    fun continuation(phrase: String): Boolean {
        val raw = phrase.trim()
        for (prefix in connectors) {
            if (raw.startsWith(prefix)) {
                val rest = UnicodeCodePointUtils.trimEdges(raw.substring(prefix.length))
                return corrections.none { rest.startsWith(it) }
            }
        }
        return false
    }

    fun equivalent(x: String, y: String): Boolean {
        val a = dedupKey(x)
        val b = dedupKey(y)
        return a.isNotEmpty() && a == b
    }

    private fun dedupKey(value: String): String {
        var s = value.trim()
        var changed = true
        while (changed && s.isNotEmpty()) {
            changed = false
            for (word in listOf("然后", "接着", "接下来", "请你", "请", "麻烦你", "麻烦", "帮我", "替我", "给我")) {
                if (s.startsWith(word)) {
                    s = UnicodeCodePointUtils.trimEdges(s.substring(word.length))
                    changed = true
                    break
                }
            }
        }
        if (dictatedKeepPunctTokens.any { s.contains(it) }) return s
        var body = collapseStutteredVerbs(UnicodeCodePointUtils.trimEdges(s))
        body = replacePrefix(body, listOf("搜索一下", "搜一下", "搜一搜", "搜索", "搜"), "搜索")
        body = replacePrefix(body, listOf("关掉", "关了", "关上", "关一下"), "关闭")
        body = replacePrefix(body, listOf("删掉", "删了", "删一下"), "删除")
        if (listOf("搜索", "点击", "打开", "关闭", "删除", "播放", "选择", "切换").any { body.startsWith(it) }) {
            for (suffix in listOf("吧", "一下")) {
                if (body.endsWith(suffix) &&
                    UnicodeCodePointUtils.codePointCount(body) > UnicodeCodePointUtils.codePointCount(suffix) + 2
                ) {
                    body = body.removeSuffix(suffix).trim()
                }
            }
        }
        return body
    }

    private fun replacePrefix(body: String, variants: List<String>, canonical: String): String {
        val hit = variants.firstOrNull { body.startsWith(it) } ?: return body
        return canonical + body.substring(hit.length).trim()
    }

    internal fun collapseStutteredVerbs(s: String): String {
        var out = s
        for (verb in listOf("打开", "点击", "搜索", "关闭", "删除", "播放", "切换")) {
            val doubled = verb + verb
            while (out.startsWith(doubled)) {
                out = out.substring(verb.length)
            }
        }
        return out
    }

    fun incompleteDialogInputLeadIn(phrase: String): Boolean {
        var s = UnicodeCodePointUtils.trimEdges(SpokenPrefixHelper.clean(phrase), trimColonEdges)
        var changed = true
        while (changed && s.isNotEmpty()) {
            changed = false
            for (p in leadPrefixes) {
                if (s.startsWith(p)) {
                    s = UnicodeCodePointUtils.trimEdges(s.substring(p.length), trimColonEdges)
                    changed = true
                    break
                }
            }
        }
        return s in dialogInputLeadIns
    }

    fun isDialogInputInstruction(phrase: String): Boolean {
        val s = SpokenPrefixHelper.clean(phrase)
        return s.startsWith("在当前对话框中输入并提交：") ||
            s.startsWith("在对话框里面输入") || s.startsWith("在对话框里输入") ||
            s.startsWith("在对话框里面说") || s.startsWith("在对话框里说") ||
            s.startsWith("在输入框里输入") || s.startsWith("原样输入：")
    }

    fun mergeDialogInput(content: String): String =
        "在当前对话框中输入并提交：${UnicodeCodePointUtils.trimEdges(content)}"

    fun mergeDanglingPredicateIfNeeded(previous: String, continuation: String): String? {
        val cleanPrev = UnicodeCodePointUtils.trimEdges(previous)
        val cleanCont = UnicodeCodePointUtils.trimEdges(SpokenPrefixHelper.clean(continuation))
        if (cleanPrev.isEmpty() || cleanCont.isEmpty()) return null
        if (danglingDisposalPredicates.none { cleanCont.startsWith(it) }) return null
        if (danglingDisposalPredicates.any { cleanPrev.contains(it) }) return null
        if (cleanPrev.contains("拖动") || cleanPrev.contains("移动")) return null
        return "${cleanPrev}，${cleanCont}"
    }

    fun usesResults(phrase: String): Boolean =
        phrase.contains("第") && (phrase.contains("个") || phrase.contains("条") || phrase.contains("集") || phrase.contains("话")) ||
            phrase.contains("这个") || phrase.contains("那个") || phrase.contains("第一个")

    fun hasOpenQuote(s: String): Boolean {
        val cps = UnicodeCodePointUtils.toCodePoints(s)
        val stack = ArrayDeque<Int>()
        for (ch in cps) {
            if (stack.lastOrNull() == ch) {
                stack.removeLast()
            } else {
                val close = quotePairs[ch]
                if (close != null) stack.addLast(close)
            }
        }
        return stack.isNotEmpty()
    }

    fun isUnfinishedClause(s: String): Boolean {
        if (hasOpenQuote(s)) return true
        val trimmed = s.trim()
        if (trimmed.isEmpty()) return false
        val lastCp = Character.codePointBefore(trimmed, trimmed.length)
        if (lastCp == '”'.code || lastCp == '’'.code || lastCp == '」'.code ||
            lastCp == '』'.code || lastCp == '》'.code || lastCp == '"'.code
        ) {
            return false
        }
        val phrase = UnicodeCodePointUtils.normalized(trimmed)
        if (phrase.isEmpty()) return false
        if (isPrefaceOnly(trimmed) || isUnfinishedBaJiangClause(trimmed)) return true
        if (dictationLeads.any { phrase.endsWith(it) }) return true

        val ordinalIdx = phrase.lastIndexOf('第')
        if (ordinalIdx >= 0) {
            val tail = phrase.substring(ordinalIdx + 1)
            val allNum = tail.isEmpty() || tail.all { it.isDigit() || it in chineseDigits }
            if (allNum) {
                val head = phrase.substring(0, ordinalIdx)
                if (listOf("选", "选择", "点击", "点开", "打开", "播放", "看", "想看", "要看").any { head.endsWith(it) } ||
                    ((head.contains("播放") || head.contains("看")) && dictationLeads.none { head.contains(it) })
                ) {
                    return true
                }
            }
        }

        if (listOf("然后播放", "接着播放", "再帮我播放", "然后帮我播放", "然后我想看", "然后我要看", "然后看")
                .any { phrase.endsWith(it) && phrase.length > it.length } &&
            dictationLeads.none { phrase.contains(it) }
        ) {
            return true
        }
        if (phrase.endsWith("的") &&
            listOf("搜索", "搜一下", "检索", "查找", "播放", "帮我找", "想看", "要看", "需要看", "帮我看", "打开", "点击", "点开")
                .any { phrase.contains(it) }
        ) {
            return true
        }
        if (trailingIncompleteVerbs.any { phrase.endsWith(it) }) return true
        if (phrase.endsWith("用") && TRAILING_USE_NOUN_SUFFIXES.none { phrase.endsWith(it) }) return true
        if (phrase == "看" || phrase.endsWith("帮我看")) return true
        if (phrase.endsWith("搜")) {
            val before = phrase.dropLast(1)
            if (before.isEmpty() || isPrefaceOnly(before) || listOf("里", "里面", "站内", "中", "上").any { before.endsWith(it) }) {
                return true
            }
        }
        return false
    }

    fun isPrefaceOnly(s: String): Boolean {
        var phrase = UnicodeCodePointUtils.normalized(s)
        if (phrase.isEmpty()) return false
        var progressed = true
        while (progressed && phrase.isNotEmpty()) {
            progressed = false
            for (word in prefaces) {
                if (phrase.startsWith(word)) {
                    phrase = phrase.substring(word.length)
                    progressed = true
                }
            }
        }
        return phrase.isEmpty()
    }

    fun isUnfinishedBaJiangClause(raw: String): Boolean {
        var s = UnicodeCodePointUtils.trimEdges(SpokenPrefixHelper.clean(raw))
        repeat(6) {
            val lead = (prefaces + fillers).firstOrNull { s.startsWith(it) } ?: return@repeat
            s = UnicodeCodePointUtils.trimEdges(s.substring(lead.length))
        }
        if (!(s.startsWith("把") || s.startsWith("将"))) return false
        if (baNounExclusions.any { s.startsWith(it) }) return false
        val afterPrep = UnicodeCodePointUtils.trimEdges(s.substring(1))
        if (afterPrep.isEmpty()) return true
        val afterCps = UnicodeCodePointUtils.toCodePoints(afterPrep)
        if (afterCps.size <= 1) return true
        val predicateZone = UnicodeCodePointUtils.fromCodePoints(afterCps, 1, afterCps.size)
        return baPredicateMarkers.none { predicateZone.contains(it) }
    }

    fun isConversationalSpeech(
        raw: String,
        sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    ): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty() || UnicodeCodePointUtils.codePointCount(trimmed) > 400) return false
        if (trimmed != sanitizer.redactSensitive(trimmed)) return false
        if (ambientMarkers.any { trimmed.contains(it) }) return false
        val norm = UnicodeCodePointUtils.normalized(trimmed, sanitizer::stripInvisibleChars)
        if (UnicodeCodePointUtils.codePointCount(norm) < 2 || norm in fillers) return false
        return chatMarkers.any { trimmed.contains(it) }
    }

    fun isVisualVerificationQuestion(
        input: String,
        targetsAppLaunch: Boolean = false,
        sanitizer: VoiceTextSanitizer = DefaultVoiceTextSanitizer,
    ): Boolean {
        val cleaned = SpokenPrefixHelper.clean(input)
        val text = if (cleaned.isEmpty()) input.trim() else cleaned
        if (targetsAppLaunch || !isConversationalSpeech(text, sanitizer)) return false
        return visualVerificationMarkers.any { text.contains(it) }
    }

    fun isClarification(s: String): Boolean {
        if (UnicodeCodePointUtils.codePointCount(s) > 64 || ambientMarkers.any { s.contains(it) }) return false
        if (s.contains("《") && s.contains("》")) return true
        val di = s.lastIndexOf('第')
        if (di > 0 && (s.endsWith("集") || s.endsWith("话")) &&
            UnicodeCodePointUtils.codePointCount(s.substring(di)) <= 12
        ) {
            return true
        }
        return listOf(
            "字旁", "偏旁", "部首", "同音", "写成", "打成", "左边", "右边", "上面那个", "下面那个",
            "不是", "不对", "说错", "刚才", "怎么", "为什么", "没反应", "没点到", "重来", "重试", "再试", "重新", "单独",
        ).any { s.contains(it) } ||
            listOf("改", "换", "删", "加", "别", "先别", "应该是", "我要的是", "我说的是", "我想", "我要", "我需要", "看第", "看", "点", "搜", "找")
                .any { s.startsWith(it) }
    }
}
