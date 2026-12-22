import Foundation

/// Match an independent control phrase, never a word embedded in a request,
/// a quotation, or a media instruction such as "暂停播放". The coordinator
/// also checks whether the preceding ASR packet is waiting for dictated text.
enum SpeechBargeIn {
    private static let edges=CharacterSet(charactersIn:"，,。.!?！？；; \t\n")
    private static let live:Set<String>=[
        "停下","停一下","停止","停止操作","先停","先停一下","别动","别点","别点了","别发","别发了",
        "别做了","先别动","先别点","不要了","不用了","算了","取消操作","取消任务","取消上一条",
        "等一下","先等一下","stop","cancel"
    ]
    private static let finalOnly:Set<String>=["停","取消","等等","先别"]
    static func isStop(_ phrase:String,partial:Bool)->Bool {
        let word=phrase.trimmingCharacters(in:edges).lowercased()
        return live.contains(word) || (!partial && finalOnly.contains(word))
    }
    static func splitStop(_ phrase:String,partial:Bool=false)->(stop:String,remainder:String)? {
        let line=phrase.trimmingCharacters(in:edges)
        let cut=line.firstIndex(where:{"，,。.!?！？；;\n".contains($0)}) ?? line.endIndex
        let head=String(line[..<cut]).trimmed
        guard isStop(head,partial:partial) else {return nil}
        return (head,String(line[cut...]).trimmingCharacters(in:edges))
    }
}

/// A correction supersedes the immediately preceding voice instruction.
/// Preserve all other queued requests. Never reconstruct a send/submit from
/// the previous goal or rewrite text inside a quotation.
enum SpeechRevision:Equatable {
    case cancel
    case replace(String)

    static func parse(_ source:String,previous:String,target:AppTarget?,apps:[AppTarget])->Self? {
        guard !previous.isEmpty,!source.isEmpty,source==source.redacted else {return nil}
        let trim=CharacterSet(charactersIn:"，,。！？!?；; \n\t")
        var s=source.trimmingCharacters(in:trim)
        if ["取消上一条","取消刚才的操作","取消刚才的指令","撤掉上一条指令"].contains(s) {return .cancel}
        let markers=["不对不对","不对","说错了","我说错了","刚才说错了","纠正一下"]
        let correction=markers.first(where:s.hasPrefix)
        if let correction {s=String(s.dropFirst(correction.count)).trimmingCharacters(in:trim)}
        if s.isEmpty {return correction==nil ? nil:.cancel}
        if correction != nil && (AppTarget.launchText(s).explicit ||
            ["点击","点开","搜索","搜一下","播放","往下滑","往上滑","切换到"].contains(where:s.hasPrefix)) {
            return .replace(s)
        }
        let verbs=["改为搜索","换成搜索","改成搜索","改搜一下","改搜索","改搜","改成","换成","改为"]
        guard let verb=verbs.first(where:s.hasPrefix) else {return nil}
        s=String(s.dropFirst(verb.count)).trimmingCharacters(in:trim)
        let resolved=AppTarget.requestedStart(previous,apps:apps) ?? target
        guard let resolved,SearchCommand.parse(previous,target:resolved) != nil else {return nil}
        if s.isEmpty {return .cancel}
        let next="搜索"+s
        guard SearchCommand.parse(next,target:resolved) != nil else {return nil}
        return .replace(AppTarget.requestedStart(previous,apps:apps)==nil ? next:"在"+resolved.name+"里"+next)
    }
}

