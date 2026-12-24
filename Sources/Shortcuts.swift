import Foundation

/// System menu semantics. Only the front application's own enabled bindings
/// (or verified macOS standard equivalents when no competing binding exists)
/// are eligible. Never expose arbitrary menu names or raw key codes to the model.
enum MenuIntent: String, Equatable, Sendable {
    case quit, closeWindow, closeTab, find
    case openFind, findNext, findPrevious
    case splitClip, undo, redo
    case copy, cut, paste, selectAll, save
    case refresh, newTab, reopenTab, newWindow, addressBar
    case preferences, minimize, hide
    case back, forward, zoomIn, zoomOut, actualSize

    var editing: Bool {
        switch self {
        case .quit, .closeWindow, .closeTab, .find:
            return false
        default:
            return true
        }
    }

    var description: String {
        switch self {
        case .quit: return "退出应用"
        case .closeWindow: return "关闭窗口"
        case .closeTab: return "关闭标签页"
        case .find: return "查找"
        case .openFind: return "打开查找"
        case .findNext: return "查找下一个"
        case .findPrevious: return "查找上一个"
        case .splitClip: return "分割片段"
        case .undo: return "撤销"
        case .redo: return "重做"
        case .copy: return "复制"
        case .cut: return "剪切"
        case .paste: return "粘贴"
        case .selectAll: return "全选"
        case .save: return "保存"
        case .refresh: return "刷新"
        case .newTab: return "新建标签页"
        case .reopenTab: return "恢复关闭的标签页"
        case .newWindow: return "新建窗口"
        case .addressBar: return "聚焦地址栏"
        case .preferences: return "打开偏好设置"
        case .minimize: return "最小化窗口"
        case .hide: return "隐藏应用"
        case .back: return "返回上一页"
        case .forward: return "前进下一页"
        case .zoomIn: return "放大视图"
        case .zoomOut: return "缩小视图"
        case .actualSize: return "实际大小"
        }
    }

    /// Standard macOS native fallback chord when a cross-platform window (e.g. Tauri/Flutter)
    /// omits localized NSMenu items. Destructive or app-specific intents return nil.
    var standardFallback: [String]? {
        switch self {
        case .openFind: return ["CMD", "F"]
        case .findNext: return ["CMD", "G"]
        case .findPrevious: return ["CMD", "SHIFT", "G"]
        case .undo: return ["CMD", "Z"]
        case .redo: return ["CMD", "SHIFT", "Z"]
        case .copy: return ["CMD", "C"]
        case .selectAll: return ["CMD", "A"]
        case .save: return ["CMD", "S"]
        case .refresh: return ["CMD", "R"]
        case .newTab: return ["CMD", "T"]
        case .reopenTab: return ["CMD", "SHIFT", "T"]
        case .newWindow: return ["CMD", "N"]
        case .addressBar: return ["CMD", "L"]
        case .preferences: return ["CMD", ","]
        case .minimize: return ["CMD", "M"]
        case .hide: return ["CMD", "H"]
        case .back: return ["CMD", "["]
        case .forward: return ["CMD", "]"]
        case .zoomIn: return ["CMD", "="]
        case .zoomOut: return ["CMD", "-"]
        case .actualSize: return ["CMD", "0"]
        case .quit, .closeWindow, .closeTab, .find, .splitClip, .cut, .paste:
            return nil
        }
    }

