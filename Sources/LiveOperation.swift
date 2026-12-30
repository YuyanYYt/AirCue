import Foundation

/// Native Live tool for one proposed action. No shell, arbitrary URLs for
/// launching apps, raw down/up events, approval flags, batches or AX IDs.
/// All accepted actions go through the same executor as the visual planner.
enum LiveOperation {
    static let kinds: [Kind] = [.scroll, .drag, .key, .text, .search, .activate, .close]

    static let ch1BlockedKeyChords: Set<String> = [
        "CMD+W", "CMD+SHIFT+W", "CMD+Q", "CMD+BACKSPACE",
        "CMD+SHIFT+D", "CMD+SHIFT+RETURN", "CMD+RETURN", "CTRL+RETURN"
    ]

    private static let oneShotSafeNavOrEditKeys: Set<String> = [
        "ESC", "TAB", "SHIFT+TAB", "UP", "DOWN", "LEFT", "RIGHT",
        "HOME", "END", "PAGEUP", "PAGEDOWN", "SPACE",
        "CMD+A", "CMD+C", "CMD+F", "CMD+L", "CMD+N", "CMD+T", "CMD+R",
        "CMD+Z", "CMD+SHIFT+Z", "CMD+SHIFT+T", "CMD+SHIFT+R",
        "CMD+[", "CMD+]", "CMD+=", "CMD+-", "CMD+0", "CMD+S"
    ]

    static func tool(allowedKinds: [Kind] = LiveOperation.kinds) -> [String: Any] {
        let exposedKinds = allowedKinds.filter { kinds.contains($0) }
        let exposedSet = Set(exposedKinds)
        let hasScroll = exposedSet.contains(.scroll)
        let hasDrag = exposedSet.contains(.drag)
        let hasSearch = exposedSet.contains(.search)
        let coordinate: [String: Any] = ["type": "integer", "minimum": 0, "maximum": 1000]
        var fields: [String: Any] = [
            "goal": ["type": "string", "description": "用户的完整目标、后续步骤与约束，严禁截断或省略"],
            "kind": ["type": "string", "enum": exposedKinds.map(\.rawValue)]
        ]
        if hasScroll || hasDrag {
            fields["x"] = coordinate
            fields["y"] = coordinate
        }
        if hasScroll {
            fields["dx"] = ["type": "integer", "minimum": -2400, "maximum": 2400]
            fields["dy"] = ["type": "integer", "minimum": -2400, "maximum": 2400, "description": "滚轮像素。向上看前文用正值，向下看后文用负值"]
        }
        if hasDrag {
            fields["to_x"] = coordinate
            fields["to_y"] = coordinate
            fields["duration_ms"] = ["type": "integer", "minimum": 60, "maximum": 5000]
        }
        if exposedSet.contains(.key) {
            fields["keys"] = ["type": "array", "items": ["type": "string"]]
        }
        if exposedSet.contains(.text) || hasSearch {
            fields["text"] = ["type": "string", "description": "输入原文或实际检索词、已知网址"]
        }
        if hasSearch {
            fields["scope"] = ["type": "string", "enum": ModelSearchScope.allCases.map(\.rawValue)]
            fields["site"] = ["type": "string", "description": "仅 page 可选，用户指明的站点"]
        }
        if exposedSet.contains(.activate) || exposedSet.contains(.close) {
            fields["app"] = ["type": "string", "description": "仅 activate 或 close 可选，已安装应用的名称或标识"]
        }
        if exposedSet.contains(.close) {
            fields["close_target"] = [
                "type": "string", "enum": CloseTarget.allCases.map(\.rawValue),
                "description": "仅 close 必填：tab=当前标签页，window=当前窗口（默认），app=明确要求彻底退出应用"
            ]
        }
        var hints = [String]()
        for kind in exposedKinds {
            switch kind {
            case .scroll: hints.append("scroll 给 x,y,dx,dy（向上 dy>0，向下 dy<0）")
            case .drag: hints.append("drag 从 x,y 到 to_x,to_y")
            case .key: hints.append("key 给 keys（禁止 CMD+W/Q）")
            case .text: hints.append("text 给 text")
            case .search: hints.append("search 给 scope 和 text")
            case .activate: hints.append("activate 给 app（仅限无后续动作的纯打开；含后续动作如「打开A后做B」必须用 delegate_task）")
            case .close: hints.append("close 给 close_target（tab/window/app）及可选 app")
            default: break
            }
        }
        let header = (hasScroll || hasDrag) ? "根据当前画面提议一个动作。" : "根据当前画面提议一个无坐标动作。"
        let detail = hints.isEmpty ? "" : hints.joined(separator: "；") + "。"
        let parameters: [String: Any] = ["type": "object", "properties": fields,
            "required": ["kind", "goal"], "additionalProperties": false]
        return [
            "type": "function", "name": LiveDecision.Kind.perform.rawValue,
            "description": "\(header)\(detail)只填该动作字段；复合多步指令严禁拆成单步，必须用 delegate_task。",
            "parameters": parameters
        ]
    }

