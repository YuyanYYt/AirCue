import Foundation
import CoreGraphics
import Carbon

extension Observation {
    /// Returns the active scroll pane or window content band for regional feedback verification.
    func viewport(in region: ClickRequest.SpatialRegion = .any, at point: CGPoint? = nil) -> CGRect {
        let window = effectiveWindowBounds.intersection(bounds)
        let visible = (window.isNull || window.isEmpty) ? bounds : window
        let band = region.subrect(of: visible)
        let panes = ax.scrollAreas.map { $0.intersection(visible) }.filter { pane in
            !pane.isNull && !pane.isEmpty && band.contains(pane.center) && (point.map(pane.contains) ?? true)
        }
        let ranked = panes.sorted { $0.width * $0.height > $1.width * $1.height }
        return (point == nil ? ranked.first : ranked.last) ?? band
    }
}

/// Three-tier execution outcome separating dispatch-only no-ops, local control/popover
/// mutations, and genuine substantive workspace progress.
enum ProgressTier: String, Equatable, Sendable {
    case dispatchedOnly
    case controlOnly
    case substantive
}

/// Pure, zero-heap-allocation (`< 0.05ms`) spatial classifier on `Picture.sample` (`320x200`)
/// distinguishing compact tool/color popovers adjacent to a click from broad workspace progress.
enum PopoverSpatialMask {
    static let gridCols = 20
    static let gridRows = 10
    static let cellWidth = Picture.sampleWidth / gridCols   // 16
    static let cellHeight = Picture.sampleHeight / gridRows // 20
    static let cellPixels = cellWidth * cellHeight          // 320

    /// Returns `true` iff pixel changes between `before` and `after` (`320x200` luma samples)
    /// are localized within a compact popover rectangle (`width <= 38%`, `height <= 45%`,
    /// `0.015 <= globalChange < 0.35`) adjacent (within `0.05` normalized margin) to at least
    /// one point in `anchorPointsNorm`, while `>= 80%` of the screen outside the box has
    /// pixel change rate `< 0.004`.
    static func isCompactPopoverChange(
        before: [UInt8],
        after: [UInt8],
        anchorPointsNorm: [CGPoint]
    ) -> Bool {
        let width = Picture.sampleWidth
        let height = Picture.sampleHeight
        let expectedCount = width * height
        guard before.count == expectedCount,
              after.count == expectedCount,
              !anchorPointsNorm.isEmpty else {
            return false
        }

        let globalChange = Core.change(before, after)
        guard globalChange >= 0.015, globalChange < 0.35 else {
            return false
        }

        let cols = gridCols
        let rows = gridRows
        let cw = cellWidth
        let ch = cellHeight
        let cellTotal = cellPixels
        // Threshold: >= 4% of 320 pixels -> >= 12.8 -> >= 13 pixels
        let changedCellPixelFloor = (cellTotal * 4 + 99) / 100

        return withUnsafeTemporaryAllocation(of: UInt16.self, capacity: cols * rows) { cellCounts in
            var minCol = cols
            var maxCol = -1
            var minRow = rows
            var maxRow = -1
            var pxMinX = width
            var pxMaxX = -1
            var pxMinY = height
            var pxMaxY = -1
            var changedCells = 0

            before.withUnsafeBufferPointer { a in
                after.withUnsafeBufferPointer { b in
                    for row in 0..<rows {
                        let yStart = row * ch
                        let yEnd = yStart + ch
                        for col in 0..<cols {
                            let xStart = col * cw
                            let xEnd = xStart + cw
                            var changed = 0
                            var cMinX = xEnd
                            var cMaxX = -1
                            var cMinY = yEnd
                            var cMaxY = -1
                            for y in yStart..<yEnd {
                                let rowOffset = y * width
                                for x in xStart..<xEnd {
                                    let idx = rowOffset + x
                                    if abs(Int(a[idx]) - Int(b[idx])) > 20 {
                                        changed += 1
                                        if x < cMinX { cMinX = x }
                                        if x > cMaxX { cMaxX = x }
                                        if y < cMinY { cMinY = y }
                                        if y > cMaxY { cMaxY = y }
                                    }
                                }
                            }
                            cellCounts[row * cols + col] = UInt16(changed)
                            if changed >= changedCellPixelFloor {
                                changedCells += 1
                                if col < minCol { minCol = col }
                                if col > maxCol { maxCol = col }
                                if row < minRow { minRow = row }
                                if row > maxRow { maxRow = row }
                                if cMinX < pxMinX { pxMinX = cMinX }
                                if cMaxX > pxMaxX { pxMaxX = cMaxX }
                                if cMinY < pxMinY { pxMinY = cMinY }
                                if cMaxY > pxMaxY { pxMaxY = cMaxY }
                            }
                        }
                    }
                }
            }

            guard changedCells > 0, maxCol >= minCol, maxRow >= minRow,
                  pxMaxX >= pxMinX, pxMaxY >= pxMinY else {
                return false
            }

            let bboxPxWidth = pxMaxX - pxMinX + 1
            let bboxPxHeight = pxMaxY - pxMinY + 1
            let widthFrac = Double(bboxPxWidth) / Double(width)
            let heightFrac = Double(bboxPxHeight) / Double(height)
            guard widthFrac <= 0.38, heightFrac <= 0.45 else {
                return false
            }

            let outsidePxAreaFrac = Double(expectedCount - bboxPxWidth * bboxPxHeight) / Double(expectedCount)
            guard outsidePxAreaFrac >= 0.80 else {
                return false
            }

            // Require at least one anchor point within normalized 0.05 margin (~48pt) of the changed bbox.
            let boxMinX = CGFloat(pxMinX) / CGFloat(width)
            let boxMaxX = CGFloat(pxMaxX + 1) / CGFloat(width)
            let boxMinY = CGFloat(pxMinY) / CGFloat(height)
            let boxMaxY = CGFloat(pxMaxY + 1) / CGFloat(height)
            let margin: CGFloat = 0.05
            let adjacent = anchorPointsNorm.contains { pt in
                pt.x.isFinite && pt.y.isFinite &&
                pt.x >= boxMinX - margin && pt.x <= boxMaxX + margin &&
                pt.y >= boxMinY - margin && pt.y <= boxMaxY + margin
            }
            guard adjacent else {
                return false
            }

            // Verify outside-box pixel change rate < 0.004 across all grid cells outside the bbox.
            var outsideChangedPx = 0
            var outsideCells = 0
            for row in 0..<rows {
                for col in 0..<cols {
                    if row >= minRow && row <= maxRow && col >= minCol && col <= maxCol {
                        continue
                    }
                    outsideCells += 1
                    outsideChangedPx += Int(cellCounts[row * cols + col])
                }
            }
            guard outsideCells > 0 else { return false }
            let outsideTotalPx = outsideCells * cellTotal
            return Double(outsideChangedPx) / Double(outsideTotalPx) < 0.004
        }
    }
}

/// Regional post-action evidence collector with adaptive early-exit settling.
/// Isolates target/editor/viewport changes from unrelated background video playback.
struct ActionFeedback: Sendable {
    enum Evidence: String, Sendable {
        case window, title, focus, focusReady, controls
        case target, editor, viewport, content, screen, output
        case loading, background, unchanged

        func canAdvanceImmediately(
            after kind: Kind,
            samples: Int = 2,
            change: Double = 0.02,
            isDesktop: Bool = true,
            involvesDropdown: Bool = false,
            isConfirmedCommit: Bool = false
        ) -> Bool {
            if involvesDropdown && samples == 1 && change < 0.015 && (kind == .click || kind == .clickElement) {
                return false
            }
            switch self {
            case .window, .title: return true
            case .focus:
                if isConfirmedCommit && (kind == .click || kind == .clickElement) && change < 0.025 {
                    return false
                }
                return kind != .scroll
            case .focusReady, .controls: return kind != .scroll
            case .editor: return kind == .text || kind == .pasteText
            case .viewport: return kind == .scroll
            case .content: return kind == .click || kind == .clickElement
            case .target:
                guard SpeedProfile.current == .ultraFast else { return false }
                if isConfirmedCommit {
                    switch kind {
                    case .click, .clickElement:
                        return change >= 0.025
                    case .scroll, .pasteTable, .pasteText:
                        return true
                    default:
                        return false
                    }
                }
                let threshold = isDesktop ? 0.008 : 0.018
                switch kind {
                case .click, .clickElement:
                    return samples > 1 || change >= threshold
                case .scroll, .pasteTable, .pasteText:
                    return true
                default:
                    return false
                }
            case .screen:
                guard SpeedProfile.current == .ultraFast else { return false }
                switch kind {
                case .click, .clickElement:
                    if isConfirmedCommit {
                        return change >= 0.025
                    }
                    return samples == 1 ? (change >= 0.018) : (change >= 0.012)
                case .text:
                    return true
                case .scroll, .pasteTable, .pasteText:
                    return change >= 0.012
                default:
                    return false
                }
            default: return false
            }
        }
    }

    let frame: Observation
    let evidence: Evidence
    let samples: Int
    let change: Double
    var progressTier: ProgressTier
    var wasCompactPopoverToggle: Bool = false
    var comboboxBlurWithoutSelection: Bool = false
    private let kind: Kind
    private let editingKey: Bool
    private(set) var strokePatch: StrokePatch? = nil

    nonisolated static func isCrossStreamDesktopRoute(_ lhs: Observation, _ rhs: Observation) -> Bool {
        guard lhs.captureRoute.hasPrefix("SC."), rhs.captureRoute.hasPrefix("SC.") else {
            return false
        }
        let isRing: (String) -> Bool = { $0 == "SC.ring" || $0 == "SC.ring.early" }
        return isRing(lhs.captureRoute) != isRing(rhs.captureRoute)
    }

    private static func crossStreamInteriorRect(before: Observation, after: Observation) -> CGRect? {
        let commonBounds = before.bounds.intersection(after.bounds)
        guard !commonBounds.isNull, !commonBounds.isEmpty else { return nil }
        let winA = before.effectiveWindowBounds.intersection(commonBounds)
        let winB = after.effectiveWindowBounds.intersection(commonBounds)
        let rawScope = winA.intersection(winB)
        guard !rawScope.isNull, !rawScope.isEmpty, rawScope.width >= 36, rawScope.height >= 36 else { return nil }
        let insetRect: CGRect
        if rawScope.close(to: commonBounds, tolerance: 2.0) {
            let topInset: CGFloat = rawScope.height >= 160 ? 42 : min(42, rawScope.height * 0.15)
            let bottomInset: CGFloat = rawScope.height >= 160 ? 88 : min(88, rawScope.height * 0.15)
            insetRect = CGRect(
                x: rawScope.minX + 6,
                y: rawScope.minY + topInset,
                width: rawScope.width - 12,
                height: rawScope.height - topInset - bottomInset
            )
        } else {
            insetRect = rawScope.insetBy(dx: 6, dy: 6)
        }
        let clipped = insetRect.intersection(commonBounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 24, clipped.height >= 24 else {
            return nil
        }
        return clipped
    }

    private static func crossStreamInteriorDelta(before: Observation, after: Observation) -> Double? {
        guard !before.limitedSharing, !after.limitedSharing,
              let scope = crossStreamInteriorRect(before: before, after: after),
              let lumaA = windowLumaGrid(before, scope: scope, width: 320, height: 200),
              let lumaB = windowLumaGrid(after, scope: scope, width: 320, height: 200),
              lumaA.count == lumaB.count, !lumaA.isEmpty else {
            return nil
        }
        return Core.change(lumaA, lumaB)
    }

    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    private static let pureEditableTextRoles: Set<String> = [
        "AXSearchField", "AXTextField", "AXTextArea"
    ]

    private static let dropdownRoles: Set<String> = [
        "AXComboBox", "AXPopUpButton"
    ]

    private static let comboboxBlurContainerRoles: Set<String> = [
        "AXWebArea", "AXGroup", "AXScrollArea", "AXWindow", "AXUnknown", ""
    ]

    private static func isEditableRole(_ role: String) -> Bool {
        editableRoles.contains(role) || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole)
    }

