import Foundation
import CoreGraphics

typealias VisualLine = VisualSearch.Line
typealias OCRLine = VisualSearch.Line

/// Per-frame, best-effort local geometry. The operator supplies the label and
/// coordinates together. No secondary model request or wait for OCR is allowed.
@MainActor
final class ClickAlignment {
    private(set) var lines: [VisualSearch.Line]?
    private var scan: Task<Void, Never>?
    var onLinesReady: (@Sendable ([VisualLine]) -> Void)?

    /// Synchronous, non-blocking read of already-finished OCR lines; returns `nil` if
    /// OCR is still running, was cancelled, or returned no lines.
    var completedLines: [VisualLine]? {
        guard let lines, !lines.isEmpty else { return nil }
        return lines
    }

    init(frame: Observation, onLinesReady: (@Sendable ([VisualLine]) -> Void)? = nil) {
        self.onLinesReady = onLinesReady
        let region = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !frame.limitedSharing, !frame.ax.secure, !region.isEmpty else { return }
        scan = Task { @MainActor [weak self] in
            let result = await VisualSearch.lines(in: frame, region: region, timeout: 1200)
            guard !Task.isCancelled, let self else { return }
            self.lines = result
            if !result.isEmpty {
                self.onLinesReady?(result)
            }
        }
    }

    func stop() {
        scan?.cancel()
        scan = nil
        onLinesReady = nil
    }

    enum Result: Equatable {
        case original, corrected(Action), ambiguous
    }

    static func resolve(_ action: Action, label: String?, in frame: Observation,
                        lines: [VisualSearch.Line]?) -> Result {
        guard action.isVisualTap, !frame.ax.secure, !frame.limitedSharing,
              let label, !label.trimmed.isEmpty, let point = action.point?.global(in: frame.bounds)
        else { return .original }
        let viewport = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard viewport.contains(point) else { return .original }
        let controls = frame.ax.items.filter { !$0.windowControl && ($0.canPress || $0.isEditableInput) }
        if controls.contains(where: { $0.frame.contains(point) && ($0.isEditableInput || $0.frame.height <= viewport.height / 4) }) {
            return .original
        }
        // Compare visible labels, never interpret the user's words locally.
        func key(_ value: String) -> String {
            value.precomposedStringWithCanonicalMapping.lowercased()
                .filter { !$0.isWhitespace }.trimmingCharacters(in: .symbols)
        }
        let wanted = key(label)
        guard !wanted.isEmpty else { return .original }
        func nearby(_ rect: CGRect) -> Bool {
            viewport.contains(rect.center) && rect.height <= viewport.height / 4 &&
            abs(rect.midX - point.x) <= viewport.width / 6 && abs(rect.midY - point.y) <= viewport.height / 6
        }
        let native = controls.filter { nearby($0.frame) && key($0.label) == wanted }.map(\.frame)
        // Vision scores a whole line, including icons and punctuation. For a
        // longer exact match there is more evidence than for a short label.
        let threshold: Float = wanted.count >= 4 ? 0.3 : 0.5
        let detected = lines ?? []
        let matches = native.isEmpty ? detected.filter {
            $0.confidence >= threshold && nearby($0.rect) && key($0.value) == wanted &&
                VisualSearch.verifyCachedLinePatch($0, in: frame)
        }.map(\.rect) : native
        if matches.contains(where: { $0.insetBy(dx: -3, dy: -3).contains(point) }) { return .original }
        let rect: CGRect
        if matches.count == 1 {
            rect = matches[0]
        } else if matches.count > 1 {
            let ranked = matches
                .map { (rect: $0, dist: hypot($0.midX - point.x, $0.midY - point.y)) }
                .sorted { $0.dist < $1.dist }
            guard let best = ranked.first, ranked.count >= 2 else { return .original }
            let second = ranked[1]
            // Snap to nearest match only when unambiguously close to model's point;
            // otherwise trust the 1568px VLM coordinates (.original) instead of aborting via .ambiguous.
            guard best.dist <= 24.0, (second.dist - best.dist) >= 12.0 else {
                return .original
            }
            rect = best.rect
        } else {
            return .original
        }
        let unit = UnitPoint(rect.center, in: frame.bounds)
        let final = unit.global(in: frame.bounds)
        guard rect.contains(final), viewport.contains(final),
              !frame.ax.items.contains(where: { $0.windowControl && $0.frame.contains(final) }) else { return .original }
        var corrected = action
        corrected.x = unit.x
        corrected.y = unit.y
        return .corrected(corrected)
    }

    static func sameTarget(_ before: Observation, _ after: Observation, action: Action) -> Bool {
        guard before.pid == after.pid, before.windowID == after.windowID, before.bundle == after.bundle,
              before.ax.windowTitle == after.ax.windowTitle,
              before.effectiveWindowBounds.close(to: after.effectiveWindowBounds, tolerance: 1),
              let point = action.point?.global(in: before.bounds) else { return false }
        return before.stableControlPoint(point, comparedTo: after)
    }
}

