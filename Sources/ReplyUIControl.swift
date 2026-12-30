import Foundation
import CoreGraphics

/// Structured UI adjustment specification emitted by a model turn (`kind == "reply_ui"`
/// or embedded `reply_ui` payload), strictly gated by `ReplyUIAuthorization`.
struct ReplyUISpec: Equatable, Sendable {
    enum SizeChange: String, CaseIterable, Codable, Sendable {
        case small, normal, large, huge, larger, smaller, reset

        var targetSize: ReplyLayout.Size? {
            switch self {
            case .small: return .compact
            case .normal, .reset: return .regular
            case .large: return .large
            case .huge: return .extraLarge
            case .larger, .smaller: return nil
            }
        }

        var stepDelta: Int? {
            switch self {
            case .larger: return 1
            case .smaller: return -1
            default: return nil
            }
        }
    }

    var target: String?
    var move: ReplyAdjustment?
    var anchor: ReplyAnchorPosition?
    var x: Double?
    var y: Double?
    var size: SizeChange?
    var tone: ReplyTone?
    var dismiss: Bool = false
    var summary: String?
    var color: String? = nil

    init(
        target: String? = nil,
        move: ReplyAdjustment? = nil,
        anchor: ReplyAnchorPosition? = nil,
        x: Double? = nil,
        y: Double? = nil,
        size: SizeChange? = nil,
        tone: ReplyTone? = nil,
        dismiss: Bool = false,
        summary: String? = nil,
        color: String? = nil
    ) {
        self.target = target
        self.move = move
        self.anchor = anchor
        self.x = x
        self.y = y
        self.size = size
        self.tone = tone
        self.dismiss = dismiss
        self.summary = summary
        self.color = color
    }

    var resolvedTarget: String {
        let clean = target?.trimmed.lowercased() ?? ""
        return clean.isEmpty ? "r1" : clean
    }

    static func isMarkTarget(_ target: String?) -> Bool {
        guard let clean = target?.trimmed.lowercased(), !clean.isEmpty else { return false }
        if clean == "marks" || clean == "all_marks" {
            return true
        }
        guard clean.hasPrefix("m"), clean.count >= 2 else { return false }
        let suffix = clean.dropFirst()
        guard let num = Int(suffix), (1...99).contains(num), suffix == "\(num)" else {
            return false
        }
        return true
    }

    var targetsAnnotationMark: Bool {
        Self.isMarkTarget(target)
    }

    var resolvedMarkColor: String? {
        guard targetsAnnotationMark else { return nil }
        if let color, let canonical = AnnotationStore.parseExplicitColor(color) {
            return canonical
        }
        if let tone {
            switch tone {
            case .white: return "white"
            case .black: return "black"
            case .blue: return "blue"
            case .automatic: return "red"
            }
        }
        return nil
    }

