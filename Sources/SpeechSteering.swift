import Foundation

/// Classify only the first clause from a new utterance. Later clauses from
/// that utterance are already ordered by the speaker, never competing goals.
enum SpeechDecision:Equatable {
    case stop, duplicate, queue, steer(String)
}

struct SpeechSteering {
    struct Turn {
        let goal:String
        let app:String
        let delivered:[String]
        let state:RunState
        let ended:Date
    }
    private(set) var turns=[Turn]()
    private(set) var revision=0
    private(set) var interruptions=0
    private(set) var delivered=[String]()
    private static let connectors=["然后","接着","接下来","之后","完了","下一步","再打开","再切换","再搜索","再点","再输入","再关闭","再退出","并且","继续向","再帮我"]
    // Multi-char correction markers ONLY — ZERO bare single-char "换", "改", "重".
    private static let multiCharCorrectionMarkers=[
        "换成","改成","换一个","换个","重来","重新",
        "点别的","点旁边","点另一个","不是这个","不是那个",
        "别点","不要点","换人","换对象","发错了","点错了"
    ]
    private static let corrections=[
        "不对","不是","说错了","我说错了","改成","改为","改搜","换成","纠正",
        "不要","不用","先别","别再","改一下","重新","重来",
        "换一个","换个","点别的","点旁边","点另一个","不是这个","不是那个",
        "别点","不要点","换人","换对象","发错了","点错了"
    ]
    private static let classificationCourtesyPrefixes=[
        "请你帮我","请帮我","麻烦你帮我","麻烦帮我","能不能帮我",
        "麻烦你","请你","帮我","帮忙","麻烦","能不能","请","先"
    ]
    private static let ignored:Set<String>=["input.skipped","input.inspect","input.wait"]

    /// Locally strips leading courtesy prefixes for intent classification without mutating raw goal text.
    private static func stripCourtesyForClassification(_ text: String) -> String {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,"))
        var s = text.trimmed
        for _ in 0..<4 {
            var matched = false
            for prefix in classificationCourtesyPrefixes where s.hasPrefix(prefix) {
                if prefix == "先", s.hasPrefix("先别") { continue }
                let next = String(s.dropFirst(prefix.count)).trimmingCharacters(in: trimSet)
                if !next.isEmpty {
                    s = next
                    matched = true
                    break
                }
            }
            if !matched { break }
        }
        return s
    }

    /// True when `text` expresses a correction/steering override using multi-character markers only.
    /// Never matches ordinary verbs/nouns like "搜索重庆天气", "帮我修改一下文档", "切换标签页", "打开重启菜单".
    static func isCorrectionIntent(_ text: String) -> Bool {
        let stripped = stripCourtesyForClassification(text)
        guard !stripped.isEmpty else { return false }
        if corrections.contains(where: stripped.hasPrefix) { return true }
        if multiCharCorrectionMarkers.contains(where: stripped.contains) { return true }
        return false
    }

