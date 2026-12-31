import Foundation

/// Match an independent control phrase, never a word embedded in a request,
/// a quotation, or a media instruction such as "暂停播放". The coordinator
/// also checks whether the preceding ASR packet is waiting for dictated text.
enum SpeechBargeIn {
    private static let edges=CharacterSet(charactersIn:"，,。.!?！？；; \t\n")
    private static let clauseDelimiters=CharacterSet(charactersIn:"，,。.!?！？；;\n")
    private static let live:Set<String>=[
        "停下","停一下","停下来","停止","停止操作","先停","先停一下","先停下",
        "快停","快停下","快停一下","停停停","别别别",
        "帮我停下","帮我停一下","请停一下","请停下","帮我取消","请取消","麻烦停一下","麻烦停下",
        "别动","别点","别点了","别发","别发了",
        "别滑了","别翻了","别划了","别滚了","别看了","别找了","别读了",
        "不要滑了","别往下滑了","别往上滑了","先别滑","先别翻页","先别划","先别滚",
        "停滑","停止滚动","停止翻页","停止浏览",
        "别做了","先别动","先别点","不要了","不用了","算了","取消操作","取消任务","取消上一条",
        "等一下","先等一下","stop","cancel"
    ]
    private static let finalOnly:Set<String>=["停","取消","等等","先别","我来","我自己来","让我来","我来吧"]
    private static let releaseCourtesyPrefixes:[String]=[
        "好的","好了","可以","现在","帮我","麻烦","okay","please","now","ok","好","请","先"
    ]
    private static let releaseNegationsCJK:[String]=[
        "别松","不要松","别放","不要放","先别松","先别放","继续按","按住",
        "别再","不能","不可以","千万别","先不要"
    ]
    private static let releaseNegationsASCII:[String]=[
        "don't","do not","dont","never","not yet","keep holding","hold on"
    ]
    private static let liveRelease:Set<String>=[
        "松手","松开","松开鼠标","松开左键","松开右键",
        "放手","放开","放开鼠标","放开左键","放开右键",
        "放下来","就放这","就放这儿","就放这里","放这里","放这儿",
        "松手吧","放开吧","松开吧",
        "松手了","松开了","放开了","放手了","就放这吧","放这里吧","放这儿吧",
        "let go","release","release mouse","drop it","let it go","release now"
    ]
    private static let selfContainedReleases:Set<String>=[
        "松开鼠标","放开鼠标","松开左键","松开右键","放开左键","放开右键",
        "就放这","就放这儿","就放这里","放这里","放这儿","放下来",
        "松手吧","放开吧","松开吧",
        "松手了","松开了","放开了","放手了","就放这吧","放这里吧","放这儿吧",
        "release mouse","let it go","release now"
    ]
    private static let releasePostVerbCJKQualifiers:[String]=[
        "之前","以前","之后","以后","的时候","的话","时","吗","呢"
    ]
    private static let releasePostVerbASCIIQualifiers:[String]=[
        "when","after","if","before","unless","notes"
    ]
    private static let finalOnlyRelease:Set<String>=["放下","drop"]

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

    private static func normalizeReleaseClause(_ phrase:String)->String {
        let trimmed=phrase.trimmingCharacters(in:edges)
            .replacingOccurrences(of:"’",with:"'")
            .replacingOccurrences(of:"‘",with:"'")
            .lowercased()
        var out=""
        var prevSpace=false
        for ch in trimmed {
            if ch.isWhitespace {
                if !prevSpace { out.append(" "); prevSpace=true }
            } else {
                out.append(ch)
                prevSpace=false
            }
        }
        return out
    }