    func matches(title: String) -> Bool {
        let name = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let flat = String(name.filter { !$0.isWhitespace }).trimmingCharacters(in: CharacterSet(charactersIn: ".…"))
        switch self {
        case .quit:
            return !flat.contains("所有") && !flat.contains("退出登录") && !flat.contains("重新打开") &&
                (flat.hasPrefix("退出") || flat.hasPrefix("結束") || name == "quit" || name.hasPrefix("quit "))
        case .closeWindow:
            return ["关闭窗口","关闭当前窗口","關閉視窗","closewindow","closecurrentwindow","关闭","關閉","close"].contains(flat)
        case .closeTab:
            return ["关闭标签页","关闭当前标签页","关闭标签","关闭选项卡","关闭分页","關閉分頁","closetab","closecurrenttab"].contains(flat)
        case .find:
            return ["搜索","查找","搜尋","尋找","搜索内容","开始搜索","search","find","startsearch","全局搜索","搜索栏","聚焦搜索栏"].contains(flat)
        case .openFind:
            guard !name.hasPrefix("."), !name.hasPrefix("…") else { return false }
            return ["查找","搜索","尋找","搜尋","在页面中查找","在网页中查找","find","findinpage","findonpage","search"].contains(flat)
        case .findNext:
            return ["查找下一个","尋找下一個","findnext","findagain"].contains(flat)
        case .findPrevious:
            return ["查找上一个","尋找上一個","findprevious"].contains(flat)
        case .newTab:
            return ["新建标签页","新建标签","新建选项卡","新增標籤頁","新增分頁","newtab"].contains(flat)
        case .reopenTab:
            return ["重新打开关闭的标签页","重新打开上次关闭的标签页","恢复关闭的标签页","重新打開關閉的標籤頁","reopenclosedtab","reopenlastclosedtab"].contains(flat)
        case .newWindow:
            return ["新建窗口","新增視窗","newwindow"].contains(flat)
        case .addressBar:
            guard !name.hasPrefix("."), !name.hasPrefix("…") else { return false }
            return ["打开位置","打開位置","打开地址","聚焦地址栏","选择地址栏","openlocation","focusaddressbar","selectaddressbar"].contains(flat)
        case .selectAll:
            return ["全选","全選","全部选中","selectall"].contains(flat)
        case .copy:
            return ["拷贝","拷貝","复制","複製","copy"].contains(flat)
        case .cut:
            return ["剪切","剪下","cut"].contains(flat)
        case .paste:
            return ["粘贴","貼上","paste"].contains(flat)
        case .save:
            guard !flat.contains("另存") && !flat.contains("saveas") && !flat.contains("全部") else { return false }
            return ["存储","存儲","储存","儲存","保存","save"].contains(flat)
        case .refresh:
            return ["重新载入此页","重新加载此页","重新载入","重新加载","刷新","重新整理","reloadpage","reloadthispage","reload","refresh"].contains(flat)
        case .preferences:
            return ["设置","設置","偏好设置","偏好設定","settings","preferences"].contains(flat)
        case .minimize:
            return ["最小化","縮小","minimize","minimise"].contains(flat)
        case .hide:
            return !flat.contains("其他") && !flat.contains("others") &&
                (flat == "隐藏" || flat == "隱藏" || flat.hasPrefix("隐藏") || name == "hide" || name.hasPrefix("hide "))
        case .back:
            return ["返回","后退","上一页","back"].contains(flat)
        case .forward:
            return ["前进","前進","下一页","forward"].contains(flat)
        case .zoomIn:
            return ["放大","實際放大","zoomin","bigger","maketextbigger"].contains(flat)
        case .zoomOut:
            return ["缩小","縮小","zoomout","smaller","maketextsmaller"].contains(flat)
        case .actualSize:
            return ["实际大小","實際大小","默认大小","actualsize","resetzoom"].contains(flat)
        case .splitClip, .undo, .redo:
            guard !name.hasSuffix("…"), !name.hasSuffix("."), !name.hasPrefix("…"), !name.hasPrefix(".") else { return false }
            if self == .splitClip {
                return ["分割片段","分割剪辑","拆分片段","拆分剪辑","切分片段","分割剪輯","splitclip","blade","addedit"].contains(flat)
            }
            let verbs = self == .undo ? ["撤销","撤消","还原","還原","undo"] : ["重做","重作","redo"]
            guard let verb = verbs.first(where: flat.hasPrefix) else { return false }
            let effect = String(flat.dropFirst(verb.count)).trimmingCharacters(in: CharacterSet(charactersIn: "“”「」‘’"))
            return effect.isEmpty || self == .undo || self == .redo
        }
    }

    func findSubmenu(title: String?, key: String?, virtual: Int?) -> Bool {
        (self == .openFind || self == .findNext || self == .findPrevious) &&
        (key ?? "").isEmpty && virtual == nil &&
        ["查找","搜索","尋找","搜尋","find","search"].contains(title?.trimmed.lowercased() ?? "")
    }

