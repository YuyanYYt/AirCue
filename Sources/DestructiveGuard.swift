import CoreGraphics
import Foundation

/// Captures the concrete foreground target before a destructive close/quit action
/// so idempotency checks rely on physical window/tab liveness rather than blind timers.
struct DestructiveSnapshot: Equatable, Sendable {
    let pid: pid_t
    let bundleID: String
    let windowID: CGWindowID
    let tabCount: Int?
    let title: String
    let appName: String

    func sameTarget(as other: Self, intent: MenuIntent) -> Bool {
        guard pid == other.pid, bundleID == other.bundleID else { return false }
        switch intent {
        case .quit:
            return true
        case .closeWindow:
            return windowID != 0 && windowID == other.windowID
        case .closeTab:
            guard windowID != 0 && windowID == other.windowID else { return false }
            if let lhsTabs = tabCount, let rhsTabs = other.tabCount {
                return lhsTabs == rhsTabs && title == other.title
            }
            return !title.isEmpty && title == other.title
        default:
            return windowID == other.windowID
        }
    }
}

struct DestructiveRecord: Equatable, Sendable {
    let intent: MenuIntent
    let before: DestructiveSnapshot
    let verified: Bool
    let voiceEpoch: Int?
    let speechStartedTicks: UInt64
    let completedTicks: UInt64
    let completedAt: Date
}

/// Causal idempotency guard shared by Live and ASR paths for close/quit/delete actions.
/// - Never blocks an impatient retry when the prior target is still alive/unclosed.
/// - Blocks stuttered duplicates within the same speech turn (hard cap = 1).
/// - Blocks causal race cascades when the user began speaking before they could visually
///   perceive the newly exposed window/tab after a just-verified close (`<= 800ms`).
/// - Naturally allows closing a newly revealed page once the user speaks after seeing it.
struct DestructiveGuard {
    static let causalReactionWindowNs: UInt64 = 800_000_000

    enum Decision: Equatable {
        case allow
        case blockDuplicateTurn(String)
        case blockCausalCascade(String)
    }

    private(set) var lastClose: DestructiveRecord?

    mutating func reset() {
        lastClose = nil
    }

    mutating func recordClose(
        intent: MenuIntent,
        before: DestructiveSnapshot,
        verified: Bool,
        voiceEpoch: Int?,
        speechStartedTicks: UInt64,
        completedTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        completedAt: Date = Date()
    ) {
        lastClose = DestructiveRecord(
            intent: intent,
            before: before,
            verified: verified,
            voiceEpoch: voiceEpoch,
            speechStartedTicks: speechStartedTicks,
            completedTicks: completedTicks,
            completedAt: completedAt
        )
    }

    func evaluateClose(
        intent: MenuIntent,
        currentTarget: DestructiveSnapshot,
        named: Bool,
        utterance: String,
        voiceEpoch: Int?,
        speechStartedTicks: UInt64,
        reactionWindowNs: UInt64 = Self.causalReactionWindowNs
    ) -> Decision {
        guard let last = lastClose, last.verified else {
            return .allow
        }
        // Physical liveness first: if the exact previous target is STILL open on screen,
        // never block a user retry (e.g. "关闭这个页面" -> didn't close -> "关闭这个软件").
        if currentTarget.sameTarget(as: last.before, intent: last.intent) {
            return .allow
        }
        // Hard cap = 1 verified close per single speech turn unless explicit batch or
        // explicit progressive multi-app close ("关闭苹果音乐，再关闭浏览器").
        if let voiceEpoch, last.voiceEpoch == voiceEpoch, !Self.isBatchDestructive(utterance) {
            let explicitDifferentApp = named && currentTarget.bundleID != last.before.bundleID &&
                Self.hasExplicitRepeatOrBatch(utterance)
            if !explicitDifferentApp {
                return .blockDuplicateTurn("本轮语音已关闭目标窗口或页面，已拦截重复关闭。")
            }
        }
        // Explicit progression/batch phrasing always bypasses causal cascade guard.
        if Self.hasExplicitRepeatOrBatch(utterance) {
            return .allow
        }
        // Causal cascade guard: only applies when the previous close verified & exposed a new
        // window/tab in the same app (or an unnamed "关闭这个页面/窗口/软件" command) AND the
        // user started speaking before they could visually react to the newly exposed surface.
        let sameAppOrGeneric = !named || currentTarget.bundleID == last.before.bundleID
        if sameAppOrGeneric {
            let cutoff = last.completedTicks &+ reactionWindowNs
            if speechStartedTicks <= cutoff {
                return .blockCausalCascade("刚才的窗口或页面已经关闭，当前新露出的「\(currentTarget.appName)」已保留；如也要关闭它请再说一次。")
            }
        }
        return .allow
    }

