import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Scans the foreground app's live AX menu tree for an enabled command binding
/// while detecting competing chords in the same menu bar.
struct EditingMenuScan {
    let intent: MenuIntent
    private var match: MenuBinding?
    private var owners = [[String]: Int]()

    init(intent: MenuIntent) {
        self.intent = intent
    }

    mutating func observe(title: String?, enabled: Bool?, key: String?, modifiers: Int?, virtual: Int?) {
        let label = title ?? ""
        let target = intent.matches(title: label)
        let code = virtual.flatMap { SymbolicHotKeys.virtualKeys[$0] }
        let character = (key ?? "").uppercased()
        let letter = character.isEmpty ? (code ?? "") : character

        if enabled != false, !letter.isEmpty {
            let possible = Set([letter, code].compactMap { $0 }.filter { !$0.isEmpty })
            for name in possible {
                if modifiers == nil || modifiers == 0 {
                    owners[["CMD", name], default: 0] += 1
                }
                if modifiers == nil || modifiers == 1 {
                    owners[["CMD", "SHIFT", name], default: 0] += 1
                }
            }
        }
        guard target else { return }
        guard match == nil, let enabled, let modifiers,
              (virtual == nil || code == nil || code == letter),
              let chord = intent.binding(title: label, key: letter, modifiers: modifiers) else {
            if match == nil { match = .unavailable }
            return
        }
        match = enabled ? .shortcut(chord) : .disabled
    }

    var binding: MenuBinding {
        if case let .shortcut(keys) = match, (owners[keys] ?? 0) > 1 {
            return .unavailable
        }
        return match ?? .unavailable
    }
}

/// Queries macOS Carbon symbolic hotkeys and Spotlight (`com.apple.symbolichotkeys`)
/// so `Command + Space` and native chords never collide with user-rebound OS shortcuts.
enum SymbolicHotKeys {
    enum Assignment: Equatable, Sendable {
        case free, enabled, ambiguous
    }

    static let virtualKeys: [Int: String] = [
        kVK_ANSI_A: "A", kVK_ANSI_B: "B", kVK_ANSI_C: "C", kVK_ANSI_D: "D",
        kVK_ANSI_E: "E", kVK_ANSI_F: "F", kVK_ANSI_G: "G", kVK_ANSI_H: "H",
        kVK_ANSI_I: "I", kVK_ANSI_J: "J", kVK_ANSI_K: "K", kVK_ANSI_L: "L",
        kVK_ANSI_M: "M", kVK_ANSI_N: "N", kVK_ANSI_O: "O", kVK_ANSI_P: "P",
        kVK_ANSI_Q: "Q", kVK_ANSI_R: "R", kVK_ANSI_S: "S", kVK_ANSI_T: "T",
        kVK_ANSI_U: "U", kVK_ANSI_V: "V", kVK_ANSI_W: "W", kVK_ANSI_X: "X",
        kVK_ANSI_Y: "Y", kVK_ANSI_Z: "Z",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9",
        kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".", kVK_ANSI_Slash: "/",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Backslash: "\\", kVK_ANSI_Grave: "`",
        kVK_ANSI_Equal: "=", kVK_ANSI_Minus: "-",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
        kVK_Space: "SPACE", kVK_Tab: "TAB", kVK_Return: "RETURN", kVK_Escape: "ESC"
    ]

    static func spotlightPreferenceMatches(_ setting: [String: Any]?) -> Bool {
        guard let setting else {
            // Default macOS Spotlight binding when user has never customized symbolichotkeys plist.
            return true
        }
        guard setting["enabled"] as? Bool != false else { return false }
        guard let value = setting["value"] as? [String: Any],
              value["type"] as? String == "standard",
              let p = value["parameters"] as? [Int], p.count == 3 else {
            return true
        }
        return [32, 65535].contains(p[0]) && p[1] == kVK_Space && p[2] == Int(CGEventFlags.maskCommand.rawValue)
    }

