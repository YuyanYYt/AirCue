import Foundation
import CoreGraphics

/// Verify the visible label at the proposed position. This never chooses an
/// app or infers an intent from the user's words. A contradiction takes
/// precedence over an OCR match, and missing evidence goes to grounding.
enum LiveControlEvidence {
    static func supports(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil,
                         lines: [VisualSearch.Line]?) -> Bool {
        controlBounds(label, at:point, in:frame, hit:hit, lines:lines) != nil
    }

    static func controlBounds(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil,
                              lines: [VisualSearch.Line]?) -> CGRect? {
        let viewport = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !frame.ax.secure, !frame.limitedSharing, viewport.contains(point), hit?.windowControl != true else { return nil }
        func key(_ text: String) -> String {
            text.precomposedStringWithCanonicalMapping.lowercased().filter { !$0.isWhitespace }
        }
        let expected = key(label)
        guard !expected.isEmpty else { return nil }
        var items = frame.ax.items
        if let hit { items.append(hit) }
        let atPoint = items.filter { $0.frame.contains(point) }
        guard !atPoint.contains(where: \.windowControl) else { return nil }
        let controls = atPoint.filter {
            ($0.canPress || $0.isEditableInput) && !$0.label.trimmed.isEmpty &&
            $0.frame.height <= viewport.height / 3 && viewport.contains($0.frame.center)
        }
        if !controls.isEmpty {
            guard controls.allSatisfy({ key($0.label) == expected }) else { return nil }
            return controls.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }?.frame
        }
        let nearby = (lines ?? []).filter {
            $0.confidence >= 0.5 && viewport.contains($0.rect.center) &&
                $0.rect.insetBy(dx:-3, dy:-3).contains(point)
        }
        guard nearby.count == 1, key(nearby[0].value) == expected else { return nil }
        return nearby[0].rect
    }
}

/// An untrusted coordinate can enter the normal executor once, and only on
/// the same foreground surface the user was looking at when they spoke.
@MainActor struct LiveTapProposal {
    let request: LiveRequest
    let source: LiveSceneSampler.Evidence

    func candidate(in frame: Observation, after previous: LiveTapRecord?) -> Action? {
        evaluate(in:frame, after:previous).action
    }

    func evaluate(in frame: Observation, after previous: LiveTapRecord?) -> (action:Action?, reason:String) {
        guard let tap = request.decision.proposedTap, let point = tap.point?.global(in:frame.bounds)
        else { return (nil, "invalid_proposal") }
        if let reason = source.rejection(of:tap, in:frame) { return (nil, reason) }
        guard source.supports(request.decision.text, at:point, in:frame) else {
            return (nil, source.recognitionReady ? "label_unconfirmed" : "no_control_ocr_pending")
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

    init(in frame: Observation, at point: CGPoint, control: CGRect? = nil) {
        self.pid = frame.pid
        self.window = frame.windowID
        self.point = point
        self.control = control
    }

    func sameWindow(_ frame: Observation) -> Bool {
        pid == frame.pid && window == frame.windowID
    }

    func repeats(_ action: Action, in frame: Observation) -> Bool {
        guard sameWindow(frame), [.click, .clickElement, .confirm, .mouseDown].contains(action.kind),
              let next = try? action.target(in: frame) else { return false }
        return control?.contains(next) == true || hypot(point.x - next.x, point.y - next.y) < 15
    }
}

enum LiveClickReview {
    /// Distinguish an observable transition from fulfillment of the goal.
    /// Only the model seeing the post-action image can decide the latter.
    static func canReview(_ evidence: ActionFeedback.Evidence) -> Bool {
        switch evidence {
        case .unchanged, .background, .focus, .focusReady, .window: return false
        case .title, .controls, .target, .editor, .viewport, .content, .screen, .loading: return true
        }
    }

    enum Result: Equatable {
        case finish(String), ask(String), click, observe, fallback
    }

    static func interpret(_ decision: LiveDecision, loading: Bool, waited: Bool) -> Result {
        switch decision.kind {
        case .finish: return loading ? .fallback : .finish(decision.text)
        case .answer: return .fallback
        case .ask: return .ask(decision.text)
        case .observe: return waited ? .fallback : .observe
        case .click: return loading || decision.proposedTap == nil ? .fallback : .click
        case .delegate, .steer, .cancel: return .fallback
        }
    }
}