    static func parse(from object: [String: Any]) -> ReplyUISpec? {
        let allowedKeys: Set<String> = [
            "kind", "target", "move", "anchor", "x", "y", "size", "tone", "color", "dismiss", "summary"
        ]
        let nonNullKeys = Set(object.compactMap { $0.value is NSNull ? nil : $0.key })
        guard nonNullKeys.isSubset(of: allowedKeys) else { return nil }
        if let kindVal = object["kind"], !(kindVal is NSNull) {
            guard let kindStr = (kindVal as? String)?.trimmed.lowercased(), kindStr == "reply_ui" else {
                return nil
            }
        }

        func optionalLowerString(_ key: String) -> (present: Bool, value: String?) {
            guard let raw = object[key], !(raw is NSNull) else { return (false, nil) }
            guard let str = raw as? String else { return (true, nil) }
            let clean = str.trimmed.lowercased()
            return clean.isEmpty ? (false, nil) : (true, clean)
        }

        func finiteDouble(_ key: String) -> (present: Bool, value: Double?) {
            guard let raw = object[key], !(raw is NSNull) else { return (false, nil) }
            guard let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() else {
                return (true, nil)
            }
            let val = num.doubleValue
            return val.isFinite ? (true, val) : (true, nil)
        }

        let targetRaw = optionalLowerString("target")
        let target: String?
        if targetRaw.present {
            guard let value = targetRaw.value,
                  ["r1", "r2", "all"].contains(value) || isMarkTarget(value) else { return nil }
            target = value
        } else {
            target = nil
        }
        let isMark = isMarkTarget(target)

        let moveRaw = optionalLowerString("move")
        let move: ReplyAdjustment?
        if moveRaw.present {
            guard let value = moveRaw.value, let parsed = ReplyAdjustment(rawValue: value) else { return nil }
            move = parsed
        } else {
            move = nil
        }

        let anchorRaw = optionalLowerString("anchor")
        let anchor: ReplyAnchorPosition?
        if anchorRaw.present {
            guard let value = anchorRaw.value, let parsed = ReplyAnchorPosition(rawValue: value) else { return nil }
            anchor = parsed
        } else {
            anchor = nil
        }

        let xRaw = finiteDouble("x")
        let yRaw = finiteDouble("y")
        if xRaw.present && xRaw.value == nil { return nil }
        if yRaw.present && yRaw.value == nil { return nil }
        guard (xRaw.value == nil) == (yRaw.value == nil) else { return nil }

        let sizeRaw = optionalLowerString("size")
        let size: SizeChange?
        if sizeRaw.present {
            guard let value = sizeRaw.value, let parsed = SizeChange(rawValue: value) else { return nil }
            size = parsed
        } else {
            size = nil
        }

        let toneRaw = optionalLowerString("tone")
        let tone: ReplyTone?
        let markColorFromTone: String?
        if toneRaw.present {
            guard let value = toneRaw.value else { return nil }
            if isMark {
                let parsedTone = ReplyTone(rawValue: value)
                let parsedMarkColor = AnnotationStore.parseExplicitColor(value)
                guard parsedTone != nil || parsedMarkColor != nil else { return nil }
                tone = parsedTone
                markColorFromTone = parsedMarkColor
            } else {
                guard let parsed = ReplyTone(rawValue: value) else { return nil }
                tone = parsed
                markColorFromTone = nil
            }
        } else {
            tone = nil
            markColorFromTone = nil
        }

        let colorRaw = optionalLowerString("color")
        let explicitColor: String?
        if colorRaw.present {
            guard let value = colorRaw.value,
                  let canonical = AnnotationStore.parseExplicitColor(value) else { return nil }
            explicitColor = canonical
        } else {
            explicitColor = nil
        }

        var dismiss = false
        if let rawDismiss = object["dismiss"], !(rawDismiss is NSNull) {
            guard let num = rawDismiss as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() else {
                return nil
            }
            dismiss = num.boolValue
        }

        var summary: String?
        if let rawSummary = object["summary"], !(rawSummary is NSNull) {
            guard let str = rawSummary as? String else { return nil }
            let clean = str.trimmed
            guard clean.count <= 240, clean == clean.redacted else { return nil }
            if !clean.isEmpty { summary = clean }
        }

        let hasCoords = xRaw.value != nil && yRaw.value != nil
        let color: String?

        if isMark {
            // Anchored screen marks ONLY allow `dismiss` or recolor (`tone`/`color`);
            // `move`, `anchor`, coordinates, and `size` are strictly forbidden!
            guard move == nil, anchor == nil, !hasCoords, size == nil else {
                return nil
            }
            if let explicitColor, let markColorFromTone, explicitColor != markColorFromTone {
                return nil
            }
            if let explicitColor, tone == .automatic, explicitColor != "red" {
                return nil
            }
            color = explicitColor ?? markColorFromTone
            if dismiss {
                guard tone == nil, color == nil, markColorFromTone == nil else { return nil }
            } else {
                guard color != nil || tone != nil else { return nil }
            }
        } else {
            guard explicitColor == nil else { return nil }
            color = nil
            let spatialCount = (move != nil ? 1 : 0) + (anchor != nil ? 1 : 0) + (hasCoords ? 1 : 0)
            guard spatialCount <= 1 else { return nil }

            if dismiss {
                guard move == nil, anchor == nil, !hasCoords, size == nil, tone == nil else {
                    return nil
                }
            } else {
                guard target != "all" else { return nil }
                guard move != nil || anchor != nil || hasCoords || size != nil || tone != nil else {
                    return nil
                }
            }
        }

        return ReplyUISpec(
            target: target,
            move: move,
            anchor: anchor,
            x: xRaw.value,
            y: yRaw.value,
            size: size,
            tone: tone,
            dismiss: dismiss,
            summary: summary,
            color: color
        )
    }

    /// Converts normalized (`0...1000`) or pixel coordinates into a clamped AppKit top-left anchor.
    func appKitAnchor(
        in screenVisibleFrame: CGRect,
        coordinateSpace: ProviderCapabilities.CoordinateSpace = .norm1000,
        imagePixelSize: CGSize? = nil,
        panelSize: CGSize = .zero
    ) -> CGPoint? {
        guard let x, let y, x.isFinite, y.isFinite else { return nil }
        let safe = screenVisibleFrame.insetBy(dx: 8, dy: 8)
        guard safe.width >= 1, safe.height >= 1 else { return nil }
        let normX: CGFloat
        let normY: CGFloat
        switch coordinateSpace {
        case .imagePixels:
            guard let sz = imagePixelSize, sz.width > 0, sz.height > 0 else { return nil }
            normX = min(1, max(0, CGFloat(x) / sz.width))
            normY = min(1, max(0, CGFloat(y) / sz.height))
        case .norm1000:
            normX = min(1, max(0, CGFloat(x) / 1000.0))
            normY = min(1, max(0, CGFloat(y) / 1000.0))
        }
        let topLeftX = screenVisibleFrame.minX + screenVisibleFrame.width * normX
        let topLeftY = screenVisibleFrame.maxY - screenVisibleFrame.height * normY
        let clampedX = min(max(topLeftX.rounded(), safe.minX), max(safe.minX, safe.maxX - panelSize.width))
        let minAnchorY = min(safe.maxY, safe.minY + panelSize.height)
        let clampedY = min(max(topLeftY.rounded(), minAnchorY), safe.maxY)
        return CGPoint(x: clampedX, y: clampedY)
    }
}