    /// Compact structured receipt injected into Live / Planner prompts so the model can reason
    /// about impatient repeats ("still open") vs closing a newly visible window/tab.
    func summaryForModel(now: Date = Date()) -> String? {
        guard let last = lastClose else { return nil }
        let age = now.timeIntervalSince(last.completedAt)
        guard age >= 0 && age <= 20 else { return nil }
        let ageText = String(format: "%.1f", age)
        let titlePart = last.before.title.trimmed.isEmpty ? "" : "「\(String(last.before.title.trimmed.prefix(36)))」"
        if last.verified {
            return "最近关闭回执：\(ageText)秒前已核实完成\(last.intent.description)（\(last.before.appName)\(titlePart)）；若原目标已不在屏幕上且用户只是催促上一句，切勿误关新露出的页面/窗口；若用户看到新画面后要求关闭新页面，则正常调用 close。"
        }
        return "最近关闭回执：\(ageText)秒前尝试\(last.intent.description)（\(last.before.appName)\(titlePart)）未确认关闭；若原窗口仍在屏幕上且用户重说关闭，请立即重试 close。"
    }

    // MARK: - Stutter folding, batch detection & item-level delete classification

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    static func isEditableRole(_ role: String) -> Bool {
        editableRoles.contains(role)
    }

    static func hasExplicitRepeatOrBatch(_ text: String) -> Bool {
        let stripped = stripQuotedSegments(text)
        let markers = [
            "再关", "再退", "再删", "又关", "继续关", "继续删",
            "下一个", "另一个", "再一个", "再关一个", "再删一个",
            "全部", "所有", "全都", "一起", "依次", "批量",
            "两个", "三个", "四个", "五个", "2个", "3个", "两页", "三页", "几个", "多个", "多关"
        ]
        return markers.contains(where: stripped.contains)
    }

    static func isBatchDestructive(_ text: String) -> Bool {
        let stripped = stripQuotedSegments(text)
        let markers = [
            "全部", "所有", "全都", "批量", "依次",
            "两个", "三个", "四个", "五个", "2个", "3个", "两页", "三页", "几个", "多个"
        ]
        return markers.contains(where: stripped.contains)
    }

    /// Folds consecutive stuttered destructive verbs outside quotes (e.g. "关闭关闭这个窗口" -> "关闭这个窗口",
    /// "关掉，关掉这个页面" -> "关掉这个页面", "删除删除这个" -> "删除这个") without touching
    /// explicit progression ("再关") or batch counts ("关闭两个").
    static func collapseStutteredVerbs(_ raw: String) -> String {
        guard !raw.isEmpty, !containsQuote(raw), !isBatchDestructive(raw) else { return raw }
        let groups: [[String]] = [
            ["关闭", "关掉", "关了", "关上", "关一下"],
            ["退出", "退出一下"],
            ["删除", "删掉", "删了", "删一下"]
        ]
        var text = raw
        var changed = true
        var passes = 0
        while changed && passes < 6 {
            changed = false
            passes += 1
            for group in groups {
                for first in group {
                    var searchStart = text.startIndex
                    while searchStart < text.endIndex,
                          let r1 = text.range(of: first, range: searchStart..<text.endIndex) {
                        var cursor = r1.upperBound
                        // Skip only trivial stutter separators (spaces, commas, hesitation fillers) — never "再"/"又"/"然后".
                        while cursor < text.endIndex {
                            let ch = text[cursor]
                            if ch.isWhitespace || "，,、…".contains(ch) {
                                cursor = text.index(after: cursor)
                            } else if let filler = ["呃", "嗯", "那个", "就是"].first(where: { text[cursor...].hasPrefix($0) }) {
                                cursor = text.index(cursor, offsetBy: filler.count)
                            } else {
                                break
                            }
                        }
                        if let second = group.first(where: { text[cursor...].hasPrefix($0) }) {
                            let r2End = text.index(cursor, offsetBy: second.count)
                            text.replaceSubrange(r1.lowerBound..<r2End, with: second)
                            changed = true
                            break
                        }
                        searchStart = r1.upperBound
                    }
                    if changed { break }
                }
                if changed { break }
            }
        }
        return text
    }