    /// True when `text` is a COMPLETE conditional follow-up containing BOTH condition and action
    /// (e.g. "当画面出现399的时候帮我点暂停", "画面出现399就暂停", "等下载完成之后帮我打开").
    /// Strictly `false` for bare dangling conditions, questions, or non-conditional commands.
    static func isConditionalFollowUp(_ text: String) -> Bool {
        let edgeSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;：:…"))
        var s = text.trimmingCharacters(in: edgeSet)
        guard !s.isEmpty else { return false }
        guard !SpeechCommands.isDanglingCondition(s) else { return false }
        guard !text.contains("?"), !text.contains("？"), !s.contains("什么时候") else { return false }

        // Strip leading sequential connectors and courtesy prefixes locally.
        for _ in 0..<3 {
            if let conn = ["然后","接着","接下来","再","而且","并且"].first(where: s.hasPrefix) {
                let next = String(s.dropFirst(conn.count)).trimmingCharacters(in: edgeSet)
                if !next.isEmpty { s = next } else { break }
            } else { break }
        }
        s = stripCourtesyForClassification(s)
        guard !s.isEmpty else { return false }

        // Reject query/title/dictation commands (e.g. "搜索花开的时候").
        let titleLeads = ["搜索一下","搜一下","搜一搜","搜索","查找","查一下","查询","播放","点播","输入","写入","写下"]
        if titleLeads.contains(where: s.hasPrefix) { return false }

        let actionVerbs = [
            "暂停","停止","打开","关闭","关掉","点击","点一下","点开","点","按","截图",
            "告诉我","提醒我","通知我","叫我","继续","播放","返回","保存","发送","输入",
            "滚动","切换","退出","取消","跳过","确认","选","看","写","删","复制","粘贴"
        ]
        func isActionableConsequent(_ part: String) -> Bool {
            let clean = part.trimmingCharacters(in: edgeSet)
            guard !clean.isEmpty, !SpeechCommands.isDanglingCondition(clean) else { return false }
            let strippedAct = stripCourtesyForClassification(clean)
            if SpeechCommands.isInstruction(clean) || SpeechCommands.isInstruction(strippedAct) { return true }
            return actionVerbs.contains(where: { strippedAct.hasPrefix($0) || strippedAct.contains($0) })
        }

        // Form 1: Explicit conditional opener + condition + consequent action.
        let nonDang = ["当前","当然","当作","当成","当做","当地","当天","当时","当年","当面","当初","当场","当中","当下","当心","当真","当选","当局","当即"]
        let nonDeng = ["等一下","等一会","等会儿","等会","等等","等待","等于","等级","等号","等分","等同","等腰","等边","等比","等差","等我"]
        let nonZhiYao = ["只要第","只要这","只要那","只要一","只要两","只要二","只要三","只要个","只要最"]
        var matchedOpener: String? = ["如果","要是","假如","倘若","一旦","每当","等到","直到"].first(where: s.hasPrefix)
        if matchedOpener == nil, s.hasPrefix("只要"), !nonZhiYao.contains(where: s.hasPrefix) { matchedOpener = "只要" }
        if matchedOpener == nil, s.hasPrefix("当"), !nonDang.contains(where: s.hasPrefix) { matchedOpener = "当" }
        if matchedOpener == nil, s.hasPrefix("等"), !nonDeng.contains(where: s.hasPrefix) { matchedOpener = "等" }
        if matchedOpener == nil, s.hasPrefix("在"),
           ["的时候","之时","之后","以后"].contains(where: s.contains) {
            matchedOpener = "在"
        }

        let boundaryTokens = ["的时候","之时","之后","以后","之前","以前","的话"]
        let compoundShi = ["小时","倒计时","计时","实时","定时","临时","超时","限时","同时","按时","准时","随时","平时","暂时","即时","及时"]
        let nonConseqJiu = ["就快","就是","就算","就要","就近","成就","早就","就地","就位","就绪"]

        if let opener = matchedOpener {
            let body = String(s.dropFirst(opener.count)).trimmingCharacters(in: edgeSet)
            guard !body.isEmpty else { return false }
            for token in boundaryTokens {
                if let range = body.range(of: token), range.lowerBound > body.startIndex {
                    let after = String(body[range.upperBound...]).trimmingCharacters(in: edgeSet)
                    if isActionableConsequent(after) { return true }
                }
            }
            // Check non-noun "时" + consequent (e.g. "当出现地铁跑酷时点击它")
            var idx = body.startIndex
            while let range = body[idx...].range(of: "时") {
                let beforeInc = String(body[..<range.upperBound])
                let after = String(body[range.upperBound...]).trimmingCharacters(in: edgeSet)
                if range.lowerBound > body.startIndex, !compoundShi.contains(where: beforeInc.hasSuffix),
                   isActionableConsequent(after) {
                    return true
                }
                idx = range.upperBound
            }
            // Check comma + consequent
            if let comma = body.firstIndex(where: { "，,；;".contains($0) }) {
                let after = String(body[body.index(after: comma)...]).trimmingCharacters(in: edgeSet)
                if isActionableConsequent(after) { return true }
            }
            // Check explicit consequent linker ("就", "再", "立刻", "马上", "赶紧", "便", "帮我", "请", "直接")
            for linker in ["就","再","立刻","马上","赶紧","便","帮我","给我","替我","请你","请","麻烦","直接"] {
                var search = body.startIndex
                while let range = body[search...].range(of: linker) {
                    if range.lowerBound > body.startIndex {
                        if linker == "就", nonConseqJiu.contains(where: String(body[range.lowerBound...]).hasPrefix) {
                            search = range.upperBound
                            continue
                        }
                        if linker == "再" {
                            let beforeZai = body[..<range.lowerBound]
                            let fromZai = String(body[range.lowerBound...])
                            if beforeZai.hasSuffix("不") || beforeZai.hasSuffix("别") ||
                                ["再见","再次","再度","再生","再三"].contains(where: fromZai.hasPrefix) {
                                search = range.upperBound
                                continue
                            }
                        }
                        let after = String(body[range.upperBound...]).trimmingCharacters(in: edgeSet)
                        if isActionableConsequent(after) { return true }
                    }
                    search = range.upperBound
                }
            }
            return false
        }

        // Form 2: Opener-less monitoring/event condition + boundary/linker + action
        // (e.g. "画面出现399就暂停", "画面出现399的时候帮我点暂停", "屏幕变红就点击").
        let eventMarkers = [
            "画面","屏幕","页面","视频","进度","弹窗","提示","下载","加载","安装","更新",
            "出现","看到","显示","弹出","跳出","变绿","变红","变黑","变白","变亮","变暗","完成","结束"
        ]
        func hasEventCondition(_ cond: String) -> Bool {
            cond.count >= 2 && eventMarkers.contains(where: cond.contains)
        }
        for token in boundaryTokens + ["完成后","完后"] {
            if let range = s.range(of: token) {
                let cond = String(s[..<range.lowerBound]).trimmingCharacters(in: edgeSet)
                let after = String(s[range.upperBound...]).trimmingCharacters(in: edgeSet)
                if hasEventCondition(cond) && isActionableConsequent(after) { return true }
            }
        }
        for linker in ["就","立刻","马上","赶紧"] {
            var search = s.startIndex
            while let range = s[search...].range(of: linker) {
                let cond = String(s[..<range.lowerBound]).trimmingCharacters(in: edgeSet)
                let after = String(s[range.upperBound...]).trimmingCharacters(in: edgeSet)
                if linker == "就", nonConseqJiu.contains(where: String(s[range.lowerBound...]).hasPrefix) {
                    search = range.upperBound
                    continue
                }
                if hasEventCondition(cond) && isActionableConsequent(after) { return true }
                search = range.upperBound
            }
        }
        return false
    }

