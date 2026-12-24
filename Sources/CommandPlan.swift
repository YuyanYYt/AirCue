import Foundation

/// Independent, explicitly addressed steps. Only a definite application
/// boundary can end a clause. Never cut quoted or dictated content into tasks.
/// Pure O(n) hand-written boundary scanner (zero regexes, aligned with Skydive).
enum CommandPlan {
    private static let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。；;！!"))
    private static let punctBoundary: Set<Character> = ["，", ",", "。", ";", "；", "\n"]
    private static let connectors = ["接下来", "然后", "接着", "并且", "再"]
    private static let courtesy = ["麻烦你", "请你", "麻烦", "请", "帮我", "给我", "替我", "再"]
    private static let stageVerbs = ["切换到", "切换至", "打开", "关闭", "关掉", "关上", "退出", "切到", "启动", "进入"]

    private static func stripEmptySearchRestart(_ text: String) -> String? {
        var r = text[...]
        while let p = ["请你", "请", "帮我", "给我", "再", "然后"].first(where: r.hasPrefix) {
            r = r.dropFirst(p.count).drop(while: \.isWhitespace)
        }
        if r.hasPrefix("去") { r = r.dropFirst() }
        guard let v = ["搜索一下", "搜一下", "搜索"].first(where: r.hasPrefix) else { return nil }
        r = r.dropFirst(v.count)
        guard let punct = r.first, "，,。".contains(punct) else { return nil }
        r = r.dropFirst().drop(while: \.isWhitespace)
        var look = r
        if let p2 = ["帮我", "请", "给我"].first(where: look.hasPrefix) { look = look.dropFirst(p2.count) }
        guard let act = ["点击", "点开", "播放", "点一下"].first(where: look.hasPrefix) else { return nil }
        look = look.dropFirst(act.count)
        guard look.hasPrefix("第"), let d = look.dropFirst().first, "一二三四五六七八九十0123456789".contains(d) else { return nil }
        return String(r)
    }

    private static func startsWithStageVerb(_ slice: Substring) -> Bool {
        var r = slice
        for _ in 0..<8 {
            if let word = courtesy.first(where: r.hasPrefix) {
                r = r.dropFirst(word.count).drop(while: \.isWhitespace)
            } else {
                break
            }
        }
        return stageVerbs.contains(where: r.hasPrefix)
    }

    /// Single-pass hand-written scanner matching explicit clause separators before app stage verbs.
    private static func scanBoundaries(in text: String) -> [Range<String.Index>] {
        var matches = [Range<String.Index>]()
        var i = text.startIndex
        while i < text.endIndex {
            let sub = text[i...]
            var end: String.Index?
            if let ch = sub.first, punctBoundary.contains(ch) {
                var after = sub.dropFirst().drop(while: \.isWhitespace)
                if let conn = connectors.first(where: after.hasPrefix) {
                    after = after.dropFirst(conn.count).drop(while: \.isWhitespace)
                }
                if startsWithStageVerb(after) { end = after.startIndex }
            } else if let conn = connectors.first(where: sub.hasPrefix) {
                let after = sub.dropFirst(conn.count).drop(while: \.isWhitespace)
                if startsWithStageVerb(after) { end = after.startIndex }
            }
            if let end, end > i {
                matches.append(i..<end)
                i = end
            } else {
                i = text.index(after: i)
            }
        }
        return matches
    }

    static func closeTarget(_ text: String, apps: [AppTarget]) -> AppTarget? {
        CloseCommand.parse(text, apps: apps, current: nil)?.target
    }

    static func steps(_ goal: String, apps: [AppTarget]) -> [String] {
        // Never split multi-line ULB preemptive-replan meta-prompts.
        if goal.trimmed.hasPrefix("原目标：") { return [goal] }
        let collapsedGoal = DestructiveGuard.collapseStutteredVerbs(goal)
        let text = SpokenPrefix.clean(collapsedGoal).trimmingCharacters(in: trim)
        guard !text.isEmpty, !["输入", "写入", "写下", "转发", "发给", "发消息", "发送", "回复", "粘贴", "复制", "记录", "内容是", "告诉", "原样", "不要", "不用", "别再", "如果", "除非"]
            .contains(where: text.contains) else { return [goal] }
        // A spoken restart without a search term, followed by a ranked click.
        // Leave dictated content and complete searches untouched.
        if let rest = stripEmptySearchRestart(text) {
            return [rest]
        }
        if let target = AppTarget.requestedStart(text, apps: apps), target.onlyLaunch(text) { return [text] }
        // "Open browser, open site, search X" is one scoped request. An
        // installed app with the site's name must not steal the second verb.
        if let browser = BrowserTask.initialApp(text, from: nil, apps: apps), browser.webCapable,
           let site = BrowserTask.parse(text, in: browser), site.open, site.destination != nil { return [text] }
        // Scan candidate boundaries once, keeping everything inside quotes intact.
        var pieces = [(text: String, progressive: Bool)]()
        var start = text.startIndex
        var nextProgressive = false
        let boundaries = scanBoundaries(in: text)
        guard !boundaries.isEmpty, boundaries.count <= 12 else { return [text] }
        for range in boundaries {
            guard range.lowerBound > start else { continue }
            let head = String(text[start..<range.lowerBound]).trimmingCharacters(in: trim)
            let tail = String(text[range.upperBound...]).trimmingCharacters(in: trim)
            let separator = String(text[range])
            guard !AppTarget.launchText(head).rest.isEmpty, !tail.isEmpty,
                  !["搜索", "搜", "叫", "是", "为", "名字", "标题", "查找", "的"].contains(where: head.hasSuffix),
                  SearchSyntax.balanced(head) else { continue }
            if let browser = AppTarget.requestedStart(head, apps: apps), browser.webCapable, browser.onlyLaunch(head),
               let end = tail.firstIndex(where: { "，,。；;\n".contains($0) }),
               BrowserTask.parse(head + "，" + tail[..<end], in: browser)?.destination != nil { continue }
            let explicit = AppTarget.launchText(tail).explicit && AppTarget.requestedStart(tail, apps: apps) != nil
            let close = ["关闭", "关掉", "关上", "退出"].contains(where: AppTarget.launchText(tail).rest.hasPrefix)
            if !explicit && !close { continue }
            if !SpokenPrefix.clean(head).isEmpty { pieces.append((head, nextProgressive)) }
            nextProgressive = ["再", "又", "接着", "接下来", "然后"].contains(where: separator.contains)
            start = range.upperBound
        }
        if pieces.isEmpty { return [text] }
        pieces.append((String(text[start...]).trimmingCharacters(in: trim), nextProgressive))
        for item in pieces {
            let parsed = AppTarget.launchText(item.text)
            if !parsed.explicit, ["关闭", "关掉", "关上", "退出"].contains(where: parsed.rest.hasPrefix),
               CloseCommand.parse(item.text, apps: apps, current: apps.first) == nil { return [goal] }
        }
        // Collapse adjacent non-progressive duplicate destructive clauses (e.g. "关闭这个窗口，关闭这个窗口")
        // into a single clause while preserving explicit progressive ("再关闭") or multi-app closes.
        var deduped = [String]()
        for item in pieces {
            if let prev = deduped.last,
               !item.progressive,
               !DestructiveGuard.hasExplicitRepeatOrBatch(item.text),
               let prevClose = CloseCommand.parse(prev, apps: apps, current: apps.first),
               let curClose = CloseCommand.parse(item.text, apps: apps, current: apps.first),
               prevClose.intent == curClose.intent,
               prevClose.target.id == curClose.target.id {
                continue
            }
            deduped.append(item.text)
        }
        return deduped
    }
}