    func binding(title: String, key: String, modifiers: Int) -> [String]? {
        guard matches(title: title) else { return nil }
        let k = key.uppercased()
        switch self {
        case .quit:
            return k == "Q" && modifiers == 0 ? ["CMD", "Q"] : nil
        case .closeWindow, .closeTab:
            guard k == "W" && [0, 1].contains(modifiers) else { return nil }
            return modifiers == 1 ? ["CMD", "SHIFT", "W"] : ["CMD", "W"]
        case .find:
            if ["F", "K"].contains(k), modifiers == 0 { return ["CMD", k] }
            if k == "F", modifiers == 1 { return ["CMD", "SHIFT", "F"] }
            return nil
        case .openFind:
            return k == "F" && modifiers == 0 ? ["CMD", "F"] : nil
        case .findNext:
            return k == "G" && modifiers == 0 ? ["CMD", "G"] : nil
        case .findPrevious:
            return k == "G" && modifiers == 1 ? ["CMD", "SHIFT", "G"] : nil
        case .newTab:
            return k == "T" && modifiers == 0 ? ["CMD", "T"] : nil
        case .reopenTab:
            return k == "T" && modifiers == 1 ? ["CMD", "SHIFT", "T"] : nil
        case .newWindow:
            return k == "N" && modifiers == 0 ? ["CMD", "N"] : nil
        case .addressBar:
            return k == "L" && modifiers == 0 ? ["CMD", "L"] : nil
        case .selectAll:
            return k == "A" && modifiers == 0 ? ["CMD", "A"] : nil
        case .copy:
            return k == "C" && modifiers == 0 ? ["CMD", "C"] : nil
        case .cut:
            return k == "X" && modifiers == 0 ? ["CMD", "X"] : nil
        case .paste:
            return k == "V" && modifiers == 0 ? ["CMD", "V"] : nil
        case .save:
            return k == "S" && modifiers == 0 ? ["CMD", "S"] : nil
        case .refresh:
            if k == "R", modifiers == 0 { return ["CMD", "R"] }
            if k == "R", modifiers == 1 { return ["CMD", "SHIFT", "R"] }
            return nil
        case .preferences:
            return k == "," && modifiers == 0 ? ["CMD", ","] : nil
        case .minimize:
            return k == "M" && modifiers == 0 ? ["CMD", "M"] : nil
        case .hide:
            return k == "H" && modifiers == 0 ? ["CMD", "H"] : nil
        case .back:
            if k == "[", modifiers == 0 { return ["CMD", "["] }
            return nil
        case .forward:
            if k == "]", modifiers == 0 { return ["CMD", "]"] }
            return nil
        case .zoomIn:
            if ["=", "+"].contains(k), [0, 1].contains(modifiers) { return ["CMD", "="] }
            return nil
        case .zoomOut:
            return k == "-" && modifiers == 0 ? ["CMD", "-"] : nil
        case .actualSize:
            return k == "0" && modifiers == 0 ? ["CMD", "0"] : nil
        case .splitClip:
            return ["B", "K"].contains(k) && modifiers == 0 ? ["CMD", k] : nil
        case .undo:
            return k == "Z" && modifiers == 0 ? ["CMD", "Z"] : nil
        case .redo:
            if k == "Y", modifiers == 0 { return ["CMD", "Y"] }
            return k == "Z" && modifiers == 1 ? ["CMD", "SHIFT", "Z"] : nil
        }
    }
}

struct CloseCommand: Equatable {
    let intent: MenuIntent
    let target: AppTarget
    let named: Bool