    private static let safeAdditivePrefixes = [
        "当画面","画面出现","如果画面","等画面","然后当","当出现","等到","屏幕出现","在画面",
        "出现","然后画面","然后屏幕","然后出现","然后如果","然后等","等出现","等下载","等加载",
        "如果出现","当屏幕","当下载","当加载","一旦","只要","画面变","屏幕变"
    ]
    private static let unsafeAdditiveMarkers = [
        "不对","不是","说错","不要","先别","不用","取消","算了","纠正",
        "停下","停一下","停止","先停","快停",
        "别点","别动","别发","别做","别删","别关","别放","别播","别再","别输","别搜","别按","别选","别开",
        "换成","改成","改为","改搜","换一个","换个","重来","重新","点别的","点旁边","点另一个",
        "换人","换对象","发错了","点错了","等一下","等等","等会","等一会",
        "删","清空","移除","废纸篓","发给","发送","发消息","提交","发布","支付","付款","购买","下单",
        "转账","转给","转钱","汇款","关闭","关掉","退出","卸载","格式化"
    ]

    /// True ONLY when a partial transcript is unmistakably a safe additive/monitoring continuation
    /// (e.g. "当画面", "画面出现", "如果画面", "等画面", "然后当", "出现", "当出现", "等到", "屏幕出现", "在画面").
    /// Strictly `false` on any correction, cancel, stop, swap, negation, or irreversible/destructive marker.
    static func isSafeAdditivePartial(_ partial: String) -> Bool {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;…、呃嗯啊"))
        let clean = partial.trimmingCharacters(in: trimSet)
        guard clean.count >= 2 else { return false }
        if SpeechBargeIn.isStop(clean, partial: true) || SpeechBargeIn.splitStop(clean, partial: true) != nil {
            return false
        }
        if SpeechCommands.isPureExclamation(clean) { return false }
        if unsafeAdditiveMarkers.contains(where: clean.contains) { return false }
        if isCorrectionIntent(clean) { return false }
        return safeAdditivePrefixes.contains(where: clean.hasPrefix)
    }