/// 2-Clause Anti-Indirect-Prompt-Injection Firewall evaluated strictly on user-authored utterances.
enum ReplyUIAuthorization {
    private static let implicitCues: [String] = [
        "挡", "遮", "碍事", "看不清", "看不见", "让一让", "让开", "挪", "移",
        "靠左", "靠右", "靠上", "靠下", "左上", "右上", "左下", "右下",
        "字号", "太小", "太大", "放大", "缩小", "变大", "变小", "大一点", "小一点", "缩回",
        "换色", "变色", "深色", "浅色", "黑底", "白底", "蓝底", "白色", "黑色", "蓝色",
        "收起", "关掉它"
    ]

    private static let dismissCues: [String] = [
        "关掉", "关闭", "收起", "隐藏", "消失", "去掉", "撤掉", "别显示", "不要显示", "拿走"
    ]

    static let thirdPartyObjectNouns: [String] = [
        "应用", "软件", "窗口", "网页", "页面", "标签页", "标签", "浏览器", "程序",
        "视频", "播放器", "广告", "权限", "系统", "登录", "登陆", "更新", "安装",
        "报错", "错误", "文件", "文档", "图片", "照片", "消息", "记录", "邮件", "音乐",
        "表格", "联系人", "账号", "密钥", "key",
        "对话框", "聊天框", "输入框", "搜索框", "文本框", "电脑", "微信", "钉钉", "飞书", "QQ",
        "按钮", "侧边栏", "菜单", "目录", "列表", "面板", "通知", "卡片", "行号",
        "背景", "主题", "模式", "耳机", "商品", "代码"
    ]

    private static let desktopInspectionLeadVerbs: [String] = [
        "点击", "点", "看看", "查看", "看", "打开", "搜一下", "搜索", "查找",
        "切换", "选择", "选", "按", "输入", "打字", "写"
    ]

    private static let identificationWords: [String] = [
        "什么", "哪儿", "哪里", "谁", "多少", "几个"
    ]

    private static let adjustmentOrOcclusionVerbs: [String] = [
        "挡", "遮", "碍事", "看不清", "看不见", "挪", "移", "让一让", "让开",
        "变大", "变小", "调大", "调小", "放大", "缩小", "太小", "太大",
        "大一点", "小一点", "缩回", "换色", "变色", "换成", "改成", "变成",
        "收起", "关掉", "关闭"
    ]

    private static func startsWithDesktopOrInspectionVerb(_ text: String) -> Bool {
        var s = String(SpokenPrefix.stripLeadingFillers(text).filter { !$0.isWhitespace })
        let courtesyLeads = ["请问", "请你", "麻烦你", "帮我", "给我", "你能不能", "你可不可以", "能不能", "可不可以", "你可以", "你能", "能否", "可以", "请", "麻烦", "先", "再", "你"]
        for _ in 0..<4 {
            guard let lead = courtesyLeads.first(where: { s.hasPrefix($0) }) else { break }
            s.removeFirst(lead.count)
        }
        if s.hasPrefix("看不清") || s.hasPrefix("看不见") {
            return false
        }
        return desktopInspectionLeadVerbs.contains(where: { s.hasPrefix($0) })
    }

