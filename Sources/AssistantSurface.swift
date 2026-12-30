import Foundation
import CoreGraphics

/// An assistant-only turn never authorizes acting on an app, even when there
/// is an older task waiting for what looks like a short confirmation.
enum AssistantSurface: Equatable {
    case circle, circleLead, circleFollowUp, conversation

    private static let trimmings = CharacterSet(charactersIn: "，,。！？!?.、")
    private static func core(_ raw: String) -> String {
        var s = SpokenPrefix.stripLeadingFillers(raw)
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: trimmings)
        let courtesies = [
            "然后", "接着", "请问", "请你", "请", "麻烦你", "麻烦",
            "你能不能", "你可不可以", "能不能", "可不可以", "你可以",
            "帮我", "给我", "你", "先", "再"
        ]
        while let word = courtesies.first(where: { word in
            guard s.hasPrefix(word) else { return false }
            if word == "你" {
                let after = s.dropFirst()
                if after.isEmpty || ["的", "是", "叫", "为", "怎", "咋", "现", "目", "有", "会", "都", "还", "最", "能", "刚", "老", "总", "一"].contains(where: after.hasPrefix) {
                    return false
                }
            }
            return true
        }) {
            s.removeFirst(word.count)
            s = s.trimmingCharacters(in: trimmings)
        }
        return s
    }

    // Used only at an instruction boundary. A word inside the target, e.g.
    // “输入框”, “识别码” or “购买后发送”, is not permission to act.
    static func startsDesktopCommand(_ raw: String) -> Bool {
        let s = core(raw)
        if s.hasPrefix("点一下") || (s.hasPrefix("点击") && !s.hasPrefix("点击率") && !s.hasPrefix("点击量")) { return true }
        if ["按钮", "图标", "字样", "那行", "这行", "那段", "这句话", "的文字"].contains(where: s.hasSuffix) { return false }
        return s.range(of: #"^(?:输入(?!框|栏|法)|搜索(?!框|栏|结果)|点开|按下|打开|启动|切换|切到|关闭|滚动|[向往][上下](?:滚|滑)|播放|键入|写入|写下|发给|发送|复制|粘贴|保存|取消|删除|运行)(?!(?:按钮|图标|选项|链接|入口|字样))"#,
                       options: .regularExpression) != nil
    }

    /// When waiting for a location, give explicit tasks their ordinary route.
    /// A label like “打开设置按钮” or “输入框里的日期” remains a location.
    static func supersedesLocation(_ text: String) -> Bool {
        let s = core(text)
        if startsDesktopCommand(s) || SpeechSteering.beginsDialogInput(s) ||
            Session.isPureContinueNudge(text) || Session.isPureContinueNudge(s) ||
            Session.GuideCommand.parse(text) != nil { return true }
        if AppTarget.launchText(text).explicit &&
            s.range(of: #"然后|接着|接下来|[，,。；;]"#, options: .regularExpression) != nil { return true }
        if ["按钮", "图标", "字样", "这句话", "那行", "的文字"].contains(where: s.hasSuffix) { return false }
        if ShortcutRequest.parse(s) != nil || s.hasPrefix("继续") { return true }
        return s.range(of: #"^(?:撤销|返回|重做|按(?:下|回车)|放大(?!镜)|缩小|恢复刚才|(?:在|把|将|用).+(?:搜索(?!框|栏|结果)|查找|输入(?!框|栏|法)|点击(?!率|量)|放大(?!镜)|缩小|调大|调小|改成|换成))"#,
                       options: .regularExpression) != nil
    }

    private static let nonCircleTargetFollowUps: Set<String> = [
        "对", "对的", "是", "是的", "好", "好的", "好吧", "行", "可以", "可以的", "没错",
        "嗯", "嗯嗯", "哦", "噢",
        "我想看一下", "我想看看", "我看一下", "我看看", "看一下", "看看", "看下",
        "明白", "明白了", "知道了", "我知道了",
        "不用了", "不用", "算了", "没事", "没事了", "没什么", "没啥"
    ]

    private static let circleFollowUpTrailingParticles = CharacterSet(charactersIn: "呀啊吧呢哦啦的")

    /// A place may arrive separately from both the verb and the noun.
    /// Retain the original request without treating the next noun as a launch.
    static func extendCircle(_ lead: String, with part: String) -> String? {
        guard request(lead) == .circleLead, !isIndependent(part), !supersedesLocation(part),
              SpeechBargeIn.splitStop(part) == nil, SpeechBargeIn.splitRelease(part, partial: false) == nil else { return nil }
        if SpeechCommands.isStandaloneFiller(part)
            || SpeechCommands.isPureExclamation(part)
            || TaskThreadRouter.isPassiveAcknowledgment(part) {
            return nil
        }
        let cleanPart = SpokenPrefix.stripLeadingFillers(part)
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: trimmings)
        let rawCompact = part.filter { !$0.isWhitespace }.trimmingCharacters(in: trimmings)
        let cleanTrimmed = cleanPart.trimmingCharacters(in: circleFollowUpTrailingParticles)
        let rawTrimmed = rawCompact.trimmingCharacters(in: circleFollowUpTrailingParticles)
        guard !rawCompact.isEmpty, !cleanPart.isEmpty,
              !nonCircleTargetFollowUps.contains(rawCompact),
              !nonCircleTargetFollowUps.contains(cleanPart),
              !nonCircleTargetFollowUps.contains(rawTrimmed),
              !nonCircleTargetFollowUps.contains(cleanTrimmed) else { return nil }
        let joined = lead.trimmed.trimmingCharacters(in: trimmings) + " " + part.trimmed
        guard joined.count <= 4000, joined == joined.redacted, joined == joined.redactedSensitivePayload else { return lead }
        return joined
    }

    static func unfinishedAssistantPhrase(_ piece: String) -> Bool {
        let s = piece.trimmed
        if s.hasSuffix("，") || s.hasSuffix(",") {
            if isAppearanceQuestion(s) { return true }
        }
        return ["我是叫你", "我是让你", "我叫你", "我让你", "我喜欢"].contains(core(s))
    }

    static func shouldJoin(_ piece: String, following: String, full: String) -> Bool {
        // Keep a complete request local even if a provider finalizes two
        // halves in one packet. An independent command remains a new clause.
        if unfinishedAssistantPhrase(piece) { return !supersedesLocation(following) }
        if isCircle(piece) {
            if isCircle(following) || supersedesLocation(following) || isIndependent(following) { return false }
        }
        return needsPredicate(piece, before: following) || ownsClause(full) || isIndependent(full)
    }

    static func containsNextAction(_ text: String) -> Bool {
        // A comma alone (frequently inserted by ASR) or a temporal expression
        // inside the answer does not introduce an independent action.
        text.range(of: #"(?:然后|接着|随后|再|并且?|[，,。；;])(?:帮我|给我|请你?)?(?:把.{0,16}|将.{0,16})?(?:点(?!击[率量])|按下|打开|启动|切到|输入(?!框|栏|法)|键入|写入|写下|发送|发给|转发|回复|搜索(?!框|栏|结果)|滚动|拖动|切换|关闭|关掉|复制|粘贴|保存|修改|删除|删掉|删了|清空|清掉|清除|运行)"#,
                   options: .regularExpression) != nil
    }

    static func unquoted(_ text: String) -> String {
        text.replacingOccurrences(of: #"“[^”]*”|「[^」]*」|『[^』]*』|"[^"]*"|‘[^’]*’|'[^']*'|《[^》]*》"#,
                                  with: "□", options: .regularExpression)
    }

    private static let circleHighlightPrefixCues = [
        "圈一下", "圈一圈", "圈出", "圈起来", "圈住", "画个圈", "画圈",
        "画个框", "框一下", "框出", "框起来", "标一下", "标记一下", "标出", "高亮一下"
    ]

    private static let desktopSurfaceMetaActionLeads = [
        "打开", "点击", "点一下", "点开", "关闭", "关掉"
    ]

    private static let desktopSurfaceMetaTargets = [
        "设置", "确认", "窗口"
    ]

    private static func mentionsExternalWindowModal(_ text: String) -> Bool {
        ReplyControl.mentionsExternalWindowModal(text)
    }

    private static func containsCircleCue(_ s: String) -> Bool {
        s.contains("圈") || s.contains("标出") || s.contains("标记") || s.contains("高亮") || s.contains("框")
    }

    static func request(_ raw: String) -> Self? {
        guard !raw.isEmpty else { return nil }
        // Circle/highlight requests always flow to the Live / visual planner (`annotate`),
        // never intercepted into single-shot OCR `ScreenLocator`.
        if isAppearanceQuestion(raw) { return .conversation }
        // Questions about a current task, the screen, or a deliverable
        // continue to use the normal planner and its conversation context.
        if isSelfCapabilityOrGreeting(raw) {
            return .conversation
        }
        return nil
    }

    static func isSelfIdentityQuestion(_ raw: String) -> Bool {
        let s = SpokenPrefix.stripLeadingFillers(raw)
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: trimmings)
        guard !s.isEmpty, s.count < 36 else { return false }
        return s.range(
            of: #"^(?:请问|那)?(?:你(?:是(?:谁|什么(?:助手|模型|软件|应用)?)|叫什么(?:名字)?)|(?:该|应该|要|可以)?怎么称呼你|你的名字(?:是|叫)什么)[呀啊呢吗吧]?$"#,
            options: .regularExpression
        ) != nil
    }

    static func isSelfCapabilityOrGreeting(_ raw: String) -> Bool {
        let s = SpokenPrefix.stripLeadingFillers(raw)
            .filter { !$0.isWhitespace }
            .trimmingCharacters(in: trimmings)
        guard !s.isEmpty, s.count < 36 else { return false }
        if s.range(
            of: #"^(?:请问|请你|请|那|帮我|给我|你){0,3}(?:(?:可以|能|能不能|可不可以)(?:帮我|给我)?)?(?:简单)?(?:(?:做个|来个)?自我介绍(?:一下|下)?|介绍(?:一下|下)(?:你)?自己)[吧呗呀啊呢吗]?$"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        return s.range(
            of: #"^(?:请问|那)?(?:你(?:是(?:谁|什么(?:助手|模型|软件|应用)?)|叫什么(?:名字)?|(?:现在|目前)?(?:都|还|主要|一般)?(?:可以|能|会)(?:帮我|给我)?(?:干|做)(?:点|些)?什么|(?:现在|目前)?(?:都|还|主要)?有(?:哪些|什么)功能)|(?:该|应该|要|可以)?怎么称呼你|你的名字(?:是|叫)什么|我(?:很|挺)?喜欢你)[呀啊呢吗吧]?$"#,
            options: .regularExpression
        ) != nil
    }

    /// True when a partial ASR transcript is already targeting AirCue's own bubble/subtitle
    /// surface or a read-only circle/highlight overlay (e.g. "把字幕...", "把弹窗...", "画个框..."),
    /// so early launch heuristics do not misfire or dismiss active bubbles.
    static func isLikelyBubbleOrSurfacePrefix(_ partial: String) -> Bool {
        let cleaned = SpokenPrefix.stripLeadingFillers(partial).trimmed
        guard !cleaned.isEmpty else { return false }
        if SpeechBargeIn.isStop(cleaned, partial: true)
            || SpeechBargeIn.isRelease(cleaned, partial: true)
            || SpeechCommands.isPureExclamation(cleaned)
            || SpeechSteering.beginsDialogInput(cleaned)
            || AppTarget.launchText(cleaned).explicit {
            return false
        }
        if cleaned.contains(where: { "“”「」『』《》\"".contains($0) }) { return false }
        let strippedCore = core(cleaned)
        if startsDesktopCommand(cleaned) || cleaned.hasPrefix("点") || strippedCore.hasPrefix("点") {
            return false
        }
        if circleHighlightPrefixCues.contains(where: strippedCore.hasPrefix) {
            return true
        }
        if cleaned.hasPrefix("输入") || strippedCore.hasPrefix("输入") {
            return false
        }
        if desktopSurfaceMetaActionLeads.contains(where: { cleaned.hasPrefix($0) || strippedCore.hasPrefix($0) }),
           desktopSurfaceMetaTargets.contains(where: cleaned.contains) {
            return false
        }
        guard !mentionsExternalWindowModal(cleaned) else { return false }
        return ReplyControl.assistantNouns.contains(where: cleaned.contains)
    }

    /// A color mentioned in a question is not an instruction to apply it.
    /// Constrain both subject and predicate to avoid quoting other apps.
    static func isAppearanceQuestion(_ raw: String) -> Bool {
        guard raw.count <= 80,
              raw.contains("为什么") || raw.contains("为何") || raw.contains("为啥") || raw.contains("怎么") || raw.contains("咋") else {
            return false
        }
        let s = core(raw)
        let why = "(?:为什么|为啥|为何|怎么|咋)"
        let subject = "(?:你(?:现在|目前|刚刚|刚才|一直|总是|老是)?(?:的)?(?:回复气泡|对话气泡|回复框|气泡|字幕|弹幕|回复)?|气泡|回复气泡|回复框)"
        let color = "(?:颜色|配色|背景|黑色?|白色?|蓝色?|灰色?|深色|浅色)"
        let neg = "(?:不会|不能|没有|没法|无法|不|没)?"
        return s.range(
            of: "^(?:\(why)\(subject)|\(subject)\(why)|你\(why)(?:现在|目前|刚刚|刚才)?(?:的)?(?:回复气泡|对话气泡|回复框|气泡|字幕|弹幕))(?:的)?(?:背景|颜色|配色)?(?:现在|目前|一直|总是|老是|还是|还|都|会){0,3}\(neg)(?:显示|变成|变|用|是|成){0,2}\(color)(?:的)?(?:[，,]?(?:而)?(?:不|没)(?:用|显示|变成|是)\(color)的?)?(?:了)?[呀啊呢吗吧]?$",
            options: .regularExpression
        ) != nil
    }

    static func isCircle(_ text: String) -> Bool {
        let s = unquoted(text)
        guard containsCircleCue(s), !SpeechSteering.beginsDialogInput(text) else { return false }
        let rest = core(s)
        guard !rest.isEmpty, !startsDesktopCommand(rest) else { return false }
        return circleHighlightPrefixCues.contains(where: { rest.hasPrefix($0) }) ||
            rest.contains("圈出") || rest.contains("圈一下") || rest.contains("圈起来") ||
            rest.contains("框出") || rest.contains("框一下") || rest.contains("标出") || rest.contains("高亮")
    }

    // An ASR packet may include finalized subparts. If a noun is already
    // followed by a circle request in this packet, keep the two together.
    static func ownsClause(_ text: String) -> Bool {
        guard containsCircleCue(text) else { return false }
        if isCircle(text) { return true }
        let s = text.trimmed
        let nonCommandNouns = [
            "朋友圈", "甜甜圈", "游泳圈", "呼啦圈", "救生圈", "生态圈",
            "娱乐圈", "商圈", "饭圈", "币圈", "怪圈", "光圈", "垫圈",
            "眼圈", "项圈", "花圈", "圈圈"
        ]
        if nonCommandNouns.contains(where: s.hasSuffix) { return false }
        return (s.hasSuffix("圈") || s.hasSuffix("圈一") || s.hasSuffix("框一")) && !startsDesktopCommand(s)
    }

    /// A leading noun plus an incomplete request is not yet an instruction
    /// to launch that noun. Explicit verbs keep the ordinary early path.
    static func needsPredicate(_ lead: String, before tail: String) -> Bool {
        guard !lead.isEmpty, !tail.isEmpty, !AppTarget.launchText(lead).explicit,
              !SpeechCommands.isInstruction(lead, forReplyDisplay: true) else { return false }
        let rest = core(tail)
        if startsDesktopCommand(rest) || SpeechSteering.beginsDialogInput(rest) { return false }
        let raw = tail.filter { !$0.isWhitespace }.trimmingCharacters(in: trimmings)
        return raw != rest || rest.isEmpty || ["把", "将", "圈", "框", "标", "高亮", "画", "在"].contains(where: rest.hasPrefix)
    }

    static func isIndependent(_ raw: String) -> Bool {
        request(raw) != nil || ReplyControl.local(raw, continuing: false) != nil ||
            ReplyControl.isReference(raw) || ReplyControl.needsClarification(raw)
    }

    static func draft(_ text: String) -> String {
        if isCircle(text) { return text }
        return "圈出" + text
    }
}