    static var spotlightConfiguredInPreferences: Bool {
        let values = CFPreferencesCopyAppValue(
            "AppleSymbolicHotKeys" as CFString,
            "com.apple.symbolichotkeys" as CFString
        ) as? [String: Any]
        return spotlightPreferenceMatches(values?["64"] as? [String: Any])
    }

    static func assignment(_ keys: [String], in entries: [[String: Any]]) -> Assignment {
        guard let primary = keys.last,
              let vk = virtualKeys.first(where: { $0.value == primary })?.key else {
            return .free
        }
        var mask = 0
        for mod in keys.dropLast() {
            switch mod {
            case "CMD": mask |= cmdKey
            case "SHIFT": mask |= shiftKey
            case "ALT": mask |= optionKey
            case "CTRL": mask |= controlKey
            default: return .ambiguous
            }
        }
        var result: Assignment = .free
        for row in entries where row[kHISymbolicHotKeyCode as String] as? Int == vk {
            guard row[kHISymbolicHotKeyEnabled as String] as? Bool == true else { continue }
            guard let modifiers = row[kHISymbolicHotKeyModifiers as String] as? Int else { return .ambiguous }
            guard modifiers == mask else { continue }
            if result != .free { return .ambiguous }
            result = .enabled
        }
        return result
    }

    static func currentAssignment(for keys: [String]) -> Assignment? {
        var raw: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&raw) == noErr,
              let entries = raw?.takeRetainedValue() as? [[String: Any]] else {
            return nil
        }
        return assignment(keys, in: entries)
    }

    static func enabledHotKeys() -> [(code: Int, modifiers: Int)] {
        var raw: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&raw) == noErr,
              let entries = raw?.takeRetainedValue() as? [[String: Any]] else {
            return []
        }
        return entries.compactMap { row in
            guard row[kHISymbolicHotKeyEnabled as String] as? Bool == true,
                  let code = row[kHISymbolicHotKeyCode as String] as? Int,
                  let modifiers = row[kHISymbolicHotKeyModifiers as String] as? Int else { return nil }
            return (code, modifiers)
        }
    }

    static func isSpotlightEnabled() -> Bool {
        guard spotlightConfiguredInPreferences else { return false }
        guard let state = currentAssignment(for: ["CMD", "SPACE"]) else { return false }
        return state == .enabled
    }

    static func canSendSystemShortcut() -> Bool {
        !TurboPrivacyPolicy.isLiveSecureInputBlocked() && AXIsProcessTrusted()
    }
}

/// Safe `Command + Space` (Spotlight) application launcher:
/// dispatches `CMD+SPACE`, verifies Spotlight's AX search box, writes the app name,
/// verifies the selected Spotlight application URL before pressing, and falls back to
/// verified `AppCatalog.activate` without ever blindly pressing Return on unverified items.
enum MacSpotlight {
    static func query(in rawText: String) -> String? {
        let text = SpokenPrefix.clean(rawText).trimmed
        let lower = text.lowercased()
        var extracted: String?
        if let lead = ["通过","使用","用","按一下","按下","按"].first(where: { lower.hasPrefix($0) }),
           let split = lower.range(of: "打开"),
           split.lowerBound >= lower.index(lower.startIndex, offsetBy: lead.count) {
            let route = String(lower[..<split.lowerBound].dropFirst(lead.count).filter { !$0.isWhitespace })
            let byName = ["聚焦搜索","聚焦","spotlight","spotlight搜索"].contains(route)
            let byKey = ["command","cmd","⌘"].contains { prefix in
                guard route.hasPrefix(prefix) else { return false }
                var rem = route.dropFirst(prefix.count)
                if let first = rem.first, "+＋加".contains(first) { rem = rem.dropFirst() }
                return ["空格","空格键","space"].contains(String(rem))
            }
            if byKey || (byName && !lead.hasPrefix("按")) {
                let offset = lower.distance(from: lower.startIndex, to: split.upperBound)
                let idx = text.index(text.startIndex, offsetBy: min(offset, text.count))
                extracted = String(text[idx...])
            }
        } else if let lead = ["use spotlight to open ","using spotlight open "].first(where: { lower.hasPrefix($0) }) {
            extracted = String(text.dropFirst(lead.count))
        } else if lower.hasPrefix("open "),
                  let tail = [" with spotlight"," via spotlight"," using spotlight"," in spotlight"].first(where: { lower.hasSuffix($0) }) {
            extracted = String(text.dropFirst(5).dropLast(tail.count))
        }
        guard var name = extracted?.trimmed else { return nil }
        for end in ["。","！","!","吧","一下","啊"] where name.hasSuffix(end) && name.count > end.count {
            name = String(name.dropLast(end.count)).trimmed
        }
        guard safeName(name) else { return nil }
        return name
    }