    /// True ONLY for pure text inputs (`AXSearchField`, `AXTextField`, `AXTextArea`, or an unwrapped
    /// `focusedEditableAncestor` when `focusedRole` is NOT `AXComboBox`/`AXPopUpButton`).
    /// Dropdown controls NEVER qualify for `.focusReady` even when `focusedIsEditable == true`.
    static func isEditableTextTarget(in ax: AXContext) -> Bool {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !ax.secure,
                  !ax.focusedIsSecureTextField,
                  ax.focusedSubrole != kAXSecureTextFieldSubrole else {
                return false
            }
        }
        let role = ax.focusedRole
        if dropdownRoles.contains(role) { return false }
        if pureEditableTextRoles.contains(role)
            || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole) {
            if ax.focusedIsEditable != false { return true }
            return role == "AXTextArea" && ax.focusedEditableAncestor
        }
        if ax.focusedEditableAncestor && ["AXTextArea", "AXGroup", "AXWebArea"].contains(role) {
            return true
        }
        return false
    }

    private static let nonFieldContainerRoles: Set<String> = [
        "AXWindow", "AXGroup", "AXUnknown", "AXApplication", "AXWebArea"
    ]

    private static let contentBearingRoles: Set<String> = [
        "AXRow", "AXCell", "AXLink", "AXStaticText", "AXTextField", "AXTextArea",
        "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXList", "AXOutline"
    ]

    private static let navigationOnlyKeyTokens: Set<String> = [
        "TAB", "ESC", "ESCAPE", "LEFT", "RIGHT", "UP", "DOWN",
        "HOME", "END", "PAGE_UP", "PAGE_DOWN", "PAGEUP", "PAGEDOWN"
    ]

    private static func isEditorEditingKey(_ action: Action, in frame: Observation) -> Bool {
        guard isEditableRole(frame.ax.focusedRole),
              action.kind == .key, let keys = action.keys else { return false }
        return keys == ["BACKSPACE"] || keys == ["FORWARD_DELETE"] ||
            keys == ["CMD", "A"] || keys == ["CMD", "X"] || keys == ["CMD", "BACKSPACE"]
    }

    private static func isNavigationOnlyKey(_ action: Action) -> Bool {
        guard action.kind == .key, let keys = action.keys, !keys.isEmpty else { return false }
        let norm = keys.map { $0.trimmed.uppercased() }.filter { !$0.isEmpty }
        guard let main = norm.last else { return false }
        return navigationOnlyKeyTokens.contains(main)
    }

    private static func normalizeWorkAXLabel(_ raw: String) -> String {
        let tokens = raw.split(whereSeparator: \.isWhitespace).compactMap { part -> String? in
            let s = String(part)
            guard !AXReadout.looksLikeTimer(s) else { return nil }
            return s.lowercased()
        }
        return tokens.joined(separator: " ")
    }

    /// Order-invariant set of non-window-control AX signatures `(role + "|" + normalizedLabel)`
    /// across `ax.items.prefix(48)`, filtering out live timers/clocks.
    static func workAXSet(from ax: AXContext) -> Set<String> {
        var out = Set<String>()
        out.reserveCapacity(min(ax.items.count, 48))
        for item in ax.items.prefix(48) where !item.windowControl {
            let clean = item.label.trimmed
            guard !clean.isEmpty, !AXReadout.looksLikeTimer(clean) else { continue }
            let normalized = normalizeWorkAXLabel(clean)
            guard !normalized.isEmpty else { continue }
            out.insert("\(item.role)|\(normalized)")
        }
        return out
    }

    /// Order-invariant set of content-bearing AX signatures (`AXRow`, `AXCell`, `AXLink`, etc.)
    /// excluding static toolbar `AXButton`s so dense toolbars cannot dilute content-change Jaccard.
    static func contentRoleAXSet(from ax: AXContext) -> Set<String> {
        var out = Set<String>()
        out.reserveCapacity(min(ax.items.count, 48))
        for item in ax.items where !item.windowControl && contentBearingRoles.contains(item.role) {
            let clean = item.label.trimmed
            guard !clean.isEmpty, !AXReadout.looksLikeTimer(clean) else { continue }
            let normalized = normalizeWorkAXLabel(clean)
            guard !normalized.isEmpty else { continue }
            out.insert("\(item.role)|\(normalized)")
            if out.count >= 48 { break }
        }
        return out
    }

    /// Order-invariant Jaccard similarity (`0.0...1.0`). Returns `0.0` when either set is empty
    /// so `Jaccard(∅, ∅)` NEVER falsely returns `1.0` to demote zero-AX workspace clicks.
    static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0.0 }
        let inter = a.intersection(b).count
        let union = a.count + b.count - inter
        guard union > 0 else { return 0.0 }
        return Double(inter) / Double(union)
    }

    private static func classifyProgressTier(
        evidence: Evidence,
        kind: Kind,
        navOnlyKey: Bool,
        totalChange: Double,
        before: Observation,
        after: Observation,
        clickNormPoint: CGPoint?,
        beforeContentTextDigest: Int?,
        afterContentTextDigest: Int?
    ) -> (tier: ProgressTier, wasCompactPopoverToggle: Bool) {
        func classifyClickVisualChange() -> (tier: ProgressTier, wasCompactPopoverToggle: Bool) {
            if totalChange < 0.015 {
                return (.controlOnly, false)
            }
            let popoverDemotes = clickNormPoint.map {
                PopoverSpatialMask.isCompactPopoverChange(
                    before: before.picture.sample,
                    after: after.picture.sample,
                    anchorPointsNorm: [$0]
                )
            } ?? false
            if popoverDemotes {
                return (.controlOnly, true)
            }
            let hasNonTrivialAX = before.ax.nonWindowControlCount >= 3 && after.ax.nonWindowControlCount >= 3
            let hasValidOCR = beforeContentTextDigest != nil && afterContentTextDigest != nil
            let ocrInvariant = hasValidOCR && beforeContentTextDigest == afterContentTextDigest
            let axInvariant = hasNonTrivialAX && jaccard(workAXSet(from: before.ax), workAXSet(from: after.ax)) >= 0.85

            // Broad non-popover workspace change without OCR contradiction is substantive
            // regardless of static toolbar AX (e.g. Chrome/Electron/Figma view switches).
            if totalChange >= 0.15 && !hasValidOCR {
                return (.substantive, false)
            }
            let axDemotes = axInvariant && ((totalChange < 0.15 && !hasValidOCR) || (hasValidOCR && ocrInvariant))
            let ocrDemotes = ocrInvariant && (!hasNonTrivialAX || axInvariant)
            if axDemotes || ocrDemotes {
                return (.controlOnly, false)
            }
            if totalChange >= 0.15 || (hasValidOCR && !ocrInvariant) {
                return (.substantive, false)
            }
            return (.controlOnly, false)
        }

        switch evidence {
        case .unchanged, .background, .loading:
            return (.dispatchedOnly, false)
        case .window, .title, .viewport, .output, .editor:
            return (.substantive, false)
        case .focus, .focusReady:
            return (.controlOnly, false)
        case .controls:
            let popoverToggle: Bool
            if (kind == .click || kind == .clickElement), let anchor = clickNormPoint {
                popoverToggle = PopoverSpatialMask.isCompactPopoverChange(
                    before: before.picture.sample,
                    after: after.picture.sample,
                    anchorPointsNorm: [anchor]
                )
            } else {
                popoverToggle = false
            }
            return (.controlOnly, popoverToggle)
        case .screen:
            if [.wait, .move, .inspect].contains(kind) {
                return (.dispatchedOnly, false)
            }
            if [.stroke, .drag, .text, .pasteText, .pasteTable].contains(kind) {
                return (.substantive, false)
            }
            if kind == .key {
                return (navOnlyKey ? .controlOnly : .substantive, false)
            }
            if kind == .click || kind == .clickElement {
                return classifyClickVisualChange()
            }
            return (.substantive, false)
        case .target:
            if [.stroke, .drag, .text, .pasteText, .pasteTable].contains(kind) {
                return (.substantive, false)
            }
            guard kind == .click || kind == .clickElement else {
                return (.controlOnly, false)
            }
            return classifyClickVisualChange()
        case .content:
            if [.stroke, .drag, .text, .pasteText, .pasteTable].contains(kind) {
                return (.substantive, false)
            }
            guard kind == .click || kind == .clickElement else {
                return (.substantive, false)
            }
            let popoverDemotes = clickNormPoint.map {
                PopoverSpatialMask.isCompactPopoverChange(
                    before: before.picture.sample,
                    after: after.picture.sample,
                    anchorPointsNorm: [$0]
                )
            } ?? false
            if popoverDemotes {
                return (.controlOnly, true)
            }
            let beforeContentAX = contentRoleAXSet(from: before.ax)
            let afterContentAX = contentRoleAXSet(from: after.ax)
            let hasContentAX = beforeContentAX.count >= 2 && afterContentAX.count >= 2
            let contentAXInvariant = hasContentAX && jaccard(beforeContentAX, afterContentAX) >= 0.85
            let hasValidOCR = beforeContentTextDigest != nil && afterContentTextDigest != nil
            let ocrInvariant = hasValidOCR && beforeContentTextDigest == afterContentTextDigest
            let axDemotes = contentAXInvariant && (!hasValidOCR || ocrInvariant)
            let ocrDemotes = ocrInvariant && (!hasContentAX || contentAXInvariant)
            if axDemotes || ocrDemotes {
                return (.controlOnly, false)
            }
            return (.substantive, false)
        }
    }

    var changed: Bool { evidence != .unchanged && evidence != .background && evidence != .loading }
    var route: String { "feedback.\(evidence.rawValue).\(samples)" }

    func upgradedToFocusReady() -> ActionFeedback {
        ActionFeedback(
            frame: frame,
            evidence: .focusReady,
            samples: samples,
            change: change,
            progressTier: .controlOnly,
            wasCompactPopoverToggle: wasCompactPopoverToggle,
            comboboxBlurWithoutSelection: false,
            kind: kind,
            editingKey: editingKey
        )
    }
    var summary: String {
        switch evidence {
        case .window: return "前台应用或窗口已变化"
        case .title: return "窗口标题已变化"
        case .focus: return "输入焦点已变化"
        case .focusReady: return "输入框已处于聚焦可输入状态"
        case .controls: return "可见控件有变化"
        case .target: return "操作位置的画面有变化"
        case .editor: return "输入区域有变化"
        case .viewport: return "滚动区域有变化"
        case .content: return "正文列表已更新"
        case .screen: return "画面内容有变化"
        case .output: return "当前窗口的文本区域已稳定更新"
        case .loading: return "画面仍在加载切换"
        case .background: return "背景区域动态变化，操作目标区暂未变"
        case .unchanged: return "暂未检测到变化"
        }
    }

    var plannerHint: String? {
        if comboboxBlurWithoutSelection {
            return "下拉框选项列表已收起且未选中选项。请重新点击下拉框触发区域展开列表，展开后优先点击目标选项文字正中，或使用 key [\"DOWN\"] + [\"RETURN\"] 完成选择。"
        }
        if evidence == .focusReady {
            return "当前输入框已确认持有键盘光标焦点（现代对话框在键入首个字前仍保留灰色占位提示词且无明显像素变化，属正常现象）！下一步请立即调用 {\"kind\":\"text\",\"text\":\"...\"} 输入文字，严禁再次点击该输入框。"
        }
        if (kind == .click || kind == .clickElement),
           Self.dropdownRoles.contains(frame.ax.focusedRole),
           change < 0.015,
           [.focus, .unchanged, .target, .background].contains(evidence) {
            return "当前下拉选择控件（\(frame.ax.focusedRole)）已聚焦（非纯文本输入框，严禁盲目输入文字）。请先确认选项列表是否已展开：若已展开请直接点击目标选项文字正中；若未展开请再次点击触发区域或使用 key [\"SPACE\"] / [\"DOWN\"] + [\"RETURN\"] 展开并选择。"
        }
        guard !changed else { return nil }
        if editingKey {
            return "在已聚焦输入框中执行全选或删除后输入区内容未变化，框内文字极大概率是不可删除的占位提示（placeholder）或输入框实际已为空！下一步请直接调用 {\"kind\":\"text\",\"text\":\"...\"} 输入目标文字，严禁继续按 BACKSPACE 或 CMD+A。"
        }
        if evidence == .loading { return "画面仍在切换，等内容显示后再定位。" }
        switch kind {
        case .scroll: return "滚动位置附近未见变化，请核对可滚动区域、列表边界或展开入口。"
        case .click, .clickElement: return "点击后未确认目标生效。请核对新画面、焦点和目标控件，不要在同一位置重复点击或沿一个方向试点。仅确认输入框已聚焦后才可输入。"
        case .text: return "输入已派发，请核对编辑区中的文字和焦点。"
        case .wait: return "等待后画面未变，请根据当前可见内容选择下一步。"
        default: return nil
        }
    }

    @MainActor
    static func collect(
        before: Observation,
        action: Action,
        settleMS: Int,
        practice: Bool,
        clickTiming: ClickTiming? = nil,
        hit: AXItem? = nil,
        editorBand: CGRect? = nil,
        beforeContentTextDigest: Int? = nil,
        afterContentTextDigest: Int? = nil,
        isConfirmedCommit: Bool = false,
        nowMS: () -> Int = { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
        sleep: (Int) async throws -> Void = { try await Task.sleep(for: .milliseconds($0)) },
        probeLight: (@Sendable (_ notBeforeNs: UInt64) async -> DesktopCapture.LightPostActionProbe?)? = nil,
        actionDispatchNs: UInt64 = 0,
        observe: () async throws -> Observation
    ) async throws -> Self {
        let start = nowMS()
        let ultraFast = SpeedProfile.current == .ultraFast
        let nominal = min(1200, max(100, settleMS))
        let single = practice || !action.effect || action.kind == .mouseDown || action.kind == .mouseUp
        let canNavigate = [.activate, .click, .clickElement].contains(action.kind) ||
            action.keys?.contains("RETURN") == true
        let isWebOrNav = canNavigate && (
            before.ax.focusedRole == "AXWebArea" ||
            before.ax.items.contains(where: { $0.role == "AXWebArea" || $0.role == "AXLink" }) ||
            action.keys?.contains("RETURN") == true
        )
        let first: Int
        if ultraFast {
            switch action.kind {
            case .activate, .close, .readPage: first = 0
            case .key, .text: first = 12
            case .scroll: first = 20
            case .click, .clickElement: first = 35
            case .pasteTable, .pasteText: first = 65
            default: first = 35
            }
        } else {
            switch action.kind {
            case .activate, .close: first = 0
            case .key, .text: first = 25
            case .scroll: first = 65
            case .click, .clickElement: first = 165
            default: first = 50
            }
        }
        // Count the physical post-release dwell toward the first probe only.
        // A slow navigation still gets the full original observation window.
        let releaseWait = clickTiming?.takeReleaseWaitMS(for: action) ?? 0
        let targetPoint = try? action.target(in: before)
        let hitIsDropdown = Self.dropdownRoles.contains(hit?.role ?? "")
            || (targetPoint.map { pt in
                before.ax.items.contains { !$0.windowControl && Self.dropdownRoles.contains($0.role) && $0.frame.contains(pt) }
            } ?? false)
        let isComboboxClick = (action.kind == .click || action.kind == .clickElement)
            && (Self.dropdownRoles.contains(before.ax.focusedRole) || hitIsDropdown)
        let effectiveFirst = isComboboxClick ? max(first, 110) : first
        var due = single ? 0 : max(0, effectiveFirst - releaseWait)
        let region = Region(action, in: before, editorBand: editorBand)
        let editingKey = isEditorEditingKey(action, in: before)
        let navOnlyKey = isNavigationOnlyKey(action)
        var prior: Self?
        var samples = 0
        let maxSamples = single ? 1 : (isConfirmedCommit ? 5 : 3)
        let maxLightSample = (action.kind == .click || action.kind == .clickElement) ? 1 : (maxSamples - 1)
        let isClickOnAlreadyFocusedEditor = (action.kind == .click || action.kind == .clickElement)
            && isEditableTextTarget(in: before.ax)
            && region.matchesFocusedEditor(in: before)
        let unchangedLimit = ultraFast
            ? (isConfirmedCommit ? 520 : (isWebOrNav ? 260 : 240))
            : max(nominal + (canNavigate ? min(260, nominal) : 0), isConfirmedCommit ? 520 : 0)
        var lumaGridCache = LumaGridCache()
        while true {
            try Task.checkCancellation()
            let remaining = due - (nowMS() - start)
            if remaining > 0 { try await sleep(remaining) }
            try Task.checkCancellation()
            samples += 1

            // Intermediate settling probe short-circuit: skip full observe() ONLY in ultraFast when screen pixels
            // and focus state are unchanged, leaving samples 2 & 3 on clicks for stableOutput(before:prior:after:)
            // and preserving instant sample-1 .focusReady on already-focused editors.
            // The returned ActionFeedback.frame ALWAYS comes from a fresh post-actionDispatchNs observe().
            // Never compare SC.ring luma probes against non-ring ScreenCaptureKit observations (`SC.desktop`, `SC.underlay`, etc.).
            if let probeLight,
               !single,
               ultraFast,
               samples <= maxLightSample,
               !isClickOnAlreadyFocusedEditor,
               (!before.captureRoute.hasPrefix("SC.") || before.captureRoute == "SC.ring" || before.captureRoute == "SC.ring.early"),
               (prior == nil || prior?.evidence == .unchanged),
               !before.limitedSharing,
               (TurboPrivacyPolicy.isRuntimeUnrestricted || !before.ax.secure),
               before.ax.axReadable,
               !before.picture.sample.isEmpty,
               (nowMS() - start) < unchangedLimit {
                let probe = await probeLight(actionDispatchNs)
                try Task.checkCancellation()
                if let probe,
                   probe.capturedNs >= actionDispatchNs,
                   (TurboPrivacyPolicy.isRuntimeUnrestricted || !probe.focusSecure),
                   !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                   !AudioInputGuard.shared.isScreenLocked,
                   probe.luma.count == before.picture.sample.count,
                   Core.change(before.picture.sample, probe.luma) < 0.00012,
                   probe.focusRole == before.ax.focusedRole {
                    let focusFrameMatches: Bool
                    switch (before.ax.focusedFrame, probe.focusFrame) {
                    case (nil, nil): focusFrameMatches = true
                    case let (a?, b?): focusFrameMatches = a.close(to: b, tolerance: 2.0)
                    default: focusFrameMatches = false
                    }
                    let elapsedAfterProbe = nowMS() - start
                    if focusFrameMatches && elapsedAfterProbe < unchangedLimit {
                        let stepMS = isConfirmedCommit ? 100 : 90
                        let retry = min(unchangedLimit, max(first + 75, elapsedAfterProbe + stepMS))
                        due = elapsedAfterProbe < retry ? retry : unchangedLimit
                        continue
                    }
                }
            }

            let frame = try await observe()
            try Task.checkCancellation()
            var result = compare(
                before: before,
                after: frame,
                kind: action.kind,
                editingKey: editingKey,
                navOnlyKey: navOnlyKey,
                region: region,
                samples: samples,
                practice: practice,
                beforeContentTextDigest: beforeContentTextDigest,
                afterContentTextDigest: afterContentTextDigest
            )
            // If Sample 1 (`prior`) was `.unchanged` on the same route as `before` and Sample 2 (`frame`)
            // switched desktop capture streams, only downgrade purely visual `.target`/`.screen` if BOTH
            // `before -> prior` and `prior -> frame` show zero meaningful interior or AX delta, avoiding
            // double-suppressing genuine progressive 2-stage clicks.
            if let prior,
               prior.evidence == .unchanged,
               !Self.isCrossStreamDesktopRoute(before, prior.frame),
               Self.isCrossStreamDesktopRoute(before, frame),
               (result.evidence == .target || result.evidence == .screen),
               before.pid == frame.pid,
               before.windowID == frame.windowID,
               before.ax.windowTitle == frame.ax.windowTitle,
               before.ax.focusedRole == frame.ax.focusedRole,
               region.controls(before) == region.controls(frame),
               Core.change(before.picture.sample, prior.frame.picture.sample) <= 0.001 {
                let guarded = compare(
                    before: prior.frame,
                    after: frame,
                    kind: action.kind,
                    editingKey: editingKey,
                    navOnlyKey: navOnlyKey,
                    region: region,
                    samples: samples,
                    practice: practice,
                    beforeContentTextDigest: beforeContentTextDigest,
                    afterContentTextDigest: afterContentTextDigest
                )
                if !guarded.changed && guarded.change <= 0.005 {
                    result = guarded
                }
            }
            // Reuse the normally scheduled probes. Only upgrade inconclusive clicks,
            // keeping ordinary local feedback, loading, and window transitions untouched.
            if !single, let prior, case .point(let rawPoint) = region,
               (result.evidence == .background || result.evidence == .unchanged),
               (prior.evidence == .background || prior.evidence == .unchanged),
               action.kind == .click || action.kind == .clickElement,
               stableOutput(before: before, prior: prior.frame, after: frame,
                            at: clickTiming?.resolvedClickPoint ?? rawPoint,
                            hit: clickTiming?.resolvedClickHit ?? hit,
                            lumaCache: &lumaGridCache) {
                return Self(frame: frame, evidence: .output, samples: samples, change: result.change,
                            progressTier: .substantive, wasCompactPopoverToggle: false,
                            comboboxBlurWithoutSelection: false, kind: action.kind, editingKey: editingKey)
            }
            let resultInvolvesDropdown = isComboboxClick || Self.dropdownRoles.contains(frame.ax.focusedRole)
            if single || samples == maxSamples || result.evidence.canAdvanceImmediately(
                after: action.kind,
                samples: samples,
                change: result.change,
                isDesktop: result.frame.isDesktop,
                involvesDropdown: resultInvolvesDropdown,
                isConfirmedCommit: isConfirmedCommit
            ) {
                return result
            }

            if isConfirmedCommit {
                if samples >= 2 {
                    if before.ax.modalSignature != frame.ax.modalSignature
                        || before.ax.hasModalOrSheet != frame.ax.hasModalOrSheet
                        || abs(before.contentControls - frame.contentControls) >= 2 {
                        return result
                    }
                    if result.changed, let prior, prior.evidence == result.evidence {
                        let movement = compare(
                            before: prior.frame,
                            after: frame,
                            kind: action.kind,
                            editingKey: editingKey,
                            navOnlyKey: navOnlyKey,
                            region: region,
                            samples: 1,
                            practice: practice,
                            beforeContentTextDigest: beforeContentTextDigest,
                            afterContentTextDigest: afterContentTextDigest
                        )
                        if !movement.changed && result.change >= 0.025 { return result }
                    }
                }
            } else if result.changed, let prior, prior.evidence == result.evidence {
                let movement = compare(
                    before: prior.frame,
                    after: frame,
                    kind: action.kind,
                    editingKey: editingKey,
                    navOnlyKey: navOnlyKey,
                    region: region,
                    samples: 1,
                    practice: practice,
                    beforeContentTextDigest: beforeContentTextDigest,
                    afterContentTextDigest: afterContentTextDigest
                )
                if !movement.changed { return result }
            }

            let elapsed = nowMS() - start
            let isInconclusiveConfirmedCommit = isConfirmedCommit
                && (action.kind == .click || action.kind == .clickElement)
                && (
                    result.evidence == .unchanged
                    || result.evidence == .background
                    || ((result.evidence == .target || result.evidence == .focus)
                        && result.change < 0.025
                        && before.ax.windowTitle == frame.ax.windowTitle
                        && before.ax.modalSignature == frame.ax.modalSignature
                        && before.ax.hasModalOrSheet == frame.ax.hasModalOrSheet)
                )
            if ultraFast {
                let isBgOrUnchanged = (result.evidence == .background || result.evidence == .unchanged)
                var limit: Int
                if isBgOrUnchanged {
                    limit = isWebOrNav ? 260 : 240
                } else if result.evidence == .loading {
                    limit = max(260, min(600, nominal + 260))
                } else {
                    limit = max(220, isWebOrNav ? 260 : 240)
                }
                if isConfirmedCommit {
                    limit = max(limit, 520)
                }
                if elapsed >= limit { return result }
                if isInconclusiveConfirmedCommit {
                    due = min(limit, elapsed + 100)
                } else if result.changed {
                    let minDropdownNext = resultInvolvesDropdown ? 120 : first
                    due = min(limit, max(minDropdownNext, elapsed + 45))
                } else {
                    let retry = min(limit, max(first + 75, elapsed + 90))
                    due = elapsed < retry ? retry : limit
                }
            } else {
                let late = canNavigate || result.evidence == .loading
                var limit = nominal + (late ? min(260, nominal) : 0)
                if isConfirmedCommit {
                    limit = max(limit, 520)
                }
                if elapsed >= limit { return result }
                if isInconclusiveConfirmedCommit {
                    due = min(limit, elapsed + 100)
                } else if result.changed {
                    // Weak pixel evidence needs a stable sample at or beyond
                    // the previous first-probe time, even after a long dwell.
                    due = min(limit, max(first, elapsed + 45))
                } else {
                    let retry = max(first, nominal)
                    due = elapsed < retry ? retry : limit
                }
            }
            prior = result
        }
    }

    static func compare(
        before: Observation,
        after: Observation,
        action: Action,
        practice: Bool = false,
        editorBand: CGRect? = nil,
        beforeContentTextDigest: Int? = nil,
        afterContentTextDigest: Int? = nil
    ) -> Self {
        compare(
            before: before,
            after: after,
            kind: action.kind,
            editingKey: isEditorEditingKey(action, in: before),
            navOnlyKey: isNavigationOnlyKey(action),
            region: Region(action, in: before, editorBand: editorBand),
            samples: 1,
            practice: practice,
            beforeContentTextDigest: beforeContentTextDigest,
            afterContentTextDigest: afterContentTextDigest
        )
    }

    private static func compare(
        before: Observation,
        after: Observation,
        kind: Kind,
        editingKey: Bool,
        navOnlyKey: Bool,
        region: Region,
        samples: Int,
        practice: Bool = false,
        beforeContentTextDigest: Int? = nil,
        afterContentTextDigest: Int? = nil
    ) -> Self {
        let crossStream = Self.isCrossStreamDesktopRoute(before, after)
        let total: Double
        if crossStream,
           before.pid == after.pid,
           before.windowID == after.windowID,
           before.bounds.close(to: after.bounds),
           let interiorDelta = Self.crossStreamInteriorDelta(before: before, after: after) {
            total = interiorDelta
        } else {
            total = Core.change(before.picture.sample, after.picture.sample)
        }
        let clickNormPoint: CGPoint? = {
            guard case .point(let pt) = region,
                  before.bounds.width > 0, before.bounds.height > 0 else { return nil }
            let nx = (pt.x - before.bounds.minX) / before.bounds.width
            let ny = (pt.y - before.bounds.minY) / before.bounds.height
            guard nx.isFinite, ny.isFinite else { return nil }
            return CGPoint(x: min(1.0, max(0.0, nx)), y: min(1.0, max(0.0, ny)))
        }()
        var patch: StrokePatch?
        func result(_ evidence: Evidence) -> Self {
            let classified = classifyProgressTier(
                evidence: evidence,
                kind: kind,
                navOnlyKey: navOnlyKey,
                totalChange: total,
                before: before,
                after: after,
                clickNormPoint: clickNormPoint,
                beforeContentTextDigest: beforeContentTextDigest,
                afterContentTextDigest: afterContentTextDigest
            )
            let blurNoSelection = Self.detectComboboxBlurWithoutSelection(
                before: before,
                after: after,
                evidence: evidence,
                progressTier: classified.tier
            )
            return Self(
                frame: after,
                evidence: evidence,
                samples: samples,
                change: total,
                progressTier: classified.tier,
                wasCompactPopoverToggle: classified.wasCompactPopoverToggle,
                comboboxBlurWithoutSelection: blurNoSelection,
                kind: kind,
                editingKey: editingKey,
                strokePatch: patch
            )
        }
        let visual = !before.limitedSharing && !after.limitedSharing
        if visual, after.contentControls == 0, !after.hasStructure, before.hasStructure { return result(.loading) }
        if before.pid != after.pid || before.bundle != after.bundle || before.windowID != after.windowID ||
            !before.bounds.close(to: after.bounds) { return result(.window) }
        if before.ax.windowTitle != after.ax.windowTitle { return result(.title) }
        // Pressing BACKSPACE/CMD+A inside an already-empty field (placeholder only) never changes content.
        if editingKey, before.ax.focusedIsEmpty == true, after.ax.focusedIsEmpty == true,
           before.ax.focusedRole == after.ax.focusedRole {
            return result(.unchanged)
        }
        // A web container can change its focus rectangle even when the click
        // landed on blank space. Only a matching editor or dropdown proves focus on a tap.
        let tap = kind == .click || kind == .clickElement
        let pureTextTarget = Self.isEditableTextTarget(in: after.ax)
        let dropdownTarget = Self.dropdownRoles.contains(after.ax.focusedRole)
        let focusTrackedTap = tap && (pureTextTarget || dropdownTarget)
            && region.matchesFocusedEditor(in: after)
        if !tap || focusTrackedTap {
            if before.ax.focusedRole != after.ax.focusedRole { return result(.focus) }
            switch (before.ax.focusedFrame, after.ax.focusedFrame) {
            case (nil, nil): break
            case let (a?, b?) where a.close(to: b): break
            default: return result(.focus)
            }
        }
        if region.controls(before) != region.controls(after) { return result(.controls) }
        if case .point = region, [.click, .clickElement].contains(kind),
           contentChanged(before, after) { return result(.content) }
        guard visual else {
            if before.ax.items.map(\.label) != after.ax.items.map(\.label) { return result(.controls) }
            return result(.unchanged)
        }
        if region.differs(before, after, total: total, editingKey: editingKey, crossStream: crossStream, strokePatch: &patch, stroke: kind == .stroke) {
            return result(region.evidence)
        }
        if (kind == .drag || kind == .stroke), total > (crossStream ? 0.012 : 0.0012) {
            return result(.screen)
        }
        if (kind == .pasteTable || kind == .pasteText), total >= 0.012 {
            return result(.screen)
        }
        if !practice, tap, pureTextTarget, region.matchesFocusedEditor(in: after) {
            return result(.focusReady)
        }
        return result(total > (crossStream ? 0.012 : 0.00012) ? .background : .unchanged)
    }

    private static func regionLuma(_ frame: Observation, rect: CGRect, width: Int = 96, height: Int = 24) -> [UInt8]? {
        let image = frame.picture.image
        guard frame.bounds.width > 0, frame.bounds.height > 0, !rect.isNull, !rect.isEmpty else { return nil }
        let scaleX = CGFloat(image.width) / frame.bounds.width
        let scaleY = CGFloat(image.height) / frame.bounds.height
        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels = CGRect(
            x: (rect.minX - frame.bounds.minX) * scaleX,
            y: (rect.minY - frame.bounds.minY) * scaleY,
            width: rect.width * scaleX,
            height: rect.height * scaleY
        ).integral.intersection(imageRect)
        guard pixels.width >= 4, pixels.height >= 4,
              let crop = image.cropping(to: pixels) else { return nil }
        guard let bytes = try? Picture.luma(crop, width: width, height: height),
              bytes.count == width * height else { return nil }
        return bytes
    }

    static func detectComboboxBlurWithoutSelection(
        before: Observation,
        after: Observation,
        evidence: Evidence,
        progressTier: ProgressTier
    ) -> Bool {
        guard before.pid == after.pid,
              before.windowID == after.windowID,
              !before.effectiveLimitedSharing,
              !after.effectiveLimitedSharing,
              !before.ax.secure,
              !after.ax.secure,
              before.ax.focusedRole == "AXComboBox",
              comboboxBlurContainerRoles.contains(after.ax.focusedRole),
              progressTier != .substantive,
              ![.window, .title, .content, .output, .editor, .viewport].contains(evidence),
              let comboFrame = before.ax.focusedFrame,
              !comboFrame.isNull, !comboFrame.isEmpty,
              comboFrame.width >= 16, comboFrame.height >= 12 else {
            return false
        }
        if after.ax.hasModalOrSheet &&
           (before.ax.hasModalOrSheet != after.ax.hasModalOrSheet ||
            before.ax.modalSignature != after.ax.modalSignature) {
            return false
        }

        func nearestComboLabel(in ax: AXContext) -> String? {
            let matches = ax.items.filter { item in
                !item.windowControl && item.role == "AXComboBox" &&
                (item.frame.close(to: comboFrame, tolerance: 8) || item.frame.intersects(comboFrame))
            }
            guard let best = matches.min(by: {
                hypot($0.frame.midX - comboFrame.midX, $0.frame.midY - comboFrame.midY) <
                hypot($1.frame.midX - comboFrame.midX, $1.frame.midY - comboFrame.midY)
            }) else { return nil }
            let clean = best.label.trimmed
            return clean.isEmpty ? nil : clean
        }
        if let afterLabel = nearestComboLabel(in: after.ax),
           (nearestComboLabel(in: before.ax) ?? "") != afterLabel {
            return false
        }

        func readoutDigests(in ax: AXContext) -> [Int] {
            ax.readouts
                .filter { !$0.isTimerLike && $0.frame.intersects(comboFrame) }
                .sorted {
                    if abs($0.frame.minY - $1.frame.minY) > 1 { return $0.frame.minY < $1.frame.minY }
                    return $0.frame.minX < $1.frame.minX
                }
                .map(\.digest)
        }
        let beforeDigests = readoutDigests(in: before.ax)
        let afterDigests = readoutDigests(in: after.ax)
        if !afterDigests.isEmpty && (beforeDigests.isEmpty || beforeDigests != afterDigests) {
            return false
        }

        let leftInset = min(12.0, comboFrame.width * 0.08)
        let rightInset = min(28.0, comboFrame.width * 0.18)
        let verticalInset = min(4.0, comboFrame.height * 0.15)
        let band = CGRect(
            x: comboFrame.minX + leftInset,
            y: comboFrame.minY + verticalInset,
            width: comboFrame.width - leftInset - rightInset,
            height: comboFrame.height - 2 * verticalInset
        ).intersection(before.bounds).intersection(after.bounds)
        guard !band.isNull, band.width >= 8, band.height >= 6,
              let beforeBand = regionLuma(before, rect: band),
              let afterBand = regionLuma(after, rect: band),
              beforeBand.count == afterBand.count, !beforeBand.isEmpty,
              Core.change(beforeBand, afterBand) <= 0.004 else {
            return false
        }
        if band.width > 220.0 {
            let leftBand = CGRect(x: band.minX, y: band.minY, width: 220.0, height: band.height)
            guard let beforeLeft = regionLuma(before, rect: leftBand),
                  let afterLeft = regionLuma(after, rect: leftBand),
                  beforeLeft.count == afterLeft.count, !beforeLeft.isEmpty else {
                return false
            }
            return Core.change(beforeLeft, afterLeft) <= 0.004
        }
        return true
    }

    /// Fused remote-readout verifier: combines control-hit safety (`canPress` + magnetic-snap sync),
    /// non-timer AX readout / distant control label digests, anchored `AXStaticText` region stability,
    /// and a 160x120 tiled window visual fallback for zero-AX custom-rendered windows.
    /// Always classifies as `.output` so downstream batch, single-click, routing, and completion gates stay closed.
    private struct LumaGridCache {
        private struct Key: Hashable {
            let imageID: ObjectIdentifier
            let ticks: UInt64
            let x: Int
            let y: Int
            let w: Int
            let h: Int
            let width: Int
            let height: Int
        }
        private var storage: [Key: [UInt8]] = [:]

        mutating func grid(for frame: Observation, scope: CGRect, width: Int = 160, height: Int = 120) -> [UInt8]? {
            guard scope.minX.isFinite, scope.minY.isFinite,
                  scope.width.isFinite, scope.height.isFinite else {
                return nil
            }
            let key = Key(
                imageID: ObjectIdentifier(frame.picture.image),
                ticks: frame.capturedTicks,
                x: Int(scope.minX.rounded()),
                y: Int(scope.minY.rounded()),
                w: Int(scope.width.rounded()),
                h: Int(scope.height.rounded()),
                width: width,
                height: height
            )
            if let hit = storage[key] {
                return hit
            }
            guard let computed = ActionFeedback.windowLumaGrid(frame, scope: scope, width: width, height: height) else {
                return nil
            }
            if storage.count >= 6 {
                storage.removeAll(keepingCapacity: true)
            }
            storage[key] = computed
            return computed
        }
    }

    private static func stableOutput(before: Observation, prior: Observation, after: Observation,
                                     at point: CGPoint, hit: AXItem?, lumaCache: inout LumaGridCache) -> Bool {
        let window = before.effectiveWindowBounds.intersection(before.bounds)
        guard !window.isEmpty, window.contains(point), (TurboPrivacyPolicy.isRuntimeUnrestricted || !before.ax.secure) else { return false }
        for frame in [before, prior, after] {
            guard (TurboPrivacyPolicy.isRuntimeUnrestricted || !frame.ax.secure), frame.pid == before.pid, frame.bundle == before.bundle,
                  frame.windowID == before.windowID, frame.bounds.close(to: before.bounds, tolerance: 0.5),
                  !frame.isDesktop || frame.windowBounds != nil || frame.ax.windowFrame != nil,
                  frame.effectiveWindowBounds.close(to: before.effectiveWindowBounds, tolerance: 2)
            else { return false }
        }

        let excludedControlRoles: Set<String> = ["AXLink", "AXGroup", "AXScrollArea", "AXWebArea"]
        func pressed(_ item: AXItem) -> Bool {
            item.canPress && !item.windowControl && !item.isProtectedInput &&
                !excludedControlRoles.contains(item.role) && item.frame.contains(point)
        }
        let hasPressableControlsInWindow = before.ax.items.contains {
            $0.canPress && !$0.windowControl && !$0.isProtectedInput &&
                !excludedControlRoles.contains($0.role) && window.contains($0.frame)
        }
        let controlHitVerified: Bool
        if let hit {
            // Explicit hit is authoritative: non-pressable, protected, windowControl, or web link/container fails closed.
            guard pressed(hit) else { return false }
            controlHitVerified = true
        } else if hasPressableControlsInWindow {
            // When the window exposes pressable AX controls, clicking blank space outside them fails closed.
            guard before.ax.items.contains(where: pressed) else { return false }
            controlHitVerified = true
        } else {
            // True zero-AX custom-rendered / Canvas window: allow only strict tiled visual verification below.
            controlHitVerified = false
        }

        let visualAvailable = !before.limitedSharing && !prior.limitedSharing && !after.limitedSharing
        let anyCrossStream = isCrossStreamDesktopRoute(before, prior)
            || isCrossStreamDesktopRoute(before, after)
            || isCrossStreamDesktopRoute(prior, after)
        let visualWindow = (anyCrossStream ? crossStreamInteriorRect(before: before, after: after) : nil) ?? window
        let w = 320, h = 200
        let old = before.picture.sample, first = prior.picture.sample, last = after.picture.sample
        let validSamples = visualAvailable && old.count == w * h && first.count == old.count && last.count == old.count
        let sx = before.bounds.width > 0 ? CGFloat(w) / before.bounds.width : 0
        let sy = before.bounds.height > 0 ? CGFloat(h) / before.bounds.height : 0

        // Reject when the active window itself is still actively animating between prior and after
        // (e.g., playing video while an unrelated 1 Hz clock ticks), without being disrupted by
        // background windows animating behind a floating window (e.g., Calculator).
        if validSamples {
            let wx0 = max(0, Int((visualWindow.minX - before.bounds.minX) * sx))
            let wx1 = min(w, Int(ceil((visualWindow.maxX - before.bounds.minX) * sx)))
            let wy0 = max(0, Int((visualWindow.minY - before.bounds.minY) * sy))
            let wy1 = min(h, Int(ceil((visualWindow.maxY - before.bounds.minY) * sy)))
            let windowPixels = (wx1 - wx0) * (wy1 - wy0)
            guard windowPixels > 0 else { return false }
            var windowMoving = 0
            for y in wy0..<wy1 {
                for i in (y*w+wx0)..<(y*w+wx1) {
                    if abs(Int(first[i]) - Int(last[i])) > 20 {
                        windowMoving += 1
                    }
                }
            }
            let movingFloor = isCrossStreamDesktopRoute(prior, after) ? 0.012 : 0.0012
            guard Double(windowMoving) / Double(windowPixels) <= movingFloor else { return false }
        }

        // Layer 1: Stable non-timer AX readout label digest change (requires verified pressable control).
        // Match a stable left or right edge so right-aligned numbers can grow leftward.
        if controlHitVerified {
            for item in after.ax.readouts where !item.isTimerLike && window.contains(item.frame) && !item.frame.contains(point) {
                func matches(_ other: AXReadout) -> Bool {
                    other.role == item.role && abs(other.frame.midY - item.frame.midY) <= 3 &&
                        abs(other.frame.height - item.frame.height) <= 4 &&
                        (abs(other.frame.minX - item.frame.minX) <= 3 || abs(other.frame.maxX - item.frame.maxX) <= 3)
                }
                guard prior.ax.readouts.contains(where: { matches($0) && $0.digest == item.digest }) else { continue }
                let oldMatches = before.ax.readouts.filter(matches)
                if oldMatches.count == 1, !oldMatches[0].isTimerLike, oldMatches[0].digest != item.digest {
                    return true
                }
            }

            // Layer 2: Distant stationary control label change (e.g., Calculator "AC" -> "C").
            let distantControlRoles: Set<String> = [
                "AXButton", "AXRadioButton", "AXCheckBox", "AXSwitch", "AXTab", "AXPopUpButton", "AXMenuButton"
            ]
            for item in after.ax.items where !item.windowControl && distantControlRoles.contains(item.role) &&
                !item.label.isEmpty && window.contains(item.frame) && !item.frame.contains(point) {
                func matches(_ other: AXItem) -> Bool {
                    !other.windowControl && other.role == item.role && other.frame.close(to: item.frame, tolerance: 2)
                }
                if let oldItem = before.ax.items.first(where: matches), !oldItem.label.isEmpty,
                   oldItem.label != item.label,
                   !AXReadout.looksLikeTimer(oldItem.label), !AXReadout.looksLikeTimer(item.label),
                   prior.ax.items.contains(where: { matches($0) && $0.label == item.label }) {
                    return true
                }
            }
        }

        // Layer 3: Visual verification (requires non-limited pixel sharing).
        guard validSamples else { return false }
        let timerRects: [CGRect] = (before.ax.readouts + prior.ax.readouts + after.ax.readouts)
            .filter(\.isTimerLike)
            .map { $0.frame.insetBy(dx: -4, dy: -4) }

        let hasAnyTextRegions = !before.ax.textRegions.isEmpty || !prior.ax.textRegions.isEmpty || !after.ax.textRegions.isEmpty
        if hasAnyTextRegions {
            // Anchored AXStaticText path: fail closed unless control hit was verified and pre-existing
            // static text region persisted across before, prior, and after.
            guard controlHitVerified, !before.ax.textRegions.isEmpty, !after.ax.textRegions.isEmpty else {
                return false
            }
            func sameReadoutBand(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
                lhs.close(to: rhs) || (lhs.intersects(rhs) && abs(lhs.midY - rhs.midY) <= 8 && abs(lhs.height - rhs.height) <= 8)
            }
            var smallRegionFallbackNeeded = false
            for rect in after.ax.textRegions {
                guard !rect.isEmpty, window.contains(rect), !rect.contains(point),
                      rect.width * rect.height <= window.width * window.height / 4,
                      !timerRects.contains(where: { $0.intersects(rect) }),
                      before.ax.textRegions.contains(where: { sameReadoutBand($0, rect) }),
                      prior.ax.textRegions.contains(where: { $0.close(to: rect) }) else { continue }
                let x0 = max(0, Int((rect.minX - before.bounds.minX) * sx))
                let x1 = min(w, Int(ceil((rect.maxX - before.bounds.minX) * sx)))
                let y0 = max(0, Int((rect.minY - before.bounds.minY) * sy))
                let y1 = min(h, Int(ceil((rect.maxY - before.bounds.minY) * sy)))
                guard x1 > x0, y1 > y0 else { continue }
                let area = (x1 - x0) * (y1 - y0)
                if area < 9 {
                    smallRegionFallbackNeeded = true
                    continue
                }
                var settled = 0, moving = 0
                for y in y0..<y1 {
                    for i in (y*w+x0)..<(y*w+x1) {
                        if abs(Int(first[i]) - Int(last[i])) > 20 {
                            moving += 1
                        } else if abs(Int(old[i]) - Int(last[i])) > 20 && abs(Int(old[i]) - Int(first[i])) > 20 {
                            settled += 1
                        }
                    }
                }
                // Require persistent strokes, not noise, a flash or ongoing motion.
                if settled >= 4 && settled >= moving * 5 && settled * 2 < area {
                    return true
                }
            }
            // High-DPI small-readout fallback: when a valid AXStaticText region was too narrow for the
            // 320x200 full-display sample grid, re-evaluate strictly inside those candidate rects via
            // the 160x120 window-cropped grid.
            if smallRegionFallbackNeeded, window.width >= 60, window.height >= 60,
               let g0 = lumaCache.grid(for: before, scope: window),
               let g1 = lumaCache.grid(for: prior, scope: window),
               let g2 = lumaCache.grid(for: after, scope: window) {
                let gw = 160, gh = 120
                let gsx = CGFloat(gw) / window.width, gsy = CGFloat(gh) / window.height
                for rect in after.ax.textRegions {
                    guard !rect.isEmpty, window.contains(rect), !rect.contains(point),
                          rect.width * rect.height <= window.width * window.height / 4,
                          !timerRects.contains(where: { $0.intersects(rect) }),
                          before.ax.textRegions.contains(where: { sameReadoutBand($0, rect) }),
                          prior.ax.textRegions.contains(where: { $0.close(to: rect) }) else { continue }
                    let x0 = max(0, Int((rect.minX - window.minX) * gsx))
                    let x1 = min(gw, Int(ceil((rect.maxX - window.minX) * gsx)))
                    let y0 = max(0, Int((rect.minY - window.minY) * gsy))
                    let y1 = min(gh, Int(ceil((rect.maxY - window.minY) * gsy)))
                    let area = (x1 - x0) * (y1 - y0)
                    guard x1 > x0, y1 > y0, area >= 9 else { continue }
                    var settled = 0, moving = 0
                    for y in y0..<y1 {
                        for i in (y*gw+x0)..<(y*gw+x1) {
                            if abs(Int(g1[i]) - Int(g2[i])) > 20 {
                                moving += 1
                            } else if abs(Int(g0[i]) - Int(g2[i])) > 20 && abs(Int(g0[i]) - Int(g1[i])) > 20 {
                                settled += 1
                            }
                        }
                    }
                    if settled >= 4 && settled >= moving * 5 && settled * 2 < area {
                        return true
                    }
                }
            }
            return false
        }

        // Visual-only fallback for apps that expose zero AXStaticText textRegions (e.g., Canvas/Electron/custom views).
        guard visualWindow.width >= 60, visualWindow.height >= 60 else { return false }
        return settledWindowChange(before: before, mid: prior, after: after, scope: visualWindow, clickPoint: point, timerRects: timerRects, lumaCache: &lumaCache)
    }

    private static func windowLumaGrid(_ frame: Observation, scope: CGRect, width: Int = 160, height: Int = 120) -> [UInt8]? {
        let image = frame.picture.image
        guard frame.bounds.width > 0, frame.bounds.height > 0 else { return nil }
        let scaleX = CGFloat(image.width) / frame.bounds.width
        let scaleY = CGFloat(image.height) / frame.bounds.height
        let imageRect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels = CGRect(
            x: (scope.minX - frame.bounds.minX) * scaleX,
            y: (scope.minY - frame.bounds.minY) * scaleY,
            width: scope.width * scaleX,
            height: scope.height * scaleY
        ).integral.intersection(imageRect)
        guard pixels.width >= 16, pixels.height >= 16,
              let crop = image.cropping(to: pixels) else { return nil }
        guard let bytes = try? Picture.luma(crop, width: width, height: height),
              bytes.count == width * height else { return nil }
        return bytes
    }

    private static func contentChanged(_ before: Observation, _ after: Observation) -> Bool {
        func rows(_ frame: Observation) -> Set<String> {
            let pane = frame.viewport()
            return Set(frame.ax.items.compactMap { item in
                guard ["AXRow", "AXCell", "AXLink"].contains(item.role), !item.label.isEmpty,
                      pane.contains(item.frame.center) else { return nil }
                return item.label
            })
        }
        let old = rows(before), new = rows(after)
        let size = max(old.count, new.count)
        guard min(old.count, new.count) >= 2 else { return false }
        let changed = size - old.intersection(new).count
        return changed >= 2 && changed * 2 >= size
    }

    private static func settledWindowChange(before: Observation, mid: Observation, after: Observation,
                                            scope: CGRect, clickPoint: CGPoint, timerRects: [CGRect],
                                            lumaCache: inout LumaGridCache) -> Bool {
        if scope.close(to: before.bounds, tolerance: 4),
           !before.picture.sample.isEmpty,
           before.picture.sample.count == after.picture.sample.count {
            let fullDelta = Core.change(before.picture.sample, after.picture.sample)
            if fullDelta < 0.0002 {
                return false
            }
            if mid.picture.sample.count == after.picture.sample.count,
               Core.change(mid.picture.sample, after.picture.sample) > 0.35 {
                return false
            }
        }
        let gridW = 160, gridH = 120, tileSize = 8
        let cols = gridW / tileSize // 20
        let rows = gridH / tileSize // 15
        let tileCount = cols * rows // 300

        guard let g0 = lumaCache.grid(for: before, scope: scope, width: gridW, height: gridH),
              let g1 = lumaCache.grid(for: mid, scope: scope, width: gridW, height: gridH),
              let g2 = lumaCache.grid(for: after, scope: scope, width: gridW, height: gridH) else { return false }

        let inputRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
        let unrelatedFocusedEditor: CGRect? = {
            guard inputRoles.contains(before.ax.focusedRole),
                  before.ax.focusedRole == after.ax.focusedRole,
                  before.ax.focusedIsEmpty == after.ax.focusedIsEmpty,
                  let f0 = before.ax.focusedFrame, let f2 = after.ax.focusedFrame,
                  f0.close(to: f2, tolerance: 2) else { return nil }
            if f0.insetBy(dx: -24, dy: -24).contains(clickPoint) { return nil }
            return f0
        }()

        struct TileMetrics {
            let sharp: Int
            let meanDiff: Double
            let contrastA: Int
            let contrastB: Int
            var maxContrast: Int { max(contrastA, contrastB) }
        }

        func metrics(_ a: [UInt8], _ b: [UInt8], col: Int, row: Int, pixelThreshold: Int) -> TileMetrics {
            let x0 = col * tileSize
            let y0 = row * tileSize
            var sharp = 0, diffSum = 0
            var minA = 255, maxA = 0, minB = 255, maxB = 0
            for y in y0..<(y0 + tileSize) {
                let rowStart = y * gridW + x0
                for x in 0..<tileSize {
                    let va = Int(a[rowStart + x])
                    let vb = Int(b[rowStart + x])
                    let d = abs(vb - va)
                    if d >= pixelThreshold { sharp += 1 }
                    diffSum += d
                    if va < minA { minA = va }
                    if va > maxA { maxA = va }
                    if vb < minB { minB = vb }
                    if vb > maxB { maxB = vb }
                }
            }
            return TileMetrics(
                sharp: sharp,
                meanDiff: Double(diffSum) / Double(tileSize * tileSize * 255),
                contrastA: maxA - minA,
                contrastB: maxB - minB
            )
        }

        func tileRect(col: Int, row: Int) -> CGRect {
            let w = scope.width / CGFloat(cols)
            let h = scope.height / CGFloat(rows)
            return CGRect(x: scope.minX + CGFloat(col) * w, y: scope.minY + CGFloat(row) * h, width: w, height: h)
        }

        var moving12 = [Bool](repeating: false, count: tileCount)
        var settledMetrics = [TileMetrics?](repeating: nil, count: tileCount)
        var backgroundMovingCount = 0
        var totalChangedTiles = 0

        for row in 0..<rows {
            for col in 0..<cols {
                let idx = row * cols + col
                let m01 = metrics(g0, g1, col: col, row: row, pixelThreshold: 22)
                let m02 = metrics(g0, g2, col: col, row: row, pixelThreshold: 22)
                let m12 = metrics(g1, g2, col: col, row: row, pixelThreshold: 16)

                let rect = tileRect(col: col, row: row)
                let nearClick = abs(rect.midX - clickPoint.x) <= 48 && abs(rect.midY - clickPoint.y) <= 48

                let isMoving = m12.sharp >= 2 || m12.meanDiff >= 0.012
                moving12[idx] = isMoving
                if isMoving && !nearClick {
                    backgroundMovingCount += 1
                }

                if m02.sharp >= 4 && m02.meanDiff >= 0.022 {
                    totalChangedTiles += 1
                }

                let c01 = m01.sharp >= 4 && m01.meanDiff >= 0.022 && m01.maxContrast >= 28
                let c02 = m02.sharp >= 4 && m02.meanDiff >= 0.022 && m02.maxContrast >= 28
                if !nearClick && c01 && c02 && !isMoving && m12.meanDiff <= 0.008 {
                    if timerRects.contains(where: { $0.intersects(rect) }) {
                        continue
                    }
                    if let editor = unrelatedFocusedEditor, editor.intersects(rect) {
                        continue
                    }
                    settledMetrics[idx] = m02
                }
            }
        }

        // Ongoing animation/video or broad redraw (>35% of window) disqualifies unanchored visual fallback.
        guard backgroundMovingCount < 3, totalChangedTiles >= 1, totalChangedTiles * 100 <= tileCount * 35 else { return false }

        var settledCount = 0
        var strongSingleTile = false
        for row in 0..<rows {
            for col in 0..<cols {
                let idx = row * cols + col
                guard let m = settledMetrics[idx] else { continue }
                var adjacentMotion = false
                for dy in -1...1 where (0..<rows).contains(row + dy) {
                    for dx in -1...1 where (0..<cols).contains(col + dx) {
                        if moving12[(row + dy) * cols + (col + dx)] {
                            adjacentMotion = true
                        }
                    }
                }
                if adjacentMotion { continue }
                settledCount += 1
                if m.sharp >= 6 && m.meanDiff >= 0.032 && m.maxContrast >= 48 {
                    strongSingleTile = true
                }
            }
        }

        // Require structured settled UI tiles to represent the majority of changed area (rejects flat brightness flashes).
        guard settledCount >= 1, settledCount * 2 >= totalChangedTiles else { return false }
        return settledCount >= 2 || strongSingleTile
    }

    private enum Region {
        case point(CGPoint)
        case area(CGRect, Evidence)
        case workspace(CGRect)
        case screen

        init(_ action: Action, in frame: Observation, editorBand: CGRect? = nil) {
            if action.kind == .drag || action.kind == .stroke {
                let anchors: [CGPoint]
                if action.kind == .stroke {
                    anchors = (action.points ?? []).map { $0.global(in: frame.bounds) }
                } else {
                    anchors = [
                        action.from?.global(in: frame.bounds),
                        action.to?.global(in: frame.bounds)
                    ].compactMap { $0 }
                }
                if !anchors.isEmpty {
                    let minX = anchors.map(\.x).min() ?? frame.bounds.minX
                    let maxX = anchors.map(\.x).max() ?? frame.bounds.maxX
                    let minY = anchors.map(\.y).min() ?? frame.bounds.minY
                    let maxY = anchors.map(\.y).max() ?? frame.bounds.maxY
                    let expanded = CGRect(
                        x: minX - 80,
                        y: minY - 80,
                        width: (maxX - minX) + 160,
                        height: (maxY - minY) + 160
                    ).intersection(frame.bounds)
                    if !expanded.isNull && !expanded.isEmpty {
                        self = .area(expanded, .target)
                        return
                    }
                }
                self = .screen
                return
            }
            if (action.kind == .text || action.kind == .pasteText),
               let band = editorBand {
                let clipped = band.intersection(frame.bounds)
                if !clipped.isNull && clipped.width >= 8 && clipped.height >= 8 {
                    self = .area(clipped, .editor)
                    return
                }
            }
            if (action.kind == .text || action.kind == .pasteText || ActionFeedback.isEditorEditingKey(action, in: frame)),
               !ActionFeedback.nonFieldContainerRoles.contains(frame.ax.focusedRole),
               TextInputGate.isEditableFocus(in: frame, secureEventInput: false),
               let field = frame.ax.focusedFrame, field.intersects(frame.bounds) {
                self = .area(field, .editor)
            } else if action.kind == .pasteTable, (try? action.target(in: frame)) == nil {
                let win = frame.effectiveWindowBounds.intersection(frame.bounds)
                let scope = (win.isNull || win.isEmpty) ? frame.bounds : win
                self = .workspace(scope)
            } else if (try? action.target(in: frame)) == nil,
                      (action.kind == .text || action.kind == .pasteText ||
                       (action.kind == .key && !ActionFeedback.isEditableRole(frame.ax.focusedRole))) {
                let win = frame.effectiveWindowBounds.intersection(frame.bounds)
                let scope = (win.isNull || win.isEmpty) ? frame.bounds : win
                if !scope.isNull && !scope.isEmpty {
                    self = .workspace(scope)
                } else {
                    self = .screen
                }
            } else if let point = try? action.target(in: frame) {
                if action.kind == .scroll {
                    let window = frame.viewport(at: point)
                    let viewport = window.contains(point) ? window : frame.bounds
                    let w = viewport.width / 2, h = viewport.height / 2
                    let box = CGRect(x: point.x - w / 2, y: point.y - h / 2, width: w, height: h)
                    self = .area(box.intersection(viewport), .viewport)
                } else {
                    self = .point(action.to?.global(in: frame.bounds) ?? point)
                }
            } else {
                self = .screen
            }
        }

        var evidence: Evidence {
            switch self {
            case .point: return .target
            case .area(_, let type): return type
            case .workspace, .screen: return .screen
            }
        }

        func matchesFocusedEditor(in frame: Observation) -> Bool {
            guard let focusRect = frame.ax.focusedFrame, !focusRect.isNull, !focusRect.isEmpty else {
                return true
            }
            let expanded = focusRect.insetBy(dx: -40, dy: -40)
            switch self {
            case .point(let pt):
                return expanded.contains(pt)
            case .area(let rect, _), .workspace(let rect):
                return expanded.intersects(rect)
            case .screen:
                return true
            }
        }

        struct Control: Hashable {
            let role: String
            let label: String?
            let canPress: Bool
        }

        func controls(_ frame: Observation) -> [Control: Int] {
            var counts = [Control: Int]()
            for item in frame.ax.items where !item.windowControl {
                var label: String? = item.label
                switch self {
                case .point(let point) where !item.frame.contains(point):
                    guard item.frame.insetBy(dx: -64, dy: -80).contains(point) else { continue }
                    label = nil
                case .area(let area, _) where !item.frame.intersects(area):
                    continue
                case .workspace(let area) where !item.frame.intersects(area):
                    continue
                default:
                    break
                }
                counts[Control(role: item.role, label: label, canPress: item.canPress), default: 0] += 1
            }
            return counts
        }

        func differs(_ before: Observation, _ after: Observation, total: Double, editingKey: Bool,
                     crossStream: Bool = false, strokePatch: inout StrokePatch?, stroke: Bool) -> Bool {
            switch self {
            case .point(let point):
                let a = before.picture.patch(point, in: before.bounds)
                let b = after.picture.patch(point, in: after.bounds)
                let interiorScope = crossStream ? ActionFeedback.crossStreamInteriorRect(before: before, after: after) : nil
                if !a.isEmpty && !b.isEmpty {
                    if crossStream {
                        let imgW = CGFloat(max(1, before.picture.image.width))
                        let imgH = CGFloat(max(1, before.picture.image.height))
                        let halfW = 44.0 * before.bounds.width / imgW
                        let halfH = 24.0 * before.bounds.height / imgH
                        let patchBounds = CGRect(x: point.x - halfW, y: point.y - halfH, width: halfW * 2, height: halfH * 2)
                        let patchInsideInterior = interiorScope?.contains(patchBounds) ?? false
                        if Core.change(a, b) >= 0.012 && !Picture.samePatch(a, b, strict: patchInsideInterior) {
                            return true
                        }
                    } else if !Picture.samePatch(a, b, strict: true) {
                        return true
                    }
                }
                // Detect dropdowns, popovers, tab highlight switches, and adjacent grid digit updates
                // within a bounded local UI neighborhood (-115..+115pt X, -85..+175pt Y) without bleeding into distant video panes.
                func neighborhood(_ frame: Observation) -> [UInt8]? {
                    let scope: CGRect
                    if let interiorScope {
                        scope = interiorScope
                    } else {
                        let win = frame.effectiveWindowBounds.intersection(frame.bounds)
                        scope = (win.isNull || win.isEmpty) ? frame.bounds : win
                    }
                    let box = CGRect(x: point.x - 115, y: point.y - 85, width: 230, height: 260).intersection(scope)
                    guard box.width >= 50, box.height >= 40 else { return nil }
                    let image = frame.picture.image
                    let scaleX = CGFloat(image.width) / frame.bounds.width
                    let scaleY = CGFloat(image.height) / frame.bounds.height
                    let pixels = CGRect(
                        x: (box.minX - frame.bounds.minX) * scaleX,
                        y: (box.minY - frame.bounds.minY) * scaleY,
                        width: box.width * scaleX,
                        height: box.height * scaleY
                    )
                    guard let crop = image.cropping(to: pixels.integral) else { return nil }
                    return try? Picture.luma(crop, width: 144, height: 96)
                }
                if let na = neighborhood(before), let nb = neighborhood(after), na.count == nb.count, !na.isEmpty {
                    var shift = 0
                    for i in na.indices { shift += Int(nb[i]) - Int(na[i]) }
                    shift /= na.count
                    var diffSum = 0
                    for i in na.indices { diffSum += abs(Int(nb[i]) - Int(na[i]) - shift) }
                    let meanAdjustedChange = Double(diffSum) / Double(na.count * 255)
                    if meanAdjustedChange > (crossStream ? 0.012 : 0.0032) {
                        return true
                    }
                }
                return false
            case .area(let rect, let type):
                func sample(_ frame: Observation) -> [UInt8]? {
                    let image = frame.picture.image
                    let box = rect.intersection(frame.bounds)
                    guard !box.isEmpty else { return nil }
                    let scaleX = CGFloat(image.width) / frame.bounds.width
                    let scaleY = CGFloat(image.height) / frame.bounds.height
                    let pixels = CGRect(
                        x: (box.minX - frame.bounds.minX) * scaleX,
                        y: (box.minY - frame.bounds.minY) * scaleY,
                        width: box.width * scaleX,
                        height: box.height * scaleY
                    )
                    guard let crop = image.cropping(to: pixels.integral) else { return nil }
                    return try? Picture.luma(crop, width: 160, height: 64)
                }
                guard let a = sample(before), let b = sample(after) else { return false }
                let editorThreshold = editingKey ? 0.016 : 0.001
                let nonEditorThreshold = crossStream ? 0.012 : 0.003
                let changed = Core.change(a, b) > (type == .editor ? editorThreshold : nonEditorThreshold)
                if stroke && type == .target {
                    strokePatch = StrokePatch(rect: rect, before: a, after: b)
                }
                return changed
            case .workspace(let rect):
                let floor = crossStream ? 0.012 : 0.00012
                if rect.close(to: before.bounds, tolerance: 2) {
                    return total > floor
                }
                let targetRect: CGRect
                if crossStream, let interior = ActionFeedback.crossStreamInteriorRect(before: before, after: after) {
                    let clipped = rect.intersection(interior)
                    targetRect = (!clipped.isNull && clipped.width >= 24 && clipped.height >= 24) ? clipped : rect
                } else {
                    targetRect = rect
                }
                func sampleWorkspace(_ frame: Observation) -> [UInt8]? {
                    let image = frame.picture.image
                    let box = targetRect.intersection(frame.bounds)
                    guard !box.isEmpty else { return nil }
                    let scaleX = CGFloat(image.width) / frame.bounds.width
                    let scaleY = CGFloat(image.height) / frame.bounds.height
                    let pixels = CGRect(
                        x: (box.minX - frame.bounds.minX) * scaleX,
                        y: (box.minY - frame.bounds.minY) * scaleY,
                        width: box.width * scaleX,
                        height: box.height * scaleY
                    )
                    guard let crop = image.cropping(to: pixels.integral) else { return nil }
                    return try? Picture.luma(crop, width: 320, height: 200)
                }
                if let a = sampleWorkspace(before), let b = sampleWorkspace(after) {
                    return Core.change(a, b) > floor
                }
                return total > (crossStream ? 0.012 : 0.0012)
            case .screen:
                return total > (crossStream ? 0.012 : 0.00012)
            }
        }
    }
}

