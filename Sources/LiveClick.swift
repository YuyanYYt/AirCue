import Foundation
import CoreGraphics

/// The model chooses the target. Local text is a veto only when it actually
/// identifies a different control. Missing text carries no negative vote.
enum LiveControlEvidence {
    private enum Match {
        case conflict, neutral, confirmed(CGRect)
    }

    static func supports(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil,
                         lines: [VisualSearch.Line]?) -> Bool {
        if case .conflict = match(label, at:point, in:frame, hit:hit, lines:lines) { return false }
        return true
    }

    static func controlBounds(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil,
                              lines: [VisualSearch.Line]?) -> CGRect? {
        if case .confirmed(let rect) = match(label, at:point, in:frame, hit:hit, lines:lines) { return rect }
        return nil
    }

    private static func match(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem?,
                              lines: [VisualSearch.Line]?) -> Match {
        let viewport = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !frame.ax.secure, !frame.limitedSharing, viewport.contains(point), hit?.windowControl != true,
              hit?.isProtectedInput != true, !label.trimmed.isEmpty else { return .conflict }
        func key(_ text: String) -> String {
            let normalized = text.folding(options:[.widthInsensitive, .caseInsensitive],
                                          locale:Locale(identifier:"en_US_POSIX"))
                .precomposedStringWithCanonicalMapping.filter { !$0.isWhitespace }
            // A glyph alone is an icon. A number alone may be the entire target.
            return normalized.contains(where: { $0.isLetter || $0.isNumber }) ? normalized : ""
        }
        func labelsCompatible(_ actual: String, _ expected: String) -> Bool {
            if actual == expected { return true }
            guard !actual.isEmpty && !expected.isEmpty else { return false }
            // Strip parenthesized shortcut hints (e.g. "搜索(⇧⌘f)") or trailing unread counts ("重要64")
            // while keeping pure numeric targets (e.g. episode "170" vs "171") strictly distinct.
            func core(_ s: String) -> String {
                var out = s
                if let paren = out.range(of: "("), paren.lowerBound > out.startIndex {
                    out = String(out[..<paren.lowerBound])
                }
                let strippedDigits = String(out.reversed().drop(while: { $0.isNumber }).reversed())
                if !strippedDigits.isEmpty && strippedDigits.contains(where: { $0.isLetter }) {
                    out = strippedDigits
                }
                return out
            }
            let ca = core(actual), ce = core(expected)
            if !ca.isEmpty && ca == ce { return true }
            if ce.count >= 2 && ca.contains(ce) { return true }
            if ca.count >= 2 && ce.contains(ca) { return true }
            return false
        }
        let expected = key(label)
        var items = frame.ax.items
        if let hit { items.append(hit) }
        let atPoint = items.filter { $0.frame.contains(point) }
        guard !atPoint.contains(where: { $0.windowControl || $0.isProtectedInput })
        else { return .conflict }
        let controls = atPoint.filter {
            ($0.canPress || $0.isEditableInput) && $0.frame.height <= viewport.height / 3 &&
                viewport.contains($0.frame.center)
        }
        // A containing card/row is not the label of its smaller button.
        if let inner = controls.min(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            var confirmed = false
            for control in controls {
                if control.frame.contains(inner.frame) &&
                    control.frame.width * control.frame.height > inner.frame.width * inner.frame.height * 1.25 { continue }
                let actual = key(control.label)
                guard !actual.isEmpty else { continue }
                guard labelsCompatible(actual, expected) else { return .conflict }
                confirmed = true
            }
            if confirmed { return .confirmed(inner.frame) }
        }
        // Do not treat nearby captions, low-confidence OCR or ambiguous
        // overlapping lines as proof against an icon or an image.
        guard let lines else { return .neutral }
        let direct = lines.filter {
            $0.confidence >= 0.85 && viewport.contains($0.rect.center) &&
                $0.rect.contains(point) && !key($0.value).isEmpty
        }
        guard let line = direct.first, direct.count == 1 else { return .neutral }
        return labelsCompatible(key(line.value), expected) ? .confirmed(line.rect) : .conflict
    }
}

/// An untrusted coordinate can enter the normal executor once, and only on
/// the same foreground surface the user was looking at when they spoke.
@MainActor struct LiveTapProposal {
    let request: LiveRequest
    let source: LiveSceneSampler.Evidence

    func permits(_ action: Action, in frame: Observation) -> Bool {
        switch request.decision.kind {
        case .click:
            return action == request.decision.proposedTap && source.permits(action, in: frame)
        case .perform:
            return action == request.decision.operation && source.operationRejection(action, in: frame) == nil
        default: return false
        }
    }

    func candidate(in frame: Observation, after previous: LiveTapRecord?) -> Action? {
        evaluate(in:frame, after:previous).action
    }