    private static func isASCIIWordChar(_ ch:Character)->Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber || ch=="_")
    }

    private static func containsASCIIPhrase(_ text:String,phrases:[String])->Bool {
        for phrase in phrases {
            var searchStart=text.startIndex
            while let range=text[searchStart...].range(of:phrase) {
                let beforeOK = range.lowerBound == text.startIndex || !isASCIIWordChar(text[text.index(before:range.lowerBound)])
                let afterOK = range.upperBound == text.endIndex || !isASCIIWordChar(text[range.upperBound])
                if beforeOK && afterOK { return true }
                searchStart=range.upperBound
            }
        }
        return false
    }

    private static func matchesReleaseNegationInClause(_ norm:String)->Bool {
        releaseNegationsCJK.contains(where:{ norm.contains($0) }) ||
            containsASCIIPhrase(norm,phrases:releaseNegationsASCII)
    }

    /// Utterance-scoped release negation detector (used to poison partial releases when a speaker
    /// utters a negation before or around a release verb, e.g. "先别...松手", "don't...let go").
    static func containsReleaseNegation(_ phrase:String)->Bool {
        let norm=normalizeReleaseClause(phrase)
        guard !norm.isEmpty else {return false}
        if matchesReleaseNegationInClause(norm) {return true}
        if ["不要","先别"].contains(where:{ norm.contains($0) }) {return true}
        var idx=norm.startIndex
        while let range=norm[idx...].range(of:"别") {
            let prevChar:Character? = range.lowerBound > norm.startIndex ? norm[norm.index(before:range.lowerBound)] : nil
            let nextChar:Character? = range.upperBound < norm.endIndex ? norm[range.upperBound] : nil
            let benignPrev = prevChar.map { "特区个告分识性级类".contains($0) } ?? false
            let benignNext = nextChar.map { "的人".contains($0) } ?? false
            if !benignPrev && !benignNext {
                return true
            }
            idx=range.upperBound
        }
        return false
    }

    private static func startsWithReleaseQualifier(_ remainder:String)->Bool {
        let norm=normalizeReleaseClause(remainder)
        guard !norm.isEmpty else {return false}
        if releasePostVerbCJKQualifiers.contains(where:{ norm.hasPrefix($0) }) {
            return true
        }
        for word in releasePostVerbASCIIQualifiers where norm.hasPrefix(word) {
            let after=norm.dropFirst(word.count)
            if after.isEmpty || !isASCIIWordChar(after.first!) {
                return true
            }
        }
        return false
    }

    private static func stripReleaseCourtesy(_ s:String,maxPrefixes:Int=2)->String {
        var current=s[...]
        let sepChars=CharacterSet(charactersIn:"，,、.!！ \t")
        for _ in 0..<maxPrefixes {
            var matched=false
            for prefix in releaseCourtesyPrefixes where current.hasPrefix(prefix) {
                if prefix == "先", (current.hasPrefix("先别") || current.hasPrefix("先不")) {
                    continue
                }
                let isASCIIPrefix=prefix.allSatisfy(\.isASCII)
                let after=current.dropFirst(prefix.count)
                if isASCIIPrefix, let nextChar=after.first, isASCIIWordChar(nextChar) {
                    continue
                }
                let trimmedAfter=after.drop(while:{ ch in
                    ch.unicodeScalars.allSatisfy { sepChars.contains($0) }
                })
                if !trimmedAfter.isEmpty {
                    current=trimmedAfter
                    matched=true
                    break
                }
            }
            if !matched { break }
        }
        return String(current).trimmingCharacters(in:edges)
    }

    private static func isPureReleaseCourtesy(_ clause:String)->Bool {
        let norm=normalizeReleaseClause(clause)
        return releaseCourtesyPrefixes.contains(norm)
    }

    static func isRelease(_ phrase:String,partial:Bool)->Bool {
        let norm=normalizeReleaseClause(phrase)
        guard !norm.isEmpty else {return false}
        if matchesReleaseNegationInClause(norm) {return false}
        let core=stripReleaseCourtesy(norm,maxPrefixes:2)
        guard !core.isEmpty else {return false}
        if matchesReleaseNegationInClause(core) {return false}
        return liveRelease.contains(core) || (!partial && finalOnlyRelease.contains(core))
    }

    /// True for unambiguous self-contained release phrases (e.g. "松开鼠标", "就放这儿", "release now").
    static func isSelfContainedRelease(_ phrase:String)->Bool {
        let norm=normalizeReleaseClause(phrase)
        guard !norm.isEmpty, !containsReleaseNegation(norm) else {return false}
        let core=stripReleaseCourtesy(norm,maxPrefixes:2)
        if selfContainedReleases.contains(core) {return true}
        // Also handle comma-separated courtesy clauses ("好的，松开鼠标", "好的，现在，就放这儿")
        var slice=norm[...]
        for _ in 0..<2 {
            guard let cut=slice.firstIndex(where:{"，,。.!?！？；;\n".contains($0)}) else {break}
            let head=String(slice[..<cut]).trimmingCharacters(in:edges)
            guard isPureReleaseCourtesy(head) else {break}
            let rest=slice[cut...].drop(while:{"，,。.!?！？；;\n \t".contains($0)})
            let restCore=stripReleaseCourtesy(String(rest).trimmingCharacters(in:edges),maxPrefixes:2)
            if selfContainedReleases.contains(restCore) {return true}
            slice=rest
        }
        return false
    }

    /// True when `phrase` matches a bare release verb ("松手"/"松开"/"放手"/"放开"/"let go"/"release"/"drop it")
    /// without a trailing clause delimiter and NOT a self-contained release phrase.
    static func isBareUnterminatedRelease(_ phrase:String)->Bool {
        let trimmed=phrase.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !trimmed.isEmpty else {return false}
        if let last=trimmed.last, last.unicodeScalars.allSatisfy({ clauseDelimiters.contains($0) }) {
            return false
        }
        guard let split=splitRelease(trimmed,partial:true), split.remainder.isEmpty else {return false}
        return !isSelfContainedRelease(split.release)
    }

    private static func consumeOneReleaseSegment(from slice:Substring,partial:Bool)->(end:Substring.Index,rest:Substring)? {
        guard !slice.isEmpty else {return nil}
        func nextClause(_ sub:Substring)->(head:Substring,headEnd:Substring.Index,after:Substring) {
            let cut=sub.firstIndex(where:{"，,。.!?！？；;\n".contains($0)}) ?? sub.endIndex
            let after=sub[cut...].drop(while:{"，,。.!?！？；;\n \t".contains($0)})
            return (sub[..<cut],cut,after)
        }
        let c1=nextClause(slice)
        let h1=String(c1.head).trimmingCharacters(in:edges)
        if isRelease(h1,partial:partial) {
            return (c1.headEnd,c1.after)
        }
        // Handle up to 2 comma-separated courtesy clauses before a release phrase (e.g. "好的，松手", "好的，现在，松手").
        var cursorAfter=c1.after
        var prevWasCourtesy=isPureReleaseCourtesy(h1)
        for _ in 0..<2 where prevWasCourtesy && !cursorAfter.isEmpty {
            let next=nextClause(cursorAfter)
            let combined=String(slice[..<next.headEnd]).trimmingCharacters(in:edges)
            if isRelease(combined,partial:partial) {
                return (next.headEnd,next.after)
            }
            let nextHead=String(next.head).trimmingCharacters(in:edges)
            prevWasCourtesy=isPureReleaseCourtesy(nextHead)
            cursorAfter=next.after
        }
        return nil
    }

    static func splitRelease(_ phrase:String,partial:Bool=false)->(release:String,remainder:String)? {
        let line=phrase.trimmingCharacters(in:edges)
        guard !line.isEmpty else {return nil}
        guard let first=consumeOneReleaseSegment(from:line[...],partial:partial) else {return nil}
        var releaseEnd=first.end
        var remaining=first.rest
        while !remaining.isEmpty {
            guard let chained=consumeOneReleaseSegment(from:remaining,partial:partial) else {break}
            releaseEnd=chained.end
            remaining=chained.rest
        }
        let releaseText=String(line[..<releaseEnd]).trimmingCharacters(in:edges)
        let remainderText=String(remaining).trimmingCharacters(in:edges)
        if !remainderText.isEmpty && startsWithReleaseQualifier(remainderText) {
            return nil
        }
        return (releaseText,remainderText)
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
    static func isStandaloneFiller(_ text: String) -> Bool {
        fillers.contains(TranscriptCursor.normalized(text.trimmed))
    }
    private static let prefaces=["然后","接下来","接着","现在","再","麻烦你","麻烦","请你","请","帮我","替我","给我",
                                "你能不能","能不能","能否","试着","尝试一下","尝试","试试"]
    private static let dictationLeads=["输入","写入","写下","内容是","粘贴文字","填写内容"]
    private func held(at now:Date)->String? {
        guard let heldAt,now.timeIntervalSince(heldAt)<12 else {return nil}
        return pending
    }
    func hasActivePrefix(at now: Date = Date()) -> Bool { held(at: now) != nil }
    // A named on-screen reply is a complete noun even if a character in
    // its name can also be a verb. Only Session verifies that a reply exists.
    mutating func holdReplyReference(_ text: String, now: Date = Date()) {
        // Only called after matching the whole reference. A dictation
        // engine may have inserted a sentence boundary between two finals.
        pending = text.trimmingCharacters(in: trim.union(CharacterSet(charactersIn: ".")))
        heldAt = now
    }
    var protectsDictation:Bool {protectsDictation(at:Date())}
    func protectsDictation(at now:Date)->Bool {
        guard let held=held(at:now) else {return false}
        return openQuote(held) || Self.dictationLeads.contains(where:held.hasSuffix)
    }
    private static let ambientMarkers = ["大家","各位","观众","小伙伴","看过了","欢迎来到","本期视频","点赞关注","一键三连","我跟你说","跟你讲","作词","作曲","编曲","歌词"]
    nonisolated static func containsAmbientMarker(_ text: String) -> Bool {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty else { return false }
        return ambientMarkers.contains(where: trimmed.contains)
    }
    private static let pureExclamationInterjections: Set<String> = [
        "哎呀", "啊呀", "哈哈", "哈哈哈", "哈哈哈哈", "呵呵", "嗯嗯", "嗯",
        "哦", "哦哦", "哇", "哇塞", "哇哦", "啧", "啧啧", "唉", "哎", "诶",
        "卧槽", "我操", "我擦", "我靠", "我去", "我天", "天哪", "天呐", "好家伙", "牛逼"
    ]
    private static let pureExclamationReactions: Set<String> = [
        "真快", "真快啊", "真快呀", "好快", "好快啊", "好快呀", "太快了", "这么快", "那么快", "挺快的",
        "太慢了", "好慢", "好慢啊", "真慢",
        "真厉害", "好厉害", "太厉害了", "厉害", "厉害了", "厉害啊",
        "牛逼", "太牛了", "真牛", "好牛", "牛啊",
        "绝了", "太绝了", "真绝", "好家伙", "天哪", "天呐", "哇塞"
    ]
    private static let pureExclamationSortedInterjections: [String] = pureExclamationInterjections
        .sorted { $0.count > $1.count }

    private static let micTestExact: Set<String> = [
        "测麦", "试麦", "测一下麦", "试一下麦", "测试麦", "测试麦克风", "测一下麦克风", "试一下麦克风",
        "麦克风有声音吗", "麦克风正常吗", "收音正常吗",
        "在听吗", "你在听吗", "您在听吗", "在不在", "你在不在", "您在不在",
        "听见了吗", "听到了吗"
    ]
    private static let micTestGreetingLeads = ["哈喽", "你好", "您好", "喂", "嗨", "哎", "诶", "嗯", "呃", "啊"]
    private static let micTestActionBlocklist = [
        "屏幕", "画面", "上面", "下面", "看到", "看见", "看得到",
        "帮我", "给我", "替我", "请帮",
        "打开", "启动", "切换", "切到", "切回", "进入", "退出", "关闭", "关掉",
        "点击", "点一下", "点开", "搜索", "搜一下", "搜一搜", "搜", "查找", "查一下", "查", "检索",
        "播放", "点播", "暂停", "输入", "写入", "填入", "写下",
        "发送", "发给", "发消息", "回复", "转发", "删除", "删掉", "清空",
        "拖动", "拖到", "移动", "新建", "创建", "保存", "下载", "上传",
        "复制", "粘贴", "截图", "刷新", "滚动", "滑", "画", "剪", "登录", "登陆",
        "视频", "音乐", "歌曲", "网页", "页面"
    ]
    private static let micTestRegex = try? NSRegularExpression(
        pattern: #"^(?:你|您)?(?:现在)?(?:能|可以)?(?:听得见|听得到|听得清|听见|听到|听清)(?:我|我说话|我说的话|声音)?(?:了)?(?:吗|么|吧|呢|不|没|没有|嘛)?$"#
    )

    /// Matches short auditory / microphone presence checks (e.g. "听得到吧", "听得到我说话吧", "测麦", "在听吗")
    /// while strictly rejecting screen-observation questions, desktop manipulation verbs, and imperative leads.
    nonisolated static func isMicTestUtterance(_ text: String) -> Bool {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty, trimmed == trimmed.redacted else { return false }
        if trimmed.contains(where: { "“”「」『』《》\"".contains($0) }) { return false }
        let compact = String(trimmed.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard compact.count >= 2 && compact.count <= 16 else { return false }
        if AppTarget.launchText(trimmed).explicit { return false }
        if micTestActionBlocklist.contains(where: { trimmed.contains($0) || compact.contains($0) }) {
            return false
        }
        var candidate = compact
        for _ in 0..<2 {
            if let lead = micTestGreetingLeads.first(where: { candidate.hasPrefix($0) && candidate.count > $0.count + 1 }) {
                candidate = String(candidate.dropFirst(lead.count))
            } else {
                break
            }
        }
        if micTestExact.contains(candidate) || micTestExact.contains(compact) {
            return true
        }
        if candidate == "听到" || candidate == "听见" || candidate == "听清" {
            return false
        }
        if let regex = micTestRegex {
            let range = NSRange(location: 0, length: (candidate as NSString).length)
            if regex.firstMatch(in: candidate, range: range) != nil {
                return true
            }
        }
        return false
    }

    /// Matches standalone non-actionable exclamations / laughter / colloquial reactions
    /// (including compound `<interjection> + <reaction>` forms such as "卧槽，真快", "我去太快了", "哈哈真快"),
    /// NEVER matching confirmations or short commands ("好", "好了", "太好了", "好吧", "行", "可以", "对", "确定", "停", "发", "继续", "播放", "点暂停", "快点").
    nonisolated static func isPureExclamation(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "，,。！？!?；;…~～、·")))
        guard !trimmed.isEmpty else { return false }
        if trimmed.contains(where: { "“”「」『』《》\"".contains($0) }) { return false }
        let compact = String(trimmed.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard !compact.isEmpty, compact.count <= 14 else { return false }
        if pureExclamationInterjections.contains(compact) || pureExclamationReactions.contains(compact) {
            return true
        }
        if compact.count >= 2, compact.count <= 8,
           let first = compact.first, "哈呵嗯哦啧哇哎唉".contains(first),
           compact.allSatisfy({ $0 == first }) {
            return true
        }
        // Compound `<interjection> + <reaction>` (e.g. "卧槽真快", "我去太快了", "哈哈真快")
        for head in pureExclamationSortedInterjections where compact.hasPrefix(head) && compact.count > head.count {
            let tail = String(compact.dropFirst(head.count))
            if pureExclamationReactions.contains(tail) {
                return true
            }
            if (head.count >= 2 || tail.count >= 2) && pureExclamationInterjections.contains(tail) {
                return true
            }
        }
        // Repeated laugh/sigh prefix (e.g. "哈哈哈哈哈真快") + reaction
        if let first = compact.first, "哈呵哇哎唉".contains(first) {
            let runCount = compact.prefix(while: { $0 == first }).count
            if runCount >= 2 && runCount <= 8 && compact.count > runCount {
                let tail = String(compact.dropFirst(runCount))
                if pureExclamationReactions.contains(tail) {
                    return true
                }
            }
        }
        return false
    }

    private static let compoundShiNouns = [
        "小时","倒计时","计时","实时","定时","临时","超时","限时","同时","按时","准时","随时",
        "有时","那时","这时","当时","平时","暂时","即时","历时","耗时","工时","课时","学时",
        "时时","过时","适时","及时","应时","分时","全时","天时","岁时","四时","古时","旧时",
        "儿时","幼时","少时"
    ]
    private static let nonConditionalDangCompounds = [
        "当前","当然","当作","当成","当做","当地","当天","当时","当年","当面","当初",
        "当场","当中","当下","当心","当真","当选","当局","当即"
    ]
    private static let nonConditionalDengCompounds = [
        "等一下","等一会","等会儿","等会","等等","等待","等于","等级","等号","等分",
        "等同","等腰","等边","等比","等差","等我"
    ]
    private static let nonConditionalZhiYaoPrefixes = [
        "只要第","只要这","只要那","只要一","只要两","只要二","只要三","只要个","只要最"
    ]
    private static let titleOrQueryVerbLeads = [
        "搜索一下","搜一下","搜一搜","搜索","搜","查找","查一下","查询","查看",
        "播放","点播","输入","写入","写下","发送","发给","回复","打开","点击","点开",
        "我想看","我要看","帮我看","看看","看一下",
        "翻译","总结","删除","筛选","回到","恢复","清理","导出","复制","读一下","念一下"
    ]
    private static let conditionalEventPredicates = [
        "出现","变成","变为","变","完成","结束","加载","弹出","显示","提示","到达","进入",
        "开始","停止","播放","更新","刷新","收到","看到","检测到","跳出","亮起","消失",
        "下载","安装","满","好了","完","画面","屏幕","页面","弹窗","进度"
    ]
    private static let consequentBoundaryMarkers = [
        "的时候","之时","之后","以后","之前","以前","的话"
    ]
    private static let consequentLeadMarkers = [
        "就","再","直接","立刻","马上","赶紧","便","帮我","给我","替我","请你","请","麻烦",
        "然后","接着","告诉我","通知我","提醒我","叫我"
    ]
    private static let nonConsequentJiuWords = [
        "就快","就是","就算","就要","就近","成就","早就","就地","就位","就绪"
    ]
    private static let nonConsequentZaiWords = [
        "再见","再次","再度","再生","再三"
    ]

    private static func isDurationWait(_ s: String) -> Bool {
        guard s.hasPrefix("等") else { return false }
        let rest = s.dropFirst()
        guard !rest.isEmpty else { return false }
        let unitSuffixes = ["毫秒","分钟","秒钟","秒","分","会儿","会","下"]
        for unit in unitSuffixes where rest.hasSuffix(unit) {
            let num = rest.dropLast(unit.count)
            if !num.isEmpty && num.allSatisfy({ $0.isNumber || "一二三四五六七八九十百两几半".contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func conditionalOpenerMatch(_ s: String) -> String? {
        for opener in ["如果","要是","假如","倘若","一旦","每当","等到","直到"] where s.hasPrefix(opener) {
            return opener
        }
        if s.hasPrefix("只要"), !nonConditionalZhiYaoPrefixes.contains(where: s.hasPrefix) {
            return "只要"
        }
        if s.hasPrefix("当"), !nonConditionalDangCompounds.contains(where: s.hasPrefix) {
            return "当"
        }
        if s.hasPrefix("等"), !nonConditionalDengCompounds.contains(where: s.hasPrefix), !isDurationWait(s) {
            return "等"
        }
        return nil
    }

    private static func hasNonNounShiWithAction(in body: String) -> Bool {
        var idx = body.startIndex
        while let range = body[idx...].range(of: "时") {
            let prefixInclusive = String(body[..<range.upperBound])
            let after = String(body[range.upperBound...]).trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,")))
            if !after.isEmpty && !compoundShiNouns.contains(where: prefixInclusive.hasSuffix) {
                let actionStarters = ["就","帮","请","立","马","赶","直","点","暂","停","关","开","发","按","截","告","提","通","切","退","回","输","搜","播","删","保","复","滑","滚","选","别","不"]
                if actionStarters.contains(where: after.hasPrefix) {
                    return true
                }
            }
            idx = range.upperBound
        }
        return false
    }

    private static func isSingleClauseDanglingCondition(_ raw: String) -> Bool {
        let edgeSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;：:…"))
        var s = raw.trimmingCharacters(in: edgeSet)
        guard !s.isEmpty else { return false }
        if raw.contains("?") || raw.contains("？") || s.contains("什么时候") { return false }
        if s.hasSuffix("吗") || s.hasSuffix("呢") { return false }

        // Strip leading sequential connectors only (not desktop action verbs).
        let seqConnectors = ["然后","接着","接下来","再","而且","并且"]
        for _ in 0..<3 {
            if let conn = seqConnectors.first(where: s.hasPrefix) {
                let next = String(s.dropFirst(conn.count)).trimmingCharacters(in: edgeSet)
                if !next.isEmpty { s = next } else { break }
            } else { break }
        }
        // Strip leading courtesy prefixes if a conditional opener or monitoring noun follows.
        var stripped = s
        for _ in 0..<3 {
            if let polite = ["请你帮我","请帮我","麻烦你","请你","帮我","给我","替我","麻烦","请","你","先"].first(where: stripped.hasPrefix) {
                let next = String(stripped.dropFirst(polite.count)).trimmingCharacters(in: edgeSet)
                if !next.isEmpty { stripped = next } else { break }
            } else { break }
        }
        let target = (conditionalOpenerMatch(stripped) != nil || stripped.hasPrefix("画面") || stripped.hasPrefix("屏幕") || stripped.hasPrefix("在")) ? stripped : s
        let hasQueryTitleLead = titleOrQueryVerbLeads.contains(where: stripped.hasPrefix)

        // Pattern 1: Ends with a temporal/conditional clause terminator.
        for suffix in consequentBoundaryMarkers where target.hasSuffix(suffix) {
            guard !hasQueryTitleLead else { return false }
            let stem = String(target.dropLast(suffix.count)).trimmingCharacters(in: edgeSet)
            return stem.count >= 2
        }
        if target.hasSuffix("时") {
            guard !hasQueryTitleLead else { return false }
            guard !compoundShiNouns.contains(where: target.hasSuffix) else { return false }
            let stem = String(target.dropLast()).trimmingCharacters(in: edgeSet)
            guard stem.count >= 2 else { return false }
            if conditionalOpenerMatch(target) != nil || target.hasPrefix("在") ||
                conditionalEventPredicates.contains(where: stem.contains) {
                return true
            }
            return false
        }

        // Pattern 2: Starts with an explicit conditional/waiting opener and has NO consequent clause yet.
        guard let opener = conditionalOpenerMatch(target) else { return false }
        let body = String(target.dropFirst(opener.count)).trimmingCharacters(in: edgeSet)
        if body.isEmpty { return true }

        // Check if body already contains a temporal terminator followed by a consequent.
        for marker in consequentBoundaryMarkers {
            if let range = body.range(of: marker) {
                let after = String(body[range.upperBound...]).trimmingCharacters(in: edgeSet)
                if !after.isEmpty { return false }
            }
        }
        if hasNonNounShiWithAction(in: body) { return false }

        // Check if body contains a comma separating condition from an actionable consequent.
        if let comma = body.lastIndex(where: { "，,；;".contains($0) }) {
            let afterComma = String(body[body.index(after: comma)...]).trimmingCharacters(in: edgeSet)
            if !afterComma.isEmpty && !isSingleClauseDanglingCondition(afterComma) &&
                (isInstruction(afterComma) || consequentLeadMarkers.contains(where: afterComma.hasPrefix)) {
                return false
            }
        }

        // Check if body contains an explicit consequent introducer (with non-empty condition before it and action after it).
        for marker in consequentLeadMarkers {
            var searchStart = body.startIndex
            while let range = body[searchStart...].range(of: marker) {
                if range.lowerBound > body.startIndex {
                    let after = String(body[range.upperBound...]).trimmingCharacters(in: edgeSet)
                    if !after.isEmpty {
                        if marker == "就" {
                            let withJiu = String(body[range.lowerBound...])
                            if nonConsequentJiuWords.contains(where: withJiu.hasPrefix) {
                                searchStart = range.upperBound
                                continue
                            }
                        } else if marker == "再" {
                            let beforeZai = body[..<range.lowerBound]
                            let withZai = String(body[range.lowerBound...])
                            if beforeZai.hasSuffix("不") || beforeZai.hasSuffix("别") ||
                                nonConsequentZaiWords.contains(where: withZai.hasPrefix) {
                                searchStart = range.upperBound
                                continue
                            }
                        }
                        return false
                    }
                }
                searchStart = range.upperBound
            }
        }
        return true
    }

    /// True when `text` is a dangling conditional/temporal clause waiting for its consequent action
    /// (e.g. "画面出现399的时候", "当出现地铁跑酷时", "等下载完成之后", "如果画面变绿了").
    /// Strictly returns `false` for nouns/titles/questions ("打开倒计时", "24小时", "搜索花开的时候",
    /// "查一下什么时候下雨", "查看实时天气", "打开时钟", "看看几点了") and complete short replies.
    static func isDanglingCondition(_ text: String) -> Bool {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty else { return false }
        if isSingleClauseDanglingCondition(trimmed) { return true }
        // Also catch a trailing dangling subclause after a comma/semicolon (outside quotes/dictation),
        // e.g. "好的，当画面出现399的时候" — while keeping "当画面出现399的时候，帮我点暂停" false.
        guard !trimmed.contains("“"), !trimmed.contains("「"), !trimmed.contains("\"") else { return false }
        let normHead = TranscriptCursor.normalized(trimmed)
        if dictationLeads.contains(where: normHead.hasPrefix) { return false }
        if let lastSep = trimmed.lastIndex(where: { "，,；;".contains($0) }) {
            let tail = String(trimmed[trimmed.index(after: lastSep)...]).trimmed
            if !tail.isEmpty && isSingleClauseDanglingCondition(tail) {
                return true
            }
        }
        return false
    }

    // An idle operator can disambiguate a complete utterance against the current
    // screen. Never use an unfamiliar verb as grounds for silently discarding it.
    nonisolated static func canInterpretVisually(_ raw: String) -> Bool {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty, trimmed.count <= 400, trimmed == trimmed.redacted else { return false }
        guard !containsAmbientMarker(trimmed) else { return false }
        guard !isMicTestUtterance(trimmed) else { return false }
        guard !isPureExclamation(trimmed) else { return false }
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
        "发送给","发给","转发给","转给","传给","寄给","分享给","回复给","交给",
        "我想看","我要看","我需要看","帮我看","给我看","替我看","想看","要看",
        "我要播放","我想播放","点播","帮我搜","我想搜","我要搜",
        "帮我将","帮我把","请将","请把","替我将","替我把","给我将","给我把",
        "拖动","拖到","移动到","移到","放到",
        "我想在","我要在","我需要在","帮我在","请你在","请在","通过"
    ]
    private static let possessiveActionVerbs = [
        "登录","登陆","打开","查看","进入","切换","切到","连接","绑定","编辑","修改",
        "找","查","看","搜索","搜","播放","点击","点开","点","选择","选","关闭",
        "删除","保存","发送","发给","回复","整理","同步","展示","显示"
    ]
    private static let danglingTrailingShortCompleteReplies: Set<String> = [
        "是的", "不是", "没有", "对的", "好的", "可以", "确定", "继续", "行", "不对", "不在", "没了", "好了"
    ]
    private static let danglingTrailingExcludedShiCompounds = [
        "是的", "不是", "就是", "真是", "总是", "还是", "倒是", "正是", "却是", "只是",
        "或是", "凡是", "若是", "要是", "即是", "全是", "老是", "求是", "自以为是"
    ]
    private static let danglingTrailingExcludedDirectionCompounds: [Character: [String]] = [
        "向": ["方向", "走向", "风向", "倾向", "意向", "动向", "去向", "流向", "取向", "导向", "靶向", "横向", "纵向", "竖向", "单向", "双向", "多向", "正向", "反向", "逆向", "顺向", "面向", "志向", "航向", "朝向", "指向", "投向", "一向", "素向", "内向", "外向", "全向", "同向", "异向", "偏向"],
        "往": ["来往", "交往", "以往", "过往", "向往", "前往", "通往", "神往", "勇往", "既往", "往往", "独往"],
        "朝": ["唐朝", "宋朝", "明朝", "清朝", "汉朝", "元朝", "晋朝", "隋朝", "商朝", "周朝", "秦朝", "夏朝", "王朝", "前朝", "本朝", "历朝", "今朝", "一朝", "南北朝", "六朝", "盛朝"]
    ]
    private static let danglingTrailingExcludedZaiCompounds = [
        "现在", "正在", "存在", "实在", "内在", "外在", "所在", "自在", "健在", "潜在", "不在", "还在", "都在"
    ]
    private static let danglingTrailingNonDanglingCommandPrefixes = [
        "搜索", "查一下", "查找", "搜一下", "搜一搜", "查看",
        "输入", "打字", "写上", "写一下", "写下", "写入",
        "点击", "点一下", "选择", "选", "打开", "启动",
        "往左", "往右", "往上", "往下", "调整", "算一下"
    ]
    private static let danglingShiInterrogativeFrames = [
        "为什么", "怎么", "为啥", "为何", "到底", "究竟"
    ]
    private static let danglingShiSubjectSuffixes = [
        "界面", "页面", "颜色", "背景", "状态", "气泡", "字幕", "弹幕", "弹窗", "窗口", "画面", "屏幕"
    ]
    private static let danglingDirectionLeadFrames = [
        "把", "将", "帮我", "给我", "请你", "字幕", "气泡", "弹窗", "弹幕", "浮窗", "回复框", "提示框"
    ]
    private static let danglingCourtesyPrefixes = [
        "然后", "接着", "接下来", "现在", "再", "麻烦你", "麻烦", "请你", "请",
        "你帮我", "你给我", "你能不能", "你可不可以", "能不能", "可不可以", "能否",
        "帮我", "替我", "给我", "你", "先"
    ]
    private static let danglingBaDemonstratives: Set<String> = [
        "这个", "那个", "这", "那", "它", "他", "她", "这些", "那些",
        "这里", "那里", "这儿", "那儿", "这条", "那条", "这块", "那块", "这段", "那段",
        "刚才那个", "刚刚那个", "上面那个", "下面那个", "左边那个", "右边那个", "我的", "你的"
    ]
    private static let danglingBaAssistantNouns = [
        "回复气泡", "对话气泡", "回复弹窗", "悬浮弹窗", "悬浮框", "悬浮窗",
        "提示框", "回答框", "回复框", "浮窗", "弹窗", "气泡", "字幕", "弹幕"
    ]

    private nonisolated static func stripDanglingLeadingCourtesies(_ normalized: String) -> Substring {
        var s = normalized[...]
        for _ in 0..<6 {
            guard let lead = danglingCourtesyPrefixes.first(where: { word in
                guard s.hasPrefix(word) else { return false }
                if word == "先", s.hasPrefix("先别") || s.hasPrefix("先不") { return false }
                return true
            }) else { break }
            s = s.dropFirst(lead.count)
        }
        return s
    }

    private nonisolated static func isIncompleteDisposalObject(_ normalized: String) -> Bool {
        let s = stripDanglingLeadingCourtesies(normalized)
        guard (s.hasPrefix("把") || s.hasPrefix("将")),
              !["把握", "把手", "把柄", "把戏", "将来", "将军", "将近"].contains(where: s.hasPrefix) else {
            return false
        }
        let remainder = String(s.dropFirst())
        if danglingBaDemonstratives.contains(remainder) {
            return true
        }
        for demo in ["这个", "那个", "这", "那", "你的", "刚才的", "刚刚的", "刚才那个", "上面那个", "下面那个"] where remainder.hasPrefix(demo) {
            let noun = String(remainder.dropFirst(demo.count))
            if danglingBaAssistantNouns.contains(noun) {
                return true
            }
        }
        return false
    }

    private nonisolated static func isPureCourtesyLeadBeforeBaOrGei(_ stem: String) -> Bool {
        let rest = stripDanglingLeadingCourtesies(stem)
        guard rest.isEmpty else { return false }
        let explicitPolite = ["帮我", "请你", "麻烦你", "麻烦", "给我", "替我", "请", "你"]
        return explicitPolite.contains(where: stem.contains)
    }

    /// True ONLY for high-precision, unmistakably dangling mid-predicate endings
    /// (e.g. "为什么你的界面是", "怎么这个页面是", "帮我把这个", "把这个字幕往", "帮我把", "看起来好像")
    /// so partial holds never stall complete Chinese commands (e.g. "搜索夏朝", "搜索加勒比",
    /// "查看纵横比", "用这把", "这才对", "还没到", "他还在", "看起来很像", "这里有", "点击头像", "开始录像").
    nonisolated static func isDanglingTrailingPredicate(_ text: String) -> Bool {
        let rawTrimmed = text.trimmed
        guard !rawTrimmed.isEmpty else { return false }
        if SpeechBargeIn.isStop(rawTrimmed, partial: true)
            || SpeechBargeIn.splitStop(rawTrimmed, partial: true) != nil
            || SpeechBargeIn.isRelease(rawTrimmed, partial: true)
            || SpeechBargeIn.splitRelease(rawTrimmed, partial: true) != nil {
            return false
        }
        if isPureExclamation(rawTrimmed) || isMicTestUtterance(rawTrimmed) {
            return false
        }
        let trailingSoft = CharacterSet.whitespacesAndNewlines
            .union(CharacterSet(charactersIn: "，,。？?…、.·"))
        let stripped = rawTrimmed.trimmingCharacters(in: trailingSoft)
        guard !stripped.isEmpty else { return false }
        if let last = stripped.last, "”’」』》\"'!！".contains(last) {
            return false
        }
        let normalized = TranscriptCursor.normalized(stripped)
        guard normalized.count >= 3, !danglingTrailingShortCompleteReplies.contains(normalized) else {
            return false
        }
        // 1. Clearly incomplete disposal object ("帮我把这个", "将那个", "把这个字幕")
        if isIncompleteDisposalObject(normalized) {
            return true
        }
        // Exclude explicit search / dictation / navigation commands up front to guarantee 0ms false stalls.
        let strippedCommandHead = stripDanglingLeadingCourtesies(normalized)
        if danglingTrailingNonDanglingCommandPrefixes.contains(where: { normalized.hasPrefix($0) || strippedCommandHead.hasPrefix($0) }) {
            return false
        }
        guard let lastChar = normalized.last else { return false }
        let stem = String(normalized.dropLast())
        guard !stem.isEmpty else { return false }
        switch lastChar {
        case "是":
            if danglingTrailingExcludedShiCompounds.contains(where: normalized.hasSuffix) {
                return false
            }
            return danglingShiInterrogativeFrames.contains(where: stem.contains)
                || danglingShiSubjectSuffixes.contains(where: stem.hasSuffix)
        case "往", "向", "朝":
            if let excluded = danglingTrailingExcludedDirectionCompounds[lastChar],
               excluded.contains(where: normalized.hasSuffix) {
                return false
            }
            return danglingDirectionLeadFrames.contains(where: stem.contains)
        case "把":
            if isPureCourtesyLeadBeforeBaOrGei(stem) {
                return true
            }
            return stem.contains("怎么还没") || stem.contains("为什么还没")
        case "给":
            return isPureCourtesyLeadBeforeBaOrGei(stem)
        case "像":
            return normalized.hasSuffix("好像") || normalized.hasSuffix("就像")
        case "在":
            if danglingTrailingExcludedZaiCompounds.contains(where: normalized.hasSuffix) {
                return false
            }
            return danglingShiInterrogativeFrames.contains(where: stem.contains)
        default:
            return false
        }
    }

    /// True when `raw` ends in a dangling preposition or verb+possessive tail
    /// (e.g. "然后给", "帮我给", "登录一下我的", "把那个") without falsely matching nouns or short replies.
    private static func isDanglingPrepositionOrPossessive(_ raw: String) -> Bool {
        let phrase = TranscriptCursor.normalized(SpokenPrefix.clean(raw))
        guard !phrase.isEmpty else { return false }
        // Dangling "给" after optional connectors/prefaces (e.g. "然后给", "帮我给", "给"), never nouns like "打开补给".
        var stripped = phrase[...]
        let stripLeads = ["然后","接着","接下来","再","麻烦你","麻烦","请你","请","帮我","替我","给我","你能不能","能不能","能否","先"]
        while let word = stripLeads.first(where: stripped.hasPrefix) {
            stripped = stripped.dropFirst(word.count)
        }
        if stripped == "给" { return true }
        // Dangling possessive tail after an action verb (e.g. "登录一下我的", "查看我的").
        for poss in ["我的","你的","他的","她的"] where phrase.hasSuffix(poss) {
            var stem = String(phrase.dropLast(poss.count))
            for soft in ["一下","下","一个"] where stem.hasSuffix(soft) {
                stem = String(stem.dropLast(soft.count))
                break
            }
            if !stem.isEmpty && possessiveActionVerbs.contains(where: stem.hasSuffix) {
                return true
            }
        }
        return false
    }
    private static let baPredicateMarkers = [
        "拖","移","动到","放","扔","丢","拉","拽","拿","取","存","保","发","送","复","拷","粘","贴",
        "剪","删","清","改","换","设","调","转","导","传","下","开","关","退","缩","置","藏",
        "显","选","点","按","搜","查","输","写","填","回","提","标","排","整","合","拆","压",
        "解","播","停","切","加","添","插","重命名","归档","分享","打印","固定","取消"
    ]
    private static func baJiangObjectRemainder(_ raw: String) -> String? {
        let edges = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;"))
        var s = SpokenPrefix.clean(raw).trimmingCharacters(in: edges)
        for _ in 0..<6 {
            if let lead = (prefaces + fillers).first(where: { s.hasPrefix($0) }) {
                s = String(s.dropFirst(lead.count)).trimmingCharacters(in: edges)
            } else {
                break
            }
        }
        if s.hasPrefix("先"), !s.hasPrefix("先别"), !s.hasPrefix("先不") {
            let afterXian = String(s.dropFirst()).trimmingCharacters(in: edges)
            if afterXian.hasPrefix("把") || afterXian.hasPrefix("将") {
                s = afterXian
            }
        }
        guard (s.hasPrefix("把") || s.hasPrefix("将")),
              !["把握","把手","把柄","把戏","将来","将军","将近"].contains(where: s.hasPrefix) else {
            return nil
        }
        return String(s.dropFirst()).trimmingCharacters(in: edges)
    }
    /// True when a "把/将 + [object]" disposal clause has not yet received its predicate verb
    /// (e.g. "帮我，将" or "帮我将交付产物" / "帮我，将移交产物" across breath pauses before "拖动到...").
    private static func isUnfinishedBaJiangClause(_ raw: String) -> Bool {
        guard let afterPrep = baJiangObjectRemainder(raw) else { return false }
        if afterPrep.isEmpty { return true }
        // In Chinese "把/将 + [Object] + [Verb]", at least 1 object character follows "把/将" before the disposal verb.
        let predicateZone = String(afterPrep.dropFirst())
        guard !predicateZone.isEmpty else { return true }
        return !baPredicateMarkers.contains(where: predicateZone.contains)
    }
    /// True when an unfinished "把/将 + [object]" clause already has a substantive object/remainder
    /// (e.g. "帮我将移交产物", "把那个文件") rather than a bare "把"/"将" preposition stub.
    static func isSubstantiveBaJiangClause(_ raw: String) -> Bool {
        guard isUnfinishedBaJiangClause(raw), let afterPrep = baJiangObjectRemainder(raw) else { return false }
        return !afterPrep.isEmpty && !["的", "我的", "你的", "他的", "她的"].contains(afterPrep)
    }
    private static let bareIncompleteCorrectionStubs: Set<String> = [
        "换成", "改成", "改为", "改搜", "换个", "换一个", "换人", "换对象",
        "别发", "不要发", "先别发", "别发给", "不要发给", "先别发给"
    ]
    /// Non-recursive detector for bare incomplete correction stubs (e.g. "换成", "不对，改成", "先别发")
    /// so `SpeechCommands.accept` holds them for the replacement target instead of emitting prematurely.
    static func isIncompleteCorrectionStub(_ raw: String) -> Bool {
        let edgeSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;…"))
        var s = SpokenPrefix.clean(raw).trimmingCharacters(in: edgeSet)
        guard !s.isEmpty else { return false }
        let leads = [
            "我说错了", "说错了", "不对不对", "不对", "先等一下", "等一下", "停一下", "等等",
            "然后", "接着", "接下来", "再", "请你帮我", "请帮我", "麻烦你", "请你", "帮我", "替我", "给我", "麻烦", "请", "先"
        ]
        for _ in 0..<4 {
            var matched = false
            for lead in leads where s.hasPrefix(lead) {
                if lead == "先", (s.hasPrefix("先别") || s.hasPrefix("先等")) { continue }
                let next = String(s.dropFirst(lead.count)).trimmingCharacters(in: edgeSet)
                if !next.isEmpty {
                    s = next
                    matched = true
                    break
                }
            }
            if !matched { break }
        }
        return bareIncompleteCorrectionStubs.contains(s)
    }
    /// True when `pending` is strictly a bare verb/preface stub with no target noun yet
    /// (e.g. "我想看", "我需要看我的", "搜索", "打开", "换成"), so silence timers must keep holding it for the object noun.
    var holdsIncompleteVerbStub: Bool {
        guard let raw = held(at: Date())?.trimmingCharacters(in: trim), !raw.isEmpty else { return false }
        if preface(raw) || BrowserTask.pendingLocation(raw) || Self.isUnfinishedBaJiangClause(raw) ||
            Self.isDanglingCondition(raw) || Self.isDanglingPrepositionOrPossessive(raw) ||
            Self.isIncompleteCorrectionStub(raw) { return true }
        let phrase = TranscriptCursor.normalized(SpokenPrefix.clean(raw))
        if Self.trailingIncompleteVerbs.contains(where: phrase.hasSuffix) { return true }
        if phrase.hasSuffix("我的") || phrase.hasSuffix("的") {
            let stem = phrase.hasSuffix("我的") ? String(phrase.dropLast(2)) : String(phrase.dropLast())
            if stem.isEmpty || Self.trailingIncompleteVerbs.contains(where: stem.hasSuffix) { return true }
        }
        let parsed = AppTarget.launchText(raw)
        return parsed.explicit && parsed.rest.isEmpty
    }
    var isSubstantiveBaJiangClause: Bool {
        guard let raw = held(at: Date())?.trimmingCharacters(in: trim), !raw.isEmpty else { return false }
        return Self.isSubstantiveBaJiangClause(raw)
    }
    /// True when `pending` is strictly a bare incomplete stub (e.g. "打开", "发给", "换成", "帮我，将",
    /// dangling condition, or bare preface) with no substantive object yet, so silence/end flush stays Fail-Closed.
    var holdsBareIncompleteStubOnly: Bool {
        guard let raw = held(at: Date())?.trimmingCharacters(in: trim), !raw.isEmpty else { return false }
        if Self.isSubstantiveBaJiangClause(raw) { return false }
        return holdsIncompleteVerbStub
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
        if preface(s) || BrowserTask.pendingLocation(s) || Self.isUnfinishedBaJiangClause(s) ||
            Self.isDanglingCondition(s) || Self.isDanglingPrepositionOrPossessive(s) ||
            Self.isIncompleteCorrectionStub(s) {return true}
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
        if let matchedVerb = Self.trailingIncompleteVerbs.first(where: { phrase.hasSuffix($0) }) {
            // A complete conditional clause ("等下载完成之后帮我打开", "当按钮亮起时帮我点击")
            // supplies the implicit object referent from the condition clause itself.
            let conditionalReferentVerbs: Set<String> = [
                "打开","帮我打开","请打开","给我打开","打开一下","点击","点一下","点开"
            ]
            if !(conditionalReferentVerbs.contains(matchedVerb) && SpeechSteering.isConditionalFollowUp(s)) {
                return true
            }
        }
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
    func splitLaunch(_ s:String,app:AppTarget)->(String,String)? {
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
                guard ["搜","检索","查找","播放","点播","我想看","我要看","我需要看","想看","要看","看","点击","点开","选择","新建","圈","框","标","高亮"].contains(where:request.hasPrefix) ||
                      AssistantSurface.isIndependent(String(request)) else {continue}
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
            if prefix==nil && !expectReply && Self.isPureExclamation(s) {return []}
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
                if preface(prefix),!expectReply,!contextual,!preface(s),!Self.isDanglingCondition(s),!isCandidate(s) {return []}
                let prefixIsDanglingCondition = Self.isDanglingCondition(prefix)
                let prefixIsSubstantiveBaJiang = Self.isSubstantiveBaJiangClause(prefix)
                let sStartsWithConnector = ["然后","接着","接下来"].contains(where:s.hasPrefix)
                let prefixPhrase = TranscriptCursor.normalized(SpokenPrefix.clean(prefix))
                let prefixIsTrailingIncompleteStub = !prefixIsDanglingCondition && !prefixIsSubstantiveBaJiang && (
                    Self.trailingIncompleteVerbs.contains(where: prefixPhrase.hasSuffix) ||
                    BrowserTask.pendingLocation(prefix) ||
                    Self.isUnfinishedBaJiangClause(prefix) ||
                    Self.isDanglingPrepositionOrPossessive(prefix) ||
                    Self.isIncompleteCorrectionStub(prefix) ||
                    AppTarget.launchText(prefix).explicit
                )
                let explicitPivot = !sStartsWithConnector && prefixIsTrailingIncompleteStub && (
                    AppTarget.launchText(s).explicit ||
                    AppTarget.requestedStart(s,apps:apps).map{SearchCommand.parse(s,target:$0) != nil} == true
                )
                let restart=contextual && ["不对","不是","说错","重新","改成","换成","不要","别","先别","字旁","偏旁","部首","同音","写成","打成"].contains(where:s.contains) ||
                    explicitPivot ||
                    ["重新","改成","取消前面","算了","不用了","不要","别","不对","换成","还是"].contains(where:s.hasPrefix) ||
                    (s.hasPrefix("请帮我") && !BrowserTask.pendingLocation(prefix) && !prefixIsDanglingCondition && !prefixIsSubstantiveBaJiang)
                if !restart {
                    if prefixIsDanglingCondition {
                        s = "\(prefix)，\(s)"
                    } else {
                        // Preserve an explicit app prefix if the ASR repeats the verb.
                        let repeated=["搜索","输入","点击","查找","帮我","给我","替我"].first {prefix.hasSuffix($0) && s.hasPrefix($0)}
                        s=joined(String(prefix.dropLast(repeated?.count ?? 0)),s)
                    }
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
            !Self.isDanglingCondition(s) && !Self.isDanglingPrepositionOrPossessive(s) &&
            !Self.isIncompleteCorrectionStub(s) &&
            !isCandidate(s, context: hasContext) {return []}
        var result=[String]()
        if let app=AppTarget.requestedStart(s,apps:apps),let (launch,rest)=splitLaunch(s,app:app) {
            result.append(launch)
            s=rest
            if AssistantSurface.isIndependent(s) { return [launch, s] }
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
    mutating func flushPending(apps:[AppTarget],hasContext:Bool=true,allowVisualIntent:Bool=false)->String? {
        guard !protectsDictation,let raw=pending?.trimmingCharacters(in:trim),!raw.isEmpty else {return nil}
        let bareStub=holdsBareIncompleteStubOnly
        pending=nil
        heldAt=nil
        guard !preface(raw),!bareStub,raw==raw.redacted else {return nil}
        if (allowVisualIntent && Self.canInterpretVisually(raw)) ||
            Self.isInstruction(raw,hasContext:hasContext) ||
            (hasContext && Self.isClarification(raw)) ||
            AppTarget.requestedStart(raw,apps:apps) != nil {
            return raw
        }
        return nil
    }
    /// Ignore unrelated narration picked up while a video is playing. This
    /// only filters free-standing speech, never keyboard input or an answer.
    static func isInstruction(_ s:String,hasContext:Bool=false,forReplyDisplay:Bool=false)->Bool {
        let phrases=["切换","搜索","打开","输入","点击","选择","播放","点播","关闭","新建","发送","查找","滚动","复制","拷贝","剪切","粘贴","全选","重做","分割片段","偏好设置","聚焦搜索","spotlight","快捷键","填入","写入","选中","删除","清空","拖动","切到","回车","右键","双击","暂停","调整","放大","缩小","实际大小","下一个","上一个","下一首","上一首","全屏","最小化","最大化","隐藏","截图","刷新","前进","返回","后退","进入","退出","跳转","点一下","向上","向下","往上","往下","滑动","运行","切回","发给","提交","写一","保存","下载","上传","撤销","确认","再来","再点","改成","换成","下一页","上一页","拉到","关掉","回到","选第","搜一","查一","设为","调到","发一","发个","我想看","我要看","帮我看","看第","重来","重试","再试","重新","换一个","换个","教我","指给我看","标给我看","标注","圈出","圈一下","圈一圈","圈起来","圈住","圈下","框出","框一下","框起来","标出","标一下","标记","高亮","画个圈","画圈","画个框","邮箱","邮件","旗标","重要","收件箱","草稿","文件夹","侧边栏","菜单","按钮","图标","窗口","标签页"]
        // A location or reference is enough evidence to route speech to
        // the planner. Only an action should dismiss a placed answer early.
        let references = ["告诉我","回复","左边","右边","左侧","右侧","上面","下面","底下","顶部"]
        let lower = s.lowercased()
        if phrases.contains(where: lower.contains) || (!forReplyDisplay && references.contains(where: lower.contains)) || s.contains("检索") || s.hasPrefix("不对") ||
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
