import AppKit
import AVFoundation
import CoreAudio
import Speech

/// Updates are cumulative, including changes to punctuation, timestamps and
/// second-pass text. Only a stable, unconsumed suffix may reach the scheduler.
struct TranscriptCursor {
    private(set) var committed=""
    private(set) var livePartial:String?
    private var partialPrefix=""
    private var consumedStopPrefix:String?
    private var consumedReleasePrefix:String?
    private var rawCommitted:String?
    private var pendingText:String?
    private var candidate=""
    private var repeated=0
    private(set) var lastTime = -1
    private var currentSentence:Int?
    private var timestamp=false
    private var completedID:Int?
    private var completedTime:(start:Int,text:String)?
    private var lastCommittedNegationAt:Date?
    private static let trim=CharacterSet(charactersIn:"，,。.!?！？；; \t\n")
    private static let crossSegmentNegationWindowSeconds:TimeInterval=1.5

    static func normalized(_ s:String)->String {
        String(s.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
    }

    /// True when a committed segment ends in a dangling negation token (e.g. "别", "不要", "先别",
    /// "don't", "do not", "never") that would negate a release verb in the next segment.
    static func endsWithDanglingNegation(_ text:String)->Bool {
        let trimmed=text.trimmingCharacters(in:trim)
            .replacingOccurrences(of:"’",with:"'")
            .replacingOccurrences(of:"‘",with:"'")
            .lowercased()
        guard !trimmed.isEmpty else {return false}
        let cjkSuffixes=["先不要","千万别","不要","先别","别再","不能","不可以","继续按","按住"]
        if cjkSuffixes.contains(where:{ trimmed.hasSuffix($0) }) {return true}
        if trimmed.hasSuffix("别") {
            let before=trimmed.dropLast()
            if let prev=before.last, "特区个告分识性级类".contains(prev) {
                return false
            }
            return true
        }
        let asciiSuffixes=["don't","do not","dont","never","not yet","keep holding","hold on"]
        for suffix in asciiSuffixes where trimmed.hasSuffix(suffix) {
            let before=trimmed.dropLast(suffix.count)
            if let prev=before.last, prev.isASCII && (prev.isLetter || prev.isNumber || prev=="_") {
                continue
            }
            return true
        }
        return false
    }

    func hasRecentNegation(at now:Date=Date())->Bool {
        guard let lastCommittedNegationAt else {return false}
        let delta=now.timeIntervalSince(lastCommittedNegationAt)
        return delta >= 0 && delta <= Self.crossSegmentNegationWindowSeconds
    }

    private mutating func recordCommittedSegment(_ text:String,at now:Date) {
        if Self.endsWithDanglingNegation(text) {
            lastCommittedNegationAt=now
        } else {
            lastCommittedNegationAt=nil
        }
    }

    private mutating func begin(_ event:SpeechPacket)->Bool {
        guard let number=event.sentenceID else {return true}
        let estimated=event.sentenceIDIsTimestamp
        guard number>=0 else {return false}
        if estimated {
            if let done=completedTime,number<=done.start ||
                (number-done.start<=250 && Self.normalized(event.text)==done.text) {return false}
        } else if let done=completedID,number<=done {return false}

        let same:Bool
        if let current=currentSentence,timestamp==estimated {
            // Compare with the first estimate rather than following drift
            // forever. Stable numeric IDs never use the millisecond tolerance.
            same=current==number || (estimated && abs(number-current)<=350)
            if !same && number<current {return false}
        } else {same=false}
        if !same {
            currentSentence=number
            timestamp=estimated
            consume("")
        }
        if event.sentenceEnded || event.last {
            if estimated {completedTime=(number,Self.normalized(event.text))}
            else {completedID=number}
            currentSentence=nil
        }
        return true
    }

    /// A second ASR pass can insert or remove a few characters before an
    /// already dispatched clause. Accept one unique nearby anchor, with wider
    /// recovery on settled finals when second-pass ASR rewrites e.g. "谷歌" -> "Google".
    private func boundary(in full:String,settled:Bool=false)->Int? {
        let count=committed.count
        if full.hasPrefix(committed) {return count}
        guard !committed.hasPrefix(full),count>=2 else {return nil}
        let upper=min(full.count,count+3)
        for length in [3,2] where length<=count {
            let lower=max(length,count-2)
            guard lower<=upper else {continue}
            let anchor=committed.suffix(length)
            let nearby=Array(full.dropFirst(lower-length).prefix(upper-lower+length))
            var end:Int?
            for offset in lower...upper {
                let start=offset-lower
                guard nearby[start..<(start+length)].elementsEqual(anchor) else {continue}
                guard end==nil else {return nil}
                end=offset
            }
            if let end {return end}
        }
        guard settled else {return nil}
        let wideUpper=min(full.count,count+10)
        for trimTail in 0...min(2,count-2) {
            let effectiveCount=count-trimTail
            for length in [3,2] where length<=effectiveCount {
                let lower=max(length,effectiveCount-6)
                guard lower<=wideUpper else {continue}
                let anchor=committed.dropLast(trimTail).suffix(length)
                let nearby=Array(full.dropFirst(lower-length).prefix(wideUpper-lower+length))
                var end:Int?
                for offset in lower...wideUpper {
                    let start=offset-lower
                    guard nearby[start..<(start+length)].elementsEqual(anchor) else {continue}
                    guard end==nil else {end = -1;break}
                    end=offset
                }
                if let end,end>0 {return min(full.count,end+trimTail)}
            }
        }
        return nil
    }
    private func settledClauseFallback(_ full:String)->String? {
        let targetLen=committed.count
        guard targetLen>=2 else {return nil}
        var bestCut:String.Index?
        var bestDist=Int.max
        var normSoFar=0
        let joinedConnectors=["然后","接着","接下来"]
        for idx in full.indices {
            let ch=full[idx]
            if "，,。！？!?；;".contains(ch) {
                let dist=abs(normSoFar-targetLen)
                if normSoFar>=2 && dist<=8 && dist<bestDist {
                    bestDist=dist
                    bestCut=full.index(after:idx)
                }
            } else if (ch=="然" || ch=="接"), normSoFar>=2,
                      joinedConnectors.contains(where:{full[idx...].hasPrefix($0)}) {
                let dist=abs(normSoFar-targetLen)
                if dist<=8 && dist<bestDist {
                    bestDist=dist
                    bestCut=idx
                }
            }
            if !ch.isWhitespace && !ch.isPunctuation {
                normSoFar+=1
            }
        }
        if let bestCut {
            let tail=String(full[bestCut...]).trimmingCharacters(in:Self.trim)
            if !Self.normalized(tail).isEmpty {return tail}
        }
        return nil
    }
    private func suffix(_ full:String,after count:Int)->String {
        var need=count,i=full.startIndex
        while need>0 && i<full.endIndex {
            if !full[i].isWhitespace && !full[i].isPunctuation {need-=1}
            i=full.index(after:i)
        }
        // Advance past any closing quote that belonged to the just-consumed clause before trimming separator punctuation.
        while i<full.endIndex && "》”」』’".contains(full[i]) {
            i=full.index(after:i)
        }
        return String(full[i...]).trimmingCharacters(in:Self.trim)
    }
    private func uncommitted(_ full:String,settled:Bool=false)->String? {
        guard !committed.isEmpty else {return full}
        // A pause can occur immediately after an opening quotation mark.
        // If the provider retained punctuation, consume it exactly once.
        if let rawCommitted,full.hasPrefix(rawCommitted) {
            return String(full.dropFirst(rawCommitted.count)).trimmingCharacters(in:Self.trim)
        }
        let normalized=Self.normalized(full)
        // A final pass can expand "停下" to "停一下". Consume the revised
        // phrase as a whole, leaving any subsequent request untouched.
        if let prefix=consumedStopPrefix,normalized.hasPrefix(prefix) {
            let phrase=suffix(full,after:prefix.count)
            if let stop=SpeechBargeIn.splitStop(phrase) {return stop.remainder}
            if normalized.hasPrefix(committed) {
                let rest=suffix(full,after:committed.count)
                if ["然后","接着","接下来"].contains(where:rest.hasPrefix) {return rest}
                // An incomplete “停止” may become “停止播放”. Dropping the
                // negation would incorrectly issue a command to start playback.
                return phrase
            }
        }
        // Mirror consumedStopPrefix for live semantic releases: an ASR final
        // expansion like "就放这" -> "就放这儿，然后保存" or "放开" -> "放开鼠标"
        // swallows the entire expanded release phrase and emits only real follow-ups.
        if let prefix=consumedReleasePrefix,normalized.hasPrefix(prefix) {
            let phrase=suffix(full,after:prefix.count)
            if let release=SpeechBargeIn.splitRelease(phrase,partial:false) {return release.remainder}
            if normalized.hasPrefix(committed) {
                let rest=suffix(full,after:committed.count)
                if ["然后","接着","接下来"].contains(where:rest.hasPrefix) {return rest}
                return phrase
            }
        }
        if let count=boundary(in:normalized,settled:settled) {
            return suffix(full,after:count)
        }
        if settled,normalized.count>committed.count,let recovered=settledClauseFallback(full) {
            return recovered
        }
        return nil
    }
    private mutating func consume(_ prefix:String,raw:String?=nil) {
        committed=prefix
        rawCommitted=raw
        consumedStopPrefix=nil
        consumedReleasePrefix=nil
        candidate=""
        repeated=0
        livePartial=nil
    }
    mutating func reset() {
        self = TranscriptCursor()
    }
    /// Invoked synchronously by the coordinator only when it used a live
    /// control phrase. The next cumulative final cannot execute it twice.
    mutating func commitLivePartial() {
        guard let livePartial else {return}
        let matchedPrefix=partialPrefix
        let matchedPartial=livePartial
        if SpeechBargeIn.isStop(matchedPartial,partial:true) {
            consume(matchedPrefix+Self.normalized(matchedPartial))
            consumedStopPrefix=matchedPrefix
        } else if let rel=SpeechBargeIn.splitRelease(matchedPartial,partial:true) {
            // Consume ONLY the leading release segment so any trailing clause in `livePartial`
            // (e.g. "就放这儿，然后保存" or "松手，停下") survives untouched.
            consume(matchedPrefix+Self.normalized(rel.release))
            consumedReleasePrefix=matchedPrefix
        } else {
            consume(matchedPrefix+Self.normalized(matchedPartial))
            if SpeechBargeIn.isRelease(matchedPartial,partial:true) {
                consumedReleasePrefix=matchedPrefix
            }
        }
    }
    /// A terminal acknowledgement can be empty. Keep the last accepted
    /// partial in full so an early clause (or a live stop) is never replayed.
    mutating func finishPending()->String? {
        guard let text=pendingText else {return nil}
        pendingText=nil
        guard let tail=uncommitted(text),!Self.normalized(tail).isEmpty else {return nil}
        consume(Self.normalized(text),raw:text)
        return tail.trimmed
    }
    private static func containsASCIIWord(_ text:String,words:[String])->Bool {
        let lower=text.lowercased()
        for word in words {
            var searchStart=lower.startIndex
            while let range=lower[searchStart...].range(of:word) {
                let beforeOK = range.lowerBound == lower.startIndex || {
                    let prev=lower[lower.index(before:range.lowerBound)]
                    return !(prev.isASCII && (prev.isLetter || prev.isNumber || prev=="_"))
                }()
                let afterOK = range.upperBound == lower.endIndex || {
                    let next=lower[range.upperBound]
                    return !(next.isASCII && (next.isLetter || next.isNumber || next=="_"))
                }()
                if beforeOK && afterOK { return true }
                searchStart=range.upperBound
            }
        }
        return false
    }
    static func earlyClause(_ tail:String)->String? {
        if AssistantSurface.ownsClause(tail) { return nil }
        let connectors=["然后","接着","再帮我","接下来","继续","打开","切换到","请帮我","再","并","帮我",
                        "在","我要","我想","去","用","搜","点","播","把","给","进入","进","选","看","找","切","关","退","新","按","滚","往","输"]
        let conditionalOpeners=["等到","如果","画面","屏幕","出现","一旦","只要","当","等"]
        let joined=["然后打开","然后切换到","然后输入","接着打开","然后帮","然后播","然后搜","然后点","接着播","接着搜",
                    "然后我","然后去","然后在","然后用","然后把","接着我","接着去","接着在","接着点"]
        let unpunctuatedPostLaunch=["播放","搜索","搜一下","查找","点击","点开"]
        let unpunctuatedNounExclusions=["播放器","播放列表","搜索框","搜索引擎","搜索栏","搜索器","点击率","点击量"]
        let explicitLaunchLeads=["打开一下","帮我打开","请打开","给我打开","替我打开","切换到","切换至","启动","打开"]
        let corrections=["不对","不是","说错","不要","不用","别","取消","算了","停","改成","换成","纠正"]
        let irreversibleCJK=[
            "发送","发消息","发微信","发邮件","发短信","发出去","直接发","私信","群发","发给",
            "输入","回复","提交","发布","发表","转发","粘贴","内容","写下","写入",
            "删除","删掉","删了","清空","移除","移到废纸篓","废纸篓","清理","清除",
            "支付","付款","付钱","付一下款","去付款","结账","结算","下单","购买","买单","充值",
            "转账","转给","转钱","汇款","打款","提现",
            "关闭","关掉","关上","退出","卸载","格式化","注销","关机","重启"
        ]
        let irreversibleASCII=["send","delete","remove","submit","publish","pay","purchase","close","quit","uninstall","transfer"]
        let protected=irreversibleCJK+corrections
        let quotePairs:[Character:Character]=["“":"”","「":"」","『":"』","《":"》","‘":"’"]
        guard tail.count<=4000 else {return nil}
        var quoteStack=[Character]()
        for i in tail.indices {
            let ch=tail[i]
            if ch=="\"" {
                if quoteStack.last=="\"" { quoteStack.removeLast() } else { quoteStack.append("\"") }
                continue
            }
            if quoteStack.last==ch { quoteStack.removeLast(); continue }
            if let close=quotePairs[ch] { quoteStack.append(close); continue }
            if !quoteStack.isEmpty { continue }
            let followsPunctuation="，,。！？!?；;".contains(ch)
            let rest:Substring
            var matchedConditionalOpener:String?=nil
            if followsPunctuation {
                rest=tail[tail.index(after:i)...].drop(while:\.isWhitespace)
                if connectors.contains(where:rest.hasPrefix) {
                    // Standard forward connector or "在...的时候"
                } else if let cond=conditionalOpeners.first(where:rest.hasPrefix) {
                    matchedConditionalOpener=cond
                } else {
                    continue
                }
            } else if (ch=="然" || ch=="接"), i != tail.startIndex {
                rest=tail[i...]
                if !joined.contains(where:rest.hasPrefix) {continue}
            } else if "播搜查点".contains(ch), i != tail.startIndex {
                let candidateRest=tail[i...]
                guard unpunctuatedPostLaunch.contains(where:candidateRest.hasPrefix),
                      !unpunctuatedNounExclusions.contains(where:candidateRest.hasPrefix) else {continue}
                let headNorm=normalized(SpokenPrefix.clean(String(tail[..<i]).trimmed))
                guard let lead=explicitLaunchLeads.first(where:headNorm.hasPrefix),
                      headNorm.count >= lead.count + 2,
                      normalized(String(candidateRest)).count >= 4 else {continue}
                rest=candidateRest
            } else {
                continue
            }
            let piece=String(tail[..<i]).trimmed
            // SAFETY GUARD: never early-split irreversible/high-risk or correction lead clauses.
            if protected.contains(where:piece.contains) || containsASCIIWord(piece,words:irreversibleASCII) {return nil}
            // NEGATIVE GUARD: do not abort at a leading greeting comma (keep scanning forward),
            // and NEVER split a lead clause that is a dangling condition or dangling preposition/verb!
            let effectivePiece=normalized(SpokenPrefix.clean(piece))
            guard piece.count>=3, effectivePiece.count>=3,
                  !SpeechCommands.isUnfinishedClause(piece),
                  !SpeechCommands.isDanglingCondition(piece) else {continue}
            let rawFollowing=String(rest).trimmed
            guard !SpeechBargeIn.isStop(rawFollowing,partial:false),
                  SpeechBargeIn.splitStop(rawFollowing,partial:false) == nil else {continue}
            var following=normalized(rawFollowing)
            for word in ["然后","接着","接下来","再"] where following.hasPrefix(word) {
                following=String(following.dropFirst(word.count))
                break
            }
            var followingCore=following
            let followingCourtesy=["请你帮我","请帮我","麻烦帮我","麻烦你","请你","帮我","给我","替我","请","先","麻烦"]
            for _ in 0..<3 {
                var stripped=false
                for prefix in followingCourtesy where followingCore.hasPrefix(prefix) {
                    if prefix == "先", followingCore.hasPrefix("先别") { continue }
                    let next=String(followingCore.dropFirst(prefix.count))
                    if !next.isEmpty {
                        followingCore=next
                        stripped=true
                        break
                    }
                }
                if !stripped { break }
            }
            guard !following.isEmpty,
                  !corrections.contains(where:following.hasPrefix),
                  !corrections.contains(where:followingCore.hasPrefix),
                  !SpeechBargeIn.isStop(followingCore,partial:false),
                  SpeechBargeIn.splitStop(followingCore,partial:false) == nil else {continue}
            if let cond=matchedConditionalOpener {
                // Guard conditional openers against stop phrases ("等一下", "等一", "等我"),
                // lexical compounds ("当然", "当前", "当时", ...), and negated conditions ("如果没登录就先别放").
                if cond == "等" {
                    guard following.count >= 2,
                          following != "等一",
                          !["等一下","等等","等会","等一会","等我"].contains(where:following.hasPrefix) else {continue}
                } else if cond == "当" {
                    guard following.count >= 2,
                          !["当然","当作","当成","当做","当前","当时","当下","当心","当天","当地","当年","当场"].contains(where:following.hasPrefix) else {continue}
                } else if cond == "如果" {
                    guard following.count >= 3,
                          !["如果没","如果不","如果别","如果无","如果不能","如果不行"].contains(where:following.hasPrefix),
                          !["先别","算了","不要","取消","别放","别播"].contains(where:following.contains) else {continue}
                }
            }
            let first=normalized(piece)
            func stripPolite(_ s:String)->String {
                var out=s
                for p in ["你好呀","你好啊","您好","你好","嗨","喂","麻烦你","请你","帮我","给我","替我","麻烦","请","先"] {
                    while out.hasPrefix(p) { out=String(out.dropFirst(p.count)) }
                }
                return out
            }
            let f1=stripPolite(first), f2=stripPolite(following)
            // A stammer or restart is not a second action.
            if !f2.isEmpty && (f2.hasPrefix(f1) || f1.hasPrefix(f2)) {return nil}
            guard !AssistantSurface.needsPredicate(piece, before: rawFollowing) else { return nil }
            return piece
        }
        return nil
    }
    struct Clause: Equatable, Sendable {
        let text: String
        let continuation: Bool
    }

    private var sentenceHasEmittedClause = false

    /// Multi-clause wrapper around `update(_:settled:now:speedProfile:)` preserving `continuation` semantics
    /// (true when a subsequent clause arrives within the same acoustic sentence).
    mutating func clauses(
        _ event: SpeechPacket,
        settled: Bool = false,
        now: Date = Date(),
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> [Clause] {
        let priorSentence = currentSentence
        let lines = update(event, settled: settled, now: now, speedProfile: speedProfile)
        if event.sentenceID != nil && priorSentence != event.sentenceID && priorSentence != nil {
            sentenceHasEmittedClause = false
        }
        var out = [Clause]()
        for line in lines {
            out.append(Clause(text: line, continuation: sentenceHasEmittedClause))
            sentenceHasEmittedClause = true
        }
        if settled || event.last || event.sentenceEnded {
            sentenceHasEmittedClause = false
        }
        return out
    }

    mutating func update(
        _ event: SpeechPacket,
        settled: Bool = false,
        now: Date = Date(),
        speedProfile: SpeedProfile = SpeedProfile.current
    ) -> [String] {
        livePartial=nil
        guard begin(event) else {return []}
        pendingText=settled || event.last || event.sentenceEnded ? nil:event.text
        let isSettled = settled || event.last || event.sentenceEnded
        // The first question may already have been answered. A later
        // comparison in this same cumulative sentence is never a new action.
        func extendsQuestion(_ previous: String?, _ whole: String) -> Bool {
            guard let previous, whole.count > previous.count, whole.count <= 80,
                  AssistantSurface.isAppearanceQuestion(previous),
                  Self.normalized(whole).hasPrefix(Self.normalized(previous)) else { return false }
            return AssistantSurface.isAppearanceQuestion(whole)
        }
        var output=[String]()
        var through=""
        for part in event.parts where part.final && part.end>=0 {
            through+=part.text
            guard part.end>lastTime else {continue}
            if extendsQuestion(rawCommitted, through) {
                lastTime = part.end
                consume(Self.normalized(through), raw: through)
                continue
            }
            if !isSettled, let leading = uncommitted(through),
               Self.normalized(through) == Self.normalized(event.text),
               AssistantSurface.unfinishedAssistantPhrase(leading) { continue }
            // A definite utterance is available before the stream ends.
            // Keep only an unresolved prefix with its visible continuation.
            if let piece = uncommitted(through), let full = uncommitted(event.text),
               full.count > piece.count, Self.normalized(full).hasPrefix(Self.normalized(piece)),
               !Self.normalized(piece).isEmpty, SpeechBargeIn.splitStop(piece) == nil,
               SpeechBargeIn.splitRelease(piece, partial: false) == nil {
                let following = suffix(full, after: Self.normalized(piece).count)
                if !following.isEmpty && (SpeechBargeIn.splitStop(following) != nil ||
                    SpeechBargeIn.splitRelease(following, partial: false) != nil) {
                    // Discard a dangling confirmation before yielding the stop.
                    if AssistantSurface.unfinishedAssistantPhrase(piece) {
                        lastTime = part.end
                        consume(Self.normalized(through), raw: through)
                        continue
                    }
                } else if !following.isEmpty,
                   AssistantSurface.shouldJoin(piece, following: following, full: full) {
                    continue
                }
            }
            lastTime=part.end
            if (consumedStopPrefix != nil || consumedReleasePrefix != nil),Self.normalized(through)==committed {
                // A separately finalized utterance is an explicit boundary
                // even when the transport omits punctuation between parts.
                consume(committed,raw:through)
            } else if let tail=uncommitted(through),!Self.normalized(tail).isEmpty {
                let cleanTail=tail.trimmed
                output.append(cleanTail)
                recordCommittedSegment(cleanTail,at:now)
                consume(Self.normalized(through),raw:through)
            }
        }
        if extendsQuestion(rawCommitted, event.text) {
            if isSettled { consume(Self.normalized(event.text), raw: event.text) }
            return output
        }
        guard let tail=uncommitted(event.text,settled:isSettled),!Self.normalized(tail).isEmpty else {return output}
        let full=Self.normalized(event.text)
        if isSettled {
            let cleanTail=tail.trimmed
            output.append(cleanTail)
            recordCommittedSegment(cleanTail,at:now)
            consume(full,raw:event.text)
            return output
        }
        partialPrefix=String(full.dropLast(Self.normalized(tail).count))
        if let stop=SpeechBargeIn.splitStop(tail,partial:true) {
            // Permit the following clause to survive a combined packet.
            livePartial=stop.stop
            candidate=""
            repeated=0
            return output
        }
        if let release=SpeechBargeIn.splitRelease(tail,partial:true) {
            // Suppress partial release when the immediately preceding committed segment ended
            // in a dangling negation within 1.5s (e.g. "先别" -> "松手"), while still passing
            // through any trailing emergency STOP in `release.remainder`.
            if hasRecentNegation(at:now) {
                if !release.remainder.isEmpty, let stop=SpeechBargeIn.splitStop(release.remainder,partial:true) {
                    livePartial=stop.stop
                } else {
                    livePartial=nil
                }
            } else {
                // Preserve full `tail` (do NOT truncate `release.remainder`) so `partialSpeech`
                // can inspect trailing STOP/corrections ("松手，停下" / "放开，换成第二个")
                // and isn't blinded when no mouse button is held.
                livePartial=tail.trimmed
            }
            candidate=""
            repeated=0
            return output
        }
        livePartial=tail.trimmed
        guard let piece=Self.earlyClause(tail) else {candidate="";repeated=0;return output}
        if candidate==piece {repeated+=1} else {candidate=piece;repeated=1}
        if speedProfile == .ultraFast || repeated>=2 {
            consume(partialPrefix+Self.normalized(piece))
            output.append(piece)
            recordCommittedSegment(piece,at:now)
            // Preserve any uncommitted trailing text from the same speech packet in `livePartial`
            // so `onUncommittedPartial` receives ONLY the uncommitted tail instead of losing it.
            if let remaining=uncommitted(event.text),!Self.normalized(remaining).isEmpty {
                partialPrefix=String(full.dropLast(Self.normalized(remaining).count))
                if let stop=SpeechBargeIn.splitStop(remaining,partial:true) {
                    livePartial=stop.stop
                } else if SpeechBargeIn.splitRelease(remaining,partial:true) != nil {
                    livePartial = hasRecentNegation(at:now) ? nil : remaining.trimmed
                } else {
                    livePartial=remaining.trimmed
                }
            }
        }
        return output
    }
}

@MainActor
final class VoiceSpeechOutput: NSObject, AVSpeechSynthesizerDelegate, ObservableObject {
    /// Natural conversational speech rate (1.0x default rate, never speed-first accelerated).
    static let naturalRate: Float = AVSpeechUtteranceDefaultSpeechRate

    @Published private(set) var isSpeaking = false
    var onSpeakingChanged: ((Bool) -> Void)?

    private let synthesizer = AVSpeechSynthesizer()
    private var pendingClauseBuffer = ""
    private static let clauseBoundaries: Set<Character> = ["。", "！", "？", "；", "\n", ".", "!", "?"]
    fileprivate var internalSpeakingObserver: ((Bool) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func appendDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        pendingClauseBuffer.append(delta)
        drainCompletedClauses()
    }

    func flush() {
        let remainder = pendingClauseBuffer.trimmed
        pendingClauseBuffer = ""
        guard !remainder.isEmpty else { return }
        speak(remainder)
    }

    func speak(_ text: String) {
        let clean = text.redacted.trimmed
        guard !clean.isEmpty, clean != "［已隐藏］" else { return }
        let utterance = AVSpeechUtterance(string: clean)
        utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        utterance.rate = Self.naturalRate
        setSpeakingState(true)
        synthesizer.speak(utterance)
    }

    func stopSpeaking() {
        pendingClauseBuffer = ""
        synthesizer.stopSpeaking(at: .immediate)
        setSpeakingState(false)
    }

    private func drainCompletedClauses() {
        while let idx = pendingClauseBuffer.firstIndex(where: { Self.clauseBoundaries.contains($0) }) {
            let endIdx = pendingClauseBuffer.index(after: idx)
            let clause = String(pendingClauseBuffer[..<endIdx]).trimmed
            pendingClauseBuffer.removeSubrange(..<endIdx)
            if !clause.isEmpty {
                speak(clause)
            }
        }
    }

    private func setSpeakingState(_ active: Bool) {
        guard isSpeaking != active else { return }
        isSpeaking = active
        internalSpeakingObserver?(active)
        onSpeakingChanged?(active)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            self?.setSpeakingState(true)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.setSpeakingState(false)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if !self.synthesizer.isSpeaking {
                self.setSpeakingState(false)
            }
        }
    }
}

@MainActor
final class VoiceInput:ObservableObject {
    /// Checks the active CoreAudio default output route without touching input devices.
    /// Returns `true` only for verified headphone/headset/earbud routes (`'hdpn'` data source,
    /// or Bluetooth/BLE/USB devices whose name indicates headphones and never speakers/monitors).
    nonisolated static func isHeadphoneOutputRoute() -> Bool {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let outStatus = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultOutAddr,
            0,
            nil,
            &size,
            &deviceID
        )
        guard outStatus == noErr, deviceID != kAudioObjectUnknown else { return false }

