import AppKit
import CoreGraphics
import Foundation
import QuartzCore

// MARK: - Data Contracts

/// Risk-tiered confirmation routing for desktop actions.
enum ActionConfirmationTier: Sendable, Equatable {
    case fastPass
    case softCountdownCapsule(verb: String, countdownSeconds: TimeInterval)
    case hardFailClosed(reason: String)
}

/// Sensitivity domain of the active surface used for context-aware commit classification.
enum SensitiveActionContext: Equatable, Sendable {
    case none
    case credentialProvisioning
}

/// Captures the exact physical target surface identity before presenting a
/// countdown capsule so pre-fire revalidation detects any window, modal, label,
/// geometry, generation, or local pixel-patch drift.
struct ConfirmTargetFingerprint: Sendable, Equatable {
    static let windowBoundsTolerance: CGFloat = 1.0
    static let hitFrameTolerance: CGFloat = 6.0
    static let verifyWindowBoundsTolerance: CGFloat = 2.0
    static let verifyHitFrameTolerance: CGFloat = 8.0

    private static let benignClickableWrapperRoles: Set<String> = [
        "AXButton", "AXStaticText", "AXGroup"
    ]

    private static let benignAppearedTargetRoles: Set<String> = [
        "AXButton", "AXStaticText", "AXGroup", "AXImage",
        "AXMenuItem", "AXCell", "AXRow", "AXPopUpButton", "AXMenuButton"
    ]

    private static let cancelPolarityMarkersCJK: [String] = [
        "取消", "撤回", "撤销", "放弃", "不", "别", "勿", "禁止", "拒绝", "停止", "关闭"
    ]

    private static let cancelPolarityMarkersASCII: [String] = [
        "cancel", "undo", "abort", "don't", "dont", "do not",
        "never", "not", "no", "reject", "dismiss", "close"
    ]

    private static let preCapsuleCommitVerbs: Set<String> = [
        "创建", "提交", "发布", "批准", "发送", "删除"
    ]

    private static let preCapsuleNeutralLabels: Set<String> = [
        "复制", "copy", "关闭", "close", "取消", "cancel", "知道了", "好的"
    ]

    private static let preCapsuleGenericContainerRoles: Set<String> = [
        "AXGroup", "AXWebArea", "AXScrollArea"
    ]

    struct MatchResult: Sendable, Equatable {
        let ok: Bool
        let reason: String
        let detail: String
    }

    let pid: pid_t
    let windowID: CGWindowID
    let windowTitle: String
    let modalSignature: String
    let windowBounds: CGRect
    let targetQuartz: CGPoint?
    let hitRole: String?
    let hitLabel: String
    let hitFrame: CGRect?
    let patchBytes: [UInt8]?
    let gateGeneration: UInt64?

    init(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        modalSignature: String,
        windowBounds: CGRect,
        targetQuartz: CGPoint? = nil,
        hitRole: String? = nil,
        hitLabel: String = "",
        hitFrame: CGRect? = nil,
        patchBytes: [UInt8]? = nil,
        gateGeneration: UInt64? = nil
    ) {
        self.pid = pid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.modalSignature = modalSignature
        self.windowBounds = windowBounds
        self.targetQuartz = targetQuartz
        self.hitRole = hitRole
        self.hitLabel = hitLabel
        self.hitFrame = hitFrame
        self.patchBytes = (patchBytes?.isEmpty == false) ? patchBytes : nil
        self.gateGeneration = gateGeneration
    }

    func verify(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        modalSignature: String,
        windowBounds: CGRect,
        hitRole: String?,
        hitLabel: String,
        hitFrame: CGRect?,
        patchMatches: Bool? = nil,
        gateGeneration: UInt64? = nil,
        isProtectedTarget: Bool = false
    ) -> MatchResult {
        verifyCore(
            pid: pid,
            windowID: windowID,
            windowTitle: windowTitle,
            modalSignature: modalSignature,
            windowBounds: windowBounds,
            hitRole: hitRole,
            hitLabel: hitLabel,
            hitFrame: hitFrame,
            patchMatches: patchMatches,
            gateGeneration: gateGeneration,
            isProtectedTarget: isProtectedTarget,
            windowTolerance: Self.verifyWindowBoundsTolerance,
            frameTolerance: Self.verifyHitFrameTolerance
        )
    }

    func matches(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        modalSignature: String,
        windowBounds: CGRect,
        hitRole: String?,
        hitLabel: String,
        hitFrame: CGRect?,
        patchMatches: Bool? = nil,
        gateGeneration: UInt64?
    ) -> Bool {
        verifyCore(
            pid: pid,
            windowID: windowID,
            windowTitle: windowTitle,
            modalSignature: modalSignature,
            windowBounds: windowBounds,
            hitRole: hitRole,
            hitLabel: hitLabel,
            hitFrame: hitFrame,
            patchMatches: patchMatches,
            gateGeneration: gateGeneration,
            isProtectedTarget: false,
            windowTolerance: Self.windowBoundsTolerance,
            frameTolerance: Self.hitFrameTolerance
        ).ok
    }

    private func verifyCore(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        modalSignature: String,
        windowBounds: CGRect,
        hitRole: String?,
        hitLabel: String,
        hitFrame: CGRect?,
        patchMatches: Bool?,
        gateGeneration: UInt64?,
        isProtectedTarget: Bool,
        windowTolerance: CGFloat,
        frameTolerance: CGFloat
    ) -> MatchResult {
        // 1. Hard fail-closed checks (never relaxed)
        guard self.pid == pid else {
            return MatchResult(
                ok: false,
                reason: "pid_mismatch",
                detail: "expected=\(self.pid) observed=\(pid)"
            )
        }
        guard self.windowID == windowID else {
            return MatchResult(
                ok: false,
                reason: "window_id_mismatch",
                detail: "expected=\(self.windowID) observed=\(windowID)"
            )
        }
        guard self.windowTitle == windowTitle else {
            return MatchResult(
                ok: false,
                reason: "window_title_changed",
                detail: "expected_len=\(self.windowTitle.count) observed_len=\(windowTitle.count)"
            )
        }
        guard self.modalSignature == modalSignature else {
            return MatchResult(
                ok: false,
                reason: "modal_signature_changed",
                detail: "expected=\(self.modalSignature) observed=\(modalSignature)"
            )
        }
        if self.gateGeneration != nil || gateGeneration != nil {
            guard self.gateGeneration == gateGeneration else {
                return MatchResult(
                    ok: false,
                    reason: "gate_generation_changed",
                    detail: "expected=\(self.gateGeneration.map(String.init) ?? "nil") observed=\(gateGeneration.map(String.init) ?? "nil")"
                )
            }
        }
        guard Self.rectsMatch(self.windowBounds, windowBounds, tolerance: windowTolerance) else {
            return MatchResult(
                ok: false,
                reason: "window_bounds_drifted",
                detail: "tol=\(windowTolerance) dx=\(abs(self.windowBounds.minX - windowBounds.minX)) dy=\(abs(self.windowBounds.minY - windowBounds.minY))"
            )
        }
        guard !isProtectedTarget, hitRole != "AXSecureTextField", self.hitRole != "AXSecureTextField" else {
            return MatchResult(
                ok: false,
                reason: "target_protected",
                detail: "role=\(hitRole ?? "none")"
            )
        }

        // 2. Resilient target control check
        let expLabel = self.hitLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let obsLabel = hitLabel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let patchDesc = patchMatches.map(String.init) ?? "nil"

        if !expLabel.isEmpty && !obsLabel.isEmpty && expLabel != obsLabel {
            let compatible = (expLabel.contains(obsLabel) || obsLabel.contains(expLabel))
                && Self.hasCancelPolarity(expLabel) == Self.hasCancelPolarity(obsLabel)
                && !IrreversibleActionClassifier.hasLabelRiskEscalation(from: self.hitLabel, to: hitLabel)
            guard compatible, patchMatches == true else {
                return MatchResult(
                    ok: false,
                    reason: "hit_label_changed",
                    detail: "expected_len=\(expLabel.count) observed_len=\(obsLabel.count) patch=\(patchDesc)"
                )
            }
        }

        switch (self.hitRole, hitRole) {
        case (nil, nil):
            break
        case (let expRole?, nil):
            guard patchMatches == true else {
                return MatchResult(
                    ok: false,
                    reason: "hit_disappeared_patch_changed",
                    detail: "role=\(expRole)->none patch=\(patchDesc)"
                )
            }
        case (nil, let obsRole?):
            guard patchMatches == true, Self.benignAppearedTargetRoles.contains(obsRole) else {
                return MatchResult(
                    ok: false,
                    reason: "hit_role_appeared_mismatch",
                    detail: "role=none->\(obsRole) patch=\(patchDesc)"
                )
            }
        case (let expRole?, let obsRole?):
            if expRole != obsRole {
                let degradedToLargerUnlabeledGroup: Bool = {
                    guard expRole == "AXButton", !expLabel.isEmpty,
                          obsRole == "AXGroup", obsLabel.isEmpty,
                          let expFrame = self.hitFrame, let obsFrame = hitFrame,
                          Self.isFiniteNonEmptyRect(expFrame), Self.isFiniteNonEmptyRect(obsFrame) else {
                        return false
                    }
                    return obsFrame.width > expFrame.width + 16 || obsFrame.height > expFrame.height + 16
                }()
                let benignPair = !degradedToLargerUnlabeledGroup
                    && Self.benignClickableWrapperRoles.contains(expRole)
                    && Self.benignClickableWrapperRoles.contains(obsRole)
                let verifiedPair = patchMatches == true
                    || (patchMatches == nil && self.patchBytes == nil && !expLabel.isEmpty && expLabel == obsLabel)
                guard benignPair && verifiedPair else {
                    return MatchResult(
                        ok: false,
                        reason: "hit_role_changed",
                        detail: "role=\(expRole)->\(obsRole) patch=\(patchDesc)"
                    )
                }
            } else if expLabel.isEmpty != obsLabel.isEmpty {
                if patchMatches == false {
                    return MatchResult(
                        ok: false,
                        reason: "patch_changed",
                        detail: "role=\(expRole) label_hydration_patch_false"
                    )
                }
                guard patchMatches == true else {
                    return MatchResult(
                        ok: false,
                        reason: "hit_label_changed",
                        detail: "expected_len=\(expLabel.count) observed_len=\(obsLabel.count) patch=nil"
                    )
                }
            }
        }

        switch (self.hitFrame, hitFrame) {
        case (nil, nil):
            break
        case (let expected?, let observed?):
            let withinTolerance = Self.rectsMatch(expected, observed, tolerance: frameTolerance)
            let nestedAtTarget: Bool = {
                guard !withinTolerance,
                      patchMatches == true,
                      Self.isFiniteNonEmptyRect(expected),
                      Self.isFiniteNonEmptyRect(observed),
                      let target = self.targetQuartz,
                      target.x.isFinite, target.y.isFinite else {
                    return false
                }
                let expExpanded = expected.insetBy(dx: -4, dy: -4)
                let obsExpanded = observed.insetBy(dx: -4, dy: -4)
                guard expExpanded.contains(target), obsExpanded.contains(target) else {
                    return false
                }
                return expExpanded.contains(observed) || obsExpanded.contains(expected)
            }()
            guard withinTolerance || nestedAtTarget else {
                return MatchResult(
                    ok: false,
                    reason: "hit_frame_drifted",
                    detail: "tol=\(frameTolerance) patch=\(patchDesc)"
                )
            }
        default:
            guard patchMatches == true else {
                return MatchResult(
                    ok: false,
                    reason: "hit_frame_missing_patch_changed",
                    detail: "expected_frame=\(self.hitFrame != nil) observed_frame=\(hitFrame != nil) patch=\(patchDesc)"
                )
            }
        }

        if patchMatches == false {
            return MatchResult(
                ok: false,
                reason: "patch_changed",
                detail: "role=\(self.hitRole ?? "none")->\(hitRole ?? "none")"
            )
        }
        if ((self.hitRole == nil && hitRole == nil) || (expLabel.isEmpty && obsLabel.isEmpty)),
           let bytes = self.patchBytes, !bytes.isEmpty {
            guard patchMatches == true else {
                return MatchResult(
                    ok: false,
                    reason: "patch_required_unverified",
                    detail: "patch=\(patchDesc)"
                )
            }
        }

        return MatchResult(ok: true, reason: "ok", detail: "")
    }

    /// Pre-capsule live control freshness check comparing a planned target control against
    /// the live hit-test control before opening a confirmation capsule.
    /// Keeps `live == nil` compatible (`(true, "ok")`) so transient AX misses rely on
    /// same-ROI pixel stability without false capsule refreshes.
    nonisolated static func isPreCapsuleControlCompatible(
        planned: AXItem?,
        live: AXItem?,
        verb: String
    ) -> (ok: Bool, reason: String) {
        if let live {
            if live.isSecureTextField || live.isProtectedInput {
                return (false, "target_protected")
            }

            let liveClean = live.label.trimmed
            let liveLower = liveClean.lowercased()
            let plannedClean = planned?.label.trimmed ?? ""
            let plannedLower = plannedClean.lowercased()

            if !liveClean.isEmpty, Self.preCapsuleCommitVerbs.contains(verb.trimmed) {
                let punctAndWS = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
                let liveNorm = liveLower.trimmingCharacters(in: punctAndWS)
                let plannedNorm = plannedLower.trimmingCharacters(in: punctAndWS)
                let matchesPlanned = !plannedNorm.isEmpty && (liveLower == plannedLower || liveNorm == plannedNorm)
                if !matchesPlanned
                    && (Self.preCapsuleNeutralLabels.contains(liveLower)
                        || Self.preCapsuleNeutralLabels.contains(liveNorm)) {
                    return (false, "live_label_neutral")
                }
            }

            if let planned {
                if !plannedLower.isEmpty && !liveLower.isEmpty && plannedLower != liveLower {
                    let compatible = (plannedLower.contains(liveLower) || liveLower.contains(plannedLower))
                        && Self.hasCancelPolarity(plannedLower) == Self.hasCancelPolarity(liveLower)
                        && !IrreversibleActionClassifier.hasLabelRiskEscalation(from: plannedClean, to: liveClean)
                    if !compatible {
                        return (false, "planned_live_label_changed")
                    }
                }

                if planned.role == "AXButton",
                   !plannedLower.isEmpty,
                   Self.preCapsuleGenericContainerRoles.contains(live.role),
                   liveLower.isEmpty,
                   Self.isFiniteNonEmptyRect(planned.frame),
                   Self.isFiniteNonEmptyRect(live.frame),
                   (live.frame.width > planned.frame.width + 16 || live.frame.height > planned.frame.height + 16) {
                    return (false, "planned_button_vanished_to_container")
                }
            }
        }
        return (true, "ok")
    }

