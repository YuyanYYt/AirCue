import Foundation
import CoreGraphics

/// Relative movement of AirCue's own reply, in AppKit axes. No desktop coordinates
/// or mouse events travel through this protocol.
enum ReplyAdjustment: String, CaseIterable, Sendable {
    case left, right, up, down
    case upLeft = "up_left", upRight = "up_right", downLeft = "down_left", downRight = "down_right"
    case again, further, less

    struct Step: Equatable, Sendable {
        let dx: Int
        let dy: Int
        var amount: CGFloat = 1

        func offset(in display: CGRect) -> CGSize {
            CGSize(width: (display.width * CGFloat(dx) * amount / 15).rounded(),
                   height: (display.height * CGFloat(dy) * amount / 10).rounded())
        }
    }

    func resolve(after previous: Step?) -> Step? {
        switch self {
        case .left: return Step(dx: -1, dy: 0)
        case .right: return Step(dx: 1, dy: 0)
        case .up: return Step(dx: 0, dy: 1)
        case .down: return Step(dx: 0, dy: -1)
        case .upLeft: return Step(dx: -1, dy: 1)
        case .upRight: return Step(dx: 1, dy: 1)
        case .downLeft: return Step(dx: -1, dy: -1)
        case .downRight: return Step(dx: 1, dy: -1)
        case .again, .further, .less:
            guard var step = previous else { return nil }
            if self == .further { step.amount = min(4, step.amount * 2) }
            if self == .less { step.amount = max(0.25, step.amount / 2) }
            return step
        }
    }

    static func local(_ transcript: String, continuing: Bool) -> Self? {
        ReplyControl.local(transcript, continuing: continuing)?.move
    }
}

enum ReplyTone: String, CaseIterable, Codable, Sendable {
    case white, black, blue, automatic
}

enum ReplyAnchorPosition: String, CaseIterable, Codable, Sendable {
    case topLeft = "top_left"
    case topRight = "top_right"
    case bottomLeft = "bottom_left"
    case bottomRight = "bottom_right"
    case center = "center"
    case left = "left"
    case right = "right"
    case top = "top"
    case bottom = "bottom"
}

struct ReplyTarget: Equatable, Sendable {
    let id: UInt64
    let centerY: CGFloat
    let tone: ReplyTone
    var frame: CGRect = .zero
    var normalizedRect: CGRect = .zero
    var size: ReplyLayout.Size = .regular
    var userPlaced: Bool = false
    var originWasEphemeral: Bool = false
    var isLatest: Bool = true
}

protocol CaptionIntentResolving: Sendable {
    func resolveLocal(
        _ transcript: String,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool
    ) -> ReplyControl?
}

struct DeterministicCaptionIntentResolver: CaptionIntentResolving {
    func resolveLocal(
        _ transcript: String,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool = true
    ) -> ReplyControl? {
        ReplyControl.local(
            transcript,
            hasRecentReply: hasRecentReply,
            hasPriorStep: hasPriorStep,
            hasVisibleReply: hasVisibleReply
        )
    }
}

struct ReplyControl: Equatable, Sendable {
    enum Position: String, CaseIterable, Sendable { case current, previous, upper, lower, first, second }
    enum Action: String, CaseIterable, Sendable {
        case dismiss, larger, smaller, white, black, blue, automatic
        case resetSize = "reset_size"
        case resetTone = "reset_tone"
    }

    /// Canonical assistant surface nouns ordered longest-first so compound phrases
    /// match before single-character/two-character suffixes.
    static let assistantNouns: [String] = [
        "回复气泡", "对话气泡", "回复弹窗", "悬浮弹窗", "悬浮框", "悬浮窗",
        "气泡字幕", "字幕气泡",
        "提示框", "回答框", "回复框", "浮窗", "弹窗", "气泡", "字幕", "弹幕"
    ]

    /// Strict subset of unambiguous assistant bubble nouns eligible for named delete-dismiss
    /// phrasing (e.g. "把第一个气泡给删了"). Bare un-owned "弹窗" and "提示框" are excluded.
    static let unambiguousBubbleDeleteNouns: Set<String> = [
        "回复气泡", "对话气泡", "回复弹窗", "悬浮弹窗", "悬浮框", "悬浮窗",
        "气泡字幕", "字幕气泡",
        "回答框", "回复框", "浮窗", "气泡", "字幕", "弹幕"
    ]

    var move: ReplyAdjustment?
    var action: Action?
    var position: Position?
    var match: ReplyTone?
    var anchor: ReplyAnchorPosition?
    var persistsPreference: Bool = false

    /// Candidates are ordered newest first, and frozen at speech onset. Do
    /// not silently switch to the surviving panel when the selected one closes.
    func target(in candidates: [ReplyTarget], continuing previous: UInt64?) -> UInt64? {
        guard let first = candidates.first else { return nil }
        let target: ReplyTarget?
        switch position {
        case .current: target = first
        case .previous: target = candidates.dropFirst().first
        case .upper, .lower:
            if candidates.count > 1, candidates.last?.centerY == first.centerY { return nil }
            target = position == .upper ? candidates.max { $0.centerY < $1.centerY }
                                        : candidates.min { $0.centerY < $1.centerY }
        case .first, .second:
            if candidates.count == 1 {
                target = position == .first ? first : nil
            } else {
                // ReplyTarget.centerY is in AppKit coordinates (larger Y = visually higher on screen).
                let visualOrder = candidates.sorted { a, b in
                    if a.centerY != b.centerY {
                        return a.centerY > b.centerY
                    }
                    return a.frame.minX < b.frame.minX
                }
                target = position == .first ? visualOrder.first : visualOrder.dropFirst().first
            }
        case nil:
            if let match {
                let same = candidates.filter { $0.tone == match }
                return same.count == 1 ? same[0].id : nil
            }
            if let previous, move != nil || anchor != nil || action != .dismiss {
                return candidates.first { $0.id == previous }?.id
            }
            target = first
        }
        guard let target, match == nil || target.tone == match else { return nil }
        return target.id
    }

    /// Speech-only transports have no tool call. Match one complete command,
    /// never a substring of a quotation, dictation or compound desktop task.
    private struct Prefix {
        var rest: String
        var named = false
        var matchedNoun: String? = nil
        var owned = false
        var bare = false
        var hasReference = false
        var isLineReference = false
        var hasPoliteModalLead = false
        var hadExplicitYouRequestLead = false
        var control = ReplyControl()
        var leadingAction: Action?
        var leadingActionRequiresDeleteFirewall = false