        // Check explicit output data source first ('hdpn' vs 'ispk'/'spkr').
        var dataSource: UInt32 = 0
        var dataSourceSize = UInt32(MemoryLayout<UInt32>.size)
        var dataSourceAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        let sourceStatus = AudioObjectGetPropertyData(
            deviceID,
            &dataSourceAddr,
            0,
            nil,
            &dataSourceSize,
            &dataSource
        )
        if sourceStatus == noErr {
            if dataSource == 0x6864706E { return true } // 'hdpn'
            if dataSource == 0x6973706B || dataSource == 0x73706B72 { return false } // 'ispk' / 'spkr'
        }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let transportStatus = AudioObjectGetPropertyData(
            deviceID,
            &transportAddr,
            0,
            nil,
            &transportSize,
            &transport
        )
        guard transportStatus == noErr else { return false }
        guard transport == kAudioDeviceTransportTypeBluetooth ||
              transport == kAudioDeviceTransportTypeBluetoothLE ||
              transport == kAudioDeviceTransportTypeUSB else {
            return false
        }

        var nameCF: Unmanaged<CFString>?
        var nameSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let nameStatus = AudioObjectGetPropertyData(
            deviceID,
            &nameAddr,
            0,
            nil,
            &nameSize,
            &nameCF
        )
        guard nameStatus == noErr, let deviceName = nameCF?.takeRetainedValue() as String? else {
            return false
        }
        return Self.isHeadphoneDeviceName(deviceName)
    }

