import AppKit
import ApplicationServices
import ScreenCaptureKit
import Carbon

struct AppTarget: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: URL
    var defaultBrowser=false
    var defaultMail=false
    var localNames=[String]()
    var handlesWeb=false
    var handlesMail=false
    var capabilities = AppCapabilities()
    var webCapable:Bool {defaultBrowser || handlesWeb}
    var mailCapable:Bool {defaultMail || handlesMail}
    var aliases: [String] {
        var names=[name,path.deletingPathExtension().lastPathComponent] + localNames
        // Use installed metadata for names in both UI languages. Names are
        // for resolving an app only and never select its interaction logic.
        if webCapable {
            let words=name.split(separator:" ")
            if let last=words.last,words.count==2,last.count>=4 {names.append(String(last))}
        }
        if defaultBrowser {names+=["默认浏览器","浏览器","网页浏览器","系统浏览器","browser","default browser"]}
        if defaultMail {
            names+=["默认邮箱","系统邮箱","邮箱","电子邮箱","邮件客户端","mail","email"]
        } else if handlesMail {
            names+=["邮箱","电子邮箱","邮件客户端"]
        }
        let bid = id.lowercased()
        if bid.hasPrefix("com.apple.") {
            names += names.flatMap {["苹果"+$0,"Apple "+$0,"Apple"+$0,"苹果 "+$0]}
        } else if bid.hasPrefix("com.google.chrome") {
            names += ["谷歌浏览器", "Google浏览器"]
        } else if bid.hasPrefix("com.microsoft.edgemac") {
            names += ["微软浏览器", "Edge浏览器"]
        } else if bid.hasPrefix("org.mozilla.firefox") {
            names += ["火狐浏览器", "火狐"]
        } else if bid.hasPrefix("company.thebrowser.browser") {
            names += ["Arc浏览器"]
        }
        return names.filter { !$0.isEmpty }
    }
    private static func compactKey(_ raw: String) -> String {
        String(raw.lowercased().filter { !$0.isWhitespace && !"-_.".contains($0) })
    }
    private static func phoneticKey(_ raw: String) -> String? {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return nil }
        let hasIdeograph = trimmed.unicodeScalars.contains { $0.properties.isIdeographic }
        let latin: String
        if hasIdeograph {
            guard let t = trimmed.applyingTransform(.toLatin, reverse: false)?
                    .applyingTransform(.stripCombiningMarks, reverse: false) else { return nil }
            latin = t
        } else {
            latin = trimmed
        }
        let clean = String(latin.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
        return clean.count >= 4 ? clean : nil
    }
    private static func aliasMatches(_ alias: String, _ query: String) -> Bool {
        let q = query.trimmed
        guard !q.isEmpty else { return false }
        if alias.localizedCaseInsensitiveCompare(q) == .orderedSame { return true }
        let ca = compactKey(alias), cq = compactKey(q)
        if ca.count >= 2 && ca == cq { return true }
        // Allow phonetic matching only across CJK <-> Latin scripts (e.g. "妙言"/"妙颜" <-> "MiaoYan")
        // so distinct CJK words that happen to be homophones never cross-match each other.
        let aliasCJK = alias.unicodeScalars.contains { $0.properties.isIdeographic }
        let queryCJK = q.unicodeScalars.contains { $0.properties.isIdeographic }
        if aliasCJK != queryCJK, let pa = phoneticKey(alias), let pq = phoneticKey(q), pa == pq {
            return true
        }
        return false
    }
    func matches(_ query: String) -> Bool {
        aliases.contains { Self.aliasMatches($0, query) }
    }
    func mentioned(in goal:String) -> Bool {
        let compactGoal = Self.compactKey(goal)
        return aliases.contains { alias in
            guard alias.count >= 2 else { return false }
            if goal.localizedCaseInsensitiveContains(alias) { return true }
            let ca = Self.compactKey(alias)
            if ca.count >= 3 && compactGoal.contains(ca) { return true }
            return false
        }
    }
    /// Unambiguous app names can be resolved before capturing a window. Avoid
    /// uploading the previous application for a local "open app" instruction.
    static func launchText(_ goal:String) -> (rest:String, explicit:Bool) {
        var s=SpokenPrefix.clean(goal).trimmed.lowercased().trimmingCharacters(in:.punctuationCharacters)
        func remove(_ prefixes:[String]) -> Bool {
            guard let prefix=prefixes.first(where:{s.hasPrefix($0)}) else {return false}
            s=String(s.dropFirst(prefix.count)).trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
            return true
        }
        for _ in 0..<5 {
            if !remove(["接下来","然后","接着","现在","再","麻烦你","麻烦","请你","请","please ",
                        "我想","我要","你来","你","能不能","能否","试着","尝试一下","尝试","试试","帮我","给我","替我","让他","让它"]) {break}
        }
        let explicit=remove(["打开一下","切换到","切换至","启动","打开","切到","进入","open ","switch to "])
        if explicit { _=remove(["我的","一下","一个","那个","这个"]) } else { _=remove(["改用","换成","改成","换用","通过","去","在","使用","用","那个","这个"]) }
        return (s,explicit)
    }
    func onlyLaunch(_ goal:String) -> Bool {
        let (s,explicit)=Self.launchText(goal)
        guard explicit else {return false}
        var candidate = s
        let suffixes=["吧","一下","这个应用","应用程序","客户端","桌面版","播放器","浏览器","应用","软件","视频","app"," app"]
        for _ in 0..<3 {
            if !candidate.isEmpty && matches(candidate) { return true }
            guard let suffix = suffixes.first(where: { candidate.hasSuffix($0) && candidate.count > $0.count }) else { break }
            candidate = String(candidate.dropLast(suffix.count)).trimmed
        }
        return !candidate.isEmpty && matches(candidate)
    }
    static func requestedStart(_ goal:String, apps:[Self])->Self? {
        let s=launchText(goal).rest
        guard !s.isEmpty else { return nil }
        let matches=apps.flatMap { app in app.aliases.compactMap { alias -> (Int,Self)? in
            guard alias.count>1 else { return nil }
            if s.hasPrefix(alias.lowercased()) {
                return (alias.count + 100, app)
            }
            return nil
        } }
        if let best=matches.max(by:{$0.0<$1.0}),
           !matches.contains(where:{$0.0 == best.0 && $0.1.id != best.1.id}) {
            return best.1
        }
        // Space-insensitive & cross-script phonetic prefix fallback (e.g. "Local Send", "C C Switch", "妙言").
        let head = s.split(maxSplits: 1, whereSeparator: { "，,。；;".contains($0) }).first.map(String.init) ?? s
        var cleaned = head.trimmed
        for connector in ["然后","接着","接下来","再"] {
            if let r = cleaned.range(of: connector) {
                cleaned = String(cleaned[..<r.lowerBound]).trimmed
            }
        }
        for suffix in ["里面","里","中","上","吧","一下","应用","软件","app"] where cleaned.count > suffix.count && cleaned.hasSuffix(suffix) {
            let stripped = String(cleaned.dropLast(suffix.count)).trimmed
            let exact = apps.filter { $0.matches(stripped) }
            if exact.count == 1 { return exact[0] }
        }
        let exact = apps.filter { $0.matches(cleaned) }
        if exact.count == 1 { return exact[0] }
        let compactRest = compactKey(cleaned)
        let compactMatches = apps.flatMap { app in app.aliases.compactMap { alias -> (Int, Self)? in
            let ca = compactKey(alias)
            guard ca.count >= 3, compactRest.hasPrefix(ca) else { return nil }
            return (ca.count, app)
        } }
        guard let bestCompact = compactMatches.max(by: { $0.0 < $1.0 }),
              !compactMatches.contains(where: { $0.0 == bestCompact.0 && $0.1.id != bestCompact.1.id }) else { return nil }
        return bestCompact.1
    }

    /// Reject local app/search fast-paths when the utterance contains inline corrections,
    /// negations, alternatives, or question markers.
    static func hasAmbiguousRoutingMarker(_ goal: String) -> Bool {
        let markers = ["不对","不是","说错","算了","不要","不用","别","改成","换成","改为","还是","或者","如果","要是","吗","？","?"]
        return markers.contains(where: goal.contains)
    }

    /// Strict explicit installed-app resolver for Live fast-paths (zero single-app hardcoding).
    /// Requires an explicit launch verb or leading scope preposition, rejects bare subject nouns,
    /// rejects file/folder/UI object nouns following the app name, and never hijacks website requests.
    static func explicitlyRequested(_ goal: String, apps: [Self]) -> Self? {
        let raw = SpokenPrefix.clean(goal).trimmed
        guard !raw.isEmpty else { return nil }
        if let firstChar = raw.first, "“「『《\"‘".contains(firstChar) { return nil }
        let (rest, explicit) = launchText(raw)
        guard !rest.isEmpty else { return nil }
        var allowLeadingRedirectMarker = false
        if !explicit {
            var s = raw.lowercased().trimmingCharacters(in: .punctuationCharacters)
            let courtesy = ["接下来","然后","接着","现在","再","麻烦你","麻烦","请你","请","please ",
                            "你来","你","能不能","能否","试着","尝试一下","尝试","试试","帮我","给我","替我","让他","让它"]
            for _ in 0..<5 {
                guard let prefix = courtesy.first(where: { s.hasPrefix($0) }) else { break }
                s = String(s.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            }
            guard let prep = ["改用","换成","改成","换用","通过","去","在","使用","用"].first(where: { s.hasPrefix($0) }) else { return nil }
            if prep == "换成" || prep == "改成" {
                let afterPrep = String(s.dropFirst(prep.count))
                guard !hasAmbiguousRoutingMarker(afterPrep) else { return nil }
                allowLeadingRedirectMarker = true
            }
        }
        guard allowLeadingRedirectMarker || !hasAmbiguousRoutingMarker(raw) else { return nil }
        guard let app = requestedStart(raw, apps: apps) else { return nil }
        if BrowserTask.requestedWebsite(raw) && !app.webCapable { return nil }
        // Verify the token right after the matched app alias (+ optional app-type suffix) is a valid boundary,
        // never a file/folder/UI object noun like "打开微信这个文件夹" or "打开优酷官网".
        let forbiddenObjects = ["文件夹","文件","文档","图片","照片","表格","邮件","消息","聊天","群","好友","联系人","窗口","标签","网页","官网","网站","链接","的","发来"]
        let aliasLengths = app.aliases.compactMap { alias -> Int? in
            let lower = alias.lowercased()
            return lower.count > 1 && rest.hasPrefix(lower) ? lower.count : nil
        }
        if let matchedLen = aliasLengths.max() {
            var after = String(rest.dropFirst(matchedLen)).trimmed
            let appSuffixes = ["这个应用","这个软件","这个程序","那个应用","那个软件","应用程序","客户端","桌面版","播放器","浏览器","应用","软件","视频","音乐","app","一下","吧"]
            for _ in 0..<2 {
                if let suf = appSuffixes.first(where: { after.hasPrefix($0) }) {
                    after = String(after.dropFirst(suf.count)).trimmed
                } else { break }
            }
            if !after.isEmpty {
                var checkAfter = after
                for demo in ["这个","那个","这","那"] where checkAfter.hasPrefix(demo) {
                    checkAfter = String(checkAfter.dropFirst(demo.count)).trimmed
                    break
                }
                if forbiddenObjects.contains(where: { after.hasPrefix($0) || checkAfter.hasPrefix($0) }) { return nil }
                let validBoundaries = ["里面","里","中","上","然后","接着","接下来","并且","并","再","去","给","帮","把","将",
                                       "搜","搜索","查找","检索","查","找","看","想看","要看","我想看","我要看","我需要看",
                                       "播放","点播","点","点击","点开","输入","新建","发","回","转","重","打开","关","退","按","滚"]
                let startsWithPunct = after.first.map { "，,。；;！! ".contains($0) } ?? false
                if !startsWithPunct && !validBoundaries.contains(where: { after.hasPrefix($0) }) {
                    return nil
                }
            }
        } else {
            // Space-insensitive / phonetic fallback match: still reject object nouns in the opening clause.
            let head = rest.split(maxSplits: 1, whereSeparator: { "，,。；;".contains($0) }).first.map(String.init) ?? rest
            if forbiddenObjects.contains(where: { $0.count >= 2 && head.contains($0) }) { return nil }
        }
        return app
    }

    /// Safe streaming early pre-launch detector ("边说边干"): triggers ONLY on an explicit
    /// installed-app launch clause followed by a positive forward continuation (never on corrections/questions).
    static func earlyLaunchCandidate(_ partial: String, apps: [Self]) -> Self? {
        let trimmed = partial.trimmed
        guard trimmed.count >= 4, trimmed.count <= 200,
              !hasAmbiguousRoutingMarker(trimmed),
              !SpeechBargeIn.isStop(trimmed, partial: true),
              !trimmed.contains(where: { "“「『《\"‘".contains($0) }),
              launchText(trimmed).explicit else { return nil }
        let links = ["然后","接下来","接着","并且","再帮我","再搜索","再输入","再打开","再看","再点"]
        let positiveActions = ["搜索","搜","检索","查找","播放","点播","我想看","我要看","我需要看","想看","要看","看","点击","点开","选择","新建","输入","发","查","找","问","打开","去"]
        let positiveLinkHeads = ["请你","请","麻烦","帮我","给我","替我","我","把","给","再"] + positiveActions
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。；;！!"))
        for i in trimmed.indices.dropFirst().prefix(120) {
            let ch = trimmed[i]
            let isPunct = "，,。；;".contains(ch)
            guard isPunct || "然接并再".contains(ch) else { continue }
            var rest = trimmed[i...].drop(while: { "，,。；;".contains($0) || $0.isWhitespace })
            if let link = links.first(where: { rest.hasPrefix($0) }) {
                rest = rest.dropFirst(link.hasPrefix("再") ? 1 : link.count)
                let tail = String(rest).trimmingCharacters(in: trimChars)
                guard !tail.isEmpty, positiveLinkHeads.contains(where: { tail.hasPrefix($0) }) else { continue }
            } else {
                guard isPunct else { continue }
                var req = rest
                for word in ["请你","请","麻烦你","麻烦","帮我","给我","替我"] where req.hasPrefix(word) {
                    req = req.dropFirst(word.count)
                }
                guard let verb = positiveActions.first(where: { req.hasPrefix($0) }) else { continue }
                let afterVerb = String(req.dropFirst(verb.count)).trimmingCharacters(in: trimChars)
                guard !afterVerb.isEmpty else { continue }
            }
            let first = String(trimmed[..<i]).trimmingCharacters(in: trimChars)
            guard let app = explicitlyRequested(first, apps: apps), app.onlyLaunch(first) else { continue }
            return app
        }
        return nil
    }
    static func blocked(_ bundle:String) -> Bool {
        let s=bundle.lowercased()
        return s.isEmpty || s == Bundle.main.bundleIdentifier?.lowercased() ||
            s == "com.aircue.mac" || s.hasPrefix("com.aircue.mac.") || s == "com.cptdive.mac"
    }
    // Some embedded processes register as regular apps with the same
    // localized display name. Resolve them only through a real enclosing
    // application bundle. Distinct installs and named companion apps stay visible.
    static func enclosingID(of target:Self,in apps:[Self])->String? {
        let child=target.path.standardizedFileURL.path
        return apps.filter { app in
            app.id != target.id && app.name.localizedCaseInsensitiveCompare(target.name) == .orderedSame &&
            child.hasPrefix(app.path.standardizedFileURL.path + "/Contents/")
        }.min(by:{$0.path.path.count<$1.path.path.count})?.id
    }
}

