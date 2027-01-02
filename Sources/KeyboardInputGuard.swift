import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// MARK: - Window- & Focus-Scoped Text Input License and Positive Capability Gate

/// 4-tier Accessibility surface classification driving positive capability routing:
/// - `r0ProtectedOrUnavailable`: secure input, protected focus, unreadable AX, or missing window
/// - `r1RichAX`: standard native / rich AX surfaces (including positive editable focus & keypads)
/// - `r2VerifiedOpaqueZeroAX`: verified pure zero-AX surfaces (e.g. Qt/SDL/custom-drawn windows like WeChat)
/// - `r3HybridWebArea`: web/Electron hybrid `AXWebArea` surfaces
enum AXSurfaceCapability: String, Equatable, Sendable {
    case r0ProtectedOrUnavailable
    case r1RichAX
    case r2VerifiedOpaqueZeroAX
    case r3HybridWebArea
}

/// Scoped permission for `.text` dispatch. Bound to a specific foreground process, window,
/// title, focused element, and (for opaque surfaces) window bounds & clamped editor band
/// so switching windows, tabs, focus targets, or user interruption immediately revokes the license.
struct TextInputLicense: Equatable, Sendable {
    enum Source: String, Equatable, Sendable {
        case editableFocus
        case clickedEditableControl
        case editorFocusShortcut
        case verifiedDirectText
        case positiveKeypadWindow
        case visualCaretFocus
        case opaqueLocalEditState
    }

    let pid: pid_t
    let windowID: CGWindowID
    let windowTitle: String
    let focusedRole: String
    let focusedFrame: CGRect?
    let source: Source
    let numericOnly: Bool
    let windowBounds: CGRect?
    let editorBand: CGRect?
    let isOneShot: Bool

    init(
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        focusedRole: String,
        focusedFrame: CGRect?,
        source: Source,
        numericOnly: Bool,
        windowBounds: CGRect? = nil,
        editorBand: CGRect? = nil,
        isOneShot: Bool = false
    ) {
        self.pid = pid
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.focusedRole = focusedRole
        self.focusedFrame = focusedFrame
        self.source = source
        self.numericOnly = numericOnly
        self.windowBounds = windowBounds
        self.editorBand = editorBand
        self.isOneShot = isOneShot
    }

    var isOpaqueR2: Bool {
        isOneShot || source == .visualCaretFocus || source == .opaqueLocalEditState
    }

    func matches(_ frame: Observation) -> Bool {
        guard frame.pid == pid,
              frame.windowID == windowID,
              frame.ax.windowTitle == windowTitle,
              frame.ax.focusedRole == focusedRole else {
            return false
        }
        if let wb = windowBounds, !frame.effectiveWindowBounds.close(to: wb, tolerance: 4) {
            return false
        }
        switch (focusedFrame, frame.ax.focusedFrame) {
        case (nil, nil):
            return true
        case let (a?, b?):
            return a.close(to: b, tolerance: 4)
        default:
            return false
        }
    }
}

/// Positive, app-agnostic text-input capability evaluator shared across normal execution,
/// `ActionBatch`, and live-delegated runs. Never relies on `candidateInputs.isEmpty` or
/// hardcoded application names, and never treats generic `AXCell` rows/sidebars as editable.
enum TextInputGate {
    enum Decision: Equatable, Sendable {
        case allow(TextInputLicense.Source, numericOnly: Bool)
        case deny(DenyReason)

        var allowed: Bool {
            if case .allow = self { return true }
            return false
        }
    }

    enum DenyReason: String, Equatable, Sendable {
        case secureInput
        case axUnavailable
        case nonEditableContainer
        case nonEditableCell
        case numericPayloadRequired
        case confirmRequired
        case noVerifiedTextTarget
    }

    static let standardEditableRoles: Set<String> = [
        "AXTextField", "AXSearchField", "AXComboBox", "AXTextArea", "AXDateField", "AXTimeField"
    ]

    static let nonEditableContainerRoles: Set<String> = [
        "AXOutline", "AXBrowser", "AXList", "AXRow", "AXTable", "AXCollection"
    ]

    private static let opaqueZeroAXRoles: Set<String> = [
        "", "AXWindow", "AXGroup", "AXUnknown", "AXApplication"
    ]

    private static let highRiskOpaqueBundlePrefixes: [String] = [
        // GPU / zero-AX terminals
        "com.mitchellh.ghostty",
        "org.alacritty",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "com.github.wez.wezterm",
        "net.kovidgoyal.kitty",
        "co.zeit.hyper",
        "com.raphaelamorim.rio",
        "org.tabby",
        "org.xquartz.x11",
        // Remote Desktop / VMs / Mirroring
        "com.apple.screensharing",
        "com.microsoft.rdc.macos",
        "com.realvnc",
        "com.teamviewer",
        "com.anydesk",
        "com.carriez.flutter_hbb",
        "com.parallels",
        "com.utmapp.utm",
        "com.vmware.fusion",
        "com.apple.screencontinuity",
        "tv.parsec"
    ]

    private static let sensitiveOpaqueSubstrings: [String] = [
        "密码", "口令", "密钥", "验证码", "支付密码",
        "password", "passcode", "keychain", "1password", "onepassword", "bitwarden"
    ]

    private static let textIntentCJKKeywords: [String] = [
        "发", "回复", "输入", "打字", "写", "填", "搜索", "搜",
        "改名", "重命名", "备注", "评论", "私信", "聊天", "消息",
        "提示词", "输入框", "对话框"
    ]

    private static let textIntentASCIIKeywords: [String] = [
        "send", "type", "typing", "reply", "message", "search",
        "input", "edit", "comment", "chat"
    ]

    private static let singleDigitLabels: Set<String> = [
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"
    ]

    private static let keypadOperatorLabels: Set<String> = [
        "+", "-", "−", "×", "*", "÷", "/", "=", ".", "%", "ac", "c", "ce",
        "加", "减", "乘", "除", "等于", "清除", "全部清除",
        "add", "plus", "subtract", "minus", "multiply", "times", "divide", "equals", "equal", "clear", "all clear"
    ]

