import Foundation

/// Only strip an introduction at the very start of a command. Returning an
/// untouched suffix keeps quotes, dictated text and subsequent steps intact.
/// Pure O(n) hand-written prefix scanner (zero regexes, aligned with Skydive).
enum SpokenPrefix {
    private static let numChars = Set("一二三四五六七八九十百零两0123456789０１２３４５６７８９")
    private static let introTailPunct = Set("，,、。；;：:！!")
    private static let numberDelim = Set("、，,。．.：:)）")
    private static let fillerDelim = Set("，,。")
    private static let pureVocalFillers: Set<Character> = ["呃", "嗯", "啊", "哎", "诶", "唔"]
    private static let fillerPunct = Set("，,。.")
    private static let courtesyPunct = Set("，,")

    private static let openingWords = [
        "你好呀", "你好啊", "您好呀", "你好", "您好", "哈喽", "嗨", "喂",
        "首先的话", "首先是", "首先呢", "首先",
        "其次是", "其次呢", "其次",
        "最后一步", "最后",
        "先"
    ]
    private static let fillerMulti = ["那个", "这个", "好的", "好", "那么", "那就"]
    private static let fillerRepeat: Set<Character> = ["嗯", "呃", "啊"]
    private static let courtesyWords = [
        "接下来", "麻烦你", "麻烦", "请你", "请", "你来", "你",
        "帮我", "给我", "替我", "然后", "接着", "现在", "再"
    ]
    private static let actionWords = [
        "点一下", "按回车", "打开", "切换", "切到", "切回", "启动", "进入",
        "关闭", "关掉", "关上", "退出", "搜索", "搜", "检索", "查找", "找",
        "选择", "选中", "点击", "点开", "双击", "右键", "播放", "暂停",
        "继续", "返回", "前进", "刷新", "滚动", "滑动", "拖动", "放大",
        "缩小", "输入", "写入", "写下", "填写", "发送", "发给", "回复",
        "提交", "复制", "粘贴", "保存", "新建", "创建", "删除", "撤销",
        "下载", "上传", "截图", "按下", "按住"
    ]
    private static let prepositionalVerbs = [
        "检索", "查找", "找", "打开", "点击", "选中", "播放", "输入", "写入", "发送", "新建", "创建", "搜"
    ]
    private static let uiLocationContainers = [
        "浏览器", "网页", "网站", "页面", "搜索框", "搜索栏", "输入框", "对话框", "地址栏", "网址栏", "标签页", "窗口"
    ]
    private static let prepositionalStops = Set("，,。；;“「『”」』不别")
    private static let englishActions = ["open", "search", "switch", "click", "type", "press", "send", "close"]

    private static func skipSpaces(_ s: Substring) -> Substring {
        s.drop(while: \.isWhitespace)
    }

    private static func stripOpening(_ slice: Substring) -> Substring? {
        var r = skipSpaces(slice)
        if let word = openingWords.first(where: r.hasPrefix) {
            r = r.dropFirst(word.count)
        } else if r.hasPrefix("第") {
            let afterDi = r.dropFirst()
            let digits = afterDi.prefix(5).prefix(while: { numChars.contains($0) })
            guard !digits.isEmpty else { return nil }
            var afterDigits = afterDi.dropFirst(digits.count)
            guard afterDigits.hasPrefix("步") else { return nil }
            afterDigits = afterDigits.dropFirst()
            if afterDigits.hasPrefix("呢") || afterDigits.hasPrefix("是") {
                afterDigits = afterDigits.dropFirst()
            }
            r = afterDigits
        } else {
            return nil
        }
        return r.drop(while: { $0.isWhitespace || introTailPunct.contains($0) })
    }

    private static func stripNumber(_ slice: Substring) -> Substring? {
        var r = skipSpaces(slice)
        if let first = r.first, first == "（" || first == "(" {
            let inner = r.dropFirst()
            let digits = inner.prefix(5).prefix(while: { numChars.contains($0) })
            guard !digits.isEmpty else { return nil }
            let afterDigits = inner.dropFirst(digits.count)
            guard let close = afterDigits.first, close == "）" || close == ")" else { return nil }
            return skipSpaces(afterDigits.dropFirst())
        }
        if r.hasPrefix("第") { r = r.dropFirst() }
        let digits = r.prefix(5).prefix(while: { numChars.contains($0) })
        guard !digits.isEmpty else { return nil }
        let afterDigits = r.dropFirst(digits.count)
        guard let delim = afterDigits.first, numberDelim.contains(delim) else { return nil }
        return skipSpaces(afterDigits.dropFirst())
    }

    private static func stripFiller(_ slice: Substring) -> Substring? {
        var r = skipSpaces(slice)
        if let first = r.first, fillerRepeat.contains(first) {
            r = r.drop(while: { $0 == first })
        } else if let word = fillerMulti.first(where: r.hasPrefix) {
            r = r.dropFirst(word.count)
        } else {
            return nil
        }
        let after = r.drop(while: { $0.isWhitespace || fillerDelim.contains($0) })
        guard after.startIndex != r.startIndex else { return nil }
        return after
    }