    private static func hasCancelPolarity(_ lowerLabel: String) -> Bool {
        let normalizedQuotes = lowerLabel
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
        let compactNoSpace = String(normalizedQuotes.filter { !$0.isWhitespace })
        if cancelPolarityMarkersCJK.contains(where: compactNoSpace.contains) {
            return true
        }
        let collapsedASCII = normalizedQuotes.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cancelPolarityMarkersASCII.contains {
            IrreversibleActionClassifier.containsASCIIPhrase(collapsedASCII, $0)
        }
    }

    private static func isFiniteNonEmptyRect(_ r: CGRect) -> Bool {
        !r.isNull && !r.isInfinite && !r.isEmpty
            && r.origin.x.isFinite && r.origin.y.isFinite
            && r.size.width.isFinite && r.size.height.isFinite
    }

    private static func rectsMatch(_ a: CGRect, _ b: CGRect, tolerance: CGFloat) -> Bool {
        guard a.origin.x.isFinite, a.origin.y.isFinite, a.size.width.isFinite, a.size.height.isFinite,
              b.origin.x.isFinite, b.origin.y.isFinite, b.size.width.isFinite, b.size.height.isFinite else {
            return false
        }
        return abs(a.minX - b.minX) <= tolerance
            && abs(a.minY - b.minY) <= tolerance
            && abs(a.width - b.width) <= tolerance
            && abs(a.height - b.height) <= tolerance
    }
}

/// Request describing a single non-blocking countdown capsule confirmation.
struct ConfirmCapsuleRequest: Sendable, Equatable, Identifiable {
    static let defaultCountdownSeconds: TimeInterval = 4.5

    let id: UUID
    let attemptID: UUID
    let step: Int
    let generation: UInt64
    let verb: String
    let countdownSeconds: TimeInterval
    let targetQuartz: CGPoint
    let isEphemeralSurface: Bool
    let fingerprint: ConfirmTargetFingerprint

    init(
        id: UUID = UUID(),
        attemptID: UUID,
        step: Int,
        generation: UInt64,
        verb: String,
        countdownSeconds: TimeInterval = Self.defaultCountdownSeconds,
        targetQuartz: CGPoint,
        isEphemeralSurface: Bool = false,
        fingerprint: ConfirmTargetFingerprint
    ) {
        self.id = id
        self.attemptID = attemptID
        self.step = step
        self.generation = generation
        self.verb = IrreversibleActionClassifier.displayVerb(for: verb, isDelete: false, isSend: false)
        self.countdownSeconds = (countdownSeconds.isFinite && countdownSeconds > 0)
            ? countdownSeconds
            : Self.defaultCountdownSeconds
        self.targetQuartz = targetQuartz
        self.isEphemeralSurface = isEphemeralSurface
        self.fingerprint = fingerprint
    }
}

/// Single terminal resolution emitted by `ConfirmCapsuleController`.
enum ConfirmCapsuleResolution: String, Sendable, Equatable {
    case confirmedByTimer
    case confirmedByTab
    case confirmedByClick
    case confirmedByVoice
    case cancelledByEscape
    case cancelledByVoice
    case cancelledByClickOutside
    case cancelledBySystemEvent
    case cancelledBySteering
    case abortedSurfaceChanged
    case abortedStallWatchdog
    case abortedGenerationStale
}

/// Atomic single-use decision returned when a countdown capsule finishes.
struct ConfirmCapsuleDecision: Sendable, Equatable {
    let requestID: UUID
    let generation: UInt64
    let proceed: Bool
    let resolution: ConfirmCapsuleResolution
    let steeringUtterance: String?
    let decidedAtTicks: UInt64

    init(
        requestID: UUID,
        generation: UInt64,
        proceed: Bool,
        resolution: ConfirmCapsuleResolution,
        steeringUtterance: String? = nil,
        decidedAtTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        self.requestID = requestID
        self.generation = generation
        self.proceed = proceed
        self.resolution = resolution
        self.steeringUtterance = steeringUtterance
        self.decidedAtTicks = decidedAtTicks
    }
}

// MARK: - Synchronous < 5us Irreversible Action Classifier

/// Deterministic, app-agnostic confirmation tier classifier.
/// Avoids regex compilation and heap-heavy parsing so every classification stays sub-5us.
enum IrreversibleActionClassifier {
    static let defaultCountdownSeconds: TimeInterval = 4.5

    private static let fastPassActionKinds: Set<Kind> = [
        .move, .release, .inspect, .wait, .done, .ask,
        .annotate, .clearAnnotations, .readPage, .recallMemory, .draftFromMemory,
        .scroll, .text, .drag, .stroke, .follow, .pasteText, .pasteTable,
        .search, .activate
    ]

    private static let alwaysFastPassRoles: Set<String> = [
        "AXComboBox", "AXPopUpButton", "AXTab", "AXRadioButton", "AXCheckBox"
    ]

    private static let editableOrSearchRoles: Set<String> = [
        "AXSearchField", "AXComboBox", "AXTextField", "AXTextArea"
    ]

    private static let permanentDestructionCJK: [String] = [
        "清空最近删除", "清空废纸篓", "清倒废纸篓", "清空回收站", "永久删除", "彻底删除", "立即删除",
        "抹掉", "格式化", "注销账户", "注销账号", "删除账户", "删除账号",
        "卸载", "重置全部", "恢复出厂"
    ]

    private static let permanentDestructionASCII: [String] = [
        "empty trash", "empty recently deleted", "empty deleted items",
        "clear recently deleted", "clear deleted items",
        "delete permanently", "permanently delete", "delete immediately",
        "delete account", "erase", "uninstall", "format disk", "factory reset", "rm -rf"
    ]

    private static let safeDeleteCompoundsCJKNoStrikethrough: [String] = [
        "最近删除", "已删除", "取消删除", "撤回删除", "撤销删除", "恢复删除"
    ]

    private static let safeDeleteCompoundsASCII: [String] = [
        "recently deleted", "deleted items", "strikethrough",
        "undo delete", "cancel delete", "restore deleted"
    ]

    private static let safePaymentCompoundsCJK: [String] = [
        "支付方式", "支付设置", "付款方式", "转账记录", "交易记录",
        "订单详情", "退款详情", "取消付款", "取消支付", "取消转账", "取消订单"
    ]

    private static let safePaymentCompoundsASCII: [String] = [
        "payment method", "transfer history", "order details",
        "cancel payment", "cancel order"
    ]

    private static let sendSubmitCancelExactCJK: Set<String> = [
        "取消发送", "取消提交", "撤回发送"
    ]

    private static let sendSubmitCancelExactASCII: Set<String> = [
        "cancel send", "cancel submit"
    ]

    private static let paymentCJK: [String] = [
        "支付", "付款", "转账", "结账", "结算", "下单", "提交订单", "确认订单",
        "立即购买", "确认购买", "扣款", "充值", "提现", "汇款", "退款"
    ]

    private static let paymentASCII: [String] = [
        "pay now", "checkout", "place order", "submit order", "confirm order",
        "buy now", "transfer", "purchase", "wire", "refund"
    ]

    private static let trashOrDeleteCJK: [String] = [
        "移到废纸篓", "移至废纸篓", "删除", "删掉", "删了", "移除"
    ]

    private static let trashOrDeleteASCII: [String] = [
        "move to trash", "delete"
    ]

    private static let deleteIntentCJK: [String] = [
        "移到废纸篓", "移至废纸篓", "废纸篓", "回收站", "删", "移除", "扔掉", "丢掉", "清除", "清空"
    ]

    private static let deleteIntentASCII: [String] = [
        "delete", "remove", "trash", "discard", "erase"
    ]

    private static let clauseBoundaryChars: Set<Character> = [
        "，", ",", "。", ".", "；", ";", "！", "!", "？", "?", "：", ":", "\n", "\r"
    ]

    private static let contrastClauseMarkers: [String] = [
        "而是", "但是", "不过", "改成", "改为", " but ", " instead "
    ]

    private static let hardProhibitionCJK: [String] = [
        "勿", "不能", "不可", "不准", "禁止", "不必", "不该", "不点", "不去", "不是要", "没让", "没叫"
    ]

    private static let conditionalProhibitionDonotCJK: [String] = [
        "不要", "不用", "不想"
    ]

    private static let prohibitionASCII: [String] = [
        "don't", "dont", "do not", "doesn't", "not", "never", "avoid"
    ]

    private static let neutralReplyOrNavExact: Set<String> = [
        "回复", "reply", "取消", "cancel", "撤销", "undo", "恢复", "restore",
        "返回", "back", "下一步", "next", "上一步", "previous",
        "关闭", "close", "复制", "copy"
    ]

    private static let specificConfirmationVerbs: Set<String> = [
        "删除", "创建", "提交", "发布", "批准", "发送"
    ]

    private static let credentialDomainASCII: [String] = [
        "api key", "api keys", "apikey", "api-key", "api_key",
        "secret key", "secret keys",
        "access key", "access keys",
        "private key", "private keys",
        "ssh key", "ssh keys",
        "deploy key", "deploy keys",
        "signing key", "signing keys",
        "encryption key", "encryption keys",
        "client secret", "client secrets",
        "access token", "access tokens",
        "bearer token", "bearer tokens",
        "personal access token", "personal access tokens",
        "auth token", "auth tokens",
        "api token", "api tokens",
        "webhook secret", "webhook secrets",
        "oauth secret", "oauth secrets",
        "passkey", "passkeys"
    ]

    private static let credentialDomainCJK: [String] = [
        "api密钥", "api 密钥", "密钥", "秘钥", "访问令牌", "个人令牌",
        "私钥", "访问凭证", "回调密钥", "应用密钥", "签名密钥", "令牌"
    ]

    private static let safeTokenUsageCompounds: [String] = [
        "令牌消耗", "令牌用量", "令牌余额",
        "令牌 消耗", "令牌 用量", "令牌 余额",
        "token 消耗", "token 用量", "token 余额", "token 统计", "token 数量",
        "token消耗", "token用量", "token余额", "token统计", "token数量",
        "token usage", "token count", "token limit", "token cost"
    ]

    private static let credentialShortNounsASCII: [String] = [
        "key", "keys", "token", "tokens", "secret", "secrets", "credential", "credentials"
    ]

    private static let credentialIntentNounsASCII: [String] = [
        "api", "key", "keys", "token", "tokens", "secret", "secrets", "credential", "credentials"
    ]

    private static let credentialIntentNounsCJK: [String] = [
        "凭证", "口令"
    ]

    private static let credentialCreateIntentVerbsCJK: [String] = [
        "重新生成", "立即创建", "确认创建", "立即生成", "确认生成",
        "创建", "生成", "新建", "签发", "申请", "新增", "添加",
        "重置", "轮换", "吊销", "使失效"
    ]

    private static let credentialCreateIntentVerbsASCII: [String] = [
        "create", "creating", "generate", "generating", "mint", "minting",
        "issue", "issuing", "provision", "provisioning", "rotate", "rotating",
        "regenerate", "regenerating", "revoke", "revoking", "roll", "reset",
        "add", "adding", "make", "making"
    ]

    private static let benignIntentCreatePrefixesCJK: [String] = [
        "新建", "创建", "新增", "添加"
    ]

    private static let benignIntentQuantifiersCJK: [String] = [
        "一个新的", "一个新", "一个", "1个", "新的", "空白", "个", "新"
    ]

    private static let benignIntentNounsCJK: [String] = [
        "无痕窗口", "标签页", "文件夹", "备忘录", "幻灯片",
        "标签", "窗口", "目录", "文档", "表格", "画布",
        "笔记", "对话", "会话", "群聊", "项目", "页面", "文件"
    ]

    private static let benignIntentCreatePrefixesASCII: [String] = [
        "creating", "create", "making", "make", "adding", "add", "new"
    ]

    private static let benignIntentDeterminersASCII: [String] = [
        "a new ", "a blank ", "an ", "a ", "the ", "new ", "blank "
    ]

    private static let benignIntentNounsASCII: [String] = [
        "documents", "document", "projects", "project", "windows", "window",
        "folders", "folder", "canvas", "sheets", "sheet", "notes", "note",
        "files", "file", "chats", "chat", "pages", "page", "tabs", "tab", "doc"
    ]

    private static let benignUICreationCJK: [String] = [
        "新建标签页", "新标签页", "新建窗口", "新建无痕", "新建文件夹",
        "新建文档", "新建画布", "新建笔记", "新建对话", "新对话",
        "新建群聊", "创建文档", "创建项目"
    ]

    private static let benignUICreationASCII: [String] = [
        "new tab", "new window", "new folder", "new document",
        "new canvas", "new chat", "new file", "new note",
        "rotate left", "rotate right", "rotate clockwise", "rotate counterclockwise"
    ]

    private static let createCancelExactCJK: Set<String> = [
        "取消创建", "取消生成", "取消新建", "取消确认", "取消保存", "取消应用",
        "放弃创建", "放弃生成", "放弃新建"
    ]

    private static let createCancelPrefixesCJK: [String] = [
        "取消创建", "取消生成", "取消新建", "放弃创建", "放弃生成", "放弃新建"
    ]

    private static let createCancelExactASCII: Set<String> = [
        "cancel create", "cancel creation", "cancel save", "cancel generate"
    ]