    static func decode(_ object: [String:Any]) -> LiveDecision? {
        guard let goal = (object["goal"] as? String)?.trimmed, !goal.isEmpty, goal.count <= 1200,
              goal == goal.redacted, let name = object["kind"] as? String,
              let kind = Kind(rawValue: name), kinds.contains(kind) else { return nil }
        var fields = object.filter { $0.key != "goal" && !($0.value is NSNull) }
        let allowed: Set<String>
        switch kind {
        case .scroll:
            allowed = ["kind","x","y","dx","dy"]
        case .drag:
            allowed = ["kind","x","y","to_x","to_y","duration_ms"]
        case .key:
            allowed = ["kind","keys"]
            guard let keys = fields["keys"] as? [String], !keys.isEmpty else { return nil }
        case .text:
            allowed = ["kind","text"]
        case .search:
            allowed = ["kind","text","scope","site"]
            guard let rawScope = fields["scope"] as? String else { return nil }
            let scope = rawScope.trimmed.lowercased()
            guard ModelSearchScope(rawValue: scope) != nil else { return nil }
            fields["scope"] = scope
            if scope != ModelSearchScope.page.rawValue {
                fields.removeValue(forKey: "site")
            } else if let rawSite = fields["site"] as? String {
                let cleanSite = rawSite.trimmed
                if cleanSite.isEmpty { fields.removeValue(forKey: "site") }
                else { fields["site"] = cleanSite }
            }
        case .activate:
            allowed = ["kind","app"]
        case .close:
            allowed = ["kind","close_target","app"]
            guard let rawTarget = fields["close_target"] as? String else { return nil }
            let target = rawTarget.trimmed.lowercased()
            guard CloseTarget(rawValue: target) != nil else { return nil }
            fields["close_target"] = target
            if let rawApp = fields["app"] as? String {
                let cleanApp = rawApp.trimmed
                if cleanApp.isEmpty { fields.removeValue(forKey: "app") }
                else { fields["app"] = cleanApp }
            }
        default: return nil
        }
        guard Set(fields.keys).isSubset(of: allowed) else { return nil }
        for key in ["x","y","to_x","to_y","dx","dy","duration_ms"] {
            guard let raw = fields[key] else { continue }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = Int(exactly: number.doubleValue) else { return nil }
            fields[key] = integer
        }
        if kind == .drag {
            guard let x = fields.removeValue(forKey:"x") as? Int,
                  let y = fields.removeValue(forKey:"y") as? Int,
                  let x2 = fields.removeValue(forKey:"to_x") as? Int,
                  let y2 = fields.removeValue(forKey:"to_y") as? Int,
                  x != x2 || y != y2, (fields["duration_ms"] as? Int ?? 300) >= 60 else { return nil }
            fields["from"] = ["x":x, "y":y]
            fields["to"] = ["x":x2, "y":y2]
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields),
              let action = try? Core.parse(String(decoding: bytes, as: UTF8.self)), action.kind == kind,
              action.text == action.text?.redacted, action.app == action.app?.redacted,
              action.site == action.site?.redacted else { return nil }
        return .init(kind:.perform, text:goal, site:action.site, query:kind == .search ? action.text : nil,
                     scope:action.scope, operation:action)
    }