    /// Merges a held dangling condition (e.g. "当画面出现399的时候") with its consequent follow-up
    /// (e.g. "帮我点击暂停") -> "当画面出现399的时候，帮我点击暂停".
    /// Returns `nil` when `dangling` is not a dangling condition, or `followUp` is a cancel/stop/unrelated goal.
    static func mergeDanglingConditionIfNeeded(dangling: String, followUp: String) -> String? {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。，,；;！？!?…"))
        let cleanDangling = dangling.trimmingCharacters(in: trimSet)
        let cleanFollowUp = followUp.trimmingCharacters(in: trimSet)
        guard !cleanDangling.isEmpty, !cleanFollowUp.isEmpty else { return nil }
        guard SpeechCommands.isDanglingCondition(cleanDangling) else { return nil }
        guard !SpeechCommands.isDanglingCondition(cleanFollowUp) else { return nil }
        guard !SpeechBargeIn.isStop(cleanFollowUp, partial: false),
              SpeechBargeIn.splitStop(cleanFollowUp, partial: false) == nil,
              !SpeechCommands.isPureExclamation(cleanFollowUp) else {
            return nil
        }
        let normFollow = TranscriptCursor.normalized(cleanFollowUp)
        let cancelPhrases = ["算了","算了吧","不用了","不要了","取消","取消前面","不弄了","没关系","没事了","放弃"]
        if cancelPhrases.contains(normFollow) { return nil }
        if followUp.contains("?") || followUp.contains("？") { return nil }
        let stripped = stripCourtesyForClassification(cleanFollowUp)
        guard !stripped.isEmpty else { return nil }
        // Reject explicit restart/correction aborts and standalone conditional replacements.
        if ["不对","说错了","我说错了","重来","重新","不是这个","不是那个","换一个","取消","算了","不用了","不要了"].contains(where: stripped.hasPrefix) {
            return nil
        }
        if isConditionalFollowUp(cleanFollowUp) { return nil }

        // Reject unrelated standalone questions, searches, or brand-new app launches/switches.
        let explicitConditionLinker = ["就","立刻","马上","赶紧","便","然后","再"].contains(where: stripped.hasPrefix)
        if !explicitConditionLinker {
            if stripped.hasSuffix("吗") || stripped.hasSuffix("呢") ||
                ["什么","几点","为什么","天气"].contains(where: stripped.contains) {
                return nil
            }
            if ["搜索","搜一下","搜一搜","查找","查一下","查询","切换到","切换至","切到","切回","启动"].contains(where: stripped.hasPrefix) {
                return nil
            }
            if stripped.hasPrefix("打开") {
                let target = String(stripped.dropFirst(2)).trimmingCharacters(in: trimSet)
                let genericTargets: Set<String> = [
                    "","它","这个","那个","一下","看看","看","文件","文件夹","页面","网页",
                    "链接","结果","安装包","视频","图片","文档","弹窗","窗口","详情"
                ]
                if !genericTargets.contains(target) && !cleanDangling.contains(target) {
                    return nil
                }
            }
        }
        let consequentAction = SpeechCommands.isInstruction(cleanFollowUp) ||
            SpeechCommands.isInstruction(stripped) ||
            ["就","立刻","马上","赶紧","便","告诉我","提醒我","通知我","叫我","暂停","停止","点击","点","按","继续","跳过","别","不要"].contains(where: stripped.hasPrefix)
        guard consequentAction else { return nil }
        return "\(cleanDangling)，\(cleanFollowUp)"
    }

    private static let bareIncompleteCorrectionStubs: Set<String> = [
        "换成","改成","改为","改搜","换个","换一个","换人","换对象",
        "不是这个","不是那个","不是它",
        "别点","不要点","先别点","别发","不要发","先别发","别发给","不要发给","先别发给",
        "别搜","不要搜","别打开","不要打开","别关","不要关",
        "不对","说错了","我说错了","点错了","发错了"
    ]