    static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 80 && name == name.trimmed && name == name.redacted &&
        name.contains(where: { $0.isLetter || $0.isNumber }) &&
        name.allSatisfy { $0.isLetter || $0.isNumber || " .-+_&()".contains($0) }
    }

    static func isSystemSearch(id: String?, url: URL?) -> Bool {
        guard id?.lowercased() == "com.apple.spotlight", let url, url.isFileURL else { return false }
        return url.standardizedFileURL.path == "/System/Library/CoreServices/Spotlight.app"
    }

    private static func readAX(_ element: AXUIElement, _ attr: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &value) == .success, let value else { return nil }
        return value
    }

    private static func axElement(_ raw: AnyObject?, pid: pid_t) -> AXUIElement? {
        guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let el = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(el, &owner) == .success, owner == pid else { return nil }
        return el
    }

    private static func systemFocusedField() -> (element: AXUIElement, pid: pid_t, window: AXUIElement)? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let field = raw as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(field, &pid) == .success,
              let running = NSRunningApplication(processIdentifier: pid), !running.isTerminated,
              isSystemSearch(id: running.bundleIdentifier, url: running.bundleURL),
              let win = axElement(readAX(field, kAXWindowAttribute), pid: pid),
              readAX(field, kAXEnabledAttribute) as? Bool == true,
              let role = readAX(field, kAXRoleAttribute) as? String,
              ["AXTextField", "AXSearchField", "AXComboBox"].contains(role) else { return nil }
        return (field, pid, win)
    }

    private static func selectedApplicationRow(in box: (element: AXUIElement, pid: pid_t, window: AXUIElement), target: AppTarget) -> AXUIElement? {
        var containers = [box.element, box.window]
        if let linked = readAX(box.element, kAXLinkedUIElementsAttribute) as? [AnyObject] {
            containers += linked.prefix(4).compactMap { axElement($0, pid: box.pid) }
        }
        var found: AXUIElement?
        for container in containers {
            for key in [kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute] {
                guard let rows = readAX(container, key) as? [AnyObject], rows.count == 1,
                      let row = axElement(rows[0], pid: box.pid) else { continue }
                if let prev = found, !CFEqual(prev, row) { return nil }
                found = row
            }
        }
        guard let result = found,
              readAX(result, kAXEnabledAttribute) as? Bool == true,
              let url = readAX(result, kAXURLAttribute) as? URL,
              url.standardizedFileURL.path == target.path.standardizedFileURL.path else { return nil }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(result, &actions) == .success,
              (actions as? [String])?.contains(kAXPressAction) == true else { return nil }
        return result
    }

    @MainActor
    static func open(_ target: AppTarget, catalog: AppCatalog, isolated: Bool) async throws -> (pid: pid_t, message: String, route: String) {
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), AXIsProcessTrusted() else {
            throw DiveError("安全输入已开启或缺少辅助功能权限，未派发聚焦搜索。")
        }
        guard SymbolicHotKeys.isSpotlightEnabled() else {
            throw DiveError("系统未将 Command + 空格绑定到聚焦搜索，未派发。")
        }
        let executor = InputExecutor(isolated: isolated)
        let events = try executor.shortcutEvents(["CMD", "SPACE"])
        try executor.postEvents(events)

        var selectedViaSpotlight = false
        var spotlightOpened = false
        var boxInfo: (element: AXUIElement, pid: pid_t, window: AXUIElement)?
        for delay in [55, 85, 130, 190, 250] {
            try await Task.sleep(for: .milliseconds(delay))
            try Task.checkCancellation()
            if let current = systemFocusedField() {
                boxInfo = current
                spotlightOpened = true
                break
            }
        }

        if let box = boxInfo,
           let currentVal = readAX(box.element, kAXValueAttribute) as? String,
           currentVal.isEmpty {
            var writable: DarwinBoolean = false
            if let attr = [kAXValueAttribute, kAXSelectedTextAttribute].first(where: {
                AXUIElementIsAttributeSettable(box.element, $0 as CFString, &writable) == .success && writable.boolValue
            }) {
                _ = AXUIElementSetAttributeValue(box.element, attr as CFString, target.name as CFString)
                for delay in [75, 130, 200] {
                    try await Task.sleep(for: .milliseconds(delay))
                    try Task.checkCancellation()
                    guard let live = systemFocusedField(),
                          (readAX(live.element, kAXValueAttribute) as? String) == target.name else { continue }
                    if let confirmed = selectedApplicationRow(in: live, target: target) {
                        let status = AXUIElementPerformAction(confirmed, kAXPressAction as CFString)
                        if status == .success || status == .cannotComplete {
                            selectedViaSpotlight = true
                            break
                        }
                    }
                }
            }
        }

        if !selectedViaSpotlight {
            if spotlightOpened, systemFocusedField() != nil,
               let escEvents = try? executor.shortcutEvents(["ESC"]) {
                try? executor.postEvents(escEvents)
                try? await Task.sleep(for: .milliseconds(60))
            }
            let pid = try await catalog.activate(target)
            return (pid, "已通过 Command + 空格聚焦搜索并核对打开 \(target.name)。", "system.spotlight.workspace")
        }

        for _ in 0..<32 {
            try await Task.sleep(for: .milliseconds(90))
            try Task.checkCancellation()
            if let front = NSWorkspace.shared.frontmostApplication,
               front.bundleIdentifier == target.id,
               !front.isHidden,
               DesktopCapture.window(for: front.processIdentifier) != nil {
                return (front.processIdentifier, "已通过 Command + 空格聚焦搜索打开 \(target.name)。", "system.spotlight.selected")
            }
        }
        let pid = try await catalog.activate(target)
        return (pid, "已通过聚焦搜索启动并切换到 \(target.name)。", "system.spotlight.activate")
    }
}

