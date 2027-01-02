import AppKit
import ApplicationServices
import ScreenCaptureKit
import Carbon

struct AppTarget: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let path: URL
    var defaultBrowser = false { didSet { rebuildAliasCache() } }
    var defaultMail = false { didSet { rebuildAliasCache() } }
    var localNames = [String]() { didSet { rebuildAliasCache() } }
    var handlesWeb = false { didSet { rebuildAliasCache() } }
    var handlesMail = false { didSet { rebuildAliasCache() } }
    var capabilities = AppCapabilities()
    private(set) var cachedAliases: [String]
    private(set) var cachedCompactAliases: [String]
    private(set) var cachedPhoneticAliases: [String]
    private(set) var cachedLowerAliases: [String]
    private(set) var cachedAliasIdeographic: [Bool]

    init(
        id: String,
        name: String,
        path: URL,
        defaultBrowser: Bool = false,
        defaultMail: Bool = false,
        localNames: [String] = [],
        handlesWeb: Bool = false,
        handlesMail: Bool = false,
        capabilities: AppCapabilities = AppCapabilities()
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.defaultBrowser = defaultBrowser
        self.defaultMail = defaultMail
        self.localNames = localNames
        self.handlesWeb = handlesWeb
        self.handlesMail = handlesMail
        self.capabilities = capabilities
        let caches = Self.buildAliasCaches(
            id: id,
            name: name,
            path: path,
            defaultBrowser: defaultBrowser,
            defaultMail: defaultMail,
            localNames: localNames,
            handlesWeb: handlesWeb,
            handlesMail: handlesMail
        )
        self.cachedAliases = caches.aliases
        self.cachedCompactAliases = caches.compact
        self.cachedPhoneticAliases = caches.phonetic
        self.cachedLowerAliases = caches.lower
        self.cachedAliasIdeographic = caches.ideographic
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id &&
        lhs.name == rhs.name &&
        lhs.path == rhs.path &&
        lhs.defaultBrowser == rhs.defaultBrowser &&
        lhs.defaultMail == rhs.defaultMail &&
        lhs.localNames == rhs.localNames &&
        lhs.handlesWeb == rhs.handlesWeb &&
        lhs.handlesMail == rhs.handlesMail &&
        lhs.capabilities == rhs.capabilities
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(name)
        hasher.combine(path)
        hasher.combine(defaultBrowser)
        hasher.combine(defaultMail)
        hasher.combine(localNames)
        hasher.combine(handlesWeb)
        hasher.combine(handlesMail)
        hasher.combine(capabilities)
    }

    var webCapable: Bool { defaultBrowser || handlesWeb }
    var mailCapable: Bool { defaultMail || handlesMail }
    var aliases: [String] { cachedAliases }

    private mutating func rebuildAliasCache() {
        let caches = Self.buildAliasCaches(
            id: id,
            name: name,
            path: path,
            defaultBrowser: defaultBrowser,
            defaultMail: defaultMail,
            localNames: localNames,
            handlesWeb: handlesWeb,
            handlesMail: handlesMail
        )
        cachedAliases = caches.aliases
        cachedCompactAliases = caches.compact
        cachedPhoneticAliases = caches.phonetic
        cachedLowerAliases = caches.lower
        cachedAliasIdeographic = caches.ideographic
    }

    private static func buildAliasCaches(
        id: String,
        name: String,
        path: URL,
        defaultBrowser: Bool,
        defaultMail: Bool,
        localNames: [String],
        handlesWeb: Bool,
        handlesMail: Bool
    ) -> (aliases: [String], compact: [String], phonetic: [String], lower: [String], ideographic: [Bool]) {
        let webCapable = defaultBrowser || handlesWeb
        var names = [name, path.deletingPathExtension().lastPathComponent] + localNames
        // Use installed metadata for names in both UI languages. Names are
        // for resolving an app only and never select its interaction logic.
        if webCapable {
            let words = name.split(separator: " ")
            if let last = words.last, words.count == 2, last.count >= 4 { names.append(String(last)) }
        }
        if defaultBrowser { names += ["默认浏览器","浏览器","网页浏览器","系统浏览器","browser","default browser"] }
        if defaultMail {
            names += ["默认邮箱","系统邮箱","邮箱","电子邮箱","邮件客户端","mail","email"]
        } else if handlesMail {
            names += ["邮箱","电子邮箱","邮件客户端"]
        }
        let bid = id.lowercased()
        if bid.hasPrefix("com.apple.") {
            names += names.flatMap { ["苹果"+$0,"Apple "+$0,"Apple"+$0,"苹果 "+$0] }
        } else if bid.hasPrefix("com.google.chrome") {
            names += ["谷歌浏览器", "Google浏览器"]
        } else if bid.hasPrefix("com.microsoft.edgemac") {
            names += ["微软浏览器", "Edge浏览器"]
        } else if bid.hasPrefix("org.mozilla.firefox") {
            names += ["火狐浏览器", "火狐"]
        } else if bid.hasPrefix("company.thebrowser.browser") {
            names += ["Arc浏览器"]
        }
        let aliases = names.filter { !$0.isEmpty }
        var compact = [String]()
        var phonetic = [String]()
        var lower = [String]()
        var ideographic = [Bool]()
        compact.reserveCapacity(aliases.count)
        phonetic.reserveCapacity(aliases.count)
        lower.reserveCapacity(aliases.count)
        ideographic.reserveCapacity(aliases.count)
        for alias in aliases {
            compact.append(compactKey(alias))
            phonetic.append(phoneticKey(alias) ?? "")
            lower.append(alias.lowercased())
            ideographic.append(alias.unicodeScalars.contains { $0.properties.isIdeographic })
        }
        return (aliases, compact, phonetic, lower, ideographic)
    }

    private final class PhoneticCache: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = [String: String?]()
        private let limit = 512

        func get(_ key: String, compute: () -> String?) -> String? {
            if let hit = lock.withLock({ storage[key] }) {
                return hit
            }
            let value = compute()
            lock.withLock {
                if storage.count >= limit {
                    storage.removeAll(keepingCapacity: true)
                }
                storage[key] = value
            }
            return value
        }
    }

    private static let phoneticCache = PhoneticCache()

    private static func compactKey(_ raw: String) -> String {
        String(raw.lowercased().filter { !$0.isWhitespace && !"-_.".contains($0) })
    }

    private static func phoneticKey(_ raw: String) -> String? {
        let trimmed = raw.trimmed
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.allSatisfy({ $0 < 0x80 }) {
            var clean = ""
            clean.reserveCapacity(trimmed.utf8.count)
            for b in trimmed.utf8 {
                if b >= 0x41 && b <= 0x5A {
                    clean.append(Character(UnicodeScalar(b + 32)))
                } else if (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) {
                    clean.append(Character(UnicodeScalar(b)))
                }
            }
            return clean.count >= 4 ? clean : nil
        }
        let hasIdeograph = trimmed.unicodeScalars.contains { $0.properties.isIdeographic }
        if hasIdeograph && trimmed.count > 16 {
            return nil
        }
        return phoneticCache.get(trimmed) {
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
    }

    func matches(_ query: String) -> Bool {
        let q = query.trimmed
        guard !q.isEmpty else { return false }
        let cq = Self.compactKey(q)
        let queryCJK = q.unicodeScalars.contains { $0.properties.isIdeographic }
        var computedPQ: String??
        for i in cachedAliases.indices {
            if cachedAliases[i].localizedCaseInsensitiveCompare(q) == .orderedSame { return true }
            let ca = cachedCompactAliases[i]
            if ca.count >= 2 && ca == cq { return true }
            // Allow phonetic matching only across CJK <-> Latin scripts (e.g. "妙言"/"妙颜" <-> "MiaoYan")
            // so distinct CJK words that happen to be homophones never cross-match each other.
            if cachedAliasIdeographic[i] != queryCJK {
                let pa = cachedPhoneticAliases[i]
                if !pa.isEmpty {
                    if computedPQ == nil {
                        computedPQ = Self.phoneticKey(q)
                    }
                    if let pq = computedPQ ?? nil, pa == pq {
                        return true
                    }
                }
            }
        }
        return false
    }
    func mentioned(in goal:String) -> Bool {
        let compactGoal = Self.compactKey(goal)
        return cachedAliases.indices.contains { i in
            let alias = cachedAliases[i]
            guard alias.count >= 2 else { return false }
            if goal.localizedCaseInsensitiveContains(alias) { return true }
            let ca = cachedCompactAliases[i]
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
        if explicit {
            while remove(["我的","一下","一个","那个","这个"]) {}
        } else {
            _=remove(["改用","换成","改成","换用","通过","去","在","使用","利用","借助","用","那个","这个"])
        }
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

    /// Resolves the common ASR homophone "计算机" to `com.apple.calculator` ONLY when
    /// arithmetic/calculation cues exist and system-control, OS, or academic markers are absent.
    static func calculatorHomophoneMatch(in goal: String, apps: [Self]) -> Self? {
        let calculators = apps.filter { $0.id.lowercased() == "com.apple.calculator" }
        guard calculators.count == 1, let calc = calculators.first else { return nil }
        let rest = launchText(goal).rest
        guard rest.hasPrefix("计算机") else { return nil }
        let clean = SpokenPrefix.clean(goal).trimmed.lowercased()
        let routingCheckText = (clean.hasPrefix("换成") || clean.hasPrefix("改成")) ? String(clean.dropFirst(2)) : clean
        guard !hasAmbiguousRoutingMarker(routingCheckText) else { return nil }
        let blocked = [
            "重启","关机","关闭计算机","休眠","锁定","科学","专业","网络","组成",
            "设置","系统","桌面","屏幕","内存","存储","硬盘","电量","电池","蓝牙",
            "文件夹","文件","终端","系","学院","教材","课程","视觉","工程"
        ]
        guard !blocked.contains(where: { clean.contains($0) }) else { return nil }

        var after = String(rest.dropFirst("计算机".count)).trimmed
        let suffixes = ["这个应用","这个软件","应用","软件","一下","吧"]
        for _ in 0..<2 {
            if let suf = suffixes.first(where: { after.hasPrefix($0) }) {
                after = String(after.dropFirst(suf.count)).trimmed
            } else { break }
        }
        if !after.isEmpty {
            let startsWithPunct = after.first.map { "，,。；;！!：: ".contains($0) } ?? false
            let startsWithDigit = after.first.map { $0.isASCII && $0.isNumber } ?? false
            let calcPrefixes = [
                "帮","给","替","请","算","计算",
                "里算","里面算","上算","中算",
                "里计算","里面计算","上计算","中计算",
                "里帮","里面帮","上帮","中帮",
                "输入","按"
            ]
            let isCalcNounPrefix = after.hasPrefix("计算机") || after.hasPrefix("计算器")
            let startsWithCalcPrefix = !isCalcNounPrefix && calcPrefixes.contains(where: { after.hasPrefix($0) })
            guard startsWithPunct || startsWithDigit || startsWithCalcPrefix else { return nil }
        }

        var remainder = clean.replacingOccurrences(of: "计算机", with: "")
        let nonMathCompounds = [
            "算了","打算","预算","就算","算法","算力","云计算",
            "删除","清除","移除","解除","排除","除了",
            "添加","加入","加载","加速","加密","追加","参加",
            "增加","减少","减弱","减慢"
        ]
        for compound in nonMathCompounds {
            remainder = remainder.replacingOccurrences(of: compound, with: "")
        }
        let unambiguousMathPhrases = [
            "算一下","算一算","算个","算道","计算一下","计算下","帮我计算","帮我算",
            "乘以","除以","加上","减去","等于","开根","开方","平方","立方","百分比"
        ]
        let numericGatedCues = ["算","计算","加","减","乘","除"]
        let hasNumber = remainder.contains { $0.isASCII && $0.isNumber }
            || remainder.contains { "零〇一二三四五六七八九十百千万亿两".contains($0) }
        let hasDigit = remainder.contains { $0.isASCII && $0.isNumber }
        let hasOperator = remainder.contains { "+-*/×÷=^%＋－＝".contains($0) }
        let hasUnambiguousPhrase = unambiguousMathPhrases.contains { remainder.contains($0) }
        let hasNumericGatedMath = hasNumber && numericGatedCues.contains { remainder.contains($0) }
        guard hasUnambiguousPhrase || hasNumericGatedMath || (hasDigit && hasOperator) else { return nil }
        return calc
    }

    static func requestedStart(_ goal:String, apps:[Self])->Self? {
        let s=launchText(goal).rest
        guard !s.isEmpty else { return nil }
        let matches=apps.flatMap { app in zip(app.cachedAliases, app.cachedLowerAliases).compactMap { (alias, lower) -> (Int,Self)? in
            guard alias.count>1 else { return nil }
            if s.hasPrefix(lower) {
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
        let compactMatches = apps.flatMap { app in app.cachedCompactAliases.compactMap { ca -> (Int, Self)? in
            guard ca.count >= 3, compactRest.hasPrefix(ca) else { return nil }
            return (ca.count, app)
        } }
        if let bestCompact = compactMatches.max(by: { $0.0 < $1.0 }),
           !compactMatches.contains(where: { $0.0 == bestCompact.0 && $0.1.id != bestCompact.1.id }) {
            return bestCompact.1
        }
        return calculatorHomophoneMatch(in: goal, apps: apps)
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
            guard let prep = ["改用","换成","改成","换用","通过","去","在","使用","利用","借助","用"].first(where: { s.hasPrefix($0) }) else { return nil }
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
        let forbiddenObjects = ["文件夹","文件","文档","图片","照片","表格","邮件","消息","聊天","群","好友","联系人","窗口","标签","网页","官网","网站","链接","的","发来","打不开"]
        let aliasLengths = app.cachedLowerAliases.compactMap { lower -> Int? in
            lower.count > 1 && rest.hasPrefix(lower) ? lower.count : nil
        }
        let homophoneLen: Int? = (aliasLengths.isEmpty && app.id.lowercased() == "com.apple.calculator" && rest.hasPrefix("计算机"))
            ? "计算机".count
            : nil
        if let matchedLen = aliasLengths.max() ?? homophoneLen {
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
                                       "播放","点播","点","点击","点开","输入","新建","发","回","转","重","打开","关","退","按","滚",
                                       "算","计算一下","记一下","记下",
                                       "打个","打一","办理","填写","提交","发起","申请",
                                       "写","做","建","填","创","删","改","登"]
                let isCalcVerb = after.hasPrefix("计算") && !after.hasPrefix("计算机") && !after.hasPrefix("计算器")
                let isCalcDigitExpr = app.id.lowercased() == "com.apple.calculator"
                    && (after.first.map { $0.isASCII && $0.isNumber } ?? false)
                let startsWithPunct = after.first.map { "，,。；;！! ".contains($0) } ?? false
                if !startsWithPunct && !isCalcVerb && !isCalcDigitExpr && !validBoundaries.contains(where: { after.hasPrefix($0) }) {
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
    static let cacheTTL: Duration = .seconds(30)

    private struct Snapshot: Sendable {
        let all: [AppTarget]
        let parents: [String: String]
    }

    private(set) var all = [AppTarget]()
    private var parents = [String: String]()
    private(set) var appCatalogDirty = true
    private var lastRefreshedAt: ContinuousClock.Instant?
    private var refreshGeneration: UInt64 = 0
    private var appliedGeneration: UInt64 = 0
    private var backgroundRefreshTask: Task<Void, Never>?
    var onCatalogUpdated: (@MainActor () -> Void)?
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []

    init() {
        let center = NSWorkspace.shared.notificationCenter
        let launchObserver = center.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.markDirty()
            }
        }
        let terminateObserver = center.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.markDirty()
            }
        }
        workspaceObservers = [launchObserver, terminateObserver]
    }

    deinit {
        let center = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            center.removeObserver(observer)
        }
        backgroundRefreshTask?.cancel()
    }

    func markDirty() {
        appCatalogDirty = true
        refreshGeneration &+= 1
    }

    func primaryID(_ id: String) -> String { parents[id] ?? id }
    var names: [String] { all.map(\.name) }

    private var isCacheStale: Bool {
        guard let lastRefreshedAt else { return true }
        return lastRefreshedAt.duration(to: .now) >= Self.cacheTTL
    }

    func refresh(forceSync: Bool = false) {
        if forceSync || all.isEmpty {
            if forceSync {
                backgroundRefreshTask?.cancel()
                backgroundRefreshTask = nil
                refreshGeneration &+= 1
            }
            let gen = refreshGeneration
            let snapshot = Self.scanCatalogSnapshot()
            applySnapshot(snapshot, generation: gen)
            return
        }
        guard appCatalogDirty || isCacheStale else { return }
        mergeRunningApplicationsFast()
        scheduleBackgroundRefresh()
    }

    func refreshAsync() async {
        let startGen = refreshGeneration
        let snapshot = await Task.detached(priority: .utility) {
            Self.scanCatalogSnapshot()
        }.value
        guard !Task.isCancelled else { return }
        if applySnapshot(snapshot, generation: startGen) {
            onCatalogUpdated?()
        }
    }

    @discardableResult
    private func applySnapshot(_ snapshot: Snapshot, generation: UInt64) -> Bool {
        guard generation >= appliedGeneration else { return false }
        appliedGeneration = generation
        parents = snapshot.parents
        all = snapshot.all
        lastRefreshedAt = .now
        appCatalogDirty = (refreshGeneration != generation)
        return true
    }

    /// Sub-millisecond MainActor patch folding in any newly launched regular app before the
    /// off-MainActor full directory scan finishes, preventing stale-miss on newly opened apps.
    private func mergeRunningApplicationsFast() {
        var existingIDs = Set(all.map(\.id))
        var appended = false
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, !AppTarget.blocked(id),
                  !existingIDs.contains(id), parents[id] == nil,
                  let name = app.localizedName, !name.isEmpty,
                  let path = app.bundleURL, path.isFileURL, path.pathExtension == "app" else {
                continue
            }
            let bundle = Bundle(url: path)
            let localized = ["CFBundleName", "CFBundleDisplayName"].flatMap { key in
                [bundle?.object(forInfoDictionaryKey: key) as? String, bundle?.infoDictionary?[key] as? String]
            }.compactMap { $0 }.filter { !$0.isEmpty && $0.count <= 80 }
            let extras = Set(localized).subtracting([name, path.deletingPathExtension().lastPathComponent])
            let target = AppTarget(
                id: id,
                name: name,
                path: path,
                defaultBrowser: false,
                defaultMail: false,
                localNames: extras.sorted(),
                handlesWeb: false,
                handlesMail: false,
                capabilities: AppCapabilities(info: bundle?.infoDictionary ?? [:])
            )
            all.append(target)
            existingIDs.insert(id)
            appended = true
        }
        if appended {
            all.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    private func scheduleBackgroundRefresh() {
        guard backgroundRefreshTask == nil else { return }
        let startGen = refreshGeneration
        backgroundRefreshTask = Task { @MainActor [weak self] in
            let snapshot = await Task.detached(priority: .utility) {
                Self.scanCatalogSnapshot()
            }.value
            guard let self, !Task.isCancelled else { return }
            self.backgroundRefreshTask = nil
            if self.applySnapshot(snapshot, generation: startGen) {
                self.onCatalogUpdated?()
            }
            if self.appCatalogDirty {
                self.scheduleBackgroundRefresh()
            }
        }
    }

    private nonisolated static func scanCatalogSnapshot() -> Snapshot {
        let workspace = NSWorkspace.shared
        // Launch Services resolves the user's chosen browser locally. The
        // placeholder is never opened and does not perform a network request.
        let browser = workspace.urlForApplication(toOpen: URL(string: "https://example.invalid/")!)
        let webPaths = Set(workspace.urlsForApplications(toOpen: URL(string: "https://example.invalid/")!).map(\.standardizedFileURL))
        let browserID = browser.flatMap { Bundle(url: $0)?.bundleIdentifier }
        let mailApp = workspace.urlForApplication(toOpen: URL(string: "mailto:example@example.invalid")!)
        let mailPaths = Set(workspace.urlsForApplications(toOpen: URL(string: "mailto:example@example.invalid")!).map(\.standardizedFileURL))
        let mailID = mailApp.flatMap { Bundle(url: $0)?.bundleIdentifier }
        var targets = [String: AppTarget]()
        func add(id: String?, name: String?, path: URL?) {
            guard let id, !AppTarget.blocked(id), let name, !name.isEmpty, let path, path.isFileURL,
                  path.pathExtension == "app", targets[id] == nil else { return }
            let bundle = Bundle(url: path)
            let localized = ["CFBundleName", "CFBundleDisplayName"].flatMap { key in
                [bundle?.object(forInfoDictionaryKey: key) as? String, bundle?.infoDictionary?[key] as? String]
            }.compactMap { $0 }.filter { !$0.isEmpty && $0.count <= 80 }
            let extras = Set(localized).subtracting([name, path.deletingPathExtension().lastPathComponent])
            let stdPath = path.standardizedFileURL
            targets[id] = AppTarget(
                id: id,
                name: name,
                path: path,
                defaultBrowser: id == browserID,
                defaultMail: id == mailID,
                localNames: extras.sorted(),
                handlesWeb: webPaths.contains(stdPath),
                handlesMail: mailPaths.contains(stdPath),
                capabilities: AppCapabilities(info: bundle?.infoDictionary ?? [:])
            )
        }
        for app in workspace.runningApplications where app.activationPolicy == .regular {
            add(id: app.bundleIdentifier, name: app.localizedName, path: app.bundleURL)
        }
        let fm = FileManager()
        if let browser {
            add(id: browserID, name: fm.displayName(atPath: browser.path).replacingOccurrences(of: ".app", with: ""), path: browser)
        }
        let roots = [
            "/Applications",
            "/System/Applications",
            "/Applications/Utilities",
            "/System/Applications/Utilities",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]
        for root in roots {
            let entries = (try? fm.contentsOfDirectory(
                at: URL(fileURLWithPath: root),
                includingPropertiesForKeys: [.localizedNameKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for url in entries where url.pathExtension == "app" {
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                      !AppTarget.blocked(id), targets[id] == nil,
                      bundle.object(forInfoDictionaryKey: "LSUIElement") as? Bool != true,
                      bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { continue }
                var name = fm.displayName(atPath: url.path)
                if name.lowercased().hasSuffix(".app") { name = String(name.dropLast(4)) }
                add(id: id, name: name, path: url)
            }
        }
        let installed = Array(targets.values)
        var scannedParents = [String: String]()
        for target in installed where target.path.path.contains(".app/Contents/") {
            scannedParents[target.id] = AppTarget.enclosingID(of: target, in: installed)
        }
        let sortedAll = installed
            .filter { scannedParents[$0.id] == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return Snapshot(all: sortedAll, parents: scannedParents)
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
    private static func isCanonicalInstance(
        _ app: NSRunningApplication,
        of target: AppTarget,
        targetResolvedURL: URL,
        targetResolvedPath: String
    ) -> Bool {
        guard !app.isTerminated,
              app.activationPolicy == .regular,
              !AppTarget.blocked(target.id) else {
            return false
        }
        if let bid = app.bundleIdentifier, bid != target.id {
            return false
        }
        if let appURL = app.bundleURL?.standardizedFileURL.resolvingSymlinksInPath() {
            return appURL == targetResolvedURL
        }
        if let execPath = app.executableURL?.standardizedFileURL.resolvingSymlinksInPath().path {
            return execPath.hasPrefix(targetResolvedPath + "/Contents/")
        }
        return false
    }

    private static func isTargetOrEnclosedHelper(
        _ app: NSRunningApplication,
        of target: AppTarget,
        targetResolvedURL: URL,
        targetResolvedPath: String
    ) -> Bool {
        guard !AppTarget.blocked(target.id) else { return false }
        if let bid = app.bundleIdentifier, AppTarget.blocked(bid) {
            return false
        }
        guard let resolvedURL = (app.bundleURL ?? app.executableURL)?.standardizedFileURL.resolvingSymlinksInPath() else {
            return false
        }
        return resolvedURL == targetResolvedURL || resolvedURL.path.hasPrefix(targetResolvedPath + "/Contents/")
    }

    private static func liveInstances(
        for target: AppTarget,
        in workspace: NSWorkspace,
        targetResolvedURL: URL,
        targetResolvedPath: String
    ) -> [NSRunningApplication] {
        let frontPID = workspace.frontmostApplication?.processIdentifier
        var result = workspace.runningApplications.filter {
            isCanonicalInstance(
                $0,
                of: target,
                targetResolvedURL: targetResolvedURL,
                targetResolvedPath: targetResolvedPath
            )
        }
        if let frontPID, let idx = result.firstIndex(where: { $0.processIdentifier == frontPID }), idx > 0 {
            let front = result.remove(at: idx)
            result.insert(front, at: 0)
        }
        return result
    }

    private static func canCommitActivationSideEffect() -> Bool {
        guard !Task.isCancelled else { return false }
        guard LiveDispatchGate.current != nil else { return true }
        return LiveDispatchGate.mayCommit
    }

    private static func waitUntilActivationMayCommit(maxMs: Int = 600) async throws -> Bool {
        try Task.checkCancellation()
        try await LiveDispatchGate.beforeInput()
        if canCommitActivationSideEffect() {
            return true
        }
        let clock = ContinuousClock()
        let deadline = clock.now + .milliseconds(max(0, maxMs))
        while clock.now < deadline {
            try Task.checkCancellation()
            let remaining = clock.now.duration(to: deadline)
            guard remaining > .zero else { break }
            try await Task.sleep(for: min(.milliseconds(15), remaining))
            try Task.checkCancellation()
            try await LiveDispatchGate.beforeInput()
            if canCommitActivationSideEffect() {
                return true
            }
        }
        return canCommitActivationSideEffect()
    }

    func activate(_ target: AppTarget) async throws -> pid_t {
        try Task.checkCancellation()
        guard !AppTarget.blocked(target.id), all.contains(target),
              Bundle(url: target.path)?.bundleIdentifier == target.id else {
            throw DiveError("该应用不在可操作列表内。")
        }
        let workspace = NSWorkspace.shared
        let ownPID = getpid()
        let targetResolvedURL = target.path.standardizedFileURL.resolvingSymlinksInPath()
        let targetResolvedPath = targetResolvedURL.path
        let focusAbortedError = DiveError("切换「\(target.name)」期间焦点已切到其他应用，已停止抢占焦点。")
        if let front = workspace.frontmostApplication,
           Self.isCanonicalInstance(
               front,
               of: target,
               targetResolvedURL: targetResolvedURL,
               targetResolvedPath: targetResolvedPath
           ),
           !front.isHidden,
           DesktopCapture.window(for: front.processIdentifier) != nil {
            return front.processIdentifier
        }
        var baselineFrontPID = workspace.frontmostApplication?.processIdentifier
        if baselineFrontPID == nil || baselineFrontPID == ownPID {
            baselineFrontPID = DesktopCapture.topNonSelfWindowPID(excluding: ownPID)
        }
        var sawTargetFrontmost = false
        func checkManualThirdAppSwitch(_ front: NSRunningApplication?) throws {
            guard let front else { return }
            if Self.isTargetOrEnclosedHelper(
                front,
                of: target,
                targetResolvedURL: targetResolvedURL,
                targetResolvedPath: targetResolvedPath
            ) {
                sawTargetFrontmost = true
                return
            }
            guard front.processIdentifier != ownPID else { return }
            if baselineFrontPID == nil && !sawTargetFrontmost {
                baselineFrontPID = front.processIdentifier
                return
            }
            if front.processIdentifier != baselineFrontPID {
                throw focusAbortedError
            }
        }
        // Activate an already-running regular instance directly first so single-instance
        // frameworks (e.g. Tauri, Electron, Flutter) do not spawn a transient second PID.
        let instances = Self.liveInstances(
            for: target,
            in: workspace,
            targetResolvedURL: targetResolvedURL,
            targetResolvedPath: targetResolvedPath
        )
        let ultraFast = SpeedProfile.current == .ultraFast
        let existingHit = DesktopCapture.window(
            forAny: instances.map(\.processIdentifier),
            preferredPID: workspace.frontmostApplication?.processIdentifier
        )
        let existing = existingHit.flatMap { hit in
            instances.first(where: { $0.processIdentifier == hit.pid })
        } ?? instances.first(where: { $0.isHidden })
        if let existing {
            guard try await Self.waitUntilActivationMayCommit() else {
                throw DiveError("当前操作已暂停或被接管，未继续切换「\(target.name)」。")
            }
            try checkManualThirdAppSwitch(workspace.frontmostApplication)
            existing.unhide()
            _ = existing.activate(options: [.activateAllWindows])
            for _ in 0..<24 {
                try Task.checkCancellation()
                if let front = workspace.frontmostApplication {
                    if Self.isCanonicalInstance(
                        front,
                        of: target,
                        targetResolvedURL: targetResolvedURL,
                        targetResolvedPath: targetResolvedPath
                    ) {
                        sawTargetFrontmost = true
                        let live = Self.liveInstances(
                            for: target,
                            in: workspace,
                            targetResolvedURL: targetResolvedURL,
                            targetResolvedPath: targetResolvedPath
                        )
                        if let found = DesktopCapture.window(
                            forAny: live.map(\.processIdentifier),
                            preferredPID: front.processIdentifier
                        ), found.pid == front.processIdentifier {
                            if ultraFast {
                                return found.pid
                            }
                            try await Task.sleep(for: .milliseconds(40))
                            if let postFront = workspace.frontmostApplication,
                               Self.isCanonicalInstance(
                                   postFront,
                                   of: target,
                                   targetResolvedURL: targetResolvedURL,
                                   targetResolvedPath: targetResolvedPath
                               ) {
                                let postLive = Self.liveInstances(
                                    for: target,
                                    in: workspace,
                                    targetResolvedURL: targetResolvedURL,
                                    targetResolvedPath: targetResolvedPath
                                )
                                if let postFound = DesktopCapture.window(
                                    forAny: postLive.map(\.processIdentifier),
                                    preferredPID: postFront.processIdentifier
                                ), postFound.pid == postFront.processIdentifier {
                                    return postFound.pid
                                }
                            }
                        }
                    } else {
                        try checkManualThirdAppSwitch(front)
                    }
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.addsToRecentItems = false
        configuration.createsNewApplicationInstance = false
        guard try await Self.waitUntilActivationMayCommit() else {
            throw DiveError("当前操作已暂停或被接管，未继续切换「\(target.name)」。")
        }
        try checkManualThirdAppSwitch(workspace.frontmostApplication)
        let launched = try await workspace.openApplication(at: target.path, configuration: configuration)
        guard launched.bundleIdentifier == target.id else {
            throw DiveError("启动的应用与所选应用不一致。")
        }
        let clock = ContinuousClock()
        let start = clock.now
        var deadline = start + .seconds(10)
        var extendedDeadline = false
        let knownPIDs = Set(instances.map(\.processIdentifier))
        var backgroundRaiseAttempts = 0
        var lastBackgroundRaiseAt: ContinuousClock.Instant?
        var unminimizedPIDs = Set<pid_t>()
        var didSecondReopen = false
        var didWebBlank = false

        while clock.now < deadline {
            try Task.checkCancellation()
            let now = clock.now
            let elapsed = start.duration(to: now)
            let sleepMs: Int
            if elapsed < .milliseconds(1500) {
                sleepMs = 15
            } else if elapsed < .milliseconds(4000) {
                sleepMs = 30
            } else {
                sleepMs = 50
            }

            let live = Self.liveInstances(
                for: target,
                in: workspace,
                targetResolvedURL: targetResolvedURL,
                targetResolvedPath: targetResolvedPath
            )
            if !extendedDeadline,
               live.contains(where: { !knownPIDs.contains($0.processIdentifier) || !$0.isFinishedLaunching }) {
                extendedDeadline = true
                deadline = start + .seconds(12)
            }
            let front = workspace.frontmostApplication
            try checkManualThirdAppSwitch(front)
            let found = DesktopCapture.window(
                forAny: live.map(\.processIdentifier),
                preferredPID: front?.processIdentifier
            )
            if let found {
                if front?.processIdentifier == found.pid {
                    if ultraFast {
                        return found.pid
                    }
                    try await Task.sleep(for: .milliseconds(65))
                    if workspace.frontmostApplication?.processIdentifier == found.pid,
                       DesktopCapture.window(for: found.pid) != nil {
                        return found.pid
                    }
                    continue
                }
                if backgroundRaiseAttempts < 2,
                   lastBackgroundRaiseAt == nil || lastBackgroundRaiseAt!.duration(to: now) >= .milliseconds(350) {
                    try Task.checkCancellation()
                    try await LiveDispatchGate.beforeInput()
                    guard Self.canCommitActivationSideEffect() else {
                        guard clock.now < deadline else { break }
                        try await Task.sleep(for: .milliseconds(sleepMs))
                        continue
                    }
                    if let postFront = workspace.frontmostApplication {
                        if postFront.processIdentifier == found.pid {
                            continue
                        }
                        try checkManualThirdAppSwitch(postFront)
                    }
                    backgroundRaiseAttempts += 1
                    lastBackgroundRaiseAt = clock.now
                    if backgroundRaiseAttempts == 1 {
                        if let targetApp = live.first(where: { $0.processIdentifier == found.pid }) {
                            targetApp.unhide()
                            _ = targetApp.activate(options: [.activateAllWindows])
                        }
                    } else {
                        let pidToRaise = found.pid
                        let raiseTask = Task.detached(priority: .userInitiated) {
                            AXInspector().raiseAndFocusApp(pid: pidToRaise)
                        }
                        _ = await withTaskCancellationHandler {
                            await raiseTask.value
                        } onCancel: {
                            raiseTask.cancel()
                        }
                        try Task.checkCancellation()
                        if workspace.frontmostApplication?.processIdentifier != pidToRaise {
                            try checkManualThirdAppSwitch(workspace.frontmostApplication)
                            try await LiveDispatchGate.beforeInput()
                            if Self.canCommitActivationSideEffect() {
                                try checkManualThirdAppSwitch(workspace.frontmostApplication)
                                _ = try? await workspace.openApplication(at: target.path, configuration: configuration)
                            }
                        }
                    }
                }
            } else {
                if elapsed >= .milliseconds(350),
                   let unminPID = live.first(where: { $0.isFinishedLaunching && !unminimizedPIDs.contains($0.processIdentifier) })?.processIdentifier {
                    try Task.checkCancellation()
                    try await LiveDispatchGate.beforeInput()
                    guard Self.canCommitActivationSideEffect() else {
                        guard clock.now < deadline else { break }
                        try await Task.sleep(for: .milliseconds(sleepMs))
                        continue
                    }
                    try checkManualThirdAppSwitch(workspace.frontmostApplication)
                    unminimizedPIDs.insert(unminPID)
                    let unminTask = Task.detached(priority: .userInitiated) {
                        AXInspector().unminimizeFirstWindowIfNeeded(pid: unminPID)
                    }
                    _ = await withTaskCancellationHandler {
                        await unminTask.value
                    } onCancel: {
                        unminTask.cancel()
                    }
                }
                if target.webCapable, !didWebBlank, elapsed >= .milliseconds(900),
                   let f = workspace.frontmostApplication,
                   Self.isCanonicalInstance(
                       f,
                       of: target,
                       targetResolvedURL: targetResolvedURL,
                       targetResolvedPath: targetResolvedPath
                   ),
                   let blank = URL(string: "about:blank") {
                    try Task.checkCancellation()
                    try await LiveDispatchGate.beforeInput()
                    guard Self.canCommitActivationSideEffect() else {
                        guard clock.now < deadline else { break }
                        try await Task.sleep(for: .milliseconds(sleepMs))
                        continue
                    }
                    try checkManualThirdAppSwitch(workspace.frontmostApplication)
                    let latestLive = Self.liveInstances(
                        for: target,
                        in: workspace,
                        targetResolvedURL: targetResolvedURL,
                        targetResolvedPath: targetResolvedPath
                    )
                    if let postFront = workspace.frontmostApplication,
                       Self.isCanonicalInstance(
                           postFront,
                           of: target,
                           targetResolvedURL: targetResolvedURL,
                           targetResolvedPath: targetResolvedPath
                       ),
                       DesktopCapture.window(
                           forAny: latestLive.map(\.processIdentifier),
                           preferredPID: postFront.processIdentifier
                       ) == nil {
                        didWebBlank = true
                        _ = try? await workspace.open([blank], withApplicationAt: target.path, configuration: configuration)
                    }
                }
                if !didSecondReopen, elapsed >= .milliseconds(1200),
                   live.contains(where: { $0.isFinishedLaunching }) {
                    try Task.checkCancellation()
                    try await LiveDispatchGate.beforeInput()
                    guard Self.canCommitActivationSideEffect() else {
                        guard clock.now < deadline else { break }
                        try await Task.sleep(for: .milliseconds(sleepMs))
                        continue
                    }
                    try checkManualThirdAppSwitch(workspace.frontmostApplication)
                    let latestLive = Self.liveInstances(
                        for: target,
                        in: workspace,
                        targetResolvedURL: targetResolvedURL,
                        targetResolvedPath: targetResolvedPath
                    )
                    if latestLive.contains(where: { $0.isFinishedLaunching }),
                       DesktopCapture.window(
                           forAny: latestLive.map(\.processIdentifier),
                           preferredPID: workspace.frontmostApplication?.processIdentifier
                       ) == nil {
                        didSecondReopen = true
                        _ = try? await workspace.openApplication(at: target.path, configuration: configuration)
                    }
                }
            }

            guard clock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(sleepMs))
        }

        try Task.checkCancellation()
        throw ActivationWindowMissingError(
            target: target,
            isRunningInBackground: !Self.liveInstances(
                for: target,
                in: workspace,
                targetResolvedURL: targetResolvedURL,
                targetResolvedPath: targetResolvedPath
            ).isEmpty
        )
    }
}

struct ActivationWindowMissingError: LocalizedError, Equatable, Sendable {
    let target: AppTarget
    let isRunningInBackground: Bool

    var errorDescription: String? {
        if isRunningInBackground {
            return "「\(target.name)」已在后台运行但当前没有可见窗口（可能已最小化、在其他桌面或收在菜单栏），请先切出或展开它的窗口后再说「打开了」或「继续」。"
        }
        return "没有找到「\(target.name)」的前台窗口，请先打开一个可见窗口再继续。"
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

/// Lock-protected registry of in-process AirCue window numbers currently set
/// to pass mouse events through, avoiding any actor hop during hit-testing.
enum PassThroughWindowRegistry {
    private final class Storage: @unchecked Sendable {
        private let lock = NSLock()
        private var numbers = Set<Int>()

        func set(_ windowNumber: Int, passThrough: Bool) {
            guard windowNumber > 0 else { return }
            lock.withLock {
                if passThrough {
                    numbers.insert(windowNumber)
                } else {
                    numbers.remove(windowNumber)
                }
            }
        }

        func contains(_ windowNumber: Int) -> Bool {
            guard windowNumber > 0 else { return false }
            return lock.withLock { numbers.contains(windowNumber) }
        }
    }

    private static let storage = Storage()

    static func set(_ windowNumber: Int, passThrough: Bool) {
        storage.set(windowNumber, passThrough: passThrough)
    }

    static func contains(_ windowNumber: Int) -> Bool {
        storage.contains(windowNumber)
    }
}

struct DesktopCapture: Sendable {
    let replyBackdrop: ReplyBackdrop?
    init(replyBackdrop: ReplyBackdrop? = nil) { self.replyBackdrop = replyBackdrop }
    let inspector=AXInspector()
    let frameSlot=FrameSlot()
    private final class RingControlBox: @unchecked Sendable {
        private let lock = NSLock()
        private var generation: UInt64 = 0
        private var desiredHz: Double = 0

        func begin(hz: Double) -> UInt64 {
            lock.withLock {
                generation &+= 1
                desiredHz = hz
                return generation
            }
        }

        func isCurrent(_ token: UInt64) -> Bool {
            lock.withLock { generation == token }
        }

        var currentDesiredHz: Double {
            lock.withLock { desiredHz }
        }
    }

    private let frameRing = DisplayFrameRing()
    private let ringControl = RingControlBox()
    private let backdropRateLimiter = BackdropRateLimiter()

    private static func isCaptureRingSurfaceSafe() -> Bool {
        guard CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return false
        }
        if let frontApp = NSWorkspace.shared.frontmostApplication {
            if frontApp.processIdentifier == getpid() {
                return false
            }
            let bundle = frontApp.bundleIdentifier ?? ""
            if AppTarget.blocked(bundle)
                || (TurboPrivacyPolicy.isPrivacyEnforced
                    && (EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                        || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle))) {
                return false
            }
        }
        return true
    }

    func setCaptureRingRate(hz: Double) async {
        let normalized = (hz.isFinite && hz > 0) ? hz : 0
        let token = ringControl.begin(hz: normalized)
        if normalized <= 0 {
            await frameRing.setRate(hz: 0)
            return
        }
        guard Self.isCaptureRingSurfaceSafe() else {
            _ = ringControl.begin(hz: 0)
            await frameRing.setRate(hz: 0)
            return
        }
        if frameRing.isRunning {
            await frameRing.setRate(hz: normalized)
            if !ringControl.isCurrent(token) && ringControl.currentDesiredHz <= 0 {
                frameRing.stop()
            }
            return
        }
        guard let (available, ownApps) = try? await fetchShareableContent(
            onScreenWindowsOnly: false,
            retryOnEmptyDisplays: false
        ), !available.displays.isEmpty, !ownApps.isEmpty else {
            return
        }
        guard ringControl.isCurrent(token), !Task.isCancelled, Self.isCaptureRingSurfaceSafe() else {
            if ringControl.currentDesiredHz <= 0 {
                frameRing.stop()
            }
            return
        }
        let refPoint = CGEvent(source: nil)?.location ?? CGDisplayBounds(CGMainDisplayID()).center
        guard let display = available.displays.first(where: { $0.frame.contains(refPoint) })
            ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? available.displays.first else {
            return
        }
        let size = Self.dimensions(display.frame, limit: 1568)
        try? await frameRing.ensureActive(
            display: display,
            ownApps: ownApps,
            size: size,
            hz: normalized
        )
        if !ringControl.isCurrent(token) && ringControl.currentDesiredHz <= 0 {
            frameRing.stop()
        }
    }

    func purgeCaptureRing() {
        frameRing.purge()
    }

    func stopCaptureRing() {
        _ = ringControl.begin(hz: 0)
        frameRing.stop()
    }

    private static func cropWindow(
        from displayImage: CGImage,
        displayBounds: CGRect,
        windowBounds: CGRect
    ) -> (image: CGImage, bounds: CGRect)? {
        guard displayImage.width > 0, displayImage.height > 0,
              displayBounds.width > 0, displayBounds.height > 0 else { return nil }
        let clipped = windowBounds.intersection(displayBounds)
        guard !clipped.isNull, !clipped.isEmpty,
              clipped.width >= 32, clipped.height >= 32 else { return nil }
        let scaleX = CGFloat(displayImage.width) / displayBounds.width
        let scaleY = CGFloat(displayImage.height) / displayBounds.height
        let pxX = max(0, Int(((clipped.minX - displayBounds.minX) * scaleX).rounded(.down)))
        let pxY = max(0, Int(((clipped.minY - displayBounds.minY) * scaleY).rounded(.down)))
        let pxW = min(displayImage.width - pxX, max(2, Int((clipped.width * scaleX).rounded())))
        let pxH = min(displayImage.height - pxY, max(2, Int((clipped.height * scaleY).rounded())))
        guard pxW >= 16, pxH >= 16,
              let cropped = displayImage.cropping(to: CGRect(x: pxX, y: pxY, width: pxW, height: pxH)) else {
            return nil
        }
        return (cropped, clipped)
    }

    private func pullHotRingFrame(
        displayID: CGDirectDisplayID,
        displayBounds: CGRect,
        targetSize: (width: Int, height: Int),
        notBeforeNs: UInt64 = 0,
        minResolutionFraction: CGFloat = 0.9
    ) -> (image: CGImage, luma320x200: [UInt8], capturedNs: UInt64, bounds: CGRect)? {
        guard SpeedProfile.current == .ultraFast,
              frameRing.isRunning,
              Self.isCaptureRingSurfaceSafe(),
              displayBounds.width > 0, displayBounds.height > 0,
              let pulled = frameRing.pullLatestWithBounds(
                  displayID: displayID,
                  notBeforeNs: notBeforeNs,
                  maxAgeNs: 180_000_000
              ),
              pulled.bounds.close(to: displayBounds, tolerance: 1.0),
              WindowFrames.hasContent(luma320x200: pulled.luma320x200),
              pulled.image.width > 0, pulled.image.height > 0 else {
            return nil
        }
        let minW = Int((CGFloat(targetSize.width) * minResolutionFraction).rounded(.down))
        let minH = Int((CGFloat(targetSize.height) * minResolutionFraction).rounded(.down))
        guard pulled.image.width >= max(2, minW), pulled.image.height >= max(2, minH) else {
            return nil
        }
        let dispAR = Double(displayBounds.width) / Double(displayBounds.height)
        let imgAR = Double(pulled.image.width) / Double(pulled.image.height)
        guard abs(imgAR / dispAR - 1.0) <= 0.02 else {
            return nil
        }
        return pulled
    }

    private func waitForHotRingFrame(
        displayID: CGDirectDisplayID,
        displayBounds: CGRect,
        targetSize: (width: Int, height: Int),
        notBeforeNs: UInt64,
        maxWaitMs: Int = 38
    ) async throws -> (image: CGImage, luma320x200: [UInt8], capturedNs: UInt64, bounds: CGRect)? {
        let minW = max(2, Int((CGFloat(targetSize.width) * 0.9).rounded(.down)))
        let minH = max(2, Int((CGFloat(targetSize.height) * 0.9).rounded(.down)))
        guard notBeforeNs > 0,
              SpeedProfile.current == .ultraFast,
              frameRing.isRunning,
              maxWaitMs > 0,
              frameRing.canServe(displayID: displayID, bounds: displayBounds, minWidth: minW, minHeight: minH) else {
            return nil
        }
        let deadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(maxWaitMs) * 1_000_000
        while true {
            try Task.checkCancellation()
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                  !AudioInputGuard.shared.isScreenLocked,
                  Self.isCaptureRingSurfaceSafe(),
                  frameRing.isRunning,
                  frameRing.canServe(displayID: displayID, bounds: displayBounds, minWidth: minW, minHeight: minH) else {
                return nil
            }
            if let hot = pullHotRingFrame(
                displayID: displayID,
                displayBounds: displayBounds,
                targetSize: targetSize,
                notBeforeNs: notBeforeNs
            ) {
                return hot
            }
            let nowNs = DispatchTime.now().uptimeNanoseconds
            if nowNs >= deadlineNs {
                return nil
            }
            let remainingMs = max(1, min(5, Int((deadlineNs - nowNs + 999_999) / 1_000_000)))
            try await Task.sleep(for: .milliseconds(remainingMs))
        }
    }

    private final class BackdropRateLimiter: @unchecked Sendable {
        private let lock = NSLock()
        private var lastSampleByDisplay = [CGDirectDisplayID: UInt64]()
        private static let minIntervalNs: UInt64 = 250_000_000

        func shouldSample(displayID: CGDirectDisplayID, force: Bool, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
            lock.withLock {
                if !force, let prev = lastSampleByDisplay[displayID], now >= prev, now - prev < Self.minIntervalNs {
                    return false
                }
                lastSampleByDisplay[displayID] = now
                return true
            }
        }

        func stamp(displayID: CGDirectDisplayID, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
            lock.withLock {
                lastSampleByDisplay[displayID] = now
            }
        }
    }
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
    static func visualSettings(
        _ prefs: Preferences,
        overrideLimit: Int? = nil,
        overrideQuality: CGFloat? = nil
    ) -> (limit: Int, quality: Double) {
        let isGPTLive = LiveModelRouting.isOpenAILive(prefs)
            || (prefs.usesWebRTCVoiceSession && (
                LiveModelRouting.isOpenAILive(baseURL: prefs.effectiveWebRTCEndpoint, model: prefs.effectiveWebRTCModel)
                || (prefs.effectiveWebRTCOverride.map { LiveModelRouting.isOpenAILive(baseURL: $0, model: prefs.effectiveWebRTCModel) } ?? false)
            ))
        let detailed = !isGPTLive && !prefs.strict && (prefs.apiProtocol.isRealtimeProtocol || prefs.usesWebRTCVoiceSession)
        let ultraFastFloor = SpeedProfile.current == .ultraFast
        let baseLimit = max((detailed || ultraFastFloor) ? 1568 : 0, prefs.pace.imageLimit)
        let baseQuality = max(detailed ? 0.82 : (ultraFastFloor ? 0.78 : 0), prefs.pace.jpegQuality)
        let finalLimit = overrideLimit.map { max(2, $0) } ?? baseLimit
        let finalQuality = overrideQuality.map { min(1.0, max(0.1, Double($0))) } ?? baseQuality
        return (finalLimit, finalQuality)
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
    static func topNonSelfWindowPID(excluding selfPID: pid_t) -> pid_t? {
        topWindow(in: windows(), owner: nil, excluding: selfPID)?.pid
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
    static func window(forAny pids: [pid_t], preferredPID: pid_t? = nil) -> (pid: pid_t, window: Window)? {
        let pidSet = Set(pids.filter { $0 > 0 })
        guard !pidSet.isEmpty else { return nil }
        var stacks = [pid_t: [Window]]()
        var orderedPIDs = [pid_t]()
        for info in windows() {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                  pidSet.contains(pid),
                  let window = normalWindow(info) else { continue }
            if stacks[pid] == nil {
                orderedPIDs.append(pid)
            }
            stacks[pid, default: []].append(window)
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        func pick(for pid: pid_t) -> (pid: pid_t, window: Window)? {
            guard let stack = stacks[pid], !stack.isEmpty else { return nil }
            guard stack.count > 1 else { return (pid, stack[0]) }
            let focused = (frontPID == pid) ? AXInspector().focusedWindowBounds(pid: pid) : nil
            guard let selected = selectWindow(stack, focused: focused) else { return nil }
            return (pid, selected)
        }
        if let preferredPID, pidSet.contains(preferredPID), let hit = pick(for: preferredPID) {
            return hit
        }
        for pid in orderedPIDs where pid != preferredPID {
            if let hit = pick(for: pid) {
                return hit
            }
        }
        return nil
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
        let pt = appKitPoint(point)
        var below = 0
        for _ in 0..<12 {
            let hit = NSWindow.windowNumber(at: pt, belowWindowWithWindowNumber: below)
            if hit > 0 && hit == below { return 0 }
            guard hit > 0, PassThroughWindowRegistry.contains(hit) else { return hit }
            below = hit
        }
        return 0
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
        guard frame.isDesktop, frame.windowID != 0, frame.pid > 0 else { return }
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
            if frame.isIsolatedUnderlay && hitPID == ownPID {
                throw PointerObstruction(expected: frame.windowID, recipient: hit)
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

    private static func verifyUnderlayExternalPointPrivacy(
        at point: CGPoint,
        expectedWindowID: CGWindowID
    ) throws {
        let hit = recipient(at: point)
        let resolvedInfo: [String: Any]
        let resolvedWid: Int
        if hit > 0,
           let wid = CGWindowID(exactly: hit),
           let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, wid) as? [[String: Any]],
           let info = rows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == wid }) {
            resolvedInfo = info
            resolvedWid = hit
        } else if let topRow = windows().first(where: { row in
            guard let w = normalWindow(row), w.bounds.contains(point) else { return false }
            let rowID = Int(row[kCGWindowNumber as String] as? CGWindowID ?? 0)
            return rowID > 0 && !PassThroughWindowRegistry.contains(rowID)
        }) {
            resolvedInfo = topRow
            resolvedWid = Int(topRow[kCGWindowNumber as String] as? CGWindowID ?? 0)
        } else {
            return
        }

        let hitPID = resolvedInfo[kCGWindowOwnerPID as String] as? pid_t ?? 0
        if hitPID == getpid() {
            throw PointerObstruction(expected: expectedWindowID, recipient: resolvedWid)
        }
        let bundle = (hitPID > 0 ? NSRunningApplication(processIdentifier: hitPID)?.bundleIdentifier : nil) ?? ""
        if !bundle.isEmpty && AppTarget.blocked(bundle) {
            throw DiveError("目标位置受隐私保护，无法继续。")
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            if (resolvedInfo[kCGWindowSharingState as String] as? Int) == 0 {
                throw DiveError("目标位置受隐私保护，无法继续。")
            }
            let ownerName = (resolvedInfo[kCGWindowOwnerName as String] as? String ?? "").trimmed
            let windowTitle = (resolvedInfo[kCGWindowName as String] as? String ?? "").trimmed
            let blockedByBundle = !bundle.isEmpty && (
                EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle)
            )
            let blockedByOwner = !ownerName.isEmpty && (
                EpisodicFrameArchive.isProtectedVaultBundle(ownerName)
                || PrivacySurfacePolicy.isProtectedSystemAuthBundle(ownerName)
                || ownerName.lowercased().contains("securityagent")
                || ownerName.lowercased().contains("coreauthui")
            )
            let blockedByTitle = !windowTitle.isEmpty && (
                PrivacySurfacePolicy.isSensitiveTitle(windowTitle, bundle: bundle)
                || PrivacySurfacePolicy.isPrivateBrowserWindow(bundle: bundle, title: windowTitle)
            )
            if blockedByBundle || blockedByOwner || blockedByTitle {
                throw DiveError("目标位置受隐私保护，无法继续。")
            }
        }
    }

    static func ensure(_ frame:Observation,point:CGPoint?=nil) throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted(),CGPreflightScreenCaptureAccess() else { throw DiveError("请在「权限」开启屏幕录制和辅助功能。") }
        if frame.isIsolatedUnderlay {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { throw DiveError("安全输入已开启，无法继续。") }
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            guard front == getpid() || front == frame.pid,
                  let top = topWindow(in:windows(), owner:nil, excluding:getpid()),
                  (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared),
                  top.pid == frame.pid, top.window.id == frame.windowID,
                  top.window.bounds.close(to:frame.effectiveWindowBounds, tolerance:0.5)
            else { throw DiveError("开麦时的目标窗口已改变，已停止使用原画面。") }
            if !frame.isDesktop {
                guard frame.bounds.close(to: frame.effectiveWindowBounds, tolerance: 0.5) else {
                    throw WindowTransition.changing
                }
            }
            if let point {
                if !frame.isDesktop {
                    guard frame.bounds.contains(point), frame.effectiveWindowBounds.contains(point) else {
                        throw DiveError("目标位置已超出当前窗口。")
                    }
                    let hit = recipient(at: point)
                    guard hit == Int(frame.windowID) else {
                        throw PointerObstruction(expected: frame.windowID, recipient: hit)
                    }
                } else {
                    guard frame.bounds.contains(point) else {
                        throw DiveError("目标位置已超出当前桌面范围。")
                    }
                    try verifyDesktopTargetOwnership(frame, point: point)
                    if !frame.effectiveWindowBounds.contains(point) {
                        try Self.verifyUnderlayExternalPointPrivacy(at: point, expectedWindowID: frame.windowID)
                    }
                }
            }
            return
        }
        if frame.isDesktop {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { throw DiveError("安全输入已开启，无法继续。") }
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

    private final class BackdropShareableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (content: SCShareableContent, ownApps: [SCRunningApplication], expires: ContinuousClock.Instant)?

        func get(matching point: CGPoint) -> (content: SCShareableContent, ownApps: [SCRunningApplication])? {
            lock.withLock {
                guard let entry, ContinuousClock.now < entry.expires else {
                    self.entry = nil
                    return nil
                }
                guard let display = entry.content.displays.first(where: { $0.frame.contains(point) }),
                      CGDisplayBounds(display.displayID).equalTo(display.frame) else {
                    self.entry = nil
                    return nil
                }
                return (entry.content, entry.ownApps)
            }
        }

        func set(_ content: SCShareableContent, ownApps: [SCRunningApplication], ttlSeconds: Double = 5.5) {
            lock.withLock {
                entry = (content, ownApps, ContinuousClock.now + .milliseconds(Int((ttlSeconds * 1000).rounded())))
            }
        }

        func invalidate() {
            lock.withLock { entry = nil }
        }
    }

    private let shareableCache = ShareableCache()
    private let backdropShareableCache = BackdropShareableCache()

    func markActionCompleted(at ticks: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        frameSlot.invalidateCachedFrame()
        frameRing.advanceMinTimestamp(to: ticks)
    }
    func invalidateSlot() {
        frameSlot.invalidate()
        frameRing.purge()
        shareableCache.invalidate()
        backdropShareableCache.invalidate()
    }
    func invalidateShareableCache() {
        shareableCache.invalidate()
        backdropShareableCache.invalidate()
    }
    func invalidateBackdropShareableCache() {
        backdropShareableCache.invalidate()
    }
    func setAmbientFrameHandler(_ handler: (@Sendable (CGImage) -> Void)?) {
        frameSlot.setFrameObserver(handler)
    }
    private func fetchBackdropShareableContent(forPoint point: CGPoint) async -> (content: SCShareableContent, ownApps: [SCRunningApplication])? {
        if let cached = backdropShareableCache.get(matching: point),
           !cached.content.displays.isEmpty,
           !cached.ownApps.isEmpty {
            return cached
        }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false),
              !content.displays.isEmpty else {
            return nil
        }
        let ownApps = await WindowFrames.ownApplications(in: content)
        guard !ownApps.isEmpty else { return nil }
        backdropShareableCache.set(content, ownApps: ownApps, ttlSeconds: 5.5)
        return (content, ownApps)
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
    func focusCheck(pid: pid_t) async -> (role: String, frame: CGRect?, secure: Bool, title: String?, readable: Bool) {
        await inspector.focusInfoAsync(pid: pid)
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
        _ = slot
        // Release any lingering single-window SCStream so macOS never shows a per-app sharing icon in the menu bar.
        frameSlot.invalidate()
        do {return try await captureDesktop(requestedPID:pid,limit:limit,quality:quality,notBeforeNs:notBeforeNs)}
        catch {
            if let transient=Self.transientCaptureError(error as NSError) {throw transient}
            throw error
        }
    }
    private func captureDesktop(requestedPID:pid_t,limit:Int,quality:Double,notBeforeNs:UInt64=0) async throws -> Observation {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess(),AXIsProcessTrusted() else { throw DiveError("需要屏幕录制与辅助功能权限。") }
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !AudioInputGuard.shared.isScreenLocked else { throw WindowTransition.focusUnavailable }

        let frontApp = NSWorkspace.shared.frontmostApplication
        var resolvedPID: pid_t
        var resolvedBundle: String
        var resolvedAppName: String
        if let frontApp, frontApp.processIdentifier != getpid(), !AppTarget.blocked(frontApp.bundleIdentifier ?? "") {
            resolvedPID = frontApp.processIdentifier
            resolvedBundle = frontApp.bundleIdentifier ?? ""
            resolvedAppName = frontApp.localizedName ?? (resolvedBundle.isEmpty ? "桌面" : resolvedBundle)
        } else if requestedPID > 0, requestedPID != getpid(),
                  let reqApp = NSRunningApplication(processIdentifier: requestedPID),
                  !reqApp.isTerminated,
                  !AppTarget.blocked(reqApp.bundleIdentifier ?? "") {
            resolvedPID = requestedPID
            resolvedBundle = reqApp.bundleIdentifier ?? ""
            resolvedAppName = reqApp.localizedName ?? (resolvedBundle.isEmpty ? "桌面" : resolvedBundle)
        } else {
            resolvedPID = 0
            resolvedBundle = ""
            resolvedAppName = "桌面"
        }

        // While our menu owns focus, the app underneath is inactive. Its AX
        // focused window can be nil or a different window of the same app.
        var resolvedOwnMenu = frontApp?.processIdentifier == getpid() && requestedPID > 0
        let frontWin: Window?
        if resolvedOwnMenu {
            let requestedApp = NSRunningApplication(processIdentifier: requestedPID)
            let requestedBlocked = requestedPID == getpid()
                || (requestedApp.map { AppTarget.blocked($0.bundleIdentifier ?? "") } ?? false)
            guard !requestedBlocked else { throw WindowTransition.focusUnavailable }
            let ownMenuFocusClear: Bool
            if TurboPrivacyPolicy.isPrivacyEnforced {
                ownMenuFocusClear = await inspector.focusProtectionAsync(pid: 0) == .clear
            } else {
                ownMenuFocusClear = true
            }
            guard ownMenuFocusClear else { throw WindowTransition.focusUnavailable }
            if let top = Self.topWindow(in: Self.windows(), owner: nil, excluding: getpid()) {
                guard resolvedPID == requestedPID,
                      let app = NSRunningApplication(processIdentifier: resolvedPID),
                      app.activationPolicy == .regular, !app.isHidden,
                      top.pid == resolvedPID,
                      (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared) else {
                    throw WindowTransition.focusUnavailable
                }
                frontWin = top.window
            } else {
                // Genuinely empty desktop (zero visible normal non-AirCue windows):
                // fall back cleanly to empty-desktop SC.desktop excluding ownApps.
                resolvedOwnMenu = false
                resolvedPID = 0
                resolvedBundle = ""
                resolvedAppName = "桌面"
                frontWin = nil
            }
        } else {
            frontWin = resolvedPID > 0 ? Self.window(for: resolvedPID) : nil
        }
        let ownMenu = resolvedOwnMenu
        let effectivePID = resolvedPID
        let bundle = resolvedBundle
        let appName = resolvedAppName
        if ownMenu {
            shareableCache.invalidate()
        }
        let refPoint = frontWin?.bounds.center ?? CGEvent(source: nil)?.location ?? CGDisplayBounds(CGMainDisplayID()).center
        let ownPID = getpid()
        var didWaitHotRing = false
        let hotDisplayID = Self.displayID(containing: refPoint) ?? CGMainDisplayID()
        let fastDisplayBounds = CGDisplayBounds(hotDisplayID)
        if !ownMenu, !fastDisplayBounds.isNull, !fastDisplayBounds.isEmpty {
            let fastWinBounds = frontWin?.bounds ?? fastDisplayBounds
            let fastSize = Self.dimensions(fastDisplayBounds, limit: limit)
            let fastMinW = max(2, Int((CGFloat(fastSize.width) * 0.9).rounded(.down)))
            let fastMinH = max(2, Int((CGFloat(fastSize.height) * 0.9).rounded(.down)))
            let immediateHot = pullHotRingFrame(
                displayID: hotDisplayID,
                displayBounds: fastDisplayBounds,
                targetSize: fastSize,
                notBeforeNs: notBeforeNs
            )
            let hot: (image: CGImage, luma320x200: [UInt8], capturedNs: UInt64, bounds: CGRect)?
            if let immediateHot {
                hot = immediateHot
            } else if notBeforeNs > 0,
                      SpeedProfile.current == .ultraFast,
                      frameRing.isRunning,
                      frameRing.canServe(displayID: hotDisplayID, bounds: fastDisplayBounds, minWidth: fastMinW, minHeight: fastMinH) {
                didWaitHotRing = true
                hot = try await waitForHotRingFrame(
                    displayID: hotDisplayID,
                    displayBounds: fastDisplayBounds,
                    targetSize: fastSize,
                    notBeforeNs: notBeforeNs,
                    maxWaitMs: 38
                )
                try Task.checkCancellation()
                guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.focusUnavailable
                }
            } else {
                hot = nil
            }
            if let hot {
                async let context: AXContext = effectivePID > 0
                    ? snapshot(pid: effectivePID, bounds: fastWinBounds)
                    : AXContext(windowTitle: "桌面", windowFrame: fastDisplayBounds, items: [], focusedRole: "", secure: false, focusedFrame: nil)
                let finalCG = hot.image
                let isDesktop = true
                let canReuseLuma = isDesktop
                    && !ownMenu
                    && fastDisplayBounds.close(to: hot.bounds, tolerance: 1.0)
                    && finalCG === hot.image
                    && hot.luma320x200.count == Picture.sampleWidth * Picture.sampleHeight
                let picture = try Picture(
                    finalCG,
                    quality: quality,
                    precomputedSample: canReuseLuma ? hot.luma320x200 : nil
                )
                try Task.checkCancellation()
                let ax = await context
                guard !AudioInputGuard.shared.isScreenLocked else {
                    throw DiveError("检测到安全输入，已停止。")
                }
                if TurboPrivacyPolicy.isPrivacyEnforced {
                    guard !ax.secure,
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                        throw DiveError("检测到安全输入，已停止。")
                    }
                    let canSkipPostFocusProtection = ax.axReadable
                        && ax.axFocusQueryClean
                        && !ax.focusedRole.isEmpty
                        && !ax.secure
                        && !TurboPrivacyPolicy.isLiveSecureInputBlocked()
                    if effectivePID > 0 && !canSkipPostFocusProtection,
                       await inspector.focusProtectionAsync(pid: effectivePID) == .protected {
                        throw DiveError("检测到安全输入，已停止。")
                    }
                }
                let frame = Observation(
                    pid: effectivePID,
                    bundle: bundle,
                    name: appName,
                    windowID: frontWin?.id ?? 0,
                    bounds: fastDisplayBounds,
                    ax: ax,
                    picture: picture,
                    captured: Date(),
                    captureRoute: "SC.ring",
                    limitedSharing: false,
                    isDesktop: isDesktop,
                    isIsolatedUnderlay: false,
                    windowBounds: fastWinBounds,
                    capturedTicks: hot.capturedNs
                )
                try Self.ensure(frame)
                if replyBackdrop != nil,
                   (!TurboPrivacyPolicy.isPrivacyEnforced || !frame.ax.secure),
                   !AudioInputGuard.shared.isScreenLocked,
                   isBackdropSurfaceSafe(ownPID: ownPID, displayBounds: fastDisplayBounds) {
                    replyBackdrop?.offer(frame.picture.sample, width: Picture.sampleWidth, height: Picture.sampleHeight,
                                         display: fastDisplayBounds, ticks: hot.capturedNs)
                }
                return frame
            }
        }
        let (available, ownApps) = try await fetchShareableContent(
            onScreenWindowsOnly: false,
            retryOnEmptyDisplays: true
        )
        let display = available.displays.first(where: { $0.frame.contains(refPoint) })
            ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
            ?? available.displays.first
        guard let display else { throw DiveError("未找到可采集的显示器。") }

        let displayBounds = display.frame
        let winBounds = frontWin?.bounds ?? displayBounds
        let underlayTarget: SCWindow?
        var ownMenuFrontTitle = appName
        if ownMenu {
            guard let frontWin, displayBounds.contains(refPoint),
                  let target = available.windows.first(where: { $0.windowID == frontWin.id }),
                  target.isOnScreen, target.owningApplication?.processID == effectivePID,
                  target.frame.close(to:frontWin.bounds,tolerance:1) else { throw WindowTransition.notShared }
            underlayTarget = target
            if TurboPrivacyPolicy.isPrivacyEnforced {
                let axFrontTitle = await inspector.focusInfoAsync(pid: effectivePID).title?.trimmed ?? ""
                let targetTitle = (target.title ?? "").trimmed
                if !axFrontTitle.isEmpty {
                    ownMenuFrontTitle = axFrontTitle
                } else if !targetTitle.isEmpty {
                    ownMenuFrontTitle = targetTitle
                }
            }
        } else {
            underlayTarget = nil
        }
        let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }
        let preDisplaySafe: Bool
        if ownMenu {
            let ownExcluded = ownApps.contains(where: { $0.processID == ownPID })
            if TurboPrivacyPolicy.isRuntimeUnrestricted {
                preDisplaySafe = ownExcluded
            } else {
                preDisplaySafe = ownExcluded
                    && VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                        ownPID: ownPID,
                        displayBounds: displayBounds,
                        excludingNotificationBundles: false,
                        frontmostWindowContext: (pid: effectivePID, title: ownMenuFrontTitle)
                    )
            }
        } else {
            preDisplaySafe = false
        }

        async let context: AXContext = effectivePID > 0
            ? snapshot(pid: effectivePID, bounds: winBounds)
            : AXContext(windowTitle: "桌面", windowFrame: displayBounds, items: [], focusedRole: "", secure: false, focusedFrame: nil)

        let size = Self.dimensions(displayBounds, limit: limit)
        var captureTicks = DispatchTime.now().uptimeNanoseconds
        var usedIsolatedWindow = false
        var cg: CGImage
        var route: String
        var limited: Bool
        var hotForLuma: (image: CGImage, luma320x200: [UInt8], bounds: CGRect)? = nil
        if ownMenu, !preDisplaySafe, let underlayTarget {
            usedIsolatedWindow = true
            let winSize = Self.dimensions(winBounds, limit: limit)
            (cg, route, limited) = try await WindowFrames.capture(
                window: underlayTarget,
                available: available,
                size: winSize
            ) {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted(),
                      !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.changing
                }
            }
        } else if !ownMenu, let hot = pullHotRingFrame(
            displayID: display.displayID,
            displayBounds: displayBounds,
            targetSize: size,
            notBeforeNs: notBeforeNs
        ) {
            cg = hot.image
            route = "SC.ring"
            limited = false
            captureTicks = hot.capturedNs
            hotForLuma = (image: hot.image, luma320x200: hot.luma320x200, bounds: hot.bounds)
        } else if !ownMenu,
                  !didWaitHotRing,
                  notBeforeNs > 0,
                  SpeedProfile.current == .ultraFast,
                  frameRing.isRunning,
                  frameRing.canServe(
                      displayID: display.displayID,
                      bounds: displayBounds,
                      minWidth: max(2, Int((CGFloat(size.width) * 0.9).rounded(.down))),
                      minHeight: max(2, Int((CGFloat(size.height) * 0.9).rounded(.down)))
                  ),
                  let hot = try await waitForHotRingFrame(
                      displayID: display.displayID,
                      displayBounds: displayBounds,
                      targetSize: size,
                      notBeforeNs: notBeforeNs,
                      maxWaitMs: 38
                  ) {
            cg = hot.image
            route = "SC.ring"
            limited = false
            captureTicks = hot.capturedNs
            hotForLuma = (image: hot.image, luma320x200: hot.luma320x200, bounds: hot.bounds)
        } else {
            try Task.checkCancellation()
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !AudioInputGuard.shared.isScreenLocked else {
                throw WindowTransition.focusUnavailable
            }
            (cg, route, limited) = try await WindowFrames.captureDesktop(
                display: display,
                available: available,
                excludedWindows: excluded,
                onlyWindow: nil,
                ownApps: ownApps,
                size: size
            ) {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted(),
                      !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.changing
                }
            }
        }
        try Task.checkCancellation()
        let ax = await context
        guard !AudioInputGuard.shared.isScreenLocked else {
            throw DiveError("检测到安全输入，已停止。")
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !ax.secure,
                  !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                throw DiveError("检测到安全输入，已停止。")
            }
            if ownMenu, await inspector.focusProtectionAsync(pid: 0) != .clear {
                throw DiveError("检测到安全输入，已停止。")
            }
            let canSkipPostFocusProtection = ax.axReadable
                && ax.axFocusQueryClean
                && !ax.focusedRole.isEmpty
                && !ax.secure
                && !TurboPrivacyPolicy.isLiveSecureInputBlocked()
            if effectivePID > 0 && !canSkipPostFocusProtection,
               await inspector.focusProtectionAsync(pid: effectivePID) == .protected {
                throw DiveError("检测到安全输入，已停止。")
            }
            if ownMenu, preDisplaySafe, let underlayTarget {
                let resolvedTitle = ax.windowTitle.trimmed.isEmpty ? ownMenuFrontTitle : ax.windowTitle
                let postDisplaySafe = !ax.secure
                    && VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                        ownPID: ownPID,
                        displayBounds: displayBounds,
                        excludingNotificationBundles: false,
                        frontmostWindowContext: (pid: effectivePID, title: resolvedTitle)
                    )
                if !postDisplaySafe {
                    usedIsolatedWindow = true
                    captureTicks = DispatchTime.now().uptimeNanoseconds
                    let winSize = Self.dimensions(winBounds, limit: limit)
                    (cg, route, limited) = try await WindowFrames.capture(
                        window: underlayTarget,
                        available: available,
                        size: winSize
                    ) {
                        try Task.checkCancellation()
                        guard CGPreflightScreenCaptureAccess(),
                              AXIsProcessTrusted(),
                              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                              !AudioInputGuard.shared.isScreenLocked else {
                            throw WindowTransition.changing
                        }
                    }
                    try Task.checkCancellation()
                    guard !AudioInputGuard.shared.isScreenLocked,
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                        throw DiveError("检测到安全输入，已停止。")
                    }
                    if await inspector.focusProtectionAsync(pid: 0) != .clear {
                        throw DiveError("检测到安全输入，已停止。")
                    }
                    if effectivePID > 0, await inspector.focusProtectionAsync(pid: effectivePID) == .protected {
                        throw DiveError("检测到安全输入，已停止。")
                    }
                }
            }
        }
        let finalBounds = usedIsolatedWindow ? winBounds : displayBounds
        let isDesktop = !usedIsolatedWindow
        let canReuseLuma = hotForLuma.map { hot in
            isDesktop
                && !ownMenu
                && finalBounds.close(to: hot.bounds, tolerance: 1.0)
                && cg === hot.image
                && hot.luma320x200.count == Picture.sampleWidth * Picture.sampleHeight
        } ?? false
        let frame = Observation(
            pid: effectivePID,
            bundle: bundle,
            name: appName,
            windowID: frontWin?.id ?? 0,
            bounds: finalBounds,
            ax: ax,
            picture: try Picture(cg, quality: quality, precomputedSample: canReuseLuma ? hotForLuma?.luma320x200 : nil),
            captured: Date(),
            captureRoute: ownMenu
                ? (usedIsolatedWindow ? "SC.underlay.window" : route.replacingOccurrences(of: "SC.desktop", with: "SC.underlay"))
                : route,
            limitedSharing: TurboPrivacyPolicy.isRuntimeUnrestricted ? false : limited,
            isDesktop: isDesktop,
            isIsolatedUnderlay: ownMenu,
            windowBounds: winBounds,
            capturedTicks: captureTicks
        )
        try Self.ensure(frame)
        if replyBackdrop != nil,
           (TurboPrivacyPolicy.isRuntimeUnrestricted || !limited),
           !ownMenu, ownApps.contains(where: { $0.processID == ownPID }),
           (!TurboPrivacyPolicy.isPrivacyEnforced || !frame.ax.secure),
           !AudioInputGuard.shared.isScreenLocked,
           isBackdropSurfaceSafe(ownPID: ownPID, displayBounds: displayBounds) {
            replyBackdrop?.offer(frame.picture.sample, width: Picture.sampleWidth, height: Picture.sampleHeight,
                                 display: displayBounds, ticks: captureTicks)
        }
        return frame
    }
    private func validateProbeSurface(
        requestedPID: pid_t,
        ownPID: pid_t
    ) -> (pid: pid_t, window: Window, bundle: String, title: String)? {
        guard CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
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
                  (!TurboPrivacyPolicy.isPrivacyEnforced || !frontWin.reportedUnshared),
                  let top = Self.topWindow(in: rows, owner: nil, excluding: ownPID),
                  (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared),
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
                  (!TurboPrivacyPolicy.isPrivacyEnforced || inspector.focusProtection(pid: 0) == .clear),
                  let reqApp = NSRunningApplication(processIdentifier: requestedPID),
                  reqApp.activationPolicy == .regular,
                  !reqApp.isHidden,
                  let top = Self.topWindow(in: rows, owner: nil, excluding: ownPID),
                  (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared),
                  top.pid == requestedPID,
                  top.window.id != 0,
                  (!TurboPrivacyPolicy.isPrivacyEnforced || !top.window.reportedUnshared) else {
                return nil
            }
            effectivePID = requestedPID
            targetWin = top.window
            bundle = reqApp.bundleIdentifier ?? ""
            appTitle = reqApp.localizedName ?? ""
        }

        guard !bundle.isEmpty,
              !AppTarget.blocked(bundle),
              (!TurboPrivacyPolicy.isPrivacyEnforced || !EpisodicFrameArchive.isProtectedVaultBundle(bundle)) else {
            return nil
        }
        // Fail-closed protection check (must be `.clear`, never `.unavailable` or `.protected`) + window-root AXProtectedContent.
        let focus = inspector.focusInfo(pid: effectivePID)
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard inspector.focusProtection(pid: effectivePID) == .clear,
                  inspector.focusProtection(pid: 0) != .protected,
                  !focus.secure else {
                return nil
            }
        }
        let cgWindowTitle = (rows.first(where: { ($0[kCGWindowNumber as String] as? CGWindowID) == targetWin.id })?[kCGWindowName as String] as? String ?? "").trimmed
        let axWindowTitle = focus.title?.trimmed ?? ""
        let resolvedTitle = !axWindowTitle.isEmpty ? axWindowTitle : (!cgWindowTitle.isEmpty ? cgWindowTitle : appTitle)
        // Enforce all 6 layers of PrivacySurfacePolicy (Incognito/Private windows, 2FA/OTP/password titles,
        // system auth daemons, password vaults, secure text fields, live Secure Event Input) so background/planning
        // probes never capture ephemeral-only privacy surfaces.
        if TurboPrivacyPolicy.isPrivacyEnforced {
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
        }
        return (effectivePID, targetWin, bundle, resolvedTitle)
    }

    /// Never activate a named app for a mark. When AirCue itself has focus,
    /// bind to the top non-AirCue window, subject to the normal probe checks.
    static func circleWindow() -> (pid: pid_t, window: Window)? {
        guard let top = topWindow(in: windows(), owner: nil, excluding: getpid()),
              (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared),
              top.pid > 0, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == top.pid || front.processIdentifier == getpid() else { return nil }
        return (top.pid, top.window)
    }

    func circleFrame(pid: pid_t, window: Window, prefs: Preferences) async throws -> Observation {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            throw DiveError("当前窗口不再可用。")
        }
        let ownPID = getpid()
        guard let current = Self.circleWindow(), current.pid == pid, current.window == window,
              let preSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID),
              preSurface.pid == pid, preSurface.window.id == window.id else {
            throw DiveError("当前窗口不再可用。")
        }
        let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let ownIsFront = frontPID == ownPID
        let ax: AXContext
        if !ownIsFront {
            let capturedAX = await snapshot(pid: pid, bounds: window.bounds)
            if TurboPrivacyPolicy.isPrivacyEnforced {
                let zeroAXEligible = !capturedAX.axReadable || !capturedAX.axFocusQueryClean
                if zeroAXEligible {
                    guard !capturedAX.secure,
                          inspector.focusProtection(pid: pid) == .clear else {
                        throw DiveError("检测到安全输入或隐私内容，已停止圈选。")
                    }
                } else {
                    guard !capturedAX.secure else {
                        throw DiveError("检测到安全输入或隐私内容，已停止圈选。")
                    }
                }
            }
            let effectiveTitle = capturedAX.windowTitle.trimmed.isEmpty ? preSurface.title : capturedAX.windowTitle
            ax = AXContext(
                windowTitle: effectiveTitle,
                windowFrame: capturedAX.windowFrame ?? window.bounds,
                items: capturedAX.items,
                focusedRole: capturedAX.focusedRole,
                secure: capturedAX.secure,
                focusedFrame: capturedAX.focusedFrame,
                scrollAreas: capturedAX.scrollAreas,
                focusedIsEmpty: capturedAX.focusedIsEmpty,
                focusedIsEditable: capturedAX.focusedIsEditable,
                textRegions: capturedAX.textRegions,
                readouts: capturedAX.readouts,
                axReadable: capturedAX.axReadable,
                axTraversalComplete: capturedAX.axTraversalComplete,
                axFocusQueryClean: capturedAX.axFocusQueryClean,
                hasNonShellAXNode: capturedAX.hasNonShellAXNode,
                focusedEditableAncestor: capturedAX.focusedEditableAncestor,
                windowControlCount: capturedAX.windowControlCount,
                hasModalOrSheet: capturedAX.hasModalOrSheet,
                modalSignature: capturedAX.modalSignature,
                nonWindowControlCount: capturedAX.nonWindowControlCount,
                focusedIsSecureTextField: capturedAX.focusedIsSecureTextField,
                focusedLabel: capturedAX.focusedLabel,
                focusedSubrole: capturedAX.focusedSubrole,
                focusedIdentifier: capturedAX.focusedIdentifier,
                focusedInsideWebArea: capturedAX.focusedInsideWebArea,
                focusedInToolbar: capturedAX.focusedInToolbar,
                focusAncestryResolved: capturedAX.focusAncestryResolved,
                webAreaFrame: capturedAX.webAreaFrame
            )
        } else {
            let focus = inspector.focusInfo(pid: pid)
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !focus.secure else {
                    throw DiveError("检测到安全输入或隐私内容，已停止圈选。")
                }
            }
            ax = AXContext(windowTitle: preSurface.title, windowFrame: window.bounds, items: [],
                           focusedRole: focus.role, secure: false, focusedFrame: focus.frame,
                           axFocusQueryClean: false, focusAncestryResolved: false)
        }
        let resolvedTitle = ax.windowTitle.isEmpty ? preSurface.title : ax.windowTitle
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(
                      bundle: preSurface.bundle,
                      windowTitle: resolvedTitle,
                      axSecure: ax.secure,
                      focusedRole: ax.focusedRole,
                      limitedSharing: false,
                      focusProtected: false,
                      checkLiveSecureInput: true
                  ) else {
                throw DiveError("检测到安全输入或隐私内容，已停止圈选。")
            }
        }

        let settings = Self.visualSettings(prefs)
        guard let (available, ownApps) = try? await fetchShareableContent(
            onScreenWindowsOnly: false,
            retryOnEmptyDisplays: false
        ), !available.displays.isEmpty,
              ownApps.contains(where: { $0.processID == ownPID }),
              let display = available.displays.first(where: { $0.frame.contains(window.bounds.center) }) else {
            throw DiveError("当前窗口不再可用。")
        }
        let displaySafe: Bool
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            displaySafe = !AudioInputGuard.shared.isScreenLocked
        } else if let hardGuards = checkBackdropHardGuards(ownPID: ownPID) {
            displaySafe = VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                ownPID: ownPID,
                displayBounds: display.frame,
                excludingNotificationBundles: false,
                frontmostWindowContext: hardGuards.frontmostContext
            )
        } else {
            displaySafe = false
        }
        let otherWindowsOnDisplay = Self.windows().contains { row in
            let layer = row[kCGWindowLayer as String] as? Int ?? -1
            let alpha = row[kCGWindowAlpha as String] as? Double ?? 1
            let onscreen = (row[kCGWindowIsOnscreen as String] as? Bool) != false
            guard onscreen, layer == 0, alpha > 0.01,
                  let bounds = Self.rect(row), !bounds.isEmpty,
                  bounds.intersects(display.frame) else { return false }
            let wPID = row[kCGWindowOwnerPID as String] as? pid_t ?? 0
            let wID = row[kCGWindowNumber as String] as? CGWindowID ?? 0
            return wPID != ownPID && !(wPID == pid && wID == window.id)
        }
        let isolatedWindow: SCWindow?
        if ownIsFront || !displaySafe || otherWindowsOnDisplay {
            guard let target = available.windows.first(where: {
                $0.windowID == window.id && $0.isOnScreen && $0.owningApplication?.processID == pid
            }) else {
                throw DiveError("当前窗口不再可用。")
            }
            isolatedWindow = target
        } else {
            isolatedWindow = nil
        }

        let captureTicks = DispatchTime.now().uptimeNanoseconds
        let cg: CGImage
        if let target = isolatedWindow {
            let winSize = Self.dimensions(window.bounds, limit: max(settings.limit, 2048))
            guard let (captured, _, limited) = try? await WindowFrames.capture(
                window: target,
                available: available,
                size: winSize,
                validate: {
                    try Task.checkCancellation()
                    guard CGPreflightScreenCaptureAccess(),
                          AXIsProcessTrusted(),
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
            ), (!TurboPrivacyPolicy.isPrivacyEnforced || !limited) else {
                throw DiveError("当前窗口不再可用。")
            }
            cg = captured
        } else {
            let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }
            let size = Self.dimensions(display.frame, limit: max(settings.limit, 2048))
            guard let (captured, _, limited) = try? await WindowFrames.captureDesktop(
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
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
            ), (!TurboPrivacyPolicy.isPrivacyEnforced || !limited) else {
                throw DiveError("当前窗口不再可用。")
            }
            cg = captured
        }

        // Post-capture TOCTOU verification: reject if window/focus/privacy changed mid-capture.
        guard !Task.isCancelled,
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked,
              let postSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID),
              postSurface.pid == pid, postSurface.window.id == window.id, postSurface.bundle == preSurface.bundle,
              Self.circleWindow()?.window == window else {
            throw DiveError("当前窗口不再可用。")
        }
        if isolatedWindow == nil, replyBackdrop != nil,
           ownApps.contains(where: { $0.processID == ownPID }),
           isBackdropSurfaceSafe(ownPID: ownPID, displayBounds: display.frame),
           let luma = try? Picture.luma(cg, width: Picture.sampleWidth, height: Picture.sampleHeight) {
            replyBackdrop?.offer(luma, width: Picture.sampleWidth, height: Picture.sampleHeight,
                                 display: display.frame, ticks: captureTicks)
        }
        if isolatedWindow != nil {
            return Observation(pid: pid, bundle: preSurface.bundle, name: preSurface.bundle, windowID: window.id,
                               bounds: window.bounds, ax: ax, picture: try Picture(cg, quality: max(0.85, settings.quality)),
                               captured: Date(), captureRoute: "circle.window",
                               isDesktop: false, isIsolatedUnderlay: ownIsFront, windowBounds: window.bounds, capturedTicks: captureTicks)
        }
        return Observation(pid: pid, bundle: preSurface.bundle, name: preSurface.bundle, windowID: window.id,
                           bounds: display.frame, ax: ax, picture: try Picture(cg, quality: max(0.85, settings.quality)),
                           captured: Date(), captureRoute: "circle",
                           isDesktop: true, isIsolatedUnderlay: ownIsFront, windowBounds: window.bounds, capturedTicks: captureTicks)
    }

    private static func circleTitlesCompatible(frameTitle: String, nowTitle: String, marks: [AnnotationItem]) -> Bool {
        let a = frameTitle.trimmed
        let b = nowTitle.trimmed
        if a == b { return true }
        if marks.contains(where: \.textRange) { return false }
        guard !a.isEmpty, !b.isEmpty else { return false }
        func stripDynamicSuffix(_ raw: String) -> String {
            var s = raw.trimmed
            let suffixes = [" — Edited", " — 已编辑", " (Edited)", " (Modified)", " [Edited]", " •", " *", " ●"]
            var changed = true
            while changed {
                changed = false
                for suf in suffixes where s.hasSuffix(suf) && s.count > suf.count {
                    s = String(s.dropLast(suf.count)).trimmed
                    changed = true
                }
            }
            return s
        }
        let sa = stripDynamicSuffix(a)
        let sb = stripDynamicSuffix(b)
        if sa == sb && !sa.isEmpty { return true }
        let seps = [" — ", " - ", " (", " ["]
        if sb.count > sa.count && sa.count >= 4 && seps.contains(where: { sb.hasPrefix(sa + $0) }) { return true }
        if sa.count > sb.count && sb.count >= 4 && seps.contains(where: { sa.hasPrefix(sb + $0) }) { return true }
        return false
    }

    func circleStillVisible(_ marks: [AnnotationItem], in frame: Observation) async -> Bool {
        let size = (width: max(2, frame.picture.image.width), height: max(2, frame.picture.image.height))
        let usesIsolatedWindowCapture = !frame.isDesktop || frame.captureRoute.hasSuffix(".window")
        if usesIsolatedWindowCapture {
            let ownPID = getpid()
            guard !Task.isCancelled,
                  frame.bounds.close(to: frame.effectiveWindowBounds, tolerance: 0.5),
                  let preSurface = validateProbeSurface(requestedPID: frame.pid, ownPID: ownPID),
                  preSurface.pid == frame.pid,
                  preSurface.window.id == frame.windowID,
                  let top = Self.circleWindow(),
                  top.pid == frame.pid,
                  top.window.id == frame.windowID,
                  top.window.bounds.close(to: frame.effectiveWindowBounds, tolerance: 0.5),
                  Self.circleTitlesCompatible(frameTitle: frame.ax.windowTitle, nowTitle: preSurface.title, marks: marks) else {
                return false
            }
            guard let (available, _) = try? await fetchShareableContent(
                onScreenWindowsOnly: false,
                retryOnEmptyDisplays: false
            ), !available.windows.isEmpty else {
                return false
            }
            guard let targetWindow = available.windows.first(where: {
                $0.windowID == frame.windowID &&
                $0.isOnScreen &&
                $0.owningApplication?.processID == frame.pid
            }) else {
                return false
            }
            guard let (cg, _, limited) = try? await WindowFrames.capture(
                window: targetWindow,
                available: available,
                size: size,
                validate: {
                    try Task.checkCancellation()
                    guard CGPreflightScreenCaptureAccess(),
                          AXIsProcessTrusted(),
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
            ), (!TurboPrivacyPolicy.isPrivacyEnforced || !limited) else {
                return false
            }
            guard !Task.isCancelled,
                  let postSurface = validateProbeSurface(requestedPID: frame.pid, ownPID: ownPID),
                  postSurface.pid == frame.pid,
                  postSurface.window.id == frame.windowID,
                  postSurface.bundle == frame.bundle,
                  Self.circleWindow()?.window.id == frame.windowID,
                  Self.circleTitlesCompatible(frameTitle: frame.ax.windowTitle, nowTitle: postSurface.title, marks: marks) else {
                return false
            }
            return ScreenLocator.stillVisible(marks, before: frame, after: cg)
        }
        if frame.isIsolatedUnderlay && frame.isDesktop {
            let ownPID = getpid()
            guard !Task.isCancelled,
                  let preSurface = validateProbeSurface(requestedPID: frame.pid, ownPID: ownPID),
                  preSurface.pid == frame.pid,
                  preSurface.window.id == frame.windowID,
                  let top = Self.circleWindow(),
                  top.pid == frame.pid,
                  top.window.id == frame.windowID,
                  top.window.bounds.close(to: frame.effectiveWindowBounds, tolerance: 0.5),
                  Self.circleTitlesCompatible(frameTitle: frame.ax.windowTitle, nowTitle: preSurface.title, marks: marks) else {
                return false
            }
            guard let (available, _) = try? await fetchShareableContent(
                onScreenWindowsOnly: false,
                retryOnEmptyDisplays: false
            ), !available.displays.isEmpty else {
                return false
            }
            let refPoint = preSurface.window.bounds.center
            guard let display = available.displays.first(where: { $0.frame.contains(refPoint) })
                ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? available.displays.first,
                  display.frame == frame.bounds else {
                return false
            }
            let ownApps = available.applications.filter { $0.processID == ownPID }
            guard ownApps.contains(where: { $0.processID == ownPID }),
                  (!TurboPrivacyPolicy.isPrivacyEnforced || VisibleWindowPrivacySweep.isContinuousVideoDisplaySafe(
                      ownPID: ownPID,
                      displayBounds: display.frame,
                      excludingNotificationBundles: false,
                      frontmostWindowContext: (pid: frame.pid, title: preSurface.title)
                  )) else {
                return false
            }
            let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }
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
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
            ), (!TurboPrivacyPolicy.isPrivacyEnforced || !limited) else {
                return false
            }
            guard !Task.isCancelled,
                  let postSurface = validateProbeSurface(requestedPID: frame.pid, ownPID: ownPID),
                  postSurface.pid == frame.pid,
                  postSurface.window.id == frame.windowID,
                  postSurface.bundle == frame.bundle,
                  Self.circleWindow()?.window.id == frame.windowID,
                  Self.circleTitlesCompatible(frameTitle: frame.ax.windowTitle, nowTitle: postSurface.title, marks: marks) else {
                return false
            }
            return ScreenLocator.stillVisible(marks, before: frame, after: cg)
        }

        guard !Task.isCancelled, let now = await sampleTimelineProbe(pid: frame.pid, exactSize: size),
              now.pid == frame.pid, now.windowID == frame.windowID, now.displayBounds == frame.bounds,
              Self.circleTitlesCompatible(frameTitle: frame.ax.windowTitle, nowTitle: now.windowTitle, marks: marks),
              let top = Self.circleWindow(), top.pid == frame.pid,
              top.window.id == frame.windowID, top.window.bounds.close(to: frame.effectiveWindowBounds, tolerance: 0.5) else { return false }
        return ScreenLocator.stillVisible(marks, before: frame, after: now.image)
    }

    private static func displayID(containing mid: CGPoint) -> CGDirectDisplayID? {
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(mid, 1, &id, &count) == .success, count > 0 else { return nil }
        return id
    }

    private struct BackdropHardGuardOutcome {
        let frontmostContext: (pid: pid_t, title: String)?
    }

    private func checkBackdropHardGuards(ownPID: pid_t) -> BackdropHardGuardOutcome? {
        guard !Task.isCancelled,
              CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            return BackdropHardGuardOutcome(frontmostContext: nil)
        }
        guard inspector.focusProtection(pid: 0) == .clear else {
            return nil
        }
        if let frontApp = NSWorkspace.shared.frontmostApplication,
           frontApp.processIdentifier != ownPID {
            let frontPID = frontApp.processIdentifier
            guard frontPID > 0 else { return nil }
            guard inspector.focusProtection(pid: frontPID) == .clear else { return nil }
            let focus = inspector.focusInfo(pid: frontPID)
            guard !focus.secure else { return nil }
            let frontBundle = frontApp.bundleIdentifier ?? ""
            guard !PrivacySurfacePolicy.isProtectedSystemAuthBundle(frontBundle) else {
                return nil
            }
            let axTitle = focus.title?.trimmed ?? ""
            let appTitle = frontApp.localizedName ?? ""
            let resolvedTitle = !axTitle.isEmpty ? axTitle : appTitle
            return BackdropHardGuardOutcome(frontmostContext: (pid: frontPID, title: resolvedTitle))
        }
        return BackdropHardGuardOutcome(frontmostContext: nil)
    }

    private func isBackdropSurfaceSafe(ownPID: pid_t, displayBounds: CGRect) -> Bool {
        guard let hardGuards = checkBackdropHardGuards(ownPID: ownPID) else { return false }
        guard TurboPrivacyPolicy.isPrivacyEnforced else { return true }
        return VisibleWindowPrivacySweep.evaluateBackdropContrast(
            ownPID: ownPID,
            displayBounds: displayBounds,
            sampleRect: displayBounds,
            frontmostWindowContext: hardGuards.frontmostContext
        ) == .displaySafe
    }

    /// Lightweight, strictly privacy-safe on-demand luma sample for reply bubble contrast.
    /// Rate-limited per display (>= 250ms), caches SCShareableContent (>= 5s TTL), excludes AirCue's
    /// own apps, uses occlusion-aware 2-tier contrast sweep (falling back to bubble-scoped ROI capture
    /// when a vault/private hazard exists elsewhere on screen), and fails silently on any privacy guard.
    func sampleBackdropLuma(for screenRect: CGRect, into backdrop: ReplyBackdrop, force: Bool = false) async {
        guard !Task.isCancelled,
              !screenRect.isNull, !screenRect.isEmpty,
              screenRect.minX.isFinite, screenRect.minY.isFinite,
              screenRect.maxX.isFinite, screenRect.maxY.isFinite,
              CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return
        }
        let mid = CGPoint(x: screenRect.midX, y: screenRect.midY)
        guard let preliminaryDisplayID = Self.displayID(containing: mid) else { return }
        guard backdropRateLimiter.shouldSample(displayID: preliminaryDisplayID, force: force) else { return }

        let ownPID = getpid()
        guard let (available, ownApps) = await fetchBackdropShareableContent(forPoint: mid),
              let display = available.displays.first(where: { $0.frame.contains(mid) }) else {
            return
        }
        if display.displayID != preliminaryDisplayID,
           !backdropRateLimiter.shouldSample(displayID: display.displayID, force: force) {
            return
        }
        guard let preGuards = checkBackdropHardGuards(ownPID: ownPID) else { return }

        let verdict: BackdropSafetyVerdict = TurboPrivacyPolicy.isRuntimeUnrestricted
            ? .displaySafe
            : VisibleWindowPrivacySweep.evaluateBackdropContrast(
                ownPID: ownPID,
                displayBounds: display.frame,
                sampleRect: screenRect,
                frontmostWindowContext: preGuards.frontmostContext
            )
        let filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])

        switch verdict {
        case .blocked:
            return
        case .displaySafe:
            let config = SCStreamConfiguration()
            config.width = Picture.sampleWidth
            config.height = Picture.sampleHeight
            config.capturesAudio = false
            config.showsCursor = false
            config.shouldBeOpaque = true
            config.scalesToFit = true
            config.preservesAspectRatio = false
            config.colorSpaceName = CGColorSpace.sRGB

            guard !Task.isCancelled,
                  let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
                return
            }
            let captureTicks = DispatchTime.now().uptimeNanoseconds
            guard !Task.isCancelled,
                  let postGuards = checkBackdropHardGuards(ownPID: ownPID),
                  (!TurboPrivacyPolicy.isPrivacyEnforced
                      || VisibleWindowPrivacySweep.evaluateBackdropContrast(
                          ownPID: ownPID,
                          displayBounds: display.frame,
                          sampleRect: screenRect,
                          frontmostWindowContext: postGuards.frontmostContext
                      ) == .displaySafe),
                  let luma = try? Picture.luma(cg, width: Picture.sampleWidth, height: Picture.sampleHeight) else {
                return
            }
            backdropRateLimiter.stamp(displayID: display.displayID, now: captureTicks)
            backdrop.offer(
                luma,
                width: Picture.sampleWidth,
                height: Picture.sampleHeight,
                display: display.frame,
                ticks: captureTicks,
                force: force
            )
        case .roiOnlySafe(let roiQuartz):
            let w = max(80, min(Picture.sampleWidth, Int(roiQuartz.width)))
            let h = max(50, min(Picture.sampleHeight, Int(roiQuartz.height)))
            let config = SCStreamConfiguration()
            config.sourceRect = roiQuartz.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            config.width = w
            config.height = h
            config.capturesAudio = false
            config.showsCursor = false
            config.shouldBeOpaque = true
            config.scalesToFit = true
            config.preservesAspectRatio = false
            config.colorSpaceName = CGColorSpace.sRGB

            guard !Task.isCancelled,
                  let cg = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) else {
                return
            }
            let captureTicks = DispatchTime.now().uptimeNanoseconds
            guard !Task.isCancelled,
                  let postGuards = checkBackdropHardGuards(ownPID: ownPID) else {
                return
            }
            let postVerdict = VisibleWindowPrivacySweep.evaluateBackdropContrast(
                ownPID: ownPID,
                displayBounds: display.frame,
                sampleRect: screenRect,
                frontmostWindowContext: postGuards.frontmostContext
            )
            let postSafeForROI: Bool
            switch postVerdict {
            case .displaySafe:
                postSafeForROI = true
            case .roiOnlySafe(let postROI):
                postSafeForROI = postROI.contains(roiQuartz) || postROI.close(to: roiQuartz, tolerance: 0.5)
            case .blocked:
                postSafeForROI = false
            }
            guard postSafeForROI,
                  let luma = try? Picture.luma(cg, width: w, height: h) else {
                return
            }
            backdropRateLimiter.stamp(displayID: display.displayID, now: captureTicks)
            backdrop.offerROI(
                luma,
                width: w,
                height: h,
                region: roiQuartz,
                ticks: captureTicks,
                force: force
            )
        }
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
        let captureTicks: UInt64
        let cg: CGImage
        let luma: [UInt8]
        if exactSize == nil,
           let hot = pullHotRingFrame(
               displayID: display.displayID,
               displayBounds: display.frame,
               targetSize: size,
               minResolutionFraction: 0.85
           ) {
            captureTicks = hot.capturedNs
            cg = hot.image
            luma = hot.luma320x200
        } else {
            captureTicks = DispatchTime.now().uptimeNanoseconds
            guard let (shot, _, limited) = try? await WindowFrames.captureDesktop(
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
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
            ), (!TurboPrivacyPolicy.isPrivacyEnforced || !limited) else { return nil }
            cg = shot
            guard let computed = try? Picture.luma(cg, width: 320, height: 200) else { return nil }
            luma = computed
        }

        // Post-capture TOCTOU verification: reject if foreground app/window/vault/security state changed mid-capture.
        guard let postSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID),
              postSurface.pid == preSurface.pid,
              postSurface.window.id == preSurface.window.id,
              postSurface.bundle == preSurface.bundle else {
            return nil
        }
        if replyBackdrop != nil, ownApps.contains(where: { $0.processID == ownPID }), !Task.isCancelled,
           !AudioInputGuard.shared.isScreenLocked,
           isBackdropSurfaceSafe(ownPID: ownPID, displayBounds: display.frame) {
            replyBackdrop?.offer(luma, width: 320, height: 200, display: display.frame, ticks: captureTicks)
        }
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

    /// Converts crop-local normalized coordinates `[0..1000]` inside `roiGlobal`
    /// back into frame-global normalized coordinates `[0..1000]`, clamped cleanly.
    static func invertCropCoordinate(
        u: Double,
        v: Double,
        roiGlobal: CGRect,
        frameBounds: CGRect
    ) -> (x: Int, y: Int) {
        guard roiGlobal.origin.x.isFinite, roiGlobal.origin.y.isFinite,
              roiGlobal.width.isFinite, roiGlobal.height.isFinite,
              frameBounds.origin.x.isFinite, frameBounds.origin.y.isFinite,
              frameBounds.width.isFinite, frameBounds.height.isFinite,
              roiGlobal.width > 0, roiGlobal.height > 0,
              frameBounds.width > 0, frameBounds.height > 0,
              u.isFinite, v.isFinite else {
            return (0, 0)
        }
        let clampedU = max(0.0, min(1000.0, u))
        let clampedV = max(0.0, min(1000.0, v))
        let globalX = Double(roiGlobal.minX) + (clampedU / 1000.0) * Double(roiGlobal.width)
        let globalY = Double(roiGlobal.minY) + (clampedV / 1000.0) * Double(roiGlobal.height)
        let normX = ((globalX - Double(frameBounds.minX)) / Double(frameBounds.width)) * 1000.0
        let normY = ((globalY - Double(frameBounds.minY)) / Double(frameBounds.height)) * 1000.0
        guard normX.isFinite, normY.isFinite else { return (0, 0) }
        return (
            max(0, min(1000, Int(normX.rounded()))),
            max(0, min(1000, Int(normY.rounded())))
        )
    }

    /// On-demand 1:1 native Retina ROI capture for opaque zero-AX / hybrid visual caret checks.
    /// Multi-display safe; never affects normal full-frame captures and never throws into normal flows.
    func captureNativeROI(
        pid: pid_t,
        windowID: CGWindowID,
        windowBounds: CGRect,
        roiGlobal: CGRect,
        frame: Observation? = nil
    ) async -> NativeROICapture? {
        _ = frame
        guard !Task.isCancelled,
              CGPreflightScreenCaptureAccess(),
              AXIsProcessTrusted(),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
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
                if !bundle.isEmpty && (AppTarget.blocked(bundle) || (TurboPrivacyPolicy.isPrivacyEnforced && EpisodicFrameArchive.isProtectedVaultBundle(bundle))) {
                    return nil
                }
            }
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard inspector.focusProtection(pid: pid) == .clear,
                      inspector.focusProtection(pid: 0) != .protected,
                      !inspector.focusInfo(pid: pid).secure else {
                    return nil
                }
                if windowID != 0, Window(id: windowID, bounds: windowBounds).reportedUnshared {
                    return nil
                }
            }
            if ownMenu {
                // Mirror captureDesktop: while AirCue's menu/overlay owns focus, verify the
                // underlay window is still the topmost shared non-AirCue window before isolating it.
                guard (!TurboPrivacyPolicy.isPrivacyEnforced || inspector.focusProtection(pid: 0) == .clear),
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular, !app.isHidden,
                      let top = Self.topWindow(in: Self.windows(), owner: nil, excluding: ownPID),
                      top.pid == pid, (!TurboPrivacyPolicy.isPrivacyEnforced || top.shared),
                      (windowID == 0 || top.window.id == windowID) else {
                    return nil
                }
            }
        } else if TurboPrivacyPolicy.isPrivacyEnforced {
            guard inspector.focusProtection(pid: 0) != .protected else { return nil }
        }

        if ownMenu {
            shareableCache.invalidate()
        }
        guard let (available, ownApps) = try? await fetchShareableContent(
            onScreenWindowsOnly: false,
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

        // Use full-display capture excluding AirCue's own apps (`onlyWindow: nil`) even when
        // `ownMenu == true`, keeping 1:1 native display coordinates (`y = win.minY...`) without
        // ScreenCaptureKit's `including: [onlyWindow]` top-left shift.
        let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }

        guard let cg = try? await WindowFrames.captureNativeROI(
            display: display,
            available: available,
            onlyWindow: nil,
            excludedWindows: excluded,
            ownApps: ownApps,
            roiInDisplayPoints: roiInDisplay,
            backingScale: scale,
            ignoreBlankValidation: true,
            validate: {
                try Task.checkCancellation()
                guard CGPreflightScreenCaptureAccess(),
                      AXIsProcessTrusted(),
                      !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      !AudioInputGuard.shared.isScreenLocked else {
                    throw WindowTransition.changing
                }
            }
        ) else {
            return nil
        }

        // Post-capture TOCTOU security check
        guard !Task.isCancelled,
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        if pid > 0 {
            if let frontPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
               frontPID != pid && frontPID != ownPID {
                return nil
            }
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard inspector.focusProtection(pid: pid) == .clear,
                      inspector.focusProtection(pid: 0) != .protected else {
                    return nil
                }
            }
        }
        return NativeROICapture(image: cg, roiGlobal: alignedGlobal, backingScale: scale)
    }

    /// Lightweight zero-AX pixel capture helper for `PageReader` Tier 3 burst scroll scans
    /// (`~18ms`, bypassing 160ms AX tree BFS). Reuses full-display `WindowFrames.captureDesktop`
    /// with `onlyWindow: nil` (avoiding the 37pt `including: [onlyWindow]` offset) and crops in-memory.
    func captureFastPixelsForScan(
        pid: pid_t,
        windowBounds: CGRect,
        limit: Int = 1568,
        notBeforeNs: UInt64 = 0
    ) async throws -> (image: CGImage, luma: [UInt8], bounds: CGRect) {
        try Task.checkCancellation()
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
            throw DiveError("需要屏幕录制与辅助功能权限。")
        }
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !AudioInputGuard.shared.isScreenLocked else {
            throw WindowTransition.focusUnavailable
        }
        let ownPID = getpid()
        guard let preSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID) else {
            throw WindowTransition.focusUnavailable
        }
        let targetWinBounds = (!windowBounds.isNull && !windowBounds.isEmpty && windowBounds.width >= 32 && windowBounds.height >= 32)
            ? windowBounds
            : preSurface.window.bounds
        let refPoint = targetWinBounds.center
        let clampedLimit = max(640, limit)
        let fastDisplayID = Self.displayID(containing: refPoint) ?? CGMainDisplayID()
        let fastDisplayBounds = CGDisplayBounds(fastDisplayID)
        let fullCG: CGImage
        let hotDisplayLuma: [UInt8]?
        let captureDisplayBounds: CGRect
        if !fastDisplayBounds.isNull, !fastDisplayBounds.isEmpty,
           let hot = pullHotRingFrame(
               displayID: fastDisplayID,
               displayBounds: fastDisplayBounds,
               targetSize: Self.dimensions(fastDisplayBounds, limit: clampedLimit),
               notBeforeNs: notBeforeNs
           ) {
            fullCG = hot.image
            hotDisplayLuma = hot.luma320x200
            captureDisplayBounds = hot.bounds
        } else {
            let (available, ownApps) = try await fetchShareableContent(
                onScreenWindowsOnly: false,
                retryOnEmptyDisplays: false
            )
            guard !available.displays.isEmpty else {
                throw DiveError("未找到可采集的显示器。")
            }
            guard let display = available.displays.first(where: { $0.frame.contains(refPoint) })
                ?? available.displays.first(where: { $0.displayID == CGMainDisplayID() })
                ?? available.displays.first else {
                throw DiveError("未找到可采集的显示器。")
            }
            let excluded = available.windows.filter { $0.owningApplication?.processID == ownPID }
            let size = Self.dimensions(display.frame, limit: clampedLimit)
            captureDisplayBounds = display.frame
            if let hot = pullHotRingFrame(
                displayID: display.displayID,
                displayBounds: display.frame,
                targetSize: size,
                notBeforeNs: notBeforeNs
            ) {
                fullCG = hot.image
                hotDisplayLuma = hot.luma320x200
            } else {
                let (shot, _, limited) = try await WindowFrames.captureDesktop(
                    display: display,
                    available: available,
                    excludedWindows: excluded,
                    onlyWindow: nil,
                    ownApps: ownApps,
                    size: size
                ) {
                    try Task.checkCancellation()
                    guard CGPreflightScreenCaptureAccess(),
                          AXIsProcessTrusted(),
                          !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          !AudioInputGuard.shared.isScreenLocked else {
                        throw WindowTransition.changing
                    }
                }
                guard !TurboPrivacyPolicy.isPrivacyEnforced || !limited else {
                    throw WindowTransition.notShared
                }
                fullCG = shot
                hotDisplayLuma = nil
            }
        }
        try Task.checkCancellation()
        guard let postSurface = validateProbeSurface(requestedPID: pid, ownPID: ownPID),
              postSurface.pid == preSurface.pid,
              postSurface.window.id == preSurface.window.id,
              postSurface.bundle == preSurface.bundle else {
            throw WindowTransition.changing
        }
        let expectedSampleCount = Picture.sampleWidth * Picture.sampleHeight
        let finalCG: CGImage
        let finalBounds: CGRect
        let luma: [UInt8]
        if let cropped = Self.cropWindow(
            from: fullCG,
            displayBounds: captureDisplayBounds,
            windowBounds: targetWinBounds
        ) {
            finalCG = cropped.image
            finalBounds = cropped.bounds
            if let hotDisplayLuma,
               hotDisplayLuma.count == expectedSampleCount,
               cropped.bounds.close(to: captureDisplayBounds, tolerance: 1.0) {
                luma = hotDisplayLuma
            } else {
                luma = try Picture.luma(finalCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
            }
        } else {
            finalCG = fullCG
            finalBounds = captureDisplayBounds
            if let hotDisplayLuma, hotDisplayLuma.count == expectedSampleCount {
                luma = hotDisplayLuma
            } else {
                luma = try Picture.luma(finalCG, width: Picture.sampleWidth, height: Picture.sampleHeight)
            }
        }
        return (image: finalCG, luma: luma, bounds: finalBounds)
    }

    struct EarlyPostActionCapture: Sendable {
        let observation: Observation
        let hasFreshAX: Bool
        let capturedNs: UInt64
    }

    /// Zero-AX, zero-`fetchShareableContent()`, `1568px`-locked early post-action capture
    /// pulled strictly from `frameRing` for speculative planning while `ActionFeedback` settles.
    func captureEarlyPostActionFrame(
        matching previous: Observation,
        notBeforeNs: UInt64
    ) -> EarlyPostActionCapture? {
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked,
              (!TurboPrivacyPolicy.isPrivacyEnforced
                  || (!previous.ax.secure
                      && !previous.limitedSharing
                      && !PrivacySurfacePolicy.isEphemeralOnly(frame: previous))),
              previous.pid > 0,
              previous.pid != getpid(),
              Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.pid else {
            return nil
        }

        let refPoint: CGPoint
        if previous.windowID != 0,
           !previous.effectiveWindowBounds.isNull,
           !previous.effectiveWindowBounds.isEmpty,
           previous.effectiveWindowBounds.midX.isFinite,
           previous.effectiveWindowBounds.midY.isFinite {
            refPoint = previous.effectiveWindowBounds.center
        } else if !previous.bounds.isNull,
                  !previous.bounds.isEmpty,
                  previous.bounds.midX.isFinite,
                  previous.bounds.midY.isFinite {
            refPoint = previous.bounds.center
        } else {
            return nil
        }
        let targetDisplayID = Self.displayID(containing: refPoint) ?? CGMainDisplayID()

        guard let pulled = frameRing.pullLatestWithBounds(
            displayID: targetDisplayID,
            notBeforeNs: notBeforeNs,
            maxAgeNs: 180_000_000
        ) else {
            return nil
        }
        guard Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.pid else {
            return nil
        }
        guard pulled.capturedNs >= notBeforeNs,
              pulled.image.width > 0,
              pulled.image.height > 0,
              pulled.bounds.width > 0,
              pulled.bounds.height > 0,
              WindowFrames.hasContent(luma320x200: pulled.luma320x200) else {
            return nil
        }
        let dispAR = Double(pulled.bounds.width) / Double(pulled.bounds.height)
        let imgAR = Double(pulled.image.width) / Double(pulled.image.height)
        guard abs(imgAR / dispAR - 1.0) <= 0.02 else {
            return nil
        }

        let finalCG: CGImage
        let finalBounds: CGRect
        let finalIsDesktop: Bool
        let finalWindowBounds: CGRect?

        if !previous.isDesktop {
            guard !previous.isIsolatedUnderlay, previous.windowID != 0 else {
                return nil
            }
            let winBounds = previous.effectiveWindowBounds
            guard !winBounds.isNull, !winBounds.isEmpty,
                  winBounds.minX.isFinite, winBounds.minY.isFinite,
                  winBounds.width.isFinite, winBounds.height.isFinite else {
                return nil
            }
            let clipped = winBounds.intersection(pulled.bounds)
            guard !clipped.isNull, !clipped.isEmpty,
                  clipped.width >= 32, clipped.height >= 32,
                  clipped.close(to: winBounds, tolerance: 1.0) else {
                return nil
            }
            let sourceImage: CGImage
            let sourceBounds: CGRect
            if !clipped.close(to: pulled.bounds, tolerance: 1.0) {
                guard let cropped = Self.cropWindow(
                    from: pulled.image,
                    displayBounds: pulled.bounds,
                    windowBounds: winBounds
                ), cropped.image.width >= 16, cropped.image.height >= 16 else {
                    return nil
                }
                sourceImage = cropped.image
                sourceBounds = cropped.bounds
            } else {
                sourceImage = pulled.image
                sourceBounds = clipped
            }
            let targetSize = Self.dimensions(sourceBounds, limit: 1568)
            guard let scaled = WindowFrames.scaleCGImageFast(
                sourceImage,
                toWidth: targetSize.width,
                height: targetSize.height
            ) else {
                return nil
            }
            finalCG = scaled
            finalBounds = sourceBounds
            finalIsDesktop = false
            finalWindowBounds = sourceBounds
        } else {
            guard previous.bounds.close(to: pulled.bounds, tolerance: 1.0) else {
                return nil
            }
            let targetSize = Self.dimensions(pulled.bounds, limit: 1568)
            guard Double(pulled.image.width) >= Double(targetSize.width) * 0.9,
                  Double(pulled.image.height) >= Double(targetSize.height) * 0.9 else {
                return nil
            }
            if pulled.image.width != targetSize.width || pulled.image.height != targetSize.height {
                guard let scaled = WindowFrames.scaleCGImageFast(
                    pulled.image,
                    toWidth: targetSize.width,
                    height: targetSize.height
                ) else {
                    return nil
                }
                finalCG = scaled
            } else {
                finalCG = pulled.image
            }
            finalBounds = pulled.bounds
            finalIsDesktop = true
            finalWindowBounds = previous.windowBounds
        }

        let canReuseLuma = finalIsDesktop
            && finalCG === pulled.image
            && pulled.luma320x200.count == Picture.sampleWidth * Picture.sampleHeight
        guard let pic = try? Picture(
            finalCG,
            quality: 0.78,
            precomputedSample: canReuseLuma ? pulled.luma320x200 : nil
        ),
              WindowFrames.hasContent(luma320x200: pic.sample) else {
            return nil
        }

        // Post-pull privacy / TOCTOU checks using lightweight focus metadata only (no full AX crawl).
        guard Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == previous.pid,
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked else {
            return nil
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            let focus = inspector.focusInfo(pid: previous.pid)
            let liveTitle = focus.title?.trimmed ?? ""
            let effectiveTitle = liveTitle.isEmpty ? previous.ax.windowTitle : liveTitle
            guard inspector.focusProtection(pid: previous.pid) == .clear,
                  inspector.focusProtection(pid: 0) != .protected,
                  !focus.secure,
                  !PrivacySurfacePolicy.isEphemeralOnly(
                      bundle: previous.bundle,
                      windowTitle: effectiveTitle,
                      axSecure: focus.secure,
                      focusedRole: focus.role,
                      checkLiveSecureInput: true
                  ) else {
                return nil
            }
        }

        let obs = Observation(
            pid: previous.pid,
            bundle: previous.bundle,
            name: previous.name,
            windowID: previous.windowID,
            bounds: finalBounds,
            ax: previous.ax,
            picture: pic,
            captured: Date(),
            captureRoute: finalIsDesktop ? "SC.ring.early" : "SC.ring.early.window",
            limitedSharing: false,
            isDesktop: finalIsDesktop,
            isIsolatedUnderlay: previous.isIsolatedUnderlay,
            windowBounds: finalWindowBounds,
            capturedTicks: pulled.capturedNs
        )
        return EarlyPostActionCapture(
            observation: obs,
            hasFreshAX: false,
            capturedNs: pulled.capturedNs
        )
    }

    struct LightPostActionProbe: Sendable {
        let luma: [UInt8]
        let capturedNs: UInt64
        let focusRole: String
        let focusFrame: CGRect?
        let focusSecure: Bool
    }

    /// Lightweight ring-frame + `axFastProbeQueue` focus probe for intermediate
    /// `ActionFeedback.collect` settling polls (zero full AX BFS).
    /// Returns `nil` for window-scoped captures, unreadable/overlay focus, or title/privacy shifts
    /// so callers safely fall back to full `observe()`.
    func probeLightPostAction(
        matching before: Observation,
        notBeforeNs: UInt64
    ) async -> LightPostActionProbe? {
        guard SpeedProfile.current == .ultraFast,
              frameRing.isRunning,
              (!before.captureRoute.hasPrefix("SC.") || before.captureRoute == "SC.ring" || before.captureRoute == "SC.ring.early"),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked,
              before.isDesktop,
              before.pid > 0,
              before.pid != getpid(),
              !AppTarget.blocked(before.bundle),
              (!TurboPrivacyPolicy.isPrivacyEnforced
                  || (!before.ax.secure
                      && !before.limitedSharing
                      && !EpisodicFrameArchive.isProtectedVaultBundle(before.bundle)
                      && !PrivacySurfacePolicy.isEphemeralOnly(frame: before))),
              Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == before.pid,
              !before.bounds.isNull, !before.bounds.isEmpty,
              before.bounds.midX.isFinite, before.bounds.midY.isFinite else {
            return nil
        }

        let targetDisplayID = Self.displayID(containing: before.bounds.center) ?? CGMainDisplayID()
        guard let pulled = frameRing.pullLatestLumaWithBounds(
            displayID: targetDisplayID,
            maxAgeNs: 180_000_000,
            notBeforeNs: notBeforeNs
        ) else {
            return nil
        }
        let expectedSampleCount = Picture.sampleWidth * Picture.sampleHeight
        guard pulled.capturedNs >= notBeforeNs,
              before.bounds.close(to: pulled.bounds, tolerance: 1.0),
              pulled.luma320x200.count == expectedSampleCount,
              before.picture.sample.count == expectedSampleCount,
              WindowFrames.hasContent(luma320x200: pulled.luma320x200),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked,
              Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == before.pid else {
            return nil
        }

        let focus = await inspector.focusInfoAsync(pid: before.pid)
        guard !Task.isCancelled,
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              !AudioInputGuard.shared.isScreenLocked,
              Self.isCaptureRingSurfaceSafe(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == before.pid else {
            return nil
        }
        if TurboPrivacyPolicy.isPrivacyEnforced && focus.secure {
            return LightPostActionProbe(
                luma: [],
                capturedNs: pulled.capturedNs,
                focusRole: focus.role,
                focusFrame: focus.frame,
                focusSecure: true
            )
        }
        guard focus.readable,
              !focus.role.isEmpty,
              !["AXWebArea", "AXGroup", "AXScrollArea"].contains(focus.role) else {
            return nil
        }
        let liveTitle = focus.title?.trimmed ?? ""
        guard liveTitle == before.ax.windowTitle.trimmed else {
            return nil
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !PrivacySurfacePolicy.isEphemeralOnly(
                bundle: before.bundle,
                windowTitle: liveTitle,
                axSecure: focus.secure,
                focusedRole: focus.role,
                checkLiveSecureInput: true
            ) else {
                return nil
            }
        }
        return LightPostActionProbe(
            luma: pulled.luma320x200,
            capturedNs: pulled.capturedNs,
            focusRole: focus.role,
            focusFrame: focus.frame,
            focusSecure: false
        )
    }

    private func snapshot(pid: pid_t, bounds: CGRect) async -> AXContext {
        await inspector.snapshotAsync(pid: pid, bounds: bounds)
    }
    func hit(_ point: CGPoint, in frame: Observation) async -> AXItem? {
        let targetPID = frame.pid > 0 ? frame.pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        guard targetPID > 0 else { return nil }
        return await inspector.hitTestAsync(pid: targetPID, point: point)
    }

    /// Pure read-only AX tree warm-up at `point` off `@MainActor`.
    /// Uses `allowSystemWideFallback: false` to avoid blocking `@MainActor` and performs zero
    /// cache mutation so live pre-click TOCTOU security checks remain unaffected.
    func prewarmHit(_ point: CGPoint, in frame: Observation) async {
        guard !Task.isCancelled,
              (!TurboPrivacyPolicy.isPrivacyEnforced || (!frame.ax.secure && !frame.limitedSharing)),
              point.x.isFinite, point.y.isFinite,
              frame.bounds.contains(point) else { return }
        let targetPID = frame.pid > 0 ? frame.pid : (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        guard targetPID > 0, targetPID != getpid() else { return }
        _ = await inspector.hitTestAsync(pid: targetPID, point: point, allowSystemWideFallback: false)
    }
}

struct NativeROICapture: Sendable {
    let image: CGImage
    let roiGlobal: CGRect
    let backingScale: CGFloat
}