        init?(_ transcript: String) {
            let cleaned = SpokenPrefix.stripLeadingFillers(transcript)
            guard cleaned.utf8.count <= 180 else { return nil }
            var s = String(cleaned.filter { !$0.isWhitespace }).trimmingCharacters(in: CharacterSet(charactersIn: "。！!."))
            @discardableResult func take(_ options: String...) -> String? {
                take(from: options)
            }
            @discardableResult func take(from options: [String]) -> String? {
                guard let token = options.first(where: { s.hasPrefix($0) }) else { return nil }
                s.removeFirst(token.count)
                return token
            }
            take("请问")
            if take("请你", "麻烦你", "请", "麻烦") != nil { hasPoliteModalLead = true }
            if take("你能不能", "你可不可以", "能不能", "可不可以", "你可以", "你能", "能否", "可以") != nil {
                hasPoliteModalLead = true
            }
            if take("你帮我", "你给我", "帮我", "给我") != nil { hasPoliteModalLead = true }
            if take(
                "我想要的是让你", "我想要的是叫你", "我想说的是让你",
                "我是想让你", "我是说让你", "我是叫你", "我是让你",
                "我想要你", "我想让你", "我要让你", "我叫你", "我让你"
            ) != nil {
                hadExplicitYouRequestLead = true
                take("把自己", "自己")
                if ["变成", "改成", "换成", "变黑", "变白", "变蓝"].contains(where: s.hasPrefix) {
                    named = true
                    owned = true
                    rest = s.trimmingCharacters(in: CharacterSet(charactersIn: "的"))
                    return
                }
            }
            owned = take("你的") != nil
            let leadingYou = !owned && take("你") != nil
            if take("关闭", "关掉", "收起") != nil {
                leadingAction = .dismiss
            } else if take("删掉", "删了", "删除", "移除", "去掉") != nil {
                leadingAction = .dismiss
                leadingActionRequiresDeleteFirewall = true
            }
            let intro = take("把", "将", "让", "给")
            if take("你的", "你", "刚才的", "刚刚的") != nil { owned = true }
            let direction = take("上面", "上边", "上方", "下面", "下边", "下方", "上一条")
            if let direction {
                control.position = direction == "上一条" ? .previous : (direction.first == "上" ? .upper : .lower)
                if direction == "上一条" { isLineReference = true }
                take("的")
            }
            let ordinal = direction == nil ? take("第一个", "第一条", "第二个", "第二条") : nil
            if ordinal != nil {
                take("的")
            }
            let reference = ordinal == nil ? take("这一条", "那一条", "这个", "那个", "这条", "那条", "你的", "的") : nil
            hasReference = reference != nil
            if let reference, ["这一条", "那一条", "这条", "那条"].contains(reference) {
                isLineReference = true
            }
            owned = owned || reference == "你的" || (leadingYou && reference != nil && intro == nil && leadingAction == nil)
            if let color = take("黑色", "蓝色", "白色") {
                control.match = color == "黑色" ? .black : (color == "蓝色" ? .blue : .white)
                take("的")
            }
            let noun = take(from: ReplyControl.assistantNouns)
            named = noun != nil && !ReplyControl.mentionsExternalWindowModal(cleaned)
            matchedNoun = named ? noun : nil
            if let ordinal {
                guard named else { return nil }
                control.position = ordinal.hasPrefix("第一") ? .first : .second
                if ordinal.hasSuffix("条") { isLineReference = true }
            }
            if named { take("，", ",") }
            bare = !named && !owned && intro == nil && reference == nil && direction == nil && ordinal == nil && control.match == nil && leadingAction == nil
            rest = s
        }
    }