/// Deterministic local parser and verifier for explicit spoken/typed macOS native shortcuts.
enum ShortcutRequest: Equatable, Sendable {
    case commandSpace
    case spotlightOpen(String)
    case menu(MenuIntent, exact: [String]?)
    case chord([String])

    static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 160, !raw.contains(where: \.isNewline) else { return nil }
        let cleaned = SpokenPrefix.clean(raw).trimmed
        guard !cleaned.isEmpty else { return nil }
        if let app = MacSpotlight.query(in: cleaned) {
            return .spotlightOpen(app)
        }
        var words = cleaned.lowercased()
        while let end = words.last, "。！!？?吧啊呀".contains(end) {
            words.removeLast()
        }
        words = words.trimmed
        for lead in ["请帮我","麻烦帮我","帮我","请你","请","麻烦","please "] where words.hasPrefix(lead) {
            words = String(words.dropFirst(lead.count)).trimmed
        }
        let compact = String(words.filter { !$0.isWhitespace })

        switch compact {
        case "打开聚焦搜索","唤出聚焦搜索","呼出聚焦搜索","打开spotlight","呼出spotlight","聚焦搜索":
            return .commandSpace
        case "分割片段","分割当前片段","分割选中片段","拆分片段","分割剪辑","splitclip":
            return .menu(.splitClip, exact: nil)
        case "撤销","撤销一下","撤销上一步","还原上一步","undo":
            return .menu(.undo, exact: nil)
        case "重做","重做一下","恢复上一步","redo":
            return .menu(.redo, exact: nil)
        case "复制","拷贝","复制选中内容","copy":
            return .menu(.copy, exact: nil)
        case "剪切","剪切选中内容","cut":
            return .menu(.cut, exact: nil)
        case "粘贴","粘贴一下","paste":
            return .menu(.paste, exact: nil)
        case "全选","全部选中","选中全部","selectall":
            return .menu(.selectAll, exact: nil)
        case "保存","保存一下","保存当前文件","保存文档","save":
            return .menu(.save, exact: nil)
        case "刷新","刷新一下","刷新页面","刷新当前页面","重新加载","重新载入","reload","refresh":
            return .menu(.refresh, exact: nil)
        case "敲回车","按回车","按下回车","回车一下","回车","按enter","按回车键":
            return .chord(["RETURN"])
        case "按esc","esc","退出键":
            return .chord(["ESC"])
        case "按tab","下一格","下一个输入框":
            return .chord(["TAB"])
        case "上一格","上一个输入框":
            return .chord(["SHIFT", "TAB"])
        case "下一个标签页","后一个标签页":
            return .chord(["CTRL", "TAB"])
        case "上一个标签页","前一个标签页":
            return .chord(["CTRL", "SHIFT", "TAB"])
        case "进入全屏","退出全屏":
            return .chord(["CMD", "CTRL", "F"])
        case "敲空格","按空格","按下空格":
            return .chord(["SPACE"])
        case "强制刷新":
            return .chord(["CMD", "SHIFT", "R"])
        case "打开查找","页面查找","在页面中查找","openfind":
            return .menu(.openFind, exact: nil)
        case "查找下一个","下一个匹配项","findnext":
            return .menu(.findNext, exact: nil)
        case "查找上一个","上一个匹配项","findprevious":
            return .menu(.findPrevious, exact: nil)
        case "新建标签页","新建一个标签页","打开新标签页","新增标签页","newtab":
            return .menu(.newTab, exact: nil)
        case "恢复刚关闭的标签页","恢复关闭的标签页","重新打开关闭的标签页","恢复标签页","reopenclosedtab":
            return .menu(.reopenTab, exact: nil)
        case "新建窗口","打开新窗口","newwindow":
            return .menu(.newWindow, exact: nil)
        case "聚焦地址栏","定位地址栏","打开地址栏","focusaddressbar":
            return .menu(.addressBar, exact: nil)
        case "打开偏好设置","偏好设置","打开应用设置","打开当前应用设置","preferences":
            return .menu(.preferences, exact: nil)
        case "最小化窗口","最小化当前窗口","最小化","minimize":
            return .menu(.minimize, exact: nil)
        case "隐藏当前应用","隐藏窗口","隐藏当前窗口":
            return .menu(.hide, exact: nil)
        case "返回上一页","返回上个页面","网页后退","后退一页","后退","返回去","退回去","回到上一页","回上一页":
            return .menu(.back, exact: nil)
        case "前进下一页","网页前进","前进一页":
            return .menu(.forward, exact: nil)
        case "放大页面","放大视图","放大字体","zoomin":
            return .menu(.zoomIn, exact: nil)
        case "缩小页面","缩小视图","缩小字体","zoomout":
            return .menu(.zoomOut, exact: nil)
        case "实际大小","恢复默认缩放","重置缩放","actualsize":
            return .menu(.actualSize, exact: nil)
        default:
            break
        }