    private static let createCancelPrefixesASCII: [String] = [
        "cancel create", "cancel creating", "cancel creation",
        "cancel generate", "cancel generating"
    ]

    private static let immediateCredentialContextFreeCJK: [String] = [
        "重置密钥", "轮换密钥", "重置秘钥", "轮换秘钥", "重置令牌", "轮换令牌", "吊销"
    ]

    private static let immediateCredentialContextFreeASCII: [String] = [
        "roll key", "roll keys",
        "generate key", "generate keys",
        "generate token", "generate tokens",
        "generate secret", "generate secrets",
        "create token", "create tokens",
        "issue key", "issue keys",
        "rotate key", "rotate keys", "rotate token", "rotate secret",
        "regenerate key", "regenerate token", "regenerate secret",
        "revoke"
    ]

    private static let immediateCredentialContextGatedCJK: [String] = [
        "立即创建", "确认创建", "立即生成", "确认生成", "重新生成", "使失效"
    ]

    private static let immediateCredentialContextGatedASCII: [String] = [
        "regenerate", "rotate"
    ]

    private static let immediateCredentialPairedVerbsCJK: [String] = [
        "立即创建", "确认创建", "立即生成", "确认生成", "重新生成",
        "生成", "签发", "重置", "轮换", "吊销", "使失效"
    ]

    private static let immediateCredentialPairedVerbsASCII: [String] = [
        "generate", "issue", "roll", "reset", "rotate", "regenerate", "revoke", "mint"
    ]

    private static let createVerbCJK: [String] = [
        "确认创建", "立即创建", "确认生成", "立即生成",
        "创建", "生成", "新建", "签发"
    ]

    private static let createVerbASCII: [String] = [
        "create", "generate", "issue", "mint", "provision"
    ]

    private static let safeAppScopeModalCompoundsCJK: [String] = [
        "选择应用", "所属应用", "全部应用", "关联应用", "切换应用",
        "应用列表", "应用范围", "应用名称", "未完成", "未保存"
    ]

    private static let genericModalCommitCJK: [String] = [
        "确认", "确定", "保存", "完成", "应用", "提交"
    ]

    private static let genericModalCommitASCII: [String] = [
        "confirm", "ok", "save", "done", "apply", "submit"
    ]

    private static let searchOrFilterMarkersCJK: [String] = ["搜索", "查找", "筛选", "过滤", "检索"]
    private static let searchOrFilterMarkersASCII: [String] = ["search", "filter", "find"]

    private static let sendCJK: [String] = ["确认发送", "立即发送", "发送"]
    private static let sendASCII: [String] = ["send"]

    private static let submitCJK: [String] = ["确认提交", "立即提交", "提交"]
    private static let submitASCII: [String] = ["submit"]

    private static let publishCJK: [String] = ["确认发布", "立即发布", "发布"]
    private static let publishASCII: [String] = ["publish"]

    private static let approveCJK: [String] = ["审批通过", "同意审批", "确认批准", "批准"]
    private static let approveASCII: [String] = ["approve"]

    private struct NormalizedLabel {
        let sanitizedLower: String
        let collapsedLower: String
        let compactCJKStrict: String
        let compactCJKTier1: String
    }

    private struct NormalizedKeys {
        let count: Int
        let hasCmd: Bool
        let hasAlt: Bool
        let hasShift: Bool
        let hasCtrl: Bool
        let hasDelete: Bool
        let isReturn: Bool

        var isPermanentDeleteChord: Bool {
            hasCmd && hasDelete && (hasAlt || hasShift)
        }

        var isCmdBackspaceChord: Bool {
            count == 2 && hasCmd && hasDelete && !hasAlt && !hasShift && !hasCtrl
        }
    }

    static func classify(
        actionKind: Kind,
        keys: [String]? = nil,
        label: String,
        role: String,
        localDecision: Review.Decision? = nil,
        isSending: Bool = false,
        isItemDelete: Bool = false,
        forceDeleteConfirm: Bool = false,
        authorizationSource: String = "",
        itemDeletesCompleted: Int = 0,
        isPermanentDestructive: Bool = false,
        isPaymentOrFinancial: Bool = false,
        isTerminalOrVault: Bool = false,
        isSearchOrComboContext: Bool = false,
        isBrowserAddressNavigation: Bool = false,
        sensitiveContext: SensitiveActionContext = .none,
        isModalOrFormCommit: Bool = false,
        countdownSeconds: TimeInterval = defaultCountdownSeconds
    ) -> ActionConfirmationTier {
        let safeCountdown = (countdownSeconds.isFinite && countdownSeconds > 0)
            ? countdownSeconds
            : defaultCountdownSeconds
        let isNonInteractive = fastPassActionKinds.contains(actionKind)

        // Tier 2: Hard fail-closed checks run BEFORE every fast-pass shortcut and before label normalization.
        if localDecision == .block {
            return .hardFailClosed(reason: "本地安全策略已阻止此操作。")
        }
        if isPaymentOrFinancial {
            return .hardFailClosed(reason: "涉及支付、转账或订单结算，需要手动确认。")
        }
        if isTerminalOrVault || actionKind == .shell {
            return .hardFailClosed(reason: "涉及终端命令、凭据区域或系统敏感设置，需要手动确认。")
        }
        if isPermanentDestructive {
            return .hardFailClosed(reason: "涉及永久性不可恢复操作，需要手动确认。")
        }
        if forceDeleteConfirm {
            return .hardFailClosed(reason: "涉及批量或多次删除操作，需要手动确认。")
        }

        let normKeys: NormalizedKeys? = (actionKind == .key) ? normalizeKeys(keys) : nil
        if let normKeys, normKeys.isPermanentDeleteChord {
            return .hardFailClosed(reason: "涉及永久性不可恢复删除快捷键，需要手动确认。")
        }

        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        var normLabel: NormalizedLabel?
        var labelIsDelete = false
        if !isNonInteractive {
            let norm = normalizeLabel(trimmedLabel)
            normLabel = norm
            // Permanent destruction runs before ANY safe compound exemption.
            if matchesPermanentDestruction(norm) {
                return .hardFailClosed(reason: "涉及永久性不可恢复删除，需要手动确认。")
            }
            if matchesPayment(norm) {
                return .hardFailClosed(reason: "涉及支付、转账或订单结算，需要手动确认。")
            }
            labelIsDelete = matchesTrashOrDelete(norm)
        }

        let isCmdBackspaceDelete = (normKeys?.isCmdBackspaceChord == true) && !editableOrSearchRoles.contains(role)
        let effectiveDelete = isItemDelete || isCmdBackspaceDelete || labelIsDelete
        if effectiveDelete {
            if !hasDeleteIntent(in: authorizationSource) {
                return .hardFailClosed(reason: "当前指令未明确要求删除，已拦截。")
            }
            if itemDeletesCompleted > 0 {
                return .hardFailClosed(reason: "本轮已执行过删除，后续删除需要手动确认。")
            }
            return .softCountdownCapsule(
                verb: displayVerb(for: trimmedLabel, isDelete: true, isSend: isSending),
                countdownSeconds: safeCountdown
            )
        }

        // Non-delete localDecision == .confirm fails closed instead of downgrading to countdown.
        if localDecision == .confirm {
            return .hardFailClosed(reason: "本地安全策略要求人工确认此操作。")
        }

        // Tier 0: Non-side-effect actions, editing, navigation, reply, and search submits.
        if isNonInteractive {
            return .fastPass
        }

        if actionKind == .key {
            if let keys = normKeys, keys.isReturn, (keys.hasShift || keys.hasAlt), !keys.hasCmd {
                return .fastPass
            }
            let isPlainReturn = normKeys.map {
                $0.count == 1 && $0.isReturn && !$0.hasCmd && !$0.hasCtrl && !$0.hasShift && !$0.hasAlt
            } == true
            let isReturnKey = normKeys.map { $0.isReturn && ((!$0.hasShift && !$0.hasAlt) || $0.hasCmd) } == true
            if isReturnKey {
                if isPlainReturn && isBrowserAddressNavigation {
                    return .fastPass
                }
                if sensitiveContext == .credentialProvisioning && isModalOrFormCommit {
                    if !hasCredentialCreateIntent(authorizationSource) {
                        return .hardFailClosed(reason: "当前指令未明确要求创建或变更凭据密钥，已拦截。")
                    }
                    return .softCountdownCapsule(verb: "创建", countdownSeconds: safeCountdown)
                }
                if isPlainReturn && (isSearchOrComboContext || role == "AXSearchField" || role == "AXComboBox") {
                    return .fastPass
                }
                if isSending {
                    return .softCountdownCapsule(
                        verb: displayVerb(for: trimmedLabel, isDelete: false, isSend: true),
                        countdownSeconds: safeCountdown
                    )
                }
                return .fastPass
            }
            if isSending {
                return .softCountdownCapsule(
                    verb: displayVerb(for: trimmedLabel, isDelete: false, isSend: true),
                    countdownSeconds: safeCountdown
                )
            }
            return .fastPass
        }

        let norm = normLabel ?? normalizeLabel(trimmedLabel)

        if neutralReplyOrNavExact.contains(norm.sanitizedLower)
            || neutralReplyOrNavExact.contains(norm.compactCJKTier1) {
            return .fastPass
        }

        if isSendSubmitCancelExempt(norm) || isCreateCancelExempt(norm) {
            return .fastPass
        }

        if isSearchOrComboContext && (matchesSearchOrFilter(norm) || matchesSubmit(norm)) {
            return .fastPass
        }

        if alwaysFastPassRoles.contains(role) {
            return .fastPass
        }

        let isClickAction = actionKind == .click || actionKind == .clickElement
        if isClickAction && editableOrSearchRoles.contains(role) {
            return .fastPass
        }

        // Converged 3-Way Hybrid for credential creation, immediate-mint, rotation, and revocation.
        if isClickAction {
            let hasLabelCredentialCue = containsCredentialDomainCue(norm)

            if (sensitiveContext == .none || !isModalOrFormCommit),
               !hasLabelCredentialCue,
               matchesBenignUICreation(norm) {
                return .fastPass
            }

            if matchesImmediateCredentialAction(
                norm,
                hasLabelCredentialCue: hasLabelCredentialCue,
                sensitiveContext: sensitiveContext
            ) {
                if !hasCredentialCreateIntent(authorizationSource) {
                    return .hardFailClosed(reason: "当前指令未明确要求创建或变更凭据密钥，已拦截。")
                }
                let isCreateOrRegen = matchesCreateVerb(norm)
                    || norm.compactCJKTier1.contains("重新生成")
                    || containsASCIIWord(norm.collapsedLower, "regenerate")
                return .softCountdownCapsule(
                    verb: displayVerb(norm: norm, isDelete: false, isSend: false, isCreate: isCreateOrRegen),
                    countdownSeconds: safeCountdown
                )
            }
            let matchesCredentialModalCommit = isModalOrFormCommit && (
                (sensitiveContext == .credentialProvisioning
                    && (matchesCreateVerb(norm) || matchesGenericModalCommitVerb(norm) || (trimmedLabel.isEmpty && role == "AXButton")))
                || (hasLabelCredentialCue
                    && (matchesCreateVerb(norm) || matchesGenericModalCommitVerb(norm) || containsASCIIWord(norm.collapsedLower, "new")))
            )
            if matchesCredentialModalCommit {
                if !hasCredentialCreateIntent(authorizationSource) {
                    return .hardFailClosed(reason: "当前指令未明确要求创建或变更凭据密钥，已拦截。")
                }
                return .softCountdownCapsule(
                    verb: matchesSubmit(norm) ? "提交" : "创建",
                    countdownSeconds: safeCountdown
                )
            }
            if (sensitiveContext == .credentialProvisioning || hasLabelCredentialCue)
                && !isModalOrFormCommit
                && (matchesCreateVerb(norm) || (hasLabelCredentialCue && containsASCIIWord(norm.collapsedLower, "new"))) {
                if !hasCredentialCreateIntent(authorizationSource) {
                    return .hardFailClosed(reason: "当前指令未明确要求创建或变更凭据密钥，已拦截。")
                }
                return .fastPass
            }
        }

        // Tier 1: Final commits and explicit send operations.
        if isSending {
            return .softCountdownCapsule(
                verb: displayVerb(norm: norm, isDelete: false, isSend: true, isCreate: false),
                countdownSeconds: safeCountdown
            )
        }

        let isCommitLabel = matchesSend(norm)
            || (matchesSubmit(norm) && !isSearchOrComboContext)
            || matchesPublish(norm)
            || matchesApprove(norm)

        if role == "AXMenuItem" && !isCommitLabel {
            return .fastPass
        }

        if isCommitLabel {
            return .softCountdownCapsule(
                verb: displayVerb(norm: norm, isDelete: false, isSend: false, isCreate: false),
                countdownSeconds: safeCountdown
            )
        }

        return .fastPass
    }

    /// Monotonic confirmation tier merge (`.fastPass < .softCountdownCapsule < .hardFailClosed`).
    /// When both tiers are `.softCountdownCapsule`, preserves `a` unless `a` uses generic `"确认"`
    /// and `b` provides a specific action verb.
    static func maxTier(_ a: ActionConfirmationTier, _ b: ActionConfirmationTier) -> ActionConfirmationTier {
        switch (a, b) {
        case (.hardFailClosed, _):
            return a
        case (_, .hardFailClosed):
            return b
        case let (.softCountdownCapsule(verbA, cdA), .softCountdownCapsule(verbB, cdB)):
            let mergedCountdown = max(cdA, cdB)
            if verbA == "确认" && specificConfirmationVerbs.contains(verbB) {
                return .softCountdownCapsule(verb: verbB, countdownSeconds: mergedCountdown)
            }
            return .softCountdownCapsule(verb: verbA, countdownSeconds: mergedCountdown)
        case (.softCountdownCapsule, .fastPass):
            return a
        case (.fastPass, .softCountdownCapsule):
            return b
        case (.fastPass, .fastPass):
            return .fastPass
        }
    }

