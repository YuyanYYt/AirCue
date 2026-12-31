import CoreGraphics
import Foundation

/// Candidate text label visible on the current desktop surface (from AX or local Vision OCR).
struct VisibleCandidateInput: Equatable, Sendable {
    enum Source: String, Sendable {
        case ax
        case ocr
    }

    let label: String
    let source: Source
    let unitRect: CGRect?

    init(label: String, source: Source, unitRect: CGRect? = nil) {
        self.label = label
        self.source = source
        self.unitRect = unitRect
    }
}

/// Ranked phonetic or literal match between a spoken query span and a visible screen label.
struct PhoneticMatch: Equatable, Sendable {
    enum MatchKind: String, Sendable {
        case exactLiteral
        case exactHomophone
        case nearHomophone
    }

    let querySpan: String
    let label: String
    let matchKind: MatchKind
    let distance: Int
    let source: VisibleCandidateInput.Source
    let unitRect: CGRect?
    let hasLiteralMatchOnSurface: Bool
    let homophoneCount: Int

    /// True when the surface has no literal match for `querySpan` and exactly one
    /// deduplicated visible homophone/near-homophone candidate.
    var isUniqueHomophone: Bool {
        matchKind != .exactLiteral && !hasLiteralMatchOnSurface && homophoneCount == 1
    }

    init(
        querySpan: String,
        label: String,
        matchKind: MatchKind,
        distance: Int,
        source: VisibleCandidateInput.Source,
        unitRect: CGRect? = nil,
        hasLiteralMatchOnSurface: Bool = false,
        homophoneCount: Int = 1
    ) {
        self.querySpan = querySpan
        self.label = label
        self.matchKind = matchKind
        self.distance = distance
        self.source = source
        self.unitRect = unitRect
        self.hasLiteralMatchOnSurface = hasLiteralMatchOnSurface
        self.homophoneCount = homophoneCount
    }
}

/// Pure CoreFoundation (<0.5ms, zero external dependencies) Mandarin phonetic matcher for
/// visual-first homophone grounding. Strictly RAM-only with a bounded 512-entry syllable cache.
enum PhoneticMatcher {
    private final class SyllableBox: NSObject {
        let syllables: [String]
        init(_ syllables: [String]) {
            self.syllables = syllables
        }
    }

    private final class SyllableCache: @unchecked Sendable {
        private let cache: NSCache<NSString, SyllableBox>

        init(limit: Int) {
            let c = NSCache<NSString, SyllableBox>()
            c.countLimit = limit
            self.cache = c
        }

        func syllables(for key: String) -> [String]? {
            cache.object(forKey: key as NSString)?.syllables
        }

        func insert(_ syllables: [String], for key: String) {
            cache.setObject(SyllableBox(syllables), forKey: key as NSString)
        }
    }

    private static let syllableCache = SyllableCache(limit: 512)

    /// Pure Chinese syntax wrappers stripped when extracting query spans (ZERO app/domain names).
    private static let multiCharWrappers: [String] = [
        "帮我", "请你", "给我", "里面", "搜索", "搜一下", "查找",
        "发给", "发送给", "发送", "发消息", "发一条", "发个",
        "打开", "点开", "点击", "播放", "进入", "切换", "选择",
        "一下", "一个", "这个", "那个"
    ]

    private static let singleCharWrappers: Set<Character> = [
        "给", "请", "在", "里", "找", "搜", "发", "点", "看", "把",
        "去", "到", "的", "了", "吗", "吧", "啊", "呢"
    ]

    private static let syntaxStopwords: Set<String> = Set(multiCharWrappers + [
        "给", "帮我", "请", "在", "里", "里面", "打开", "找", "搜", "搜索",
        "发", "发给", "点击", "点", "点开", "播放", "看", "进入", "切换", "选择", "把",
        "一下", "一个", "这个", "那个", "消息", "内容"
    ])