struct DropdownOptionSnapResult: Equatable, Sendable {
    let action: Action
    let originalPoint: CGPoint
    let snappedPoint: CGPoint
    let label: String
    let dx: CGFloat
    let dy: CGFloat
}

/// Zero-wait left-padding snap for open dropdown options using already-completed OCR lines.
enum DropdownOptionSnap {
    private static let modalActionTokens: Set<String> = [
        "取消", "确定", "确认", "提交", "发送", "删除", "关闭", "保存", "创建",
        "发布", "支付", "付款", "结账", "结算", "下单", "批准", "清空", "移除", "转账", "退款",
        "cancel", "confirm", "submit", "send", "delete", "close", "save", "create",
        "publish", "pay", "checkout", "approve", "remove", "refund"
    ]

    private static let cjkCompoundPrefixes: [String] = [
        "立即", "马上", "确认", "确定", "保存并", "提交并", "确认并", "确定并"
    ]

    private static let cjkCompoundVerbs: Set<String> = [
        "提交", "发送", "删除", "关闭", "保存", "创建", "发布", "支付", "付款",
        "购买", "下单", "转账", "退款", "批准", "继续", "退出", "修改", "更改",
        "取消", "清空", "移除"
    ]

    private static let cjkExplicitCompounds: Set<String> = [
        "保存修改", "保存更改", "保存设置", "保存关闭", "提交订单", "提交表单",
        "提交申请", "提交审核", "发送邮件", "发送消息", "创建账号", "取消订单", "关闭窗口"
    ]

    private static let enCompoundLeadWords: Set<String> = [
        "confirm", "submit", "send", "delete", "save", "create",
        "publish", "pay", "cancel", "close", "approve", "remove"
    ]

    private static let enCompoundComplements: Set<String> = [
        "now", "changes", "all", "order", "payment", "account",
        "form", "permanently", "forever", "and", "&"
    ]

    private static func stripTrailingShortcutSuffix(_ s: String) -> String {
        let pairs: [(open: Character, close: Character)] = [
            ("(", ")"), ("（", "）"), ("[", "]"), ("【", "】")
        ]
        var current = s.trimmed
        while let last = current.last,
              let pair = pairs.first(where: { $0.close == last }),
              let openIdx = current.lastIndex(of: pair.open),
              openIdx > current.startIndex {
            let innerLen = current.distance(from: openIdx, to: current.endIndex)
            guard innerLen <= 18 else { break }
            current = String(current[..<openIdx]).trimmed
        }
        return current
    }

    static func matchesModalActionToken(_ raw: String) -> Bool {
        let stripped = String(raw.unicodeScalars.filter { scalar in
            !scalar.properties.isDefaultIgnorableCodePoint && scalar.properties.generalCategory != .format
        })
        let halfwidth = (stripped.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? stripped).lowercased()
        let withoutShortcut = stripTrailingShortcutSuffix(halfwidth)
        let trimSet = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters).union(.symbols)
        let trimmed = withoutShortcut.trimmingCharacters(in: trimSet)
        let collapsed = trimmed.filter { !$0.isWhitespace }
        guard !collapsed.isEmpty else { return false }