        // Parse explicit "按 Command + [Shift/Option/Control +] <Key>"
        guard let press = ["按一下","按下","按","触发","发送快捷键","快捷键","press"].first(where: { compact.hasPrefix($0) }) else {
            return nil
        }
        var tail = String(compact.dropFirst(press.count))
        if tail.isEmpty { return nil }

        // Normalize spoken separator characters (+, ＋, 加, 和) into '+'
        for sep in ["＋", "加上", "加"] {
            tail = tail.replacingOccurrences(of: sep, with: "+")
        }
        let rawTokens = tail.split(separator: "+").map(String.init).filter { !$0.isEmpty }
        var tokens = [String]()
        if rawTokens.count == 1 {
            // Handle glued spoken forms like "commandshiftz", "cmdz", "⌘z"
            var rest = rawTokens[0][...]
            let modPrefixes: [(prefixes: [String], canonical: String)] = [
                (["command","cmd","⌘","苹果键","花键"], "CMD"),
                (["control","ctrl","⌃"], "CTRL"),
                (["option","opt","alt","⌥"], "ALT"),
                (["shift","⇧"], "SHIFT"),
            ]
            var progressed = true
            while progressed && !rest.isEmpty {
                progressed = false
                for entry in modPrefixes {
                    if let p = entry.prefixes.first(where: { rest.hasPrefix($0) }) {
                        tokens.append(entry.canonical)
                        rest = rest.dropFirst(p.count)
                        progressed = true
                        break
                    }
                }
            }
            if !rest.isEmpty { tokens.append(String(rest)) }
        } else {
            tokens = rawTokens
        }
        guard !tokens.isEmpty, tokens.count <= 3 else { return nil }