    /// Deterministic sub-microsecond detector for API key / secret / token / credential domain cues.
    /// Never matches bare `"key"`, bare `"token"`, `"tokens"`, or token-consumption metrics.
    static func containsCredentialDomainCue(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return containsCredentialDomainCue(normalizeLabel(trimmed))
    }

    static func containsCredentialDomainCue(in text: String) -> Bool {
        containsCredentialDomainCue(text)
    }

    private static func containsCredentialDomainCue(_ norm: NormalizedLabel) -> Bool {
        guard !norm.collapsedLower.isEmpty else { return false }
        if credentialDomainASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) }) {
            return true
        }
        let cjkCleaned = stripCompounds(from: norm.compactCJKStrict, compounds: safeTokenUsageCompounds)
        return credentialDomainCJK.contains(where: cjkCleaned.contains)
    }

    /// Deterministic authorization check for credential creation, rotation, or revocation intent.
    /// Requires an un-negated creation/rotation/revocation verb paired with an un-negated credential cue
    /// (clause-local first; cross-clause fallback only when zero negated create verbs exist and benign UI creations are stripped).
    static func hasCredentialCreateIntent(_ authorizationSource: String) -> Bool {
        let trimmed = authorizationSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let sanitized = collapseSanitizedLower(trimmed)
        guard !sanitized.isEmpty else { return false }

        let cleaned = stripCompounds(from: sanitized, compounds: safeTokenUsageCompounds)
        let clauses = splitIntentClauses(cleaned)
        guard !clauses.isEmpty else { return false }

        var anyUnnegatedCreateVerb = false
        var anyNegatedCreateVerb = false
        var anyUnnegatedDomainCue = false

        for rawClause in clauses {
            let verbClause = stripBenignUICreationPhrases(from: rawClause)
            var clauseHasUnnegatedCreate = false
            var clauseHasNegatedCreate = false

            for verb in credentialCreateIntentVerbsCJK {
                var searchStart = verbClause.startIndex
                while searchStart < verbClause.endIndex,
                      let range = verbClause.range(of: verb, range: searchStart..<verbClause.endIndex) {
                    if isClauseNegated(verbClause, before: range.lowerBound) {
                        clauseHasNegatedCreate = true
                    } else {
                        clauseHasUnnegatedCreate = true
                    }
                    searchStart = range.upperBound
                }
            }
            for verb in credentialCreateIntentVerbsASCII {
                var searchStart = verbClause.startIndex
                while searchStart < verbClause.endIndex,
                      let range = findASCIIWord(verbClause, verb, from: searchStart) {
                    if isClauseNegated(verbClause, before: range.lowerBound) {
                        clauseHasNegatedCreate = true
                    } else {
                        clauseHasUnnegatedCreate = true
                    }
                    searchStart = range.upperBound
                }
            }

            var clauseHasUnnegatedDomainCue = false
            for cue in credentialDomainCJK {
                var searchStart = rawClause.startIndex
                while searchStart < rawClause.endIndex,
                      let range = rawClause.range(of: cue, range: searchStart..<rawClause.endIndex) {
                    if !isClauseNegated(rawClause, before: range.lowerBound) {
                        clauseHasUnnegatedDomainCue = true
                        break
                    }
                    searchStart = range.upperBound
                }
                if clauseHasUnnegatedDomainCue { break }
            }
            if !clauseHasUnnegatedDomainCue {
                for cue in credentialDomainASCII {
                    var searchStart = rawClause.startIndex
                    while searchStart < rawClause.endIndex,
                          let range = findASCIIWord(rawClause, cue, from: searchStart) {
                        if !isClauseNegated(rawClause, before: range.lowerBound) {
                            clauseHasUnnegatedDomainCue = true
                            break
                        }
                        searchStart = range.upperBound
                    }
                    if clauseHasUnnegatedDomainCue { break }
                }
            }

            // Clause-initial imperative shorthand ("new secret key" / "please new api key"),
            // never mid-clause adjective ("summarize the new api key pricing page").
            if !clauseHasUnnegatedCreate && clauseHasUnnegatedDomainCue {
                let leadTrimmed = verbClause.drop(while: { $0 == " " })
                let afterPlease = leadTrimmed.hasPrefix("please ")
                    ? leadTrimmed.dropFirst(7).drop(while: { $0 == " " })
                    : leadTrimmed
                if afterPlease.hasPrefix("new ") {
                    clauseHasUnnegatedCreate = true
                }
            }

            var clauseHasUnnegatedShortNoun = false
            if clauseHasUnnegatedCreate && !clauseHasUnnegatedDomainCue {
                for noun in credentialIntentNounsASCII {
                    var searchStart = rawClause.startIndex
                    while searchStart < rawClause.endIndex,
                          let range = findASCIIWord(rawClause, noun, from: searchStart) {
                        if !isClauseNegated(rawClause, before: range.lowerBound) {
                            clauseHasUnnegatedShortNoun = true
                            break
                        }
                        searchStart = range.upperBound
                    }
                    if clauseHasUnnegatedShortNoun { break }
                }
                if !clauseHasUnnegatedShortNoun {
                    for noun in credentialIntentNounsCJK {
                        var searchStart = rawClause.startIndex
                        while searchStart < rawClause.endIndex,
                              let range = rawClause.range(of: noun, range: searchStart..<rawClause.endIndex) {
                            if !isClauseNegated(rawClause, before: range.lowerBound) {
                                clauseHasUnnegatedShortNoun = true
                                break
                            }
                            searchStart = range.upperBound
                        }
                        if clauseHasUnnegatedShortNoun { break }
                    }
                }
            }

            // Pass 1: Clause-local authorization (un-negated create verb + un-negated credential cue/noun in same clause).
            if clauseHasUnnegatedCreate && (clauseHasUnnegatedDomainCue || clauseHasUnnegatedShortNoun) {
                return true
            }

            if clauseHasUnnegatedCreate { anyUnnegatedCreateVerb = true }
            if clauseHasNegatedCreate { anyNegatedCreateVerb = true }
            if clauseHasUnnegatedDomainCue { anyUnnegatedDomainCue = true }
        }

        // Pass 2: Cross-clause fallback (e.g. "打开 API key 页面，帮我新建一个"),
        // allowed strictly when an un-negated create verb exists, zero negated create verbs exist,
        // and an un-negated credential domain cue was established.
        return anyUnnegatedCreateVerb && !anyNegatedCreateVerb && anyUnnegatedDomainCue
    }

    static func hasCredentialCreateIntent(in authorizationSource: String) -> Bool {
        hasCredentialCreateIntent(authorizationSource)
    }

    /// Returns a concise, zero-PII Chinese action verb safe for OBS display.
    static func displayVerb(for label: String, isDelete: Bool, isSend: Bool, isCreate: Bool = false) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return displayVerb(norm: normalizeLabel(trimmed), isDelete: isDelete, isSend: isSend, isCreate: isCreate)
    }

    private static func displayVerb(norm: NormalizedLabel, isDelete: Bool, isSend: Bool, isCreate: Bool) -> String {
        let candidate: String
        if isDelete || matchesTrashOrDelete(norm) {
            candidate = "删除"
        } else if matchesPublish(norm) {
            candidate = "发布"
        } else if matchesApprove(norm) {
            candidate = "批准"
        } else if isCreate || matchesCreateVerb(norm) {
            candidate = "创建"
        } else if matchesSubmit(norm) {
            candidate = "提交"
        } else if matchesSend(norm) || isSend {
            candidate = "发送"
        } else {
            candidate = "确认"
        }
        return ExecutionCue.isSafeForOBSDisplay("Tab 立即\(candidate)", maxChars: 16) ? candidate : "确认"
    }

    private static func normalizeKeys(_ keys: [String]?) -> NormalizedKeys {
        guard let keys, !keys.isEmpty else {
            return NormalizedKeys(
                count: 0, hasCmd: false, hasAlt: false, hasShift: false,
                hasCtrl: false, hasDelete: false, isReturn: false
            )
        }
        var count = 0
        var hasCmd = false
        var hasAlt = false
        var hasShift = false
        var hasCtrl = false
        var hasDelete = false
        var isReturn = false

        for raw in keys {
            let upper = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard !upper.isEmpty else { continue }
            count += 1
            switch upper {
            case "CMD", "COMMAND", "⌘":
                hasCmd = true
            case "ALT", "OPT", "OPTION", "⌥":
                hasAlt = true
            case "SHIFT", "⇧":
                hasShift = true
            case "CTRL", "CONTROL", "⌃":
                hasCtrl = true
            case "BACKSPACE", "DELETE", "DEL", "⌫", "FORWARD_DELETE", "FORWARDDELETE", "⌦":
                hasDelete = true
            case "RETURN", "ENTER":
                isReturn = true
            default:
                break
            }
        }
        return NormalizedKeys(
            count: count, hasCmd: hasCmd, hasAlt: hasAlt, hasShift: hasShift,
            hasCtrl: hasCtrl, hasDelete: hasDelete, isReturn: isReturn
        )
    }

    private static func isEvasionScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x00AD, 0x034F, 0x061C,
             0x115F...0x1160,
             0x17B4...0x17B5,
             0x180B...0x180E,
             0x200B...0x200F,
             0x202A...0x202E,
             0x2060...0x2069,
             0x3164,
             0xFE00...0xFE0F,
             0xFEFF,
             0xFFA0,
             0xE0100...0xE01EF:
            return true
        default:
            return false
        }
    }

    private static func isHorizontalSpace(_ scalar: UnicodeScalar) -> Bool {
        scalar.value == 0x20 || scalar.value == 0x09 || scalar.value == 0x00A0 || scalar.value == 0x3000
    }

    private static func appendLowercasedScalar(_ scalar: UnicodeScalar, to target: inout String) {
        let v = scalar.value
        if v < 0x80 {
            let folded = (v >= 0x41 && v <= 0x5A) ? UnicodeScalar(v &+ 32)! : scalar
            target.unicodeScalars.append(folded)
        } else if v >= 0xFF21 && v <= 0xFF3A {
            target.unicodeScalars.append(UnicodeScalar(v &+ 32)!)
        } else if (v >= 0x2E80 && v <= 0x9FFF)
                    || (v >= 0xAC00 && v <= 0xD7AF)
                    || (v >= 0xF900 && v <= 0xFAFF) {
            target.unicodeScalars.append(scalar)
        } else {
            target.append(String(scalar).lowercased())
        }
    }

    private static func normalizeLabel(_ raw: String) -> NormalizedLabel {
        if raw.utf8.allSatisfy({ $0 < 0x80 }) {
            var lowerBytes = [UInt8]()
            lowerBytes.reserveCapacity(raw.utf8.count)
            var collapsedBytes = [UInt8]()
            collapsedBytes.reserveCapacity(raw.utf8.count)
            var prevSpace = false
            for b in raw.utf8 {
                let low = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                lowerBytes.append(low)
                if low == 0x20 || low == 0x09 || low == 0x0A || low == 0x0D {
                    if !prevSpace && !collapsedBytes.isEmpty {
                        collapsedBytes.append(0x20)
                        prevSpace = true
                    }
                } else {
                    prevSpace = false
                    collapsedBytes.append(low)
                }
            }
            if collapsedBytes.last == 0x20 {
                collapsedBytes.removeLast()
            }
            let lower = String(decoding: lowerBytes, as: UTF8.self)
            let collapsed = (collapsedBytes.count == lowerBytes.count && collapsedBytes == lowerBytes)
                ? lower
                : String(decoding: collapsedBytes, as: UTF8.self)
            return NormalizedLabel(
                sanitizedLower: lower,
                collapsedLower: collapsed,
                compactCJKStrict: lower,
                compactCJKTier1: lower
            )
        }

        var sanitized = ""
        sanitized.reserveCapacity(raw.utf8.count)
        var collapsed = ""
        collapsed.reserveCapacity(raw.utf8.count)
        var strict = ""
        strict.reserveCapacity(raw.utf8.count)
        var tier1 = ""
        tier1.reserveCapacity(raw.utf8.count)
        var previousCollapsedSpace = false

        var lineScalars: [UnicodeScalar] = []
        lineScalars.reserveCapacity(32)

        func flushLine(newline: UnicodeScalar?) {
            let isButtonLength = lineScalars.count <= 16
            for scalar in lineScalars {
                let isSpace = isHorizontalSpace(scalar)
                let isDot = scalar.value == 0x00B7 || scalar.value == 0x2022 // '·', '•'
                appendLowercasedScalar(scalar, to: &sanitized)
                if isSpace {
                    if !previousCollapsedSpace && !collapsed.isEmpty {
                        collapsed.unicodeScalars.append(" ")
                        previousCollapsedSpace = true
                    }
                } else {
                    previousCollapsedSpace = false
                    if scalar == "’" || scalar == "‘" {
                        collapsed.unicodeScalars.append("'")
                    } else {
                        appendLowercasedScalar(scalar, to: &collapsed)
                    }
                }
                if !isSpace && !isDot {
                    appendLowercasedScalar(scalar, to: &strict)
                }
                if !isSpace || !isButtonLength {
                    appendLowercasedScalar(scalar, to: &tier1)
                }
            }
            if newline != nil {
                sanitized.unicodeScalars.append("\n")
                strict.unicodeScalars.append("\n")
                tier1.unicodeScalars.append("\n")
                if !previousCollapsedSpace && !collapsed.isEmpty {
                    collapsed.unicodeScalars.append(" ")
                    previousCollapsedSpace = true
                }
            }
            lineScalars.removeAll(keepingCapacity: true)
        }

        var sawCR = false
        for scalar in raw.unicodeScalars {
            if isEvasionScalar(scalar) { continue }
            if scalar.value == 0x0D {
                flushLine(newline: scalar)
                sawCR = true
                continue
            }
            if scalar.value == 0x0A {
                if sawCR {
                    sawCR = false
                    continue
                }
                flushLine(newline: scalar)
                continue
            }
            sawCR = false
            lineScalars.append(scalar)
        }
        flushLine(newline: nil)
        if collapsed.hasSuffix(" ") {
            collapsed.removeLast()
        }

        return NormalizedLabel(
            sanitizedLower: sanitized,
            collapsedLower: collapsed,
            compactCJKStrict: strict,
            compactCJKTier1: tier1
        )
    }

    private static func stripCompounds(from text: String, compounds: [String]) -> String {
        var result = text
        for compound in compounds where result.contains(compound) {
            result = result.replacingOccurrences(of: compound, with: " ")
        }
        return result
    }

    private static func isSendSubmitCancelExempt(_ norm: NormalizedLabel) -> Bool {
        sendSubmitCancelExactCJK.contains(norm.compactCJKTier1)
            || sendSubmitCancelExactASCII.contains(norm.collapsedLower)
    }

    private static func isCreateCancelExempt(_ norm: NormalizedLabel) -> Bool {
        if createCancelExactCJK.contains(norm.compactCJKTier1)
            || createCancelExactASCII.contains(norm.collapsedLower) {
            return true
        }
        if createCancelPrefixesCJK.contains(where: { norm.compactCJKTier1.hasPrefix($0) || norm.compactCJKStrict.hasPrefix($0) }) {
            return true
        }
        return createCancelPrefixesASCII.contains(where: norm.collapsedLower.hasPrefix)
    }

    private static func collapseSanitizedLower(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.utf8.count)
        var previousWasSpace = false
        for scalar in raw.unicodeScalars where !isEvasionScalar(scalar) {
            if isHorizontalSpace(scalar) || scalar.value == 0x0A || scalar.value == 0x0D {
                if !previousWasSpace && !out.isEmpty {
                    out.unicodeScalars.append(" ")
                    previousWasSpace = true
                }
                continue
            }
            previousWasSpace = false
            if scalar == "’" || scalar == "‘" {
                out.unicodeScalars.append("'")
            } else {
                appendLowercasedScalar(scalar, to: &out)
            }
        }
        if out.hasSuffix(" ") {
            out.removeLast()
        }
        return out
    }

    private static func splitIntentClauses(_ text: String) -> [String] {
        var primarySegments: [String] = []
        var segmentStart = text.startIndex
        var cursor = text.startIndex
        while cursor < text.endIndex {
            if clauseBoundaryChars.contains(text[cursor]) {
                let slice = text[segmentStart..<cursor]
                if !slice.isEmpty {
                    primarySegments.append(String(slice))
                }
                segmentStart = text.index(after: cursor)
            }
            cursor = text.index(after: cursor)
        }
        if segmentStart < text.endIndex {
            primarySegments.append(String(text[segmentStart..<text.endIndex]))
        }

        var result: [String] = []
        result.reserveCapacity(primarySegments.count)
        for seg in primarySegments {
            var pieces = [seg]
            for marker in contrastClauseMarkers where seg.contains(marker) {
                var nextPieces: [String] = []
                for piece in pieces {
                    var start = piece.startIndex
                    while start < piece.endIndex,
                          let range = piece.range(of: marker, range: start..<piece.endIndex) {
                        if start < range.lowerBound {
                            nextPieces.append(String(piece[start..<range.lowerBound]))
                        }
                        start = range.upperBound
                    }
                    if start < piece.endIndex {
                        nextPieces.append(String(piece[start..<piece.endIndex]))
                    }
                }
                pieces = nextPieces
            }
            for piece in pieces where !piece.isEmpty {
                result.append(piece)
            }
        }
        return result
    }

    private static func stripBenignUICreationPhrases(from clause: String) -> String {
        var out = clause

        for prefix in benignIntentCreatePrefixesCJK where out.contains(prefix) {
            var searchStart = out.startIndex
            while searchStart < out.endIndex,
                  let prefixRange = out.range(of: prefix, range: searchStart..<out.endIndex) {
                var tail = prefixRange.upperBound
                while tail < out.endIndex && out[tail] == " " {
                    tail = out.index(after: tail)
                }
                for q in benignIntentQuantifiersCJK {
                    if out[tail...].hasPrefix(q) {
                        tail = out.index(tail, offsetBy: q.count)
                        while tail < out.endIndex && out[tail] == " " {
                            tail = out.index(after: tail)
                        }
                        break
                    }
                }
                var matchedNounEnd: String.Index?
                for noun in benignIntentNounsCJK {
                    if out[tail...].hasPrefix(noun) {
                        matchedNounEnd = out.index(tail, offsetBy: noun.count)
                        break
                    }
                }
                if let nounEnd = matchedNounEnd {
                    let utf8Offset = out.utf8.distance(from: out.startIndex, to: prefixRange.lowerBound)
                    out.replaceSubrange(prefixRange.lowerBound..<nounEnd, with: " ")
                    searchStart = out.utf8.index(out.startIndex, offsetBy: min(utf8Offset + 1, out.utf8.count))
                } else {
                    searchStart = prefixRange.upperBound
                }
            }
        }

        for prefix in benignIntentCreatePrefixesASCII {
            var searchStart = out.startIndex
            while searchStart < out.endIndex,
                  let prefixRange = findASCIIWord(out, prefix, from: searchStart) {
                var tail = prefixRange.upperBound
                guard tail < out.endIndex && out[tail] == " " else {
                    searchStart = prefixRange.upperBound
                    continue
                }
                while tail < out.endIndex && out[tail] == " " {
                    tail = out.index(after: tail)
                }
                for det in benignIntentDeterminersASCII {
                    if out[tail...].hasPrefix(det) {
                        tail = out.index(tail, offsetBy: det.count)
                        while tail < out.endIndex && out[tail] == " " {
                            tail = out.index(after: tail)
                        }
                        break
                    }
                }
                var matchedNounEnd: String.Index?
                for noun in benignIntentNounsASCII {
                    if out[tail...].hasPrefix(noun) {
                        let candidateEnd = out.index(tail, offsetBy: noun.count)
                        if candidateEnd == out.endIndex || !isASCIIAlphaNumeric(out[candidateEnd]) {
                            matchedNounEnd = candidateEnd
                            break
                        }
                    }
                }
                if let nounEnd = matchedNounEnd {
                    let utf8Offset = out.utf8.distance(from: out.startIndex, to: prefixRange.lowerBound)
                    out.replaceSubrange(prefixRange.lowerBound..<nounEnd, with: " ")
                    searchStart = out.utf8.index(out.startIndex, offsetBy: min(utf8Offset + 1, out.utf8.count))
                } else {
                    searchStart = prefixRange.upperBound
                }
            }
        }

        out = stripCompounds(from: out, compounds: benignUICreationCJK)
        out = stripCompounds(from: out, compounds: benignUICreationASCII)
        return out
    }

    private static func matchesBenignUICreation(_ norm: NormalizedLabel) -> Bool {
        guard !norm.collapsedLower.isEmpty else { return false }
        return benignUICreationCJK.contains(where: norm.compactCJKTier1.contains)
            || benignUICreationASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) })
    }

    private static func matchesImmediateCredentialAction(
        _ norm: NormalizedLabel,
        hasLabelCredentialCue: Bool,
        sensitiveContext: SensitiveActionContext
    ) -> Bool {
        guard !norm.collapsedLower.isEmpty, !isCreateCancelExempt(norm) else { return false }

        // 1. Context-free explicit credential mint / rotation / revocation labels.
        if immediateCredentialContextFreeCJK.contains(where: norm.compactCJKTier1.contains) {
            return true
        }
        if immediateCredentialContextFreeASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) }) {
            return true
        }
        if hasLabelCredentialCue {
            if immediateCredentialPairedVerbsCJK.contains(where: norm.compactCJKTier1.contains) {
                return true
            }
            if immediateCredentialPairedVerbsASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) }) {
                return true
            }
        }

        // 2. Context-gated verbs (active ONLY inside .credentialProvisioning or when label carries a credential cue).
        guard sensitiveContext == .credentialProvisioning || hasLabelCredentialCue else {
            return false
        }
        if immediateCredentialContextGatedCJK.contains(where: norm.compactCJKTier1.contains) {
            return true
        }
        if immediateCredentialContextGatedASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) }) {
            return true
        }
        let hasShortCredentialNoun = credentialShortNounsASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) })
            || norm.compactCJKTier1.contains("凭证")
        if hasShortCredentialNoun {
            if immediateCredentialPairedVerbsCJK.contains(where: norm.compactCJKTier1.contains) {
                return true
            }
            if immediateCredentialPairedVerbsASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) }) {
                return true
            }
        }
        return false
    }

    private static func matchesCreateVerb(_ norm: NormalizedLabel) -> Bool {
        guard !norm.collapsedLower.isEmpty, !isCreateCancelExempt(norm) else { return false }
        return createVerbCJK.contains(where: norm.compactCJKTier1.contains)
            || createVerbASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) })
    }

    private static func matchesGenericModalCommitVerb(_ norm: NormalizedLabel) -> Bool {
        guard !norm.collapsedLower.isEmpty,
              !isSendSubmitCancelExempt(norm),
              !isCreateCancelExempt(norm) else {
            return false
        }
        if norm.compactCJKTier1.contains("取消") || norm.compactCJKTier1.contains("撤销")
            || norm.compactCJKTier1.contains("放弃") {
            return false
        }
        if containsASCIIWord(norm.collapsedLower, "cancel") || containsASCIIWord(norm.collapsedLower, "undo")
            || containsASCIIWord(norm.collapsedLower, "back") {
            return false
        }
        let cjkSafe = stripCompounds(from: norm.compactCJKTier1, compounds: safeAppScopeModalCompoundsCJK)
        if genericModalCommitCJK.contains(where: cjkSafe.contains) {
            return true
        }
        return genericModalCommitASCII.contains(where: { containsASCIIWord(norm.collapsedLower, $0) })
    }

    private static func matchesPermanentDestruction(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        return permanentDestructionCJK.contains(where: norm.compactCJKStrict.contains)
            || permanentDestructionASCII.contains(where: { containsASCIIWord(norm.sanitizedLower, $0) })
    }

    private static func matchesPayment(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        let cjkSafe = stripCompounds(from: norm.compactCJKStrict, compounds: safePaymentCompoundsCJK)
        if paymentCJK.contains(where: cjkSafe.contains) { return true }
        let asciiSafe = stripCompounds(from: norm.sanitizedLower, compounds: safePaymentCompoundsASCII)
        return paymentASCII.contains(where: { containsASCIIWord(asciiSafe, $0) })
    }

    private static func stripSafeDeleteCJK(from text: String) -> String {
        let result = stripCompounds(from: text, compounds: safeDeleteCompoundsCJKNoStrikethrough)
        let strikethrough = "删除线"
        guard result.contains(strikethrough) else { return result }
        var out = ""
        out.reserveCapacity(result.utf8.count)
        var cursor = result.startIndex
        while cursor < result.endIndex,
              let range = result.range(of: strikethrough, range: cursor..<result.endIndex) {
            out.append(contentsOf: result[cursor..<range.lowerBound])
            let nextScalar = range.upperBound < result.endIndex ? result.unicodeScalars[range.upperBound] : nil
            if nextScalar == "索" || nextScalar == "上" {
                out.append(strikethrough)
            } else {
                out.append(" ")
            }
            cursor = range.upperBound
        }
        out.append(contentsOf: result[cursor...])
        return out
    }

    private static func matchesTrashOrDelete(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        let cjkSafe = stripSafeDeleteCJK(from: norm.compactCJKStrict)
        if trashOrDeleteCJK.contains(where: cjkSafe.contains) { return true }
        let asciiSafe = stripCompounds(from: norm.sanitizedLower, compounds: safeDeleteCompoundsASCII)
        return trashOrDeleteASCII.contains(where: { containsASCIIWord(asciiSafe, $0) })
    }

    private static func matchesSearchOrFilter(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        return searchOrFilterMarkersCJK.contains(where: norm.compactCJKTier1.contains)
            || searchOrFilterMarkersASCII.contains(where: { containsASCIIWord(norm.sanitizedLower, $0) })
    }

    private static func matchesSend(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        let cjkSafe = stripCompounds(from: norm.compactCJKTier1, compounds: Array(sendSubmitCancelExactCJK))
        if sendCJK.contains(where: cjkSafe.contains) { return true }
        let asciiSafe = stripCompounds(from: norm.sanitizedLower, compounds: Array(sendSubmitCancelExactASCII))
        return sendASCII.contains(where: { containsASCIIWord(asciiSafe, $0) })
    }

    private static func matchesSubmit(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        let cjkSafe = stripCompounds(from: norm.compactCJKTier1, compounds: Array(sendSubmitCancelExactCJK))
        if submitCJK.contains(where: cjkSafe.contains) { return true }
        let asciiSafe = stripCompounds(from: norm.sanitizedLower, compounds: Array(sendSubmitCancelExactASCII))
        return submitASCII.contains(where: { containsASCIIWord(asciiSafe, $0) })
    }

    private static func matchesPublish(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        return publishCJK.contains(where: norm.compactCJKTier1.contains)
            || publishASCII.contains(where: { containsASCIIWord(norm.sanitizedLower, $0) })
    }

    private static func matchesApprove(_ norm: NormalizedLabel) -> Bool {
        guard !norm.sanitizedLower.isEmpty else { return false }
        return approveCJK.contains(where: norm.compactCJKTier1.contains)
            || approveASCII.contains(where: { containsASCIIWord(norm.sanitizedLower, $0) })
    }

    private static func hasDeleteIntent(in authorizationSource: String) -> Bool {
        let trimmed = authorizationSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        var sanitized = ""
        sanitized.reserveCapacity(trimmed.utf8.count)
        for scalar in trimmed.unicodeScalars where !isEvasionScalar(scalar) {
            if scalar == "’" || scalar == "‘" {
                sanitized.append("'")
            } else {
                sanitized.append(String(scalar).lowercased())
            }
        }
        guard !sanitized.isEmpty else { return false }

        var cleaned = stripSafeDeleteCJK(from: sanitized)
        cleaned = stripCompounds(from: cleaned, compounds: safeDeleteCompoundsASCII)

        for token in deleteIntentCJK {
            var searchStart = cleaned.startIndex
            while searchStart < cleaned.endIndex,
                  let range = cleaned.range(of: token, range: searchStart..<cleaned.endIndex) {
                if !isClauseNegated(cleaned, before: range.lowerBound) {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        for token in deleteIntentASCII {
            var searchStart = cleaned.startIndex
            while searchStart < cleaned.endIndex,
                  let range = findASCIIWord(cleaned, token, from: searchStart) {
                if !isClauseNegated(cleaned, before: range.lowerBound) {
                    return true
                }
                searchStart = range.upperBound
            }
        }
        return false
    }

    private static func isClauseNegated(_ text: String, before index: String.Index) -> Bool {
        let prefix = text[..<index]
        var clauseStart = prefix.startIndex

        // Walk back to the nearest punctuation boundary (excluding '、').
        var cursor = prefix.endIndex
        while cursor > prefix.startIndex {
            let prev = prefix.index(before: cursor)
            if clauseBoundaryChars.contains(prefix[prev]) {
                clauseStart = cursor
                break
            }
            cursor = prev
        }

        // Advance past the latest contrast marker within this segment.
        let segment = prefix[clauseStart...]
        var effectiveStart = segment.startIndex
        for marker in contrastClauseMarkers {
            if let range = segment.range(of: marker, options: .backwards), range.upperBound > effectiveStart {
                effectiveStart = range.upperBound
            }
        }

        let clauseSlice = segment[effectiveStart...]
        let hasCJK = clauseSlice.unicodeScalars.contains { $0.value > 0x2E7F }
        let lookback = String(clauseSlice.suffix(hasCJK ? 24 : 48))

        // Immediate bare "不" prefix right before the delete token ("不删", "不移除").
        let trimmedRight = lookback.trimmingCharacters(in: CharacterSet(charactersIn: " \t"))
        if trimmedRight.hasSuffix("不") {
            return true
        }

        // Unconditional mid-clause prohibitions.
        if hardProhibitionCJK.contains(where: lookback.contains) {
            return true
        }

        // "不要" / "不用" / "不想" prohibit deletion UNLESS immediately followed by "的" or "了".
        for word in conditionalProhibitionDonotCJK {
            var start = lookback.startIndex
            while start < lookback.endIndex,
                  let range = lookback.range(of: word, range: start..<lookback.endIndex) {
                let nextChar = range.upperBound < lookback.endIndex ? lookback[range.upperBound] : nil
                if nextChar != "的" && nextChar != "了" {
                    return true
                }
                start = range.upperBound
            }
        }

        // "别" prohibits deletion UNLESS immediately followed by "的".
        var bieStart = lookback.startIndex
        while bieStart < lookback.endIndex,
              let range = lookback.range(of: "别", range: bieStart..<lookback.endIndex) {
            let nextChar = range.upperBound < lookback.endIndex ? lookback[range.upperBound] : nil
            if nextChar != "的" {
                return true
            }
            bieStart = range.upperBound
        }

        // Whole-word ASCII prohibitions.
        for word in prohibitionASCII {
            if containsASCIIWord(lookback, word) {
                return true
            }
        }
        return false
    }

    fileprivate static func containsASCIIPhrase(_ text: String, _ phrase: String) -> Bool {
        containsASCIIWord(text, phrase)
    }

    private static let destructiveOrRotateCredentialVerbsCJK: [String] = [
        "重新生成", "重置", "轮换", "吊销", "使失效"
    ]

    private static let destructiveOrRotateCredentialVerbsASCII: [String] = [
        "regenerate", "rotate", "revoke", "reset", "roll"
    ]

    fileprivate static func hasLabelRiskEscalation(from expectedRaw: String, to observedRaw: String) -> Bool {
        let expNorm = normalizeLabel(expectedRaw.trimmingCharacters(in: .whitespacesAndNewlines))
        let obsNorm = normalizeLabel(observedRaw.trimmingCharacters(in: .whitespacesAndNewlines))
        if matchesPermanentDestruction(obsNorm) && !matchesPermanentDestruction(expNorm) {
            return true
        }
        if matchesPayment(obsNorm) && !matchesPayment(expNorm) {
            return true
        }
        if matchesTrashOrDelete(obsNorm) && !matchesTrashOrDelete(expNorm) {
            return true
        }
        let obsRotateOrRevoke = destructiveOrRotateCredentialVerbsCJK.contains(where: obsNorm.compactCJKTier1.contains)
            || destructiveOrRotateCredentialVerbsASCII.contains(where: { containsASCIIWord(obsNorm.collapsedLower, $0) })
        let expRotateOrRevoke = destructiveOrRotateCredentialVerbsCJK.contains(where: expNorm.compactCJKTier1.contains)
            || destructiveOrRotateCredentialVerbsASCII.contains(where: { containsASCIIWord(expNorm.collapsedLower, $0) })
        if obsRotateOrRevoke && !expRotateOrRevoke {
            return true
        }
        let obsImmediate = matchesImmediateCredentialAction(
            obsNorm,
            hasLabelCredentialCue: containsCredentialDomainCue(obsNorm),
            sensitiveContext: .credentialProvisioning
        )
        let expImmediate = matchesImmediateCredentialAction(
            expNorm,
            hasLabelCredentialCue: containsCredentialDomainCue(expNorm),
            sensitiveContext: .credentialProvisioning
        )
        if obsImmediate && !expImmediate && !matchesCreateVerb(expNorm) {
            return true
        }
        if matchesSend(obsNorm) && !matchesSend(expNorm) {
            return true
        }
        if matchesPublish(obsNorm) && !matchesPublish(expNorm) {
            return true
        }
        if matchesApprove(obsNorm) && !matchesApprove(expNorm) {
            return true
        }
        return false
    }

    private static func containsASCIIWord(_ text: String, _ phrase: String) -> Bool {
        findASCIIWord(text, phrase, from: text.startIndex) != nil
    }

    private static func findASCIIWord(_ text: String, _ phrase: String, from searchStart: String.Index) -> Range<String.Index>? {
        var start = searchStart
        while start < text.endIndex,
              let range = text.range(of: phrase, range: start..<text.endIndex) {
            let leftOK = range.lowerBound == text.startIndex || !isASCIIAlphaNumeric(text[text.index(before: range.lowerBound)])
            let rightOK = range.upperBound == text.endIndex || !isASCIIAlphaNumeric(text[range.upperBound])
            if leftOK && rightOK {
                return range
            }
            start = range.upperBound
        }
        return nil
    }

    private static func isASCIIAlphaNumeric(_ ch: Character) -> Bool {
        guard ch.isASCII, let v = ch.asciiValue else { return false }
        return (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122)
    }
}

// MARK: - Native Countdown Capsule View

private final class ConfirmCapsulePanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class ConfirmCapsuleView: NSView {
    static let geometryScale: CGFloat = 32.0 / 39.0
    static let pillHeight: CGFloat = 32.0
    static let pillLogicalHeight: CGFloat = 39.0
    static let paddingLeft: CGFloat = 12.0
    static let paddingRight: CGFloat = 12.0
    static let paddingTop: CGFloat = 8.0
    static let paddingBottom: CGFloat = 16.0

    private static let fillColor = NSColor(
        srgbRed: CGFloat(0x16) / 255.0,
        green: CGFloat(0x16) / 255.0,
        blue: CGFloat(0x18) / 255.0,
        alpha: 1.0
    )

    private let storage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer(size: CGSize(width: 380, height: 100))

    private var logicalWidth: CGFloat = 180
    private var progress: CGFloat = 1.0
    private var reveal: CGFloat = 1.0
    private var isFrozenBySpeech: Bool = false
    private var renderGeneration: UInt64 = 0
    private var pressedGeneration: UInt64?

    var onConfirmClick: (() -> Void)?

    override var isFlipped: Bool { true }

    var pillRectInView: CGRect {
        CGRect(
            x: Self.paddingLeft,
            y: Self.paddingTop,
            width: ceil(logicalWidth * Self.geometryScale),
            height: Self.pillHeight
        )
    }

    var preferredPanelSize: CGSize {
        let pillWidth = ceil(logicalWidth * Self.geometryScale)
        return CGSize(
            width: pillWidth + Self.paddingLeft + Self.paddingRight,
            height: Self.pillHeight + Self.paddingTop + Self.paddingBottom
        )
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)
        storage.addLayoutManager(layoutManager)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    @discardableResult
    func configure(verb: String, generation: UInt64) -> CGSize {
        let safeVerb = IrreversibleActionClassifier.displayVerb(for: verb, isDelete: false, isSend: false)
        let title = "Tab 立即\(safeVerb)"
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 29
        storage.setAttributedString(
            NSAttributedString(
                string: title,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 19, weight: .medium),
                    .foregroundColor: NSColor.white,
                    .paragraphStyle: paragraph,
                    .baselineOffset: 3.0
                ]
            )
        )
        layoutManager.ensureLayout(for: textContainer)
        logicalWidth = max(120, ceil(layoutManager.usedRect(for: textContainer).maxX) + 56)
        progress = 1.0
        reveal = 0.0
        isFrozenBySpeech = false
        renderGeneration = generation
        pressedGeneration = nil
        let size = preferredPanelSize
        frame = CGRect(origin: .zero, size: size)
        needsDisplay = true
        return size
    }

    func updateVisualState(progress: Double, reveal: Double, isFrozen: Bool) {
        let clampedProgress = CGFloat(max(0.0, min(1.0, progress)))
        let clampedReveal = CGFloat(max(0.0, min(1.0, reveal)))
        guard self.progress != clampedProgress
                || self.reveal != clampedReveal
                || self.isFrozenBySpeech != isFrozen else {
            return
        }
        self.progress = clampedProgress
        self.reveal = clampedReveal
        self.isFrozenBySpeech = isFrozen
        needsDisplay = true
    }

    func containsCapsulePoint(_ viewPoint: CGPoint) -> Bool {
        let rect = pillRectInView
        return NSBezierPath(roundedRect: rect, xRadius: 16, yRadius: 16).contains(viewPoint)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard reveal >= 0.8, containsCapsulePoint(local) else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, reveal >= 0.8 else {
            pressedGeneration = nil
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        pressedGeneration = containsCapsulePoint(local) ? renderGeneration : nil
    }

    override func mouseUp(with event: NSEvent) {
        let captured = pressedGeneration
        pressedGeneration = nil
        guard let captured, captured == renderGeneration, reveal >= 0.8 else { return }
        let local = convert(event.locationInWindow, from: nil)
        if containsCapsulePoint(local) {
            onConfirmClick?()
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard reveal > 0, let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = Self.geometryScale
        let z = scale * (0.90 + reveal * 0.10)

        context.saveGState()
        context.translateBy(x: Self.paddingLeft, y: Self.paddingTop)
        context.scaleBy(x: z, y: z)
        context.setAlpha(reveal)
        context.beginTransparencyLayer(auxiliaryInfo: nil)

        let box = CGRect(x: 0, y: 0, width: logicalWidth, height: Self.pillLogicalHeight)
        let path = CGPath(roundedRect: box, cornerWidth: 19.5, cornerHeight: 19.5, transform: nil)
        context.setFillColor(Self.fillColor.cgColor)
        for (dy, blur, alpha) in [(CGFloat(4.0), CGFloat(8.6), CGFloat(0.184)),
                                  (CGFloat(1.25), CGFloat(2.5), CGFloat(0.36))] {
            context.setShadow(
                offset: CGSize(width: 0, height: -dy),
                blur: blur,
                color: NSColor.black.withAlphaComponent(alpha).cgColor
            )
            context.addPath(path)
            context.fillPath()
        }

        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.25)
        let innerBox = box.insetBy(dx: 0.625, dy: 0.625)
        context.addPath(CGPath(roundedRect: innerBox, cornerWidth: 18.875, cornerHeight: 18.875, transform: nil))
        context.strokePath()

        // 20pt outer-diameter clockwise countdown ring centered at (19.5, 19.5) logical (16pt, 16pt).
        let center = CGPoint(x: 19.5, y: 19.5)
        context.setLineCap(.round)
        context.setLineWidth(2.1 / scale)
        let activeAlpha = min(CGFloat(1.0), progress / 0.015) * (isFrozenBySpeech ? 0.65 : 1.0)
        let trackAlpha: CGFloat = isFrozenBySpeech ? 0.21 * 0.65 : 0.21
        for (fraction, alpha) in [(CGFloat(1.0), trackAlpha), (progress, activeAlpha)] where fraction > 0 {
            context.setStrokeColor(NSColor.white.withAlphaComponent(alpha).cgColor)
            context.addArc(
                center: center,
                radius: 8.95 / scale,
                startAngle: 1.5 * .pi - 2 * .pi * fraction,
                endAngle: 1.5 * .pi,
                clockwise: false
            )
            context.strokePath()
        }

        let glyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: CGPoint(x: 42, y: 5))

        context.endTransparencyLayer()
        context.restoreGState()
    }
}