    func evaluate(in frame: Observation, after previous: LiveTapRecord?) -> (action:Action?, reason:String) {
        if let action = request.decision.operation, request.decision.kind == .perform {
            if let reason = source.operationRejection(action, in: frame) { return (nil, reason) }
            guard previous?.repeats(action, in: frame) != true else { return (nil, "repeat") }
            return (action, "confirmed")
        }
        guard let tap = request.decision.proposedTap, let point = tap.point?.global(in:frame.bounds)
        else { return (nil, "invalid_proposal") }
        if let reason = source.rejection(of:tap, in:frame) { return (nil, reason) }
        guard source.supports(request.decision.text, at:point, in:frame) else {
            return (nil, "control_conflict")
        }
        guard previous?.repeats(tap, in:frame) != true else { return (nil, "repeat") }
        return (tap, "confirmed")
    }
}

/// Keep the delivered point across a model handoff, even when focus changed.
/// Replanning must not turn uncertainty into a second toggle or submission.
struct LiveTapRecord {
    let pid: pid_t
    let window: CGWindowID
    let point: CGPoint
    let control: CGRect?
    let action: Action?

    init(in frame: Observation, at point: CGPoint, control: CGRect? = nil, action: Action? = nil) {
        self.pid = frame.pid
        self.window = frame.windowID
        self.point = point
        self.control = control
        self.action = action
    }

    func sameWindow(_ frame: Observation) -> Bool {
        pid == frame.pid && window == frame.windowID
    }

    func repeats(_ nextAction: Action, in frame: Observation) -> Bool {
        guard sameWindow(frame) else { return false }
        if [.click, .clickElement, .confirm, .mouseDown].contains(nextAction.kind),
           let next = try? nextAction.target(in: frame) {
            if let prev = action, ![.click, .clickElement, .confirm, .mouseDown].contains(prev.kind) {
                return false
            }
            return control?.contains(next) == true || hypot(point.x - next.x, point.y - next.y) < 15
        }
        guard let prev = action, prev.kind == nextAction.kind else { return false }
        switch nextAction.kind {
        case .text: return prev.text == nextAction.text
        case .activate: return prev.app?.lowercased() == nextAction.app?.lowercased()
        case .close: return prev.close_target == nextAction.close_target && prev.app?.lowercased() == nextAction.app?.lowercased()
        case .search: return prev.scope == nextAction.scope && prev.text == nextAction.text
        case .drag: return prev.from == nextAction.from && prev.to == nextAction.to
        case .key: return prev.keys == ["RETURN"] && nextAction.keys == ["RETURN"]
        case .scroll: return false
        default: return false
        }
    }
}

enum LiveClickReview {
    /// Compare the same rectangle in screen points even if the model and the
    /// executor captured at different pixel densities. Surface identity and
    /// geometry must already have been checked by the caller.
    static func patch(in frame: Observation, at point: CGPoint, matching reference: CGImage) -> [UInt8] {
        let image = frame.picture.image
        if image.width == reference.width && image.height == reference.height {
            return frame.picture.patch(point, in: frame.bounds)
        }
        let dx = CGFloat(image.width) / CGFloat(reference.width)
        let dy = CGFloat(image.height) / CGFloat(reference.height)
        let x = (point.x - frame.bounds.minX) * CGFloat(image.width) / frame.bounds.width
        let y = (point.y - frame.bounds.minY) * CGFloat(image.height) / frame.bounds.height
        let rect = CGRect(x:x - 44 * dx, y:y - 24 * dy, width:88 * dx, height:48 * dy).integral
        guard let crop = image.cropping(to:rect) else { return [] }
        return (try? Picture.luma(crop, width:88, height:48)) ?? []
    }

    /// An animated neighbor can fill much of the normal patch. Fall back to a
    /// strict comparison of its center only when that center has structure.
    static func stablePoint(_ old: [UInt8], _ new: [UInt8]) -> Bool {
        guard old.count == 88 * 48, new.count == old.count,
              WindowFrames.hasContent(old), WindowFrames.hasContent(new) else { return false }
        if Picture.samePatch(old, new, strict:false) { return true }
        func center(_ patch: [UInt8]) -> [UInt8] {
            var result = [UInt8]()
            result.reserveCapacity(32 * 24)
            for y in 12..<36 {
                result.append(contentsOf: patch[(y * 88 + 28)..<(y * 88 + 60)])
            }
            return result
        }
        let a = center(old), b = center(new)
        return WindowFrames.hasContent(a) && WindowFrames.hasContent(b) && Core.change(a,b) < 0.035
    }

