import Carbon
import CoreGraphics
import Foundation

/// Safe, strictly bounded micro-batch execution adapted from `VisionPlanning.ActionBatch`
/// with 4/4 consensus whitelist & 5-gate circuit breakers + 5-guard form `TAB` protection.
///
/// Allowed micro-sequences (max 4 total actions, max 1 click on step 1 only):
/// - `[click/click_element (focusable editor)] -> [text] (-> [key(["RETURN"])] when safe)`
/// - `[click/click_element] -> [key(["CMD","A"])] -> [text] (-> [key(["RETURN"])] when safe)`
/// - `[click/click_element] -> [text] -> [key(["TAB"])] -> [text]` (single-line non-password fields only; never with `RETURN`)
/// - `[text] -> [key(["TAB"])] -> [text]` (single-line non-password fields only; never with `RETURN`)
/// - `[text] -> [key(["RETURN"])]` (when safe)
/// - `[click/click_element] -> [wait(<=600ms)]`
///
/// Every queued action still flows through the main loop's `Core.review`, `LiveDispatchGate`,
/// `StepFence`, and `DestructiveGuard` checks before dispatch.
struct ActionBatch: Sendable {
    static let maxTotalSteps = 4
    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]
    private static let singleLineEditableRoles: Set<String> = [
        "AXTextField", "AXSearchField", "AXComboBox"
    ]
    private static let allowedFirstKeyChords: Set<String> = [
        "CMD+A", "TAB", "CMD+L", "CMD+F"
    ]
    private static let bannedBatchKeys: Set<String> = [
        "SHIFT+TAB",
        "CMD+RETURN", "CMD+SHIFT+D", "CMD+SHIFT+RETURN",
        "CTRL+RETURN", "SHIFT+RETURN", "CTRL+TAB", "CTRL+SHIFT+TAB",
        "BACKSPACE", "FORWARD_DELETE", "CMD+BACKSPACE",
        "ALT+BACKSPACE", "ALT+FORWARD_DELETE",
        "CMD+W", "CMD+SHIFT+W", "CMD+Q"
    ]

    private var remaining: [Action]
    private var droppedRemaining: [Action] = []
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
    private var lastDispatchedChord: String?
    private var tabOriginFocusedFrame: CGRect?
    private var pendingPostTabCheck = false

    var isEmpty: Bool { remaining.isEmpty }

    private static func normalizedChord(of action: Action) -> String? {
        guard action.kind == .key, let keys = action.keys else { return nil }
        return LiveOperation.normalizedChord(keys)
    }

    init?(
        actions: [Action],
        in frame: Observation,
        gateGeneration: UInt64?,
        secureEventInput: Bool = IsSecureEventInputEnabled()
    ) {
        // Completely ban micro-batching (e.g. [click, text, RETURN]) on R2 verified opaque zero-AX surfaces
        // while keeping R1 rich-AX batching 100% fast and intact.
        guard TextInputGate.classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
            return nil
        }
        guard actions.count >= 2, actions.count <= Self.maxTotalSteps,
              let first = actions.first else { return nil }
        let tail = Array(actions.dropFirst())
        guard Self.isBatchAllowed(first: first, tail: tail, in: frame, secureEventInput: secureEventInput) else { return nil }
        if Self.normalizedChord(of: first) == "TAB" {
            guard Self.singleLineEditableRoles.contains(frame.ax.focusedRole),
                  let origin = frame.ax.focusedFrame else { return nil }
            self.tabOriginFocusedFrame = origin
            self.lastDispatchedChord = "TAB"
            self.pendingPostTabCheck = true
        }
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

    static func isBatchAllowed(
        first: Action,
        tail: [Action],
        in frame: Observation,
        secureEventInput: Bool = IsSecureEventInputEnabled()
    ) -> Bool {
        guard TextInputGate.classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
            return false
        }
        guard !tail.isEmpty, tail.count + 1 <= maxTotalSteps else { return false }
        // First action must be safe, non-destructive, and not cross-app/drag/close/terminal.
        let allowedFirstKinds: Set<Kind> = [.click, .clickElement, .text, .key]
        guard allowedFirstKinds.contains(first.kind),
              !isDangerousInBatch(first, in: frame) else { return false }
        if first.kind == .key {
            guard let chord = normalizedChord(of: first),
                  !bannedBatchKeys.contains(chord),
                  allowedFirstKeyChords.contains(chord) else { return false }
        }
        let allActions = [first] + tail
        let allChords = allActions.compactMap(normalizedChord)
        let tabCount = allChords.filter { $0 == "TAB" }.count
        if tabCount > 1 { return false }
        if tabCount > 0 && allChords.contains(where: { $0 == "RETURN" || $0.hasSuffix("+RETURN") }) {
            return false
        }
        for (offset, act) in tail.enumerated() {
            // Strictly ban a second click, drag, activate, close, terminal, or destructive step.
            switch act.kind {
            case .text:
                guard !isDangerousInBatch(act, in: frame) else { return false }
            case .key:
                guard !isDangerousInBatch(act, in: frame),
                      let chord = normalizedChord(of: act) else { return false }
                guard !bannedBatchKeys.contains(chord) else { return false }
                // Only allow safe editor selection (`CMD+A`), plain `RETURN`, or single-line form `TAB`.
                guard chord == "RETURN" || chord == "CMD+A" || chord == "TAB" else { return false }
            case .wait:
                let ms = act.ms ?? 400
                guard offset == 0,
                      [.click, .clickElement].contains(first.kind),
                      ms >= 0, ms <= 600 else { return false }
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
        if action.kind == .key {
            guard let chord = normalizedChord(of: action) else { return true }
            if bannedBatchKeys.contains(chord) { return true }
        }
        return false
    }

    mutating func invalidate() {
        remaining.removeAll()
        droppedRemaining.removeAll()
        awaitingFeedback = false
        lastDispatchedChord = nil
        tabOriginFocusedFrame = nil
        pendingPostTabCheck = false
    }

    private mutating func abortBatch() {
        let dropped = remaining
        invalidate()
        droppedRemaining = dropped
    }

    /// Returns all remaining unexecuted actions (including any preserved when a guard in `next(...)`
    /// aborted the batch) and calls `invalidate()`. Returns `[]` with zero allocations when already empty.
    mutating func drainRemaining() -> [Action] {
        if remaining.isEmpty && droppedRemaining.isEmpty {
            invalidate()
            return []
        }
        let drained: [Action]
        if !remaining.isEmpty && !droppedRemaining.isEmpty {
            drained = droppedRemaining + remaining
        } else {
            drained = !remaining.isEmpty ? remaining : droppedRemaining
        }
        invalidate()
        return drained
    }

    /// Circuit Breaker 1 & 2 (feedback + focus): record result of the just-dispatched action.
    /// Returns any dropped remaining actions when an internal circuit breaker trips.
    @discardableResult
    mutating func observed(_ feedback: ActionFeedback, action: Action) -> [Action] {
        awaitingFeedback = false
        lastDispatchedKind = action.kind
        lastDispatchedChord = Self.normalizedChord(of: action)
        // A distant output is progress, but does not authorize queued key presses.
        if feedback.evidence == .output {
            return drainRemaining()
        }
        lastFeedbackEvidence = feedback.evidence
        lastFeedbackChanged = feedback.changed
        if !feedback.changed && feedback.evidence != .focusReady {
            if [.click, .clickElement].contains(action.kind) && remaining.first?.kind != .wait {
                return drainRemaining()
            }
            if action.kind == .text || action.kind == .key {
                return drainRemaining()
            }
        }
        return []
    }

    /// Pops the next micro-batch action only if all 5 circuit breakers and form TAB guards pass on the fresh `Observation`.
    mutating func next(
        in frame: Observation,
        currentGateGeneration: UInt64?,
        license: TextInputLicense? = nil,
        secureEventInput: Bool = IsSecureEventInputEnabled()
    ) -> Action? {
        guard !awaitingFeedback, !remaining.isEmpty else { return nil }

        guard TextInputGate.classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
            abortBatch()
            return nil
        }

        // Circuit Breaker 1: Voice gate generation change (any pause/resume invalidates batch).
        if startGateGeneration != currentGateGeneration {
            abortBatch()
            return nil
        }

        // Circuit Breaker 2: Window / bundle / size jump (popup, dialog, or app switch).
        guard frame.bundle == bundle,
              frame.pid == pid,
              frame.windowID == windowID,
              frame.ax.windowTitle == windowTitle,
              frame.effectiveWindowBounds.close(to: windowBounds, tolerance: 2) else {
            abortBatch()
            return nil
        }

        // Circuit Breaker 3: Secure / password input protection (including Web/Electron protected items).
        guard !frame.ax.secure, !secureEventInput,
              frame.ax.focusedRole != kAXSecureTextFieldSubrole else {
            abortBatch()
            return nil
        }
        if let focused = frame.ax.focusedFrame,
           frame.ax.items.contains(where: { $0.isProtectedInput && $0.frame.intersects(focused) }) {
            abortBatch()
            return nil
        }

        // Peek BEFORE popping so a guard invalidation never loses `candidate` from `drainRemaining()`.
        guard var candidate = remaining.first else { return nil }
        let candidateChord = Self.normalizedChord(of: candidate)
        let hadPendingPostTabCheck = pendingPostTabCheck
        var nextTabOrigin: CGRect?

        // Sticky Post-TAB Guard + Circuit Breaker 4: ANY action following a dispatched TAB must pass full focus-move verification.
        if hadPendingPostTabCheck {
            guard lastFeedbackEvidence == .focus,
                  Self.singleLineEditableRoles.contains(frame.ax.focusedRole),
                  let curr = frame.ax.focusedFrame,
                  let origin = tabOriginFocusedFrame,
                  windowBounds.insetBy(dx: -2, dy: -2).contains(curr),
                  !origin.close(to: curr, tolerance: 4) else {
                abortBatch()
                return nil
            }
        } else if candidate.kind == .text {
            let decision = TextInputGate.evaluate(
                text: candidate.text ?? "",
                in: frame,
                license: license,
                secureEventInput: secureEventInput,
                strictMode: true
            )
            guard case .allow(let src, _) = decision,
                  src != .visualCaretFocus, src != .opaqueLocalEditState else {
                abortBatch()
                return nil
            }
            if src != .positiveKeypadWindow {
                let focusConfirmed: Bool
                switch lastDispatchedKind {
                case .click, .clickElement:
                    focusConfirmed = lastFeedbackEvidence == .focus || lastFeedbackEvidence == .focusReady ||
                        (src == .clickedEditableControl && lastFeedbackChanged)
                case .key:
                    focusConfirmed = lastFeedbackEvidence == .editor || lastFeedbackEvidence == .focus ||
                        lastFeedbackEvidence == .focusReady || lastFeedbackChanged
                case .text:
                    focusConfirmed = lastFeedbackChanged
                default:
                    focusConfirmed = lastFeedbackEvidence == .focus || lastFeedbackEvidence == .focusReady
                }
                guard focusConfirmed else {
                    abortBatch()
                    return nil
                }
            }
        }

        // Pre-TAB Guard: TAB may only dispatch from a verified single-line editable field with known bounds.
        if candidateChord == "TAB" {
            guard Self.singleLineEditableRoles.contains(frame.ax.focusedRole),
                  let origin = frame.ax.focusedFrame else {
                abortBatch()
                return nil
            }
            nextTabOrigin = origin
        }

        // Circuit Breaker 5: Re-bind any `clickElement` uniquely (defensive even though batch bans 2nd clicks).
        if candidate.kind == .clickElement, let id = candidate.id {
            guard let requested = controls.first(where: { $0.id == id }) else {
                abortBatch()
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
                    abortBatch()
                    return nil
                }
                let relocated = frame.ax.items.filter(sameIdentity)
                guard relocated.count == 1 else {
                    abortBatch()
                    return nil
                }
                candidate.id = relocated[0].id
            }
        }

        remaining.removeFirst()
        if hadPendingPostTabCheck {
            pendingPostTabCheck = false
        }
        if let nextTabOrigin {
            tabOriginFocusedFrame = nextTabOrigin
            pendingPostTabCheck = true
        }
        awaitingFeedback = candidate.effect
        return candidate
    }
}
