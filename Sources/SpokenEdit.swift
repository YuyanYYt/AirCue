import Foundation

/// Hot-edits queued or active spoken search terms and ordinal/episode ranks in place
/// without cancelling unaffected preceding steps (e.g., "不对，点第四个" while search runs).
enum SpokenEdit: Equatable {
    case query(String, replacing: String? = nil)
    case rank(String, replacing: String? = nil)

    private static let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？!?；;"))
    static let markers = ["不对不对", "不对", "刚才说错了", "我说错了", "说错了", "纠正一下"]
    static let replacements = ["改为搜索", "换成搜索", "改成搜索", "改搜一下", "改搜索", "改搜", "改成", "换成", "改为"]
    private static let partialPrefixes = markers + replacements +
        ["不是", "说错", "我说错", "纠正", "不要", "不用", "先别", "别点", "别再", "重新", "改点"]

    private static let interjections = ["哦", "噢", "啊", "哎呀", "哎", "嗯", "呃", "那"]

    private static func body(_ phrase: String) -> String {
        var text = phrase.trimmingCharacters(in: trim)
        for _ in 0..<4 {
            if let interj = interjections.first(where: { text.hasPrefix($0) }) {
                let rest = String(text.dropFirst(interj.count))
                if rest.isEmpty || rest.first.map({ trim.contains($0.unicodeScalars.first!) }) == true || markers.contains(where: rest.hasPrefix) {
                    text = rest.trimmingCharacters(in: trim)
                    continue
                }
            }
            if let intro = ["然后", "接着", "接下来"].first(where: text.hasPrefix) {
                text = String(text.dropFirst(intro.count)).trimmingCharacters(in: trim)
                continue
            }
            break
        }
        return text
    }

    static func begins(_ partial: String) -> Bool {
        let phrase = body(partial)
        return partialPrefixes.contains(where: phrase.hasPrefix)
    }

    static func resolvingInline(_ input: String, target: AppTarget?, apps: [AppTarget]) -> String {
        guard input.contains(where: { "，,。；;".contains($0) }),
              partialPrefixes.contains(where: input.contains),
              SearchSyntax.balanced(input),
              LocalActionPlanner.dictatedText(input) == nil else { return input }
        let parts = input.split(whereSeparator: { "，,。；;".contains($0) })
        guard let first = parts.first, parts.count > 1 else { return input }
        var output = String(input[..<first.endIndex])
        var index = 1
        while index < parts.count {
            let part = parts[index]
            let text = body(String(part))
            if begins(text), SearchSyntax.balanced(output) {
                let paired = index + 1 < parts.count && (markers.contains(text) || text.hasPrefix("不是"))
                let last = paired ? index + 1 : index
                let source = String(input[part.startIndex..<parts[last].endIndex])
                if let edit = parse(source), let revised = edit.applying(to: output, target: target, apps: apps) {
                    output = revised
                    index = last + 1
                    continue
                }
            }
            output += input[parts[index - 1].endIndex..<part.endIndex]
            index += 1
        }
        return output + input[parts[parts.count - 1].endIndex...]
    }

    static func parse(_ phrase: String) -> Self? {
        var text = body(phrase)
        let marker = markers.first(where: text.hasPrefix)
        if let marker { text = String(text.dropFirst(marker.count)).trimmingCharacters(in: trim) }
        var previous: String?
        if text.hasPrefix("不是"), let split = text.firstIndex(where: { "，,".contains($0) }) {
            let original = String(text[..<split].dropFirst(2)).trimmed
            let replacement = String(text[text.index(after: split)...]).trimmed
            guard !original.isEmpty, replacement.hasPrefix("是") else { return nil }
            previous = original
            text = replacement
        }
        let verbs = replacements + ["改点"] + (marker == nil && previous == nil ? [] : SearchSyntax.verbs + ["应该是", "应该", "其实是", "要的是", "是"])
        let verb = verbs.first(where: text.hasPrefix)
        if let verb { text = String(text.dropFirst(verb.count)).trimmingCharacters(in: trim) }
        guard !text.isEmpty, marker != nil || verb != nil else { return nil }
        let isSearch = verb?.contains("搜") == true || verb?.contains("查找") == true
        if !isSearch, let range = rankRange(in: text),
           ["", "选", "点", "点击", "点开", "选择", "改点", "要", "播放", "放", "看", "我要看", "我想看"].contains(String(text[..<range.lowerBound]).trimmed),
           ["", "个", "项", "条", "首", "首歌", "集", "话", "个结果", "个视频"].contains(String(text[range.upperBound...]).trimmed) {
            let old = previous.flatMap { original in rankRange(in: original).map { String(original[$0]) } }
            if previous != nil && old == nil { return nil }
            return .rank(String(text[range]), replacing: old)
        }
        guard verb != nil, verb != "改点", !["然后", "接着", "，", ",", "；", ";"].contains(where: text.contains),
              isSearch || !SpeechCommands.isInstruction(text) else { return nil }
        return .query(text, replacing: previous)
    }