struct PostActionSettleResult: Sendable, Equatable {
    let accepted: Bool
    let reason: String
    let wholeDelta: Double
    let patchDelta: Double?
    let axJaccard: Double
}

/// Deterministic `<0.5ms` 6-point gate deciding whether a speculative early post-action
/// observation matches the settled frame closely enough to commit without re-planning.
enum PostActionSettleGate {
    private struct QuantizedAXKey: Hashable {
        let role: String
        let label: String
        let x: Int
        let y: Int
        let w: Int
        let h: Int
    }

    private static let tileCols = PopoverSpatialMask.gridCols // 20
    private static let tileRows = PopoverSpatialMask.gridRows // 10
    private static let tileWidth = PopoverSpatialMask.cellWidth // 16
    private static let tileHeight = PopoverSpatialMask.cellHeight // 20

    static func hasEarlyPixelChange(
        previous: Observation,
        early: Observation,
        expectedWindowTopologySeq: UInt64,
        currentWindowTopologySeq: UInt64
    ) -> Bool {
        guard WindowFrames.hasContent(luma320x200: early.picture.sample) else {
            return false
        }
        if currentWindowTopologySeq != expectedWindowTopologySeq {
            return true
        }
        return Core.change(previous.picture.sample, early.picture.sample) >= 0.012
    }