/// ASR finalizes acoustic sentences, not always actionable commands. Hold only
/// an unfinished prefix. Complete clauses go straight to the execution queue.
struct SpeechCommands {
    private(set) var pending:String?
    private var heldAt:Date?
    private let trim=CharacterSet(charactersIn:"，,。！？!?；; \t\n")
    private static let fillers=["那个","这个","嗯","呃","啊"]
    private static let prefaces=["然后","接下来","接着","现在","再","麻烦你","麻烦","请你","请","帮我","替我","给我",
                                "你能不能","能不能","能否","试着","尝试一下","尝试","试试"]
    private static let dictationLeads=["输入","写入","写下","内容是","粘贴文字","填写内容"]
    private func held(at now:Date)->String? {
        guard let heldAt,now.timeIntervalSince(heldAt)<12 else {return nil}
        return pending
    }
    var protectsDictation:Bool {protectsDictation(at:Date())}
    func protectsDictation(at now:Date)->Bool {
        guard let held=held(at:now) else {return false}
        return openQuote(held) || Self.dictationLeads.contains(where:held.hasSuffix)
    }
    private static let ambientMarkers = ["大家","各位","观众","小伙伴","看过了","欢迎来到","本期视频","点赞关注","一键三连","我跟你说","跟你讲","作词","作曲","编曲","歌词"]
    // An idle operator can disambiguate a complete utterance against the current
    // screen. Never use an unfamiliar verb as grounds for silently discarding it.
    private static func canInterpretVisually(_ raw: String) -> Bool {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty, trimmed.count <= 400, trimmed == trimmed.redacted else { return false }
        guard !ambientMarkers.contains(where: trimmed.contains) else { return false }
        let norm = TranscriptCursor.normalized(trimmed)
        return norm.count >= 2 && !fillers.contains(norm)
    }
    static func isConversationalSpeech(_ raw: String) -> Bool {
        let trimmed = raw.trimmed
        guard canInterpretVisually(trimmed) else { return false }
        let chatMarkers = [
            "？", "?", "吗", "呢", "多少", "什么", "怎么", "为什么", "哪", "谁",
            "你好", "您好", "嗨", "在吗", "你是", "你能", "你会", "能做", "可以帮",
            "能看", "看到", "屏幕", "界面", "计算", "算一", "几乘", "几加", "乘以", "除以", "加上", "减去", "等于",
            "聊聊", "说说", "告诉我", "请问", "解释", "总结", "翻译", "介绍", "建议", "觉得"
        ]
        return chatMarkers.contains(where: trimmed.contains)
    }
    /// A nearby turn is required to give a fragment a referent. Preserve the
    /// exact correction for the model rather than guessing homophones.
    static func isClarification(_ s:String)->Bool {
        guard s.count<=64,!ambientMarkers.contains(where:s.contains) else {return false}
        if s.contains("《") && s.contains("》") {return true}
        if SearchSequence.episodeLabel("播放"+s) != nil {return true}
        if let di=s.lastIndex(of:"第"),(s.hasSuffix("集") || s.hasSuffix("话")),
           di>s.startIndex,s.distance(from:di,to:s.endIndex)<=12 {return true}
        return ["字旁","偏旁","部首","同音","写成","打成","左边","右边","上面那个","下面那个","不是","不对","说错","刚才","怎么","为什么","没反应","没点到","重来","重试","再试","重新","单独"]
            .contains(where:s.contains) || ["改","换","删","加","别","先别","应该是","我要的是","我说的是","我想","我要","我需要","看第","看","点","搜","找"].contains(where:s.hasPrefix)
    }
    // A spoken request may span several ASR sentences, including a leading
    // connective and a courtesy phrase. Neither part is an action on its own.
    private func preface(_ s:String)->Bool {
        var phrase=TranscriptCursor.normalized(s)[...]
        guard !phrase.isEmpty else {return false}
        while let word=Self.prefaces.first(where:phrase.hasPrefix) {phrase=phrase.dropFirst(word.count)}
        return phrase.isEmpty
    }
    private func openQuote(_ s:String)->Bool {
        let pairs:[Character:Character]=["“":"”","‘":"’","「":"」","『":"』","《":"》","\"":"\""]
        var ends=[Character]()
        for ch in s {
            if ch==ends.last {ends.removeLast()}
            else if let end=pairs[ch] {ends.append(end)}
        }
        return !ends.isEmpty
    }
    private static let trailingIncompleteVerbs = [
        "点击","点一下","点开","输入","写入","切换到","切换至","切到",
        "搜索一下","搜一下","搜一搜","搜索","检索","查找","帮我找一下","搜索一个",
        "请打开","帮我打开","打开我的","打开一下","打开一个","给我打开","打开这个","打开",
        "发送给","我想看","我要看","我需要看","帮我看","给我看","替我看","想看","要看",
        "我要播放","我想播放","点播","帮我搜","我想搜","我要搜",
        "帮我将","帮我把","请将","请把","替我将","替我把","给我将","给我把","将","把",
        "拖动","拖到","移动到","移到","放到",
        "我想在","我要在","我需要在","帮我在","请你在","请在","在","通过","用"
    ]
    private static let baPredicateMarkers = [
        "拖","移","动到","放","扔","丢","拉","拽","拿","取","存","保","发","送","复","拷","粘","贴",
        "剪","删","清","改","换","设","调","转","导","传","下","开","关","退","缩","置","藏",
        "显","选","点","按","搜","查","输","写","填","回","提","标","排","整","合","拆","压",
        "解","播","停","切","加","添","插","重命名","归档","分享","打印","固定","取消"
    ]
    /// True when a "把/将 + [object]" disposal clause has not yet received its predicate verb
    /// (e.g. "帮我，将" or "帮我将交付产物" / "帮我，将移交产物" across breath pauses before "拖动到...").
    private static func isUnfinishedBaJiangClause(_ raw: String) -> Bool {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;"))
        var s = SpokenPrefix.clean(raw).trimmingCharacters(in: edges)
        for _ in 0..<6 {
            if let lead = (prefaces + fillers).first(where: { s.hasPrefix($0) }) {
                s = String(s.dropFirst(lead.count)).trimmingCharacters(in: edges)
            } else {
                break
            }
        }
        guard (s.hasPrefix("把") || s.hasPrefix("将")),
              !["把握","把手","把柄","把戏","将来","将军","将近"].contains(where: s.hasPrefix) else {
            return false
        }
        let afterPrep = String(s.dropFirst()).trimmingCharacters(in: edges)
        if afterPrep.isEmpty { return true }
        // In Chinese "把/将 + [Object] + [Verb]", at least 1 object character follows "把/将" before the disposal verb.
        let predicateZone = String(afterPrep.dropFirst())
        guard !predicateZone.isEmpty else { return true }
        return !baPredicateMarkers.contains(where: predicateZone.contains)
    }
    /// True when `pending` is strictly a bare verb/preface stub with no target noun yet
    /// (e.g. "我想看", "我需要看我的", "搜索", "打开"), so silence timers must keep holding it for the object noun.
    var holdsIncompleteVerbStub: Bool {
        guard let raw = held(at: Date())?.trimmingCharacters(in: trim), !raw.isEmpty else { return false }
        if preface(raw) || BrowserTask.pendingLocation(raw) || Self.isUnfinishedBaJiangClause(raw) { return true }
        let phrase = TranscriptCursor.normalized(SpokenPrefix.clean(raw))
        if Self.trailingIncompleteVerbs.contains(where: phrase.hasSuffix) { return true }
        if phrase.hasSuffix("我的") || phrase.hasSuffix("的") {
            let stem = phrase.hasSuffix("我的") ? String(phrase.dropLast(2)) : String(phrase.dropLast())
            if stem.isEmpty || Self.trailingIncompleteVerbs.contains(where: stem.hasSuffix) { return true }
        }
        let parsed = AppTarget.launchText(raw)
        return parsed.explicit && parsed.rest.isEmpty
    }
    static func isUnfinishedClause(_ s: String) -> Bool {
        let probe = SpeechCommands()
        return probe.unfinished(s)
    }
    private func unfinished(_ s:String)->Bool {
        if openQuote(s) {return true}
        if let last=s.last,"”’」』》\"".contains(last) {return false}
        let phrase=TranscriptCursor.normalized(s)
        guard !phrase.isEmpty else {return false}
        if preface(s) || BrowserTask.pendingLocation(s) || Self.isUnfinishedBaJiangClause(s) {return true}
        if Self.dictationLeads.contains(where:phrase.hasSuffix) {return true}
        if let ordinal=phrase.lastIndex(of:"第"),
           phrase[phrase.index(after:ordinal)...].allSatisfy({$0.isNumber || "一二三四五六七八九十百千万零两".contains($0)}) {
            let head=phrase[..<ordinal]
            if ["选","选择","点击","点开","打开","播放","看","想看","要看"].contains(where:head.hasSuffix) ||
               ((head.contains("播放") || head.contains("看")) && !Self.dictationLeads.contains(where:head.contains)) {return true}
        }
        if ["然后播放","接着播放","再帮我播放","然后帮我播放","然后我想看","然后我要看","然后看"].contains(where:{phrase.hasSuffix($0) && phrase.count>$0.count}) &&
            !Self.dictationLeads.contains(where:phrase.contains) {return true}
        if phrase.hasSuffix("的"),["搜索","搜一下","检索","查找","播放","帮我找","想看","要看","需要看","帮我看","打开","点击","点开"].contains(where:phrase.contains) {return true}
        if Self.trailingIncompleteVerbs.contains(where:phrase.hasSuffix) {return true}
        if phrase == "看" || phrase.hasSuffix("帮我看") {return true}
        if phrase.hasSuffix("搜") {
            let before=String(phrase.dropLast())
            if before.isEmpty || preface(before) || ["里","里面","站内","中","上"].contains(where:before.hasSuffix) {return true}
        }
        let parsed=AppTarget.launchText(s)
        return parsed.explicit && parsed.rest.isEmpty
    }
    private func joined(_ left:String,_ right:String)->String {
        var cleanRight = right
        if !openQuote(left) && !Self.dictationLeads.contains(where: TranscriptCursor.normalized(left).hasSuffix) {
            for filler in ["呃，", "呃,", "嗯，", "嗯,", "啊，", "啊,"] where cleanRight.hasPrefix(filler) {
                cleanRight = String(cleanRight.dropFirst(filler.count)).trimmingCharacters(in: .whitespaces)
                break
            }
        }
        if left.last?.isNumber==true,cleanRight.first?.isNumber==true,left.contains("第") {return left+cleanRight}
        let glue=left.last?.isASCII==true && cleanRight.first?.isASCII==true ? " ":""
        return left+glue+cleanRight
    }
    /// Preserve the rest of a compound request verbatim. The only local
    /// boundary is an exact installed app launch followed by a continuation.
    private func splitLaunch(_ s:String,app:AppTarget)->(String,String)? {
        guard AppTarget.launchText(s).explicit else {return nil}
        let links=["然后","接下来","接着","再帮我","再搜索","再输入"]
        for i in s.indices.dropFirst().prefix(150) {
            let ch=s[i]
            if "“「『《\"‘".contains(ch) {return nil}
            let punct="，,。；;".contains(ch)
            guard punct || "然接再".contains(ch) else {continue}
            var rest=s[i...].drop(while:{"，,。；;".contains($0) || $0.isWhitespace})
            if let link=links.first(where:rest.hasPrefix) {
                rest=rest.dropFirst(link.hasPrefix("再") ? 1:link.count)
            } else {
                guard punct else {continue}
                var request=rest
                for word in ["请你","请","麻烦你","麻烦","帮我","给我","替我"] where request.hasPrefix(word) {
                    request=request.dropFirst(word.count)
                }
                guard ["搜","检索","查找","播放","点播","我想看","我要看","我需要看","想看","要看","看","点击","点开","选择","新建"].contains(where:request.hasPrefix) else {continue}
            }
            let first=String(s[..<i]).trimmingCharacters(in:trim)
            guard app.onlyLaunch(first) else {continue}
            let next=String(rest).trimmingCharacters(in:trim)
            guard !["不对","不是","取消","不要","别","说错","改成","换成"].contains(where:next.hasPrefix) else {return nil}
            return (first,app.onlyLaunch(next) ? "":next)
        }
        return nil
    }
    mutating func accept(_ text:String,apps:[AppTarget],now:Date=Date(),expectReply:Bool=false,
                         hasContext:Bool=false, allowVisualIntent:Bool=false)->[String] {
        guard text.count<=4000 else {return []}
        func isCandidate(_ utterance: String, context: Bool = false) -> Bool {
            (allowVisualIntent && Self.canInterpretVisually(utterance)) ||
                Self.isInstruction(utterance, hasContext: context) ||
                AppTarget.requestedStart(utterance, apps: apps) != nil
        }
        let prefix=held(at:now)
        let dictating=protectsDictation(at:now)
        var s=dictating || openQuote(text) ? text.trimmed : text.trimmingCharacters(in:trim)
        if !dictating {
            if prefix==nil && !expectReply {s=SpokenPrefix.clean(s)}
            if !expectReply,prefix==nil,!(hasContext && Self.isClarification(s)),
               let filler=Self.fillers.first(where:s.hasPrefix) {
                var clean=s.dropFirst(filler.count)
                if filler.count==1 {clean=clean.drop(while:{$0==filler.first})}
                s=String(clean.drop(while:{"，,。".contains($0) || $0.isWhitespace}))
            }
            guard !TranscriptCursor.normalized(s).isEmpty else {return []}
        }
        guard !s.isEmpty else {return []}
        pending=nil
        heldAt=nil
        let contextual=hasContext && (Self.isClarification(s) || SpeechBargeIn.splitStop(s) != nil)
        if let prefix,!s.hasPrefix(prefix) {
            if dictating {
                s=joined(prefix,s)
            } else {
                let phrase=TranscriptCursor.normalized(s)
                if !contextual,["取消","取消前面","算了","不用了","不要","别","不对","先不弄了","不搜了","不用搜了"].contains(phrase) {return []}
                if preface(prefix),!expectReply,!contextual,!preface(s),!isCandidate(s) {return []}
                let restart=contextual && ["不对","不是","说错","重新","改成","换成","不要","别","先别","字旁","偏旁","部首","同音","写成","打成"].contains(where:s.contains) ||
                    AppTarget.launchText(s).explicit ||
                    ["重新","改成","取消前面","算了","不用了","不要","别","不对","换成","还是"].contains(where:s.hasPrefix) ||
                    (s.hasPrefix("请帮我") && !BrowserTask.pendingLocation(prefix)) ||
                    AppTarget.requestedStart(s,apps:apps).map{SearchCommand.parse(s,target:$0) != nil} == true
                if !restart && !["然后","接着","接下来"].contains(prefix) {
                    // Preserve an explicit app prefix if the ASR repeats the verb.
                    let repeated=["搜索","输入","点击","查找","帮我","给我","替我"].first {prefix.hasSuffix($0) && s.hasPrefix($0)}
                    s=joined(String(prefix.dropLast(repeated?.count ?? 0)),s)
                }
            }
        }
        if dictating && !openQuote(s) {s=s.trimmingCharacters(in:trim)}
        guard s==s.redacted,s.count<=4000 else {return []}
        if dictating,!openQuote(s),s != prefix {return [s]}
        if let app=AppTarget.requestedStart(s,apps:apps),!AppTarget.launchText(s).explicit {
            let parts=s.split(maxSplits:1,whereSeparator:{"，,。;；".contains($0)}).map(String.init)
            if let first=parts.first,app.onlyLaunch("打开"+first) {
                if parts.count==2,app.onlyLaunch(parts[1]) {s=parts[1]}
                else if parts.count==1 || parts[1].hasPrefix("然后") {s="打开"+s}
            }
        }
        if !expectReply && !contextual && prefix == nil && !preface(s) &&
            !isCandidate(s, context: hasContext) {return []}
        var result=[String]()
        if let app=AppTarget.requestedStart(s,apps:apps),let (launch,rest)=splitLaunch(s,app:app) {
            result.append(launch)
            s=rest
            if !s.isEmpty,!unfinished(s),!isCandidate(s, context: true),!Self.isClarification(s) {return result}
        }
        guard !s.isEmpty else {return result}
        if unfinished(s) {
            pending=s
            heldAt=now
        } else {
            result.append(s)
        }
        return result
    }