    private static func stripCourtesy(_ slice: Substring) -> Substring? {
        if let word = courtesyWords.first(where: slice.hasPrefix) {
            return slice.dropFirst(word.count).drop(while: { $0.isWhitespace || courtesyPunct.contains($0) })
        }
        // Recover when server VAD clips the leading "然" of "然后点击..." -> "后点击..."
        if slice.hasPrefix("后"), !slice.hasPrefix("后退"), !slice.hasPrefix("后台") {
            let after = slice.dropFirst().drop(while: { $0.isWhitespace || courtesyPunct.contains($0) })
            if actionWords.contains(where: after.hasPrefix) {
                return after
            }
        }
        return nil
    }

    private static func startsWithAction(_ slice: Substring) -> Bool {
        if actionWords.contains(where: slice.hasPrefix) { return true }
        if let first = slice.first, first == "用" || first == "去" || first == "在" {
            let rest = slice.dropFirst()
            var consumed = 0
            var cursor = rest.startIndex
            while cursor < rest.endIndex && consumed < 24 {
                let ch = rest[cursor]
                if ch.isWhitespace || prepositionalStops.contains(ch) { break }
                cursor = rest.index(after: cursor)
                consumed += 1
                let tail = rest[cursor...]
                if prepositionalVerbs.contains(where: tail.hasPrefix) { return true }
            }
            let locationSpan = rest[..<cursor]
            if !locationSpan.isEmpty, uiLocationContainers.contains(where: locationSpan.contains) {
                return true
            }
        }
        let lower = slice.prefix(10).lowercased()
        for word in englishActions where lower.hasPrefix(word) {
            let nextIdx = lower.index(lower.startIndex, offsetBy: word.count)
            if nextIdx == lower.endIndex { return true }
            let nextChar = lower[nextIdx]
            if !nextChar.isLetter && !nextChar.isNumber && nextChar != "_" { return true }
        }
        return false
    }

    /// Strips leading pure vocal hesitation fillers (`呃`, `嗯`, `啊`, `哎`, `诶`, `唔`,
    /// repeated runs like `呃呃`/`嗯嗯`, plus optional trailing comma/period/space)
    /// and strictly comma-delimited `"那个，"`/`"嗯，"`/`"啊，"` without ever stripping
    /// bare demonstratives such as `"这个字幕"`, `"那个气泡"`, or `"左侧那个 Codex"`.
    static func stripLeadingFillers(_ text: String) -> String {
        var slice = skipSpaces(text[...])
        var didStrip = false
        for _ in 0..<8 {
            let head = skipSpaces(slice)
            if head.hasPrefix("那个") {
                let afterWord = head.dropFirst(2)
                if let punct = afterWord.first, punct == "，" || punct == "," {
                    slice = afterWord.drop(while: { $0.isWhitespace || fillerPunct.contains($0) })
                    didStrip = true
                    continue
                }
                break
            }
            if let first = head.first, pureVocalFillers.contains(first) {
                let afterRun = head.drop(while: { $0 == first })
                if let next = afterRun.first, !next.isWhitespace, !fillerPunct.contains(next) {
                    if (first == "哎" && (next == "呀" || next == "哟" || next == "呦")) ||
                        (first == "啊" && next == "哈") ||
                        (first == "嗯" && next == "哼") {
                        break
                    }
                }
                slice = afterRun.drop(while: { $0.isWhitespace || fillerPunct.contains($0) })
                didStrip = true
                continue
            }
            break
        }
        guard didStrip else { return text }
        let remaining = String(slice)
        let substantive = remaining.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        )
        return substantive.isEmpty ? text : remaining
    }

    static func clean(_ text: String) -> String {
        var suffix = text[...]
        let trimmedHead = skipSpaces(suffix)
        if trimmedHead.hasPrefix("后"), !trimmedHead.hasPrefix("后退"), !trimmedHead.hasPrefix("后台") {
            let afterClipped = trimmedHead.dropFirst().drop(while: { $0.isWhitespace || courtesyPunct.contains($0) })
            if actionWords.contains(where: afterClipped.hasPrefix) {
                return String(afterClipped)
            }
        }
        var introduction = false
        var numbered = false
        for _ in 0..<8 {
            if let next = stripOpening(suffix) {
                introduction = true
                suffix = next
            } else if let next = stripNumber(suffix) {
                numbered = true
                suffix = next
            } else if let next = stripFiller(suffix) {
                suffix = next
            } else {
                break
            }
        }
        guard introduction || numbered else { return text }
        // A number alone can be a selection or an answer to a question.
        if suffix.isEmpty { return introduction ? "" : text }
        var head = suffix
        for _ in 0..<6 {
            guard let next = stripCourtesy(head) else { break }
            head = next
        }
        guard startsWithAction(head) else { return text }
        return String(suffix)
    }
}