    static func parse(_ text: String, apps: [AppTarget], current: AppTarget?) -> Self? {
        guard !DestructiveGuard.isBatchDestructive(text) else { return nil }
        let collapsed = DestructiveGuard.collapseStutteredVerbs(text)
        let p = AppTarget.launchText(collapsed)
        guard !p.explicit else { return nil }
        var clean = p.rest
        while let tail = clean.last, "。！？!，,；;吧啊呀".contains(tail) {
            clean.removeLast()
            clean = clean.trimmed
        }
        let quitVerbs = ["彻底关闭", "退出一下", "退出"]
        let closeVerbs = ["关闭", "关掉", "关了", "关上", "关一下"]
        let verbs = quitVerbs + closeVerbs
        var name: String
        var usedQuitVerb = false
        if let verb = verbs.first(where: clean.hasPrefix) {
            usedQuitVerb = quitVerbs.contains(verb)
            name = String(clean.dropFirst(verb.count)).trimmed
            if name.hasPrefix("一下") { name = String(name.dropFirst(2)).trimmed }
        } else if clean.hasPrefix("把") {
            if clean.hasSuffix("了") { clean.removeLast(); clean = clean.trimmed }
            guard let verb = (verbs + ["关"]).first(where: clean.hasSuffix) else { return nil }
            usedQuitVerb = quitVerbs.contains(verb)
            name = String(clean.dropFirst().dropLast(verb.count)).trimmed
        } else {
            return nil
        }
        while let tail = name.last, "。！？!，,；;吧啊呀".contains(tail) {
            name.removeLast()
            name = name.trimmed
        }
        let pageAliases = ["这个页面","当前页面","当前的页面","这个网页","当前网页","本页","本页面","本网页","这页","这一页"]
        if pageAliases.contains(name) {
            guard let current, current.webCapable else { return nil }
            return .init(intent: .closeTab, target: current, named: false)
        }
        let tabEndings = ["标签页","选项卡","标签"]
        let pageEndings = ["页面","网页"]
        let windowEndings = ["窗口"]
        let genericAppEndings = ["应用程序","应用","软件","app"]
        let roleAppEndings = ["客户端","浏览器","播放器"]
        let determiners = ["的当前","当前的","当前","这个","这一个","我的","的"]
        var sawTabEnding = false
        var sawPageEnding = false
        var sawWindowEnding = false
        var sawAppEnding = false
        var sawBrowserRoleEnding = false
        var sawNonBrowserRoleEnding = false
        var strippedAnyEnding = false
        for _ in 0..<6 {
            var progressed = false
            if let ending = tabEndings.first(where: { name.hasSuffix($0) }) {
                sawTabEnding = true
                strippedAnyEnding = true
                name = String(name.dropLast(ending.count)).trimmed
                progressed = true
            } else if let ending = pageEndings.first(where: { name.hasSuffix($0) }) {
                sawTabEnding = true
                sawPageEnding = true
                strippedAnyEnding = true
                name = String(name.dropLast(ending.count)).trimmed
                progressed = true
            } else if let ending = windowEndings.first(where: { name.hasSuffix($0) }) {
                sawWindowEnding = true
                strippedAnyEnding = true
                name = String(name.dropLast(ending.count)).trimmed
                progressed = true
            } else if let ending = genericAppEndings.first(where: { name.hasSuffix($0) }) {
                sawAppEnding = true
                strippedAnyEnding = true
                name = String(name.dropLast(ending.count)).trimmed
                progressed = true
            } else if apps.filter({ $0.matches(name) }).count != 1,
                      let ending = roleAppEndings.first(where: { name.hasSuffix($0) && name.count > $0.count }) {
                sawAppEnding = true
                if ending == "浏览器" { sawBrowserRoleEnding = true } else { sawNonBrowserRoleEnding = true }
                strippedAnyEnding = true
                name = String(name.dropLast(ending.count)).trimmed
                progressed = true
            }
            for tail in determiners where name.hasSuffix(tail) {
                name = String(name.dropLast(tail.count)).trimmed
                progressed = true
            }
            if !progressed { break }
        }
        // Conservative 4/4 semantic boundary:
        // - Explicit tab/page suffix -> .closeTab
        // - Explicit quit verb ("退出/彻底关闭") without window/tab suffix -> .quit
        // - Explicit window suffix OR generic "关闭 <App>" / "关闭这个软件" -> .closeWindow
        let intent: MenuIntent
        if sawTabEnding {
            intent = .closeTab
        } else if usedQuitVerb && !sawWindowEnding {
            intent = .quit
        } else if sawWindowEnding || sawAppEnding || !usedQuitVerb {
            intent = .closeWindow
        } else {
            intent = .quit
        }
        if name.isEmpty, strippedAnyEnding, let current {
            if sawPageEnding && !current.webCapable { return nil }
            if sawBrowserRoleEnding && !current.webCapable { return nil }
            if sawNonBrowserRoleEnding { return nil }
            return .init(intent: intent, target: current, named: false)
        }
        guard !name.isEmpty else { return nil }
        var matches = apps.filter { $0.matches(name) }
        if matches.isEmpty, name.hasPrefix("我的") {
            let addressed = String(name.dropFirst(2)).trimmed
            guard !addressed.isEmpty else { return nil }
            matches = apps.filter { $0.matches(addressed) }
        }
        guard matches.count == 1, let app = matches.first else { return nil }
        if sawPageEnding && !app.webCapable { return nil }
        return .init(intent: intent, target: app, named: true)
    }
}

enum MenuBinding: Equatable, Sendable {
    case shortcut([String]), disabled, unavailable
}