        if modalActionTokens.contains(collapsed) {
            return true
        }
        if collapsed.count <= 12 {
            if cjkExplicitCompounds.contains(collapsed) {
                return true
            }
            for prefix in cjkCompoundPrefixes where collapsed.hasPrefix(prefix) {
                let rest = String(collapsed.dropFirst(prefix.count))
                if cjkCompoundVerbs.contains(rest) {
                    return true
                }
            }
        }
        let words = withoutShortcut
            .split(whereSeparator: \.isWhitespace)
            .map { tok -> String in
                let s = String(tok)
                if s == "&" { return s }
                return s.trimmingCharacters(in: trimSet)
            }
            .filter { !$0.isEmpty }
        if (2...4).contains(words.count) {
            if words == ["move", "to", "trash"] {
                return true
            }
            if let first = words.first, enCompoundLeadWords.contains(first) {
                let tail = words.dropFirst()
                if tail.contains(where: { enCompoundLeadWords.contains($0) || enCompoundComplements.contains($0) }) {
                    return true
                }
            }
        }
        return false
    }

    static func snapLeftPaddingIfEligible(
        _ action: Action,
        in frame: Observation,
        completedLines: [OCRLine]?,
        skipReason: inout String?
    ) -> DropdownOptionSnapResult? {
        skipReason = nil
        guard action.kind == .click,
              action.id == nil,
              (action.count ?? 1) == 1,
              action.button == nil || action.button == "left",
              !frame.ax.secure,
              !frame.effectiveLimitedSharing,
              frame.ax.focusedRole == "AXComboBox",
              let fRect = frame.ax.focusedFrame,
              fRect.origin.x.isFinite, fRect.origin.y.isFinite,
              fRect.size.width.isFinite, fRect.size.height.isFinite,
              !fRect.isNull, !fRect.isEmpty,
              fRect.width >= 16, fRect.height >= 10, fRect.height <= 88,
              let pt = try? action.target(in: frame),
              pt.x.isFinite, pt.y.isFinite,
              frame.bounds.contains(pt),
              !fRect.insetBy(dx: -2, dy: -2).contains(pt) else {
            return nil
        }

        let inDownBand = pt.y >= fRect.maxY - 4 && pt.y <= fRect.maxY + 260
        let inUpBand = pt.y >= fRect.minY - 260 && pt.y <= fRect.minY + 4
        let leftSlack: CGFloat = fRect.width < 120.0 ? 180.0 : 96.0
        let inHorizontalBand = pt.x >= fRect.minX - leftSlack
            && pt.x <= max(fRect.maxX + 120.0, fRect.minX + 360.0)
        guard (inDownBand || inUpBand) && inHorizontalBand else {
            skipReason = "out_of_drop_band"
            return nil
        }
        guard let completedLines, !completedLines.isEmpty else {
            skipReason = "no_ocr_lines"
            return nil
        }

        let rowLines = completedLines.filter { line in
            let r = line.rect
            return line.confidence >= 0.4 &&
                r.width >= 4 && r.height >= 10 && r.height <= 44 &&
                r.minX.isFinite && r.minY.isFinite && r.width.isFinite && r.height.isFinite &&
                r.minX >= frame.bounds.minX && r.maxX <= frame.bounds.maxX &&
                r.minY >= frame.bounds.minY && r.maxY <= frame.bounds.maxY &&
                !line.value.trimmed.isEmpty &&
                abs(r.midY - pt.y) <= max(14.0, 0.75 * r.height)
        }
        if rowLines.contains(where: {
            $0.rect.width >= 6 && !$0.value.trimmed.isEmpty && $0.rect.insetBy(dx: -2, dy: -2).contains(pt)
        }) {
            skipReason = "already_on_text"
            return nil
        }

        let geometricCandidates = rowLines.compactMap { line -> (line: OCRLine, dx: CGFloat)? in
            let r = line.rect
            guard !r.insetBy(dx: -2, dy: -2).contains(pt) else { return nil }
            let dx = r.minX - pt.x
            guard dx > 0 && dx <= 60.0 else { return nil }
            return (line, dx)
        }
        guard !geometricCandidates.isEmpty else {
            skipReason = "no_candidate"
            return nil
        }

        let candidates = geometricCandidates.filter {
            VisualSearch.verifyCachedLinePatch($0.line, in: frame)
        }.sorted { lhs, rhs in
            if abs(lhs.dx - rhs.dx) > 0.5 { return lhs.dx < rhs.dx }
            return abs(lhs.line.rect.midY - pt.y) < abs(rhs.line.rect.midY - pt.y)
        }

        guard let nearest = candidates.first else {
            skipReason = "stale_ocr_line"
            return nil
        }
        if candidates.count >= 2 && (candidates[1].dx - nearest.dx) < 16.0 {
            skipReason = "ambiguous_row"
            return nil
        }
        if matchesModalActionToken(nearest.line.value) ||
           DestructiveGuard.isItemDeleteAction(action, focusedRole: frame.ax.focusedRole, targetLabel: nearest.line.value) {
            skipReason = "modal_action_token"
            return nil
        }

        let r = nearest.line.rect
        let rawX = min(r.minX + min(18.0, 0.35 * r.width), r.midX)
        let clampedPt = CGPoint(
            x: min(frame.bounds.maxX, max(frame.bounds.minX, min(r.maxX, max(r.minX, rawX)))),
            y: min(frame.bounds.maxY, max(frame.bounds.minY, min(r.maxY, max(r.minY, r.midY))))
        )
        let unit = UnitPoint(clampedPt, in: frame.bounds)
        let snappedPt = unit.global(in: frame.bounds)
        guard frame.bounds.contains(snappedPt),
              r.insetBy(dx: -2, dy: -2).contains(snappedPt),
              !frame.ax.items.contains(where: {
                  ($0.windowControl || $0.isSecureTextField || $0.isProtectedInput) &&
                  ($0.frame.contains(snappedPt) || $0.frame.contains(pt))
              }) else {
            skipReason = "invalid_snap_target"
            return nil
        }

        var corrected = action
        corrected.x = unit.x
        corrected.y = unit.y
        return DropdownOptionSnapResult(
            action: corrected,
            originalPoint: pt,
            snappedPoint: snappedPt,
            label: nearest.line.value.trimmed,
            dx: snappedPt.x - pt.x,
            dy: snappedPt.y - pt.y
        )
    }
}