    nonisolated static func isHeadphoneDeviceName(_ rawName: String) -> Bool {
        let lower = rawName.lowercased()
        let speakerMarkers = ["speaker", "display", "monitor", "soundbar", "dock", "studio", "扬声器", "音箱"]
        if speakerMarkers.contains(where: { lower.contains($0) }) {
            return false
        }
        let headphoneMarkers = ["airpods", "headphone", "headset", "earbud", "earphone", "beats", "buds", "耳机", "耳麦"]
        return headphoneMarkers.contains(where: { lower.contains($0) })
    }

    private final class EchoGate: @unchecked Sendable {
        private let lock = NSLock()
        private let isHeadphoneRoute: @Sendable () -> Bool
        private var speaking = false
        private var cooldownUntilNs: UInt64 = 0
        static let speakerTailCooldownNs: UInt64 = 220_000_000 // ~220ms post-TTS tail cooldown on speakers
        static let headphoneTailCooldownNs: UInt64 = 40_000_000 // ~40ms on headphones only

        init(isHeadphoneRoute: @escaping @Sendable () -> Bool = { VoiceInput.isHeadphoneOutputRoute() }) {
            self.isHeadphoneRoute = isHeadphoneRoute
        }

        func setSpeaking(_ active: Bool) {
            if active {
                lock.withLock {
                    speaking = true
                    cooldownUntilNs = 0
                }
                return
            }
            // Query CoreAudio BEFORE acquiring `lock` (no lock-drop TOCTOU, zero IPC under lock).
            let headphone = isHeadphoneRoute()
            let cooldownNs: UInt64 = headphone ? Self.headphoneTailCooldownNs : Self.speakerTailCooldownNs
            let now = DispatchTime.now().uptimeNanoseconds
            lock.withLock {
                if speaking {
                    cooldownUntilNs = now &+ cooldownNs
                }
                speaking = false
            }
        }