    /// Detects when a model attempted a restricted raw close/quit chord (CMD+W / CMD+SHIFT+W / CMD+Q)
    /// so the local router can cleanly redirect verified user close utterances to `closeRequested`
    /// without wasting retries on opaque format errors.
    static func proposedCloseChord(_ raw: String) -> MenuIntent? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
              (object["kind"] as? String)?.trimmed.lowercased() == "key" else { return nil }
        let rawKeys: [String]
        if let arr = object["keys"] as? [String] {
            rawKeys = arr
        } else if let str = object["keys"] as? String {
            rawKeys = str.split(separator: "+").map(String.init)
        } else {
            return nil
        }
        let norm = rawKeys.map { token -> String in
            switch token.trimmed.uppercased() {
            case "COMMAND", "⌘": return "CMD"
            case "⇧": return "SHIFT"
            default: return token.trimmed.uppercased()
            }
        }
        let set = Set(norm)
        if set == ["CMD", "Q"] && norm.count == 2 { return .quit }
        if set == ["CMD", "W"] && norm.count == 2 { return .closeWindow }
        if set == ["CMD", "SHIFT", "W"] && norm.count == 3 { return .closeWindow }
        return nil
    }

    static func normalizedChord(_ keys: [String]) -> String? {
        guard (1...3).contains(keys.count) else { return nil }
        if keys.count == 1 && keys[0].contains("+") { return nil }
        var normalized = keys.map { raw -> String in
            let token = raw.trimmed.uppercased()
            switch token {
            case "COMMAND", "⌘": return "CMD"
            case "ENTER", "↩": return "RETURN"
            case "ESCAPE", "⎋": return "ESC"
            case "OPTION", "⌥": return "ALT"
            case "CONTROL", "⌃": return "CTRL"
            case "⇧": return "SHIFT"
            case "DELETE", "⌫": return "BACKSPACE"
            case "FORWARDDELETE", "⌦": return "FORWARD_DELETE"
            case "COMMA": return ","
            case "PERIOD", "DOT": return "."
            case "SLASH": return "/"
            case "PLUS", "EQUAL", "EQUALS": return "="
            case "MINUS", "HYPHEN": return "-"
            case "LEFTBRACKET": return "["
            case "RIGHTBRACKET": return "]"
            case "SEMICOLON": return ";"
            case "QUOTE", "APOSTROPHE": return "'"
            case "BACKSLASH": return "\\"
            case "BACKTICK", "GRAVE": return "`"
            case "PAGE_UP": return "PAGEUP"
            case "PAGE_DOWN": return "PAGEDOWN"
            default: return token
            }
        }
        guard !normalized.contains(where: \.isEmpty) else { return nil }
        let modifiers: Set<String> = ["CMD", "CTRL", "ALT", "SHIFT"]
        if normalized.count >= 2 {
            let modSlice = normalized.dropLast()
            guard modSlice.allSatisfy({ modifiers.contains($0) }),
                  !modifiers.contains(normalized.last!) else { return nil }
            let order: [String: Int] = ["CMD": 0, "CTRL": 1, "ALT": 2, "SHIFT": 3]
            let sortedMods = modSlice.sorted { (order[$0] ?? 4) < (order[$1] ?? 4) }
            guard Set(sortedMods).count == sortedMods.count else { return nil }
            normalized = sortedMods + [normalized.last!]
        } else if modifiers.contains(normalized[0]) {
            return nil
        }
        return normalized.joined(separator: "+")
    }

    static func isKeyAllowedInKeyboardSafe(_ keys: [String]) -> Bool {
        guard let chord = normalizedChord(keys) else { return false }
        return !ch1BlockedKeyChords.contains(chord)
    }

    static func isSubmitReturnKey(_ keys: [String]) -> Bool {
        normalizedChord(keys) == "RETURN"
    }

    private static let silentSafeKeys: Set<String> = ["CMD+C", "CMD+S"]

    static func isSilentSafeKey(_ keys: [String]) -> Bool {
        guard let chord = normalizedChord(keys) else { return false }
        return silentSafeKeys.contains(chord)
    }

    static func utteranceExplicitlyRequestsReturn(_ raw: String) -> Bool {
        let text = raw.trimmed.lowercased().replacingOccurrences(of: "’", with: "'")
        guard !text.isEmpty else { return false }
        let zhNegations = [
            "别", "不要", "停", "不按", "不发", "不回", "不提",
            "不用按", "不用发", "不用回", "不用提",
            "不能", "不可", "不确定", "还没", "未", "暂不", "先不", "勿"
        ]
        guard !zhNegations.contains(where: { text.contains($0) }) else { return false }
        let enNegations = ["don't", "dont", "not", "never", "no", "stop", "wait"]
        guard !enNegations.contains(where: { containsASCIIWord(text, word: $0) }) else { return false }
        let zhIntents = ["回车", "确认", "提交", "发送", "搜一下", "搜一搜"]
        if zhIntents.contains(where: { text.contains($0) }) { return true }
        return containsASCIIWord(text, word: "enter") || containsASCIIWord(text, word: "return")
    }

    static func isOneShotSafeNavigationOrEditKey(_ keys: [String]) -> Bool {
        guard let chord = normalizedChord(keys) else { return false }
        return oneShotSafeNavOrEditKeys.contains(chord)
    }

    private static func containsASCIIWord(_ text: String, word: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: word, range: searchStart..<text.endIndex) {
            let beforeOK = range.lowerBound == text.startIndex ||
                !isASCIIAlphaNum(text[text.index(before: range.lowerBound)])
            let afterOK = range.upperBound == text.endIndex ||
                !isASCIIAlphaNum(text[range.upperBound])
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func isASCIIAlphaNum(_ ch: Character) -> Bool {
        ch.isASCII && (ch.isLetter || ch.isNumber)
    }
}