    /// True when a partial transcript is an incomplete mid-speech correction stub
    /// (e.g. "等一下，发给", "换成", "改成发给", "不是那个", "别发给", "换个").
    static func isIncompleteCorrectionPartial(_ partial: String) -> Bool {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;…"))
        let clean = partial.trimmingCharacters(in: trimSet)
        guard !clean.isEmpty else { return false }
        let stripped = stripCourtesyForClassification(clean)
        guard !stripped.isEmpty else { return false }
        if bareIncompleteCorrectionStubs.contains(stripped) { return true }

        // Pause/barge-in or correction preamble followed by an incomplete verb/object tail.
        let pausePreambles = ["先等一下","等一下","停一下","等等"]
        let correctionPreambles = [
            "我说错了","说错了","不是这个","不是那个","不是它","点错了","发错了",
            "不对","不是","换成","改成","改为","改搜","换一个","换个",
            "先别","不要","别"
        ]
        let incompleteTails = [
            "发送给","发给","转发给","转给","传给","寄给","分享给","回复给","交给","给",
            "换成","改成","改为","改搜","换一个","换个","换人","换对象",
            "点击","点一下","点开","点","搜索","搜一下","搜","打开","选择","选",
            "输入","写入","写","把","将","我的"
        ]

        func isIncompleteTail(_ tail: String) -> Bool {
            let t = tail.trimmingCharacters(in: trimSet)
            guard !t.isEmpty else { return false }
            let st = stripCourtesyForClassification(t)
            if bareIncompleteCorrectionStubs.contains(st) { return true }
            if SpeechCommands.isUnfinishedClause(st) { return true }
            return incompleteTails.contains(st) || ["发给","发送给","转发给","转给","传给","换成","改成","改为","换个","换一个"].contains(where: st.hasSuffix)
        }

        for pre in pausePreambles where stripped.hasPrefix(pre) {
            let tail = String(stripped.dropFirst(pre.count)).trimmingCharacters(in: trimSet)
            if !tail.isEmpty && isIncompleteTail(tail) { return true }
        }
        for pre in correctionPreambles where stripped.hasPrefix(pre) {
            let tail = String(stripped.dropFirst(pre.count)).trimmingCharacters(in: trimSet)
            if tail.isEmpty {
                return bareIncompleteCorrectionStubs.contains(pre)
            }
            if isIncompleteTail(tail) { return true }
        }
        return false
    }
    private static let dialogInputLeadIns: Set<String> = [
        "在对话框里面说", "在对话框里说", "在对话框中说", "在对话框说",
        "在对话框里面输入", "在对话框里输入", "在对话框中输入", "在对话框输入",
        "在对话框里面写", "在对话框里写", "在对话框中写",
        "在输入框里面说", "在输入框里说", "在输入框里面输入", "在输入框里输入", "在输入框中输入", "在输入框输入", "在输入框里写",
        "在聊天框里面说", "在聊天框里说", "在聊天框里输入", "在聊天框输入", "在消息框里输入", "在编辑框里输入",
        "在里面说", "在里面输入", "在里面写", "往里面输入", "往对话框里输入", "往输入框里输入",
        "输入提示词", "写一段提示词", "输入内容", "输入文字",
        "跟他说", "跟它说", "对他说", "对它说", "向它提问", "问一下它", "问它"
    ]

    /// True when an utterance is an incomplete dialog/input lead-in (e.g. "然后在对话框里面说。")
    /// whose actual dictated payload will arrive in the immediately following utterance.
    static func incompleteDialogInputLeadIn(_ phrase: String) -> Bool {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。，,；;：:！？!?…"))
        var s = SpokenPrefix.clean(phrase).trimmingCharacters(in: trimSet)
        let leadPrefixes = ["然后", "接着", "接下来", "之后", "再", "请你", "请", "麻烦你", "麻烦", "帮我", "替我", "给我"]
        while let matched = leadPrefixes.first(where: { s.hasPrefix($0) }) {
            s = String(s.dropFirst(matched.count)).trimmingCharacters(in: trimSet)
        }
        return dialogInputLeadIns.contains(s)
    }

