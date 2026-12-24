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
    private static let corrections=["不对","不是","说错了","我说错了","改成","改为","改搜","换成","纠正","不要","不用","先别","别再","改一下","重新"]
    private static let ignored:Set<String>=["input.skipped","input.inspect","input.wait"]
    private static let dialogInputLeadIns: Set<String> = [
        "在对话框里面说", "在对话框里说", "在对话框中说", "在对话框说",
        "在对话框里面输入", "在对话框里输入", "在对话框中输入", "在对话框输入",
        "在对话框里面写", "在对话框里写", "在对话框中写",
        "在输入框里面说", "在输入框里说", "在输入框里面输入", "在输入框里输入", "在输入框中输入", "在输入框输入", "在输入框里写",
        "在聊天框里面说", "在聊天框里说", "在聊天框里输入", "在消息框里输入", "在编辑框里输入",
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
            return !corrections.contains(where:raw.hasPrefix)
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
        let retry=phrase.hasPrefix("再") || phrase.hasPrefix("继续") || phrase.hasPrefix("重新")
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
        let correcting=Self.corrections.contains(where:phrase.hasPrefix)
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
            let isExplicitClarification = ["字旁","偏旁","部首","同音","写成","打成","不对","不是","说错","改成","换成","重新"].contains(where: phrase.contains)
            if !isExplicitClarification, (next == nil || next?.id == launching?.id) {
                let cleanNext = SpokenPrefix.clean(phrase).trimmed
                let sequentialStarters = [
                    "点击","点开","点一下","选择","选第","播放","点播","我想看","我要看","我需要看","看第",
                    "搜索","搜一下","查找","找","在","向下","往下","向上","往上","新建",
                    "拖动","拖到","拖进","移动","移到","放到","打开","复制","粘贴","保存"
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
        return ["同一听写会话中的历史，仅供理解指代和纠正。当前目标优先。对照最新画面检查已发生的操作，勿重放旧指令或再次发送。"]+lines
    }
}