    /// Recheck a model's result against the current visible window. A video,
    /// carousel or illustration can move in one region while the surrounding
    /// controls stay put. A broad redraw needs another observation.
    static func stableResult(from before: Observation, to after: Observation) -> Bool {
        let old = before.picture.sample, new = after.picture.sample
        let width = 320, height = 200 // Picture.sample dimensions
        guard old.count == width * height, new.count == old.count else { return false }
        let window = before.effectiveWindowBounds.intersection(before.bounds)
        guard !window.isEmpty else { return false }
        let sx = CGFloat(width) / before.bounds.width, sy = CGFloat(height) / before.bounds.height
        let x0 = max(0, Int((window.minX - before.bounds.minX) * sx))
        let y0 = max(0, Int((window.minY - before.bounds.minY) * sy))
        let x1 = min(width, Int((window.maxX - before.bounds.minX) * sx))
        let y1 = min(height, Int((window.maxY - before.bounds.minY) * sy))
        let area = (x1 - x0) * (y1 - y0)
        guard area > 0 else { return false }
        var changed = 0, busy = 0, stableEdges = 0, cells = 0
        // Work on the existing low-resolution sample. No crop, screenshot,
        // recognition wait or additional request is needed.
        for y in stride(from:y0, to:y1, by:20) {
            for x in stride(from:x0, to:x1, by:20) {
                let right = min(x + 20, x1), bottom = min(y + 20, y1)
                var delta = 0, low = UInt8.max, high = UInt8.min
                for row in y..<bottom {
                    for i in (row * width + x)..<(row * width + right) {
                        if abs(Int(old[i]) - Int(new[i])) > 20 { delta += 1 }
                        low = min(low, old[i])
                        high = max(high, old[i])
                    }
                }
                let pixels = (right - x) * (bottom - y)
                changed += delta
                cells += 1
                if delta * 5 > pixels { busy += 1 }
                if delta * 20 < pixels && high - low > 32 { stableEdges += 1 }
            }
        }
        if changed * 100 < area * 12 { return true }
        return changed * 100 < area * 40 && busy * 2 < cells && stableEdges >= 3
    }

    /// Distinguish an observable transition from fulfillment of the goal.
    /// Only the model seeing the post-action image can decide the latter.
    static func canReview(_ evidence: ActionFeedback.Evidence) -> Bool {
        switch evidence {
        case .unchanged, .background, .focus, .focusReady, .window: return false
        case .title, .controls, .target, .editor, .viewport, .content, .screen, .output, .loading: return true
        }
    }

    static func canReview(_ evidence: ActionFeedback.Evidence, for kind: Kind) -> Bool {
        switch kind {
        case .activate:
            switch evidence {
            case .unchanged, .background, .focus, .focusReady: return false
            case .window, .title, .controls, .target, .editor, .viewport, .content, .screen, .output, .loading: return true
            }
        case .key, .text, .search:
            switch evidence {
            case .unchanged, .background: return false
            case .focus, .focusReady, .window, .title, .controls, .target, .editor, .viewport, .content, .screen, .output, .loading: return true
            }
        case .scroll, .drag:
            switch evidence {
            case .unchanged, .background, .focus, .focusReady, .window: return false
            case .title, .controls, .target, .editor, .viewport, .content, .screen, .output, .loading: return true
            }
        default:
            return canReview(evidence)
        }
    }

    static func canFinish(_ decision: LiveDecision, evidence: ActionFeedback.Evidence,
                          refreshed: Bool, multiStep: Bool, action: Action? = nil) -> Bool {
        guard decision.kind == .finish, decision.remaining?.trimmed.isEmpty != false else { return false }
        let focusShortcuts: Set<String> = ["TAB", "SHIFT+TAB", "CMD+L", "CMD+F"]
        let allowsFocusCompletion = action?.kind == .key &&
            (action?.keys.flatMap(LiveOperation.normalizedChord).map { focusShortcuts.contains($0) } ?? false)
        let blocked: [ActionFeedback.Evidence] = allowsFocusCompletion
            ? [.unchanged, .background, .loading]
            : [.unchanged, .focus, .focusReady, .background, .loading]
        guard !blocked.contains(evidence) else { return false }
        return !(multiStep || refreshed || evidence == .output) || decision.evidence?.trimmed.isEmpty == false
    }

    enum Result: Equatable {
        case finish(String), ask(String), click, perform, observe, pause(String), cancel(String), fallback
    }

    static func interpret(_ decision: LiveDecision, loading: Bool, waited: Bool) -> Result {
        switch decision.kind {
        case .finish: return loading ? .fallback : .finish(decision.text)
        case .answer: return .fallback
        case .ask: return .ask(decision.text)
        case .observe: return waited ? .fallback : .observe
        case .click: return loading || decision.proposedTap == nil ? .fallback : .click
        case .perform: return loading || decision.operation == nil ? .fallback : .perform
        case .delegate, .steer, .cancel, .resume, .pause, .status, .ignore: return .fallback
        }
    }
}