    private static func rankRange(in text: String) -> Range<String.Index>? {
        guard let start = text.lastIndex(of: "第") else { return nil }
        let numbers = text[text.index(after: start)...].prefix { $0.isNumber || "零〇一二三四五六七八九十百千万两".contains($0) }
        guard !numbers.isEmpty else { return nil }
        return start..<numbers.endIndex
    }

    func applying(to goal: String, target: AppTarget?, apps: [AppTarget]) -> String? {
        let app = AppTarget.requestedStart(goal, apps: apps) ?? target
        switch self {
        case .rank(let value, let previous):
            guard let range = Self.rankRange(in: goal),
                  previous == nil || previous == String(goal[range]),
                  SearchSyntax.balanced(String(goal[..<range.lowerBound])),
                  SpeechSteering.usesResults(goal) ||
                    app.flatMap({ SearchSequence.parse(goal, target: $0)?.followUp }) != nil else { return nil }
            return goal.replacingCharacters(in: range, with: value)
        case .query(let value, let previous):
            guard let app else { return nil }
            let search = SearchSequence.parse(goal, target: app) ??
                (app.webCapable ? BrowserTask.parse(goal, in: app)?.search : nil)
            guard let search, previous == nil || previous == search.command.query,
                  let verb = SearchSyntax.firstVerb(in: goal) else { return nil }
            let end = search.followUp.flatMap { goal.range(of: $0, options: .backwards)?.lowerBound } ?? goal.endIndex
            guard verb < end, let range = goal.range(of: search.command.query, options: .backwards, range: verb..<end) else { return nil }
            return goal.replacingCharacters(in: range, with: value)
        }
    }

    /// Strips a leading correction preamble (e.g. "哦，说错了，应该是第一百七十一集" -> "播放第一百七十一集")
    /// once the utterance is already executing as the active goal, so multi-step visual planners
    /// do not misread "说错了，应该是..." on Step N as a brand-new mid-run user interruption.
    /// Never alters radical/homophone character explanations (e.g. "加口字旁的嗯").
    static func stripLeadingCorrectionPreamble(_ raw: String) -> String {
        let characterClarifiers = ["字旁", "偏旁", "部首", "同音", "写成", "打成"]
        guard !characterClarifiers.contains(where: raw.contains) else { return raw }
        var text = body(raw)
        guard let marker = markers.first(where: text.hasPrefix) else { return raw }
        text = String(text.dropFirst(marker.count)).trimmingCharacters(in: trim)
        let leadCopulas = ["应该是", "其实是", "要的是", "我说的是", "改成", "换成", "改为", "应该", "是"]
        if let copula = leadCopulas.first(where: text.hasPrefix) {
            text = String(text.dropFirst(copula.count)).trimmingCharacters(in: trim)
        }
        guard !text.isEmpty else { return raw }
        if SearchSequence.episodeLabel(text) != nil {
            return text.hasPrefix("第") ? "播放" + text : text
        }
        if SearchSequence.episodeLabel("播放" + text) != nil {
            return "播放" + text
        }
        if SpeechCommands.isInstruction(text) {
            return text
        }
        return raw
    }
}