    private static let itemContainerRoles: Set<String> = [
        "AXTable", "AXOutline", "AXList", "AXRow", "AXCell", "AXBrowser", "AXCollection"
    ]

    /// True for item-level destructive deletions:
    /// - `.key`: `CMD+BACKSPACE` outside editable text fields, or bare `BACKSPACE`/`FORWARD_DELETE`
    ///   ONLY on explicit non-text list/container roles (never harms `AXWebArea`/Electron rich-text editors
    ///   or address-bar inline autocomplete BACKSPACE).
    /// - `.click`/`.clickElement`: always checks delete-button labels even if keyboard focus happens
    ///   to sit inside a search/text field.
    static func isItemDeleteAction(_ action: Action, focusedRole: String, targetLabel: String = "") -> Bool {
        switch action.kind {
        case .key:
            guard !isEditableRole(focusedRole), let keys = action.keys, !keys.isEmpty else { return false }
            if keys == ["CMD", "BACKSPACE"] { return true }
            if (keys == ["BACKSPACE"] || keys == ["FORWARD_DELETE"]) && itemContainerRoles.contains(focusedRole) {
                return true
            }
            return false
        case .click, .clickElement:
            let lower = targetLabel.trimmed.lowercased()
            guard !lower.isEmpty, lower.count <= 40 else { return false }
            if ["取消", "cancel", "撤回删除", "撤销", "undo", "恢复", "restore"].contains(where: lower.contains) {
                return false
            }
            // Check unambiguous permanent/empty delete phrases BEFORE stripping safe compounds
            // so e.g. "清空最近删除" / "empty recently deleted" always return true.
            let unambiguousPermanentTerms = [
                "永久删除", "彻底删除", "立即删除",
                "清空废纸篓", "清空回收站", "清空最近删除",
                "empty trash", "empty recently deleted", "empty deleted items",
                "clear recently deleted", "clear deleted items",
                "permanently delete", "delete permanently", "delete immediately"
            ]
            if unambiguousPermanentTerms.contains(where: lower.contains) {
                return true
            }
            var sanitized = lower
            // Strip "删除线" only when NOT immediately followed by "索" or "上"
            // so "删除线"/"添加删除线" stay false while "删除线索"/"删除线上数据" return true.
            let strikethroughToken = "删除线"
            var searchStart = sanitized.startIndex
            while searchStart < sanitized.endIndex,
                  let range = sanitized.range(of: strikethroughToken, range: searchStart..<sanitized.endIndex) {
                let nextChar: Character? = range.upperBound < sanitized.endIndex ? sanitized[range.upperBound] : nil
                if nextChar != "索" && nextChar != "上" {
                    sanitized.replaceSubrange(range, with: " ")
                    searchStart = sanitized.index(range.lowerBound, offsetBy: 1)
                } else {
                    searchStart = range.upperBound
                }
            }
            let safeDeleteCompounds = [
                "最近删除", "已删除", "取消删除", "撤回删除", "撤销删除", "恢复删除",
                "recently deleted", "deleted items", "strikethrough",
                "undo delete", "cancel delete", "restore deleted"
            ]
            for compound in safeDeleteCompounds where sanitized.contains(compound) {
                sanitized = sanitized.replacingOccurrences(of: compound, with: " ")
            }
            let terms = ["删除", "删掉", "移到废纸篓", "移至废纸篓", "移除", "清空", "delete", "remove", "move to trash"]
            return terms.contains(where: sanitized.contains)
        default:
            return false
        }
    }

    private static func containsQuote(_ text: String) -> Bool {
        text.contains { "\"'“”‘’「」".contains($0) }
    }

    private static func stripQuotedSegments(_ text: String) -> String {
        guard containsQuote(text) else { return text }
        var out = ""
        var inQuote: Character?
        let pairs: [Character: Character] = ["\"": "\"", "'": "'", "“": "”", "‘": "’", "「": "」"]
        for ch in text {
            if let close = inQuote {
                if ch == close { inQuote = nil }
                continue
            }
            if let close = pairs[ch] {
                inQuote = close
                continue
            }
            out.append(ch)
        }
        return out
    }
}
