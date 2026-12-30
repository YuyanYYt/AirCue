import Foundation

enum SearchEvidence {
    struct AutocompleteCheck: Equatable, Sendable {
        let canStrip: Bool
        let reason: String
        let valueLength: Int
        let selectionLocation: Int
        let selectionLength: Int
    }

    static func queryMatches(_ text:String,_ expected:String)->Bool {
        let edge=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"\u{200B}\u{FEFF}"))
        return !expected.isEmpty && text.trimmingCharacters(in:edge)==expected.trimmingCharacters(in:edge)
    }

    /// Strictly verifies that `selectedUTF16Range` covers ONLY a non-empty trailing
    /// inline-autocomplete suffix whose unselected prefix matches `expected` verbatim
    /// (no trailing space, no scheme/www expansion, no case drift, no mid-surrogate cut).
    static func inspectTrailingAutocomplete(
        value: String,
        selectedUTF16Range: CFRange?,
        expected: String
    ) -> AutocompleteCheck {
        let edge = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}"))
        let invisible = CharacterSet(charactersIn: "\u{200B}\u{FEFF}")
        let target = expected.trimmingCharacters(in: edge)
        let total = value.utf16.count
        guard let range = selectedUTF16Range else {
            return .init(canStrip: false, reason: "no_sel_range", valueLength: total, selectionLocation: -1, selectionLength: -1)
        }
        guard range.location >= 0, range.length >= 0 else {
            return .init(canStrip: false, reason: "negative_sel", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        guard range.length > 0 else {
            return .init(canStrip: false, reason: "empty_sel", valueLength: total, selectionLocation: range.location, selectionLength: 0)
        }
        guard range.location > 0 else {
            return .init(canStrip: false, reason: "full_or_leading_sel", valueLength: total, selectionLocation: 0, selectionLength: range.length)
        }
        guard range.location <= total, range.length <= total - range.location else {
            return .init(canStrip: false, reason: "oob_sel", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        guard range.length == total - range.location else {
            return .init(canStrip: false, reason: "non_trailing_sel", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        let u16Split = value.utf16.index(value.utf16.startIndex, offsetBy: range.location)
        guard let split = u16Split.samePosition(in: value) else {
            return .init(canStrip: false, reason: "split_boundary", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        guard !target.isEmpty else {
            return .init(canStrip: false, reason: "empty_query", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        let prefix = String(value[..<split]).trimmingCharacters(in: invisible)
        if prefix == target {
            return .init(canStrip: true, reason: "trailing_autocomplete", valueLength: total, selectionLocation: range.location, selectionLength: range.length)
        }
        let lowerPrefix = prefix.lowercased()
        let lowerTarget = target.lowercased()
        let reason: String
        if lowerPrefix == lowerTarget {
            reason = "case_diff"
        } else if lowerPrefix.hasPrefix("https://") || lowerPrefix.hasPrefix("http://") {
            reason = "scheme_prefix"
        } else if lowerPrefix.hasPrefix("www.") {
            reason = "www_prefix"
        } else {
            reason = "prefix_mismatch"
        }
        return .init(canStrip: false, reason: reason, valueLength: total, selectionLocation: range.location, selectionLength: range.length)
    }
    static func eligibleEditor(role:String,label:String,identifier:String,rect:CGRect,webPage:Bool=false) -> Bool {
        let hint=(label+" "+identifier).lowercased()
        if webPage {
            return ["AXTextField","AXSearchField","AXComboBox","AXTextArea"].contains(role) &&
                rect.width>=62 && (11...120).contains(rect.height) &&
                !["地址栏","address","密码","password","url","邮箱","email","登录","验证码"].contains(where:hint.contains)
        }
        return ["AXTextField","AXSearchField","AXComboBox"].contains(role) &&
            rect.width>=62 && (11...82).contains(rect.height) &&
            !["message","chat","地址","消息","发送","address","密码","password","url","评论","comment","filter","邮箱","email","登录","验证码"].contains(where:hint.contains)
    }
    static func editorContains(_ point:CGPoint,rect:CGRect)->Bool {
        rect.insetBy(dx:-2,dy:-2).contains(point)
    }
    static func searchIdentifier(_ raw:String)->Bool {
        let tokens = raw.lowercased().split { $0.isWhitespace || "_.-".contains($0) }
        return tokens.contains { ["search","searchinput","searchbox","searchfield"].contains(String($0)) }
    }
    static func matchesPrompt(_ value:String) -> Bool {
        let label=value.lowercased().trimmingCharacters(in:.whitespacesAndNewlines.union(.punctuationCharacters))
        return ["搜索","查找","搜全网","搜一搜","搜一下","检索","搜尋","尋找","搜索内容","搜索关键词","输入关键词","请输入关键词",
                "输入搜索词","输入关键字","请输入关键字","search","find","search here","enter keywords"].contains(label)
    }
    static func adjacent(_ input:CGRect,button:CGRect) -> Bool {
        let gap=button.minX-input.maxX
        return input.width>=70 && input.height>=12 && input.height<=78 && button.width<=180 &&
            button.height<=90 && abs(input.midY-button.midY)<=max(6,min(input.height,button.height)*0.4) &&
            gap >= -min(36,button.width) && gap<=max(35,input.height*1.3)
    }
    static func explicitResult(_ value:String,query:String)->Bool {
        let label=String(value.lowercased().filter{!$0.isWhitespace})
        let term=String(query.lowercased().filter{!$0.isWhitespace})
        guard !term.isEmpty,label.contains(term),isResultReport(label) else {return false}
        return ["已搜索","搜索结果","查找结果","检索结果","搜寻结果","搜尋結果","resultsfor",
                "searchresults","未找到","没有找到","找不到","无匹配","noresults"].contains(where:label.contains)
    }
    static func includesTerms(_ value:String,query:String) -> Bool {
        let terms=query.lowercased().split(whereSeparator:\.isWhitespace)
        let label=value.lowercased()
        return !terms.isEmpty && terms.allSatisfy{label.contains($0)}
    }
    private static func hasMediaMetadata(_ label:String)->Bool {
        let chars=Array(label)
        for i in chars.indices {
            if chars[i]==":", i>=1, i+2<chars.count,
               chars[i-1].isASCII && chars[i-1].isNumber,
               chars[i+1].isASCII && chars[i+1].isNumber,
               chars[i+2].isASCII && chars[i+2].isNumber {
                return true
            }
            if chars[i]=="·" || chars[i]=="•" {
                var j=i+1
                while j<chars.count && chars[j].isWhitespace { j+=1 }
                if j<chars.count { return true }
            }
            if chars[i]=="次", i>=1, i+2<chars.count,
               chars[i+1]=="播", chars[i+2]=="放",
               chars[i-1].isASCII && chars[i-1].isNumber {
                return true
            }
        }
        return false
    }
    static func confirmedRows(_ items:[AXItem],query:String) -> Bool {
        // A suggestion list can contain the query many times. Require two
        // distinct content rows with actions, not bare text or completions.
        let rows=items.filter { item in
            guard item.canPress,["AXLink","AXButton","AXMenuButton"].contains(item.role),
                  item.frame.height>=12,item.frame.height<=160,
                  isResultReport(item.label),includesTerms(item.label,query:query) else {return false}
            return PlaybackIntent.isControl(item) ||
                (item.label.count>=query.count+4 && hasMediaMetadata(item.label))
        }
        guard let first=rows.first else {return false}
        return rows.dropFirst().contains{$0.label != first.label && abs($0.frame.midY-first.frame.midY)>18}
    }
    static func noMatches(_ text:String)->Bool {
        let s=text.lowercased()
        return ["没有找到","未找到","没有搜索结果","暂无结果","无搜索结果","没有匹配","无匹配","未显示","没有显示","未看到","没有看到","no results","no matches"].contains(where:s.contains)
    }
    static func isResultReport(_ text:String)->Bool {
        let s=text.lowercased()
        guard !s.isEmpty else {return false}
        return !["最近搜索","历史搜索","搜索历史","搜索记录","热搜榜","搜索建议","联想词","联想下拉","正在搜索","加载中","猜你想搜",
                 "仍在加载","尚未加载","未显示结果","未看到结果","recent searches","search history",
                 "suggestions"].contains(where:s.contains)
    }
}

enum ClickRequest {
    enum SpatialRegion: Equatable, Sendable {
        case any, left, right, top, bottom
        func subrect(of bounds: CGRect) -> CGRect {
            switch self {
            case .any:
                return bounds
            case .left:
                return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width * 0.45, height: bounds.height)
            case .right:
                return CGRect(x: bounds.minX + bounds.width * 0.55, y: bounds.minY, width: bounds.width * 0.45, height: bounds.height)
            case .top:
                return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: bounds.height * 0.42)
            case .bottom:
                return CGRect(x: bounds.minX, y: bounds.minY + bounds.height * 0.58, width: bounds.width, height: bounds.height * 0.42)
            }
        }
        func contains(_ point: CGPoint, in bounds: CGRect) -> Bool {
            subrect(of: bounds).contains(point)
        }
    }

    private static func stripScopedAppPrefix(_ rest: String) -> String {
        let clickVerbs = ["点击一下","点一下","点击","单击","点开","click "]
        if clickVerbs.contains(where: rest.hasPrefix) || rest.hasPrefix("点") { return rest }
        for loc in ["里面","里边","里","中","上"] {
            for verb in clickVerbs {
                if let range = rest.range(of: loc + verb) {
                    let head = String(rest[..<range.lowerBound]).trimmed
                    if !head.isEmpty, head.count <= 24,
                       !["，",",","。","；",";","搜索","输入","打开","播放","发送","然后","接着"].contains(where: head.contains) {
                        return String(rest[range.lowerBound...].dropFirst(loc.count)).trimmed
                    }
                }
            }
        }
        return rest
    }

    static func namedTarget(_ goal: String) -> (name: String, region: SpatialRegion)? {
        let command = AppTarget.launchText(goal)
        let scopedRest = stripScopedAppPrefix(command.rest)
        guard !command.explicit, isSingle(goal),
              let verb = ["点击一下","点一下","点击","单击","点开","点","click "].first(where: scopedRest.hasPrefix)
        else { return nil }
        var raw = String(scopedRest.dropFirst(verb.count)).trimmed
        var region: SpatialRegion = .any
        let regionPrefixes: [(prefixes: [String], region: SpatialRegion)] = [
            (["左侧栏里的","侧边栏里的","左侧栏的","侧边栏的","左侧的","左边的","左栏的","侧栏的","左侧栏","侧边栏","左侧","左边","左栏","侧栏"], .left),
            (["右侧栏的","右侧的","右边的","右栏的","右侧","右边","右栏"], .right),
            (["顶部栏的","顶栏的","顶部的","顶部栏","顶栏","顶部"], .top),
            (["底部栏的","底栏的","底部的","底部栏","底栏","底部"], .bottom),
            (["上面的","上方的","下面的","下方的","上面","上方","下面","下方"], .any),
        ]
        for entry in regionPrefixes {
            if let matched = entry.prefixes.first(where: { raw.hasPrefix($0) }) {
                region = entry.region
                raw = String(raw.dropFirst(matched.count)).trimmed
                break
            }
        }
        // Relational section qualifiers like "谷歌下面的“重要”" or "个人收藏里的收件箱" must be grounded
        // visually in context by the VLM rather than matched blindly against a flat label list.
        if ["下面的","上面的","下方的","上方的","里面的","里边的","下的","里的"].contains(where: { raw.contains($0) }) {
            return nil
        }
        for lead in ["这个","那个","一下"] where raw.hasPrefix(lead) && raw.count > lead.count {
            raw = String(raw.dropFirst(lead.count)).trimmed
        }
        let quotes = CharacterSet(charactersIn: "“”「」\"'‘’")
        raw = raw.trimmingCharacters(in: quotes).trimmed
        for suffix in ["这个按钮","那个按钮","按钮","选项","标签页","标签","菜单","图标","栏目","入口","吧","一下","啊"] {
            if raw.count > suffix.count && raw.hasSuffix(suffix) {
                raw = String(raw.dropLast(suffix.count)).trimmingCharacters(in: quotes).trimmed
                break
            }
        }
        guard !raw.isEmpty,
              !["这里","那里","这个","那个","它","他","她"].contains(raw),
              !containsOrdinal(raw),
              !isExplicitWindowButtonCommand(command.rest)
        else { return nil }
        return (raw, region)
    }

    /// Only an exact single match is a local action. Never infer a target
    /// from a substring, a button's ordinal, or a previous observation.
    static func namedButton(_ goal:String,in items:[AXItem],bounds:CGRect?=nil)->AXItem? {
        guard let target = namedTarget(goal) else { return nil }
        let matches=items.filter{item in
            guard item.canPress && !item.windowControl &&
                  ["AXButton","AXTab","AXRadioButton","AXLink","AXCheckBox","AXSwitch"].contains(item.role) &&
                  item.label.trimmed.localizedCaseInsensitiveCompare(target.name) == .orderedSame
            else { return false }
            if let bounds {
                return target.region.contains(item.frame.center, in: bounds)
            }
            return true
        }
        return matches.count==1 ? matches.first:nil
    }
    private static func isOrdinalDigit(_ c:Character)->Bool {
        "一二三四五六七八九十0123456789".contains(c)
    }
    private static func containsOrdinal(_ text:String)->Bool {
        var idx=text.startIndex
        while idx<text.endIndex {
            if text[idx]=="第" {
                let next=text.index(after:idx)
                if next<text.endIndex && isOrdinalDigit(text[next]) {return true}
            }
            idx=text.index(after:idx)
        }
        return false
    }
    private static func hasOrdinalActionPrefix(_ text:String)->Bool {
        let verbs=["点击","点开","单击","点一下","播放","选择"]
        var idx=text.startIndex
        while idx<text.endIndex {
            let sub=text[idx...]
            if let v=verbs.first(where:sub.hasPrefix) {
                let after=sub.dropFirst(v.count).drop(while:\.isWhitespace)
                if after.hasPrefix("第"),let d=after.dropFirst().first,isOrdinalDigit(d) {return true}
            }
            idx=text.index(after:idx)
        }
        return false
    }
    private static func isExplicitWindowButtonCommand(_ text:String)->Bool {
        let lower=text.lowercased()
        let compact=lower.filter { !$0.isWhitespace }
        let negations=["不要点红绿灯","别点红绿灯","不用点红绿灯","不要点击红绿灯","别点击红绿灯","不用点击红绿灯",
                       "不要点左上角","别点左上角","不用点左上角","不要点击左上角","别点击左上角","不用点击左上角",
                       "don't click traffic light","do not click traffic light",
                       "don't click the traffic light","do not click the traffic light"]
        if negations.contains(where:{ lower.contains($0) || compact.contains($0) }) {
            return false
        }
        let relationalTargets=["红绿灯下面","红绿灯下方","红绿灯底下","红绿灯旁边","红绿灯右边","红绿灯右侧",
                               "红绿灯的下面","红绿灯的下方","红绿灯的底下","红绿灯的旁边","红绿灯的右边","红绿灯的右侧",
                               "左上角下面","左上角下方","左上角底下","左上角旁边",
                               "左上角的下面","左上角的下方","左上角的底下","左上角的旁边",
                               "below the traffic light","under the traffic light","next to the traffic light"]
        if relationalTargets.contains(where:{ lower.contains($0) || compact.contains($0) }) {
            return false
        }
        if ["关闭","关掉","关了","关上","还没关","没关","退出","最小化","最大化","缩放窗口","进入全屏","退出全屏","全屏",
            "close","minimise","minimize","maximise","maximize","full screen","quit"].contains(where:lower.contains) {
            return true
        }
        let nonChromeNouns=["购买","商品","提交","确认","返回","筛选","搜索","小红书","弹窗"]
        if !nonChromeNouns.contains(where:lower.contains) {
            if ["红绿灯","窗口按钮","窗口控制","traffic light","traffic-light","window button","window control"]
                .contains(where:lower.contains) {
                return true
            }
            let chromeAnchors=["左上角","top left","top-left","窗口顶部","窗口左上角"]
            let chromeButtons=["红色按钮","黄色按钮","绿色按钮","红按钮","黄按钮","绿按钮",
                               "小红点","小黄点","小绿点","红色圆点","黄色圆点","绿色圆点",
                               "红点","黄点","绿点","红灯","黄灯","绿灯",
                               "关闭按钮","最小化按钮","全屏按钮","缩放按钮",
                               "red button","yellow button","green button",
                               "close button","minimize button","zoom button"]
            if chromeAnchors.contains(where:lower.contains),
               chromeButtons.contains(where:lower.contains) {
                return true
            }
        }
        var r=text[...]
        if let verb=["点一下","点击","单击","按下","点"].first(where:r.hasPrefix) {
            r=r.dropFirst(verb.count).drop(while:\.isWhitespace)
        }
        if r.hasPrefix("左上角的") {r=r.dropFirst(4)}
        else if r.hasPrefix("左上角") {r=r.dropFirst(3)}
        if r.hasPrefix("窗口的") {r=r.dropFirst(3)}
        else if r.hasPrefix("窗口") {r=r.dropFirst(2)}
        let targets=["关闭按钮","关闭窗口","关闭当前窗口","最小化","最大化","缩放窗口",
                     "进入全屏","退出全屏","全屏","close window","minimise","minimize",
                     "maximise","maximize","full screen"]
        return targets.contains(where:r.hasPrefix)
    }
    private static func isSingleExplicitResultOrdinal(_ s:String)->Bool {
        guard s.hasPrefix("第") else {return false}
        var rest=s.dropFirst()
        let before=rest.count
        rest=rest.drop(while:isOrdinalDigit)
        guard rest.count<before else {return false}
        if let unit=rest.first,"个条项".contains(unit) {rest=rest.dropFirst()}
        if let noun=["搜索结果","结果","网站","链接","选项","网页","条目"].first(where:rest.hasPrefix) {
            rest=rest.dropFirst(noun.count)
        }
        return rest.isEmpty
    }
    static func invalidTarget(goal:String,ordinal:Bool,point:CGPoint,bounds:CGRect,isWindowButton:Bool)->Bool {
        if ordinal && navigationArea(point,bounds:bounds) {return true}
        guard isWindowButton else {return false}
        let text=AppTarget.launchText(goal).rest.lowercased()
        return ordinal || !isExplicitWindowButtonCommand(text)
    }
    static func ordinal(_ goal:String)->Bool {
        let effective=CommandPlan.steps(goal,apps:[]).first ?? goal
        let text=AppTarget.launchText(effective).rest
        // Episode numbers identify labels in a picker, independent of
        // visible row order and accessibility element numbers.
        guard !["窗口","标签页","选项卡","最小化","最大化","关闭","全屏","退出","输入","发送"].contains(where:text.contains),
              !isExplicitWindowButtonCommand(text),
              !text.hasSuffix("多集"),!text.hasSuffix("多话"),SearchSequence.episodeLabel(effective)==nil else {return false}
        // If a real prerequisite search verb precedes the ordinal ("搜索A，然后点击第4个"), do not block top search/address bars before searching.
        if let vIdx=SearchSyntax.firstVerb(in:text),let oIdx=text.firstIndex(of:"第"),vIdx<oIdx {
            return false
        }
        return containsOrdinal(text) && (isSingle(effective) || PlaybackIntent.isFirst(effective) || hasOrdinalActionPrefix(text))
    }
    static func navigationArea(_ point:CGPoint,bounds:CGRect)->Bool {
        // Window traffic lights and toolbar rows cannot be content results.
        let top=point.y-bounds.minY
        return top<min(42,bounds.height*0.08) || (point.x-bounds.minX<105 && top<55)
    }
    // Only direct, single-target clicks end after a single activation. Leave
    // multi-step goals, double clicks and explicit app switches to the planner.
    static func isSingle(_ goal:String) -> Bool {
        let s=AppTarget.launchText(goal)
        guard s.rest.count<=55,!s.rest.isEmpty else {return false}
        if s.explicit {
            return goal.contains("打开") && isSingleExplicitResultOrdinal(s.rest)
        }
        var text=stripScopedAppPrefix(s.rest)
        if text.hasPrefix("我们") || text.hasPrefix("咱们") {
            text=String(text.dropFirst(2))
            if text.hasPrefix("再") {text=String(text.dropFirst())}
        }
        for suffix in ["浏览一下这个页面","浏览一下这个网页","浏览一下该页面","浏览一下该网页","浏览一下页面","浏览一下网页"] where text.hasSuffix(suffix) {
            let before=String(text.dropLast(suffix.count)).trimmingCharacters(in:.whitespaces)
            if before.hasSuffix("，") || before.hasSuffix(",") {
                text=String(before.dropLast())
            }
            break
        }
        let nonSingleCompounds=["点播","点歌","点餐","点菜","点外卖","点评","点单"]
        guard !nonSingleCompounds.contains(where:text.hasPrefix) else {return false}
        let verbs=["点击一下","点一下","点击","单击","点开","点","click "]
        let tail:String
        if let verb=verbs.first(where:text.hasPrefix) {tail=String(text.dropFirst(verb.count)).trimmed}
        else if text.hasPrefix("选择第") || text.hasPrefix("选第") {tail=text}
        else {return false}
        return !tail.isEmpty && !["，",",","；",";","。","然后","接着","再点","两次","三次","双击","两下","三下",
            "和","并","依次","分别","全部","每一","输入","拖动","打开后","之后","以后","的同时","发给","再发","一下再","再选"]
             .contains(where:tail.contains)
    }
}

/// Keep action boundaries outside dictated text, including nested book titles.
/// Field names are locations, so "搜索框里搜索" contains only one search verb.
enum SearchSyntax {
    static let fields=["搜索输入框","搜索框","搜索栏","搜索条","查找框","检索框","输入框","对话框"]
    static let places=["里面","里边","上面","中","里","内","上"]
    static let verbs=["搜索一下","查找一下","找一下","搜一下","搜索","搜一搜","检索","查找","搜","search for ","search "]
    private static let nouns=fields+["搜索引擎"]
    private static let pairs:[Character:Character]=["“":"”","「":"」","『":"』","《":"》","\"":"\"","‘":"’"]
    static func balanced(_ value:String)->Bool {
        var stack=[Character]()
        for c in value {
            if c==stack.last {stack.removeLast()}
            else if let close=pairs[c] {stack.append(close)}
            else if pairs.values.contains(c) {return false}
        }
        return stack.isEmpty
    }
    static func fieldOwner(_ raw:String)->String? {
        var text=raw.trimmed
        if let place=places.first(where:text.hasSuffix) {text=String(text.dropLast(place.count)).trimmed}
        guard let field=fields.first(where:text.hasSuffix) else {return nil}
        text=String(text.dropLast(field.count)).trimmed
        if text.hasSuffix("的") {text=String(text.dropLast()).trimmed}
        return text
    }
    static func firstVerb(in text:String)->String.Index? {
        var rest=text[...]
        while !rest.isEmpty {
            if let field=nouns.first(where:rest.hasPrefix) {
                rest=rest.dropFirst(field.count)
                continue
            }
            if let c=rest.first,pairs[c] != nil {return nil}
            if verbs.contains(where:rest.hasPrefix) || rest.prefix(7).lowercased()=="search " {return rest.startIndex}
            rest=rest.dropFirst()
        }
        return nil
    }
}

struct SearchSequence: Equatable {
    let command:SearchCommand
    let followUp:String?
    /// Only a specific requested episode is a label. A count, range, quote,
    /// or an approximate number must stay in the original instruction.
    static func episodeLabel(_ goal:String)->String? {
        var raw=SpokenPrefix.clean(goal).trimmingCharacters(in:.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。！!")))
        let tailParticles = CharacterSet(charactersIn: "吧啊呢呀哦呗哈")
        while let last = raw.unicodeScalars.last, tailParticles.contains(last) {
            raw.removeLast()
        }
        guard raw.hasSuffix("集") || raw.hasSuffix("话"),SearchSyntax.balanced(raw) else {return nil}
        let request=AppTarget.launchText(raw.hasPrefix("并且") ? String(raw.dropFirst(2)).trimmed:raw)
        var phrase=String(request.rest.filter{!$0.isWhitespace}.dropLast())
        if phrase.hasPrefix("的第") {phrase=String(phrase.dropFirst())}
        let media=["我需要看","我想看","我要看","帮我看","给我看","替我看","想看","要看","帮我放","给我放","播放一下","点播","播放","观看","点开","点击","选择","切换到","跳到","跳转到","选","放","看"]
        let verb=media.first(where:phrase.hasPrefix)
        if let verb {
            phrase=String(phrase.dropFirst(verb.count))
            let hesitationTrim=CharacterSet(charactersIn:"，, ")
            phrase=phrase.trimmingCharacters(in:hesitationTrim)
            for filler in ["呃","嗯","那个"] where phrase.hasPrefix(filler) {
                let after=String(phrase.dropFirst(filler.count)).trimmingCharacters(in:hesitationTrim)
                if after.contains("第") {phrase=after;break}
            }
        }
        let blockedTitleTokens=["搜索","输入","然后","回复","发给","点击","不要","取消","到","至","，",","]
        if let marker=phrase.lastIndex(of:"第") {
            let title=String(phrase[..<marker])
            guard title.isEmpty || ((verb != nil || request.explicit) && !title.contains("第") &&
                !blockedTitleTokens.contains(where:title.contains)) else {return nil}
            phrase=String(phrase[phrase.index(after:marker)...])
        } else if verb==nil {
            return nil
        } else {
            // Support spoken "<title><number>集" without "第" (e.g. "我想看名侦探柯南一千一百集")
            // while still rejecting ranges/counts like "1200到1210集" or "一共十集".
            let numChars = Set("0123456789０１２３４５６７８９零〇一二两三四五六七八九十百千万")
            if let split = phrase.lastIndex(where: { !numChars.contains($0) }) {
                let title = String(phrase[...split])
                let tail = String(phrase[phrase.index(after: split)...])
                let countMarkers = blockedTitleTokens + ["多","共","一共","总计","全","看了","更新","大约","大概","左右","约"]
                if !tail.isEmpty, !countMarkers.contains(where: title.contains) {
                    phrase = tail
                }
            }
        }
        guard !phrase.isEmpty,phrase.count<=12 else {return nil}
        let digits=phrase.compactMap(\.wholeNumberValue)
        if digits.count==phrase.count,digits.allSatisfy({(0...9).contains($0)}) {
            let value=digits.reduce(0){$0*10+$1}
            return (1...999999).contains(value) ? String(value):nil
        }
        // NumberFormatter accepts partial input. Require an exact round trip
        // while normalizing '〇' (U+3007) and '零' for episodes containing zero (e.g. 第二百零五集).
        let spoken=phrase.replacingOccurrences(of:"两",with:"二")
        let format=NumberFormatter()
        format.locale=Locale(identifier:"zh_CN")
        format.numberStyle = .spellOut
        guard let n=format.number(from:spoken),(1...999999).contains(n.intValue),
              let formatted=format.string(from:n),
              formatted.replacingOccurrences(of:"〇",with:"零")==spoken.replacingOccurrences(of:"〇",with:"零") else {return nil}
        return String(n.intValue)
    }

    private static let sepPunct:Set<Character> = ["，",",","。","；",";"]
    private static let sepConnectors = ["接下来","然后","接着","并且","再","并"]
    private static let sepOptionalLead = ["然后","接着","并且","再"]
    private static let sepFollowVerbs = [
        "我需要看","我想看","我要看","帮我看","给我看","替我看","想看","要看",
        "点一下","打开第","选择第","点击","点开","单击","选第","播放","点播","观看","看第"
    ]

    private static func findFollowUpBoundary(in goal:String)->Range<String.Index>? {
        var i=goal.startIndex
        while i<goal.endIndex {
            let sub=goal[i...]
            var after:Substring?
            if let ch=sub.first,sepPunct.contains(ch) {
                after=sub.dropFirst().drop(while:\.isWhitespace)
            } else if let conn=sepConnectors.first(where:sub.hasPrefix) {
                after=sub.dropFirst(conn.count)
            }
            if let after {
                var check=after
                if let lead=sepOptionalLead.first(where:check.hasPrefix) { check=check.dropFirst(lead.count) }
                if check.hasPrefix("帮我") { check=check.dropFirst(2) }
                if sepFollowVerbs.contains(where:check.hasPrefix) {
                    return i..<after.startIndex
                }
            }
            i=goal.index(after:i)
        }
        return nil
    }

    /// Parses single-clause watch/play requests carrying both a series title and an episode target
    /// (e.g. "我想看名侦探柯南的第六百三十一集", "打开优酷视频，我要看《名侦探柯南》第631集")
    /// into a deterministic search for the pure title followed by episode selection.
    private static func parseDirectWatchEpisode(_ goal:String,target:AppTarget)->Self? {
        let trim=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。！？；;!"))
        var s=SpokenPrefix.clean(goal).trimmingCharacters(in:trim)
        guard SearchSyntax.balanced(s),
              !["输入","写入","发送","回复","发给","不要","取消","搜索"].contains(where:s.contains) else {return nil}
        @discardableResult func strip(_ choices:[String])->Bool {
            for token in choices.sorted(by:{$0.count>$1.count}) {
                if let r=s.range(of:token,options:[.anchored,.caseInsensitive]) {
                    s=String(s[r.upperBound...]).trimmingCharacters(in:trim)
                    return true
                }
            }
            return false
        }
        func politeness() {
            for _ in 0..<5 {
                if !strip(["接下来","接着","然后","现在","再","并且","并","麻烦你","请你","请","麻烦","替我","帮我","给我"]) {break}
            }
        }
        politeness()
        let saved=s
        if strip(["打开一下","打开","切换到","切到","在","使用","用","进入","去"]) {
            strip(["我的"])
            if strip(target.aliases.filter{$0.count>=2}) {
                strip(["应用程序","应用","软件","客户端","桌面版","播放器","浏览器","视频","音乐","app"])
                strip(["里面","中","里","上"])
                politeness()
            } else {
                s=saved
            }
        }
        let watchVerbs=["我需要看","我想看","我要看","帮我看","给我看","替我看","想看","要看",
                        "帮我播放","我要播放","我想播放","播放一下","点播","播放","观看","看"]
        guard strip(watchVerbs) else {return nil}
        for _ in 0..<3 {
            var stripped=false
            if s.hasPrefix("一下") {s=String(s.dropFirst(2)).trimmingCharacters(in:trim);stripped=true}
            if s.hasPrefix("我的"),s.count>4 {s=String(s.dropFirst(2)).trimmingCharacters(in:trim);stripped=true}
            if s.hasPrefix("呃") || s.hasPrefix("嗯") {s=String(s.dropFirst()).trimmingCharacters(in:trim);stripped=true}
            if !stripped {break}
        }
        guard (s.hasSuffix("集") || s.hasSuffix("话")),let marker=s.lastIndex(of:"第") else {return nil}
        let epTail=String(s[marker...])
        guard let epNum=episodeLabel("播放"+epTail) else {return nil}
        var rawTitle=String(s[..<marker]).trimmingCharacters(in:trim)
        if rawTitle.hasSuffix("的") || rawTitle.hasSuffix("里") || rawTitle.hasSuffix("中") {
            rawTitle=String(rawTitle.dropLast()).trimmingCharacters(in:trim)
        }
        if rawTitle.hasPrefix("《") && rawTitle.hasSuffix("》") && rawTitle.count>=3 {
            let inner=rawTitle.dropFirst().dropLast()
            if !inner.contains("《") && !inner.contains("》") {rawTitle=String(inner)}
        }
        let cleanTitle=rawTitle.trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"「」“”\"")))
        guard !cleanTitle.isEmpty,cleanTitle.count<=60,!cleanTitle.contains("第"),
              !["然后","接着","点击","点开"].contains(where:cleanTitle.contains) else {return nil}
        return .init(command:SearchCommand(query:cleanTitle),followUp:"播放第\(epNum)集")
    }

    static func parse(_ goal:String,target:AppTarget,allowImplicitWatch:Bool=true)->Self? {
        // Match an explicit action boundary, never words inside quoted input.
        if let boundary=Self.findFollowUpBoundary(in:goal) {
            let prefix=String(goal[..<boundary.lowerBound])
            let tail=String(goal[boundary.upperBound...]).trimmed
            let follow=tail.hasPrefix("并且") ? String(tail.dropFirst(2)).trimmed:tail
            let words=AppTarget.launchText(follow)
            let play=PlaybackIntent.isFirst(follow) || episodeLabel(follow) != nil ||
                (!words.explicit && ["播放","播放它","播放这个"].contains(words.rest))
            if SearchSyntax.balanced(prefix),SearchSyntax.balanced(tail),ClickRequest.isSingle(tail) || play,
               let search=SearchCommand.parse(prefix,target:target) {
                return .init(command:search,followUp:tail)
            }
        }
        if let direct=SearchCommand.parse(goal,target:target) {
            return Self(command:direct,followUp:nil)
        }
        return allowImplicitWatch ? parseDirectWatchEpisode(goal,target:target) : nil
    }
}

/// One explicit query in any app. Multi-step or ambiguous requests are left
/// intact for the planner. No application names or providers are assumed.
struct SearchCommand:Equatable,Sendable {
    private static let mediaNouns = ["电视剧","电影","影片","作品","歌曲","音乐","小说","文章","视频","剧","歌","书"]
    private static func stripQuotedMediaSuffix(_ s:String)->String {
        guard let close=s.lastIndex(of:"》"),let open=s[..<close].lastIndex(of:"《"),
              !s[s.index(after:open)..<close].contains("《") else { return s }
        let tail=s[s.index(after:close)...].drop(while:\.isWhitespace)
        guard let dem=tail.first,dem=="这" || dem=="那" else { return s }
        let afterDem=tail.dropFirst()
        guard let unit=afterDem.first,"部个首本篇条".contains(unit) else { return s }
        let noun=String(afterDem.dropFirst())
        guard mediaNouns.contains(noun) else { return s }
        return String(s[...close])
    }
    private static func splitPossessiveTitle(_ s:String)->String {
        guard s.hasSuffix("》"),let open=s.firstIndex(of:"《") else { return s }
        let title=s[s.index(after:open)..<s.index(before:s.endIndex)]
        guard !title.isEmpty,!title.contains("《"),!title.contains("》") else { return s }
        let before=String(s[..<open]).trimmed
        guard before.hasSuffix("的") else { return s }
        let owner=String(before.dropLast())
        let forbidden=CharacterSet(charactersIn:"《》“”「」\"")
        guard (1...42).contains(owner.count),owner.rangeOfCharacter(from:forbidden)==nil else { return s }
        return owner + " " + String(title)
    }
    let query:String
    static func parse(_ goal:String,target:AppTarget)->Self? {
        let trim=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"，,。！？；;"))
        var s=SpokenPrefix.clean(goal).trimmingCharacters(in:trim)
        @discardableResult func strip(_ choices:[String])->Bool {
            for token in choices.sorted(by:{$0.count>$1.count}) {
                if let r=s.range(of:token,options:[.anchored,.caseInsensitive]) {
                    s=String(s[r.upperBound...]).trimmingCharacters(in:trim)
                    return true
                }
            }
            return false
        }
        func politeness() {
            for _ in 0..<5 {
                if !strip(["接下来","接着","然后","现在","再","并且","并","麻烦你","请你","请","麻烦","please ",
                           "你来","你","能不能","能否","试着","尝试一下","尝试","试试","替我","帮我","给我"]) {break}
            }
        }
        politeness()
        let original=s
        strip(["打开一下","打开","切换到","切到","在","使用","用","进入","去"])
        strip(["我的"])
        if strip(target.aliases.filter{$0.count>=2}) {
            strip(["应用程序","应用","软件","客户端","桌面版","播放器","浏览器","视频","app"])
            strip(["里面","中","里","上"])
            politeness()
        } else {s=original}
        if let verb=SearchSyntax.firstVerb(in:s),verb != s.startIndex {
            var location=String(s[..<verb]).trimmingCharacters(in:trim)
            for _ in 0..<4 {
                guard let suffix=["然后","去","再","帮我","请你","给我"].first(where:location.hasSuffix) else {break}
                location=String(location.dropLast(suffix.count)).trimmingCharacters(in:trim)
            }
            if let owner=SearchSyntax.fieldOwner(location),owner.isEmpty || owner=="在" {
                s=String(s[verb...])
            }
        }
        strip(["去"])
        guard SearchSyntax.balanced(s),strip(SearchSyntax.verbs) else {return nil}
        if s.hasPrefix("索框") || s.hasPrefix("框") || s.hasPrefix("一下") {return nil}
        if s.hasSuffix("吧"),s.count>=3 {s.removeLast()}
        if s.count>=4,s.hasPrefix("呃") {s.removeFirst()}
        guard !s.isEmpty,s.count<=120,s.redacted==s,!s.contains(where:\.isNewline),
              !["然后","接着","再帮我","再打开","并且","不要","再点","并","接下来","是否","？","；",";","，",",","点击","再输入","再选择"].contains(where:s.contains) else {return nil}
        // Narrow, unquoted "a song by X" requests target the artist.
        // Explicitly quoted titles and direct web queries retain their text.
        if !target.webCapable {
            let forbidden=CharacterSet(charactersIn:"《》“”「」\"的")
            if s.hasPrefix("一首") && (s.hasSuffix("的歌") || s.hasSuffix("的歌曲")) {
                let dropTail=s.hasSuffix("的歌曲") ? 3:2
                let inner=String(s.dropFirst(2).dropLast(dropTail))
                if (1...30).contains(inner.count),inner.rangeOfCharacter(from:forbidden)==nil {s=inner}
            } else if s.hasSuffix("的一首歌") || s.hasSuffix("的一首歌曲") {
                let dropTail=s.hasSuffix("的一首歌曲") ? 5:4
                let inner=String(s.dropLast(dropTail))
                if (1...30).contains(inner.count),inner.rangeOfCharacter(from:forbidden)==nil {s=inner}
            }
        }
        // Spoken possessives around a quoted title are not part of the entity.
        // Respect an explicitly quoted literal, including all punctuation in it.
        s=Self.stripQuotedMediaSuffix(s)
        s=Self.splitPossessiveTitle(s)
        if s.hasPrefix("《") && s.hasSuffix("》") && s.count>=3 {
            let inner=s.dropFirst().dropLast()
            if !inner.contains("《") && !inner.contains("》") {s=String(inner)}
        }
        let text=s.trimmingCharacters(in:CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"「」“”\"")))
        return text.isEmpty ? nil:.init(query:text)
    }
}