@MainActor
final class AppCatalog {
    private(set) var all = [AppTarget]()
    private var parents=[String:String]()
    func primaryID(_ id:String)->String {parents[id] ?? id}
    var names: [String] { all.map(\.name) }
    func refresh() {
        let workspace=NSWorkspace.shared
        // Launch Services resolves the user's chosen browser locally. The
        // placeholder is never opened and does not perform a network request.
        let browser=workspace.urlForApplication(toOpen:URL(string:"https://example.invalid/")!)
        let webPaths=Set(workspace.urlsForApplications(toOpen:URL(string:"https://example.invalid/")!).map(\.standardizedFileURL))
        let browserID=browser.flatMap {Bundle(url:$0)?.bundleIdentifier}
        let mailApp=workspace.urlForApplication(toOpen:URL(string:"mailto:example@example.invalid")!)
        let mailPaths=Set(workspace.urlsForApplications(toOpen:URL(string:"mailto:example@example.invalid")!).map(\.standardizedFileURL))
        let mailID=mailApp.flatMap {Bundle(url:$0)?.bundleIdentifier}
        var targets=[String:AppTarget]()
        func add(id:String?, name:String?, path:URL?) {
            guard let id, !AppTarget.blocked(id), let name, !name.isEmpty, let path, path.isFileURL,
                  path.pathExtension=="app", targets[id] == nil else { return }
            let bundle=Bundle(url:path)
            let localized=["CFBundleName","CFBundleDisplayName"].flatMap {key in
                [bundle?.object(forInfoDictionaryKey:key) as? String,bundle?.infoDictionary?[key] as? String]
            }.compactMap{$0}.filter{!$0.isEmpty && $0.count<=80}
            let extras=Set(localized).subtracting([name,path.deletingPathExtension().lastPathComponent])
            let stdPath=path.standardizedFileURL
            targets[id]=AppTarget(id:id,name:name,path:path,defaultBrowser:id==browserID,defaultMail:id==mailID,
                                  localNames:extras.sorted(),handlesWeb:webPaths.contains(stdPath),
                                  handlesMail:mailPaths.contains(stdPath),
                                  capabilities:AppCapabilities(info:bundle?.infoDictionary ?? [:]))
        }
        for app in workspace.runningApplications where app.activationPolicy == .regular {
            add(id:app.bundleIdentifier,name:app.localizedName,path:app.bundleURL)
        }
        let fm=FileManager.default
        if let browser {
            add(id:browserID,name:fm.displayName(atPath:browser.path).replacingOccurrences(of:".app",with:""),path:browser)
        }
        let roots=["/Applications","/System/Applications","/Applications/Utilities","/System/Applications/Utilities",
                   fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path]
        for root in roots {
            let entries=(try? fm.contentsOfDirectory(at:URL(fileURLWithPath:root),includingPropertiesForKeys:[.localizedNameKey],options:[.skipsHiddenFiles])) ?? []
            for url in entries where url.pathExtension=="app" {
                guard let bundle=Bundle(url:url), let id=bundle.bundleIdentifier,
                      !AppTarget.blocked(id), targets[id] == nil,
                      bundle.object(forInfoDictionaryKey:"LSUIElement") as? Bool != true,
                      bundle.object(forInfoDictionaryKey:"LSBackgroundOnly") as? Bool != true else {continue}
                var name=fm.displayName(atPath:url.path)
                if name.lowercased().hasSuffix(".app") { name=String(name.dropLast(4)) }
                add(id:id,name:name,path:url)
            }
        }
        let installed=Array(targets.values)
        parents.removeAll(keepingCapacity:true)
        for target in installed where target.path.path.contains(".app/Contents/") {
            parents[target.id]=AppTarget.enclosingID(of:target,in:installed)
        }
        all=installed.filter{parents[$0.id]==nil}.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}
    }
    func resolve(_ name:String) throws -> AppTarget {
        let found=all.filter{$0.matches(name)}
        if found.count==1,let target=found.first { return target }
        if found.count>1 {
            let trimmed=name.trimmed
            let exact=found.filter { t in
                t.name.localizedCaseInsensitiveCompare(trimmed) == .orderedSame ||
                t.path.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveCompare(trimmed) == .orderedSame
            }
            if exact.count==1,let target=exact.first { return target }
            if let defBrowser=exact.first(where:\.defaultBrowser) ?? found.first(where:\.defaultBrowser),
               ["浏览器","默认浏览器","网页浏览器","browser"].contains(trimmed.lowercased()) {
                return defBrowser
            }
        }
        throw DiveError("未找到唯一匹配的应用「\(name)」。请在控制台选择。")
    }
    func activate(_ target:AppTarget) async throws -> pid_t {
        try Task.checkCancellation()
        guard !AppTarget.blocked(target.id), all.contains(target),
              Bundle(url:target.path)?.bundleIdentifier==target.id else { throw DiveError("该应用不在可操作列表内。") }
        let workspace=NSWorkspace.shared
        if let front=workspace.frontmostApplication,front.bundleIdentifier==target.id,
           !front.isHidden, DesktopCapture.window(for:front.processIdentifier) != nil { return front.processIdentifier }
        // Activate an already-running regular instance directly first so single-instance
        // frameworks (e.g. Tauri, Electron, Flutter) do not spawn a transient second PID.
        let running=workspace.runningApplications.filter {
            $0.bundleIdentifier==target.id && !$0.isTerminated && $0.activationPolicy == .regular
        }
        if running.count==1,let existing=running.first {
            try await LiveDispatchGate.beforeInput()
            existing.unhide()
            _=existing.activate(options:[.activateAllWindows])
            for _ in 0..<18 {
                try Task.checkCancellation()
                if workspace.frontmostApplication?.processIdentifier==existing.processIdentifier,
                   DesktopCapture.window(for:existing.processIdentifier) != nil {
                    try await Task.sleep(for:.milliseconds(40))
                    if workspace.frontmostApplication?.processIdentifier==existing.processIdentifier,
                       DesktopCapture.window(for:existing.processIdentifier) != nil {
                        return existing.processIdentifier
                    }
                }
                try await Task.sleep(for:.milliseconds(25))
            }
        }
        let configuration=NSWorkspace.OpenConfiguration()
        configuration.activates=true
        configuration.addsToRecentItems=false
        try await LiveDispatchGate.beforeInput()
        let launched=try await workspace.openApplication(at:target.path,configuration:configuration)
        guard launched.bundleIdentifier==target.id else { throw DiveError("启动的应用与所选应用不一致。") }
        for attempt in 0..<45 {
            try Task.checkCancellation()
            if attempt==9,target.webCapable,workspace.frontmostApplication?.processIdentifier==launched.processIdentifier,
               DesktopCapture.window(for:launched.processIdentifier)==nil,let blank=URL(string:"about:blank") {
                try await LiveDispatchGate.beforeInput()
                guard workspace.frontmostApplication?.processIdentifier == launched.processIdentifier,
                      DesktopCapture.window(for:launched.processIdentifier) == nil else { continue }
                _=try await workspace.open([blank],withApplicationAt:target.path,configuration:configuration)
            }
            if workspace.frontmostApplication?.processIdentifier == launched.processIdentifier,
               DesktopCapture.window(for:launched.processIdentifier) != nil {
                try await Task.sleep(for:.milliseconds(175))
                guard workspace.frontmostApplication?.processIdentifier == launched.processIdentifier else { break }
                return launched.processIdentifier
            }
            try await Task.sleep(for:.milliseconds(110))
        }
        throw DiveError("没有找到「\(target.name)」的前台窗口，请先打开一个可见窗口再继续。")
    }
}