    /// Classifies an observation into the 4-tier AX surface model.
    /// Note: `!frame.ax.axTraversalComplete` and `frame.limitedSharing` are NEVER placed into R0
    /// (they simply disqualify R2 so incomplete/limited surfaces stay on standard R1/R3 checks).
    static func classify(
        _ frame: Observation,
        focusProtectionClear: Bool = true,
        electronHydrating: Bool = false,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked()
    ) -> AXSurfaceCapability {
        let privacyBlocked = TurboPrivacyPolicy.isPrivacyEnforced && (
            secureEventInput || frame.ax.secure ||
            frame.ax.focusedRole == kAXSecureTextFieldSubrole ||
            isFocusedProtected(in: frame) ||
            !focusProtectionClear
        )
        if privacyBlocked ||
            isAXUnavailable(in: frame) ||
            !frame.ax.axReadable ||
            frame.ax.windowFrame == nil {
            return .r0ProtectedOrUnavailable
        }
        if isEditableFocus(in: frame, secureEventInput: secureEventInput) {
            return .r1RichAX
        }
        if frame.ax.focusedRole == "AXWebArea" {
            return .r3HybridWebArea
        }
        if frame.ax.axReadable &&
            frame.ax.axTraversalComplete &&
            frame.ax.axFocusQueryClean &&
            !electronHydrating &&
            !frame.limitedSharing &&
            frame.contentControls == 0 &&
            !frame.ax.hasNonShellAXNode &&
            frame.ax.scrollAreas.isEmpty &&
            frame.ax.textRegions.isEmpty &&
            frame.ax.readouts.isEmpty &&
            opaqueZeroAXRoles.contains(frame.ax.focusedRole) &&
            frame.ax.windowFrame != nil {
            return .r2VerifiedOpaqueZeroAX
        }
        return .r1RichAX
    }

    /// True for GPU/zero-AX terminals, remote desktops, VMs, screen mirroring, or sensitive
    /// password/PIN/payment windows where silent auto-typing in opaque R2 surfaces must be denied
    /// with `.confirmRequired` even if a cursor blinks.
    static func isHighRiskOpaqueEnvironment(
        bundle: String,
        windowTitle: String,
        goal: String = ""
    ) -> Bool {
        if TurboPrivacyPolicy.isRuntimeUnrestricted { return false }
        let b = bundle.trimmed.lowercased()
        if !b.isEmpty {
            if highRiskOpaqueBundlePrefixes.contains(where: { b == $0 || b.hasPrefix($0 + ".") }) {
                return true
            }
            if b.contains("1password") || b.contains("onepassword") || b.contains("bitwarden") || b.contains("keychain") || b == "com.apple.passwords" || b.hasPrefix("com.apple.passwords.") {
                return true
            }
        }
        let lowerTitle = windowTitle.trimmed.lowercased()
        let lowerGoal = goal.trimmed.lowercased()
        for text in [lowerTitle, lowerGoal] where !text.isEmpty {
            if sensitiveOpaqueSubstrings.contains(where: { text.contains($0) }) {
                return true
            }
            if containsWholeASCIIWord("pin", in: text) {
                return true
            }
        }
        return false
    }

    /// True ONLY when `hasEditorBoundsHint` is set OR the goal/target/intent indicates messaging, typing,
    /// searching, form-filling, or editing. Keeps ordinary non-input clicks in zero-AX apps at 0ms.
    static func hasTextInputIntent(
        goal: String,
        metadataTarget: String? = nil,
        hasEditorBoundsHint: Bool = false,
        actionIntent: String? = nil
    ) -> Bool {
        if hasEditorBoundsHint { return true }
        let texts = [goal, metadataTarget ?? "", actionIntent ?? ""].map { $0.trimmed }.filter { !$0.isEmpty }
        guard !texts.isEmpty else { return false }
        for text in texts {
            if text.contains("编辑") || textIntentCJKKeywords.contains(where: { text.contains($0) }) {
                return true
            }
            let lower = text.lowercased()
            if textIntentASCIIKeywords.contains(where: { containsASCIIWordPrefix($0, in: lower) }) {
                return true
            }
        }
        return false
    }