    static func axJaccard(_ a: [AXItem], _ b: [AXItem]) -> Double {
        if a.isEmpty && b.isEmpty { return 1.0 }
        if a.isEmpty || b.isEmpty { return 0.0 }
        func quantizedSet(_ items: [AXItem]) -> Set<QuantizedAXKey> {
            var out = Set<QuantizedAXKey>()
            out.reserveCapacity(items.count)
            for item in items where !item.windowControl {
                let x = item.frame.minX.isFinite ? Int((item.frame.minX / 8.0).rounded()) : 0
                let y = item.frame.minY.isFinite ? Int((item.frame.minY / 8.0).rounded()) : 0
                let w = item.frame.width.isFinite ? Int((item.frame.width / 8.0).rounded()) : 0
                let h = item.frame.height.isFinite ? Int((item.frame.height / 8.0).rounded()) : 0
                out.insert(QuantizedAXKey(role: item.role, label: item.label, x: x, y: y, w: w, h: h))
            }
            return out
        }
        let sa = quantizedSet(a)
        let sb = quantizedSet(b)
        if sa.isEmpty && sb.isEmpty { return 1.0 }
        if sa.isEmpty || sb.isEmpty { return 0.0 }
        let inter = sa.intersection(sb).count
        let union = sa.count + sb.count - inter
        guard union > 0 else { return 0.0 }
        return Double(inter) / Double(union)
    }