// MARK: - Pre-Allocated Non-Activating Controller

@MainActor
final class ConfirmCapsuleController {
    static let revealDurationSeconds: TimeInterval = 0.13
    static let stallWatchdogSeconds: TimeInterval = 1.25
    static let noiseReleaseCeilingSeconds: TimeInterval = 1.8
    static let activeSpeechCeilingSeconds: TimeInterval = 3.2
    static let cumulativeSpeechBudgetSeconds: TimeInterval = 3.2
    static let postUnfreezeGraceSeconds: TimeInterval = 1.0
    static let hotkeyDeadlinePaddingSeconds: TimeInterval = 6.0

    static func hotkeyDeadlineSeconds(for request: ConfirmCapsuleRequest) -> TimeInterval {
        request.countdownSeconds + hotkeyDeadlinePaddingSeconds
    }

    private final class ActiveState {
        let request: ConfirmCapsuleRequest
        let generation: UInt64
        let presentedTicks: UInt64
        let startMediaTime: TimeInterval
        var lastTickMediaTime: TimeInterval
        var remainingSeconds: TimeInterval
        let totalSeconds: TimeInterval
        let reduceMotion: Bool
        var isSpeechFrozen: Bool = false
        var speechFreezeStartedMediaTime: TimeInterval = 0
        var speechNoiseDeadlineMediaTime: TimeInterval = 0
        var speechHardCeilingMediaTime: TimeInterval = 0
        var cumulativeFreezeSeconds: TimeInterval = 0
        var usedPostUnfreezeGrace: Bool = false
        var speechActiveConfirmed: Bool = false
        var lastSpeechBeganTicks: UInt64 = 0
        let onBindHotkeys: ((Bool, @escaping () -> Void, @escaping () -> Void) -> Void)?
        let onBindHotkeysWithDeadline: ((Bool, TimeInterval, @escaping () -> Void, @escaping () -> Void) -> Void)?
        var continuation: CheckedContinuation<ConfirmCapsuleDecision, Never>?
        var didUnbindHotkeys: Bool = false