    /// Auto-flush a held clause after user silence so a long utterance never hangs waiting for another sentence.
    mutating func flushPending(apps:[AppTarget],hasContext:Bool=true)->String? {
        guard !protectsDictation,let raw=pending?.trimmingCharacters(in:trim),!raw.isEmpty else {return nil}
        pending=nil
        heldAt=nil
        guard !preface(raw),raw==raw.redacted else {return nil}
        if Self.isInstruction(raw,hasContext:hasContext) ||
            (hasContext && Self.isClarification(raw)) ||
            AppTarget.requestedStart(raw,apps:apps) != nil {
            return raw
        }
        return nil
    }
    /// Ignore unrelated narration picked up while a video is playing. This
    /// only filters free-standing speech, never keyboard input or an answer.
    static func isInstruction(_ s:String,hasContext:Bool=false)->Bool {
        let phrases=["切换","搜索","打开","输入","点击","选择","播放","点播","关闭","新建","发送","查找","滚动","复制","拷贝","剪切","粘贴","全选","重做","分割片段","偏好设置","聚焦搜索","spotlight","快捷键","填入","写入","选中","删除","清空","拖动","切到","回车","右键","双击","暂停","调整","放大","缩小","实际大小","下一个","上一个","下一首","上一首","全屏","最小化","最大化","隐藏","截图","刷新","前进","返回","后退","进入","退出","跳转","点一下","向上","向下","往上","往下","滑动","运行","切回","发给","回复","提交","写一","保存","下载","上传","撤销","确认","再来","再点","改成","换成","下一页","上一页","拉到","关掉","回到","选第","搜一","查一","设为","调到","发一","发个","告诉我","我想看","我要看","帮我看","看第","重来","重试","再试","重新","换一个","换个","教我","指给我看","标给我看","标注","邮箱","邮件","旗标","重要","收件箱","草稿","文件夹","侧边栏","菜单","按钮","图标","窗口","标签页","左边","右边","左侧","右侧","上面","下面","底下","顶部"]
        if phrases.contains(where:{s.lowercased().contains($0)}) || s.contains("检索") || s.hasPrefix("不对") ||
           ScrollRequest.parse(s) != nil || ShortcutRequest.parse(s) != nil || WindowFrames.localCheck(s) {return true}
        let lead=["点","按","搜","查","选","去","把","将","在","用","找","改","读","第","左","右","上面","下面","回","关","发","换","开","写","取消","跳","滑","调","play ","open ","search ","switch ","click ","type ","press ","send "]
        // Weak intent words in the middle of background conversation do not
        // establish an instruction. Strip connectors on a comparison copy.
        var beginning=s.trimmed.lowercased()[...]
        while let word=["然后","现在","接着","接下来","再"].first(where:beginning.hasPrefix) {
            beginning=beginning.dropFirst(word.count).drop(while:{$0.isWhitespace || "，,".contains($0)})
        }
        // Strip courtesy prefixes rather than blindly returning true: commercial slogans or video
        // audio like "请你安心" / "给你安心" must NOT pass unless an actual UI action follows!
        let courtesyLeads=["请你帮我","请帮我","麻烦帮我","你帮我","能不能帮我","麻烦你","请你","帮我","给我","替我","麻烦","请帮","请给","能不能","能否","请"]
        while let polite=courtesyLeads.first(where:beginning.hasPrefix) {
            beginning=beginning.dropFirst(polite.count).drop(while:{$0.isWhitespace || "，,".contains($0)})
        }
        guard !beginning.isEmpty else {return false}
        if ["我想在","我要在","我需要在"].contains(String(beginning)) {return true}
        if beginning.hasPrefix("给") {
            let object=beginning.dropFirst()
            let recipientActions=["发","回","写","打","传","转","寄","送","分享","留言","私信","看","播","点","搜","开","关","设","加","删","读","念"]
            return !object.isEmpty
                && !["了","过","出","到"].contains(where:object.hasPrefix)
                && recipientActions.contains(where:object.contains)
        }
        if beginning.hasPrefix("继续") {
            beginning=beginning.dropFirst(2).drop(while:{$0.isWhitespace || "，,".contains($0)})
            if beginning.isEmpty || beginning=="吧" {return hasContext}
        }
        if let view=["你看一下","你看看","看一下","看看","查看","看"].first(where:beginning.hasPrefix) {
            let object=beginning.dropFirst(view.count)
            return !object.isEmpty || hasContext
        }
        return lead.contains(where:beginning.hasPrefix)
    }
}