    /// Classic Mandarin Pinyin initials (longest first for unambiguous splitting).
    private static let pinyinInitials: [String] = [
        "zh", "ch", "sh",
        "b", "p", "m", "f", "d", "t", "n", "l",
        "g", "k", "h", "j", "q", "x",
        "r", "z", "c", "s", "y", "w"
    ]

    private static let fuzzyOnsetPairs: Set<String> = [
        "zh|z", "z|zh",
        "ch|c", "c|ch",
        "sh|s", "s|sh",
        "n|l", "l|n",
        "f|h", "h|f",
        "r|l", "l|r"
    ]

    private static let fuzzyCodaPairs: Set<String> = [
        "in|ing", "ing|in",
        "en|eng", "eng|en",
        "an|ang", "ang|an",
        "ian|iang", "iang|ian"
    ]

    private static let explicitOverrideTokens: [String] = [
        "不是", "字旁", "偏旁", "部首", "去搜", "搜索框", "帮我搜", "搜一下", "帮我搜索", "搜索一下"
    ]

    private static let chineseNumericDateChars: Set<Character> = Set(
        "第零〇一二两三四五六七八九十百千万亿年月日号时分秒周星期集章回话页行个0123456789.-/:： "
    )

    private static let labelDelimiters = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。！？!?；;：:、()[]（）【】“”\"'《》<>·•—-|/\\"))

    private static let blockerOptionQuotePairs: [(open: Character, close: Character)] = [
        ("「", "」"), ("『", "』"), ("“", "”"), ("\"", "\"")
    ]

    private static let blockerOptionConnectors: [String] = [
        "或者", "还是", "以及", "比如", "例如", "譬如", "等等"
    ]

    private static let blockerQuestionLeadPrefixes: [String] = [
        "请问您要", "请问你要", "请问是要", "请问需要", "请问想要", "请问选择",
        "请问是", "请问要", "请问想", "请问用", "请问选", "请问",
        "您想要", "你想要", "是否要", "是否", "想要", "选择",
        "发给", "发送给", "请选", "请用", "改用", "换成"
    ]

    private static let blockerChoiceLeadSingleChars: Set<Character> = [
        "选", "是", "要", "用", "给"
    ]

    /// Detects explicit literal-search or radical/glyph override phrasing so One-Shot `search`
    /// soft guards yield immediately when the user intentionally wants a literal lookup.
    static func isExplicitSearchOrGlyphOverride(_ utterance: String) -> Bool {
        let clean = utterance.trimmed
        guard !clean.isEmpty else { return false }
        return explicitOverrideTokens.contains { clean.contains($0) }
    }

    /// Converts a Han string into tone-stripped lowercase Pinyin syllables via CoreFoundation,
    /// backed by a thread-safe 512-entry RAM cache.
    static func pinyinSyllables(_ text: String) -> [String] {
        let clean = text.trimmed
        guard !clean.isEmpty else { return [] }
        if let cached = syllableCache.syllables(for: clean) {
            return cached
        }
        let mutable = NSMutableString(string: clean)
        CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        CFStringTransform(mutable, nil, kCFStringTransformStripDiacritics, false)
        let latin = (mutable as String).lowercased()
        let syllables = latin.split { !($0 >= "a" && $0 <= "z") }.map(String.init)
        syllableCache.insert(syllables, for: clean)
        return syllables
    }

    /// Splits a tone-stripped lowercase Pinyin syllable into `(onset, rime)`.
    static func splitSyllable(_ syllable: String) -> (onset: String, rime: String) {
        let lower = syllable.lowercased()
        for onset in pinyinInitials where lower.hasPrefix(onset) {
            return (onset, String(lower.dropFirst(onset.count)))
        }
        return ("", lower)
    }

    /// Classic Mandarin fuzzy onset/coda equivalence (`zh/z, ch/c, sh/s, n/l, f/h, r/l, -in/-ing, -en/-eng, -an/-ang, -ian/-iang`).
    static func isClassicFuzzySyllablePair(_ a: String, _ b: String) -> Bool {
        guard a != b else { return true }
        let lhs = splitSyllable(a)
        let rhs = splitSyllable(b)
        let onsetMatch = lhs.onset == rhs.onset || fuzzyOnsetPairs.contains("\(lhs.onset)|\(rhs.onset)")
        let rimeMatch = lhs.rime == rhs.rime || fuzzyCodaPairs.contains("\(lhs.rime)|\(rhs.rime)")
        return onsetMatch && rimeMatch
    }

    /// True when two syllables share the exact same rime vowel nucleus (e.g. `qiu` & `xiu` -> `-iu`).
    static func sharesRimeNucleus(_ a: String, _ b: String) -> Bool {
        let lhs = splitSyllable(a)
        let rhs = splitSyllable(b)
        return !lhs.rime.isEmpty && lhs.rime == rhs.rime
    }

    /// Extracts deduplicated 2...8-char candidate query spans from a spoken user goal after
    /// stripping generic Chinese syntax wrappers (zero app/domain hardcoding).
    static func extractQuerySpans(from goal: String) -> [String] {
        let cleanedGoal = normalizeDigits(goal).trimmed
        guard !cleanedGoal.isEmpty else { return [] }

        var spans = [String]()
        var seen = Set<String>()

        func consider(_ raw: String) {
            let trimmed = raw.trimmed
            guard (2...8).contains(trimmed.count) else { return }
            guard !syntaxStopwords.contains(trimmed) else { return }
            guard !isPureNumericDateOrSymbol(trimmed) else { return }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { return }
            spans.append(trimmed)
        }

        let chunks = cleanedGoal.components(separatedBy: labelDelimiters).map(\.trimmed).filter { !$0.isEmpty }
        for chunk in chunks {
            // Pass 1: preserve intact boundaries (protects names containing wrapper chars like "马里奥").
            let stripped = stripBoundaryWrappers(chunk)
            consider(stripped)
            if stripped != chunk {
                consider(chunk)
            }

            // Pass 2: split embedded clause connectors/wrappers (handles "给陈涛发个消息", "把文件发给陈涛").
            for piece in splitOnSyntaxWrappers(chunk) {
                let cleanPiece = stripBoundaryWrappers(piece)
                consider(cleanPiece)
                // Pass 3: if an unpunctuated Han tail is still > 8 chars, include trailing object spans (2..4 Han chars).
                if cleanPiece.count > 8, isAllHan(cleanPiece) {
                    for len in [4, 3, 2] {
                        consider(String(cleanPiece.suffix(len)))
                    }
                }
            }
        }
        return spans
    }

    /// Extracts distinct 2...16-char CJK/alphanumeric option spans from a `.question` blocker
    /// in `<0.15ms` (zero domain keywords) so phonetic matching can disambiguate short ASR replies
    /// against AirCue's immediately preceding question options.
    static func extractBlockerOptionCandidates(from blockerText: String) -> [VisibleCandidateInput] {
        let clippedPrefix = String(blockerText.drop(while: \.isWhitespace).prefix(200)).trimmed
        let clipped = normalizeDigits(clippedPrefix)
        guard !clipped.isEmpty else { return [] }

        var seen = Set<String>()
        var candidates = [VisibleCandidateInput]()
        candidates.reserveCapacity(16)

        func emit(_ raw: String) {
            guard candidates.count < 16 else { return }
            let token = raw.trimmed
            guard (2...16).contains(token.count) else { return }
            guard !isPureNumericDateOrSymbol(token) else { return }
            let key = token.lowercased()
            guard seen.insert(key).inserted else { return }
            candidates.append(VisibleCandidateInput(label: token, source: .ocr, unitRect: nil))
        }

        for segment in splitQuotedBlockerSegments(clipped) {
            guard candidates.count < 16 else { break }
            if segment.isQuoted {
                let inner = segment.text.trimmed
                let scanned = scanBlockerOptionTokens(in: inner)
                if scanned.count == 1, scanned[0] == inner, (2...16).contains(inner.count) {
                    emit(inner)
                    continue
                }
            }
            for rawToken in scanBlockerOptionTokens(in: segment.text) {
                let split = splitBlockerConnectors(rawToken)
                for piece in split.pieces {
                    let cleaned = cleanBlockerOptionBoundary(piece, allowChoiceLeadStrip: split.hadConnector)
                    emit(cleaned)
                    if candidates.count >= 16 { break }
                }
                if candidates.count >= 16 { break }
            }
        }
        return candidates
    }

    private static func splitQuotedBlockerSegments(_ text: String) -> [(text: String, isQuoted: Bool)] {
        var out = [(text: String, isQuoted: Bool)]()
        var unquotedStart = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if let pair = blockerOptionQuotePairs.first(where: { $0.open == ch }) {
                let afterOpen = text.index(after: idx)
                var scan = afterOpen
                var matchedClose: String.Index?
                while scan < text.endIndex {
                    let cur = text[scan]
                    if cur == "\n" || cur == "\r" { break }
                    if cur == pair.close {
                        matchedClose = scan
                        break
                    }
                    scan = text.index(after: scan)
                }
                if let closeIdx = matchedClose {
                    if unquotedStart < idx {
                        out.append((String(text[unquotedStart..<idx]), false))
                    }
                    if afterOpen < closeIdx {
                        out.append((String(text[afterOpen..<closeIdx]), true))
                    }
                    idx = text.index(after: closeIdx)
                    unquotedStart = idx
                    continue
                }
            }
            idx = text.index(after: idx)
        }
        if unquotedStart < text.endIndex {
            out.append((String(text[unquotedStart..<text.endIndex]), false))
        }
        return out
    }

    private static func scanBlockerOptionTokens(in text: String) -> [String] {
        let chars = Array(text)
        var tokens = [String]()
        var buffer = String()

        func isASCIIAlnum(_ c: Character) -> Bool {
            c.isASCII && (c.isLetter || c.isNumber)
        }

        func isAllowedScalar(_ scalar: UnicodeScalar) -> Bool {
            isHanScalar(scalar)
                || (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39)
        }

        func flush() {
            if !buffer.isEmpty {
                tokens.append(buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }

        for idx in chars.indices {
            let ch = chars[idx]
            if ch == "." {
                let prev: Character? = idx > 0 ? chars[idx - 1] : nil
                let next: Character? = idx + 1 < chars.count ? chars[idx + 1] : nil
                if let prev, let next, isASCIIAlnum(prev), isASCIIAlnum(next) {
                    let isNumericListHeader = buffer.count <= 2
                        && !buffer.isEmpty
                        && buffer.allSatisfy { $0.isASCII && $0.isNumber }
                        && next.isASCII && next.isUppercase
                    if !isNumericListHeader {
                        buffer.append(ch)
                        continue
                    }
                }
                flush()
                continue
            }
            if ch.unicodeScalars.allSatisfy(isAllowedScalar) {
                buffer.append(ch)
            } else {
                flush()
            }
        }
        flush()
        return tokens
    }

    private static func splitBlockerConnectors(_ token: String) -> (pieces: [String], hadConnector: Bool) {
        var pieces = [String]()
        var segmentStart = token.startIndex
        var cursor = token.startIndex
        var hadConnector = false

        while cursor < token.endIndex {
            var matched: String?
            for conn in blockerOptionConnectors where token[cursor...].hasPrefix(conn) {
                if matched == nil || conn.count > matched!.count {
                    matched = conn
                }
            }
            if let conn = matched {
                if segmentStart < cursor {
                    pieces.append(String(token[segmentStart..<cursor]))
                }
                cursor = token.index(cursor, offsetBy: conn.count)
                segmentStart = cursor
                hadConnector = true
            } else {
                cursor = token.index(after: cursor)
            }
        }
        if segmentStart < token.endIndex {
            pieces.append(String(token[segmentStart..<token.endIndex]))
        }
        return (pieces, hadConnector)
    }

    private static func cleanBlockerOptionBoundary(_ raw: String, allowChoiceLeadStrip: Bool) -> String {
        var current = raw
        var allowSingleChoiceLead = allowChoiceLeadStrip
        var changed = true
        while changed && current.count >= 2 {
            changed = false
            for lead in blockerQuestionLeadPrefixes {
                if current == lead {
                    return ""
                }
                if current.hasPrefix(lead) && current.count - lead.count >= 2 {
                    current = String(current.dropFirst(lead.count))
                    allowSingleChoiceLead = true
                    changed = true
                    break
                }
            }
            if changed { continue }
            if allowSingleChoiceLead, let first = current.first,
               blockerChoiceLeadSingleChars.contains(first), current.count >= 3 {
                current = String(current.dropFirst())
                changed = true
            }
        }
        if current.hasPrefix("如") && current.count >= 3 {
            current = String(current.dropFirst())
        }
        if current.hasSuffix("等") && current.count >= 3 {
            current = String(current.dropLast())
        }
        return current
    }

    /// Compares a single query span against a single visible label (including substring windows inside
    /// longer titles up to 20 chars). Returns nil if excluded (e.g. digit mismatch or noise).
    static func compare(query: String, label: String) -> (kind: PhoneticMatch.MatchKind, distance: Int, isFullLabel: Bool)? {
        let q = normalizeDigits(query).trimmed
        let l = normalizeDigits(label).trimmed
        guard (2...8).contains(q.count), (2...20).contains(l.count) else { return nil }

        // 1. Exact literal match (full label or delimiter-separated token or >=3-char substring).
        let qLower = q.lowercased()
        let lLower = l.lowercased()
        if qLower == lLower {
            return (.exactLiteral, 0, true)
        }
        let tokens = l.components(separatedBy: labelDelimiters).map(\.trimmed).filter { !$0.isEmpty }
        if tokens.contains(where: { $0.lowercased() == qLower }) {
            return (.exactLiteral, 0, false)
        }
        if q.count >= 3, lLower.contains(qLower), extractDigits(q) == extractDigits(l) || extractDigits(q).isEmpty {
            return (.exactLiteral, 0, false)
        }

        // 2. Strict exclusion for pure numeric / date / symbol tokens & digit mismatches.
        guard !isPureNumericDateOrSymbol(q), !isPureNumericDateOrSymbol(l) else { return nil }
        let qDigits = extractDigits(q)
        if !qDigits.isEmpty {
            // Digits present in query: digits MUST match identically and distance > 0 is strictly forbidden!
            let lDigits = extractDigits(l)
            guard qDigits == lDigits else { return nil }
            let qNonHan = nonHanSkeleton(q)
            let lNonHan = nonHanSkeleton(l)
            guard qNonHan == lNonHan else { return nil }
            let qHan = hanOnly(q)
            let lHan = hanOnly(l)
            guard qHan.count >= 2, qHan.count == lHan.count else { return nil }
            if let hit = comparePureHan(query: qHan, target: lHan), hit.distance == 0 {
                return (hit.kind, 0, true)
            }
            return nil
        }

        // 3. Pure Han phonetic matching (full label, delimiter tokens, and valid Han windows).
        guard isAllHan(q) else { return nil }
        let qLen = q.count

        // 3a. Direct full-label match when label is pure Han of equal length.
        if isAllHan(l) && l.count == qLen {
            if let hit = comparePureHan(query: q, target: l) {
                return (hit.kind, hit.distance, true)
            }
            return nil
        }

        var best: (kind: PhoneticMatch.MatchKind, distance: Int, isFullLabel: Bool)?

        func record(_ candidate: (kind: PhoneticMatch.MatchKind, distance: Int, isFullLabel: Bool)) {
            guard let current = best else {
                best = candidate
                return
            }
            let cRank = matchKindRank(candidate.kind)
            let curRank = matchKindRank(current.kind)
            if cRank < curRank
                || (cRank == curRank && candidate.distance < current.distance)
                || (cRank == curRank && candidate.distance == current.distance && candidate.isFullLabel && !current.isFullLabel) {
                best = candidate
            }
        }

        // 3b. Evaluate each delimiter-separated token independently (so timestamps like "陈韬 18:30" never poison "陈韬").
        for token in tokens {
            guard extractDigits(token).isEmpty, !isPureNumericDateOrSymbol(token) else { continue }
            for run in extractHanRuns(from: token) where run.count >= qLen && run.count <= 20 {
                if run.count == qLen {
                    if let hit = comparePureHan(query: q, target: run) {
                        record((hit.kind, hit.distance, token == l && run == l))
                    }
                    continue
                }
                let chars = Array(run)
                // For 2-char names inside long runs (>6 chars), restrict to prefix to avoid random prose middle hits.
                let maxStart = (qLen == 2 && chars.count > 6) ? 0 : (chars.count - qLen)
                for start in 0...maxStart {
                    let window = String(chars[start..<(start + qLen)])
                    if let hit = comparePureHan(query: q, target: window) {
                        record((hit.kind, hit.distance, false))
                    }
                }
            }
        }
        return best
    }

    /// Matches extracted query spans from `goal` against deduplicated visible candidates,
    /// returning up to `maxResults` (default 5) ranked matches with surface-level literal & homophone counts.
    static func match(
        goal: String,
        candidates: [VisibleCandidateInput],
        maxResults: Int = 5
    ) -> [PhoneticMatch] {
        let spans = extractQuerySpans(from: goal)
        return match(querySpans: spans, candidates: candidates, maxResults: maxResults)
    }

    /// Matches a direct search/target query (e.g. from `Action.search`) against deduplicated visible candidates.
    static func match(
        query: String,
        candidates: [VisibleCandidateInput],
        maxResults: Int = 5
    ) -> [PhoneticMatch] {
        let clean = normalizeDigits(query).trimmed
        guard !clean.isEmpty else { return [] }
        var spans = [String]()
        if (2...8).contains(clean.count) && !isPureNumericDateOrSymbol(clean) {
            spans.append(clean)
        }
        for extracted in extractQuerySpans(from: clean) where !spans.contains(extracted) {
            spans.append(extracted)
        }
        return match(querySpans: spans, candidates: candidates, maxResults: maxResults)
    }

    private static func match(
        querySpans: [String],
        candidates: [VisibleCandidateInput],
        maxResults: Int
    ) -> [PhoneticMatch] {
        guard !querySpans.isEmpty, !candidates.isEmpty, maxResults > 0 else { return [] }
        let deduped = deduplicateCandidates(candidates)
        guard !deduped.isEmpty else { return [] }

        struct RawHit {
            let querySpan: String
            let candidate: VisibleCandidateInput
            let kind: PhoneticMatch.MatchKind
            let distance: Int
            let isFullLabel: Bool
            let hasLiteralMatchOnSurface: Bool
            let homophoneCount: Int
        }

        var allHits = [RawHit]()

        for span in querySpans {
            var spanMatches = [(candidate: VisibleCandidateInput, kind: PhoneticMatch.MatchKind, distance: Int, isFullLabel: Bool)]()
            var hasLiteral = false
            var homophoneLabels = Set<String>()

            for candidate in deduped {
                guard let result = compare(query: span, label: candidate.label) else { continue }
                if result.kind == .exactLiteral {
                    hasLiteral = true
                } else {
                    homophoneLabels.insert(candidate.label.lowercased())
                }
                spanMatches.append((candidate, result.kind, result.distance, result.isFullLabel))
            }

            let homophoneCount = homophoneLabels.count
            for item in spanMatches {
                allHits.append(RawHit(
                    querySpan: span,
                    candidate: item.candidate,
                    kind: item.kind,
                    distance: item.distance,
                    isFullLabel: item.isFullLabel,
                    hasLiteralMatchOnSurface: hasLiteral,
                    homophoneCount: item.kind == .exactLiteral ? homophoneCount : max(1, homophoneCount)
                ))
            }
        }

        guard !allHits.isEmpty else { return [] }

        func priorityTier(_ hit: RawHit) -> Int {
            switch hit.kind {
            case .exactHomophone:
                return hit.hasLiteralMatchOnSurface ? 2 : 0
            case .exactLiteral:
                return 1
            case .nearHomophone:
                return hit.hasLiteralMatchOnSurface ? 4 : 3
            }
        }

        let sorted = allHits.sorted { a, b in
            let ta = priorityTier(a)
            let tb = priorityTier(b)
            if ta != tb { return ta < tb }
            if a.isFullLabel != b.isFullLabel { return a.isFullLabel }
            if a.querySpan.count != b.querySpan.count { return a.querySpan.count > b.querySpan.count }
            if a.distance != b.distance { return a.distance < b.distance }
            if a.candidate.source != b.candidate.source { return a.candidate.source == .ax }
            if a.candidate.label.count != b.candidate.label.count { return a.candidate.label.count < b.candidate.label.count }
            return a.candidate.label < b.candidate.label
        }

        var results = [PhoneticMatch]()
        var emittedLabels = Set<String>()
        for hit in sorted {
            let labelKey = hit.candidate.label.lowercased()
            guard emittedLabels.insert(labelKey).inserted else { continue }
            results.append(PhoneticMatch(
                querySpan: hit.querySpan,
                label: hit.candidate.label,
                matchKind: hit.kind,
                distance: hit.distance,
                source: hit.candidate.source,
                unitRect: hit.candidate.unitRect,
                hasLiteralMatchOnSurface: hit.hasLiteralMatchOnSurface,
                homophoneCount: hit.homophoneCount
            ))
            if results.count >= maxResults { break }
        }
        return results
    }

    // MARK: - Core Han Phonetic Rules

    private static func comparePureHan(query: String, target: String) -> (kind: PhoneticMatch.MatchKind, distance: Int)? {
        guard query.count == target.count, query.count >= 2 else { return nil }
        if query == target {
            return (.exactLiteral, 0)
        }
        let qSyl = pinyinSyllables(query)
        let tSyl = pinyinSyllables(target)
        let count = query.count
        guard qSyl.count == count, tSyl.count == count else { return nil }

        var mismatchIndices = [Int]()
        for idx in 0..<count where qSyl[idx] != tSyl[idx] {
            mismatchIndices.append(idx)
        }

        if mismatchIndices.isEmpty {
            return (.exactHomophone, 0)
        }

        // 2-char Han span: ONLY exactHomophone (distance == 0). No 1-char edit noise!
        if count == 2 {
            return nil
        }

        // 3-char Han span: at most 1 syllable differing in classic fuzzy onset/coda table.
        if count == 3 {
            guard mismatchIndices.count == 1 else { return nil }
            let idx = mismatchIndices[0]
            guard isClassicFuzzySyllablePair(qSyl[idx], tSyl[idx]) else { return nil }
            return (.nearHomophone, 1)
        }

        // >= 4-char Han span: >= 75% exact syllables + at most 1 differing syllable matching
        // either classic fuzzy onset/coda OR exact same rime vowel nucleus (e.g. qiu <-> xiu).
        let exactCount = count - mismatchIndices.count
        guard mismatchIndices.count == 1, exactCount * 4 >= count * 3 else { return nil }
        let idx = mismatchIndices[0]
        if isClassicFuzzySyllablePair(qSyl[idx], tSyl[idx]) || sharesRimeNucleus(qSyl[idx], tSyl[idx]) {
            return (.nearHomophone, 1)
        }
        return nil
    }

    // MARK: - Candidate & Text Helpers

    private static func deduplicateCandidates(_ raw: [VisibleCandidateInput]) -> [VisibleCandidateInput] {
        var indexByKey = [String: Int]()
        var out = [VisibleCandidateInput]()
        for item in raw {
            let label = item.label.trimmed
            guard (2...20).contains(label.count) else { continue }
            let key = label.lowercased()
            let normalizedItem = VisibleCandidateInput(label: label, source: item.source, unitRect: item.unitRect)
            if let existingIdx = indexByKey[key] {
                let existing = out[existingIdx]
                // Prefer AX with rect, or any candidate providing a unitRect when the existing one lacks one.
                let preferNew = (existing.unitRect == nil && normalizedItem.unitRect != nil)
                    || (existing.source == .ocr && normalizedItem.source == .ax && normalizedItem.unitRect != nil)
                if preferNew {
                    out[existingIdx] = normalizedItem
                }
            } else {
                indexByKey[key] = out.count
                out.append(normalizedItem)
            }
        }
        return out
    }

    private static func matchKindRank(_ kind: PhoneticMatch.MatchKind) -> Int {
        switch kind {
        case .exactLiteral: return 0
        case .exactHomophone: return 1
        case .nearHomophone: return 2
        }
    }

    private static func stripBoundaryWrappers(_ input: String) -> String {
        var current = input.trimmed
        var changed = true
        while changed && !current.isEmpty {
            changed = false
            for wrapper in multiCharWrappers {
                if current.hasPrefix(wrapper) && current.count > wrapper.count {
                    current = String(current.dropFirst(wrapper.count)).trimmed
                    changed = true
                }
                if current.hasSuffix(wrapper) && current.count > wrapper.count {
                    current = String(current.dropLast(wrapper.count)).trimmed
                    changed = true
                }
            }
            if let first = current.first, singleCharWrappers.contains(first), current.count > 1 {
                current = String(current.dropFirst()).trimmed
                changed = true
            }
            if let last = current.last, singleCharWrappers.contains(last), current.count > 1 {
                current = String(current.dropLast()).trimmed
                changed = true
            }
        }
        return current
    }

    private static func splitOnSyntaxWrappers(_ input: String) -> [String] {
        var work = input
        for wrapper in multiCharWrappers {
            work = work.replacingOccurrences(of: wrapper, with: " ")
        }
        var out = [String]()
        var buffer = ""
        for ch in work {
            if ch.isWhitespace || singleCharWrappers.contains(ch) {
                let trimmed = buffer.trimmed
                if !trimmed.isEmpty { out.append(trimmed) }
                buffer.removeAll(keepingCapacity: true)
            } else {
                buffer.append(ch)
            }
        }
        let tail = buffer.trimmed
        if !tail.isEmpty { out.append(tail) }
        return out
    }

    private static func isHanScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v)
            || (0x3400...0x4DBF).contains(v)
            || (0x20000...0x2A6DF).contains(v)
            || (0xF900...0xFAFF).contains(v)
    }

    private static func isAllHan(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy(isHanScalar)
    }

    private static func hanOnly(_ text: String) -> String {
        String(text.unicodeScalars.filter(isHanScalar).map(Character.init))
    }

    private static func nonHanSkeleton(_ text: String) -> String {
        String(text.unicodeScalars.filter { !isHanScalar($0) }.map(Character.init)).lowercased()
    }

    private static func extractHanRuns(from text: String) -> [String] {
        var runs = [String]()
        var current = ""
        for ch in text {
            if ch.unicodeScalars.allSatisfy(isHanScalar) {
                current.append(ch)
            } else {
                if !current.isEmpty {
                    runs.append(current)
                    current.removeAll(keepingCapacity: true)
                }
            }
        }
        if !current.isEmpty { runs.append(current) }
        return runs
    }

    private static func normalizeDigits(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            if scalar.value >= 0xFF10 && scalar.value <= 0xFF19,
               let ascii = UnicodeScalar(scalar.value - 0xFF10 + 0x30) {
                out.unicodeScalars.append(ascii)
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func extractDigits(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value >= 0x30 && $0.value <= 0x39 }.map(Character.init))
    }

    private static func isPureNumericDateOrSymbol(_ text: String) -> Bool {
        guard !text.isEmpty else { return true }
        let hasLetterOrHan = text.unicodeScalars.contains { scalar in
            isHanScalar(scalar) || (scalar.value >= 0x41 && scalar.value <= 0x5A) || (scalar.value >= 0x61 && scalar.value <= 0x7A)
        }
        if !hasLetterOrHan { return true }
        if text.allSatisfy({ chineseNumericDateChars.contains($0) }) {
            return true
        }
        return false
    }
}
