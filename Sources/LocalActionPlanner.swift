import Foundation
import CoreGraphics

/// Safe local fast-path for focused literal dictation and unambiguous unique named AX controls
/// (including trailing ellipsis `…` or parenthesized count badges like `收件箱 (182)`).
/// Never intercepts visual grid/ordinal ranks (`第几行第几个`) or section-qualified labels (`谷歌下面的重要`),
/// keeping those 100% screenshot-grounded.
enum LocalActionPlanner {
    private static let pressableRoles: Set<String> = [
        "AXButton", "AXTab", "AXRadioButton", "AXLink", "AXCheckBox", "AXSwitch",
        "AXMenuItem", "AXMenuButton", "AXPopUpButton"
    ]
    private static let inputRoles: Set<String> = [
        "AXSearchField", "AXTextField", "AXComboBox", "AXTextArea"
    ]

    static func dictation(_ goal: String, in frame: Observation) -> Action? {
        guard inputRoles.contains(frame.ax.focusedRole),
              let field = frame.ax.focusedFrame, field.intersects(frame.bounds),
              let text = dictatedText(goal) else { return nil }
        return Action(kind: .text, text: text)
    }

    static func dictatedText(_ goal: String) -> String? {
        var phrase = SpokenPrefix.clean(goal).trimmed
        for lead in ["然后", "接着", "再", "请", "帮我"] where phrase.hasPrefix(lead) {
            phrase = String(phrase.dropFirst(lead.count)).trimmed
        }
        guard let verb = ["原样输入", "输入文字", "写入文字"].first(where: phrase.hasPrefix) else { return nil }
        var text = String(phrase.dropFirst(verb.count)).trimmed
        if let first = text.first, "：:".contains(first) { text = String(text.dropFirst()).trimmed }
        guard !text.isEmpty, !text.contains(where: \.isNewline) else { return nil }
        let pairs: [Character: Character] = ["“":"”", "「":"」", "『":"』", "‘":"’", "\"":"\""]
        if let first = text.first, let end = pairs[first] {
            guard let close = text.dropFirst().firstIndex(of: end),
                  text[text.index(after: close)...].allSatisfy({ $0.isWhitespace || "。！!".contains($0) }) else { return nil }
            let inner = String(text[text.index(after: text.startIndex)..<close])
            return inner.trimmed.isEmpty ? nil : inner
        }
        if verb == "原样输入" { return text }
        guard !["然后", "接着", "并且", "并按", "再按", "再点", "后按", "帮我", "。", "，", ",", ";", "；"].contains(where: text.contains),
              !SpeechCommands.isInstruction(text) else { return nil }
        return text
    }

    static func namedControl(_ goal: String, in frame: Observation) -> AXItem? {
        guard !frame.ax.items.isEmpty,
              let target = ClickRequest.namedTarget(goal) else { return nil }
        let targetKey = normalizeKey(target.name)
        guard !targetKey.isEmpty else { return nil }
        let visible = target.region.subrect(of: frame.effectiveWindowBounds).intersection(frame.bounds)
        let matches = frame.ax.items.filter { item in
            guard item.canPress, !item.windowControl,
                  pressableRoles.contains(item.role),
                  visible.contains(item.frame.center) else { return false }
            return labelMatches(item.label, targetKey: targetKey)
        }
        return matches.count == 1 ? matches.first : nil
    }

    private static func normalizeKey(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
            .filter { !$0.isWhitespace }
    }

    static func labelMatches(_ rawLabel: String, targetKey: String) -> Bool {
        let value = normalizeKey(rawLabel)
        if value == targetKey { return true }
        for dots in ["…", "..."] where value.hasSuffix(dots) {
            if value.dropLast(dots.count) == targetKey { return true }
        }
        if (value.last == ")" || value.last == "）"),
           let open = value.lastIndex(where: { $0 == "(" || $0 == "（" }),
           value[..<open] == targetKey {
            let count = value[value.index(after: open)...].dropLast()
            if !count.isEmpty && count.allSatisfy(\.isNumber) { return true }
        }
        return false
    }
}