        init(
            request: ConfirmCapsuleRequest,
            generation: UInt64,
            presentedTicks: UInt64,
            nowMediaTime: TimeInterval,
            reduceMotion: Bool,
            onBindHotkeys: ((Bool, @escaping () -> Void, @escaping () -> Void) -> Void)?,
            onBindHotkeysWithDeadline: ((Bool, TimeInterval, @escaping () -> Void, @escaping () -> Void) -> Void)?
        ) {
            self.request = request
            self.generation = generation
            self.presentedTicks = presentedTicks
            self.startMediaTime = nowMediaTime
            self.lastTickMediaTime = nowMediaTime
            self.remainingSeconds = request.countdownSeconds
            self.totalSeconds = request.countdownSeconds
            self.reduceMotion = reduceMotion
            self.onBindHotkeys = onBindHotkeys
            self.onBindHotkeysWithDeadline = onBindHotkeysWithDeadline
        }
    }

    private let panel: ConfirmCapsulePanel
    private let capsuleView = ConfirmCapsuleView(frame: .zero)
    private var activeState: ActiveState?
    private var generationCounter: UInt64 = 0

    private nonisolated(unsafe) var displayLink: CADisplayLink?
    private nonisolated(unsafe) var watchdogTimer: Timer?
    private nonisolated(unsafe) var globalEventMonitor: Any?
    private nonisolated(unsafe) var localEventMonitor: Any?
    private nonisolated(unsafe) var workspaceObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var distributedObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var appObservers: [NSObjectProtocol] = []