/// Only observation may be retried. These cases represent a momentary layout
/// race, never a reason to re-run an input or switch back to another app.
enum WindowTransition: LocalizedError, Equatable {
    case missing, changing, notShared, differentFocus, focusUnavailable
    case captureUnavailable(Int)
    var errorDescription:String? {
        switch self {
        case .missing:return "当前应用还没有可用的窗口。"
        case .changing:return "窗口正在切换，等待稳定后仍未能定位。"
        case .notShared:return "屏幕录制还未提供这个窗口。"
        case .differentFocus:return "无法匹配当前有焦点的窗口，请检查是否有对话框。"
        case .focusUnavailable:return "安全输入或焦点无法确认，已暂停采集。"
        case .captureUnavailable(let code):return "系统暂时无法截取目标窗口（\(code)），未重新执行输入。"
        }
    }
}

struct PointerObstruction:LocalizedError {
    let expected:CGWindowID
    let recipient:Int
    var errorDescription:String? {
        recipient>0 ? "目标被另一扇可接收点击的窗口挡住，未派发操作。" : "暂时无法确认点击会到达目标窗口，未派发操作。"
    }
    var diagnostic:String {"窗口 #\(expected) · 点击落点 #\(recipient)"}
}

struct DesktopCapture: Sendable {
    let inspector=AXInspector()
    let frameSlot=FrameSlot()
    static func transientCaptureError(_ error:NSError)->WindowTransition? {
        // Only temporary capture startup and service failures. In particular
        // never retry a user decline, user stop or missing entitlement.
        guard error.domain==SCStreamErrorDomain,
              [-3802,-3804,-3805,-3811,-3813,-3814,-3815].contains(error.code) else {return nil}
        return .captureUnavailable(error.code)
    }
    static func dimensions(_ bounds:CGRect,limit:Int)->(width:Int,height:Int) {
        let scale=min(2,CGFloat(limit)/max(1,max(bounds.width,bounds.height)))
        guard limit>=640 else {
            func even(_ n:CGFloat)->Int {max(2,Int((n*scale/2).rounded())*2)}
            return (even(bounds.width),even(bounds.height))
        }
        // Align planning captures to 14px ViT patches (also satisfies even/28px alignment),
        // with zero upscaling beyond `scale`, never exceeding `limit`, and <1.5% aspect error.
        let patch=14
        let maxEdge=(limit/patch)*patch
        let safeW=max(1,bounds.width.isFinite ? bounds.width : 1)
        let safeH=max(1,bounds.height.isFinite ? bounds.height : 1)
        let rawW=min(CGFloat(limit),max(0,bounds.width.isFinite ? bounds.width : 0)*scale)
        let rawH=min(CGFloat(limit),max(0,bounds.height.isFinite ? bounds.height : 0)*scale)
        let maxW=max(patch,min(maxEdge,Int(((rawW+1e-9)/CGFloat(patch)).rounded(.down))*patch))
        let maxH=max(patch,min(maxEdge,Int(((rawH+1e-9)/CGFloat(patch)).rounded(.down))*patch))
        let targetAR=safeW/safeH
        func aspectError(_ w:Int,_ h:Int)->CGFloat {
            abs((CGFloat(w)/CGFloat(h))/targetAR-1)
        }
        func fit(_ wCap:Int,_ hCap:Int)->(width:Int,height:Int) {
            if CGFloat(wCap)/safeW <= CGFloat(hCap)/safeH {
                let idealH=CGFloat(wCap)*(safeH/safeW)
                let h=max(patch,min(hCap,Int((idealH/CGFloat(patch)).rounded())*patch))
                return (wCap,h)
            } else {
                let idealW=CGFloat(hCap)*(safeW/safeH)
                let w=max(patch,min(wCap,Int((idealW/CGFloat(patch)).rounded())*patch))
                return (w,hCap)
            }
        }
        var best=fit(maxW,maxH)
        if aspectError(best.width,best.height)>0.012 {
            for dw in [0,patch] {
                for dh in [0,patch] where dw != 0 || dh != 0 {
                    let candidate=fit(max(patch,maxW-dw),max(patch,maxH-dh))
                    if aspectError(candidate.width,candidate.height)<aspectError(best.width,best.height) {
                        best=candidate
                    }
                }
            }
        }
        return best
    }
    /// Shared geometry for the speculative Live frame and the executor's
    /// observation, even when the grounding model lives in a separate profile.
    static func visualSettings(_ prefs: Preferences) -> (limit: Int, quality: Double) {
        let detailed = !prefs.strict && (prefs.apiProtocol.isRealtimeProtocol || prefs.usesWebRTCVoiceSession)
        return (max(detailed ? 1568 : 0, prefs.pace.imageLimit),
                max(detailed ? 0.82 : 0, prefs.pace.jpegQuality))
    }
    struct Window: Equatable, Sendable {
        let id: CGWindowID
        let bounds: CGRect
        // A legacy sharing flag alone does not establish a capture failure.
        // Consult it only when direct capture actually fails or is blank.
        var reportedUnshared:Bool {
            let rows=CGWindowListCopyWindowInfo(.optionIncludingWindow,id) as? [[String:Any]]
            return rows?.first(where:{$0[kCGWindowNumber as String] as? CGWindowID==id})?[kCGWindowSharingState as String] as? Int == 0
        }
    }
    private static func windows() -> [[String:Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
    }
    private static func rect(_ info:[String:Any])->CGRect? {
        guard let rect=info[kCGWindowBounds as String] as? [String:Any] else { return nil }
        return CGRect(dictionaryRepresentation:rect as CFDictionary)
    }
    static func selectWindow(_ stack:[Window], focused:CGRect?) -> Window? {
        guard let focused else {return stack.first}
        if let exact=stack.first(where:{$0.bounds.close(to:focused,tolerance:1)}) {return exact}
        return stack.first(where:{$0.bounds.close(to:focused,tolerance:8)})
    }
    static func normalWindow(_ info: [String:Any]) -> Window? {
        guard (info[kCGWindowLayer as String] as? Int) == 0,
              (info[kCGWindowIsOnscreen as String] as? Bool) != false,
              let id = info[kCGWindowNumber as String] as? CGWindowID, id != kCGNullWindowID,
              let bounds = rect(info), bounds.width >= 68, bounds.height >= 38,
              bounds.midX.isFinite, bounds.midY.isFinite,
              (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05 else { return nil }
        return Window(id:id, bounds:bounds)
    }
    /// CGWindowList returns front to back. When owner is nil the first
    /// non-AirCue window must be checked as-is, even if its owner is unknown
    /// or it explicitly disallows sharing. Never look through it.
    static func topWindow(in rows: [[String:Any]], owner: pid_t?, excluding selfPID: pid_t)
        -> (pid:pid_t, window:Window, shared:Bool)? {
        for row in rows {
            guard let window = normalWindow(row) else { continue }
            let pid = row[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if pid == selfPID || (owner != nil && owner != pid) { continue }
            return (pid, window, (row[kCGWindowSharingState as String] as? Int) != 0)
        }
        return nil
    }
    static func window(for pid:pid_t) -> Window? {
        var stack=[Window]()
        for info in windows() where info[kCGWindowOwnerPID as String] as? Int32 == pid {
            guard let window = normalWindow(info) else { continue }
            stack.append(window)
        }
        guard stack.count>1 else {return stack.first}
        return selectWindow(stack,focused:AXInspector().focusedWindowBounds(pid:pid))
    }
    static func visible(_ id:CGWindowID,pid:pid_t) -> Bool {
        windows().contains {info in
            info[kCGWindowOwnerPID as String] as? pid_t == pid && info[kCGWindowNumber as String] as? CGWindowID == id
        }
    }
    // CGWindowList describes drawing order, not mouse delivery. A visible
    // overlay may pass clicks through, even when it belongs to the target.
    static func appKitPoint(_ point:CGPoint,primaryHeight:CGFloat=CGDisplayBounds(CGMainDisplayID()).height)->CGPoint {
        CGPoint(x:point.x,y:primaryHeight-point.y)
    }
    static func quartzPoint(_ appKitPoint:CGPoint,primaryHeight:CGFloat=CGDisplayBounds(CGMainDisplayID()).height)->CGPoint {
        CGPoint(x:appKitPoint.x,y:primaryHeight-appKitPoint.y)
    }
    static func recipient(at point:CGPoint)->Int {
        if !Thread.isMainThread {return DispatchQueue.main.sync {recipient(at:point)}}
        return NSWindow.windowNumber(at:appKitPoint(point),belowWindowWithWindowNumber:0)
    }
    static func matchesRecipient(_ number:Int,expected:CGWindowID,pid:pid_t?=nil)->Bool {
        if number>0 && number==Int(expected) {return true}
        guard let pid,number>0,let wid=CGWindowID(exactly:number),
              let rows=CGWindowListCopyWindowInfo(.optionIncludingWindow,wid) as? [[String:Any]],
              let info=rows.first(where:{$0[kCGWindowNumber as String] as? CGWindowID==wid}) else {return false}
        return (info[kCGWindowOwnerPID as String] as? Int32)==pid &&
            (info[kCGWindowLayer as String] as? Int ?? 0)==0
    }
    static func unobstructed(point:CGPoint,frame:Observation) -> Bool {
        if frame.isDesktop { return frame.bounds.contains(point) }
        return frame.bounds.contains(point) && matchesRecipient(recipient(at:point),expected:frame.windowID,pid:frame.pid)
    }
    private static func verifyDesktopTargetOwnership(_ frame:Observation,point:CGPoint) throws {
        guard frame.isDesktop, !frame.isIsolatedUnderlay, frame.windowID != 0, frame.pid > 0 else { return }
        guard frame.effectiveWindowBounds.contains(point) else { return }
        let ownPID = getpid()
        let hit = recipient(at: point)
        if hit > 0 && hit == Int(frame.windowID) {
            return
        }
        if hit > 0, let wid = CGWindowID(exactly: hit),
           let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, wid) as? [[String: Any]],
           let info = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == wid }) {
            let hitPID = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
            if hitPID == frame.pid {
                return
            }
            if hitPID != ownPID {
                throw PointerObstruction(expected: frame.windowID, recipient: hit)
            }
        }
        // When `hit` is AirCue's own window or 0 (transparent), check the top-most
        // non-AirCue normal window covering `point` so floating AirCue overlays do not false-trigger.
        if let topRow = windows().first(where: { row in
            guard let w = normalWindow(row), w.bounds.contains(point) else { return false }
            return (row[kCGWindowOwnerPID as String] as? pid_t ?? 0) != ownPID
        }) {
            let topPID = topRow[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let topID = topRow[kCGWindowNumber as String] as? CGWindowID ?? 0
            if topID == frame.windowID || topPID == frame.pid {
                return
            }
            throw PointerObstruction(expected: frame.windowID, recipient: Int(topID))
        }
    }

    /// Verifies that an interactive pointer press/click at `point` stays within `frame`
    /// and — when targeting a specific desktop window (`windowID != 0 && pid > 0`) — will not
    /// press into a newly popped-over foreign window. Safe for desktop-icon clicks (`windowID == 0`).
    static func ensureInteractiveTarget(_ frame:Observation,point:CGPoint) throws {
        try ensure(frame, point: point)
    }

    static func ensure(_ frame:Observation,point:CGPoint?=nil) throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(),CGPreflightScreenCaptureAccess() else { throw DiveError("请在「权限」开启屏幕录制和辅助功能。") }
        if frame.isDesktop {
            guard !IsSecureEventInputEnabled() else { throw DiveError("安全输入已开启，无法继续。") }
            if frame.isIsolatedUnderlay {
                let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                guard front == getpid() || front == frame.pid,
                      let top = topWindow(in:windows(), owner:nil, excluding:getpid()), top.shared,
                      top.pid == frame.pid, top.window.id == frame.windowID,
                      top.window.bounds.close(to:frame.effectiveWindowBounds, tolerance:0.5)
                else { throw DiveError("开麦时的目标窗口已改变，已停止使用原画面。") }
                if let point {
                    let hit = recipient(at:point)
                    guard frame.effectiveWindowBounds.contains(point), hit == Int(frame.windowID) else {
                        throw PointerObstruction(expected:frame.windowID, recipient:hit)
                    }
                }
            }
            if let point {
                guard frame.bounds.contains(point) else { throw DiveError("目标位置已超出当前桌面范围。") }
                try verifyDesktopTargetOwnership(frame, point: point)
            }
            return
        }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier==frame.pid else {
            throw DiveError("已切到其他应用，未继续操作原窗口。")
        }
        guard let current=window(for:frame.pid),current.id==frame.windowID,current.bounds.close(to:frame.bounds,tolerance:0.5)
        else { throw WindowTransition.changing }
        if let point {
            guard frame.bounds.contains(point) else {throw DiveError("目标位置已超出当前窗口。")}
            let hit=recipient(at:point)
            guard matchesRecipient(hit,expected:frame.windowID,pid:frame.pid) else {
                throw PointerObstruction(expected:frame.windowID,recipient:hit)
            }
        }
    }
    @MainActor static func stable<T>(delays:[Int]=[65,110,190,320,420,520,700], foreground:()->Bool,
                          onRetry:(WindowTransition,Int)->Void,
                          capture:() async throws -> T) async throws -> T {
        var index=0
        while true {
            try Task.checkCancellation()
            guard foreground() else {throw DiveError("已切到其他应用，未采集画面。")}
            do {return try await capture()}
            catch let change as WindowTransition {
                guard index<delays.count,foreground() else {throw change}
                let delay=delays[index]
                index+=1
                onRetry(change,delay)
                try await Task.sleep(for:.milliseconds(delay))
            }
        }
    }
    private final class ShareableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (content: SCShareableContent, expires: ContinuousClock.Instant)?