        func canonicalToken(_ rawToken: String) -> String? {
            switch rawToken {
            case "command","cmd","⌘","苹果键","花键": return "CMD"
            case "shift","⇧": return "SHIFT"
            case "option","opt","alt","⌥": return "ALT"
            case "control","ctrl","⌃": return "CTRL"
            case "space","空格","空格键": return "SPACE"
            case "return","enter","回车","回车键","↩": return "RETURN"
            case "esc","escape","退出键","⎋": return "ESC"
            case "tab","制表键": return "TAB"
            case "backspace","delete","退格","删除键","⌫": return "BACKSPACE"
            case "forwarddelete","向前删除","⌦": return "FORWARD_DELETE"
            case "up","上","向上","上方向键": return "UP"
            case "down","下","向下","下方向键": return "DOWN"
            case "left","左","向左","左方向键": return "LEFT"
            case "right","右","向右","右方向键": return "RIGHT"
            case "home": return "HOME"
            case "end": return "END"
            case "pageup","上一页键": return "PAGEUP"
            case "pagedown","下一页键": return "PAGEDOWN"
            case "comma",",","，","逗号": return ","
            case "period","dot",".","。","句号": return "."
            case "slash","/","斜杠": return "/"
            case "equal","equals","plus","=","+","加号","等号": return "="
            case "minus","hyphen","-","减号": return "-"
            case "leftbracket","[","【","左中括号","左方括号": return "["
            case "rightbracket","]","】","右中括号","右方括号": return "]"
            case "semicolon",";","；","分号": return ";"
            case "quote","apostrophe","'","引号","单引号": return "'"
            case "backslash","\\","反斜杠": return "\\"
            case "backtick","grave","`","反引号": return "`"
            case "f1","f2","f3","f4","f5","f6","f7","f8","f9","f10","f11","f12": return rawToken.uppercased()
            default:
                let upper = rawToken.uppercased()
                if upper.count == 1, let ch = upper.first, (ch.isASCII && (ch.isLetter || ch.isNumber)) {
                    return upper
                }
                return nil
            }
        }

        let mapped = tokens.compactMap(canonicalToken)
        guard mapped.count == tokens.count else { return nil }
        // User-spoken CMD+W / CMD+SHIFT+W route through local verified window/tab close menu bindings
        // (kept off Core.parse so untrusted model outputs can never close or quit user windows).
        if mapped == ["CMD", "W"] || mapped == ["W", "CMD"] {
            return .menu(.closeWindow, exact: ["CMD", "W"])
        }
        if Set(mapped) == Set(["CMD", "SHIFT", "W"]) && mapped.count == 3 && mapped.last == "W" {
            return .menu(.closeWindow, exact: ["CMD", "SHIFT", "W"])
        }
        guard let encoded = try? JSONEncoder().encode(Action(kind: .key, keys: mapped)),
              let validated = (try? Core.parse(String(decoding: encoded, as: UTF8.self)))?.keys,
              !validated.isEmpty else {
            return nil
        }