    var windowNumber: Int { panel.windowNumber }
    var isVisible: Bool { panel.isVisible }
    var frame: CGRect { panel.frame }
    var isActive: Bool { activeState != nil }
    var activePresentedTicks: UInt64? { activeState?.presentedTicks }
    var activeVerb: String? { activeState?.request.verb }
    var activeGeneration: UInt64? { activeState?.generation }
    var activeRequestID: UUID? { activeState?.request.id }
    var isSpeechFrozen: Bool { activeState?.isSpeechFrozen ?? false }

    init() {
        let p = ConfirmCapsulePanel(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 56),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.hasShadow = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.animationBehavior = .none
        p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 2)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.sharingType = .readOnly
        p.appearance = NSAppearance(named: .darkAqua)
        p.setAccessibilityElement(false)
        p.contentView = capsuleView
        self.panel = p

        capsuleView.onConfirmClick = { [weak self] in
            guard let self, let gen = self.activeState?.generation else { return }
            self.resolveActive(expectedGeneration: gen, proceed: true, resolution: .confirmedByClick, steeringUtterance: nil)
        }
    }

    deinit {
        displayLink?.invalidate()
        displayLink = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
            globalEventMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { wsCenter.removeObserver(observer) }
        workspaceObservers.removeAll()
        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers { distCenter.removeObserver(observer) }
        distributedObservers.removeAll()
        let appCenter = NotificationCenter.default
        for observer in appObservers { appCenter.removeObserver(observer) }
        appObservers.removeAll()
    }

    /// Returns true if `screenPoint` (AppKit bottom-left screen coordinates) lies
    /// within the currently visible capsule rounded rect.
    func containsScreenPoint(_ screenPoint: NSPoint) -> Bool {
        guard panel.isVisible, activeState != nil else { return false }
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let viewPoint = capsuleView.convert(windowPoint, from: nil)
        return capsuleView.containsCapsulePoint(viewPoint)
    }

    /// Target-relative multi-screen placement that clamps inside
    /// `screenVisibleFrame.insetBy(dx: 12, dy: 12)` while keeping the visible pill
    /// clear of the `36×36` target halo (preferring `>= 72pt` clearance when room
    /// permits) and clear of `hudFrame`.
    static func layoutFrame(
        panelSize: CGSize,
        targetQuartz: CGPoint,
        hudFrame: CGRect,
        screenVisibleFrame: CGRect,
        primaryDisplayHeight: CGFloat = DisplayGeometry.primaryDisplayHeight
    ) -> CGRect {
        let baseFrame: CGRect
        if screenVisibleFrame.isNull || screenVisibleFrame.isInfinite {
            baseFrame = CGRect(x: 0, y: 0, width: 1280, height: 800)
        } else {
            baseFrame = screenVisibleFrame.standardized
        }
        let safe = (baseFrame.width > 24 && baseFrame.height > 24)
            ? baseFrame.insetBy(dx: 12, dy: 12)
            : baseFrame
        let panelW = min(max(0, panelSize.width), max(0, safe.width))
        let panelH = min(max(0, panelSize.height), max(0, safe.height))
        let pillW = max(0, panelW - ConfirmCapsuleView.paddingLeft - ConfirmCapsuleView.paddingRight)
        let pillH = max(0, panelH - ConfirmCapsuleView.paddingTop - ConfirmCapsuleView.paddingBottom)

        let targetAppKit = DisplayGeometry.quartzToCocoa(point: targetQuartz, primaryHeight: primaryDisplayHeight)
        let targetHalo36 = CGRect(x: targetAppKit.x - 18, y: targetAppKit.y - 18, width: 36, height: 36)
        let targetClear72 = CGRect(x: targetAppKit.x - 72, y: targetAppKit.y - 72, width: 144, height: 144)
        let hudExpanded = (!hudFrame.isNull && !hudFrame.isEmpty) ? hudFrame.insetBy(dx: -8, dy: -8) : .null

        func clampedPanel(pillOriginX: CGFloat, pillOriginY: CGFloat) -> CGRect {
            let rawX = pillOriginX - ConfirmCapsuleView.paddingLeft
            let rawY = pillOriginY - ConfirmCapsuleView.paddingBottom
            let maxX = max(safe.minX, safe.maxX - panelW)
            let maxY = max(safe.minY, safe.maxY - panelH)
            return CGRect(
                x: min(max(rawX.rounded(), safe.minX), maxX),
                y: min(max(rawY.rounded(), safe.minY), maxY),
                width: panelW,
                height: panelH
            )
        }

        func pillRect(for panelRect: CGRect) -> CGRect {
            CGRect(
                x: panelRect.minX + ConfirmCapsuleView.paddingLeft,
                y: panelRect.minY + ConfirmCapsuleView.paddingBottom,
                width: pillW,
                height: pillH
            )
        }

        func overlapArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
            guard !b.isNull, !b.isEmpty else { return 0 }
            let cut = a.intersection(b)
            return cut.isNull ? 0 : (cut.width * cut.height)
        }

        func distanceToTarget(_ pill: CGRect) -> CGFloat {
            let dx = max(pill.minX - targetAppKit.x, 0, targetAppKit.x - pill.maxX)
            let dy = max(pill.minY - targetAppKit.y, 0, targetAppKit.y - pill.maxY)
            return hypot(dx, dy)
        }

        let candidatePillOrigins: [CGPoint] = [
            // Generous 72pt clearance ring first (right, below, above, left, corners)
            CGPoint(x: targetAppKit.x + 74, y: targetAppKit.y - pillH * 0.5),
            CGPoint(x: targetAppKit.x - pillW * 0.5, y: targetAppKit.y - 74 - pillH),
            CGPoint(x: targetAppKit.x - pillW * 0.5, y: targetAppKit.y + 74),
            CGPoint(x: targetAppKit.x - 74 - pillW, y: targetAppKit.y - pillH * 0.5),
            CGPoint(x: targetAppKit.x + 56, y: targetAppKit.y - 56 - pillH),
            CGPoint(x: targetAppKit.x + 56, y: targetAppKit.y + 56),
            CGPoint(x: targetAppKit.x - 56 - pillW, y: targetAppKit.y - 56 - pillH),
            CGPoint(x: targetAppKit.x - 56 - pillW, y: targetAppKit.y + 56),
            // Closer fallback outside the 36x36 halo
            CGPoint(x: targetAppKit.x + 22, y: targetAppKit.y - 22 - pillH),
            CGPoint(x: targetAppKit.x + 22, y: targetAppKit.y + 22),
            CGPoint(x: targetAppKit.x - 22 - pillW, y: targetAppKit.y - 22 - pillH),
            CGPoint(x: targetAppKit.x - 22 - pillW, y: targetAppKit.y + 22),
            // Screen-edge fallbacks when target and HUD squeeze tightly
            CGPoint(x: safe.midX - pillW * 0.5, y: safe.minY + 12 + ConfirmCapsuleView.paddingBottom),
            CGPoint(x: safe.maxX - panelW + ConfirmCapsuleView.paddingLeft, y: safe.maxY - panelH + ConfirmCapsuleView.paddingBottom),
            CGPoint(x: safe.minX + ConfirmCapsuleView.paddingLeft, y: safe.maxY - panelH + ConfirmCapsuleView.paddingBottom),
            CGPoint(x: safe.maxX - panelW + ConfirmCapsuleView.paddingLeft, y: safe.minY + 12 + ConfirmCapsuleView.paddingBottom),
            CGPoint(x: safe.minX + ConfirmCapsuleView.paddingLeft, y: safe.minY + 12 + ConfirmCapsuleView.paddingBottom)
        ]

        let candidates = candidatePillOrigins.map { clampedPanel(pillOriginX: $0.x, pillOriginY: $0.y) }

        let ideal = candidates.filter { rect in
            let pill = pillRect(for: rect)
            return overlapArea(pill, targetClear72) == 0 && overlapArea(pill, hudExpanded) == 0
        }
        if let best = ideal.min(by: { distanceToTarget(pillRect(for: $0)) < distanceToTarget(pillRect(for: $1)) }) {
            return best
        }

        let clearHaloAndHUD = candidates.filter { rect in
            let pill = pillRect(for: rect)
            return overlapArea(pill, targetHalo36) == 0 && overlapArea(pill, hudExpanded) == 0
        }
        if let best = clearHaloAndHUD.max(by: { distanceToTarget(pillRect(for: $0)) < distanceToTarget(pillRect(for: $1)) }) {
            return best
        }

        let clearHalo = candidates.filter { overlapArea(pillRect(for: $0), targetHalo36) == 0 }
        if let best = clearHalo.min(by: { overlapArea(pillRect(for: $0), hudExpanded) < overlapArea(pillRect(for: $1), hudExpanded) }) {
            return best
        }

        return candidates.min { lhs, rhs in
            let lh = overlapArea(pillRect(for: lhs), targetHalo36)
            let rh = overlapArea(pillRect(for: rhs), targetHalo36)
            if lh != rh { return lh < rh }
            return overlapArea(pillRect(for: lhs), hudExpanded) < overlapArea(pillRect(for: rhs), hudExpanded)
        } ?? clampedPanel(pillOriginX: safe.midX - pillW * 0.5, pillOriginY: safe.midY - pillH * 0.5)
    }

    // MARK: - Present & Atomic Single-Use Lifecycle

    func present(
        _ request: ConfirmCapsuleRequest,
        hudFrame: CGRect,
        onBindHotkeys: ((Bool, @escaping () -> Void, @escaping () -> Void) -> Void)? = nil,
        onBindHotkeysWithDeadline: ((Bool, TimeInterval, @escaping () -> Void, @escaping () -> Void) -> Void)? = nil
    ) async -> ConfirmCapsuleDecision {
        // Fast-exit pre-cancelled tasks before touching any panel, observer, or hotkey state.
        if Task.isCancelled {
            return ConfirmCapsuleDecision(
                requestID: request.id,
                generation: request.generation,
                proceed: false,
                resolution: .abortedGenerationStale,
                steeringUtterance: nil,
                decidedAtTicks: DispatchTime.now().uptimeNanoseconds
            )
        }

        // Supersede any existing capsule before starting a new request.
        if let previous = activeState {
            resolveActive(
                expectedGeneration: previous.generation,
                proceed: false,
                resolution: .abortedGenerationStale,
                steeringUtterance: nil
            )
        }

        generationCounter &+= 1
        let gen = generationCounter
        let nowMedia = CACurrentMediaTime()
        let presentedTicks = DispatchTime.now().uptimeNanoseconds
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        let state = ActiveState(
            request: request,
            generation: gen,
            presentedTicks: presentedTicks,
            nowMediaTime: nowMedia,
            reduceMotion: reduceMotion,
            onBindHotkeys: onBindHotkeys,
            onBindHotkeysWithDeadline: onBindHotkeysWithDeadline
        )
        activeState = state

        let size = capsuleView.configure(verb: request.verb, generation: gen)
        let screenVisible = visibleFrame(forQuartzPoint: request.targetQuartz)
        let panelFrame = Self.layoutFrame(
            panelSize: size,
            targetQuartz: request.targetQuartz,
            hudFrame: hudFrame,
            screenVisibleFrame: screenVisible
        )
        panel.sharingType = request.isEphemeralSurface ? .none : .readOnly
        panel.setFrame(panelFrame, display: true)
        capsuleView.updateVisualState(
            progress: 1.0,
            reveal: reduceMotion ? 1.0 : 0.0,
            isFrozen: false
        )

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ConfirmCapsuleDecision, Never>) in
                // Guard against immediate task cancellation before continuation installed.
                guard let current = self.activeState, current.generation == gen else {
                    continuation.resume(
                        returning: ConfirmCapsuleDecision(
                            requestID: request.id,
                            generation: request.generation,
                            proceed: false,
                            resolution: .abortedGenerationStale
                        )
                    )
                    return
                }
                current.continuation = continuation
                self.installObservers(forGeneration: gen)
                self.panel.orderFrontRegardless()
                self.startFrameLoop(forGeneration: gen)
                let onTab: () -> Void = { [weak self] in
                    self?.resolveActive(
                        expectedGeneration: gen,
                        proceed: true,
                        resolution: .confirmedByTab,
                        steeringUtterance: nil
                    )
                }
                let onEscape: () -> Void = { [weak self] in
                    self?.resolveActive(
                        expectedGeneration: gen,
                        proceed: false,
                        resolution: .cancelledByEscape,
                        steeringUtterance: nil
                    )
                }
                if let bindWithDeadline = current.onBindHotkeysWithDeadline {
                    bindWithDeadline(true, Self.hotkeyDeadlineSeconds(for: request), onTab, onEscape)
                } else {
                    current.onBindHotkeys?(true, onTab, onEscape)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveActive(
                    expectedGeneration: gen,
                    proceed: false,
                    resolution: .abortedGenerationStale,
                    steeringUtterance: nil
                )
            }
        }
    }

    // MARK: - Dual-Ceiling Speech Freeze State Machine

    func notifySpeechBegan(atTicks: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        guard let state = activeState else { return }
        state.lastSpeechBeganTicks = atTicks
        let nowMedia = CACurrentMediaTime()
        if !state.isSpeechFrozen {
            let remainingBudget = Self.cumulativeSpeechBudgetSeconds - state.cumulativeFreezeSeconds
            guard remainingBudget > 0 else { return }
            state.isSpeechFrozen = true
            state.speechFreezeStartedMediaTime = nowMedia
            state.speechNoiseDeadlineMediaTime = nowMedia + min(Self.noiseReleaseCeilingSeconds, remainingBudget)
            state.speechHardCeilingMediaTime = nowMedia + remainingBudget
            state.speechActiveConfirmed = false
            let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
            let reveal = currentReveal(for: state, nowMedia: nowMedia)
            capsuleView.updateVisualState(progress: progress, reveal: reveal, isFrozen: true)
        }
    }

    func notifySpeechActivityUpdate(isSpeechOpen: Bool, hasPartialOrAwaitingTranscript: Bool) {
        guard let state = activeState, state.isSpeechFrozen else { return }
        let nowMedia = CACurrentMediaTime()
        if nowMedia >= state.speechHardCeilingMediaTime {
            unfreezeSpeech(state: state, nowMedia: nowMedia)
            return
        }
        if hasPartialOrAwaitingTranscript {
            state.speechActiveConfirmed = true
            let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
            let reveal = currentReveal(for: state, nowMedia: nowMedia)
            capsuleView.updateVisualState(progress: progress, reveal: reveal, isFrozen: true)
        } else if isSpeechOpen {
            // Raw sustained VAD without partial/awaiting transcript stays on the 1.8s noise ceiling.
            if nowMedia >= state.speechNoiseDeadlineMediaTime && !state.speechActiveConfirmed {
                unfreezeSpeech(state: state, nowMedia: nowMedia)
                return
            }
            let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
            let reveal = currentReveal(for: state, nowMedia: nowMedia)
            capsuleView.updateVisualState(progress: progress, reveal: reveal, isFrozen: true)
        } else {
            unfreezeSpeech(state: state, nowMedia: nowMedia)
        }
    }

    private func unfreezeSpeech(state: ActiveState, nowMedia: TimeInterval) {
        let frozenDelta = max(0.0, nowMedia - state.speechFreezeStartedMediaTime)
        state.cumulativeFreezeSeconds = min(
            Self.cumulativeSpeechBudgetSeconds,
            state.cumulativeFreezeSeconds + frozenDelta
        )
        state.isSpeechFrozen = false
        state.speechActiveConfirmed = false
        // Apply post-unfreeze grace floor at most once per capsule so repeated noise blips cannot stall forever.
        if !state.usedPostUnfreezeGrace {
            state.usedPostUnfreezeGrace = true
            state.remainingSeconds = max(state.remainingSeconds, Self.postUnfreezeGraceSeconds)
        }
        state.lastTickMediaTime = nowMedia
        let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
        let reveal = currentReveal(for: state, nowMedia: nowMedia)
        capsuleView.updateVisualState(progress: progress, reveal: reveal, isFrozen: false)
    }

    // MARK: - Synchronous External Resolution Entrypoints

    @discardableResult
    func resolveFromVoice(decision: ConfirmCapsuleVoiceAction) -> Bool {
        guard let gen = activeState?.generation else { return false }
        switch decision {
        case .confirm:
            return resolveActive(expectedGeneration: gen, proceed: true, resolution: .confirmedByVoice, steeringUtterance: nil)
        case .cancel:
            return resolveActive(expectedGeneration: gen, proceed: false, resolution: .cancelledByVoice, steeringUtterance: nil)
        case .steer(let utterance):
            return resolveActive(expectedGeneration: gen, proceed: false, resolution: .cancelledBySteering, steeringUtterance: utterance)
        case .ignore:
            return false
        }
    }

    @discardableResult
    func cancelForSystemEvent() -> Bool {
        guard let gen = activeState?.generation else { return false }
        return resolveActive(expectedGeneration: gen, proceed: false, resolution: .cancelledBySystemEvent, steeringUtterance: nil)
    }

    @discardableResult
    func cancelForSteering(_ utterance: String) -> Bool {
        guard let gen = activeState?.generation else { return false }
        return resolveActive(expectedGeneration: gen, proceed: false, resolution: .cancelledBySteering, steeringUtterance: utterance)
    }

    @discardableResult
    func abortForSurfaceChanged() -> Bool {
        guard let gen = activeState?.generation else { return false }
        return resolveActive(expectedGeneration: gen, proceed: false, resolution: .abortedSurfaceChanged, steeringUtterance: nil)
    }

    @discardableResult
    func abortForGenerationStale() -> Bool {
        guard let gen = activeState?.generation else { return false }
        return resolveActive(expectedGeneration: gen, proceed: false, resolution: .abortedGenerationStale, steeringUtterance: nil)
    }

    // MARK: - Atomic Resolution & 1-Frame Teardown

    @discardableResult
    private func resolveActive(
        expectedGeneration: UInt64,
        proceed: Bool,
        resolution: ConfirmCapsuleResolution,
        steeringUtterance: String?
    ) -> Bool {
        guard let state = activeState, state.generation == expectedGeneration else { return false }
        activeState = nil
        generationCounter &+= 1

        if !state.didUnbindHotkeys {
            state.didUnbindHotkeys = true
            if let bindWithDeadline = state.onBindHotkeysWithDeadline {
                bindWithDeadline(false, 0, {}, {})
            } else {
                state.onBindHotkeys?(false, {}, {})
            }
        }
        stopFrameLoop()
        removeObservers()
        panel.orderOut(nil)

        let decision = ConfirmCapsuleDecision(
            requestID: state.request.id,
            generation: state.request.generation,
            proceed: proceed,
            resolution: resolution,
            steeringUtterance: steeringUtterance,
            decidedAtTicks: DispatchTime.now().uptimeNanoseconds
        )
        let continuation = state.continuation
        state.continuation = nil
        continuation?.resume(returning: decision)
        return true
    }

    // MARK: - Frame Loop & Stall Watchdog

    private func startFrameLoop(forGeneration gen: UInt64) {
        stopFrameLoop()
        let link = capsuleView.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link

        let timer = Timer(timeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.advanceClock(expectedGeneration: gen, fromDisplayLink: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func stopFrameLoop() {
        displayLink?.invalidate()
        displayLink = nil
        watchdogTimer?.invalidate()
        watchdogTimer = nil
    }

    @objc private func handleDisplayLink(_ sender: CADisplayLink) {
        guard let gen = activeState?.generation else {
            sender.invalidate()
            return
        }
        advanceClock(expectedGeneration: gen, fromDisplayLink: true)
    }

    private func advanceClock(expectedGeneration: UInt64, fromDisplayLink: Bool) {
        guard let state = activeState, state.generation == expectedGeneration else { return }
        let nowMedia = CACurrentMediaTime()
        let dt = nowMedia - state.lastTickMediaTime
        if dt > Self.stallWatchdogSeconds {
            resolveActive(
                expectedGeneration: expectedGeneration,
                proceed: false,
                resolution: .abortedStallWatchdog,
                steeringUtterance: nil
            )
            return
        }
        // Only display link drives sub-frame countdown smoothness unless fallback timer needs to catch up.
        if !fromDisplayLink && dt < 0.08 {
            return
        }
        state.lastTickMediaTime = nowMedia

        if state.isSpeechFrozen {
            let ceiling = state.speechActiveConfirmed ? state.speechHardCeilingMediaTime : state.speechNoiseDeadlineMediaTime
            if nowMedia >= state.speechHardCeilingMediaTime || nowMedia >= ceiling {
                unfreezeSpeech(state: state, nowMedia: nowMedia)
            } else {
                let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
                capsuleView.updateVisualState(
                    progress: progress,
                    reveal: currentReveal(for: state, nowMedia: nowMedia),
                    isFrozen: true
                )
            }
            return
        }

        state.remainingSeconds -= max(0.0, dt)
        if state.remainingSeconds <= 0 {
            resolveActive(
                expectedGeneration: expectedGeneration,
                proceed: true,
                resolution: .confirmedByTimer,
                steeringUtterance: nil
            )
            return
        }

        let progress = state.totalSeconds > 0 ? max(0.0, min(1.0, state.remainingSeconds / state.totalSeconds)) : 0.0
        capsuleView.updateVisualState(
            progress: progress,
            reveal: currentReveal(for: state, nowMedia: nowMedia),
            isFrozen: false
        )
    }

    private func currentReveal(for state: ActiveState, nowMedia: TimeInterval) -> Double {
        if state.reduceMotion { return 1.0 }
        let u = max(0.0, min(1.0, (nowMedia - state.startMediaTime) / Self.revealDurationSeconds))
        return 1.0 - pow(1.0 - u, 3.0)
    }

    // MARK: - Observers (Outside Click / Scroll / System Events)

    private func installObservers(forGeneration gen: UInt64) {
        removeObservers()

        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        globalEventMonitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            let isScroll = event.type == .scrollWheel
            let scrollDelta = isScroll ? (abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX)) : 0
            let scrollThreshold: CGFloat = isScroll ? (event.hasPreciseScrollingDeltas ? 6.0 : 1.0) : 0
            MainActor.assumeIsolated {
                guard let self else { return }
                if isScroll {
                    guard scrollDelta >= scrollThreshold else { return }
                }
                self.resolveActive(
                    expectedGeneration: gen,
                    proceed: false,
                    resolution: .cancelledByClickOutside,
                    steeringUtterance: nil
                )
            }
        }

        localEventMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            let isScroll = event.type == .scrollWheel
            let scrollDelta = isScroll ? (abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX)) : 0
            let scrollThreshold: CGFloat = isScroll ? (event.hasPreciseScrollingDeltas ? 6.0 : 1.0) : 0
            let eventWindowNumber = event.windowNumber
            let locationInWindow = event.locationInWindow
            MainActor.assumeIsolated {
                guard let self, self.activeState?.generation == gen else { return }
                if isScroll {
                    guard scrollDelta >= scrollThreshold else { return }
                    self.resolveActive(
                        expectedGeneration: gen,
                        proceed: false,
                        resolution: .cancelledByClickOutside,
                        steeringUtterance: nil
                    )
                    return
                }
                if eventWindowNumber == self.panel.windowNumber {
                    let viewPoint = self.capsuleView.convert(locationInWindow, from: nil)
                    if self.capsuleView.containsCapsulePoint(viewPoint) {
                        return
                    }
                }
                self.resolveActive(
                    expectedGeneration: gen,
                    proceed: false,
                    resolution: .cancelledByClickOutside,
                    steeringUtterance: nil
                )
            }
            return event
        }

        let cancelOnSystemEvent: @Sendable (Notification) -> Void = { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    _ = self?.resolveActive(
                        expectedGeneration: gen,
                        proceed: false,
                        resolution: .cancelledBySystemEvent,
                        steeringUtterance: nil
                    )
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.resolveActive(
                        expectedGeneration: gen,
                        proceed: false,
                        resolution: .cancelledBySystemEvent,
                        steeringUtterance: nil
                    )
                }
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter
        let wsNames: [Notification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ]
        workspaceObservers = wsNames.map {
            wsCenter.addObserver(forName: $0, object: nil, queue: .main, using: cancelOnSystemEvent)
        }

        let distCenter = DistributedNotificationCenter.default()
        distributedObservers = [
            distCenter.addObserver(
                forName: Notification.Name("com.apple.screenIsLocked"),
                object: nil,
                queue: .main,
                using: cancelOnSystemEvent
            ),
            distCenter.addObserver(
                forName: Notification.Name("com.apple.screensaver.didstart"),
                object: nil,
                queue: .main,
                using: cancelOnSystemEvent
            )
        ]

        appObservers = [
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main,
                using: cancelOnSystemEvent
            )
        ]
    }

    private func removeObservers() {
        if let monitor = globalEventMonitor {
            NSEvent.removeMonitor(monitor)
            globalEventMonitor = nil
        }
        if let monitor = localEventMonitor {
            NSEvent.removeMonitor(monitor)
            localEventMonitor = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers { wsCenter.removeObserver(observer) }
        workspaceObservers.removeAll()

        let distCenter = DistributedNotificationCenter.default()
        for observer in distributedObservers { distCenter.removeObserver(observer) }
        distributedObservers.removeAll()

        let appCenter = NotificationCenter.default
        for observer in appObservers { appCenter.removeObserver(observer) }
        appObservers.removeAll()
    }

    // MARK: - Display Resolution Helper

    private func visibleFrame(forQuartzPoint point: CGPoint) -> CGRect {
        if let display = DisplayGeometry.display(containingQuartzPoint: point) {
            return display.visibleCocoaFrame
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
    }
}
