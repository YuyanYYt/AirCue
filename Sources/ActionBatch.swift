import Carbon
import CoreGraphics
import Foundation

/// Safe, strictly bounded micro-batch execution adapted from `VisionPlanning.ActionBatch`
/// with 4/4 consensus whitelist & 5-gate circuit breakers.
///
/// Allowed micro-sequences (max 3 total actions, max 1 click on step 1 only):
/// - `[click/click_element (focusable editor)] -> [text] (-> [key(["RETURN"])] when safe)`
/// - `[click/click_element] -> [key(["CMD","A"])] -> [text]`
/// - `[text] -> [key(["RETURN"])]` (when safe)
/// - `[click/click_element] -> [wait(<=600ms)]`
///
/// Every queued action still flows through the main loop's `Core.review`, `LiveDispatchGate`,
/// `StepFence`, and `DestructiveGuard` checks before dispatch.
struct ActionBatch: Sendable {
    static let maxTotalSteps = 3
    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]
    private static let bannedBatchKeys: Set<String> = [
        "CMD+RETURN", "CMD+SHIFT+D", "CMD+SHIFT+RETURN",
        "BACKSPACE", "FORWARD_DELETE", "CMD+BACKSPACE",
        "CMD+W", "CMD+SHIFT+W", "CMD+Q"
    ]

    private var remaining: [Action]
    private let bundle: String
    private let pid: pid_t
    private let windowID: CGWindowID
    private let windowTitle: String
    private let windowBounds: CGRect
    private let controls: [AXItem]
    private let startGateGeneration: UInt64?
    private var awaitingFeedback: Bool
    private var lastFeedbackEvidence: ActionFeedback.Evidence?
    private var lastFeedbackChanged = true
    private var lastDispatchedKind: Kind?

    var isEmpty: Bool { remaining.isEmpty }

    init?(actions: [Action], in frame: Observation, gateGeneration: UInt64?) {
        guard actions.count >= 2, actions.count <= Self.maxTotalSteps,
              let first = actions.first else { return nil }
        let tail = Array(actions.dropFirst())
        guard Self.isBatchAllowed(first: first, tail: tail, in: frame) else { return nil }
        self.remaining = tail
        self.bundle = frame.bundle
        self.pid = frame.pid
        self.windowID = frame.windowID
        self.windowTitle = frame.ax.windowTitle
        self.windowBounds = frame.effectiveWindowBounds
        self.controls = frame.ax.items
        self.startGateGeneration = gateGeneration
        self.awaitingFeedback = first.effect
    }

    static func isBatchAllowed(first: Action, tail: [Action], in frame: Observation) -> Bool {
        guard !tail.isEmpty, tail.count + 1 <= maxTotalSteps else { return false }
        // First action must be safe, non-destructive, and not cross-app/drag/close/terminal.
        let allowedFirstKinds: Set<Kind> = [.click, .clickElement, .text, .key]
        guard allowedFirstKinds.contains(first.kind),
              !isDangerousInBatch(first, in: frame) else { return false }
        for act in tail {
            // Strictly ban a second click, drag, activate, close, terminal, or destructive step.
            switch act.kind {
            case .text:
                guard !isDangerousInBatch(act, in: frame) else { return false }
            case .key:
                guard !isDangerousInBatch(act, in: frame),
                      let keys = act.keys, !keys.isEmpty else { return false }
                let chord = keys.map { $0.uppercased() }.joined(separator: "+")
                guard !bannedBatchKeys.contains(chord) else { return false }
                // Only allow safe editor selection (`CMD+A`) or plain `RETURN` (Core.review still re-checks send risk!).
                guard chord == "RETURN" || chord == "CMD+A" else { return false }
            case .wait:
                guard (act.ms ?? 400) <= 600 else { return false }
            default:
                return false
            }
        }
        return true
    }

    private static func isDangerousInBatch(_ action: Action, in frame: Observation) -> Bool {
        if [.close, .drag, .stroke, .shell, .activate, .confirm, .ask, .done, .mouseDown, .mouseUp, .release].contains(action.kind) {
            return true
        }
        let targetLabel = action.id.flatMap { id in frame.ax.items.first(where: { $0.id == id })?.label } ?? ""
        if DestructiveGuard.isItemDeleteAction(action, focusedRole: frame.ax.focusedRole, targetLabel: targetLabel) { return true }
        if action.kind == .key, let keys = action.keys {
            let chord = keys.map { $0.uppercased() }.joined(separator: "+")
            if bannedBatchKeys.contains(chord) { return true }
        }
        return false
    }

    mutating func invalidate() {
        remaining.removeAll()
        awaitingFeedback = false
    }

    /// Circuit Breaker 1 & 2 (feedback + focus): record result of the just-dispatched action.
    mutating func observed(_ feedback: ActionFeedback, action: Action) {
        awaitingFeedback = false
        lastDispatchedKind = action.kind
        // A distant output is progress, but does not authorize queued key presses.
        if feedback.evidence == .output { invalidate(); return }
        lastFeedbackEvidence = feedback.evidence
        lastFeedbackChanged = feedback.changed
        if !feedback.changed && feedback.evidence != .focusReady {
            if [.click, .clickElement].contains(action.kind) && remaining.first?.kind != .wait {
                remaining.removeAll()
                return
            }
            if action.kind == .text || action.kind == .key {
                remaining.removeAll()
                return
            }
        }
    }

    /// Pops the next micro-batch action only if all 5 circuit breakers pass on the fresh `Observation`.
    mutating func next(in frame: Observation, currentGateGeneration: UInt64?, secureEventInput: Bool = IsSecureEventInputEnabled()) -> Action? {
        guard !awaitingFeedback, !remaining.isEmpty else { return nil }

        // Circuit Breaker 1: Voice gate generation change (any pause/resume invalidates batch).
        if startGateGeneration != currentGateGeneration {
            invalidate()
            return nil
        }

        // Circuit Breaker 2: Window / bundle / size jump (popup, dialog, or app switch).
        guard frame.bundle == bundle,
              frame.pid == pid,
              frame.windowID == windowID,
              frame.ax.windowTitle == windowTitle,
              frame.effectiveWindowBounds.close(to: windowBounds, tolerance: 2) else {
            invalidate()
            return nil
        }

        // Circuit Breaker 3: Secure / password input protection.
        guard !frame.ax.secure, !secureEventInput,
              frame.ax.focusedRole != kAXSecureTextFieldSubrole else {
            invalidate()
            return nil
        }

        var candidate = remaining.removeFirst()

        // Circuit Breaker 4: Text entry requires verified focus inside a non-secure editable field.
        if candidate.kind == .text {
            let focusedEditable = Self.editableRoles.contains(frame.ax.focusedRole)
            let focusConfirmed: Bool
            switch lastDispatchedKind {
            case .click, .clickElement:
                focusConfirmed = lastFeedbackEvidence == .focus || lastFeedbackEvidence == .focusReady
            case .key:
                focusConfirmed = lastFeedbackEvidence == .editor || lastFeedbackEvidence == .focus ||
                    lastFeedbackEvidence == .focusReady || lastFeedbackChanged
            default:
                focusConfirmed = lastFeedbackEvidence == .focus || lastFeedbackEvidence == .focusReady
            }
            guard focusedEditable && focusConfirmed else {
                invalidate()
                return nil
            }
        }

        // Circuit Breaker 5: Re-bind any `clickElement` uniquely (defensive even though batch bans 2nd clicks).
        if candidate.kind == .clickElement, let id = candidate.id {
            guard let requested = controls.first(where: { $0.id == id }) else {
                invalidate()
                return nil
            }
            let matches = frame.ax.items.filter { requested.corresponds(to: $0) }
            if matches.count == 1 {
                candidate.id = matches[0].id
            } else {
                func sameIdentity(_ item: AXItem) -> Bool {
                    item.role == requested.role &&
                    item.label == requested.label &&
                    item.windowControl == requested.windowControl
                }
                guard !requested.label.isEmpty,
                      controls.filter(sameIdentity).count == 1 else {
                    invalidate()
                    return nil
                }
                let relocated = frame.ax.items.filter(sameIdentity)
                guard relocated.count == 1 else {
                    invalidate()
                    return nil
                }
                candidate.id = relocated[0].id
            }
        }

        awaitingFeedback = candidate.effect
        return candidate
    }
}