        var shouldSuppressMicInput: Bool {
            let now = DispatchTime.now().uptimeNanoseconds
            return lock.withLock {
                speaking || now < cooldownUntilNs
            }
        }

        func reset() {
            lock.withLock {
                speaking = false
                cooldownUntilNs = 0
            }
        }
    }

    private final class SpeechGateState: @unchecked Sendable {
        private let lock = NSLock()
        private var localSpeechOpen = false
        private var remoteSpeechOpen = false
        private var currentlySuppressed = false
        private var immediateVoiceInterruptArmed = false

        var isSpeechCurrentlyOpen: Bool {
            lock.withLock { localSpeechOpen || remoteSpeechOpen }
        }

        var isLocalSpeechOpen: Bool {
            lock.withLock { localSpeechOpen }
        }

        var allowsImmediateVoiceInterrupt: Bool {
            lock.withLock { immediateVoiceInterruptArmed }
        }

        func setImmediateVoiceInterruptArmed(_ armed: Bool) {
            lock.withLock { immediateVoiceInterruptArmed = armed }
        }

        func setLocalSpeechOpen(_ active: Bool) {
            lock.withLock { localSpeechOpen = active }
        }

        func setRemoteSpeechOpen(_ active: Bool) {
            lock.withLock { remoteSpeechOpen = active }
        }