    /// True ONLY when the focused element is positively verified as editable:
    /// - standard editable input role (and not explicitly read-only `focusedIsEditable == false`), OR
    /// - an unwrapped web `contenteditable` element (`focusedEditableAncestor == true` on
    ///   `AXTextArea` / `AXGroup` / `AXWebArea`), OR
    /// - an `AXCell` whose `kAXValueAttribute` is positively settable (`focusedIsEditable == true`)
    ///   and NOT a sidebar mailbox/folder cell.
    /// Non-text AppKit controls (AXCheckBox, AXSwitch, AXSlider, AXRadioButton, etc.) always return false.
    static func isEditableFocus(in frame: Observation, secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked()) -> Bool {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !secureEventInput, !frame.ax.secure,
                  frame.ax.focusedRole != kAXSecureTextFieldSubrole else { return false }
            if isFocusedProtected(in: frame) { return false }
        }
        let role = frame.ax.focusedRole
        if nonEditableContainerRoles.contains(role) { return false }
        if standardEditableRoles.contains(role)
            || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole) {
            if frame.ax.focusedIsEditable != false { return true }
            return role == "AXTextArea" && frame.ax.focusedEditableAncestor
        }
        if frame.ax.focusedEditableAncestor && ["AXTextArea", "AXGroup", "AXWebArea"].contains(role) {
            return true
        }
        if role == "AXCell" {
            return frame.ax.focusedIsEditable == true && !looksLikeSidebarListCell(in: frame)
        }
        return false
    }

    /// True when the AX snapshot itself appears unavailable / timed out (fail closed).
    static func isAXUnavailable(in frame: Observation) -> Bool {
        frame.ax.windowFrame == nil &&
            frame.ax.focusedRole.isEmpty &&
            frame.ax.items.isEmpty &&
            frame.ax.windowTitle.isEmpty
    }

    /// Positive structural detection of a numeric/arithmetic keypad interface from live AX buttons
    /// (zero app-name or bundle-ID hardcoding):
    /// requires a live non-web window exposing at least 6 distinct single-digit pressable `AXButton`s
    /// AND at least 2 distinct arithmetic/control operator `AXButton`s.
    static func hasPositiveNumericKeypad(in frame: Observation) -> Bool {
        guard frame.ax.windowFrame != nil,
              !frame.ax.items.isEmpty,
              !frame.ax.secure,
              !frame.ax.focusedIsSecureTextField,
              frame.ax.focusedRole != kAXSecureTextFieldSubrole,
              frame.ax.focusedSubrole != kAXSecureTextFieldSubrole,
              !frame.ax.hasModalOrSheet,
              frame.ax.focusedRole != "AXSheet",
              !frame.ax.focusedInsideWebArea,
              frame.ax.webAreaFrame == nil,
              frame.ax.focusedRole != "AXWebArea",
              !nonEditableContainerRoles.contains(frame.ax.focusedRole),
              frame.ax.focusedRole != "AXCell",
              !isEditableFocus(in: frame, secureEventInput: false),
              !standardEditableRoles.contains(frame.ax.focusedRole),
              frame.ax.focusedIsEditable != true,
              !frame.ax.focusedEditableAncestor else {
            return false
        }
        let scope = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !scope.isNull, !scope.isEmpty else { return false }
        // Exclude windows that contain a browser web view or mail/file list items so web video hotkeys
        // or list shortcuts can never masquerade as a dedicated keypad.
        if frame.ax.items.contains(where: {
            $0.role == "AXWebArea" || $0.role == "AXLink" || $0.role == "AXOutline" || $0.role == "AXBrowser"
        }) {
            return false
        }

        var foundDigits = Set<String>()
        var foundOperators = Set<String>()
        for item in frame.ax.items where !item.windowControl && item.canPress && item.role == "AXButton" {
            guard scope.insetBy(dx: -4, dy: -4).contains(item.frame.center) else { continue }
            let raw = item.label.trimmed
            guard !raw.isEmpty, raw.count <= 12 else { continue }
            let lower = raw.lowercased()
            if singleDigitLabels.contains(lower) {
                foundDigits.insert(lower)
            } else if keypadOperatorLabels.contains(lower) {
                foundOperators.insert(lower)
            }
        }
        return foundDigits.count >= 6 && foundOperators.count >= 2
    }

    /// Strict ASCII keypad input payload: contains at least one digit and ONLY safe numeric/math
    /// keypad characters (`0-9`, `.`, `+`, `-`, `*`, `/`, `(`, `)`, `%`, `=`, spaces), zero letters.
    static func isStrictKeypadPayload(_ text: String) -> Bool {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return false }
        var hasDigit = false
        for scalar in trimmed.unicodeScalars {
            guard scalar.isASCII else { return false }
            let ch = Character(scalar)
            if ch.isNumber {
                hasDigit = true
            } else if !"+-*/().%= ".contains(ch) {
                return false
            }
        }
        return hasDigit
    }

    static func evaluate(
        text: String,
        in frame: Observation,
        license: TextInputLicense?,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked(),
        strictMode: Bool = false,
        focusProtectionClear: Bool = true,
        electronHydrating: Bool = false,
        goal: String = ""
    ) -> Decision {
        // 1. Security / Secure / Window Missing / AX Unavailable
        if TurboPrivacyPolicy.isPrivacyEnforced && (
            secureEventInput || frame.ax.secure ||
            frame.ax.focusedRole == "AXSecureTextField" ||
            frame.ax.focusedRole == kAXSecureTextFieldSubrole ||
            isFocusedProtected(in: frame) ||
            !focusProtectionClear
        ) {
            return .deny(.secureInput)
        }
        if isAXUnavailable(in: frame) || !frame.ax.axReadable || frame.ax.windowFrame == nil {
            return .deny(.axUnavailable)
        }

        // 2. R1 Positive AX Editable Focus (keeps editable AXCell & contenteditable fast)
        if isEditableFocus(in: frame, secureEventInput: secureEventInput) {
            return .allow(.editableFocus, numericOnly: false)
        }

        // 3. High-Risk Opaque Environment (e.g. password managers, terminals, VMs, PIN/payment surfaces)
        // or strict confirmation mode in R2 zero-AX surfaces
        let capability = classify(
            frame,
            focusProtectionClear: focusProtectionClear,
            electronHydrating: electronHydrating,
            secureEventInput: secureEventInput
        )
        let highRiskOpaque = TurboPrivacyPolicy.isPrivacyEnforced && isHighRiskOpaqueEnvironment(
            bundle: frame.bundle,
            windowTitle: frame.ax.windowTitle,
            goal: goal
        )
        if highRiskOpaque || (capability == .r2VerifiedOpaqueZeroAX && strictMode) {
            return .deny(.confirmRequired)
        }

        let normalizedKeypadText = InputExecutor.normalizeCalculatorMathText(text, bundle: frame.bundle)

        // 4. R1 Positive Numeric Keypad
        if hasPositiveNumericKeypad(in: frame) && isStrictKeypadPayload(normalizedKeypadText) {
            return .allow(.positiveKeypadWindow, numericOnly: true)
        }

        // 5. Valid matching TextInputLicense
        if let license, license.matches(frame) {
            if license.source == .visualCaretFocus || license.source == .opaqueLocalEditState {
                if strictMode {
                    return .deny(.confirmRequired)
                }
                return .allow(license.source, numericOnly: false)
            }
            if license.numericOnly {
                if isStrictKeypadPayload(normalizedKeypadText) {
                    return .allow(license.source, numericOnly: true)
                }
                if strictMode {
                    return .deny(.numericPayloadRequired)
                }
            } else {
                return .allow(license.source, numericOnly: false)
            }
        }

        // 6. Strict mode requires verification; normal mode allows ordinary non-secure typing
        // directly (covering Spotlight CMD+SPACE overlay & zero-AX opaque apps like WeChat).
        if strictMode {
            return .deny(.confirmRequired)
        }
        return .allow(
            capability == .r2VerifiedOpaqueZeroAX ? .opaqueLocalEditState : .verifiedDirectText,
            numericOnly: false
        )
    }

    /// Computes the updated scoped `TextInputLicense` after an action completes.
    /// Ordinary button clicks NEVER grant a text license; switching windows/titles/focus revokes it.
    /// Opaque R2 licenses are strictly one-shot (consumed by `.text` and revoked on focus-destroying actions).
    static func updatedLicense(
        previous existing: TextInputLicense?,
        after action: Action,
        before: Observation,
        after frame: Observation,
        feedback: ActionFeedback,
        hit: AXItem?,
        priorDecision: Decision? = nil,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked()
    ) -> TextInputLicense? {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !secureEventInput, !frame.ax.secure,
                  frame.ax.focusedRole != kAXSecureTextFieldSubrole,
                  !isFocusedProtected(in: frame) else { return nil }
        }
        guard frame.ax.axReadable,
              frame.ax.windowFrame != nil else { return nil }
        if action.kind == .activate || action.kind == .close {
            return isEditableFocus(in: frame, secureEventInput: secureEventInput)
                ? makeLicense(in: frame, source: .editableFocus, numericOnly: false)
                : nil
        }
        if isEditableFocus(in: frame, secureEventInput: secureEventInput) {
            return makeLicense(in: frame, source: .editableFocus, numericOnly: false)
        }
        switch action.kind {
        case .search:
            // Never mint an unconditional wildcard license on `.search`; editable focus is already handled above.
            return nil
        case .text:
            // One-Shot & Confirm-Override Non-Escalation (Carbon P0-1):
            // 1. ALL one-shot / opaque R2 licenses are consumed immediately and NEVER upgraded.
            guard existing?.isOneShot != true, existing?.isOpaqueR2 != true else {
                return nil
            }
            // 2. priorDecision MUST be an explicit non-opaque `.allow(src, numOnly)`
            //    (NEVER nil, NEVER `.deny(.confirmRequired)` after a user ReviewCard approval).
            guard case .allow(let src, let numOnly)? = priorDecision,
                  src != .visualCaretFocus,
                  src != .opaqueLocalEditState else {
                return nil
            }
            // 3. NEVER mint `.verifiedDirectText` on an R2 verified opaque zero-AX surface.
            guard classify(frame, secureEventInput: secureEventInput) != .r2VerifiedOpaqueZeroAX else {
                return nil
            }
            // 4. On R3 `AXWebArea`, ONLY allow keeping/minting `.verifiedDirectText` if `existing`
            //    was already a non-one-shot R1/R3 license matching the surface.
            if frame.ax.focusedRole == "AXWebArea" {
                guard let existing, !existing.isOneShot, !existing.isOpaqueR2, existing.matches(frame) else {
                    return nil
                }
            }
            guard feedback.changed else {
                return (existing?.matches(frame) == true) ? existing : nil
            }
            return makeLicense(in: frame, source: .verifiedDirectText, numericOnly: numOnly)
        case .click, .clickElement:
            // Clicking an ordinary button, tab, link, checkbox, switch, menu item, list cell, or custom
            // HTML div button (hit == nil) must NEVER grant a text-input license unless OS focus genuinely
            // moved to an editable input or positively editable web/rich-text input control.
            if frame.ax.focusedIsEditable == false {
                return nil
            }
            // If pre-click hit positively identified an editable input AND post-click focus stayed inside
            // AXWebArea (e.g. Chromium/Electron contenteditable/shadow input where focusedRole stays AXWebArea),
            // allow scoped license only when click actually produced verified feedback.
            if hit?.isEditableInput == true,
               frame.ax.focusedRole == "AXWebArea",
               feedback.changed {
                return makeLicense(in: frame, source: .clickedEditableControl, numericOnly: false)
            }
            // Revoke opaque R2 license if the click fell outside `editorBand` (or hit a non-input control / non-left click);
            // keep only when clicking inside the verified `editorBand` in the same matched frame until replaced by a fresh mint.
            if let existing, existing.isOpaqueR2 {
                guard existing.matches(frame),
                      hit == nil,
                      action.kind == .click,
                      (action.button == nil || action.button == "left"),
                      let band = existing.editorBand,
                      let pt = try? action.target(in: before),
                      band.contains(pt) else {
                    return nil
                }
                return existing
            }
            return nil
        case .scroll, .drag, .stroke, .confirm, .mouseDown, .mouseUp:
            if existing?.isOpaqueR2 == true {
                return nil
            }
            return (existing?.matches(frame) == true) ? existing : nil
        case .key:
            let chord = action.keys.flatMap { LiveOperation.normalizedChord($0) } ?? ""
            if chord == "CMD+SPACE" {
                return makeLicense(in: frame, source: .editorFocusShortcut, numericOnly: false)
            }
            if let existing, existing.isOpaqueR2 {
                let normalizedKeys = (action.keys ?? []).map { $0.trimmed.uppercased() }
                if (normalizedKeys == ["BACKSPACE"] || normalizedKeys == ["FORWARD_DELETE"]) && existing.matches(frame) {
                    return existing
                }
                return nil
            }
            let focusChords: Set<String> = ["CMD+L", "CMD+F", "CMD+K", "CMD+SPACE"]
            if focusChords.contains(chord),
               (feedback.changed || feedback.evidence == .focus || feedback.evidence == .focusReady || isEditableFocus(in: frame, secureEventInput: secureEventInput)) {
                return makeLicense(in: frame, source: .editorFocusShortcut, numericOnly: false)
            }
            return (existing?.matches(frame) == true) ? existing : nil
        default:
            return (existing?.matches(frame) == true) ? existing : nil
        }
    }

    static func makeVisualCaretLicense(
        in frame: Observation,
        editorBand: CGRect,
        isOneShot: Bool = true
    ) -> TextInputLicense {
        TextInputLicense(
            pid: frame.pid,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            focusedRole: frame.ax.focusedRole,
            focusedFrame: frame.ax.focusedFrame,
            source: .visualCaretFocus,
            numericOnly: false,
            windowBounds: frame.effectiveWindowBounds,
            editorBand: editorBand,
            isOneShot: isOneShot
        )
    }

    static func makeOpaqueEditStateLicense(
        in frame: Observation,
        editorBand: CGRect
    ) -> TextInputLicense {
        TextInputLicense(
            pid: frame.pid,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            focusedRole: frame.ax.focusedRole,
            focusedFrame: frame.ax.focusedFrame,
            source: .opaqueLocalEditState,
            numericOnly: false,
            windowBounds: frame.effectiveWindowBounds,
            editorBand: editorBand,
            isOneShot: true
        )
    }

    private static func makeLicense(
        in frame: Observation,
        source: TextInputLicense.Source,
        numericOnly: Bool
    ) -> TextInputLicense {
        TextInputLicense(
            pid: frame.pid,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            focusedRole: frame.ax.focusedRole,
            focusedFrame: frame.ax.focusedFrame,
            source: source,
            numericOnly: numericOnly
        )
    }

    private static func isASCIILetter(_ u: UnicodeScalar) -> Bool {
        (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122)
    }

    private static func containsWholeASCIIWord(_ word: String, in lowerText: String) -> Bool {
        let scalars = Array(lowerText.unicodeScalars)
        let target = Array(word.unicodeScalars)
        guard !target.isEmpty, scalars.count >= target.count else { return false }
        for i in 0...(scalars.count - target.count) {
            if i > 0 && isASCIILetter(scalars[i - 1]) { continue }
            let end = i + target.count
            if end < scalars.count && isASCIILetter(scalars[end]) { continue }
            var matched = true
            for k in 0..<target.count where scalars[i + k] != target[k] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    private static func containsASCIIWordPrefix(_ prefix: String, in lowerText: String) -> Bool {
        let scalars = Array(lowerText.unicodeScalars)
        let target = Array(prefix.unicodeScalars)
        guard !target.isEmpty, scalars.count >= target.count else { return false }
        for i in 0...(scalars.count - target.count) {
            if i > 0 && isASCIILetter(scalars[i - 1]) { continue }
            var matched = true
            for k in 0..<target.count where scalars[i + k] != target[k] {
                matched = false
                break
            }
            if matched { return true }
        }
        return false
    }

    private static func isFocusedProtected(in frame: Observation) -> Bool {
        guard let focused = frame.ax.focusedFrame else { return false }
        return frame.ax.items.contains { $0.isProtectedInput && $0.frame.intersects(focused) }
    }

    private static func looksLikeSidebarListCell(in frame: Observation) -> Bool {
        guard let focused = frame.ax.focusedFrame else { return false }
        let matched = frame.ax.items.first {
            $0.role == "AXCell" && $0.frame.close(to: focused, tolerance: 4)
        }
        guard let label = matched?.label.trimmed.lowercased(), !label.isEmpty else { return false }
        let sidebarHints = ["封邮件", "收件箱", "发件箱", "草稿", "废纸篓", "垃圾邮件", "旗标", "inbox", "sent", "drafts", "trash", "junk", "unread"]
        return sidebarHints.contains { label.contains($0) }
    }
}

// MARK: - Local Deterministic Arithmetic Consistency Verifier (P0)

/// Cross-verifies arithmetic tasks locally (no extra model calls) across:
/// 1) User's original goal expression (supporting Chinese spoken numerals, Arabic numbers,
///    thousand separators, decimals, negatives, and localized/ASCII math operators)
/// 2) Screen evidence reported by the model (catching mismatched operands even when self-consistent,
///    e.g., goal `363 × 178` vs evidence `36 × 768 = 27,648`)
/// 3) Final numeric result claimed in the completion summary (catching arithmetic errors like `64,615`).
enum ArithmeticVerificationGuard {
    enum Verdict: Equatable, Sendable {
        case notApplicable
        case verified(expression: String, expected: Double)
        case mismatch(reason: String, expectedExpression: String, expectedValue: Double)
    }

    struct ParsedExpression: Equatable, Sendable {
        let canonical: String
        let operands: [Double]
        let operators: [Character]
        let value: Double
    }

    static func verify(goal: String, evidence: String, summary: String) -> Verdict {
        guard hasArithmeticIntent(in: goal),
              let target = extractSingleGoalExpression(from: goal) else {
            return .notApplicable
        }

        // 1. Cross-check screen evidence expression (if any expression is stated in evidence).
        if let screenExpr = extractExpression(from: evidence) {
            if !sameExpression(target, screenExpr) {
                let reason = "屏幕核验算式（\(screenExpr.canonical)）与用户目标算式（\(target.canonical)）不一致（当前目标应为 \(target.canonical) = \(formatNumber(target.value))）。请清除后重新输入正确算式并核实结果。"
                return .mismatch(reason: reason, expectedExpression: target.canonical, expectedValue: target.value)
            }
        }

        // 2. Cross-check reported result value in summary (and evidence) against deterministic expected value.
        let summaryResult = extractClaimedResult(from: summary, excluding: target)
        let evidenceResult = extractClaimedResult(from: evidence, excluding: target)

        guard let claimed = summaryResult ?? evidenceResult else {
            let reason = "未能从最终回复或画面证据中核实「\(target.canonical)」的有效数值结果，无法确认完成。请查看计算结果后重试或明确反馈当前画面数值。"
            return .mismatch(reason: reason, expectedExpression: target.canonical, expectedValue: target.value)
        }

        if !valuesMatch(expected: target.value, actual: claimed) {
            let reason = "算式「\(target.canonical)」的核验结果不匹配：报告值为 \(formatNumber(claimed))，而确定性核验值应为 \(formatNumber(target.value))。请核对屏幕输入与计算结果，切勿虚报完成。"
            return .mismatch(reason: reason, expectedExpression: target.canonical, expectedValue: target.value)
        }

        // If BOTH summary and evidence quote explicit numeric results, ensure they do not contradict each other.
        if let sVal = summaryResult, let eVal = evidenceResult, !valuesMatch(expected: sVal, actual: eVal) {
            let reason = "最终回复数值（\(formatNumber(sVal))）与画面证据数值（\(formatNumber(eVal))）不一致。请重新核对屏幕显示结果。"
            return .mismatch(reason: reason, expectedExpression: target.canonical, expectedValue: target.value)
        }

        return .verified(expression: target.canonical, expected: target.value)
    }

    // MARK: - Arithmetic Intent Gate & Expression Parsing

    /// Positive intent gate preventing false-positive math vetoes on non-math GUI commands
    /// (episode/page/price ranges, dates, URLs, CIDRs, phone numbers, product names, multi-step workflows).
    private static func hasArithmeticIntent(in rawGoal: String) -> Bool {
        let trimmed = rawGoal.trimmed
        guard !trimmed.isEmpty else { return false }
        let rangePatterns = ["一直加到", "一直乘到", "一直减到", "以此类推", "等等", "……", "..."]
        if rangePatterns.contains(where: { trimmed.contains($0) }) { return false }
        // Exclude multi-step follow-up goals where calculation is only an intermediate step before closing/sending/saving.
        let postMathActions = ["最后关闭", "关闭计算器", "填入备忘录", "发给", "发送给", "保存为", "导出为"]
        if postMathActions.contains(where: { trimmed.contains($0) }) { return false }
        // Exclude explicit non-math GUI contexts (URLs, episode/page/price ranges, phone calls, IP/CIDR, version tags).
        let lower = trimmed.lowercased()
        if lower.contains("http://") || lower.contains("https://") || lower.contains("www.") { return false }
        if trimmed.range(of: #"\d+\s*[-~～]\s*\d+\s*(集|页|元|块|人|条|个|天|月|日|号|章|节|话|秒|分|小时|岁|kg|g|gb|mb|tb|px|cm|mm)"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return false
        }
        if trimmed.range(of: #"\d{1,2}:\d{2}\s*[-~～]\s*\d{1,2}:\d{2}"#, options: .regularExpression) != nil { return false }
        if trimmed.range(of: #"\b\d{3,4}-\d{3,4}-\d{3,4}\b"#, options: .regularExpression) != nil { return false }
        if trimmed.range(of: #"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}/\d{1,2}\b"#, options: .regularExpression) != nil { return false }
        if trimmed.range(of: #"\bv\d+\.\d+(?:[-.]\d+)?"#, options: [.regularExpression, .caseInsensitive]) != nil { return false }

        let explicitMathMarkers = [
            "计算", "算一下", "算一算", "帮我算", "给我算", "算得", "求值", "等于多少", "是多少",
            "乘以", "乘上", "相乘", "除以", "去除以", "加上", "减去",
            "×", "✕", "✖", "÷", "calculate", "compute", "multiplied by", "divided by"
        ]
        if explicitMathMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        // Check contextual Chinese single-char arithmetic ops ("三加五", "10乘20", "100减30", "20除4").
        if replaceContextualChineseOps(trimmed) != trimmed {
            return true
        }
        // Or a compact standalone ASCII math expression (e.g. "363 * 178", "(12+8)*5", "10 + 20 = ?")
        // where stripping polite filler leaves predominantly numeric/math symbols.
        var stripped = trimmed
        for filler in ["请", "帮我", "给我", "用计算器", "在计算器里", "算", "一下", "等于", "？", "?", "。", "."] {
            stripped = stripped.replacingOccurrences(of: filler, with: "")
        }
        stripped = stripped.filter { !$0.isWhitespace }
        guard stripped.count >= 3 else { return false }
        let mathChars = stripped.filter { "0123456789+-*/().%=,零〇一二两三四五六七八九十百千万亿点负".contains($0) }
        return Double(mathChars.count) / Double(stripped.count) >= 0.85
    }

    /// Extracts an arithmetic expression from `goal` ONLY if `goal` contains a single unambiguous expression
    /// (multi-expression goals like "计算 10 + 20 和 30 + 40" return `nil` to avoid partial-expression false vetoes).
    private static func extractSingleGoalExpression(from raw: String) -> ParsedExpression? {
        let all = extractAllExpressions(from: raw)
        guard all.count == 1 else { return nil }
        return all[0]
    }

    private enum Token: Equatable {
        case number(Double)
        case op(Character)
        case lparen
        case rparen
        case separator
    }

    static func extractExpression(from raw: String) -> ParsedExpression? {
        let all = extractAllExpressions(from: raw)
        return all.max(by: { $0.operands.count < $1.operands.count })
    }

    private static func extractAllExpressions(from raw: String) -> [ParsedExpression] {
        let rangePatterns = ["一直加到", "一直乘到", "一直减到", "以此类推", "等等", "……", "..."]
        if rangePatterns.contains(where: { raw.contains($0) }) {
            return []
        }
        let normalized = normalizeMathText(raw)
        let tokens = tokenize(normalized, allowChineseWords: true)
        guard !tokens.isEmpty else { return [] }

        var results = [ParsedExpression]()
        var i = 0
        while i < tokens.count {
            if tokens[i] == .separator {
                i += 1
                continue
            }
            var j = i
            while j < tokens.count && tokens[j] != .separator {
                j += 1
            }
            let segment = Array(tokens[i..<j])
            if let parsed = evaluateBestSubsequence(in: segment) {
                results.append(parsed)
            }
            i = j + 1
        }
        return results
    }

    private static func normalizeMathText(_ raw: String) -> String {
        // Strip thousand separators BEFORE normalizing full-width parentheses so `（64,614）` becomes `（64614）`.
        var s = stripThousandSeparators(raw)
        // Strip URLs so paths like `/2026/05/` never turn into division expressions.
        s = s.replacingOccurrences(of: #"https?://\S+"#, with: " ", options: .regularExpression)
        // Strip IP/CIDR, phone numbers, and HH:MM time stamps.
        s = s.replacingOccurrences(of: #"\b\d{1,3}(?:\.\d{1,3}){3}(?:/\d{1,2})?\b"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\b\d{3,4}-\d{3,4}-\d{3,4}\b"#, with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\b\d{1,2}:\d{2}(?::\d{2})?\b"#, with: " ", options: .regularExpression)
        s = s
            .replacingOccurrences(of: "（", with: "(")
            .replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: "＋", with: "+")
            .replacingOccurrences(of: "－", with: "-")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "—", with: " ")
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "✕", with: "*")
            .replacingOccurrences(of: "✖", with: "*")
            .replacingOccurrences(of: "＊", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "／", with: "/")
            .replacingOccurrences(of: "＝", with: "=")

        // Multi-character spoken operators (`去除以` MUST precede `除以`!).
        let wordReplacements: [(String, String)] = [
            ("去除以", " / "), ("乘以", " * "), ("乘上", " * "), ("相乘", " * "),
            ("除以", " / "),
            ("加上", " + "), ("减去", " - "),
            ("等于", " = "),
            (" multiplied by ", " * "), (" divided by ", " / "),
            (" equals ", " = ")
        ]
        for (k, v) in wordReplacements {
            s = s.replacingOccurrences(of: k, with: v, options: .caseInsensitive)
        }
        // Only replace English "plus" / "minus" / "times" when strictly between standalone numbers
        // (never turning "iPhone 15 Plus 256G" into `15 + 256`!).
        s = replaceNumericEnglishOps(s)
        // Single-character Chinese operators only when between numeric/paren tokens.
        s = replaceContextualChineseOps(s)
        return s
    }

    private static func replaceNumericEnglishOps(_ input: String) -> String {
        var s = input
        let ops: [(String, String)] = [
            (#"(?<=\d)\s+plus\s+(?=\d+(?:\.\d+)?(?![A-Za-z]))"#, " + "),
            (#"(?<=\d)\s+minus\s+(?=\d+(?:\.\d+)?(?![A-Za-z]))"#, " - "),
            (#"(?<=\d)\s+times\s+(?=\d+(?:\.\d+)?(?![A-Za-z]))"#, " * ")
        ]
        for (pat, rep) in ops {
            s = s.replacingOccurrences(of: pat, with: rep, options: [.regularExpression, .caseInsensitive])
        }
        return s
    }

    private static func replaceContextualChineseOps(_ input: String) -> String {
        let chars = Array(input)
        let numChars: Set<Character> = Set("0123456789零〇一二两三四五六七八九十百千万亿点()%")
        func nearestNonSpace(before idx: Int) -> Character? {
            var k = idx - 1
            while k >= 0 {
                if !chars[k].isWhitespace { return chars[k] }
                k -= 1
            }
            return nil
        }
        func nearestNonSpace(after idx: Int) -> Character? {
            var k = idx + 1
            while k < chars.count {
                if !chars[k].isWhitespace { return chars[k] }
                k += 1
            }
            return nil
        }
        var out = String()
        out.reserveCapacity(input.count + 8)
        for idx in chars.indices {
            let ch = chars[idx]
            let mapped: String? = {
                switch ch {
                case "加": return " + "
                case "减": return " - "
                case "乘": return " * "
                case "除": return " / "
                default: return nil
                }
            }()
            if let mapped {
                let prevOK = nearestNonSpace(before: idx).map { numChars.contains($0) } ?? false
                let nextOK = nearestNonSpace(after: idx).map { numChars.contains($0) } ?? false
                if prevOK && nextOK {
                    out.append(mapped)
                    continue
                }
            }
            out.append(ch)
        }
        return out
    }

    private static func stripThousandSeparators(_ input: String) -> String {
        let chars = Array(input)
        var out = String()
        out.reserveCapacity(input.count)
        for i in chars.indices {
            let nextIsExactlyThreeDigits = i + 3 < chars.count &&
                chars[i + 1].isASCII && chars[i + 1].isNumber &&
                chars[i + 2].isASCII && chars[i + 2].isNumber &&
                chars[i + 3].isASCII && chars[i + 3].isNumber &&
                (i + 4 >= chars.count || !(chars[i + 4].isASCII && chars[i + 4].isNumber))
            if chars[i] == ",",
               i > 0, chars[i - 1].isASCII, chars[i - 1].isNumber,
               nextIsExactlyThreeDigits {
                continue
            }
            out.append(chars[i])
        }
        return out
    }

    private static func tokenize(_ s: String, allowChineseWords: Bool) -> [Token] {
        let chars = Array(s)
        var tokens = [Token]()
        var i = 0
        let chineseNumeralChars: Set<Character> = Set("零〇一二两三四五六七八九十百千万亿点负")
        func isCJKNonNumeral(_ ch: Character) -> Bool {
            guard !chineseNumeralChars.contains(ch) else { return false }
            return ch.unicodeScalars.contains { scalar in
                (0x4E00...0x9FFF).contains(scalar.value) || (0x3400...0x4DBF).contains(scalar.value)
            }
        }

        while i < chars.count {
            let ch = chars[i]
            if ch.isWhitespace {
                i += 1
                continue
            }
            // Apply '%' directly to the immediately preceding number (e.g. `200 * 15%` -> `200 * 0.15`).
            if ch == "%", case .number(let prev)? = tokens.last {
                tokens[tokens.count - 1] = .number(prev / 100.0)
                i += 1
                continue
            }
            // Stop expression segments at '=' so LHS and RHS stay separated.
            if ch == "=" {
                tokens.append(.separator)
                i += 1
                continue
            }
            if ch == "(" {
                tokens.append(.lparen)
                i += 1
                continue
            }
            if ch == ")" {
                tokens.append(.rparen)
                i += 1
                continue
            }
            if "+-*/".contains(ch) {
                // Distinguish unary minus from binary minus: unary if start or after op/lparen/separator
                let isUnaryMinus = (ch == "-") && (tokens.isEmpty || {
                    switch tokens.last! {
                    case .op, .lparen, .separator: return true
                    case .number, .rparen: return false
                    }
                }())
                if isUnaryMinus, i + 1 < chars.count, chars[i + 1].isASCII, chars[i + 1].isNumber {
                    var j = i + 1
                    var dotSeen = false
                    while j < chars.count {
                        let c = chars[j]
                        if c.isASCII && c.isNumber { j += 1 }
                        else if c == "." && !dotSeen && j + 1 < chars.count && chars[j + 1].isASCII && chars[j + 1].isNumber {
                            dotSeen = true; j += 1
                        } else { break }
                    }
                    if let val = Double(String(chars[i..<j])) {
                        tokens.append(.number(val))
                        i = j
                        continue
                    }
                }
                // Guard against ISO/calendar dates (YYYY-MM-DD / YYYY/MM/DD / YYYY-MM / MM/DD) being misread.
                if (ch == "-" || ch == "/"), case .number(let prev)? = tokens.last,
                   prev.rounded() == prev {
                    let rem = String(chars[i...])
                    if prev >= 1900 && prev <= 2100 {
                        let fullDatePat = ch == "-" ? #"^-\d{1,2}-\d{1,2}(?!\d)"# : #"^/\d{1,2}/\d{1,2}(?!\d)"#
                        if let match = rem.range(of: fullDatePat, options: .regularExpression) {
                            tokens.removeLast()
                            tokens.append(.separator)
                            i += rem.distance(from: rem.startIndex, to: match.upperBound)
                            continue
                        }
                        if ch == "-", let match = rem.range(of: #"^(-\d{1,2})(?![\d.])"#, options: .regularExpression),
                           let month = Int(rem[match].dropFirst()), (1...12).contains(month) {
                            tokens.removeLast()
                            tokens.append(.separator)
                            i += rem.distance(from: rem.startIndex, to: match.upperBound)
                            continue
                        }
                    }
                }
                tokens.append(.op(ch))
                i += 1
                continue
            }
            if ch.isASCII && ch.isNumber {
                var j = i
                var dotSeen = false
                while j < chars.count {
                    let c = chars[j]
                    if c.isASCII && c.isNumber { j += 1 }
                    else if c == "." && !dotSeen && j + 1 < chars.count && chars[j + 1].isASCII && chars[j + 1].isNumber {
                        dotSeen = true; j += 1
                    } else { break }
                }
                // Skip unit-suffixed non-math tokens like `256G`, `12px`, `3.5GB` so product specs never parse as operands.
                let followedByUnitLetter = j < chars.count && chars[j].isASCII && chars[j].isLetter
                if !followedByUnitLetter, let val = Double(String(chars[i..<j])) {
                    tokens.append(.number(val))
                } else if tokens.last != .separator {
                    tokens.append(.separator)
                }
                i = j
                continue
            }
            if chineseNumeralChars.contains(ch) {
                var j = i
                while j < chars.count && chineseNumeralChars.contains(chars[j]) {
                    j += 1
                }
                let word = String(chars[i..<j])
                // When scanning prose (e.g. summary/evidence), reject lone Chinese numeral characters embedded
                // directly inside non-numeral Chinese words like "一致", "一下", "下一行", "一共", "十分"!
                let attachedToCJKWord = (i > 0 && isCJKNonNumeral(chars[i - 1])) ||
                    (j < chars.count && isCJKNonNumeral(chars[j]))
                // When parsing arithmetic goals (`allowChineseWords == true`), permit 1-char Chinese numeral
                // operands (e.g. "帮我算五加三百六十三..." or "...加五是多少") if an operator or paren sits
                // immediately on the opposite side; keep `allowChineseWords == false` strict so prose ("一致"/"一下") stays rejected.
                let adjacentToMathOp: Bool = {
                    guard allowChineseWords, word != "点", word != "负" else { return false }
                    var prevIdx = i - 1
                    while prevIdx >= 0 && chars[prevIdx].isWhitespace { prevIdx -= 1 }
                    if prevIdx >= 0 && "+-*/(".contains(chars[prevIdx]) { return true }
                    var nextIdx = j
                    while nextIdx < chars.count && chars[nextIdx].isWhitespace { nextIdx += 1 }
                    if nextIdx < chars.count && "+-*/=)".contains(chars[nextIdx]) { return true }
                    return false
                }()
                let rejectAsProse = (word.count == 1 && attachedToCJKWord && !adjacentToMathOp) ||
                    (!allowChineseWords && attachedToCJKWord)
                if !rejectAsProse, let val = parseChineseNumber(word) {
                    tokens.append(.number(val))
                } else if tokens.last != .separator {
                    tokens.append(.separator)
                }
                i = j
                continue
            }
            // Any other word/punctuation breaks contiguous expression (preventing "点击3号按钮，输入5" from merging).
            if tokens.last != .separator {
                tokens.append(.separator)
            }
            i += 1
        }
        return tokens
    }

    static func parseChineseNumber(_ raw: String) -> Double? {
        var s = raw.trimmed
        guard !s.isEmpty else { return nil }
        var negative = false
        if s.hasPrefix("负") {
            negative = true
            s = String(s.dropFirst())
        }
        guard !s.isEmpty else { return nil }
        let digitMap: [Character: Double] = [
            "零": 0, "〇": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        let smallUnits: [Character: Double] = ["十": 10, "百": 100, "千": 1000]
        let bigUnits: [Character: Double] = ["万": 10_000, "亿": 100_000_000]

        let parts = s.split(separator: "点", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let intPart = String(parts[0])
        guard !intPart.isEmpty else { return nil }

        // Handle pure digit-by-digit Chinese string without units (e.g. "三六三" -> 363)
        let hasUnit = intPart.contains { smallUnits[$0] != nil || bigUnits[$0] != nil }
        let integerValue: Double
        if !hasUnit {
            var acc: Double = 0
            for ch in intPart {
                guard let d = digitMap[ch] else { return nil }
                acc = acc * 10 + d
            }
            integerValue = acc
        } else {
            var total: Double = 0
            var section: Double = 0
            var currentDigit: Double? = nil
            var lastSmallUnit: Double = 0
            var lastBigUnit: Double = 0
            var sawZero = false
            for ch in intPart {
                if let d = digitMap[ch] {
                    if d == 0 {
                        // Keep `currentDigit = nil` on zero so `一千零十五` / `一万零十二` / `一千零十`
                        // multiplies `十` by 1 instead of 0!
                        sawZero = true
                        currentDigit = nil
                    } else {
                        currentDigit = d
                    }
                } else if let u = smallUnits[ch] {
                    let mult = (currentDigit == nil && u == 10) ? 1.0 : (currentDigit ?? 1.0)
                    section += mult * u
                    currentDigit = nil
                    lastSmallUnit = u
                    sawZero = false
                } else if let bu = bigUnits[ch] {
                    if let d = currentDigit {
                        section += d
                        currentDigit = nil
                    }
                    total += (section == 0 ? 1 : section) * bu
                    section = 0
                    lastSmallUnit = 0
                    lastBigUnit = bu
                    sawZero = false
                } else {
                    return nil
                }
            }
            if let d = currentDigit {
                // Spoken shorthand: "一百五" -> 150, "两千三" -> 2300, "一万五" -> 15000, "两万八" -> 28000
                if !sawZero && d > 0 && lastSmallUnit >= 100 && lastSmallUnit <= 1000 && intPart.count >= 3 {
                    section += d * (lastSmallUnit / 10.0)
                } else if !sawZero && d > 0 && lastSmallUnit == 0 && lastBigUnit >= 10_000 && intPart.count >= 3 {
                    section += d * (lastBigUnit / 10.0)
                } else {
                    section += d
                }
            }
            integerValue = total + section
        }

        var result = integerValue
        if parts.count == 2 {
            let fracPart = String(parts[1])
            guard !fracPart.isEmpty else { return nil }
            var place = 0.1
            for ch in fracPart {
                guard let d = digitMap[ch] else { return nil }
                result += d * place
                place *= 0.1
            }
        }
        return negative ? -result : result
    }

    private static func evaluateBestSubsequence(in segment: [Token]) -> ParsedExpression? {
        // Search longest valid balanced arithmetic sub-slice so parenthetical notes like
        // "计算 363 × 178（用计算器）" or list prefixes like "1) 363 × 178" still extract `363 * 178`.
        var best: ParsedExpression?
        for start in segment.indices {
            // Valid arithmetic sub-slice can only start with a number or '('
            switch segment[start] {
            case .number, .lparen: break
            default: continue
            }
            for end in stride(from: segment.count, through: start + 3, by: -1) {
                let slice = Array(segment[start..<end])
                // Valid sub-slice can only end with a number or ')'
                switch slice.last! {
                case .number, .rparen: break
                default: continue
                }
                if let best, slice.count <= best.operands.count + best.operators.count {
                    break
                }
                if let parsed = parseExactSlice(slice) {
                    if best == nil || parsed.operands.count > best!.operands.count {
                        best = parsed
                    }
                    break
                }
            }
        }
        return best
    }

    private static func parseExactSlice(_ slice: [Token]) -> ParsedExpression? {
        guard slice.count >= 3 else { return nil }
        var operands = [Double]()
        var operators = [Character]()
        for tok in slice {
            switch tok {
            case .number(let v): operands.append(v)
            case .op(let c): operators.append(c)
            default: break
            }
        }
        guard operands.count >= 2, !operators.isEmpty else { return nil }
        guard let value = evalTokens(slice), value.isFinite else { return nil }
        let canonical = slice.map { tok -> String in
            switch tok {
            case .number(let v): return formatNumber(v)
            case .op(let c): return " \(c) "
            case .lparen: return "("
            case .rparen: return ")"
            case .separator: return ""
            }
        }.joined()
        return ParsedExpression(canonical: canonical, operands: operands, operators: operators, value: value)
    }

    private static func evalTokens(_ tokens: [Token]) -> Double? {
        var idx = 0
        func parseExpr() -> Double? {
            guard var lhs = parseTerm() else { return nil }
            while idx < tokens.count {
                if case .op(let c) = tokens[idx], c == "+" || c == "-" {
                    idx += 1
                    guard let rhs = parseTerm() else { return nil }
                    lhs = (c == "+") ? (lhs + rhs) : (lhs - rhs)
                } else {
                    break
                }
            }
            return lhs
        }
        func parseTerm() -> Double? {
            guard var lhs = parseFactor() else { return nil }
            while idx < tokens.count {
                if case .op(let c) = tokens[idx], c == "*" || c == "/" {
                    idx += 1
                    guard let rhs = parseFactor() else { return nil }
                    if c == "/" {
                        guard abs(rhs) > 1e-12 else { return nil }
                        lhs /= rhs
                    } else {
                        lhs *= rhs
                    }
                } else {
                    break
                }
            }
            return lhs
        }
        func parseFactor() -> Double? {
            guard idx < tokens.count else { return nil }
            switch tokens[idx] {
            case .number(let v):
                idx += 1
                return v
            case .lparen:
                idx += 1
                guard let inner = parseExpr(), idx < tokens.count, tokens[idx] == .rparen else { return nil }
                idx += 1
                return inner
            default:
                return nil
            }
        }
        guard let val = parseExpr(), idx == tokens.count else { return nil }
        return val
    }

    private static func extractClaimedResult(from raw: String, excluding expr: ParsedExpression) -> Double? {
        let normalized = normalizeMathText(raw)
        // Prefer the number immediately after '=' or result keywords ("结果为", "等于", "答案是", "is ")
        let resultMarkers = ["=", "结果为", "结果是", "结果：", "结果:", "答案是", "答案为", "得数为", "得数"]
        for marker in resultMarkers {
            if let range = normalized.range(of: marker, options: .backwards) {
                let tail = String(normalized[range.upperBound...])
                if let firstNum = extractAllNumbers(from: tail).first {
                    return firstNum
                }
            }
        }
        // Fallback: take the last number in text that is not simply repeating the expression's own operands
        // (unless the true expected value happens to equal one of the operands, e.g. 5 * 1 = 5).
        let nums = extractAllNumbers(from: normalized)
        guard !nums.isEmpty else { return nil }
        if nums.count == 1 {
            return nums[0]
        }
        if let last = nums.last {
            let isOnlyOperands = nums.count == expr.operands.count &&
                zip(nums, expr.operands).allSatisfy { valuesMatch(expected: $0, actual: $1) }
            if !isOnlyOperands {
                return last
            }
        }
        return nil
    }

    private static func extractAllNumbers(from normalized: String) -> [Double] {
        tokenize(normalized, allowChineseWords: false).compactMap { tok in
            if case .number(let v) = tok { return v }
            return nil
        }
    }

    private static func sameExpression(_ lhs: ParsedExpression, _ rhs: ParsedExpression) -> Bool {
        guard lhs.operators == rhs.operators, lhs.operands.count == rhs.operands.count else {
            return false
        }
        return zip(lhs.operands, rhs.operands).allSatisfy { valuesMatch(expected: $0, actual: $1) }
    }

    static func valuesMatch(expected: Double, actual: Double) -> Bool {
        let diff = abs(expected - actual)
        if diff <= 1e-6 { return true }
        // Tolerate standard displayed rounding on non-integer quotients (e.g. 1/3 -> 0.3333 or 0.33)
        let isExpectedInteger = abs(expected - expected.rounded()) <= 1e-9
        if !isExpectedInteger {
            let scale = max(1.0, abs(expected))
            return diff / scale <= 0.005
        }
        return false
    }

    static func formatNumber(_ v: Double) -> String {
        if abs(v - v.rounded()) <= 1e-9 && abs(v) < 1e15 {
            return String(Int64(v.rounded()))
        }
        return String(format: "%.6g", v)
    }
}