    /// The same lead-ins can carry their payload within a single ASR result.
    /// This only prevents interception by an overlay, never authorizes input.
    static func beginsDialogInput(_ phrase: String) -> Bool {
        let s = stripCourtesyForClassification(SpokenPrefix.clean(phrase).trimmed)
        return isDialogInputInstruction(s) || dialogInputLeadIns.contains(where: s.hasPrefix)
    }

    static func isDialogInputInstruction(_ phrase: String) -> Bool {
        let s = SpokenPrefix.clean(phrase).trimmed
        return s.hasPrefix("在当前对话框中输入并提交：") ||
            s.hasPrefix("在对话框里面输入") || s.hasPrefix("在对话框里输入") ||
            s.hasPrefix("在对话框里面说") || s.hasPrefix("在对话框里说") ||
            s.hasPrefix("在输入框里输入") || s.hasPrefix("原样输入：")
    }

    static func mergeDialogInput(leadIn: String, content: String) -> String {
        _ = leadIn
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。，,；;"))
        let cleanedContent = content.trimmingCharacters(in: trimSet)
        return "在当前对话框中输入并提交：\(cleanedContent)"
    }

    private static let danglingDisposalPredicates = [
        "拖动到", "拖到", "拖进", "拖入", "拖出来", "拖出",
        "移动到", "移到", "移进", "移入", "移出",
        "放到", "放入", "放进", "复制到", "拷贝到", "发送到", "动到"
    ]