    static func mentionsExternalWindowModal(_ text: String, hasVisibleReply: Bool = true) -> Bool {
        let s = String(text.filter { !$0.isWhitespace })
        guard !s.isEmpty else { return false }
        if s.contains("气泡图") || s.contains("气泡水") || s.contains("水气泡") {
            return true
        }
        if s.range(
            of: #"(?:视频|播放器|直播|电影|剧集|聊天窗口|聊天框|对话框|网页|浏览器|应用|软件|微信|飞书|钉钉|QQ|抖音|B站|YouTube)(?:里|中|上|内)?(?:的)?(?:字幕|弹幕|气泡)"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil && s.range(of: #"(?:你的|助手)(?:的)?(?:字幕|弹幕|气泡)"#, options: .regularExpression) == nil {
            return true
        }
        let desktopQualifiers = "(?:系统|权限|授权|登录|登陆|注册|支付|付款|安全|警告|隐私|广告|更新|升级|安装|下载|报错|错误|确认|验证|通知|活动|会员|红包|优惠|Cookie|浏览器|网页|软件|应用|视频|微信|飞书|钉钉|QQ|抖音|B站|YouTube)"
        if s.range(
            of: "\(desktopQualifiers)(?:弹出|里|中|上|内|的){0,4}(?:这个|那个|这|那|上面|下面)?(?:的)?(?:弹窗|提示框|悬浮窗)",
            options: [.regularExpression, .caseInsensitive]
        ) != nil {
            return true
        }
        if s.range(
            of: #"(?:弹窗|提示框|悬浮窗|浮窗)(?:里|上|中|内)(?:面|边)?(?:的)?(?:确认|确定|取消|同意|允许|拒绝|关闭|按钮|选项|链接|输入框|验证码|广告|内容)"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        if s.range(
            of: #"(?:点|点击|按|勾选|输入).{0,4}(?:弹窗|提示框|悬浮窗)"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        if s.range(
            of: #"(?:弹窗|提示框|悬浮窗)(?:的|被)?(?:关闭后继续|关掉后继续|点确认|点击确认|关掉再|关闭再|关闭并|关掉并|然后点|之后点|再点)"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        if !hasVisibleReply, s.contains("弹窗"),
           !s.contains("回复弹窗"), !s.contains("悬浮弹窗"),
           s.range(
               of: #"(?:你的|这个|那个|刚才|刚刚|这一条|那一条|上面|下面|上边|下边|上方|下方|上一条).{0,4}弹窗"#,
               options: .regularExpression
           ) == nil {
            return true
        }
        return false
    }

    static func isExplicitNegation(_ text: String) -> Bool {
        let s = String(SpokenPrefix.stripLeadingFillers(text).filter { !$0.isWhitespace })
            .trimmingCharacters(in: CharacterSet(charactersIn: "，,。！？!?."))
        guard !s.isEmpty else { return false }
        let leadStripped = s.replacingOccurrences(
            of: #"^(?:请你?|麻烦你?|先|你)"#,
            with: "",
            options: .regularExpression
        )
        let negationPrefixes = ["不要", "不用", "别再", "先别", "千万别", "不能", "不可以", "不必", "别"]
        if negationPrefixes.contains(where: { s.hasPrefix($0) || leadStripped.hasPrefix($0) }) {
            return true
        }
        if let p = Prefix(text), negationPrefixes.contains(where: p.rest.hasPrefix) {
            return true
        }
        return s.range(
            of: #"(?:不要|不用|别再|先别|千万别|(?<!能)不能|(?<!可)不可以|(?<![特分区别个])别)(?:再|把|将|让|给|往|向|朝|到|靠|调|变|改|换|关|收|隐|放|缩|移|挪|删)"#,
            options: .regularExpression
        ) != nil
    }

    static func isStateVerificationQuestion(_ text: String) -> Bool {
        let s = String(text.filter { !$0.isWhitespace })
        guard !s.isEmpty else { return false }
        return ["了吗", "是不是", "有没有", "行不行", "好不好", "对不对"].contains(where: s.contains)
    }

    static func isAppearanceOrWhyQuestion(_ text: String) -> Bool {
        if AssistantSurface.isAppearanceQuestion(text) { return true }
        let s = String(text.filter { !$0.isWhitespace })
        return ["为什么", "为何", "为啥", "怎么是", "怎么变成", "啥颜色", "什么颜色"].contains(where: s.contains)
    }

    static func isDictationOrDesktopVerb(_ text: String) -> Bool {
        let s = String(SpokenPrefix.stripLeadingFillers(text).filter { !$0.isWhitespace })
        guard !s.isEmpty else { return false }
        if AssistantSurface.containsNextAction(text) { return true }
        if s.range(
            of: #"^(?:请你?|麻烦你?|帮我|给我)?(?:输入|键入|写入|写下|打字|写上|粘贴)"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        if ["在聊天框", "在对话框", "在输入框", "在备忘录"].contains(where: s.contains) {
            return true
        }
        return s.range(
            of: #"(?:发给|转发|删除|删掉|删了|清空|清掉|清除|键入|写入|修改|运行|回复(?!气泡|框|弹窗))"#,
            options: .regularExpression
        ) != nil
    }

    /// Strict single-clause firewall allowing named bubble delete/remove dismissal
    /// (e.g. "把第一个气泡给删了", "删掉这个气泡", "你能把气泡删掉吗？") while keeping "删除"
    /// blocked globally in `isDictationOrDesktopVerb` for all desktop objects, multi-clause
    /// compound commands, and bare "弹窗"/"提示框".
    static func isStrictNamedBubbleDelete(_ text: String, hasVisibleReply: Bool = true) -> Bool {
        let cleaned = SpokenPrefix.stripLeadingFillers(text).trimmed
        guard !cleaned.isEmpty,
              !cleaned.contains(where: { "“”「」『』《》\"".contains($0) }),
              !isExplicitNegation(cleaned),
              !isStateVerificationQuestion(cleaned),
              !mentionsExternalWindowModal(cleaned, hasVisibleReply: hasVisibleReply),
              !AssistantSurface.containsNextAction(cleaned),
              let p = Prefix(cleaned),
              p.named,
              let noun = p.matchedNoun,
              unambiguousBubbleDeleteNouns.contains(noun) else {
            return false
        }
        let compact = String(cleaned.filter { !$0.isWhitespace })
        if compact.range(
            of: #"^(?:请你?|麻烦你?|帮我|给我)?(?:输入|键入|写入|写下|打字|写上|粘贴)"#,
            options: .regularExpression
        ) != nil {
            return false
        }
        if ["在聊天框", "在对话框", "在输入框", "在备忘录"].contains(where: compact.contains) {
            return false
        }
        if compact.range(
            of: #"(?:发给|转发|键入|写入|修改|运行|回复(?!气泡|框|弹窗))"#,
            options: .regularExpression
        ) != nil {
            return false
        }
        if ReplyUIAuthorization.thirdPartyObjectNouns.contains(where: { compact.localizedCaseInsensitiveContains($0) }) {
            return false
        }
        let (tailStripped, isQuestion) = stripQuestionTail(p.rest)
        let (core, usedBareInanimateNeng, hasPostModalLead) = stripPostSubjectModals(
            tailStripped,
            hasNamedSubject: p.named || p.owned
        )
        let hasPoliteModal = p.hasPoliteModalLead || hasPostModalLead
        if isQuestion && (!hasPoliteModal || usedBareInanimateNeng) {
            return false
        }
        if let action = p.leadingAction {
            guard action == .dismiss, p.leadingActionRequiresDeleteFirewall else { return false }
            let rem = tailStripped.trimmingCharacters(in: CharacterSet(charactersIn: "了吧呀啊"))
            return rem.isEmpty
        }
        return core.range(
            of: #"^给?(?:删掉|删了|删除|移除|去掉)[了吧呀啊]*$"#,
            options: .regularExpression
        ) != nil
    }

    /// True when `raw` explicitly requests persisting AirCue's reply bubble tone preference
    /// (e.g., `"以后都用自动配色"`, `"默认一直用自动配色"`, `"一直用白色气泡"`, `"默认用黑色气泡"`).
    static func isPersistentToneRequest(_ raw: String) -> Bool {
        parsePersistentTone(raw) != nil
    }

    private static let persistentToneExternalBlocklist: [String] = [
        "应用", "软件", "窗口", "网页", "页面", "浏览器", "系统", "主题", "外观",
        "视频", "播放器", "代码", "编辑器", "画板", "画布", "画笔", "图片", "照片",
        "微信", "飞书", "钉钉", "QQ", "文件", "文档", "表格"
    ]

    private static let sequentialDesktopOrDisposalPattern =
        #"(?:然后|接着|随后|顺便|并且?|并|再|[，,。；;])(?:帮我|给我|请你?)?(?:把.{0,16}|将.{0,16})?(?:(?<![一这那几半早晚差优缺重焦亮拐终起节试])点(?!击[率量])|按下|打开|启动|切到|切换|输入(?!框|栏|法)|键入|写入|写下|粘贴|发送|发给|转发|回复(?!气泡|框|弹窗)|搜索(?!框|栏|结果)|滚动|拖动|复制|拷贝|保存|修改|删除|删掉|删了|移除|清空|清掉|清除|关闭|关掉|提交|运行|执行)"#

    static func hasSequentialDesktopOrDisposalAction(_ text: String) -> Bool {
        let compact = String(text.filter { !$0.isWhitespace })
        guard !compact.isEmpty else { return false }
        return compact.range(of: sequentialDesktopOrDisposalPattern, options: .regularExpression) != nil
    }

    private static let persistentToneAdverbPattern =
        #"(?:以后(?:我)?(?:一直都?|都|一直|默认|全|全部|就|统一)?|默认(?:一直都?|都|就|统一)?|一直(?:都|就)?|总是|永远|永久|长期|始终|保持)(?:用|使用|采用|设为|设置为|保持|开启|开)?(?:这个|那个)?"#

    private static func parsePersistentTone(_ raw: String) -> ReplyControl? {
        let stripped = SpokenPrefix.stripLeadingFillers(raw).trimmed
        guard !stripped.isEmpty, stripped.utf8.count <= 160,
              !stripped.contains(where: { "“”「」『』《》\"".contains($0) }),
              !isExplicitNegation(stripped),
              !isStateVerificationQuestion(stripped),
              !isAppearanceOrWhyQuestion(stripped),
              !isDictationOrDesktopVerb(stripped),
              !mentionsExternalWindowModal(stripped, hasVisibleReply: false),
              !AssistantSurface.startsDesktopCommand(stripped),
              !AssistantSurface.containsNextAction(stripped) else {
            return nil
        }
        let compact = String(stripped.filter { !$0.isWhitespace })
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!.吧呀啊嘛呢"))
        guard !compact.isEmpty else { return nil }
        if compact.hasSuffix("吗") || compact.hasSuffix("？") || compact.hasSuffix("?") {
            return nil
        }

        let hasExplicitAssistantNoun = assistantNouns.contains(where: compact.contains)
        if !hasExplicitAssistantNoun &&
           persistentToneExternalBlocklist.contains(where: { compact.localizedCaseInsensitiveContains($0) }) {
            return nil
        }

        let persistenceCues = [
            "以后我都", "以后我一直", "以后都", "以后一直", "以后默认", "以后全用", "以后全部用", "以后就用", "以后用", "以后统一用",
            "默认一直", "默认都用", "默认就用", "默认用", "默认使用", "默认设为", "设为默认",
            "一直都用", "一直用", "总是用", "永远用", "永久用", "长期用", "始终用", "保持自动配色"
        ]
        guard persistenceCues.contains(where: compact.contains) else { return nil }

        // Strip courtesy leads, optional assistant noun wrapper, and persistence adverbs.
        var body = compact
        let leadStrips = ["请问", "请你", "麻烦你", "帮我", "给我", "请", "麻烦", "你", "把", "将", "让"]
        for _ in 0..<4 {
            if let lead = leadStrips.first(where: { body.hasPrefix($0) }) {
                body.removeFirst(lead.count)
            } else {
                break
            }
        }
        if let noun = assistantNouns.first(where: { body.hasPrefix($0) }) {
            body.removeFirst(noun.count)
            if body.hasPrefix("的") { body.removeFirst() }
            if body.hasPrefix("颜色") || body.hasPrefix("配色") { body.removeFirst(2) }
        }
        body = body.replacingOccurrences(of: persistentToneAdverbPattern, with: "", options: .regularExpression)
        for verb in ["设为", "设置为", "改成", "换成", "变成", "调成", "用", "使用", "采用"] where body.hasPrefix(verb) {
            body.removeFirst(verb.count)
            break
        }

        var toneAction: Action?
        if ["自动配色", "自动颜色", "自动变色", "默认配色", "默认颜色", "自动"].contains(where: body.hasPrefix) {
            for tok in ["自动配色", "自动颜色", "自动变色", "默认配色", "默认颜色", "自动"] where body.hasPrefix(tok) {
                body.removeFirst(tok.count)
                toneAction = .automatic
                break
            }
        } else if ["白色", "白底", "白"].contains(where: body.hasPrefix) {
            for tok in ["白色", "白底", "白"] where body.hasPrefix(tok) {
                body.removeFirst(tok.count)
                toneAction = .white
                break
            }
        } else if ["黑色", "黑底", "黑"].contains(where: body.hasPrefix) {
            for tok in ["黑色", "黑底", "黑"] where body.hasPrefix(tok) {
                body.removeFirst(tok.count)
                toneAction = .black
                break
            }
        } else if ["蓝色", "蓝底", "蓝"].contains(where: body.hasPrefix) {
            for tok in ["蓝色", "蓝底", "蓝"] where body.hasPrefix(tok) {
                body.removeFirst(tok.count)
                toneAction = .blue
                break
            }
        }

        guard let toneAction else { return nil }
        if body.hasPrefix("的") { body.removeFirst() }
        if let trailingNoun = assistantNouns.first(where: { body.hasPrefix($0) }) {
            body.removeFirst(trailingNoun.count)
        }
        for tail in ["模式", "配色", "颜色", "的", "吧", "呀", "啊", "了"] where body.hasPrefix(tail) {
            body.removeFirst(tail.count)
        }
        guard body.isEmpty else { return nil }

        // Bare non-automatic colors without any assistant noun (e.g., "以后都用黑色") remain conservative
        // unless they either name a bubble/subtitle or specify automatic bubble color matching.
        if toneAction != .automatic && !hasExplicitAssistantNoun {
            return nil
        }

        return ReplyControl(
            action: toneAction,
            position: hasExplicitAssistantNoun ? .current : nil,
            persistsPreference: true
        )
    }

    /// Orphan Bubble Firewall (P0-3): returns `true` when `!hasVisibleReply` for isolated named bubble
    /// commands (`"气泡往左边一点"`, `"气泡字幕配色"`), bare auto-tone (`"自动配色"`, `"以后都用自动配色"`),
    /// or bare objectless directional nudges (`"往右下角"`, `"再往左一点"`, `"我想要的是让你往左边一点"`),
    /// while strictly returning `false` for dictation (`"输入自动配色"`), desktop window commands
    /// (`"把窗口放到左边"`, `"把微信窗口往右移"`), and external modal commands (`"把软件弹窗关掉"`).
    static func isOrphanBubbleControl(_ raw: String) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(raw).trimmed
        guard !stripped.isEmpty, stripped == stripped.redacted else { return false }
        if stripped.contains(where: { "“”「」『』《》\"".contains($0) }) { return false }
        if SpeechSteering.beginsDialogInput(stripped) { return false }
        if isExplicitNegation(stripped) || isStateVerificationQuestion(stripped) || isAppearanceOrWhyQuestion(stripped) {
            return false
        }
        if mentionsExternalWindowModal(stripped, hasVisibleReply: false) {
            return false
        }
        if AssistantSurface.containsNextAction(stripped) || hasSequentialDesktopOrDisposalAction(stripped) {
            return false
        }
        let isNamedBubbleDelete = isStrictNamedBubbleDelete(stripped, hasVisibleReply: false)
        if isDictationOrDesktopVerb(stripped) && !isNamedBubbleDelete {
            return false
        }
        if AppTarget.launchText(stripped).explicit {
            return false
        }

        // 1. Explicit persistent tone request ("以后都用自动配色", "一直用白色气泡", "默认用黑色气泡")
        if isPersistentToneRequest(stripped) {
            return true
        }

        let compact = String(stripped.filter { !$0.isWhitespace })
        // 2. Reject explicit desktop/window/third-party object targets unless unambiguously a named bubble.
        let p = Prefix(stripped)
        let namedBubble = (p?.named == true) && !mentionsExternalWindowModal(stripped, hasVisibleReply: false)
        if !namedBubble {
            if AssistantSurface.startsDesktopCommand(stripped) {
                return false
            }
            if ReplyUIAuthorization.thirdPartyObjectNouns.contains(where: { compact.localizedCaseInsensitiveContains($0) }) {
                return false
            }
        }

        // 3. Isolated named bubble commands ("气泡往左边一点", "气泡字幕配色", "把气泡调大一点", "把第一个气泡给删了")
        if namedBubble {
            if local(stripped, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true) != nil
                || needsClarification(stripped)
                || asksForTone(stripped)
                || isReference(stripped) {
                return true
            }
        }

        // 4. Bare auto-tone ("自动配色", "恢复自动配色", "默认配色", "自动变色")
        if let parsed = local(stripped, hasRecentReply: true, hasPriorStep: false, hasVisibleReply: true),
           parsed.move == nil, parsed.anchor == nil,
           parsed.action == .automatic || parsed.action == .resetTone {
            return true
        }

        // 5. Bare objectless directional nudges ("往右下角", "再往左一点", "往左边一点", "我想要的是让你往左边一点")
        if isBareObjectlessDirectionalBubbleNudge(stripped) {
            return true
        }

        return false
    }