    static func resolveTargetIDs(for target: String?, in visibleTargets: [ReplyTarget]) -> [UInt64] {
        guard !visibleTargets.isEmpty else { return [] }
        let key = (target?.trimmed.lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "r1"
        switch key {
        case "all":
            return visibleTargets.map(\.id)
        case "r1":
            if let latest = visibleTargets.first(where: { $0.isLatest }) ?? visibleTargets.first {
                return [latest.id]
            }
            return []
        case "r2":
            if let earlier = visibleTargets.first(where: { !$0.isLatest }) {
                return [earlier.id]
            }
            return visibleTargets.count > 1 ? [visibleTargets[1].id] : []
        default:
            return []
        }
    }

    private static let nonMarkCompoundStrips: [String] = [
        "输入框", "搜索框", "文本框", "对话框", "聊天框", "提示框", "回答框", "回复框",
        "密码框", "编辑框", "下拉框", "复选框", "勾选框", "单选框", "选框", "边框", "画框", "相框",
        "朋友圈", "甜甜圈", "游泳圈", "泳圈", "呼啦圈", "救生圈", "生态圈",
        "娱乐圈", "商圈", "饭圈", "币圈", "怪圈", "光圈", "垫圈", "眼圈", "项圈", "花圈", "圈圈"
    ]

    private static let markReferenceCues: [String] = [
        "圈", "圆圈", "框", "红框", "蓝框", "标注", "标记", "高亮", "箭头", "记号"
    ]

    private static let markDismissCues: [String] = [
        "去掉", "清掉", "清除", "清空", "取消", "删掉", "删了", "删除", "关闭", "关掉",
        "撤掉", "移除", "收起", "隐藏", "消失", "别显示", "不要显示", "不要圈", "别圈", "不要标", "别标",
        "不要框", "别框", "不要画圈", "别画圈"
    ]

    private static let markNegatedDismissCues: [String] = [
        "不要去掉", "别去掉", "先别去掉", "不要删掉", "别删掉", "不要删", "别删", "先别删",
        "不要清掉", "别清掉", "不要清", "别清", "不要关掉", "别关掉", "不要关", "别关",
        "不要撤掉", "别撤掉", "不要撤", "别撤", "不要取消", "别取消", "先别取消",
        "不要移除", "别移除", "先别移除", "不要隐藏", "别隐藏", "不要收起", "别收起"
    ]

    private static let markNegatedDismissPattern =
        #"(?:先别|不要|别再|千万别|(?<![特分区别个])别)(?:把|将).{0,16}(?:去掉|清掉|清除|清空|删掉|删了|删除|关掉|关闭|撤掉|取消|移除|收起|隐藏)"#

    private static let markStopDisplayPattern =
        #"(?:别显示|不要显示|别圈|不要圈|别标|不要标|别框|不要框|别画圈|不要画圈)"#

    private static let markIDBoundaryPattern = #"(?<![a-z0-9_])m[1-9][0-9]?(?![a-z0-9_])"#

    private static let colorMarkPronounPattern =
        #"(?:红色|蓝色|绿色|黄色|橙色|紫色|白色|黑色|青色|灰色)(?:的?(?:那个|这个|那一个|这一个)|的(?=(?:去掉|清掉|清除|清空|取消|删掉|删了|删除|关闭|关掉|撤掉|移除|收起|隐藏|换成|改成|变成|调成|设为|改为|换为|变|换|改|$)))"#

    private static let markRecolorMutationCues: [String] = [
        "换色", "变色", "改色", "换成", "改成", "变成", "调成", "设为",
        "改为", "换为", "变为", "涂成", "标成", "弄成", "染成",
        "换个", "改个", "变个", "调为"
    ]

    private static let markRecolorVerbPattern =
        #"(?:换|改|变|调|设|涂|染)(?:成|为|个)?(?:红|蓝|绿|黄|橙|橘|紫|白|黑|青|灰)"#

    static func resolveMarkIDs(for target: String?, in activeMarks: [HighlightedTargetSnapshot]) -> [String] {
        guard !activeMarks.isEmpty, let clean = target?.trimmed.lowercased(), ReplyUISpec.isMarkTarget(clean) else {
            return []
        }
        if clean == "marks" || clean == "all_marks" {
            return activeMarks.map(\.markID)
        }
        return activeMarks.first(where: { $0.markID == clean }).map { [$0.markID] } ?? []
    }

    static func allows(
        _ spec: ReplyUISpec,
        userUtterance: String,
        visibleTargets: [ReplyTarget],
        activeMarks: [HighlightedTargetSnapshot],
        hasPendingQuestionOrConfirmation: Bool
    ) -> Bool {
        if spec.targetsAnnotationMark {
            // Strictly forbid move/anchor/coords/size on anchored screen marks.
            guard spec.move == nil, spec.anchor == nil, spec.x == nil, spec.y == nil, spec.size == nil else {
                return false
            }
            guard !hasPendingQuestionOrConfirmation,
                  !resolveMarkIDs(for: spec.target, in: activeMarks).isEmpty else {
                return false
            }
            guard !ReplyControl.mentionsExternalWindowModal(userUtterance, hasVisibleReply: true),
                  !ReplyControl.isStateVerificationQuestion(userUtterance),
                  !ReplyControl.isAppearanceOrWhyQuestion(userUtterance) else {
                return false
            }
            let compact = String(SpokenPrefix.stripLeadingFillers(userUtterance).filter { !$0.isWhitespace })
            let isExplicitDictationOrQuote =
                userUtterance.contains(where: { "“”「」『』《》\"".contains($0) }) ||
                compact.range(
                    of: #"^(?:请你?|麻烦你?|帮我|给我)?(?:输入|键入|写入|写下|打字|写上|粘贴)"#,
                    options: .regularExpression
                ) != nil ||
                ["在聊天框", "在对话框", "在输入框", "在备忘录"].contains(where: compact.contains)
            guard !isExplicitDictationOrQuote else { return false }

            // Strip non-mark UI/idiom compounds containing "框"/"圈" before checking mark references.
            let strippedCompounds = nonMarkCompoundStrips.reduce(compact) { acc, term in
                acc.replacingOccurrences(of: term, with: "")
            }
            let lower = compact.lowercased()
            let hasExplicitMarkNounOrID = markReferenceCues.contains(where: strippedCompounds.contains)
                || lower.range(of: markIDBoundaryPattern, options: .regularExpression) != nil

            let hasColorMarkPronoun: Bool = {
                guard !hasExplicitMarkNounOrID else { return false }
                guard !thirdPartyObjectNouns.contains(where: { compact.localizedCaseInsensitiveContains($0) }),
                      !ReplyControl.assistantNouns.contains(where: compact.contains) else {
                    return false
                }
                return compact.range(of: colorMarkPronounPattern, options: .regularExpression) != nil
            }()

            guard hasExplicitMarkNounOrID || hasColorMarkPronoun else { return false }

            // Evaluate negation BEFORE `if spec.dismiss` so `"不要把红圈去掉"`, `"别删掉那个标注"`,
            // `"先别取消标注"`, and `"不要圈那个按钮"` are strictly blocked.
            let hasNegatedDismiss = markNegatedDismissCues.contains(where: compact.contains)
                || compact.range(of: markNegatedDismissPattern, options: .regularExpression) != nil
            if hasNegatedDismiss {
                return false
            }

            let stopDisplayMatch = compact.range(of: markStopDisplayPattern, options: .regularExpression)
            let isAllowedStopDisplayNegation: Bool = {
                guard spec.dismiss, let match = stopDisplayMatch else { return false }
                let afterStop = String(compact[match.upperBound...])
                // Do NOT dismiss an existing mark on `"不要圈那个按钮"` / `"别圈输入框"` (preventing new circling of a desktop target).
                if thirdPartyObjectNouns.contains(where: { afterStop.localizedCaseInsensitiveContains($0) }) {
                    return false
                }
                return true
            }()

            if stopDisplayMatch != nil && !isAllowedStopDisplayNegation {
                return false
            }
            if ReplyControl.isExplicitNegation(userUtterance) && !isAllowedStopDisplayNegation {
                return false
            }

            if spec.dismiss {
                return isAllowedStopDisplayNegation || markDismissCues.contains(where: compact.contains)
            }
            guard spec.resolvedMarkColor != nil else { return false }
            return markRecolorMutationCues.contains(where: compact.contains)
                || compact.range(of: markRecolorVerbPattern, options: .regularExpression) != nil
        }
        return allows(
            spec,
            userUtterance: userUtterance,
            visibleTargets: visibleTargets,
            hasPendingQuestionOrConfirmation: hasPendingQuestionOrConfirmation
        )
    }

    static func allows(
        _ spec: ReplyUISpec,
        userUtterance: String,
        visibleTargets: [ReplyTarget],
        hasPendingQuestionOrConfirmation: Bool
    ) -> Bool {
        if spec.targetsAnnotationMark {
            // Fail closed when caller supplied no active mark context.
            return false
        }
        // Clause 1: No pending review/question, live target resolution, external modal / negation blocks.
        guard !hasPendingQuestionOrConfirmation, !visibleTargets.isEmpty else { return false }
        let targetKey = spec.resolvedTarget
        if targetKey == "all" && !spec.dismiss {
            return false
        }
        guard !resolveTargetIDs(for: targetKey, in: visibleTargets).isEmpty else {
            return false
        }
        guard !ReplyControl.mentionsExternalWindowModal(userUtterance, hasVisibleReply: true) else {
            return false
        }
        let hasAssistantNoun = ReplyControl.assistantNouns.contains(where: userUtterance.contains)
        let isOcclusionFrame = userUtterance.range(
            of: #"(?:挡住|遮住|挡到|遮到|盖住|碍事|让一让|让开|别挡|不要挡|别遮|不要遮)"#,
            options: .regularExpression
        ) != nil
        let isPureHideNegation = hasAssistantNoun && spec.dismiss &&
            (userUtterance.contains("别显示") || userUtterance.contains("不要显示")) &&
            !userUtterance.contains("不要关") && !userUtterance.contains("别关") &&
            !userUtterance.contains("不要移") && !userUtterance.contains("别移") &&
            !userUtterance.contains("不要变") && !userUtterance.contains("别变")
        if !isPureHideNegation && !isOcclusionFrame && ReplyControl.isExplicitNegation(userUtterance) {
            return false
        }
        if isOcclusionFrame && ReplyControl.isExplicitNegation(userUtterance) {
            // Allow "别挡住..." / "别遮..." occlusion avoidance while still blocking explicit control negations.
            let strippedOcclusion = userUtterance
                .replacingOccurrences(of: #"(?:别|不要)(?:挡住|遮住|挡到|遮到|盖住|挡|遮)"#, with: "", options: .regularExpression)
            if ReplyControl.isExplicitNegation(strippedOcclusion) {
                return false
            }
        }
        guard !ReplyControl.isStateVerificationQuestion(userUtterance),
              !ReplyControl.isAppearanceOrWhyQuestion(userUtterance) else {
            return false
        }
        let compactForDictation = String(SpokenPrefix.stripLeadingFillers(userUtterance).filter { !$0.isWhitespace })
        let isExplicitDictationOrQuote =
            userUtterance.contains(where: { "“”「」『』《》\"".contains($0) }) ||
            compactForDictation.range(
                of: #"^(?:请你?|麻烦你?|帮我|给我)?(?:输入|键入|写入|写下|打字|写上|粘贴)"#,
                options: .regularExpression
            ) != nil ||
            ["在聊天框", "在对话框", "在输入框", "在备忘录"].contains(where: compactForDictation.contains)
        guard !isExplicitDictationOrQuote else {
            return false
        }
        let isCompanionBubbleAdjustment: Bool = {
            guard hasAssistantNoun, !spec.dismiss,
                  AssistantSurface.containsNextAction(userUtterance),
                  !AssistantSurface.startsDesktopCommand(userUtterance) else {
                return false
            }
            let separators = ["然后", "接着", "随后", "并且", "并", "再", "，", ",", "。", "；", ";"]
            for sep in separators {
                if let range = userUtterance.range(of: sep) {
                    let head = String(userUtterance[..<range.lowerBound]).trimmed
                    guard !head.isEmpty, ReplyControl.assistantNouns.contains(where: head.contains) else { continue }
                    if let parsed = ReplyControl.local(head, hasRecentReply: true, hasPriorStep: true, hasVisibleReply: true) {
                        if parsed.action != .dismiss { return true }
                        continue
                    }
                    if ReplyControl.canApplyModelControl(head),
                       !ReplyControl.isAppearanceOrWhyQuestion(head),
                       !["关", "收", "隐", "消"].contains(where: head.contains),
                       !["哪", "什么", "谁", "多少", "几个", "？", "?", "吗", "呢"].contains(where: head.contains),
                       adjustmentOrOcclusionVerbs.contains(where: head.contains) {
                        return true
                    }
                }
            }
            return false
        }()
        let isNamedBubbleDelete = ReplyControl.isStrictNamedBubbleDelete(userUtterance, hasVisibleReply: true)
        if !isCompanionBubbleAdjustment && ReplyControl.isDictationOrDesktopVerb(userUtterance) && !isNamedBubbleDelete {
            return false
        }
        if ReplyControl.hasSequentialDesktopOrDisposalAction(userUtterance) && (spec.dismiss || !isCompanionBubbleAdjustment) {
            return false
        }

        // Clause 2: User utterance must explicitly name an assistant surface noun (or pass
        // model-control validation) OR express an implicit occlusion / spatial / style cue.
        let clauseControlValid: Bool = {
            if isCompanionBubbleAdjustment { return true }
            if isPureHideNegation && !AssistantSurface.startsDesktopCommand(userUtterance) &&
                !AssistantSurface.containsNextAction(userUtterance) {
                return true
            }
            if ReplyControl.canApplyModelControl(userUtterance) { return true }
            guard hasAssistantNoun,
                  !AssistantSurface.startsDesktopCommand(userUtterance),
                  !AssistantSurface.containsNextAction(userUtterance),
                  !(ReplyControl.hasSequentialDesktopOrDisposalAction(userUtterance) && (spec.dismiss || !isCompanionBubbleAdjustment)) else { return false }
            let parts = userUtterance.components(separatedBy: CharacterSet(charactersIn: "，,。；;"))
                .map { $0.trimmed }
                .filter { !$0.isEmpty }
            return parts.contains { part in
                ReplyControl.assistantNouns.contains(where: part.contains) &&
                    ReplyControl.canApplyModelControl(part)
            }
        }()
        let clause2A = (hasAssistantNoun && clauseControlValid) ||
            (!hasAssistantNoun && ReplyControl.canApplyModelControl(userUtterance) &&
             ReplyControl.isLikelyAssistantControl(userUtterance))

        let compact = String(userUtterance.filter { !$0.isWhitespace })
        let hasThirdPartyNoun = thirdPartyObjectNouns.contains(where: compact.contains)
        let targetsExternalObject = userUtterance.range(
            of: #"(?:把|将|让|给).*(?:应用|窗口|网页|视频|播放器|输入框|搜索框|文本框|鼠标|光标|文件|图片|照片|按钮|侧边栏|菜单|页面|模式)"#,
            options: .regularExpression
        ) != nil
        let hasInterrogativeMarker = userUtterance.contains("？") || userUtterance.contains("?") ||
            userUtterance.contains("吗") || userUtterance.contains("呢")
        let isPureIdentificationQuestion = hasInterrogativeMarker &&
            identificationWords.contains(where: userUtterance.contains) &&
            !adjustmentOrOcclusionVerbs.contains(where: userUtterance.contains)
        let isMovementOnlySpec = !spec.dismiss && spec.size == nil && spec.tone == nil &&
            (spec.move != nil || spec.anchor != nil || (spec.x != nil && spec.y != nil))
        let thirdPartyAllowedInOcclusion = !hasThirdPartyNoun || (isOcclusionFrame && isMovementOnlySpec)
        let clause2B = !hasAssistantNoun &&
            !AssistantSurface.startsDesktopCommand(userUtterance) &&
            !startsWithDesktopOrInspectionVerb(userUtterance) &&
            !targetsExternalObject &&
            thirdPartyAllowedInOcclusion &&
            !ReplyControl.isAppearanceOrWhyQuestion(userUtterance) &&
            !ReplyControl.isStateVerificationQuestion(userUtterance) &&
            !isPureIdentificationQuestion &&
            implicitCues.contains(where: userUtterance.contains)
        guard clause2A || clause2B else {
            return false
        }

        // Clause 3: Dismiss sub-guard.
        if spec.dismiss {
            let hasDismissCue = dismissCues.contains(where: userUtterance.contains)
                || (isNamedBubbleDelete && ["删掉", "删了", "删除", "移除"].contains(where: userUtterance.contains))
            guard hasDismissCue else { return false }
            if hasThirdPartyNoun {
                return false
            }
        }

        return true
    }
}

/// Emits a zero-text geometry, tone, size, and recency manifest for vision models
/// since self-captured AirCue panels are invisible in screenshots.
enum ReplyManifestFormatter {
    static func observationLine(targets: [ReplyTarget]) -> String? {
        guard !targets.isEmpty else { return nil }
        let ordered: [(label: String, recency: String, target: ReplyTarget)]
        if targets.count == 1 {
            let t = targets[0]
            ordered = [("r1", t.isLatest ? "latest" : "earlier", t)]
        } else {
            let latest = targets.first(where: { $0.isLatest }) ?? targets[0]
            let earlier = targets.first(where: { $0.id != latest.id && !$0.isLatest })
                ?? targets.first(where: { $0.id != latest.id })
                ?? targets[1]
            ordered = [("r1", "latest", latest), ("r2", "earlier", earlier)]
        }
        let entries = ordered.map { item -> String in
            let rect = formattedBounds(for: item.target)
            let region = quadrantName(for: item.target)
            let size = sizeName(for: item.target.size)
            let tone = toneName(for: item.target.tone)
            return "\(item.label)(\(item.recency)·\(region)·\(size)·\(tone)·[\(rect.x1),\(rect.y1),\(rect.x2),\(rect.y2)])"
        }
        return "【当前助手气泡(自截屏不可见)】" + entries.joined(separator: " ")
    }

    private static func formattedBounds(for target: ReplyTarget) -> (x1: Int, y1: Int, x2: Int, y2: Int) {
        let rect = target.normalizedRect
        guard rect != .zero else { return (0, 0, 0, 0) }
        let isUnit = rect.maxX <= 1.001 && rect.maxY <= 1.001 && rect.minX >= -0.001 && rect.minY >= -0.001
        let scale: CGFloat = isUnit ? 1000.0 : 1.0
        func clampCoord(_ value: CGFloat) -> Int {
            min(1000, max(0, Int((value * scale).rounded())))
        }
        return (clampCoord(rect.minX), clampCoord(rect.minY), clampCoord(rect.maxX), clampCoord(rect.maxY))
    }

    private static func quadrantName(for target: ReplyTarget) -> String {
        let rect = target.normalizedRect
        guard rect != .zero else { return "未知" }
        let isUnit = rect.maxX <= 1.001 && rect.maxY <= 1.001 && rect.minX >= -0.001 && rect.minY >= -0.001
        let scale: CGFloat = isUnit ? 1.0 : (1.0 / 1000.0)
        let cx = rect.midX * scale
        let cy = rect.midY * scale
        if (0.38...0.62).contains(cx) && (0.38...0.62).contains(cy) {
            return "正中"
        }
        let horiz = cx < 0.5 ? "左" : "右"
        let vert = cy < 0.5 ? "上" : "下"
        return horiz + vert
    }

    private static func sizeName(for size: ReplyLayout.Size) -> String {
        switch size {
        case .compact: return "紧凑"
        case .regular: return "常规"
        case .large: return "大号"
        case .extraLarge: return "超大"
        }
    }

    private static func toneName(for tone: ReplyTone) -> String {
        switch tone {
        case .white: return "白色"
        case .black: return "黑色"
        case .blue: return "蓝色"
        case .automatic: return "自动"
        }
    }
}

/// Immutable zero-text geometry, color, recency & window-anchor snapshot for an active screen annotation overlay.
struct ScreenAnnotationSnapshot: Equatable, Sendable {
    let id: String
    let shape: String
    let color: String
    let isLatest: Bool
    let normalizedRect: CGRect
    let pid: pid_t
    let windowID: CGWindowID
    let windowBounds: CGRect

    init(
        id: String,
        shape: String,
        color: String = "red",
        isLatest: Bool = false,
        normalizedRect: CGRect,
        pid: pid_t,
        windowID: CGWindowID,
        windowBounds: CGRect
    ) {
        self.id = id
        self.shape = shape
        self.color = color
        self.isLatest = isLatest
        self.normalizedRect = normalizedRect
        self.pid = pid
        self.windowID = windowID
        self.windowBounds = windowBounds
    }
}

/// Emits a zero-text geometric + color manifest of active screen annotations
/// since self-captured AirCue overlays are invisible in screenshots.
/// Format:
/// `【当前屏幕标注(自截屏不可见)】m1(circle·red·latest·右上·[710,40,860,92]) m2(circle·blue·earlier·左下·[80,620,210,668])`
/// ZERO raw `label` text is ever emitted (prevents secondary prompt injection).
enum AnnotationManifestFormatter {
    static let maxManifestItems = 8

    private static func isCanonicalManifestMarkID(_ raw: String) -> Bool {
        guard raw.hasPrefix("m"), raw.count >= 2, raw.count <= 3 else { return false }
        let suffix = raw.dropFirst()
        guard let num = Int(suffix), (1...99).contains(num), suffix == "\(num)" else {
            return false
        }
        return true
    }

    private static func sanitizeManifestMarkID(
        _ raw: String?,
        used: inout Set<String>,
        nextSeq: inout Int
    ) -> String {
        if let clean = raw?.trimmed.lowercased(),
           isCanonicalManifestMarkID(clean),
           !used.contains(clean) {
            used.insert(clean)
            if let num = Int(clean.dropFirst()), num >= nextSeq {
                nextSeq = num + 1
            }
            return clean
        }
        while used.contains("m\(nextSeq)") {
            nextSeq += 1
        }
        let fallback = "m\(nextSeq)"
        used.insert(fallback)
        nextSeq += 1
        return fallback
    }

    static func snapshots(
        for items: [AnnotationItem],
        pid: pid_t,
        windowID: CGWindowID,
        windowBounds: CGRect,
        displayBounds: CGRect
    ) -> [ScreenAnnotationSnapshot] {
        guard !items.isEmpty, displayBounds.width >= 1, displayBounds.height >= 1 else {
            return []
        }
        let visibleItems = Array(items.filter { displayBounds.intersects($0.rect) }.suffix(maxManifestItems))
        guard !visibleItems.isEmpty else { return [] }
        let latestIndex = visibleItems.enumerated().max { a, b in
            if a.element.createdAt != b.element.createdAt {
                return a.element.createdAt < b.element.createdAt
            }
            return a.offset < b.offset
        }?.offset ?? (visibleItems.count - 1)
        var usedIDs = Set<String>()
        var nextSeq = 1
        return visibleItems.enumerated().map { idx, item in
            let nx1 = min(1.0, max(0.0, (item.rect.minX - displayBounds.minX) / displayBounds.width))
            let ny1 = min(1.0, max(0.0, (item.rect.minY - displayBounds.minY) / displayBounds.height))
            let nx2 = min(1.0, max(nx1, (item.rect.maxX - displayBounds.minX) / displayBounds.width))
            let ny2 = min(1.0, max(ny1, (item.rect.maxY - displayBounds.minY) / displayBounds.height))
            let normRect = CGRect(x: nx1, y: ny1, width: max(0, nx2 - nx1), height: max(0, ny2 - ny1))
            let resolvedID = sanitizeManifestMarkID(item.markID, used: &usedIDs, nextSeq: &nextSeq)
            return ScreenAnnotationSnapshot(
                id: resolvedID,
                shape: item.shape.rawValue,
                color: AnnotationStore.canonicalColor(item.color, shape: item.shape),
                isLatest: idx == latestIndex,
                normalizedRect: normRect,
                pid: pid,
                windowID: windowID,
                windowBounds: windowBounds
            )
        }
    }

    static func observationLine(
        for items: [AnnotationItem],
        pid: pid_t,
        windowID: CGWindowID,
        windowBounds: CGRect,
        displayBounds: CGRect
    ) -> String? {
        let snaps = snapshots(
            for: items,
            pid: pid,
            windowID: windowID,
            windowBounds: windowBounds,
            displayBounds: displayBounds
        )
        return observationLine(snapshots: snaps)
    }

    static func observationLine(
        from storeSnapshots: [HighlightedTargetSnapshot],
        displayBounds: CGRect
    ) -> String? {
        guard !storeSnapshots.isEmpty, displayBounds.width >= 1, displayBounds.height >= 1 else {
            return nil
        }
        let onDisplay = storeSnapshots.filter { displayBounds.intersects($0.rect) }
        guard !onDisplay.isEmpty else { return nil }
        let sorted = onDisplay.sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
            let na = Int(a.markID.dropFirst()) ?? 0
            let nb = Int(b.markID.dropFirst()) ?? 0
            return na > nb
        }
        let bounded = Array(sorted.prefix(maxManifestItems))
        let latestMarkID = bounded.first?.markID
        let converted = bounded.map { snap in
            ScreenAnnotationSnapshot(
                id: snap.markID,
                shape: snap.shape.rawValue,
                color: AnnotationStore.canonicalColor(snap.color, shape: snap.shape),
                isLatest: snap.markID == latestMarkID,
                normalizedRect: snap.normalizedRect(in: displayBounds),
                pid: snap.pid,
                windowID: snap.windowID,
                windowBounds: snap.windowBounds
            )
        }
        return observationLine(snapshots: converted)
    }

    static func observationLine(snapshots: [ScreenAnnotationSnapshot]) -> String? {
        guard !snapshots.isEmpty else { return nil }
        let bounded = Array(snapshots.prefix(maxManifestItems))
        let hasExplicitLatest = bounded.contains(where: \.isLatest)
        var usedIDs = Set<String>()
        var nextSeq = 1
        let entries = bounded.enumerated().map { idx, snap -> String in
            let rect = formattedBounds(for: snap.normalizedRect)
            let region = quadrantName(for: snap.normalizedRect)
            let isLatest = hasExplicitLatest ? snap.isLatest : (idx == bounded.count - 1)
            let recency = isLatest ? "latest" : "earlier"
            let safeID = sanitizeManifestMarkID(snap.id, used: &usedIDs, nextSeq: &nextSeq)
            let safeShape = AnnotationShape(rawValue: snap.shape.trimmed.lowercased())?.rawValue ?? "circle"
            let safeColor = AnnotationStore.parseExplicitColor(snap.color) ?? "red"
            return "\(safeID)(\(safeShape)·\(safeColor)·\(recency)·\(region)·[\(rect.x1),\(rect.y1),\(rect.x2),\(rect.y2)])"
        }
        return "【当前屏幕标注(自截屏不可见)】" + entries.joined(separator: " ")
    }

    private static func formattedBounds(for rect: CGRect) -> (x1: Int, y1: Int, x2: Int, y2: Int) {
        guard rect != .zero else { return (0, 0, 0, 0) }
        let isUnit = rect.maxX <= 1.001 && rect.maxY <= 1.001 && rect.minX >= -0.001 && rect.minY >= -0.001
        let scale: CGFloat = isUnit ? 1000.0 : 1.0
        func clampCoord(_ value: CGFloat) -> Int {
            min(1000, max(0, Int((value * scale).rounded())))
        }
        return (clampCoord(rect.minX), clampCoord(rect.minY), clampCoord(rect.maxX), clampCoord(rect.maxY))
    }

    private static func quadrantName(for rect: CGRect) -> String {
        guard rect != .zero else { return "中" }
        let isUnit = rect.maxX <= 1.001 && rect.maxY <= 1.001 && rect.minX >= -0.001 && rect.minY >= -0.001
        let scale: CGFloat = isUnit ? 1.0 : (1.0 / 1000.0)
        let cx = rect.midX * scale
        let cy = rect.midY * scale
        if (0.38...0.62).contains(cx) && (0.38...0.62).contains(cy) {
            return "中"
        }
        return (cx < 0.5 ? "左" : "右") + (cy < 0.5 ? "上" : "下")
    }
}