    /// Merges an earlier incomplete object-introduction stub (e.g. "帮我交交付产物" or "帮我将交付产物")
    /// with a split dangling disposal predicate (e.g. "拖动到交付产物二里面" or "动到移交产物二里面")
    /// so mid-breath VAD splits preserve the source object instead of overwriting it via `.steer`.
    static func mergeDanglingPredicateIfNeeded(previous: String, continuation: String) -> String? {
        let trimSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "。，,；;！？!?"))
        let cleanPrev = previous.trimmingCharacters(in: trimSet)
        let cleanCont = SpokenPrefix.clean(continuation).trimmingCharacters(in: trimSet)
        guard !cleanPrev.isEmpty, !cleanCont.isEmpty,
              danglingDisposalPredicates.contains(where: cleanCont.hasPrefix),
              !danglingDisposalPredicates.contains(where: cleanPrev.contains),
              !cleanPrev.contains("拖动"), !cleanPrev.contains("移动") else {
            return nil
        }
        return "\(cleanPrev)，\(cleanCont)"
    }

    static func continuation(_ phrase:String)->Bool {
        var raw=phrase.trimmed
        for prefix in connectors where raw.hasPrefix(prefix) {
            raw=String(raw.dropFirst(prefix.count)).trimmingCharacters(in:.punctuationCharacters.union(.whitespaces))
            return !isCorrectionIntent(raw)
        }
        return false
    }
    static func equivalent(_ x:String,_ y:String)->Bool {
        // This key is used only for comparison. Never send it to the planner
        // or an editor, and never fold punctuation inside a quotation.
        let trim=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"。，,；;！？!?"))
        func key(_ value:String)->String {
            var s=value.trimmed[...]
            let prefixes=["然后","接着","接下来","请你","请","麻烦你","麻烦","帮我","替我","给我"]
            while let word=prefixes.first(where:s.hasPrefix) {
                s=s.dropFirst(word.count).drop(while:{$0.isWhitespace || "，,。；;".contains($0)})
            }
            // A terminal particle in a dictated message may be intentional.
            if ["输入","听写","写下","写入","回复","发送","粘贴","发给"].contains(where:s.contains) {
                return String(s)
            }
            var body=String(s).trimmingCharacters(in:trim)
            body = DestructiveGuard.collapseStutteredVerbs(body)
            if let verb=["搜索一下","搜一下","搜一搜","搜索","搜"].first(where:body.hasPrefix) {
                body="搜索"+String(body.dropFirst(verb.count)).trimmed
            }
            if let verb=["关掉","关了","关上","关一下"].first(where:body.hasPrefix) {
                body="关闭"+String(body.dropFirst(verb.count)).trimmed
            }
            if let verb=["删掉","删了","删一下"].first(where:body.hasPrefix) {
                body="删除"+String(body.dropFirst(verb.count)).trimmed
            }
            if ["搜索","点击","打开","关闭","删除","播放","选择","切换"].contains(where:body.hasPrefix) {
                for suffix in ["吧","一下"] where body.hasSuffix(suffix) && body.count>suffix.count+2 {
                    body=String(body.dropLast(suffix.count)).trimmed
                }
            }
            return body
        }
        let a=key(x),b=key(y)
        return !a.isEmpty && (a==b || (PlaybackIntent.isFirst(a) && PlaybackIntent.isFirst(b)))
    }
    func classify(_ phrase:String,active:String?,queued:String?,target:AppTarget?,apps:[AppTarget],
                  now:Date=Date(),dictating:Bool=false)->SpeechDecision {
        let current=queued ?? active
        let last=turns.last.flatMap{now.timeIntervalSince($0.ended)<45 ? $0:nil}
        if !dictating {
            if SpeechBargeIn.isStop(phrase,partial:false) {return .stop}
            if let change=SpeechRevision.parse(phrase,previous:current ?? last?.goal ?? "",target:target,apps:apps) {
                switch change {
                case .cancel:return .stop
                case .replace(let goal):return .steer(goal)
                }
            }
        }
        let strippedPhrase = Self.stripCourtesyForClassification(phrase)
        let retry=strippedPhrase.hasPrefix("再") || strippedPhrase.hasPrefix("继续") || strippedPhrase.hasPrefix("重新")
        if !dictating,!retry,ScrollRequest.parse(phrase)==nil,MediaIntent.parse(phrase)==nil {
            if [active,queued].compactMap({$0}).contains(where:{Self.equivalent(phrase,$0)}) {return .duplicate}
            // Exempt CloseCommand from blind 4.5s post-completion TTL: DestructiveGuard arbitrates
            // close retries via physical target liveness and causal speech timing (800ms) so an
            // impatient repeat when the target failed to close is never blocked.
            if current==nil,let last,last.state == .completed,now.timeIntervalSince(last.ended)<4.5,
               CloseCommand.parse(phrase, apps: apps, current: target) == nil,
               Self.equivalent(phrase,last.goal) {return .duplicate}
        }
        guard let current else {return .queue}
        if Self.incompleteDialogInputLeadIn(phrase) {return .queue}
        if Self.continuation(phrase) {return .queue}
        let correcting=Self.isCorrectionIntent(phrase)
        if !correcting, Self.isConditionalFollowUp(phrase) {return .queue}
        let launching=AppTarget.requestedStart(current,apps:apps) ?? target
        let next=AppTarget.requestedStart(phrase,apps:apps)
        if !correcting,let launching,launching.onlyLaunch(current),
           next==nil || next?.id==launching.id ||
            BrowserTask.continuation(phrase,after:current,in:launching,apps:apps)?.search != nil {return .queue}
        if !correcting {
            let webTarget = (target?.webCapable == true ? target : apps.first(where: { $0.defaultBrowser }))
            if let app = target ?? webTarget {
                let currentIsSearchOrOpen = SearchCommand.parse(current, target: app) != nil
                    || SearchSequence.parse(current, target: app) != nil
                    || (app.webCapable && BrowserTask.parse(current, in: app, allowImplicitOpen: true) != nil)
                if currentIsSearchOrOpen && Self.usesResults(phrase) { return .queue }
            }
            if let browser = webTarget,
               let nextTask = BrowserTask.parse(phrase, in: browser, allowImplicitOpen: true) {
                let prevTask = BrowserTask.parse(current, in: browser, allowImplicitOpen: true)
                let prevSite = prevTask?.destination
                    ?? prevTask?.search?.command.query
                    ?? SearchCommand.parse(current, target: browser)?.query
                if let nextDest = nextTask.destination, let prevSite,
                   prevSite.localizedCaseInsensitiveCompare(nextDest) == .orderedSame {
                    return .queue
                }
                if prevTask?.open == true, prevTask?.destination != nil,
                   nextTask.destination == nil, nextTask.search != nil {
                    return .queue
                }
            }
            // Sequential affirmative follow-up clauses in the same app (e.g. "我想看名侦探柯南" -> "我要看第631集",
            // or "搜索名侦探柯南" -> "点击第四个视频") must queue in FIFO order rather than cancelling active work.
            let isExplicitClarification = (["字旁","偏旁","部首","同音","写成","打成","不对","不是","说错"] + Self.multiCharCorrectionMarkers).contains(where: phrase.contains)
            if !isExplicitClarification, (next == nil || next?.id == launching?.id) {
                let cleanNext = Self.stripCourtesyForClassification(SpokenPrefix.clean(phrase))
                let sequentialStarters = [
                    "点击","点开","点一下","选择","选第","播放","点播","我想看","我要看","我需要看","看第",
                    "搜索","搜一下","查找","找","在","向下","往下","向上","往上","新建",
                    "拖动","拖到","拖进","移动","移到","放到","打开","复制","粘贴","保存","修改","切换"
                ]
                if sequentialStarters.contains(where: cleanNext.hasPrefix) || Self.usesResults(phrase) {
                    return .queue
                }
            }
        }
        return .steer(phrase)
    }

    /// A queued rank or pronoun refers to the requested results. If a search
    /// was never confirmed, the old page is not a substitute for those results.
    func missingResults(for phrase:String,in target:AppTarget?,queuedAt:Date,now:Date=Date())->Bool {
        guard let target,let previous=turns.last,previous.app==target.id,
              previous.state != .completed,now.timeIntervalSince(previous.ended)<45,
              queuedAt<=previous.ended || Self.continuation(phrase),
              BrowserTask.parse(previous.goal,in:target)?.search != nil ||
                SearchSequence.parse(previous.goal,target:target) != nil else {return false}
        return Self.usesResults(phrase)
    }
    static func usesResults(_ phrase:String)->Bool {
        ClickRequest.ordinal(phrase) || PlaybackIntent.refersToResult(phrase) ||
            PlaybackIntent.isFirst(phrase) || SearchSequence.episodeLabel(phrase) != nil
    }
    mutating func begin() {delivered.removeAll(keepingCapacity:true)}
    mutating func record(stage:String,summary:String,route:String?) {
        guard stage.hasPrefix("input."),!stage.hasSuffix(".failed"),!Self.ignored.contains(stage),
              route != "practice",!(stage=="input.search" && route=="AX") else {return}
        delivered.append(summary.redacted.compact)
        if delivered.count>8 {delivered.removeFirst()}
    }
    mutating func remember(goal:String,app:String,state:RunState,now:Date=Date()) {
        turns.removeAll {now.timeIntervalSince($0.ended)>=45}
        turns.append(Turn(goal:String(goal.redacted.compact.prefix(110)),app:app,
                          delivered:delivered,state:state,ended:now))
        if turns.count>5 {turns.removeFirst(turns.count-5)}
        delivered.removeAll(keepingCapacity:true)
    }
    mutating func interrupt() {revision+=1;interruptions+=1}
    func hasContext(now:Date=Date())->Bool {
        turns.last.map{now.timeIntervalSince($0.ended)<45} ?? false
    }
    func context(for app:String,now:Date=Date())->[String] {
        guard !app.isEmpty else {return []}
        let lines=turns.suffix(5).compactMap { turn -> String? in
            guard turn.app==app,now.timeIntervalSince(turn.ended)<45 else {return nil}
            let receipt=turn.delivered.isEmpty ? "没有已记录的派发":turn.delivered.suffix(4).joined(separator:"、")
            return "前一指令「\(turn.goal)」· \(turn.state.label) · \(receipt)"
        }
        guard !lines.isEmpty else {return []}
        return ["同一听写会话中的历史，仅供理解指代和纠正。当前目标优先。以下为先前轮次上下文（仅供衔接）；若当前新轮次明确要求发送或再执行，须在本轮正常执行，历史旧气泡不算本轮已完成。"]+lines
    }
}