        func get() -> SCShareableContent? {
            lock.withLock {
                guard let entry, ContinuousClock.now < entry.expires else {
                    self.entry = nil
                    return nil
                }
                return entry.content
            }
        }

        func set(_ content: SCShareableContent, ttlMs: Int = 400) {
            lock.withLock {
                entry = (content, ContinuousClock.now + .milliseconds(ttlMs))
            }
        }

        func invalidate() {
            lock.withLock { entry = nil }
        }
    }

    private let shareableCache = ShareableCache()

    func markActionCompleted() {
        frameSlot.invalidateCachedFrame()
    }
    func invalidateSlot() {
        frameSlot.invalidate()
        shareableCache.invalidate()
    }
    func invalidateShareableCache() {
        shareableCache.invalidate()
    }
    func setAmbientFrameHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        frameSlot.setFrameObserver(handler)
    }
    private func fetchShareableContent(
        onScreenWindowsOnly: Bool,
        retryOnEmptyDisplays: Bool
    ) async throws -> (content: SCShareableContent, ownApps: [SCRunningApplication]) {
        if !onScreenWindowsOnly, let cached = shareableCache.get(), !cached.displays.isEmpty {
            let ownApps = await WindowFrames.ownApplications(in: cached)
            if !ownApps.isEmpty {
                return (cached, ownApps)
            }
            // Cached snapshot is missing AirCue's own SCRunningApplication; invalidate immediately
            // and fetch a fresh SCShareableContent snapshot before ever falling back to excludingWindows.
            shareableCache.invalidate()
        }
        var content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: onScreenWindowsOnly)
        if retryOnEmptyDisplays {
            for delayMs in [120, 240] where content.displays.isEmpty {
                try await Task.sleep(for: .milliseconds(delayMs))
                content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: onScreenWindowsOnly)
            }
        }
        if onScreenWindowsOnly {
            return (content, [])
        }
        let ownApps = await WindowFrames.ownApplications(in: content)
        if !content.displays.isEmpty && !ownApps.isEmpty {
            shareableCache.set(content, ttlMs: 400)
        }
        return (content, ownApps)
    }

    // AX reads can wait for the foreground app. Keep them off the UI actor
    // so the display link and emergency stop keep working during preflight.
    func focusCheck(pid:pid_t) async -> (role:String, frame:CGRect?, secure:Bool, title:String?, readable:Bool) {
        inspector.focusInfo(pid:pid)
    }
    /// Runs `AXInspector.isDisabledControl` off `@MainActor` so pre-click settle checks never stall the UI actor.
    func isDisabledControlAsync(pid: pid_t, at point: CGPoint) async -> Bool {
        let inspector = self.inspector
        let probe = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return false }
            return inspector.isDisabledControl(pid: pid, at: point)
        }
        return await withTaskCancellationHandler {
            await probe.value
        } onCancel: {
            probe.cancel()
        }
    }
    func observe(pid:pid_t,limit:Int,quality:Double=0.72,notBeforeNs:UInt64=0,slot:FrameSlot?=nil) async throws -> Observation {
        _ = notBeforeNs
        _ = slot
        // Release any lingering single-window SCStream so macOS never shows a per-app sharing icon in the menu bar.
        frameSlot.invalidate()
        do {return try await captureDesktop(requestedPID:pid,limit:limit,quality:quality)}
        catch {
            if let transient=Self.transientCaptureError(error as NSError) {throw transient}
            throw error
        }
    }
    private func captureDesktop(requestedPID:pid_t,limit:Int,quality:Double) async throws -> Observation {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess(),AXIsProcessTrusted() else { throw DiveError("需要屏幕录制与辅助功能权限。") }
        guard !IsSecureEventInputEnabled() else { throw WindowTransition.focusUnavailable }

        let frontApp = NSWorkspace.shared.frontmostApplication
        let effectivePID: pid_t
        let bundle: String
        let appName: String
        if let frontApp, frontApp.processIdentifier != getpid(), !AppTarget.blocked(frontApp.bundleIdentifier ?? "") {
            effectivePID = frontApp.processIdentifier
            bundle = frontApp.bundleIdentifier ?? ""
            appName = frontApp.localizedName ?? (bundle.isEmpty ? "桌面" : bundle)
        } else if requestedPID > 0, requestedPID != getpid(),
                  let reqApp = NSRunningApplication(processIdentifier: requestedPID),
                  !reqApp.isTerminated,
                  !AppTarget.blocked(reqApp.bundleIdentifier ?? "") {
            effectivePID = requestedPID
            bundle = reqApp.bundleIdentifier ?? ""
            appName = reqApp.localizedName ?? (bundle.isEmpty ? "桌面" : bundle)
        } else {
            effectivePID = 0
            bundle = ""
            appName = "桌面"
        }

        if effectivePID > 0, inspector.focusProtection(pid: effectivePID) == .protected {
            throw WindowTransition.focusUnavailable
        }

        // While our menu owns focus, the app underneath is inactive. Its AX
        // focused window can be nil or a different window of the same app.
        let ownMenu = frontApp?.processIdentifier == getpid() && requestedPID > 0
        let frontWin: Window?
        if ownMenu {
            guard effectivePID == requestedPID, inspector.focusProtection(pid:0) == .clear,
                  let app = NSRunningApplication(processIdentifier:effectivePID),
                  app.activationPolicy == .regular, !app.isHidden,
                  let top = Self.topWindow(in:Self.windows(), owner:nil, excluding:getpid()),
                  top.pid == effectivePID, top.shared else { throw WindowTransition.focusUnavailable }
            frontWin = top.window
        } else {
            frontWin = effectivePID > 0 ? Self.window(for:effectivePID) : nil
        }
        let (available, ownApps) = try await fetchShareableContent(
            onScreenWindowsOnly: ownMenu,
            retryOnEmptyDisplays: true
        )
        let refPoint = frontWin?.bounds.center ?? CGEvent(source: nil)?.location ?? CGDisplayBounds(CGMainDisplayID()).center
        let display = available.displays.first(where: { $0.frame.contains(refPoint) })
            ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? available.displays.first
        guard let display else { throw DiveError("未找到可采集的显示器。") }

        let displayBounds = display.frame
        let winBounds = frontWin?.bounds ?? displayBounds
        let ownPID = getpid()
        let included: SCWindow?
        if ownMenu {
            guard let frontWin, displayBounds.contains(refPoint),
                  let target = available.windows.first(where: { $0.windowID == frontWin.id }),
                  target.isOnScreen, target.owningApplication?.processID == effectivePID,
                  target.frame.close(to:frontWin.bounds,tolerance:1) else { throw WindowTransition.notShared }
            included = target
        } else { included = nil }
        let excluded = ownMenu ? [] : available.windows.filter { $0.owningApplication?.processID == ownPID }

        async let context: AXContext = effectivePID > 0
            ? snapshot(pid: effectivePID, bounds: winBounds)
            : AXContext(windowTitle: "桌面", windowFrame: displayBounds, items: [], focusedRole: "", secure: false, focusedFrame: nil)

        let size = Self.dimensions(displayBounds, limit: limit)
        let captureTicks = DispatchTime.now().uptimeNanoseconds
        let (cg, route, limited) = try await WindowFrames.captureDesktop(display:display, available:available,
            excludedWindows:excluded, onlyWindow:included, ownApps:ownMenu ? nil : ownApps, size:size) {
            try Task.checkCancellation()
            guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
                throw WindowTransition.changing
            }
        }
        try Task.checkCancellation()
        let ax = await context
        guard !ax.secure, !IsSecureEventInputEnabled(), !ownMenu || inspector.focusProtection(pid:0) == .clear,
              (effectivePID == 0 || inspector.focusProtection(pid: effectivePID) != .protected) else {
            throw DiveError("检测到安全输入，已停止。")
        }
        let frame = Observation(
            pid: effectivePID,
            bundle: bundle,
            name: appName,
            windowID: frontWin?.id ?? 0,
            bounds: displayBounds,
            ax: ax,
            picture: try Picture(cg, quality: quality),
            captured: Date(),
            captureRoute: route,
            limitedSharing: limited,
            isDesktop: true,
            isIsolatedUnderlay: ownMenu,
            windowBounds: winBounds,
            capturedTicks: captureTicks
        )
        try Self.ensure(frame)
        return frame
    }
    private func validateProbeSurface(
        requestedPID: pid_t,
        ownPID: pid_t
    ) -> (pid: pid_t, window: Window, bundle: String, title: String)? {
        guard CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !IsSecureEventInputEnabled(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        let rows = Self.windows()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let effectivePID: pid_t
        let targetWin: Window
        let bundle: String
        let appTitle: String

        if let frontApp, frontApp.processIdentifier != ownPID {
            let fPID = frontApp.processIdentifier
            guard fPID > 0 else { return nil }
            // Never capture full display for a background PID covered by another foreground app (e.g. a vault).
            guard requestedPID == 0 || fPID == requestedPID else { return nil }
            guard let frontWin = Self.window(for: fPID),
                  frontWin.id != 0,
                  !frontWin.reportedUnshared,
                  let top = Self.topWindow(in: rows, owner: nil, excluding: ownPID),
                  top.shared,
                  top.pid == fPID,
                  top.window.id == frontWin.id else {
                return nil
            }
            effectivePID = fPID
            targetWin = frontWin
            bundle = frontApp.bundleIdentifier ?? ""
            appTitle = frontApp.localizedName ?? ""
        } else {
            // Own process is frontmost (or no front app): only allow explicit requestedPID whose top window is shared.
            guard requestedPID > 0, requestedPID != ownPID,
                  inspector.focusProtection(pid: 0) == .clear,
                  let reqApp = NSRunningApplication(processIdentifier: requestedPID),
                  reqApp.activationPolicy == .regular,
                  !reqApp.isHidden,
                  let top = Self.topWindow(in: rows, owner: nil, excluding: ownPID),
                  top.shared,
                  top.pid == requestedPID,
                  top.window.id != 0,
                  !top.window.reportedUnshared else {
                return nil
            }
            effectivePID = requestedPID
            targetWin = top.window
            bundle = reqApp.bundleIdentifier ?? ""
            appTitle = reqApp.localizedName ?? ""
        }

        guard !bundle.isEmpty,
              !AppTarget.blocked(bundle),
              !EpisodicFrameArchive.isProtectedVaultBundle(bundle) else {
            return nil
        }
        // Fail-closed protection check (must be `.clear`, never `.unavailable` or `.protected`) + window-root AXProtectedContent.
        let focus = inspector.focusInfo(pid: effectivePID)
        guard inspector.focusProtection(pid: effectivePID) == .clear,
              inspector.focusProtection(pid: 0) != .protected,
              !focus.secure else {
            return nil
        }
        let cgWindowTitle = (rows.first(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == targetWin.id })?[kCGWindowName as String] as? String ?? "").trimmed
        let axWindowTitle = focus.title?.trimmed ?? ""
        let resolvedTitle = !axWindowTitle.isEmpty ? axWindowTitle : (!cgWindowTitle.isEmpty ? cgWindowTitle : appTitle)
        // Enforce all 6 layers of PrivacySurfacePolicy (Incognito/Private windows, 2FA/OTP/password titles,
        // system auth daemons, password vaults, secure text fields, live Secure Event Input) so background/planning
        // probes never capture ephemeral-only privacy surfaces.
        guard !PrivacySurfacePolicy.isEphemeralOnly(
                  bundle: bundle,
                  windowTitle: resolvedTitle,
                  axSecure: focus.secure,
                  focusedRole: focus.role,
                  limitedSharing: false,
                  focusProtected: false,
                  checkLiveSecureInput: true
              ),
              cgWindowTitle.isEmpty || cgWindowTitle == resolvedTitle || !PrivacySurfacePolicy.isEphemeralOnly(
                  bundle: bundle,
                  windowTitle: cgWindowTitle,
                  axSecure: focus.secure,
                  focusedRole: focus.role,
                  limitedSharing: false,
                  focusProtected: false,
                  checkLiveSecureInput: true
              ) else {
            return nil
        }
        return (effectivePID, targetWin, bundle, resolvedTitle)
    }

    /// Lightweight, read-only pixel luma probe for thinking-phase drift monitoring.
    /// NEVER invalidates `frameSlot`, NEVER walks the AX tree, skips capture when secure input is active,
    /// and excludes AirCue's own windows so floating capsule animations never cause false drift.
    func sampleLumaOnly(pid: pid_t, limit: Int = 640) async -> (sample: [UInt8], image: CGImage, bundle: String, windowTitle: String)? {
        guard let probe = await sampleTimelineProbe(pid: pid, limit: limit) else { return nil }
        return (probe.sample, probe.image, probe.bundle, probe.windowTitle)
    }

    /// Lightweight, read-only timeline probe returning verified surface metadata and capture timestamp.
    /// Validates foreground surface BOTH before AND after ScreenCaptureKit capture to eliminate
    /// mid-capture TOCTOU vault/window switches. NEVER invalidates `frameSlot` and NEVER walks the AX tree.
    func sampleTimelineProbe(
        pid: pid_t,
        limit: Int = 640,
        exactSize: (width: Int, height: Int)? = nil
    ) async -> (pid: pid_t, windowID: CGWindowID, bundle: String, windowTitle: String, displayBounds: CGRect, sample: [UInt8], image: CGImage, captureTicks: UInt64)? {
        let ownPID = getpid()
        guard let preSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID) else {
            return nil
        }

        guard let (available, ownApps) = try? await fetchShareableContent(
            onScreenWindowsOnly: false,
            retryOnEmptyDisplays: false
        ), !available.displays.isEmpty else {
            return nil
        }
        let refPoint = preSurface.window.bounds.center
        guard let display = available.displays.first(where: { $0.frame.contains(refPoint) })
            ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? available.displays.first else { return nil }
        let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }
        let size: (width: Int, height: Int)
        if let exact = exactSize {
            size = (width: max(2, exact.width), height: max(2, exact.height))
        } else {
            size = Self.dimensions(display.frame, limit: limit)
        }
        let captureTicks = DispatchTime.now().uptimeNanoseconds
        guard let (cg, _, limited) = try? await WindowFrames.captureDesktop(
            display: display,
            available: available,
            excludedWindows: excluded,
            onlyWindow: nil,
            ownApps: ownApps,
            size: size,
            validate: {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted(),
                      !IsSecureEventInputEnabled(),
                      !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.changing
                }
            }
        ), !limited else { return nil }

        // Post-capture TOCTOU verification: reject if foreground app/window/vault/security state changed mid-capture.
        guard let postSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID),
              postSurface.pid == preSurface.pid,
              postSurface.window.id == preSurface.window.id,
              postSurface.bundle == preSurface.bundle else {
            return nil
        }
        guard let luma = try? Picture.luma(cg, width: 320, height: 200) else { return nil }
        return (preSurface.pid, preSurface.window.id, preSurface.bundle, preSurface.title, display.frame, luma, cg, captureTicks)
    }

    private static func backingScale(for displayID: CGDirectDisplayID) -> CGFloat {
        let screens = Thread.isMainThread ? NSScreen.screens : DispatchQueue.main.sync { NSScreen.screens }
        for screen in screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == displayID {
                let s = screen.backingScaleFactor
                if s.isFinite && s >= 1.0 { return s }
            }
        }
        if let mode = CGDisplayCopyDisplayMode(displayID), mode.width > 0 {
            let ratio = CGFloat(mode.pixelWidth) / CGFloat(mode.width)
            if ratio.isFinite && ratio >= 1.5 { return ratio.rounded() }
        }
        return 1.0
    }

    /// On-demand 1:1 native Retina ROI capture for opaque zero-AX / hybrid visual caret checks.
    /// Multi-display safe; never affects normal full-frame captures and never throws into normal flows.
    func captureNativeROI(
        pid: pid_t,
        windowID: CGWindowID,
        windowBounds: CGRect,
        roiGlobal: CGRect
    ) async -> NativeROICapture? {
        guard !Task.isCancelled,
              CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !IsSecureEventInputEnabled(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        guard !roiGlobal.isNull, !roiGlobal.isEmpty,
              roiGlobal.minX.isFinite, roiGlobal.minY.isFinite,
              roiGlobal.width >= 8, roiGlobal.height >= 8 else {
            return nil
        }

        let ownPID = getpid()
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownMenu = frontPID == ownPID && pid > 0
        if pid > 0 {
            guard pid != ownPID else { return nil }
            if let frontPID,
               frontPID != pid && frontPID != ownPID {
                return nil
            }
            if let app = NSRunningApplication(processIdentifier: pid) {
                let bundle = app.bundleIdentifier ?? ""
                if !bundle.isEmpty && (AppTarget.blocked(bundle) || EpisodicFrameArchive.isProtectedVaultBundle(bundle)) {
                    return nil
                }
            }
            guard inspector.focusProtection(pid: pid) == .clear,
                  inspector.focusProtection(pid: 0) != .protected,
                  !inspector.focusInfo(pid: pid).secure else {
                return nil
            }
            if windowID != 0, Window(id: windowID, bounds: windowBounds).reportedUnshared {
                return nil
            }
            if ownMenu {
                // Mirror captureDesktop: while AirCue's menu/overlay owns focus, verify the
                // underlay window is still the topmost shared non-AirCue window before isolating it.
                guard inspector.focusProtection(pid: 0) == .clear,
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular, !app.isHidden,
                      let top = Self.topWindow(in: Self.windows(), owner: nil, excluding: ownPID),
                      top.pid == pid, top.shared,
                      (windowID == 0 || top.window.id == windowID) else {
                    return nil
                }
            }
        } else {
            guard inspector.focusProtection(pid: 0) != .protected else { return nil }
        }

        guard let (available, ownApps) = try? await fetchShareableContent(
            onScreenWindowsOnly: ownMenu,
            retryOnEmptyDisplays: false
        ), !available.displays.isEmpty else {
            return nil
        }

        guard let display = available.displays.first(where: { $0.frame.contains(roiGlobal.center) })
            ?? available.displays.first(where: { $0.frame.contains(windowBounds.center) })
            ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? available.displays.first else {
            return nil
        }

        let clippedGlobal = roiGlobal.intersection(display.frame)
        guard !clippedGlobal.isNull, !clippedGlobal.isEmpty else { return nil }
        let minX = max(display.frame.minX, floor(clippedGlobal.minX))
        let minY = max(display.frame.minY, floor(clippedGlobal.minY))
        let maxX = min(display.frame.maxX, ceil(clippedGlobal.maxX))
        let maxY = min(display.frame.maxY, ceil(clippedGlobal.maxY))
        let alignedGlobal = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        guard alignedGlobal.width >= 8, alignedGlobal.height >= 8 else { return nil }
        let roiInDisplay = alignedGlobal.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let scale = Self.backingScale(for: display.displayID)

        // Mirror captureDesktop: pass `onlyWindow: nil` (display capture excluding AirCue's own apps)
        // whenever AirCue is NOT the frontmost/overlay app so same-PID popovers/sheets are preserved
        // and occluding foreign windows are never seen underneath. Reserve `onlyWindow` ONLY for the
        // `ownMenu` underlay case.
        let matchedWindow: SCWindow?
        if ownMenu {
            guard windowID != 0,
                  let target = available.windows.first(where: {
                      $0.windowID == windowID && $0.isOnScreen &&
                      $0.owningApplication?.processID == pid &&
                      $0.frame.intersects(alignedGlobal)
                  }) else {
                return nil
            }
            matchedWindow = target
        } else {
            matchedWindow = nil
        }
        let excluded = matchedWindow != nil ? [] : available.windows.filter { $0.owningApplication?.processID == ownPID }

        guard let cg = try? await WindowFrames.captureNativeROI(
            display: display,
            available: available,
            onlyWindow: matchedWindow,
            excludedWindows: excluded,
            ownApps: matchedWindow != nil ? nil : ownApps,
            roiInDisplayPoints: roiInDisplay,
            backingScale: scale,
            ignoreBlankValidation: true,
            validate: {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted(),
                      !IsSecureEventInputEnabled(),
                      !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.changing
                }
            }
        ) else {
            return nil
        }

        // Post-capture TOCTOU security check
        guard !Task.isCancelled,
              !IsSecureEventInputEnabled(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        if pid > 0 {
            if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               frontPID != pid && frontPID != ownPID {
                return nil
            }
            guard inspector.focusProtection(pid: pid) == .clear,
                  inspector.focusProtection(pid: 0) != .protected else {
                return nil
            }
        }
        return NativeROICapture(image: cg, roiGlobal: alignedGlobal, backingScale: scale)
    }

    private func snapshot(pid:pid_t,bounds:CGRect) async -> AXContext { inspector.snapshot(pid:pid,bounds:bounds) }
    func hit(_ point:CGPoint,in frame:Observation) async -> AXItem? {
        let targetPID = frame.pid > 0 ? frame.pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        guard targetPID > 0 else { return nil }
        return inspector.hitTest(pid:targetPID,point:point)
    }

    /// Pure read-only AX tree warm-up at `point` off `@MainActor`.
    /// Uses `allowSystemWideFallback: false` to avoid blocking `@MainActor` and performs zero
    /// cache mutation so live pre-click TOCTOU security checks remain unaffected.
    func prewarmHit(_ point: CGPoint, in frame: Observation) async {
        guard !Task.isCancelled,
              !frame.ax.secure,
              !frame.limitedSharing,
              point.x.isFinite, point.y.isFinite,
              frame.bounds.contains(point) else { return }
        let targetPID = frame.pid > 0 ? frame.pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        guard targetPID > 0, targetPID != getpid() else { return }
        let inspector = self.inspector
        let probe = Task.detached(priority: .utility) {
            guard !Task.isCancelled else { return }
            _ = inspector.hitTest(pid: targetPID, point: point, allowSystemWideFallback: false)
        }
        await withTaskCancellationHandler {
            await probe.value
        } onCancel: {
            probe.cancel()
        }
    }
}

struct NativeROICapture: Sendable {
    let image: CGImage
    let roiGlobal: CGRect
    let backingScale: CGFloat
}