        func handleSuppression(
            reason: AudioInputGuardPolicy.SuppressionReason
        ) -> (enteredSuppression: Bool, wasSpeechOpen: Bool) {
            lock.withLock {
                let entered = !currentlySuppressed
                currentlySuppressed = true
                let wasOpen = localSpeechOpen || remoteSpeechOpen
                if reason == .screenLocked {
                    localSpeechOpen = false
                    remoteSpeechOpen = false
                }
                return (entered, wasOpen)
            }
        }

        func markUnsuppressedFrame() {
            lock.withLock {
                currentlySuppressed = false
            }
        }

        func reset() {
            lock.withLock {
                localSpeechOpen = false
                remoteSpeechOpen = false
                currentlySuppressed = false
            }
        }
    }

    private nonisolated static func makeSilenceBuffer(matching buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = buffer.frameLength
        guard frames > 0,
              let silence = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frames) else {
            return nil
        }
        silence.frameLength = frames
        let audioBuffers = UnsafeMutableAudioBufferListPointer(silence.mutableAudioBufferList)
        for audioBuf in audioBuffers {
            if let data = audioBuf.mData, audioBuf.mDataByteSize > 0 {
                memset(data, 0, Int(audioBuf.mDataByteSize))
            }
        }
        return silence
    }

    @Published private(set) var transcript=""
    @Published private(set) var level:Double=0
    @Published private(set) var isRecording=false
    @Published var errorMessage:String?
    let speechOutput = VoiceSpeechOutput()
    private let echoGate = EchoGate()
    private let speechGateState = SpeechGateState()
    var onResult:((String)->Void)?
    struct AudioSegment: Hashable, Sendable {
        let stream: UUID
        let sentence: Int
    }
    var onHTTPStart: ((AudioSegment, UInt64) -> Void)?
    var onHTTPEnd: ((AudioSegment, Bool) -> Void)?
    var onHTTPResult: ((AudioSegment, String) -> Void)?
    var onFailure:((String)->Void)?
    var onPartial:((String)->Void)?
    var onUncommittedPartial:((String)->Void)?
    enum ActivityOrigin { case device, provider }
    var onSpeechActivity:((Bool, UInt64, ActivityOrigin)->Void)?
    /// Optional zero-RTT interrupt callback invoked with `(irqEpoch, ticks, origin)`.
    /// Return `false` if `@MainActor` declines the interrupt so `onVoiceInterruptDeclined` can clear it.
    var onVoiceInterruptEpoch:((UInt64, UInt64, ActivityOrigin)->Bool)?
    var onVoiceInterruptDeclined:((UInt64)->Void)?
    var onSilencePrefetch:((UInt64)->Void)?
    /// Mirror of active non-dictation barge-in eligibility for the real-time audio tap thread.
    var isImmediateVoiceInterruptArmed: Bool {
        get { speechGateState.allowsImmediateVoiceInterrupt }
        set { speechGateState.setImmediateVoiceInterruptArmed(newValue) }
    }
    var onTiming:((String,Date,String)->Void)?
    private let localVAD = LocalAcousticVAD()
    var hasMicAccess:Bool { AVCaptureDevice.authorizationStatus(for:.audio) == .authorized }
    var hasSpeechAccess:Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }
    private var engine:AVAudioEngine?
    private var recognizer:SFSpeechRecognizer?
    private var request:SFSpeechAudioBufferRecognitionRequest?
    private var recognition:SFSpeechRecognitionTask?
    private var socket:(any SpeechTransport)?
    private var sending:Task<Void,Never>?
    private var receiving:Task<Void,Never>?
    private var settling:Task<Void,Never>?
    private var rotate:Task<Void,Never>?
    private var stream:AsyncStream<Data>.Continuation?
    private var generation=UUID()
    private var tap=false
    private var cursor=TranscriptCursor()
    var hasUncommittedTranscript: Bool { cursor.livePartial?.trimmed.isEmpty == false }
    private let speaker=AVSpeechSynthesizer()
    private var first=Date()
    private var lastWord=Date()
    private var config=Preferences()
    private var didHear=false
    private var finishing:(started:Date,completion:()->Void)?
    private var finishDeadline:Task<Void,Never>?
    private var reconnectTask:Task<Void,Never>?
    private var reconnectAttempts=0
    var isFinishing:Bool {finishing != nil}
    private var lastAudio=Date()
    /// On-device-only hotwords (may include foreground screen terms ONLY when running strictly locally).
    var dynamicHotwords: [String] = []
    /// Privacy-walled cloud ASR hotwords: ONLY installed app catalog names, redacted user-utterance nouns,
    /// and `.userConfirmed` session aliases (<= 32 words, 2...16 chars, no pure numbers, ZERO screen/AX/OCR text).
    var cloudSafeHotwords: [String] = []

    /// Sanitizes and caps cloud-approved ASR hotwords (<= 32 words, 2...16 chars, `.redacted`, no pure numbers).
    /// NEVER pass raw screen, AX, OCR, or window title text into this method.
    nonisolated static func sanitizeCloudSafeHotwords(_ raw: [String], limit: Int = 32) -> [String] {
        let cap = max(0, min(32, limit))
        guard cap > 0 else { return [] }
        var seen = Set<String>()
        var out = [String]()
        for item in raw {
            let trimmed = item.trimmed
            let redacted = trimmed.redacted
            guard redacted == trimmed, (2...16).contains(redacted.count) else { continue }
            guard !redacted.contains("［已隐藏］") else { continue }
            guard redacted.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else { continue }
            let hasLetterOrHan = redacted.unicodeScalars.contains { scalar in
                scalar.properties.isIdeographic || CharacterSet.letters.contains(scalar)
            }
            guard hasLetterOrHan else { continue }
            let allNumericOrPunct = redacted.unicodeScalars.allSatisfy { scalar in
                CharacterSet.decimalDigits.contains(scalar) ||
                CharacterSet.punctuationCharacters.contains(scalar) ||
                CharacterSet.symbols.contains(scalar) ||
                CharacterSet.whitespaces.contains(scalar)
            }
            guard !allNumericOrPunct else { continue }
            let key = redacted.lowercased()
            guard seen.insert(key).inserted else { continue }
            out.append(redacted)
            if out.count >= cap { break }
        }
        return out
    }

    /// Updates `cloudSafeHotwords` from vetted non-screen sources only (never reconnects active ASR mid-session).
    func updateCloudSafeHotwords(
        installedAppNames: [String] = [],
        userUtteranceNouns: [String] = [],
        userConfirmedAliases: [String] = []
    ) {
        cloudSafeHotwords = Self.sanitizeCloudSafeHotwords(
            userConfirmedAliases + userUtteranceNouns + installedAppNames,
            limit: 32
        )
    }

    /// Selects Apple `SFSpeechRecognizer` contextualStrings under strict on-device privacy isolation:
    /// local `dynamicHotwords` are permitted ONLY when `supportsOnDevice == true`; otherwise falls back
    /// strictly to `cloudSafeHotwords` so zero screen text ever leaves the device.
    nonisolated static func appleContextualHotwords(
        supportsOnDevice: Bool,
        localDynamicHotwords: [String],
        cloudSafeHotwords: [String]
    ) -> [String] {
        if supportsOnDevice {
            return localDynamicHotwords
        }
        return sanitizeCloudSafeHotwords(cloudSafeHotwords, limit: 32)
    }

    /// Extracts up to `limit` clean, deduplicated screen terms from foreground AX controls
    /// and window title (0ms cloud latency, zero app hardcoding) for ASR hotwords & VLM homophone repair.
    nonisolated static func extractScreenHotwords(from frame: Observation, limit: Int = 30) -> [String] {
        var seen = Set<String>()
        var terms = [String]()
        func consider(_ raw: String) {
            let trimmed = raw.trimmed
            guard trimmed.count >= 2, trimmed.count <= 24 else { return }
            guard trimmed == trimmed.redacted else { return }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return }
            terms.append(trimmed)
        }
        consider(frame.name)
        for chunk in frame.ax.windowTitle.split(whereSeparator: { " -—|·•/\\()[]（）【】".contains($0) }) {
            consider(String(chunk))
            if terms.count >= limit { return terms }
        }
        for item in frame.ax.items where !item.windowControl && !item.isProtectedInput {
            consider(item.label)
            if terms.count >= limit { break }
        }
        return terms
    }

    init() {
        let gate = echoGate
        speechOutput.internalSpeakingObserver = { speaking in
            gate.setSpeaking(speaking)
        }
    }

    /// The listener can consume only the suffix presented by the active
    /// callback. No microphone or transport state changes when it does so.
    func commitLivePartial() {cursor.commitLivePartial()}
    func hasRecentNegation() -> Bool {cursor.hasRecentNegation()}

    func requestPermissions(cloud:Bool) async {
        if AVCaptureDevice.authorizationStatus(for:.audio) == .notDetermined {
            _=await AVCaptureDevice.requestAccess(for:.audio)
        }
        if !cloud && SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            await withCheckedContinuation { (c:CheckedContinuation<Void,Never>) in
                SFSpeechRecognizer.requestAuthorization{_ in c.resume()}
            }
        }
        errorMessage=hasMicAccess && (cloud || hasSpeechAccess) ? nil : "请在系统设置中允许语音权限。"
    }
    func begin(_ prefs:Preferences) {
        begin(prefs,preserveReconnectCount:false)
    }
    private func begin(_ prefs:Preferences,preserveReconnectCount:Bool) {
        guard !isRecording else {return}
        let priorAttempts = preserveReconnectCount ? reconnectAttempts : 0
        cancel()
        reconnectAttempts = priorAttempts
        config=prefs
        let cloud=prefs.recognition != .system
        errorMessage=nil
        guard hasMicAccess,cloud || hasSpeechAccess else {fail("请先开启语音所需的系统权限。");return}
        let current=generation
        do {
            let setup=Date()
            let engine=AVAudioEngine()
            self.engine=engine
            let input=engine.inputNode
            let format=input.outputFormat(forBus:0)
            guard format.sampleRate>0,format.channelCount>0 else {throw DiveError("没有可用的麦克风。")}
            let encoder=try cloud ? PCM16Encoder(source:format) : nil
            onTiming?("asr.engine",setup,"音频输入与格式就绪")
            let req=cloud ? nil : SFSpeechAudioBufferRecognitionRequest()
            let feed:AsyncStream<Data>.Continuation?
            if cloud {
                let pair=AsyncStream.makeStream(of:Data.self,bufferingPolicy:.bufferingOldest(128))
                feed=pair.continuation
                stream=pair.continuation
                guard let account=try prefs.recognition.credentials(in:prefs) else {throw DiveError("语音配置无效。")}
                let lookup=Date()
                let key: String
                if Endpoint.isLocal(account) {
                    key = (try? Vault.speechKey(for: account, allowSharedLLMFallback: prefs.allowsSharedSpeechKeyFallback)) ?? ""
                } else {
                    key = try Vault.speechKey(for: account, allowSharedLLMFallback: prefs.allowsSharedSpeechKeyFallback)
                }
                onTiming?("asr.credentials",lookup,"语音凭据读取完成")
                let cloudHotwords = Self.sanitizeCloudSafeHotwords(cloudSafeHotwords, limit: 32)
                let transport:any SpeechTransport
                switch prefs.recognition {
                case .ark:
                    transport = try ArkSpeech(key: key, hotwords: cloudHotwords)
                case .custom:
                    let customModel = prefs.effectiveCustomSpeechModel
                    switch prefs.customSpeechProtocol {
                    case .openaiAudio:
                        transport = try OpenAITranscriptionSpeech(baseURL: account, key: key, model: customModel,
                                                                  hotwords: cloudHotwords) { [weak self] sentence, event in
                            DispatchQueue.main.async { [weak self] in
                                MainActor.assumeIsolated {
                                    guard let self, self.generation == current else { return }
                                    let key = AudioSegment(stream: current, sentence: sentence)
                                    switch event {
                                    case .onset(let ticks): self.onHTTPStart?(key, ticks)
                                    case .uploading: self.onHTTPEnd?(key, true)
                                    case .discarded: self.onHTTPEnd?(key, false)
                                    }
                                }
                            }
                        }
                    case .realtimeWS:
                        let lowerModel = customModel.lowercased()
                        let automatic = prefs.customSpeechRealtimeURL.trimmed.isEmpty && prefs.customTranscriptionModel.trimmed.isEmpty
                        let bailian = automatic && (try? BailianSpeech.host(from: account)) != nil
                        if prefs.usesArkPlanASR {
                            transport = try ArkSpeech(key: key, hotwords: cloudHotwords)
                        } else if bailian && lowerModel == SpeechSource.qwen.rawValue {
                            transport = try BailianSpeech(endpoint: account, key: key, model: .qwen, hotwords: cloudHotwords)
                        } else if bailian && lowerModel == SpeechSource.fun.rawValue {
                            transport = try BailianSpeech(endpoint: account, key: key, model: .fun, hotwords: cloudHotwords)
                        } else {
                            let override = prefs.customSpeechRealtimeURL.trimmed.isEmpty ? nil : prefs.customSpeechRealtimeURL.trimmed
                            transport = try CustomRealtimeWSSpeech(baseURL: account, key: key, model: customModel, overrideURL: override, transcriptionModel: prefs.customTranscriptionModel)
                        }
                    case .webrtcRealtime:
                        throw DiveError("自定义 WebRTC 实时语音由 WebRTC 协调器直接接管。")
                    }
                case .qwen, .fun, .system:
                    transport = try BailianSpeech(endpoint: account, key: key, model: prefs.recognition, hotwords: cloudHotwords)
                }
                socket=transport
                connect(transport,frames:pair.stream,session:current)
            } else {
                feed=nil
                guard let req,let recognizer=SFSpeechRecognizer(locale:Locale(identifier:"zh-CN")),recognizer.isAvailable else {
                    throw DiveError("中文听写暂不可用。请检查系统听写服务。")
                }
                self.recognizer=recognizer
                self.request=req
                req.requiresOnDeviceRecognition=recognizer.supportsOnDeviceRecognition
                req.shouldReportPartialResults=true
                req.addsPunctuation=true
                let baseHotwords = ["浏览器","点击","发送","切换到","关闭窗口","搜索","打开","输入"]
                var combinedHotwords = baseHotwords
                let contextualSource = Self.appleContextualHotwords(
                    supportsOnDevice: recognizer.supportsOnDeviceRecognition,
                    localDynamicHotwords: dynamicHotwords,
                    cloudSafeHotwords: cloudSafeHotwords
                )
                for word in contextualSource where !combinedHotwords.contains(word) {
                    combinedHotwords.append(word)
                    if combinedHotwords.count >= 40 { break }
                }
                req.contextualStrings = combinedHotwords
                recognition=recognizer.recognitionTask(with:req){[weak self] value,error in
                    let text=value?.bestTranscription.formattedString
                    let final=value?.isFinal ?? false
                    let failed=error != nil
                    Task { @MainActor [weak self] in
                        guard let self, self.generation==current else {return}
                        if let text,!text.isEmpty {
                            self.consume(SpeechPacket(text:text,parts:[],last:final),session:current)
                            if !final,self.isRecording,current==self.generation {self.appleSettle(text,session:current)}
                        }
                        guard current==self.generation else {return}
                        if self.isFinishing {
                            if final || failed {self.completeUtterance(current,reason:final ? "系统听写已结束":"系统听写提前结束")}
                            return
                        }
                        if final || (failed && -self.first.timeIntervalSinceNow>8) {self.renew(current)}
                        else if failed {self.fail("系统听写中断，请检查系统语音服务。")}
                    }
                }
            }
            let gate = self.echoGate
            let speechGate = self.speechGateState
            let inputGuard = AudioInputGuard.shared
            inputGuard.startMonitoring()
            speechGate.reset()
            let vad = self.localVAD
            vad.reset()
            let sampleRate = format.sampleRate
            let process: @Sendable (AVAudioPCMBuffer)->Void = { [weak self] buffer in
                if gate.shouldSuppressMicInput {
                    if speechGate.isLocalSpeechOpen {
                        speechGate.setLocalSpeechOpen(false)
                        vad.reset()
                        let closedAtNs = DispatchTime.now().uptimeNanoseconds
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == current, self.isRecording else { return }
                            self.onSpeechActivity?(false, closedAtNs, .device)
                        }
                    }
                    return
                }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                let isSpeechCurrentlyOpen = speechGate.isSpeechCurrentlyOpen
                let reason = inputGuard.evaluate(speechActive: isSpeechCurrentlyOpen)
                if reason != .none {
                    let suppression = speechGate.handleSuppression(reason: reason)
                    vad.reset()
                    if reason == .physicalTyping,
                       let silence = Self.makeSilenceBuffer(matching: buffer) {
                        if let req { req.append(silence) }
                        if let encoder, let feed, let data = encoder.convert(silence) {
                            if case .dropped = feed.yield(data) {
                                Task { @MainActor [weak self] in
                                    guard let self, self.generation == current else { return }
                                    self.fail("网络跟不上语速，已停止，避免漏听指令。")
                                }
                            }
                        }
                    }
                    let notifySpeechClosed = (reason == .screenLocked && suppression.wasSpeechOpen)
                    if suppression.enteredSuppression || notifySpeechClosed {
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == current, self.isRecording else { return }
                            self.level = 0
                            if notifySpeechClosed {
                                self.onSpeechActivity?(false, nowNs, .device)
                            }
                        }
                    }
                    return
                }
                speechGate.markUnsuppressedFrame()
                if let req {req.append(buffer)}
                if let encoder,let feed,let data=encoder.convert(buffer) {
                    if case .dropped = feed.yield(data) {
                        Task { @MainActor [weak self] in
                            guard let self,self.generation==current else {return}
                            self.fail("网络跟不上语速，已停止，避免漏听指令。")
                        }
                    }
                }
                guard let samples=buffer.floatChannelData?[0],buffer.frameLength>0 else {return}
                let n=Int(buffer.frameLength)
                var sum:Float=0
                for i in stride(from:0,to:n,by:4) {sum += samples[i]*samples[i]}
                let value=min(1,Double(sqrt(sum/Float(max(n/4,1))))*10)
                let vadEvent = vad.process(samples: samples, count: n, sampleRate: sampleRate, uptimeNs: nowNs)
                let bus = RealtimeInterruptBus.shared
                var irqEpoch: UInt64?
                switch vadEvent {
                case .speechStarted:
                    speechGate.setLocalSpeechOpen(true)
                    if speechGate.allowsImmediateVoiceInterrupt {
                        irqEpoch = bus.signalVoiceInterrupt()
                    }
                case .speechEnded:
                    speechGate.setLocalSpeechOpen(false)
                case .none, .silencePrefetch:
                    break
                }
                Task { @MainActor [weak self] in
                    guard let self, self.generation == current, self.isRecording else {
                        if let irqEpoch {
                            bus.clearVoiceInterrupt(ifMatching: irqEpoch)
                            self?.onVoiceInterruptDeclined?(irqEpoch)
                        }
                        return
                    }
                    self.level=value
                    if value>0.055 {self.lastAudio=Date()}
                    switch vadEvent {
                    case .none:
                        break
                    case .speechStarted(let ticks):
                        if let irqEpoch {
                            let accepted = self.isImmediateVoiceInterruptArmed
                                && (self.onVoiceInterruptEpoch?(irqEpoch, ticks, .device) == true)
                            if !accepted {
                                bus.clearVoiceInterrupt(ifMatching: irqEpoch)
                                self.onVoiceInterruptDeclined?(irqEpoch)
                            }
                        }
                        self.onSpeechActivity?(true, ticks, .device)
                    case .silencePrefetch(let ticks):
                        self.onSilencePrefetch?(ticks)
                    case .speechEnded(let ticks):
                        self.onSpeechActivity?(false, ticks, .device)
                    }
                }
            }
            let capture=Date()
            // Keep passive tap without `setVoiceProcessingEnabled(true)` to preserve Bluetooth A2DP fidelity.
            // 1024 frames @ 48 kHz ≈ 21.3ms latency per audio block.
            let lowLatencyFrames = AVAudioFrameCount(max(512, min(1024, Int((format.sampleRate / 48.0).rounded()))))
            #if compiler(>=6.4)
            if #available(macOS 27,*) {
                try input.installAudioTap(onBus:0,bufferSize:lowLatencyFrames,format:format) { buffer,_ in
                    process(AVAudioPCMBuffer(copying:buffer))
                }
            } else {
                input.installTap(onBus:0,bufferSize:lowLatencyFrames,format:format) {buf,_ in process(buf)}
            }
            #else
            input.installTap(onBus:0,bufferSize:lowLatencyFrames,format:format) {buf,_ in process(buf)}
            #endif
            tap=true
            engine.prepare()
            try engine.start()
            first=Date()
            lastAudio=first
            lastWord=first
            isRecording=true
            didHear=false
            onTiming?("asr.capture",capture,"麦克风采集已启动")
            rotate=Task { [weak self] in
                // Rotate only in silence, to bound memory consumed by cumulative
                // transcripts. Nothing is replayed when reconnecting.
                try? await Task.sleep(for:.seconds(prefs.recognition.isBailian ? 1200 : (cloud ? 130:47)))
                while !Task.isCancelled,let self,current==self.generation {
                    if -self.lastAudio.timeIntervalSinceNow>1.8 && -self.lastWord.timeIntervalSinceNow>1.4 {self.renew(current);return}
                    try? await Task.sleep(for:.seconds(1))
                }
            }
        } catch {fail(error.localizedDescription.redacted)}
    }
    // The socket drains PCM independently of UI redraws, AX IPC and file I/O.
    // 1280 bytes @ 16 kHz PCM16 = 40ms chunks (down from 100ms) for snappy WS ASR & barge-in.
    nonisolated static func sendFrames(_ frames:AsyncStream<Data>,via transport:any SpeechTransport) async throws {
        var data=Data()
        for await chunk in frames {
            try Task.checkCancellation()
            data.append(chunk)
            while data.count>=1280 {
                try Task.checkCancellation()
                let part=Data(data.prefix(1280))
                data.removeFirst(1280)
                try await transport.push(part,last:false)
            }
        }
        // A graceful stream finish drains buffered audio before this final
        // push. A hard stop cancels the sender first and sends no end marker.
        try Task.checkCancellation()
        try await transport.push(data,last:true)
    }
    private func connect(_ transport:any SpeechTransport,frames:AsyncStream<Data>,session:UUID) {
        sending=Task { [weak self] in
            do {
                try await transport.connect()
                guard let self,self.generation==session else {return}
                self.onTiming?("asr.connect",self.first,"语音连接已打开")
                self.receiving=Task { [weak self] in
                    do {
                        while !Task.isCancelled {
                            let result=try await transport.receive()
                            guard let self,self.generation==session else {return}
                            self.consume(result,session:session)
                            if result.last {
                                if self.isFinishing {self.completeUtterance(session,reason:"已收到末包")}
                                else {self.renew(session)}
                                return
                            }
                        }
                    } catch {self?.connectionEnded(error,session:session)}
                }
                try await Self.sendFrames(frames,via:transport)
            } catch {self?.connectionEnded(error,session:session)}
        }
    }
    private func connectionEnded(_ error:Error,session:UUID) {
        guard generation==session else {return}
        if isFinishing {completeUtterance(session,reason:"语音连接提前结束");return}
        let code=socket?.status ?? 0
        if -first.timeIntervalSinceNow > 10 { reconnectAttempts = 0 }
        let retryable = !(error is DiveError) && !(400..<500).contains(code) && reconnectAttempts < 3
        if retryable {
            let attempt = reconnectAttempts + 1
            let delays = [400, 900, 1800]
            let delayMs = delays[min(attempt - 1, delays.count - 1)]
            let prefs = config
            onTiming?("asr.reconnect",Date(),"语音连接波动（\(code)），\(delayMs)ms 后第 \(attempt) 次自动重连")
            cancel()
            reconnectAttempts = attempt
            let pendingGen = generation
            reconnectTask = Task { [weak self] in
                try? await Task.sleep(for:.milliseconds(delayMs))
                guard !Task.isCancelled,let self,self.generation==pendingGen else {return}
                self.begin(prefs,preserveReconnectCount:true)
            }
            return
        }
        let detail=(error as? DiveError)?.message ?? "\(config.recognition.label)中断（\(code)），请检查网络或改用系统听写。"
        fail(detail)
    }
    private func renew(_ session:UUID) {
        guard isRecording,session==generation else {return}
        let prefs=config
        let wasArmed = isImmediateVoiceInterruptArmed
        cancel()
        begin(prefs,preserveReconnectCount:false)
        isImmediateVoiceInterruptArmed = wasArmed
    }
    private func appleSettle(_ text:String,session:UUID) {
        settling?.cancel()
        let settleMs = (SpeedProfile.current == .ultraFast) ? 320 : 900
        settling=Task { [weak self] in
            try? await Task.sleep(for:.milliseconds(settleMs))
            guard !Task.isCancelled,let self,session==self.generation,self.isRecording else {return}
            self.consume(SpeechPacket(text:text,parts:[],last:false),settled:true,session:session)
        }
    }
    private func consume(_ packet:SpeechPacket,settled:Bool=false,session:UUID) {
        guard session==generation else {return}
        if let active = packet.speechActivity {
            speechGateState.setRemoteSpeechOpen(active)
            onSpeechActivity?(active, DispatchTime.now().uptimeNanoseconds, .provider)
        } else if settled || packet.last || packet.sentenceEnded {
            speechGateState.setRemoteSpeechOpen(false)
        }
        guard !packet.text.isEmpty || !packet.parts.isEmpty else {return}
        if !didHear {
            didHear=true
            reconnectAttempts=0
            onTiming?("asr.partial",first,"收到首段识别")
        }
        lastWord=Date()
        transcript=String(packet.text.suffix(180))
        onPartial?(transcript)
        guard session==generation else {return}
        let completed=cursor.update(packet,settled:settled)
        for line in completed where session==generation {
            guard !line.trimmed.isEmpty else {continue}
            onTiming?("asr.segment",lastAudio,"已稳定分句，共 \(line.count) 字")
            if let sentence = packet.sentenceID, socket is OpenAITranscriptionSpeech, let onHTTPResult {
                onHTTPResult(AudioSegment(stream: session, sentence: sentence), line)
            } else { onResult?(line) }
        }
        if session==generation,let tail=cursor.livePartial {onUncommittedPartial?(tail)}
    }
    private func fail(_ message:String) {
        cancel()
        errorMessage=message
        onFailure?(message)
    }
    /// Only an explicit press-and-hold release uses this path. Keep the
    /// current session receptive to onResult until completion. A hard stop
    /// invalidates both late ASR callbacks and the completion itself.
    func finishUtterance(_ completion:@escaping ()->Void) {
        guard !isFinishing else {return}
        guard isRecording else {completion();return}
        let session=generation
        finishing=(Date(),completion)
        rotate?.cancel()
        settling?.cancel()
        stopCapture()
        finishDeadline=Task { [weak self] in
            try? await Task.sleep(for:.seconds(2))
            guard !Task.isCancelled else {return}
            self?.completeUtterance(session,reason:"等待语音末包超时")
        }
    }
    private func completeUtterance(_ session:UUID,reason:String) {
        guard session==generation,let finishing else {return}
        if let tail=cursor.finishPending() {
            onTiming?("asr.tail",lastAudio,"收尾补全未提交的识别片段")
            onResult?(tail)
        }
        // A delivered command can synchronously end or replace the session.
        guard session==generation else {return}
        onTiming?("asr.finish",finishing.started,reason)
        cancel()
        finishing.completion()
    }
    private func stopCapture() {
        engine?.stop()
        if tap {engine?.inputNode.removeTap(onBus:0);tap=false}
        engine=nil
        stream?.finish();stream=nil
        request?.endAudio();request=nil
        speechGateState.reset()
        level=0
        isRecording=false
    }
    func cancel() {
        generation=UUID()
        reconnectTask?.cancel();reconnectTask=nil
        reconnectAttempts=0
        finishing=nil
        finishDeadline?.cancel();finishDeadline=nil
        speaker.stopSpeaking(at:.immediate)
        speechOutput.stopSpeaking()
        echoGate.reset()
        speechGateState.reset()
        speechGateState.setImmediateVoiceInterruptArmed(false)
        settling?.cancel();rotate?.cancel()
        sending?.cancel();receiving?.cancel()
        stopCapture()
        socket?.close();socket=nil
        sending=nil;receiving=nil;rotate=nil;settling=nil
        recognition?.cancel()
        recognition=nil;recognizer=nil
        cursor=TranscriptCursor()
        transcript=""
    }
    func speakStreamingDelta(_ delta: String) {
        speechOutput.appendDelta(delta)
    }
    func flushSpeechOutput() {
        speechOutput.flush()
    }
    func stopSpeaking() {
        speaker.stopSpeaking(at: .immediate)
        speechOutput.stopSpeaking()
    }
    func say(_ text:String) {
        guard !isRecording else {return}
        let clean = text.redacted.trimmed
        guard !clean.isEmpty else { return }
        let speech=AVSpeechUtterance(string:clean)
        speech.voice=AVSpeechSynthesisVoice(language:"zh-CN")
        speech.rate=VoiceSpeechOutput.naturalRate
        speaker.speak(speech)
    }
}