    /// True when `text` explicitly names an assistant surface noun as its grammatical subject
    /// (`Prefix.named == true`, excluding external window modals).
    static func hasNamedBubbleSubject(_ text: String) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(text)
        return Prefix(stripped)?.named == true
    }

    /// True ONLY for bare, objectless directional/spatial bubble nudges (e.g. "再往左边挪一点",
    /// "往右下角", "往左挪一点", "再多挪一点", "靠右一点") — strictly excluding named subjects,
    /// demonstrative/positional references ("把上面那个移到右边"), size/tone edits ("放大一点",
    /// "换成蓝色"), and explicit desktop placement commands ("放到左上角", "移到左边", "居中").
    static func isBareObjectlessDirectionalBubbleNudge(_ text: String) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(text).trimmed
        guard !stripped.isEmpty,
              let p = Prefix(stripped),
              p.bare, !p.named, !p.owned, !p.hasReference,
              p.control.position == nil, p.control.match == nil, p.leadingAction == nil else {
            return false
        }
        guard let parsed = local(stripped, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true),
              parsed.action == nil,
              parsed.move != nil || parsed.anchor != nil else {
            return false
        }
        if parsed.anchor != nil {
            let compact = String(p.rest.filter { !$0.isWhitespace })
                .replacingOccurrences(of: #"^(?:再|稍微|稍稍|先)+"#, with: "", options: .regularExpression)
            return compact.hasPrefix("往") || compact.hasPrefix("向") || compact.hasPrefix("朝")
        }
        return parsed.move != nil
    }

    static func isReference(_ s: String) -> Bool {
        guard let p = Prefix(s) else { return false }
        return p.named && p.rest.isEmpty && p.leadingAction == nil
    }

    /// Unresolved assistant controls are questions, never desktop authorizations.
    /// Polite modal requests with a concrete mutation pass the Predicate-Specificity Gate.
    static func isNonCommand(_ text: String, hasVisibleReply: Bool = true) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(text)
        let s = stripped.trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "，,。!.！"))
        guard !s.isEmpty else { return false }
        let blockedByDictationOrDesktop = isDictationOrDesktopVerb(s) && !isStrictNamedBubbleDelete(s, hasVisibleReply: hasVisibleReply)
        if isExplicitNegation(s) || isStateVerificationQuestion(s) || isAppearanceOrWhyQuestion(s) ||
            blockedByDictationOrDesktop || mentionsExternalWindowModal(s, hasVisibleReply: hasVisibleReply) || asksForTone(s) {
            return true
        }
        let compact = String(s.filter { !$0.isWhitespace })
        let hasQuestionEnding = compact.hasSuffix("吗") || compact.hasSuffix("呢") || compact.hasSuffix("？") || compact.hasSuffix("?")
        let hasPoliteModalLead = ["你能不能", "你可不可以", "能不能", "可不可以", "能否", "你能", "你可以"].contains(where: compact.hasPrefix)
        let hasPostSubjectModal = containsPostSubjectModalQuestion(compact)
        guard hasQuestionEnding || hasPoliteModalLead || hasPostSubjectModal else {
            return false
        }
        return parseLocal(stripped, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: hasVisibleReply, skipNonCommandCheck: true) == nil
    }

    private static let modelControlMutationCues: [String] = [
        "挡", "遮", "碍事", "看不清", "看不见", "让一让", "让开", "让", "挪", "移",
        "靠", "放", "摆", "停", "居", "调", "变", "改", "换", "设", "缩", "放大",
        "增大", "减小", "大一点", "小一点", "大一号", "小一号", "更大", "更小",
        "太小", "太大", "偏小", "偏大", "有点小", "有点大", "大过头",
        "关", "收", "隐", "消", "恢复", "默认", "往", "向", "朝"
    ]

    static func canApplyModelControl(_ text: String, hasVisibleReply: Bool = true) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(text)
        let blockedByDictationOrDesktop = isDictationOrDesktopVerb(stripped) && !isStrictNamedBubbleDelete(stripped, hasVisibleReply: hasVisibleReply)
        guard !isNonCommand(stripped, hasVisibleReply: hasVisibleReply),
              !asksForTone(stripped),
              !isAppearanceOrWhyQuestion(stripped),
              !blockedByDictationOrDesktop,
              !mentionsExternalWindowModal(stripped, hasVisibleReply: hasVisibleReply),
              !AssistantSurface.startsDesktopCommand(stripped) || Prefix(stripped)?.named == true else { return false }
        if assistantNouns.contains(where: stripped.contains) {
            guard let p = Prefix(stripped), p.named else { return false }
            if parseLocal(stripped, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: hasVisibleReply, skipNonCommandCheck: true) != nil {
                return true
            }
            return modelControlMutationCues.contains(where: p.rest.contains)
        }
        return stripped.range(
            of: #"(?:把|让|将|给).*(?:应用|窗口|网页|视频|播放器|输入框|文本框|鼠标|光标)"#,
            options: .regularExpression
        ) == nil
    }

    static func asksForTone(_ text: String) -> Bool {
        guard text.count <= 60, text.contains("色") else { return false }
        let s = SpokenPrefix.stripLeadingFillers(text).filter { !$0.isWhitespace }.trimmingCharacters(in: CharacterSet(charactersIn: "，,"))
        let nounGroup = assistantNouns.joined(separator: "|")
        return s.range(
            of: "^(?:(?:我是|我)?(?:叫|让)你(?:自己)?|(?:请你|帮我|给我)?(?:把)?(?:你的|这个|那个|这一条|那一条)?(?:\(nounGroup)))[,，]?(?:稍微)?(?:变|换|改)(?:个|一下)?(?:颜)?色的?[吧啊呀。！!]*$",
            options: .regularExpression
        ) != nil
    }

    static func needsClarification(_ text: String) -> Bool {
        if asksForTone(text) { return true }
        let stripped = SpokenPrefix.stripLeadingFillers(text)
        guard assistantNouns.contains(where: stripped.contains),
              !mentionsExternalWindowModal(stripped),
              !isAppearanceOrWhyQuestion(stripped) else { return false }
        let subject = stripped.replacingOccurrences(
            of: #"^(?:请)?(?:不要|不用|别)"#,
            with: "",
            options: .regularExpression
        )
        guard let p = Prefix(subject), p.named, !isReference(stripped) else { return false }
        if AssistantSurface.containsNextAction(p.rest)
            || hasSequentialDesktopOrDisposalAction(stripped)
            || p.rest.contains("设置") { return false }
        if p.owned { return true }
        if isNonCommand(stripped) { return true }
        return ["能", "可以", "稍微", "调", "变", "改", "换", "颜色", "大小", "字体", "往", "向", "大", "小", "放大", "缩小"]
            .contains(where: p.rest.hasPrefix)
    }

    /// True when the utterance looks like an assistant surface control or reference
    /// rather than a desktop app action or external window/modal command.
    static func isLikelyAssistantControl(_ text: String) -> Bool {
        let stripped = SpokenPrefix.stripLeadingFillers(text).trimmed
        let blockedByDictationOrDesktop = isDictationOrDesktopVerb(stripped) && !isStrictNamedBubbleDelete(stripped)
        guard !stripped.isEmpty,
              !mentionsExternalWindowModal(stripped),
              !isExplicitNegation(stripped),
              !isStateVerificationQuestion(stripped),
              !isAppearanceOrWhyQuestion(stripped),
              !blockedByDictationOrDesktop else {
            return false
        }
        if local(stripped, hasRecentReply: false, hasPriorStep: false) != nil {
            return true
        }
        if isReference(stripped) || needsClarification(stripped) {
            return true
        }
        if Prefix(stripped)?.named == true {
            return local(stripped, hasRecentReply: true, hasPriorStep: false) != nil
        }
        if !AssistantSurface.startsDesktopCommand(stripped),
           local(stripped, hasRecentReply: true, hasPriorStep: false) != nil {
            return true
        }
        return false
    }

    // The partial is never an authorization. A specifically named bubble
    // followed by an unfinished color still keeps the normal soft pause.
    static func isTintPartial(_ transcript: String) -> Bool {
        guard let p = Prefix(transcript), p.named, p.leadingAction == nil else { return false }
        guard let change = ["换成", "改成", "变成"].first(where: p.rest.hasPrefix) else { return false }
        let partial = p.rest.dropFirst(change.count)
        return ["蓝色", "白色", "黑色", "自动"].contains { ($0 + "吧").hasPrefix(partial) }
    }

    static func local(_ transcript: String, continuing: Bool) -> Self? {
        local(transcript, hasRecentReply: continuing, hasPriorStep: continuing, hasVisibleReply: true)
    }

    static func local(
        _ transcript: String,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool = true
    ) -> Self? {
        parseLocal(
            transcript,
            hasRecentReply: hasRecentReply,
            hasPriorStep: hasPriorStep,
            hasVisibleReply: hasVisibleReply,
            skipNonCommandCheck: false
        )
    }

    private static func containsPostSubjectModalQuestion(_ compact: String) -> Bool {
        guard let p = Prefix(compact),
              p.named || p.owned || (p.control.position != nil && (p.hasReference || p.isLineReference)) else {
            return false
        }
        return ["你能不能", "你可不可以", "能不能", "可不可以", "能否", "可以", "能"].contains(where: p.rest.hasPrefix)
    }

    private static func stripQuestionTail(_ text: String) -> (core: String, isQuestion: Bool) {
        var s = text.trimmingCharacters(in: CharacterSet(charactersIn: "。！!."))
        let hadQuestionMark = s.hasSuffix("？") || s.hasSuffix("?")
        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "？?"))
        var hasModalParticle = false
        if let last = s.last, "吗呢".contains(last) {
            hasModalParticle = true
            s.removeLast()
        } else if let last = s.last, "吧呀啊嘛".contains(last) {
            s.removeLast()
        }
        return (s, hadQuestionMark || hasModalParticle)
    }

    private static func stripPostSubjectModals(
        _ text: String,
        hasNamedSubject: Bool
    ) -> (core: String, usedBareInanimateNeng: Bool, hasPostModalLead: Bool) {
        var s = text
        var usedPolite = false
        var usedBareNeng = false
        var hasPostModalLead = false
        for _ in 0..<4 {
            if let token = ["你能不能", "你可不可以", "能不能", "可不可以", "能否", "可以", "帮我", "给我", "麻烦你", "麻烦", "请", "稍微", "稍稍"]
                .first(where: { s.hasPrefix($0) }) {
                s.removeFirst(token.count)
                if !["稍微", "稍稍"].contains(token) {
                    usedPolite = true
                    hasPostModalLead = true
                }
                continue
            }
            if s.hasPrefix("能") {
                s.removeFirst()
                if hasNamedSubject && !usedPolite {
                    usedBareNeng = true
                }
                usedPolite = true
                continue
            }
            break
        }
        if usedPolite, let prep = ["把", "将", "让", "给"].first(where: { s.hasPrefix($0) }) {
            s.removeFirst(prep.count)
            usedBareNeng = false
        }
        return (s, usedBareNeng, hasPostModalLead)
    }

    private static func isFontOrSizeComplaint(_ text: String) -> Bool {
        let full = stripQuestionTail(text).core
        let firstClause: String
        if let sep = full.firstIndex(where: { "，,".contains($0) }) {
            firstClause = String(full[..<sep])
        } else {
            firstClause = full
        }
        var s = firstClause
        guard let fontToken = ["的字号", "字号", "的字体", "字体", "的字", "字", "的大小", "大小", "的尺寸", "尺寸"]
            .first(where: { s.hasPrefix($0) }) else {
            return false
        }
        s.removeFirst(fontToken.count)
        if s.hasPrefix("稍微") || s.hasPrefix("稍稍") {
            s.removeFirst(2)
        }
        return parseComplaintSize(s) != nil
    }

    private static func parseLocal(
        _ transcript: String,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool,
        skipNonCommandCheck: Bool
    ) -> Self? {
        let stripped = SpokenPrefix.stripLeadingFillers(transcript)
        if let persistent = parsePersistentTone(stripped) {
            return persistent
        }
        let isNamedBubbleDelete = isStrictNamedBubbleDelete(stripped, hasVisibleReply: hasVisibleReply)
        guard !mentionsExternalWindowModal(stripped, hasVisibleReply: hasVisibleReply),
              !isExplicitNegation(stripped),
              !isStateVerificationQuestion(stripped),
              !isAppearanceOrWhyQuestion(stripped),
              (!isDictationOrDesktopVerb(stripped) || isNamedBubbleDelete),
              let p = Prefix(stripped) else {
            return nil
        }
        let effectiveHasRecent = hasRecentReply || (p.hadExplicitYouRequestLead && hasVisibleReply)
        let hasDirectionalRef = p.control.position == .previous || (p.control.position != nil && p.hasReference)
        let positionedRef = (p.control.position != nil && p.control.match != nil && effectiveHasRecent) ||
            (hasDirectionalRef && (effectiveHasRecent || hasVisibleReply || p.isLineReference))
        let hasRefFontComplaint = effectiveHasRecent && p.hasReference && isFontOrSizeComplaint(p.rest)
        guard p.named || p.bare || p.owned || positionedRef || hasRefFontComplaint else {
            return nil
        }
        if !skipNonCommandCheck && isNonCommand(stripped, hasVisibleReply: hasVisibleReply) {
            return nil
        }

        var result = p.control
        if p.named && result.position == nil && result.match == nil {
            result.position = .current
        }

        let (tailStripped, isQuestion) = stripQuestionTail(p.rest)
        let (core, usedBareInanimateNeng, hasPostModalLead) = stripPostSubjectModals(
            tailStripped,
            hasNamedSubject: p.named || p.owned
        )
        let hasPoliteModal = p.hasPoliteModalLead || hasPostModalLead
        if isQuestion && (!hasPoliteModal || usedBareInanimateNeng) {
            return nil
        }

        if let action = p.leadingAction {
            if p.leadingActionRequiresDeleteFirewall && !isNamedBubbleDelete {
                return nil
            }
            let s = tailStripped.trimmingCharacters(in: CharacterSet(charactersIn: "了吧呀啊"))
            guard s.isEmpty else { return nil }
            result.action = action
            return result
        }

        let hasSubjectAuthority = p.named || p.owned || positionedRef

        if let single = parseClauseCore(
            core,
            hasSubjectAuthority: hasSubjectAuthority,
            hasReference: p.hasReference,
            hasRecentReply: effectiveHasRecent,
            hasPriorStep: hasPriorStep,
            hasVisibleReply: hasVisibleReply,
            isQuestion: isQuestion,
            usedBareInanimateNeng: usedBareInanimateNeng,
            allowDismiss: p.named || positionedRef,
            allowNamedDismiss: p.named,
            allowDeleteDismiss: isNamedBubbleDelete
        ) {
            result.move = single.move
            result.action = single.action
            result.anchor = single.anchor
            result.persistsPreference = single.persistsPreference
            return result
        }

        if let combined = parseTwoClauses(
            core,
            hasSubjectAuthority: hasSubjectAuthority,
            hasReference: p.hasReference,
            hasRecentReply: effectiveHasRecent,
            hasPriorStep: hasPriorStep,
            hasVisibleReply: hasVisibleReply,
            isQuestion: isQuestion,
            usedBareInanimateNeng: usedBareInanimateNeng
        ) {
            result.move = combined.move
            result.action = combined.action
            result.anchor = combined.anchor
            result.persistsPreference = combined.persistsPreference
            return result
        }

        return nil
    }

    private static func parseClauseCore(
        _ core: String,
        hasSubjectAuthority: Bool,
        hasReference: Bool,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool,
        isQuestion: Bool,
        usedBareInanimateNeng: Bool,
        allowDismiss: Bool,
        allowNamedDismiss: Bool = false,
        allowDeleteDismiss: Bool = false
    ) -> ReplyControl? {
        var result = ReplyControl()
        var s = core
        @discardableResult func take(_ options: String...) -> String? {
            guard let token = options.first(where: { s.hasPrefix($0) }) else { return nil }
            s.removeFirst(token.count)
            return token
        }

        if allowDismiss && !(isQuestion && usedBareInanimateNeng) {
            if allowNamedDismiss {
                take("给")
            }
            if take("关闭", "关掉", "收起", "消失", "隐藏") != nil {
                while take("了", "吧", "呀", "啊") != nil {}
                if s.isEmpty {
                    result.action = .dismiss
                    return result
                }
            } else if allowDeleteDismiss && take("删掉", "删了", "删除", "移除", "去掉") != nil {
                while take("了", "吧", "呀", "啊") != nil {}
                if s.isEmpty {
                    result.action = .dismiss
                    return result
                }
            }
            s = core
        }

        // Size / tone resets and explicit tone / size mutations.
        var repeatSize = take("再", "那就", "那") == "再"
        take("稍微", "稍稍")
        var consumedAttribute: String? = nil
        if hasSubjectAuthority || hasReference {
            consumedAttribute = take("的字号", "字号", "的字体", "字体", "的字", "字", "的大小", "大小", "的尺寸", "尺寸", "的颜色", "颜色", "的配色", "配色")
            if take("再", "稍微", "稍稍") == "再" {
                repeatSize = true
            }
        }
        let afterAttribute = s

        // Named bubble tone shorthand such as `"气泡字幕配色"` / `"气泡配色"` / `"字幕配色"` maps to automatic tone.
        if hasSubjectAuthority, !isQuestion,
           consumedAttribute == "配色" || consumedAttribute == "的配色" {
            var rem = s
            while let p = ["吧", "呀", "啊"].first(where: { rem.hasPrefix($0) }) {
                rem.removeFirst(p.count)
            }
            if rem.isEmpty {
                result.action = .automatic
                return result
            }
        }

        let resetSizeTokens = [
            "恢复成默认大小", "恢复默认大小", "改回默认大小", "调回默认大小", "回到默认大小",
            "恢复成默认字号", "恢复默认字号", "恢复原大小", "默认大小", "恢复大小", "原来大小", "原本大小", "默认字号"
        ]
        if let resetToken = resetSizeTokens.first(where: { s.hasPrefix($0) }) {
            s.removeFirst(resetToken.count)
            take("吧", "呀", "啊")
            if s.isEmpty && !(isQuestion && usedBareInanimateNeng) && (hasSubjectAuthority || hasRecentReply) {
                result.action = .resetSize
                return result
            }
            return nil
        }

        let resetToneTokens = [
            "恢复成默认颜色", "恢复成自动配色", "恢复默认颜色", "恢复默认配色", "改回默认颜色", "换回默认颜色",
            "恢复自动配色", "恢复自动颜色", "恢复自动", "恢复默认",
            "默认颜色", "默认配色", "恢复颜色",
            "自动配色", "自动颜色", "自动变色", "自动模式"
        ]
        if let toneReset = resetToneTokens.first(where: { s.hasPrefix($0) }) {
            s.removeFirst(toneReset.count)
            take("吧", "呀", "啊")
            let authorized = toneReset == "自动模式"
                ? hasSubjectAuthority
                : (hasSubjectAuthority || hasRecentReply)
            if s.isEmpty && !(isQuestion && usedBareInanimateNeng) && authorized {
                result.action = .automatic
                return result
            }
            return nil
        }

        let restBeforeColor = s
        if take("变个颜色", "换个颜色", "改个颜色") != nil { take("，", ",") }
        if take("改成", "变成", "换成", "设为", "换为", "改为", "调成") != nil ||
            (s.hasPrefix("变") && ["黑", "蓝", "白"].contains(where: s.dropFirst().hasPrefix) && take("变") != nil) {
            if isQuestion && usedBareInanimateNeng { return nil }
            switch take("蓝色", "蓝底", "黑色", "黑底", "白色", "白底", "自动配色", "自动颜色", "默认颜色", "默认配色", "自动", "蓝", "黑", "白") {
            case "蓝色", "蓝底", "蓝": result.action = .blue
            case "黑色", "黑底", "黑": result.action = .black
            case "白色", "白底", "白": result.action = .white
            case "自动配色", "自动颜色", "默认颜色", "默认配色", "自动": result.action = .automatic
            default: return nil
            }
            take("吧", "呀", "啊")
            return s.isEmpty ? result : nil
        } else {
            s = restBeforeColor
            let growVerbs = ["放大", "变大", "调大", "增大", "更大", "大一号", "大"]
            let shrinkVerbs = ["缩回来", "缩回去", "缩回", "缩小", "变小", "调小", "减小", "更小", "小一号", "小"]
            let sizeOptions = ["缩回来", "缩回去", "缩回", "缩小", "放大", "变大", "变小", "调大", "调小", "增大", "减小", "更大", "更小", "大一号", "小一号", "大", "小"]
            if let size = sizeOptions.first(where: { s.hasPrefix($0) }) {
                s.removeFirst(size.count)
                let amount = take("一点点", "一点儿", "一点", "点儿", "一些", "点", "一下", "些")
                let isExplicitDeltaVerb = ["更大", "更小", "大一号", "小一号", "缩回", "缩回来", "缩回去"].contains(size)
                if isQuestion && usedBareInanimateNeng && amount == nil && !repeatSize && !isExplicitDeltaVerb {
                    return nil
                }
                guard hasSubjectAuthority || hasRecentReply || hasPriorStep || repeatSize || amount != nil || isExplicitDeltaVerb else {
                    return nil
                }
                take("吧", "呀", "啊")
                if s.isEmpty {
                    result.action = growVerbs.contains(size) ? .larger : (shrinkVerbs.contains(size) ? .smaller : nil)
                    if result.action != nil { return result }
                }
            }
        }

        // Complaint-polarity mapping (only when subject-authorized or a reply was recently shown).
        if (hasSubjectAuthority || hasRecentReply), !isQuestion {
            if let complaintAction = parseComplaintSize(afterAttribute) {
                result.action = complaintAction
                return result
            }
        }

        // Corner / center anchor placement (distinct from relative `往/向/朝` nudges).
        if (hasSubjectAuthority || hasRecentReply), !(isQuestion && usedBareInanimateNeng),
           let anchor = parseAnchor(core, hasSubjectAuthority: hasSubjectAuthority) {
            result.anchor = anchor
            return result
        }

        // Relative movement (explicit vectors work whenever `hasSubjectAuthority || hasRecentReply`;
        // directionless continuations require `hasPriorStep`).
        if !(isQuestion && usedBareInanimateNeng),
           let motion = parseMotion(
               core,
               hasSubjectAuthority: hasSubjectAuthority,
               hasRecentReply: hasRecentReply,
               hasPriorStep: hasPriorStep
           ) {
            result.move = motion
            return result
        }

        return nil
    }

    private static func parseComplaintSize(_ core: String) -> Action? {
        var s = core
        @discardableResult func take(_ options: String...) -> String? {
            guard let token = options.first(where: { s.hasPrefix($0) }) else { return nil }
            s.removeFirst(token.count)
            return token
        }
        take("还是", "现在", "目前", "觉得", "感觉", "看起来", "显得")
        let largerComplaints = ["太小了一点", "太小点", "太小", "偏小", "有点小", "稍微有点小", "小了点", "小了一点", "小了些"]
        let smallerComplaints = ["大过头", "太大了一点", "太大点", "太大", "偏大", "有点大", "稍微有点大", "大了点", "大了一点", "大了些"]
        if let hit = largerComplaints.first(where: { s.hasPrefix($0) }) {
            s.removeFirst(hit.count)
            take("了", "吧", "呀", "啊")
            return s.isEmpty ? .larger : nil
        }
        if let hit = smallerComplaints.first(where: { s.hasPrefix($0) }) {
            s.removeFirst(hit.count)
            take("了", "吧", "呀", "啊")
            return s.isEmpty ? .smaller : nil
        }
        return nil
    }

    private static func parseAnchor(_ text: String, hasSubjectAuthority: Bool) -> ReplyAnchorPosition? {
        var s = text
        @discardableResult func take(_ options: String...) -> String? {
            guard let token = options.first(where: { s.hasPrefix($0) }) else { return nil }
            s.removeFirst(token.count)
            return token
        }
        take("再", "稍微", "稍稍", "先")
        if hasSubjectAuthority {
            take("的位置", "位置")
        }
        // Directional `<往/向/朝><corner>角` without trailing nudge verb/amount resolves to the corner anchor;
        // other `往/向/朝` phrases keep the relative nudge parser (`parseMotion`).
        if take("往", "向", "朝") != nil {
            let cornerMap: [(String, ReplyAnchorPosition)] = [
                ("左上角", .topLeft), ("右上角", .topRight), ("左下角", .bottomLeft), ("右下角", .bottomRight)
            ]
            guard let (token, pos) = cornerMap.first(where: { s.hasPrefix($0.0) }) else { return nil }
            s.removeFirst(token.count)
            take("位置", "去", "那", "那里", "这", "这里")
            take("吧", "呀", "啊")
            return s.isEmpty ? pos : nil
        }
        let verbPrep = take("移动到", "挪动到", "移动回", "挪动回", "移到", "挪到", "放到", "放在", "摆到", "摆在",
                            "停在", "停到", "置于", "放至", "移至", "挪至", "放回", "移回", "挪回", "回到",
                            "靠到", "靠在", "贴到", "贴在", "贴至", "调到")
        let barePlaceVerb = verbPrep == nil ? take("放", "摆", "停", "居", "去", "到", "靠", "贴") : nil
        guard verbPrep != nil || barePlaceVerb != nil || s == "居中" else { return nil }
        if barePlaceVerb == "居", take("中") != nil {
            take("吧", "呀", "啊")
            return s.isEmpty ? .center : nil
        }
        let anchorMap: [(String, ReplyAnchorPosition)] = [
            ("左上角", .topLeft), ("右上角", .topRight), ("左下角", .bottomLeft), ("右下角", .bottomRight),
            ("正中间", .center), ("正中央", .center), ("中间", .center), ("正中", .center), ("中央", .center)
        ]
        let cardinalEdgeMap: [(String, ReplyAnchorPosition)] = [
            ("最左边", .left), ("最左侧", .left), ("左边", .left), ("左侧", .left), ("左面", .left),
            ("最右边", .right), ("最右侧", .right), ("右边", .right), ("右侧", .right), ("右面", .right),
            ("最上边", .top), ("最上面", .top), ("最上方", .top), ("上边", .top), ("上面", .top), ("上方", .top), ("顶部", .top),
            ("最下边", .bottom), ("最下面", .bottom), ("最下方", .bottom), ("下边", .bottom), ("下面", .bottom), ("下方", .bottom), ("底部", .bottom)
        ]
        let isNudgeVerb = verbPrep == "挪到" || verbPrep == "挪动到" || verbPrep == "挪回" || verbPrep == "挪至"
        var resolved: ReplyAnchorPosition?
        if let (token, pos) = anchorMap.first(where: { s.hasPrefix($0.0) }) {
            s.removeFirst(token.count)
            resolved = pos
        } else if !isNudgeVerb, let (token, pos) = cardinalEdgeMap.first(where: { s.hasPrefix($0.0) }) {
            s.removeFirst(token.count)
            resolved = pos
        } else if verbPrep != nil || barePlaceVerb == "放" || barePlaceVerb == "摆" || barePlaceVerb == "停" {
            let shortMap: [(String, ReplyAnchorPosition)] = [
                ("左上", .topLeft), ("右上", .topRight), ("左下", .bottomLeft), ("右下", .bottomRight)
            ]
            if let (token, pos) = shortMap.first(where: { s.hasPrefix($0.0) }) {
                s.removeFirst(token.count)
                resolved = pos
            }
        }
        guard let resolved else { return nil }
        take("位置", "去", "那", "那里", "这", "这里")
        take("吧", "呀", "啊")
        return s.isEmpty ? resolved : nil
    }

    private static func parseMotion(
        _ text: String,
        hasSubjectAuthority: Bool,
        hasRecentReply: Bool,
        hasPriorStep: Bool
    ) -> ReplyAdjustment? {
        var s = text
        @discardableResult func take(_ options: String...) -> String? {
            guard let token = options.first(where: { s.hasPrefix($0) }) else { return nil }
            s.removeFirst(token.count)
            return token
        }
        if hasSubjectAuthority {
            take("的位置", "位置")
        }
        take("稍微", "稍稍")
        let repeated = take("再", "继续")
        take("稍微", "稍稍")
        let multiplier = take("多", "少")
        let verb = take("移动", "挪动", "挪", "移")
        take("稍微", "稍稍")
        let axis = take("往", "向", "朝", "到", "靠")
        let directions: [String: ReplyAdjustment] = [
            "左上": .upLeft, "右上": .upRight, "左下": .downLeft, "右下": .downRight,
            "左": .left, "右": .right, "上": .up, "下": .down
        ]
        let direction = take("左上", "右上", "左下", "右下", "左", "右", "上", "下").flatMap { directions[$0] }
        let placeSuffix = direction != nil ? take("边", "角", "侧", "方") : nil
        take("稍微", "稍稍")
        let after = verb == nil ? take("移动", "挪动", "挪", "移") : nil
        let yieldVerb = (verb == nil && after == nil && direction != nil && axis != nil) ? take("让一让", "让一下", "让") : nil
        if direction != nil, verb != nil { take("去") }
        let amount = take("一点点", "一点儿", "一些", "一点", "点儿", "点", "一下")
        take("吧", "呀", "啊")
        guard s.isEmpty else { return nil }
        if let direction {
            let axisWithPlaceSuffix = (axis == "往" || axis == "向" || axis == "朝") && placeSuffix != nil
            guard multiplier == nil,
                  verb != nil || after != nil || yieldVerb != nil || (axis != nil && amount != nil) ||
                  axisWithPlaceSuffix ||
                  (axis == "靠" && (hasSubjectAuthority || hasRecentReply)),
                  hasSubjectAuthority || hasRecentReply else { return nil }
            return direction
        }
        guard hasPriorStep, verb != nil, axis == nil, amount != nil else { return nil }
        if multiplier == "多" { return .further }
        if multiplier == "少" { return .less }
        return repeated == nil ? nil : .again
    }

    private static func parseTwoClauses(
        _ core: String,
        hasSubjectAuthority: Bool,
        hasReference: Bool,
        hasRecentReply: Bool,
        hasPriorStep: Bool,
        hasVisibleReply: Bool,
        isQuestion: Bool,
        usedBareInanimateNeng: Bool
    ) -> ReplyControl? {
        let joiners = ["，顺便再", ",顺便再", "，顺便", ",顺便", "，同时", ",同时", "，并且", ",并且",
                       "，并", ",并", "，再", ",再", "顺便再", "顺便", "同时", "并且", "并", "再", "，", ","]
        for idx in core.indices where idx > core.startIndex {
            let tail = core[idx...]
            for joiner in joiners where tail.hasPrefix(joiner) {
                let left = String(core[..<idx]).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                let afterJoiner = String(tail.dropFirst(joiner.count)).trimmingCharacters(in: CharacterSet(charactersIn: "，, "))
                guard !left.isEmpty, !afterJoiner.isEmpty else { continue }
                var candidates = [afterJoiner]
                if joiner.hasSuffix("再") && !afterJoiner.hasPrefix("再") {
                    candidates.append("再" + afterJoiner)
                }
                guard let c1 = parseClauseCore(
                    left,
                    hasSubjectAuthority: hasSubjectAuthority,
                    hasReference: hasReference,
                    hasRecentReply: hasRecentReply,
                    hasPriorStep: hasPriorStep,
                    hasVisibleReply: hasVisibleReply,
                    isQuestion: isQuestion,
                    usedBareInanimateNeng: usedBareInanimateNeng,
                    allowDismiss: false
                ) else { continue }

                for right in candidates {
                    guard let c2 = parseClauseCore(
                        right,
                        hasSubjectAuthority: hasSubjectAuthority,
                        hasReference: hasReference,
                        hasRecentReply: hasRecentReply,
                        hasPriorStep: hasPriorStep,
                        hasVisibleReply: hasVisibleReply,
                        isQuestion: isQuestion,
                        usedBareInanimateNeng: usedBareInanimateNeng,
                        allowDismiss: false
                    ) else { continue }

                    if c1.action == .dismiss || c2.action == .dismiss { continue }
                    let c1HasSpatial = c1.move != nil || c1.anchor != nil
                    let c2HasSpatial = c2.move != nil || c2.anchor != nil
                    if c1HasSpatial && !c2HasSpatial, c1.action == nil, let act = c2.action {
                        return ReplyControl(move: c1.move, action: act, anchor: c1.anchor)
                    }
                    if c2HasSpatial && !c1HasSpatial, c2.action == nil, let act = c1.action {
                        return ReplyControl(move: c2.move, action: act, anchor: c2.anchor)
                    }
                    if !c1HasSpatial && !c2HasSpatial, let act = c1.action, c2.action == act {
                        return ReplyControl(action: act)
                    }
                }
            }
        }
        return nil
    }
}