    static func verify(
        early: Observation,
        settled: Observation,
        settledEvidence: ActionFeedback.Evidence,
        targetPoint: CGPoint?,
        expectedWindowTopologySeq: UInt64,
        currentWindowTopologySeq: UInt64,
        earlyHasFreshAX: Bool = false,
        checkLiveSecureInput: Bool = true
    ) -> PostActionSettleResult {
        // 1. Privacy / Secure Input Hard Abort
        let privacyBlocked = (checkLiveSecureInput && AudioInputGuard.shared.isScreenLocked)
            || (TurboPrivacyPolicy.isPrivacyEnforced && (
                early.ax.secure
                || settled.ax.secure
                || early.limitedSharing
                || settled.limitedSharing
                || PrivacySurfacePolicy.isEphemeralOnly(frame: early, checkLiveSecureInput: checkLiveSecureInput)
                || PrivacySurfacePolicy.isEphemeralOnly(frame: settled, checkLiveSecureInput: checkLiveSecureInput)
            ))
        if privacyBlocked {
            return PostActionSettleResult(
                accepted: false,
                reason: "privacy_or_secure",
                wholeDelta: 1.0,
                patchDelta: nil,
                axJaccard: 0.0
            )
        }

        // 2. Surface & Topology Identity
        let titleMismatch = earlyHasFreshAX && early.ax.windowTitle != settled.ax.windowTitle
        let modalMismatch = earlyHasFreshAX && early.ax.hasModalOrSheet != settled.ax.hasModalOrSheet
        if early.pid != settled.pid
            || early.bundle != settled.bundle
            || early.windowID != settled.windowID
            || early.isDesktop != settled.isDesktop
            || expectedWindowTopologySeq != currentWindowTopologySeq
            || !early.bounds.close(to: settled.bounds, tolerance: 2.0)
            || !early.effectiveWindowBounds.close(to: settled.effectiveWindowBounds, tolerance: 2.0)
            || titleMismatch
            || modalMismatch {
            return PostActionSettleResult(
                accepted: false,
                reason: "surface_mismatch",
                wholeDelta: 1.0,
                patchDelta: nil,
                axJaccard: 0.0
            )
        }

        let wholeDelta = Core.change(early.picture.sample, settled.picture.sample)

        // 3. Loaded & Non-Blank
        if settledEvidence == .loading
            || !WindowFrames.hasContent(luma320x200: early.picture.sample)
            || !WindowFrames.hasContent(luma320x200: settled.picture.sample) {
            return PostActionSettleResult(
                accepted: false,
                reason: "loading_or_blank",
                wholeDelta: wholeDelta,
                patchDelta: nil,
                axJaccard: 0.0
            )
        }

        // 4. AX Digest Stability
        let jaccard = axJaccard(early.ax.items, settled.ax.items)
        if earlyHasFreshAX {
            let focusedFrameStable: Bool
            switch (early.ax.focusedFrame, settled.ax.focusedFrame) {
            case (nil, nil): focusedFrameStable = true
            case let (fa?, fb?): focusedFrameStable = fa.close(to: fb, tolerance: 2.0)
            default: focusedFrameStable = false
            }
            if jaccard < 0.92
                || early.ax.focusedRole != settled.ax.focusedRole
                || !focusedFrameStable {
                return PostActionSettleResult(
                    accepted: false,
                    reason: "ax_changed",
                    wholeDelta: wholeDelta,
                    patchDelta: nil,
                    axJaccard: jaccard
                )
            }
        }

        // 5. Whole-Window Stability & Anti-Video Flicker
        let wholeLimit = earlyHasFreshAX ? 0.008 : 0.006
        if wholeDelta > wholeLimit {
            return PostActionSettleResult(
                accepted: false,
                reason: "window_changed",
                wholeDelta: wholeDelta,
                patchDelta: nil,
                axJaccard: jaccard
            )
        }
        if hasNonTimerMovingTile(early: early, settled: settled) {
            return PostActionSettleResult(
                accepted: false,
                reason: "moving_tiles",
                wholeDelta: wholeDelta,
                patchDelta: nil,
                axJaccard: jaccard
            )
        }

        // 6. Target-ROI Strict Patch Verification
        var patchDelta: Double?
        if let pt = targetPoint {
            guard pt.x.isFinite, pt.y.isFinite,
                  early.bounds.width > 0, early.bounds.height > 0,
                  settled.bounds.width > 0, settled.bounds.height > 0,
                  early.bounds.contains(pt), settled.bounds.contains(pt) else {
                return PostActionSettleResult(
                    accepted: false,
                    reason: "target_roi_changed",
                    wholeDelta: wholeDelta,
                    patchDelta: nil,
                    axJaccard: jaccard
                )
            }
            let p1 = early.picture.patch(pt, in: early.bounds)
            let p2 = settled.picture.patch(pt, in: settled.bounds)
            guard !p1.isEmpty, !p2.isEmpty, p1.count == p2.count else {
                return PostActionSettleResult(
                    accepted: false,
                    reason: "target_roi_changed",
                    wholeDelta: wholeDelta,
                    patchDelta: nil,
                    axJaccard: jaccard
                )
            }
            let pd = Core.change(p1, p2)
            patchDelta = pd
            if !Picture.samePatch(p1, p2, strict: true) || pd > 0.0030 {
                return PostActionSettleResult(
                    accepted: false,
                    reason: "target_roi_changed",
                    wholeDelta: wholeDelta,
                    patchDelta: pd,
                    axJaccard: jaccard
                )
            }
        }

        return PostActionSettleResult(
            accepted: true,
            reason: "accepted",
            wholeDelta: wholeDelta,
            patchDelta: patchDelta,
            axJaccard: jaccard
        )
    }

