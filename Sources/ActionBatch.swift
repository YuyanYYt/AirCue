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
    enum SurfaceProfile: Equatable, Sendable {
        case standard
        case spreadsheetGrid

        static func detect(for frame: Observation) -> SurfaceProfile {
            if frame.ax.focusedRole == "AXSheet" || frame.ax.hasModalOrSheet {
                return .standard
            }
            let b = frame.bundle.trimmed.lowercased()
            let spreadsheetBundles = [
                "com.microsoft.excel",
                "com.apple.iwork.numbers",
                "com.kingsoft.wpsoffice",
                "org.libreoffice.script"
            ]
            if spreadsheetBundles.contains(where: { b == $0 || b.hasPrefix($0 + ".") }) {
                return .spreadsheetGrid
            }
            return .standard
        }
    }

    static let maxTurboSteps = 16
    static var maxTotalSteps: Int {
        SpeedProfile.current == .ultraFast ? maxTurboSteps : 4
    }
    private static let editableRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]
    private static let singleLineEditableRoles: Set<String> = [
        "AXTextField", "AXSearchField", "AXComboBox"
    ]
    private static func isSingleLineEditableRole(_ role: String) -> Bool {
        singleLineEditableRoles.contains(role) || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole)
    }
    private static let allowedFirstKeyChords: Set<String> = [
        "CMD+A", "TAB", "CMD+L", "CMD+F"
    ]
    private static let allowedSpreadsheetKeyChords: Set<String> = [
        "RETURN", "CMD+A", "TAB", "UP", "DOWN", "LEFT", "RIGHT", "ESC"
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
    private let surfaceProfile: SurfaceProfile
    private let startedAsDetectedSpreadsheet: Bool
    private let startedOnNumericKeypad: Bool
    private var awaitingFeedback: Bool
    private var lastFeedbackEvidence: ActionFeedback.Evidence?
    private var lastFeedbackChanged = true
    private var lastDispatchedKind: Kind?
    private var lastDispatchedChord: String?
    private var lastDispatchedAction: Action?
    private var tabOriginFocusedFrame: CGRect?
    private var pendingPostTabCheck = false

    var isEmpty: Bool { remaining.isEmpty }

    private static func normalizedChord(of action: Action) -> String? {
        guard action.kind == .key, let keys = action.keys else { return nil }
        return LiveOperation.normalizedChord(keys)
    }

    private static func isNumericKeypadSurface(in frame: Observation) -> Bool {
        frame.ax.axReadable
            && !ActionFeedback.isEditableTextTarget(in: frame.ax)
            && TextInputGate.hasPositiveNumericKeypad(in: frame)
    }

    private static func resolvedSurfaceProfile(_ explicit: SurfaceProfile, for frame: Observation) -> SurfaceProfile {
        if frame.ax.focusedRole == "AXSheet" || frame.ax.hasModalOrSheet {
            return .standard
        }
        if explicit == .spreadsheetGrid {
            return .spreadsheetGrid
        }
        if SpeedProfile.current == .ultraFast && SurfaceProfile.detect(for: frame) == .spreadsheetGrid {
            return .spreadsheetGrid
        }
        return .standard
    }

    private static func scrollsShareDirection(_ a: Action, _ b: Action) -> Bool {
        let dx1 = a.dx ?? 0
        let dy1 = a.dy ?? 0
        let dx2 = b.dx ?? 0
        let dy2 = b.dy ?? 0
        guard (dx1 != 0 || dy1 != 0) && (dx2 != 0 || dy2 != 0) else { return false }
        let sameY: Bool = {
            if dy1 == 0 && dy2 == 0 { return true }
            return (dy1 > 0 && dy2 > 0) || (dy1 < 0 && dy2 < 0)
        }()
        let sameX: Bool = {
            if dx1 == 0 && dx2 == 0 { return true }
            return (dx1 > 0 && dx2 > 0) || (dx1 < 0 && dx2 < 0)
        }()
        return sameX && sameY
    }

    init?(
        actions: [Action],
        in frame: Observation,
        gateGeneration: UInt64?,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked(),
        surfaceProfile: SurfaceProfile = .standard
    ) {
        let effectiveSurface = Self.resolvedSurfaceProfile(surfaceProfile, for: frame)
        // Completely ban micro-batching (e.g. [click, text, RETURN]) on R2 verified opaque zero-AX surfaces
        // while keeping R1 rich-AX batching 100% fast and intact.
        guard TextInputGate.classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
            return nil
        }
        guard actions.count >= 2, actions.count <= Self.maxTotalSteps,
              let first = actions.first else { return nil }
        let tail = Array(actions.dropFirst())
        guard Self.isBatchAllowed(
            first: first,
            tail: tail,
            in: frame,
            secureEventInput: secureEventInput,
            surfaceProfile: effectiveSurface
        ) else { return nil }
        if Self.normalizedChord(of: first) == "TAB" {
            if effectiveSurface != .spreadsheetGrid {
                guard Self.isSingleLineEditableRole(frame.ax.focusedRole),
                      let origin = frame.ax.focusedFrame else { return nil }
                self.tabOriginFocusedFrame = origin
                self.pendingPostTabCheck = true
            }
            self.lastDispatchedChord = "TAB"
        }
        self.remaining = tail
        self.bundle = frame.bundle
        self.pid = frame.pid
        self.windowID = frame.windowID
        self.windowTitle = frame.ax.windowTitle
        self.windowBounds = frame.effectiveWindowBounds
        self.controls = frame.ax.items
        self.startGateGeneration = gateGeneration
        self.surfaceProfile = effectiveSurface
        self.startedAsDetectedSpreadsheet = (SurfaceProfile.detect(for: frame) == .spreadsheetGrid)
        self.startedOnNumericKeypad = Self.isNumericKeypadSurface(in: frame)
        self.awaitingFeedback = first.effect
    }

    static func isBatchAllowed(
        first: Action,
        tail: [Action],
        in frame: Observation,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked(),
        surfaceProfile: SurfaceProfile = .standard
    ) -> Bool {
        let effectiveSurface = resolvedSurfaceProfile(surfaceProfile, for: frame)
        let isSpreadsheet = effectiveSurface == .spreadsheetGrid
        let isTurbo = SpeedProfile.current == .ultraFast
        guard TextInputGate.classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
            return false
        }
        guard !tail.isEmpty, tail.count + 1 <= maxTotalSteps else { return false }
        // First action must be safe, non-destructive, and not cross-app/drag/close/terminal.
        var allowedFirstKinds: Set<Kind> = [.click, .clickElement, .text, .key]
        if isTurbo {
            allowedFirstKinds.insert(.scroll)
        }
        guard allowedFirstKinds.contains(first.kind),
              !isDangerousInBatch(first, in: frame) else { return false }
        if first.kind == .key {
            guard let chord = normalizedChord(of: first),
                  !bannedBatchKeys.contains(chord) else { return false }
            let allowedFirst = isSpreadsheet
                ? allowedFirstKeyChords.union(allowedSpreadsheetKeyChords)
                : allowedFirstKeyChords
            let allowKeypadEscFirst: Bool = {
                guard !isSpreadsheet,
                      chord == "ESC",
                      isNumericKeypadSurface(in: frame),
                      let firstTail = tail.first,
                      firstTail.kind == .text,
                      let rawText = firstTail.text else {
                    return false
                }
                let normalized = InputExecutor.normalizeCalculatorMathText(rawText, bundle: frame.bundle)
                guard TextInputGate.isStrictKeypadPayload(normalized) else {
                    return false
                }
                if tail.count == 1 {
                    return true
                }
                if tail.count == 2 {
                    return tail[1].kind == .key && normalizedChord(of: tail[1]) == "RETURN"
                }
                return false
            }()
            guard allowedFirst.contains(chord) || allowKeypadEscFirst else { return false }
        }
        let allActions = [first] + tail
        let allChords = allActions.compactMap(normalizedChord)
        let tabCount = allChords.filter { $0 == "TAB" }.count
        let maxTabs = isSpreadsheet ? 12 : 1
        if tabCount > maxTabs { return false }
        if !isSpreadsheet && tabCount > 0 && allChords.contains(where: { $0 == "RETURN" || $0.hasSuffix("+RETURN") }) {
            return false
        }
        var scrollCount = first.kind == .scroll ? 1 : 0
        var prevScroll: Action? = first.kind == .scroll ? first : nil
        for (offset, act) in tail.enumerated() {
            // Strictly ban a second click, drag, activate, close, terminal, or destructive step.
            switch act.kind {
            case .text:
                guard !isDangerousInBatch(act, in: frame) else { return false }
            case .key:
                guard !isDangerousInBatch(act, in: frame),
                      let chord = normalizedChord(of: act) else { return false }
                guard !bannedBatchKeys.contains(chord) else { return false }
                if isSpreadsheet {
                    guard allowedSpreadsheetKeyChords.contains(chord) else { return false }
                } else {
                    // Only allow safe editor selection (`CMD+A`), plain `RETURN`, or single-line form `TAB`.
                    guard chord == "RETURN" || chord == "CMD+A" || chord == "TAB" else { return false }
                }
            case .scroll:
                guard isTurbo, !isDangerousInBatch(act, in: frame) else { return false }
                scrollCount += 1
                guard scrollCount <= 3 else { return false }
                if let prev = prevScroll {
                    guard scrollsShareDirection(prev, act) else { return false }
                }
                prevScroll = act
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
        lastDispatchedAction = nil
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
        lastDispatchedAction = action
        let isKeypadEscBeforeText = startedOnNumericKeypad
            && action.kind == .key
            && Self.normalizedChord(of: action) == "ESC"
            && remaining.first?.kind == .text
        // A distant output is progress, but does not authorize queued key presses
        // (except an intentional ESC clear preceding keypad expression entry).
        if feedback.evidence == .output && !isKeypadEscBeforeText {
            return drainRemaining()
        }
        lastFeedbackEvidence = feedback.evidence
        lastFeedbackChanged = feedback.changed
        if !feedback.changed && feedback.evidence != .focusReady {
            if [.click, .clickElement].contains(action.kind) && remaining.first?.kind != .wait {
                return drainRemaining()
            }
            if (action.kind == .text || action.kind == .key || action.kind == .scroll) && !isKeypadEscBeforeText {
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
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked()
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

        // Circuit Breaker 2b: Modal dialog / sheet opened mid-batch inside the same parent window.
        if frame.ax.focusedRole == "AXSheet" || frame.ax.hasModalOrSheet {
            abortBatch()
            return nil
        }
        if surfaceProfile == .spreadsheetGrid && startedAsDetectedSpreadsheet &&
            SurfaceProfile.detect(for: frame) != .spreadsheetGrid {
            abortBatch()
            return nil
        }

        // Circuit Breaker 3: Secure / password input protection (including Web/Electron protected items).
        if TurboPrivacyPolicy.isPrivacyEnforced {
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
        }

        // Peek BEFORE popping so a guard invalidation never loses `candidate` from `drainRemaining()`.
        guard var candidate = remaining.first else { return nil }
        let candidateChord = Self.normalizedChord(of: candidate)
        let hadPendingPostTabCheck = pendingPostTabCheck
        var nextTabOrigin: CGRect?

        // Sticky Post-TAB Guard + Circuit Breaker 4: ANY action following a dispatched TAB must pass full focus-move verification
        // on standard forms; spreadsheet grids bypass singleLineEditableRoles & tabOriginFocusedFrame aborts while keeping
        // windowID/pid/title/bounds/gate/secure locks.
        if hadPendingPostTabCheck && surfaceProfile != .spreadsheetGrid {
            guard lastFeedbackEvidence == .focus,
                  Self.isSingleLineEditableRole(frame.ax.focusedRole),
                  let curr = frame.ax.focusedFrame,
                  let origin = tabOriginFocusedFrame,
                  windowBounds.insetBy(dx: -2, dy: -2).contains(curr),
                  !origin.close(to: curr, tolerance: 4) else {
                abortBatch()
                return nil
            }
        } else if candidate.kind == .text {
            if surfaceProfile == .spreadsheetGrid {
                guard !TextInputGate.isHighRiskOpaqueEnvironment(
                    bundle: frame.bundle,
                    windowTitle: frame.ax.windowTitle
                ) else {
                    abortBatch()
                    return nil
                }
            } else {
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
                        let targetedEditableFocus: Bool = {
                            guard src == .editableFocus,
                                  lastFeedbackEvidence == .target,
                                  lastFeedbackChanged,
                                  (!TurboPrivacyPolicy.isPrivacyEnforced || !frame.ax.secure),
                                  let focusedFrame = frame.ax.focusedFrame,
                                  let lastAction = lastDispatchedAction,
                                  let clickPoint = (try? lastAction.target(in: frame))
                                    ?? lastAction.id.flatMap({ id in controls.first(where: { $0.id == id })?.frame.center }) else {
                                return false
                            }
                            return focusedFrame.insetBy(dx: -8, dy: -8).contains(clickPoint)
                        }()
                        focusConfirmed = lastFeedbackEvidence == .focus || lastFeedbackEvidence == .focusReady ||
                            (src == .clickedEditableControl && lastFeedbackChanged) ||
                            targetedEditableFocus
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
        }

        // Pre-TAB Guard: TAB may only dispatch from a verified single-line editable field with known bounds on standard forms.
        if candidateChord == "TAB" && surfaceProfile != .spreadsheetGrid {
            guard Self.isSingleLineEditableRole(frame.ax.focusedRole),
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