struct AddressedControl:Equatable,Sendable {
    let frame:CGRect
    let tag:Int
    var visuallySelected=false
    var pageBounds:CGRect?=nil
    func sameEditor(_ other:Self) -> Bool {
        tag==other.tag && overlapsEditor(other)
    }
    func sameRowAfterFocus(_ other:Self)->Bool {
        guard tag==other.tag,abs(frame.midY-other.frame.midY)<max(8,min(frame.height,other.frame.height)/2) else {return false}
        let common=frame.intersection(other.frame)
        return !common.isNull && common.width>=min(frame.width,other.frame.width)*0.45
    }
    // Completion lists and clear buttons resize the field during typing.
    // Match its overlapping editing region, never a list entry in another row.
    func overlapsEditor(_ other:Self) -> Bool {
        let a=frame,b=other.frame
        let overlap=a.intersection(b)
        guard !overlap.isNull,min(a.width,b.width)>0,min(a.height,b.height)>0 else {return false}
        return overlap.width>=min(a.width,b.width)*0.68 &&
            overlap.height>=min(a.height,b.height)*0.58 &&
            abs(a.midY-b.midY)<=max(10,min(a.height,b.height)*0.45)
    }
}

/// macOS browser conventions. No specific browser, search engine, or site is
/// required. Only address-bar searches with plain text use the local path.
enum BrowserSearch {
    static func addressShape(label:String,identifier:String,rect:CGRect,in bounds:CGRect,
                             toolbar:Bool,afterShortcut:Bool) -> Bool {
        guard bounds.contains(rect.center),rect.width>=112,rect.height<=90,
              rect.midY-bounds.minY<=min(185,max(105,bounds.height*0.25)) else {return false}
        let name=(label+" "+identifier).lowercased()
        if ["地址","网址","智能搜索","address","location bar","url","omnibox","smart search","unifiedfield"]
            .contains(where:name.contains) {return true}
        return afterShortcut && toolbar && (name.trimmed.isEmpty || ["search","搜索"].contains(where:name.contains))
    }
    static func blankTitle(_ title:String)->Bool {
        let t=title.lowercased().trimmed
        return ["新标签页","新建标签页","新建标签","起始页","空白页","无标题","new tab","start page","about:blank","blank page","untitled"]
            .contains {t==$0 || t.hasPrefix($0+" - ") || t.hasPrefix($0+" — ")}
    }
    private static func hasURIPrefix(_ query: String) -> Bool {
        let s = query.drop(while: \.isWhitespace)
        guard let first = s.first else { return false }
        if first == "/" || s.hasPrefix("~/") { return true }
        guard first.isASCII && first.isLetter else { return false }
        for ch in s.dropFirst() {
            if ch == ":" { return true }
            let valid = (ch.isASCII && (ch.isLetter || ch.isNumber)) || "+.-".contains(ch)
            if !valid { return false }
        }
        return false
    }
    static func plainQuery(_ query:String) -> Bool {
        !query.isEmpty && query.count<=120 && query==query.redacted &&
        query.rangeOfCharacter(from:.controlCharacters)==nil &&
        !Self.hasURIPrefix(query)
    }
    static func resultTitle(_ title:String,contains query:String)->Bool {
        func normalized(_ s:String)->String {String(s.lowercased().filter{!$0.isWhitespace})}
        let term=normalized(query)
        return !term.isEmpty && !blankTitle(title) && normalized(title).contains(term)
    }
}