    private static func hasNonTimerMovingTile(early: Observation, settled: Observation) -> Bool {
        let width = Picture.sampleWidth
        let height = Picture.sampleHeight
        let expectedCount = width * height
        let a = early.picture.sample
        let b = settled.picture.sample
        guard a.count == expectedCount, b.count == expectedCount else { return true }

        let bounds = early.bounds
        let sx = bounds.width > 0 ? CGFloat(width) / bounds.width : 0
        let sy = bounds.height > 0 ? CGFloat(height) / bounds.height : 0
        var timerSampleRects = [CGRect]()
        let readouts = early.ax.readouts + settled.ax.readouts
        for readout in readouts where readout.isTimerLike {
            let expanded = readout.frame.insetBy(dx: -4, dy: -4)
            guard sx > 0, sy > 0, !expanded.isNull, !expanded.isEmpty else { continue }
            timerSampleRects.append(CGRect(
                x: (expanded.minX - bounds.minX) * sx,
                y: (expanded.minY - bounds.minY) * sy,
                width: expanded.width * sx,
                height: expanded.height * sy
            ))
        }

        let cols = tileCols
        let rows = tileRows
        let cw = tileWidth
        let ch = tileHeight
        let menuBarSampleY: Int
        if early.isDesktop, bounds.height > 0 {
            menuBarSampleY = min(ch, max(1, Int(ceil((38.0 / bounds.height) * CGFloat(height)))))
        } else {
            menuBarSampleY = 0
        }
        if timerSampleRects.isEmpty {
            return a.withUnsafeBufferPointer { bufA in
                b.withUnsafeBufferPointer { bufB in
                    guard let pa = bufA.baseAddress, let pb = bufB.baseAddress else { return true }
                    return cpt_moving_tile_mask(pa, pb, expectedCount, width, height, nil, menuBarSampleY, nil) > 0
                }
            }
        }
        return withUnsafeTemporaryAllocation(of: UInt64.self, capacity: 4) { skipBuf in
            skipBuf.initialize(repeating: 0)
            for row in 0..<rows {
                let yStart = row * ch
                for col in 0..<cols {
                    let xStart = col * cw
                    let tileBox = CGRect(x: xStart, y: yStart, width: cw, height: ch)
                    if timerSampleRects.contains(where: { $0.intersects(tileBox) }) {
                        let tileIdx = row * cols + col
                        skipBuf[tileIdx >> 6] |= (UInt64(1) << (tileIdx & 63))
                    }
                }
            }
            return a.withUnsafeBufferPointer { bufA in
                b.withUnsafeBufferPointer { bufB in
                    guard let pa = bufA.baseAddress, let pb = bufB.baseAddress,
                          let skipPtr = skipBuf.baseAddress else { return true }
                    return cpt_moving_tile_mask(pa, pb, expectedCount, width, height, skipPtr, menuBarSampleY, nil) > 0
                }
            }
        }
    }
}