        switch validated {
        case ["CMD", "SPACE"]:
            return .commandSpace
        case ["CMD", "Z"]:
            return .menu(.undo, exact: validated)
        case ["CMD", "SHIFT", "Z"], ["CMD", "Y"]:
            return .menu(.redo, exact: validated)
        case ["CMD", "A"]:
            return .menu(.selectAll, exact: validated)
        case ["CMD", "C"]:
            return .menu(.copy, exact: validated)
        case ["CMD", "X"]:
            return .menu(.cut, exact: validated)
        case ["CMD", "V"]:
            return .menu(.paste, exact: validated)
        case ["CMD", "S"]:
            return .menu(.save, exact: validated)
        case ["CMD", "R"]:
            return .menu(.refresh, exact: validated)
        case ["CMD", "F"]:
            return .menu(.openFind, exact: validated)
        case ["CMD", "G"]:
            return .menu(.findNext, exact: validated)
        case ["CMD", "SHIFT", "G"]:
            return .menu(.findPrevious, exact: validated)
        case ["CMD", "T"]:
            return .menu(.newTab, exact: validated)
        case ["CMD", "SHIFT", "T"]:
            return .menu(.reopenTab, exact: validated)
        case ["CMD", "N"]:
            return .menu(.newWindow, exact: validated)
        case ["CMD", "L"]:
            return .menu(.addressBar, exact: validated)
        case ["CMD", ","]:
            return .menu(.preferences, exact: validated)
        case ["CMD", "B"], ["CMD", "K"]:
            return .menu(.splitClip, exact: validated)
        default:
            return .chord(validated)
        }
    }

    /// Resolves and verifies the live keyboard shortcut for the foreground window.
    @MainActor
    func resolveKeys(in frame: Observation, inspector: AXInspector) async throws -> (keys: [String], route: String, description: String) {
        try DesktopCapture.ensure(frame)
        guard (TurboPrivacyPolicy.isRuntimeUnrestricted || !frame.ax.secure), !AppTarget.blocked(frame.bundle) else {
            throw DiveError("当前窗口处于保护状态，未派发快捷键。")
        }
        switch self {
        case .commandSpace:
            guard SymbolicHotKeys.isSpotlightEnabled() else {
                throw DiveError("系统未启用 Command + 空格聚焦搜索，未派发。")
            }
            return (["CMD", "SPACE"], "system.CMD+SPACE", "Command + 空格（聚焦搜索）")

        case .spotlightOpen(let name):
            return (["CMD", "SPACE"], "system.spotlight", "聚焦搜索打开 \(name)")

        case .menu(let intent, let exact):
            let binding = await inspector.menuBinding(pid: frame.pid, for: intent)
            try Task.checkCancellation()
            let chosen: [String]
            let sourceRoute: String
            switch binding {
            case .disabled:
                throw DiveError("当前菜单中的「\(intent.description)」暂不可用。")
            case .shortcut(let found):
                if let exact, exact != found {
                    throw DiveError("请求的快捷键与当前应用菜单绑定（\(found.joined(separator: "+"))）不一致，未派发。")
                }
                chosen = found
                sourceRoute = "menu." + found.joined(separator: "+")
            case .unavailable:
                if let exact {
                    chosen = exact
                    sourceRoute = "system." + exact.joined(separator: "+")
                } else if let fallback = intent.standardFallback {
                    chosen = fallback
                    sourceRoute = "standard." + fallback.joined(separator: "+")
                } else {
                    throw DiveError("未在当前应用菜单中找到可用的「\(intent.description)」快捷键，未盲发。")
                }
            }
            if let assigned = SymbolicHotKeys.currentAssignment(for: chosen), assigned == .enabled {
                throw DiveError("组合键 \(chosen.joined(separator: "+")) 已被系统全局快捷键占用，未向应用派发。")
            }
            return (chosen, sourceRoute, intent.description)

        case .chord(let keys):
            if keys != ["CMD", "SPACE"],
               let assigned = SymbolicHotKeys.currentAssignment(for: keys),
               assigned == .enabled {
                throw DiveError("组合键 \(keys.joined(separator: "+")) 已被系统全局快捷键占用，未向应用派发。")
            }
            return (keys, "system." + keys.joined(separator: "+"), keys.joined(separator: " + "))
        }
    }
}
