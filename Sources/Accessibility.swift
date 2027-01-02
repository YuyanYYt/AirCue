import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Rectangles use the global Quartz coordinate system, in points. IDs only
/// identify elements in this observation, never an object in a later AX tree.
struct AXItem: Identifiable, Equatable, Sendable {
    let id: Int
    let role: String
    let label: String
    let frame: CGRect
    let canPress: Bool
    var isSecureTextField: Bool = false
    fileprivate(set) var windowControl=false
    // No live AX references cross a suspension point or survive the snapshot.
    fileprivate var identity: Int?

    init(id: Int, role: String, label: String, frame: CGRect, canPress: Bool, isSecureTextField: Bool = false) {
        self.id = id
        self.role = role
        self.label = label
        self.frame = frame
        self.canPress = canPress
        self.isSecureTextField = isSecureTextField
    }
    var isEditableInput: Bool {
        ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(role)
            || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole)
    }
    var isProtectedInput: Bool {
        TurboPrivacyPolicy.isPrivacyEnforced && role == kAXSecureTextFieldSubrole
    }

    /// Preserve the distinction between missing AX metadata and a protected
    /// hit. Never expose the field's actual bounds, label or AX reference.
    static func protectedInput(at point: CGPoint) -> Self {
        AXItem(id:0, role:kAXSecureTextFieldSubrole, label:"",
               frame:CGRect(x:point.x, y:point.y, width:1, height:1), canPress:false,
               isSecureTextField: true)
    }
    /// Web containers often rebuild the backing AX element on focus/hover.
    /// Never reuse that stale reference. This comparison is only for a fresh
    /// hit at the same location and in an already validated foreground window.
    func corresponds(to other:AXItem) -> Bool {
        guard !isProtectedInput, !other.isProtectedInput,
              role==other.role,frame.close(to:other.frame,tolerance:1),canPress==other.canPress,
              windowControl==other.windowControl else {return false}
        if self==other || (identity != nil && identity==other.identity && label==other.label) {return true}
        if ["AXTextField","AXSearchField","AXComboBox"].contains(role) {
            return label==other.label || label.isEmpty || other.label.isEmpty
        }
        return !label.isEmpty && label==other.label
    }
    /// True when `other` is an inner label/cell inside an AppKit table/outline row (`AXRow`/`AXCell`),
    /// such as sidebar mailbox/folder items in Mail, Finder, Notes, or Music.
    func containsChildHit(_ other: AXItem) -> Bool {
        guard !windowControl, !other.windowControl,
              ["AXRow","AXCell","AXButton","AXTab","AXRadioButton","AXLink","AXGroup"].contains(role),
              ["AXTextField","AXStaticText","AXCell","AXImage","AXGroup","AXLink","AXButton"].contains(other.role),
              frame.insetBy(dx: -4, dy: -4).contains(other.frame) else { return false }
        let outerArea = max(1, frame.width * frame.height)
        let innerArea = max(0, other.frame.width * other.frame.height)
        let strictlySmallerChild = innerArea <= outerArea * 0.85
        let compatibleLabel = label.isEmpty || other.label.isEmpty || label == other.label ||
            label.localizedCaseInsensitiveContains(other.label) || other.label.localizedCaseInsensitiveContains(label)
        return role != other.role || compatibleLabel || strictlySmallerChild
    }
    static func sameHit(_ a:AXItem?,_ b:AXItem?)->Bool {
        if let a,let b {return a.corresponds(to:b) || a.containsChildHit(b) || b.containsChildHit(a)}
        return a==nil && b==nil
    }
    static func linkAppearedOrDisappeared(_ old:AXItem?,_ new:AXItem?,at point:CGPoint)->Bool {
        if (old == nil) != (new == nil), let link = old ?? new {
            return link.role == "AXLink" && !link.windowControl && link.frame.contains(point)
        }
        if let old, let new, old.role == "AXLink", new.role == "AXLink",
           !old.windowControl, !new.windowControl,
           (old.label.isEmpty || new.label.isEmpty || old.label == new.label),
           old.frame.contains(point) && new.frame.contains(point) {
            return true
        }
        return false
    }
    /// Universal tolerance for lazily hydrated DOM / Electron / WebKit / Catalyst AX nodes
    /// (e.g. `none -> AXTextField` or `AXGroup -> AXButton` when hovering or focusing a web/app control)
    /// once visual pixel-patch stability at `point` has been verified across frames.
    static func controlHydrated(_ old:AXItem?,_ new:AXItem?,at point:CGPoint)->Bool {
        guard old?.isProtectedInput != true, new?.isProtectedInput != true else { return false }
        if linkAppearedOrDisappeared(old, new, at: point) { return true }
        if (old == nil) != (new == nil), let item = old ?? new {
            return !item.windowControl && item.frame.insetBy(dx: -6, dy: -6).contains(point)
        }
        if let old, let new, !old.windowControl, !new.windowControl,
           old.frame.insetBy(dx: -6, dy: -6).contains(point),
           new.frame.insetBy(dx: -6, dy: -6).contains(point) {
            let rotatingInputPlaceholder = old.isEditableInput && new.isEditableInput &&
                old.frame.close(to: new.frame, tolerance: 6)
            let innerInputChild = (old.isEditableInput && ["AXStaticText", "AXGroup", "AXImage"].contains(new.role) && old.frame.insetBy(dx: -4, dy: -4).contains(new.frame)) ||
                (new.isEditableInput && ["AXStaticText", "AXGroup", "AXImage"].contains(old.role) && new.frame.insetBy(dx: -4, dy: -4).contains(old.frame))
            let compatible = rotatingInputPlaceholder || innerInputChild ||
                old.label.isEmpty || new.label.isEmpty || old.label == new.label ||
                old.label.localizedCaseInsensitiveContains(new.label) || new.label.localizedCaseInsensitiveContains(old.label) ||
                !old.frame.close(to: new.frame, tolerance: 6)
            if compatible { return true }
        }
        return false
    }
    /// Log which constraint failed without storing any control text or URL.
    static func comparison(_ a:AXItem?,_ b:AXItem?)->String {
        guard let a,let b else {return (a?.role ?? "none")+"→"+(b?.role ?? "none")}
        var changes=[String]()
        if !a.frame.close(to:b.frame,tolerance:1) {changes.append("rect")}
        if a.label != b.label {changes.append("label")}
        if a.canPress != b.canPress {changes.append("press")}
        if a.windowControl != b.windowControl {changes.append("window")}
        if a.identity != b.identity {changes.append("id")}
        return a.role+"→"+b.role+" "+changes.joined(separator:",")
    }
}

/// In-memory comparison of labels already filtered by readNode. Never fetch AXValue here.
struct AXReadout: Sendable {
    let role: String
    let frame: CGRect
    let digest: Int
    let isTimerLike: Bool
    let hasCredentialCue: Bool

    init(role: String, frame: CGRect, text: String, hasCredentialCue: Bool? = nil) {
        self.role = role
        self.frame = frame
        self.digest = text.hashValue
        self.isTimerLike = Self.looksLikeTimer(text)
        self.hasCredentialCue = hasCredentialCue ?? IrreversibleActionClassifier.containsCredentialDomainCue(text)
    }

    /// Rejects live clocks and media playback timers (e.g. "01:23", "12:34:56", "01:23 / 04:56",
    /// "-03:12", "12:34 PM", "45s") while preserving normal numeric readouts and expressions.
    static func looksLikeTimer(_ raw: String) -> Bool {
        var s = raw.trimmed.replacingOccurrences(of: "：", with: ":")
        guard !s.isEmpty, s.count <= 32 else { return false }
        let lower = s.lowercased()
        for prefix in ["上午", "下午", "am", "pm"] {
            if lower.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count)).trimmed
                break
            }
        }
        for suffix in ["上午", "下午", "am", "pm"] {
            if s.lowercased().hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmed
                break
            }
        }
        if s.contains("/") {
            let halves = s.split(separator: "/").map { String($0).trimmed }
            if halves.count == 2 && isSingleClockOrDuration(halves[0]) && isSingleClockOrDuration(halves[1]) {
                return true
            }
        }
        return isSingleClockOrDuration(s)
    }

    private static func isSingleClockOrDuration(_ raw: String) -> Bool {
        var s = raw.trimmed
        guard !s.isEmpty else { return false }
        if s.hasPrefix("-") || s.hasPrefix("−") {
            s = String(s.dropFirst()).trimmed
        }
        // Colon-separated time: MM:SS, H:MM:SS, HH:MM, optional .d fractional seconds
        if s.contains(":") {
            let parts = s.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3 else { return false }
            guard let first = parts.first, (1...2).contains(first.count), first.allSatisfy(\.isASCII), first.allSatisfy(\.isNumber) else {
                return false
            }
            for mid in parts.dropFirst().dropLast() {
                guard mid.count == 2, mid.allSatisfy(\.isASCII), mid.allSatisfy(\.isNumber) else { return false }
            }
            if let last = parts.last {
                let secParts = last.split(separator: ".", omittingEmptySubsequences: false)
                guard secParts.count == 1 || secParts.count == 2 else { return false }
                let sec = secParts[0]
                guard sec.count == 2, sec.allSatisfy(\.isASCII), sec.allSatisfy(\.isNumber) else { return false }
                if secParts.count == 2 {
                    let frac = secParts[1]
                    guard (1...3).contains(frac.count), frac.allSatisfy(\.isASCII), frac.allSatisfy(\.isNumber) else { return false }
                }
                return true
            }
        }
        // Short unit duration like "45s", "45秒", "01m 23s"
        let compact = s.lowercased().filter { !$0.isWhitespace }
        if compact.hasSuffix("s") || compact.hasSuffix("秒") {
            let body = String(compact.dropLast())
            if !body.isEmpty && (1...3).contains(body.count) && body.allSatisfy(\.isASCII) && body.allSatisfy(\.isNumber) {
                return true
            }
            if let mIdx = body.firstIndex(of: "m") {
                let mins = body[..<mIdx], secs = body[body.index(after: mIdx)...]
                if (1...2).contains(mins.count) && (1...2).contains(secs.count) &&
                    mins.allSatisfy(\.isASCII) && mins.allSatisfy(\.isNumber) &&
                    secs.allSatisfy(\.isASCII) && secs.allSatisfy(\.isNumber) {
                    return true
                }
            }
        }
        return false
    }
}

struct AXContext: Sendable {
    let windowTitle: String
    let windowFrame: CGRect?
    let items: [AXItem]
    let focusedRole: String
    let secure: Bool
    let focusedFrame: CGRect?
    var scrollAreas: [CGRect] = []
    /// Safe non-content boolean for non-secure editable inputs (read via kAXNumberOfCharactersAttribute only).
    var focusedIsEmpty: Bool? = nil
    /// Safe non-content boolean indicating whether the focused AX element reports settable `kAXValueAttribute`.
    var focusedIsEditable: Bool? = nil
    /// Local verification only. Store geometry, never text or AX values.
    var textRegions: [CGRect] = []
    /// Local-only fingerprints of non-editable labels in the focused window.
    var readouts: [AXReadout] = []
    /// False when AX inspection failed, timed out, or was denied (`Self.empty`).
    var axReadable: Bool = true
    /// False when BFS traversal hit a budget cap, deadline, IPC error, or cross-PID child drop.
    var axTraversalComplete: Bool = true
    /// False when `kAXFocusedUIElementAttribute` returned an unexpected error, cross-PID OOPIF element, or unreadable node.
    var axFocusQueryClean: Bool = true
    /// True when any non-root visited AX node has a semantic non-shell role or any collected item is not a window chrome control.
    var hasNonShellAXNode: Bool = false
    /// True when the focused web/container element exposes a valid non-secure `AXEditableAncestor`.
    var focusedEditableAncestor: Bool = false
    /// Count of collected window-chrome controls (close/minimize/zoom/fullscreen buttons).
    var windowControlCount: Int = 0
    /// True when the focused window or any visible descendant is a modal sheet/dialog (excluding `AXPopover`).
    var hasModalOrSheet: Bool = false
    /// Lightweight structural signature of visible modal/sheet nodes (`0` when `!hasModalOrSheet`).
    var modalSignature: Int = 0
    /// Count of collected non-window-chrome controls (`!item.windowControl`).
    var nonWindowControlCount: Int = 0
    /// Unconditional metadata flag indicating whether the focused element is a secure/password field
    /// (`kAXSecureTextFieldSubrole` or `AXProtectedContent`), independent of `TurboPrivacyPolicy`.
    var focusedIsSecureTextField: Bool = false
    /// Sanitized label/title/placeholder of the currently focused AX element.
    var focusedLabel: String = ""
    /// AX subrole of the currently focused element (e.g. `AXSearchField`).
    var focusedSubrole: String = ""
    /// AX identifier (`kAXIdentifierAttribute`) of the currently focused element.
    var focusedIdentifier: String = ""
    /// True when the focused element is or resides inside an `AXWebArea` document container.
    var focusedInsideWebArea: Bool = false
    /// True when the focused element resides inside an `AXToolbar` container (e.g. browser chrome / address bar).
    var focusedInToolbar: Bool = false
    /// True when the focused element's ancestor chain to window/web-area/root was cleanly resolved without cap, timeout, cycle, cross-PID, or IPC error.
    var focusAncestryResolved: Bool = false
    /// Largest clipped `AXWebArea` bounds (>= 80x80 pt) discovered during window BFS traversal.
    var webAreaFrame: CGRect? = nil

    init(
        windowTitle: String,
        windowFrame: CGRect?,
        items: [AXItem],
        focusedRole: String,
        secure: Bool,
        focusedFrame: CGRect?,
        scrollAreas: [CGRect] = [],
        focusedIsEmpty: Bool? = nil,
        focusedIsEditable: Bool? = nil,
        textRegions: [CGRect] = [],
        readouts: [AXReadout] = [],
        axReadable: Bool = true,
        axTraversalComplete: Bool = true,
        axFocusQueryClean: Bool = true,
        hasNonShellAXNode: Bool = false,
        focusedEditableAncestor: Bool = false,
        windowControlCount: Int = 0,
        hasModalOrSheet: Bool = false,
        modalSignature: Int = 0,
        nonWindowControlCount: Int? = nil,
        focusedIsSecureTextField: Bool = false,
        focusedLabel: String = "",
        focusedSubrole: String = "",
        focusedIdentifier: String = "",
        focusedInsideWebArea: Bool = false,
        focusedInToolbar: Bool = false,
        focusAncestryResolved: Bool = false,
        webAreaFrame: CGRect? = nil
    ) {
        self.windowTitle = windowTitle
        self.windowFrame = windowFrame
        self.items = items
        self.focusedRole = focusedRole
        self.secure = secure
        self.focusedFrame = focusedFrame
        self.scrollAreas = scrollAreas
        self.focusedIsEmpty = focusedIsEmpty
        self.focusedIsEditable = focusedIsEditable
        self.textRegions = textRegions
        self.readouts = readouts
        self.axReadable = axReadable
        self.axTraversalComplete = axTraversalComplete
        self.axFocusQueryClean = axFocusQueryClean
        self.hasNonShellAXNode = hasNonShellAXNode
        self.focusedEditableAncestor = focusedEditableAncestor
        self.windowControlCount = windowControlCount
        self.hasModalOrSheet = hasModalOrSheet
        self.modalSignature = modalSignature
        self.nonWindowControlCount = nonWindowControlCount ?? items.reduce(0) { $0 + ($1.windowControl ? 0 : 1) }
        self.focusedIsSecureTextField = focusedIsSecureTextField
        self.focusedLabel = focusedLabel
        self.focusedSubrole = focusedSubrole
        self.focusedIdentifier = focusedIdentifier
        self.focusedInsideWebArea = focusedInsideWebArea
        self.focusedInToolbar = focusedInToolbar
        self.focusAncestryResolved = focusAncestryResolved
        self.webAreaFrame = webAreaFrame
    }

    /// Detects genuine modal sheets/dialogs while explicitly excluding `AXPopover`
    /// so normal tool/color popovers never falsely invalidate strategic advice.
    static func isModalNode(role: String, subrole: String, isRootWindow: Bool = false) -> Bool {
        guard role != "AXPopover", subrole != "AXPopover" else { return false }
        if role == "AXSheet" || role == "AXDialog" ||
           subrole == "AXSheet" || subrole == "AXDialog" || subrole == "AXSystemDialog" {
            return true
        }
        if isRootWindow && subrole != "AXStandardWindow" &&
           (subrole == "AXDialog" || subrole == "AXSystemDialog" || subrole == "AXSheet") {
            return true
        }
        return false
    }
}

/// AX reads are synchronous IPC. Run these methods off the main thread.
final class AXInspector: Sendable {
    // A system-wide element sets the timeout for this process. Set it once,
    // since child references don't inherit per-application timeouts.
    private static let timeout = AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.055)
    private static let axSnapshotQueue = DispatchQueue(label: "com.aircue.mac.ax.snapshot", qos: .userInitiated)
    private static let axFastProbeQueue = DispatchQueue(label: "com.aircue.mac.ax.fastprobe", qos: .userInitiated)

    private final class OffloadGate<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?
        private var cancelled = false

        func install(_ continuation: CheckedContinuation<T, Never>, onAlreadyCancelled: () -> T) -> Bool {
            let alreadyCancelled: Bool = lock.withLock {
                if cancelled {
                    return true
                }
                self.continuation = continuation
                return false
            }
            if alreadyCancelled {
                continuation.resume(returning: onAlreadyCancelled())
                return false
            }
            return true
        }

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel(fallback: () -> T) {
            let pending: CheckedContinuation<T, Never>? = lock.withLock {
                cancelled = true
                let current = continuation
                continuation = nil
                return current
            }
            pending?.resume(returning: fallback())
        }

        func complete(_ value: T) {
            let pending: CheckedContinuation<T, Never>? = lock.withLock {
                let current = continuation
                continuation = nil
                return current
            }
            pending?.resume(returning: value)
        }
    }

    /// Offloads synchronous AX IPC onto a dedicated serial GCD queue without blocking
    /// `@MainActor` or the Swift cooperative thread pool.
    /// Invariant: `axSnapshotQueue` and `axFastProbeQueue` never synchronously wait on each other
    /// and never synchronously wait on `DispatchQueue.main`.
    private static func runOffloaded<T: Sendable>(
        on queue: DispatchQueue,
        cancelledValue: @escaping @Sendable () -> T,
        work: @escaping @Sendable (_ isCancelled: @escaping @Sendable () -> Bool) -> T
    ) async -> T {
        if Task.isCancelled {
            return cancelledValue()
        }
        let gate = OffloadGate<T>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard gate.install(continuation, onAlreadyCancelled: cancelledValue) else {
                    return
                }
                queue.async {
                    guard !gate.isCancelled else { return }
                    let result = work { gate.isCancelled }
                    gate.complete(result)
                }
            }
        } onCancel: {
            gate.cancel(fallback: cancelledValue)
        }
    }
    private static let controls: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton",
        "AXLink", "AXMenuItem", "AXMenuBarItem", "AXDisclosureTriangle", "AXSwitch",
        "AXTab", "AXSlider", "AXRow", "AXCell", "AXTextField", "AXTextArea",
        "AXComboBox", "AXDateField", "AXTimeField", "AXSearchField"
    ]
    private static let inputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"
    ]

    private static func isControlRole(_ role: String) -> Bool {
        controls.contains(role) || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole)
    }

    private static func isInputRole(_ role: String) -> Bool {
        inputRoles.contains(role) || (TurboPrivacyPolicy.isRuntimeUnrestricted && role == kAXSecureTextFieldSubrole)
    }

    private struct Node {
        let role: String
        let subrole: String
        let frame: CGRect?
        let label: String
        let secure: Bool
        let isSecureTextField: Bool
        let hidden: Bool
        let enabled: Bool
        let identifier: String
        let hasCredentialCue: Bool
    }

    private static func empty(secure: Bool = false) -> AXContext {
        AXContext(windowTitle: "", windowFrame: nil, items: [],
                  focusedRole: secure ? "AXSecureTextField" : "", secure: secure, focusedFrame: nil,
                  axReadable: false, axTraversalComplete: false, axFocusQueryClean: false,
                  focusedIsSecureTextField: secure,
                  focusAncestryResolved: false, webAreaFrame: nil)
    }

    private static func axErrorValue(_ raw: AnyObject) -> AXError? {
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        guard AXValueGetType(value) == .axError else { return nil }
        var err = AXError.success
        guard AXValueGetValue(value, .axError, &err) else { return nil }
        return err
    }

    private static let nonShellRoles: Set<String> = [
        "AXWebArea", "AXOutline", "AXTable", "AXList", "AXBrowser", "AXCollection",
        "AXImage", "AXScrollArea", "AXSplitGroup", "AXSheet", "AXDialog", "AXPopover",
        "AXTabGroup", "AXLink", "AXStaticText"
    ]

    func snapshot(pid: pid_t, bounds: CGRect) -> AXContext {
        snapshotImpl(pid: pid, bounds: bounds, isCancelled: { Task.isCancelled })
    }

    func snapshotAsync(pid: pid_t, bounds: CGRect) async -> AXContext {
        await Self.runOffloaded(
            on: Self.axSnapshotQueue,
            cancelledValue: { Self.empty(secure: TurboPrivacyPolicy.isLiveSecureInputBlocked()) },
            work: { isCancelled in
                self.snapshotImpl(pid: pid, bounds: bounds, isCancelled: isCancelled)
            }
        )
    }

    private func snapshotImpl(pid: pid_t, bounds: CGRect, isCancelled: () -> Bool) -> AXContext {
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() { return Self.empty(secure: true) }
        guard !isCancelled(), canRead(pid), Self.valid(bounds) else { return Self.empty() }
        let deadline = DispatchTime.now() + .milliseconds(160)
        let app = AXUIElementCreateApplication(pid)
        guard let state = attributes(app, [kAXFrontmostAttribute, kAXFocusedWindowAttribute,
                                           kAXFocusedUIElementAttribute]),
              state[0] as? Bool == true else { return Self.empty() }
        var focusElem: AXUIElement?
        var focus: Node?
        var axFocusQueryClean: Bool
        var unwrappedInsideWebContainer = false
        let rawFocus = state[2]
        if CFGetTypeID(rawFocus) == AXUIElementGetTypeID() {
            let rawElem = rawFocus as! AXUIElement
            var owner: pid_t = 0
            if AXUIElementGetPid(rawElem, &owner) == .success, owner == pid {
                let node = readNode(rawElem)
                if TurboPrivacyPolicy.isPrivacyEnforced, node?.secure == true { return Self.empty(secure: true) }
                focusElem = rawElem
                focus = node
                axFocusQueryClean = (node != nil)
            } else {
                if TurboPrivacyPolicy.isPrivacyEnforced, readNode(rawElem)?.secure == true { return Self.empty(secure: true) }
                axFocusQueryClean = false
            }
        } else if let focusErr = Self.axErrorValue(rawFocus) {
            axFocusQueryClean = (focusErr == .noValue || focusErr == .attributeUnsupported || focusErr == .notImplemented)
        } else {
            axFocusQueryClean = false
        }

        // Multi-hop cycle-safe focus unwrapping for web/container bridges (up to 4 hops).
        // Reuses already-fetched `focus.role` so zero redundant kAXRoleAttribute IPCs occur.
        if var currentElem = focusElem, var currentNode = focus {
            let unwrapContainers: Set<String> = ["AXWebArea", "AXGroup", "AXScrollArea"]
            var seenFocus = Set<AXUIElement>()
            seenFocus.insert(currentElem)
            var passedWebArea = (currentNode.role == "AXWebArea")
            for _ in 0..<4 {
                guard unwrapContainers.contains(currentNode.role), !isCancelled() else { break }
                if DispatchTime.now() >= deadline {
                    axFocusQueryClean = false
                    break
                }
                var inner: CFTypeRef?
                let innerStatus = AXUIElementCopyAttributeValue(currentElem, kAXFocusedUIElementAttribute as CFString, &inner)
                guard innerStatus == .success, let inner, CFGetTypeID(inner) == AXUIElementGetTypeID() else {
                    if innerStatus != .noValue && innerStatus != .attributeUnsupported && innerStatus != .notImplemented && innerStatus != .success {
                        axFocusQueryClean = false
                    }
                    break
                }
                let childElem = inner as! AXUIElement
                guard seenFocus.insert(childElem).inserted else { break }
                let childNode = readNode(childElem)
                if TurboPrivacyPolicy.isPrivacyEnforced, childNode?.secure == true { return Self.empty(secure: true) }
                var childOwner: pid_t = 0
                guard AXUIElementGetPid(childElem, &childOwner) == .success, childOwner == pid else {
                    axFocusQueryClean = false
                    break
                }
                guard let childNode else {
                    axFocusQueryClean = false
                    break
                }
                if passedWebArea {
                    unwrappedInsideWebContainer = true
                }
                if childNode.role == "AXWebArea" {
                    passedWebArea = true
                }
                currentElem = childElem
                currentNode = childNode
            }
            focusElem = currentElem
            focus = currentNode
        }

        guard let window = element(state[1], pid: pid), let root = readNode(window),
              !root.hidden, (TurboPrivacyPolicy.isRuntimeUnrestricted || !root.secure), let windowFrame = root.frame,
              windowFrame.intersects(bounds) else { return Self.empty() }

        let focusedLabel = focus?.label ?? ""
        let focusedSubrole = focus?.subrole ?? ""
        let rawFocusedIdentifier = String((focus?.identifier ?? "").prefix(128))
        let focusedIdentifier = (TurboPrivacyPolicy.isPrivacyEnforced && (
            focus?.secure == true
            || focus?.isSecureTextField == true
            || Self.containsFilteredPattern(rawFocusedIdentifier)
        )) ? "" : rawFocusedIdentifier
        var focusedInsideWebArea = unwrappedInsideWebContainer || (focus?.role == "AXWebArea")
        var focusedInToolbar = false
        var focusAncestryResolved = false
        if focusedInsideWebArea {
            focusAncestryResolved = axFocusQueryClean
        } else if axFocusQueryClean, let startElem = focusElem {
            if CFEqual(startElem, window) {
                focusAncestryResolved = true
                focusedInToolbar = (focus?.role == "AXToolbar")
            } else {
                let parentWalkDeadline = min(deadline, DispatchTime.now() + .milliseconds(25))
                var current = startElem
                var currentRole = focus?.role ?? ""
                var seenAncestors = Set<AXUIElement>()
                seenAncestors.insert(current)
                var walkResolved = false
                var sawToolbar = (currentRole == "AXToolbar")
                for _ in 0..<48 {
                    guard DispatchTime.now() < parentWalkDeadline, !isCancelled() else {
                        walkResolved = false
                        break
                    }
                    var parentRef: CFTypeRef?
                    let parentStatus = AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentRef)
                    if parentStatus == .noValue || parentStatus == .attributeUnsupported || parentStatus == .notImplemented {
                        walkResolved = (currentRole == "AXWindow" || currentRole == "AXApplication")
                        break
                    }
                    guard parentStatus == .success, let parentRef,
                          CFGetTypeID(parentRef) == AXUIElementGetTypeID() else {
                        walkResolved = false
                        break
                    }
                    let anc = parentRef as! AXUIElement
                    var ancOwner: pid_t = 0
                    guard AXUIElementGetPid(anc, &ancOwner) == .success, ancOwner == pid,
                          seenAncestors.insert(anc).inserted else {
                        walkResolved = false
                        break
                    }
                    if CFEqual(anc, window) {
                        walkResolved = true
                        break
                    }
                    var roleRef: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(anc, kAXRoleAttribute as CFString, &roleRef) == .success,
                          let ancRole = roleRef as? String else {
                        walkResolved = false
                        break
                    }
                    if ancRole == "AXApplication" {
                        walkResolved = true
                        break
                    }
                    if ancRole == "AXWebArea" {
                        focusedInsideWebArea = true
                        sawToolbar = false
                        walkResolved = true
                        break
                    } else if ancRole == "AXToolbar" {
                        sawToolbar = true
                    }
                    current = anc
                    currentRole = ancRole
                }
                focusAncestryResolved = walkResolved
                focusedInToolbar = walkResolved && sawToolbar && !focusedInsideWebArea
            }
        }

        let visible = windowFrame.intersection(bounds)
        let precomputedWindows = Self.frontOccludingWindows(intersecting: visible)
        var traversalIncomplete = false
        var hasNonShellAXNode = false
        var hasModalOrSheet = false
        var modalHasher = Hasher()
        var result = [AXItem]()
        var scrollAreas = [CGRect]()
        var webAreaFrame: CGRect? = nil
        var textRegions = [CGRect]()
        var readouts = [AXReadout]()
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var next = 0
        var visited = Set<AXUIElement>()
        while next < queue.count, next < 200, result.count < 64,
              DispatchTime.now() < deadline, !isCancelled() {
            let (current, depth) = queue[next]
            next += 1
            guard visited.insert(current).inserted else { continue }
            guard let node = depth == 0 ? root : readNode(current) else {
                if depth > 0 { traversalIncomplete = true }
                continue
            }
            guard (TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure), !node.hidden else { continue }
            if depth > 0, Self.nonShellRoles.contains(node.role) {
                hasNonShellAXNode = true
            }
            if let frame = node.frame, !visible.intersects(frame) { continue }
            if AXContext.isModalNode(role: node.role, subrole: node.subrole, isRootWindow: depth == 0) {
                hasModalOrSheet = true
                modalHasher.combine(node.role)
                modalHasher.combine(node.subrole)
                if let frame = node.frame {
                    modalHasher.combine(Int((frame.width / 8).rounded()) * 8)
                    modalHasher.combine(Int((frame.height / 8).rounded()) * 8)
                }
                modalHasher.combine(node.label)
            }
            // Preserve the existing traversal budget and numbering of actionable elements.
            // Collect static text readouts only (exclude editable inputs so rotating search placeholders/carets never false-credit `.output`).
            if textRegions.count < 24, let frame = node.frame, visible.contains(frame),
               node.role == "AXStaticText" {
                textRegions.append(frame)
            }
            if ["AXScrollArea", "AXWebArea"].contains(node.role), let frame = node.frame {
                let clipped = frame.intersection(visible)
                if !clipped.isNull, clipped.width >= 80 && clipped.height >= 80 {
                    scrollAreas.append(clipped)
                    if node.role == "AXWebArea" {
                        if let existing = webAreaFrame {
                            if (clipped.width * clipped.height) > (existing.width * existing.height) {
                                webAreaFrame = clipped
                            }
                        } else {
                            webAreaFrame = clipped
                        }
                    }
                }
            }
            if readouts.count < 32, node.role == "AXStaticText" || node.role == "AXValueIndicator",
               (!node.label.isEmpty || node.hasCredentialCue), let frame = node.frame, visible.contains(frame) {
                readouts.append(AXReadout(
                    role: node.role,
                    frame: frame,
                    text: node.label,
                    hasCredentialCue: node.hasCredentialCue || IrreversibleActionClassifier.containsCredentialDomainCue(node.label)
                ))
            }
            if node.enabled, Self.isControlRole(node.role), let frame = node.frame,
               visible.contains(frame), DispatchTime.now() < deadline,
               let hit = topmost(at: Self.center(frame), pid: pid, allowSystemWideFallback: false, precomputedWindows: precomputedWindows),
               isTarget(current, hit: hit, pid: pid, until: deadline) {
                let item = makeItem(id: result.count + 1, node: node, frame: frame,
                                    element: current, window: window)
                if !item.label.isEmpty || item.canPress || Self.isInputRole(item.role) {
                    if !item.windowControl {
                        hasNonShellAXNode = true
                    }
                    result.append(item)
                }
            }
            if Self.isInputRole(node.role) { continue }
            if depth >= 14 || queue.count >= 320 || DispatchTime.now() >= deadline {
                traversalIncomplete = true
                continue
            }
            let perContainerCap = (node.role == kAXOutlineRole as String || node.role == kAXTableRole as String || node.role == kAXListRole as String) ? 32 : 64
            let limit = min(perContainerCap, 320 - queue.count)
            let descendants = children(current, pid: pid, limit: limit, until: deadline, incomplete: &traversalIncomplete)
            if node.role=="AXToolbar" {queue.insert(contentsOf:descendants.map{($0,depth+1)},at:next)}
            else {queue.append(contentsOf: descendants.map { ($0, depth + 1) })}
        }
        if next < queue.count || next >= 200 || result.count >= 64 || queue.count >= 320 || DispatchTime.now() >= deadline {
            traversalIncomplete = true
        }
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() { return Self.empty(secure: true) }
        guard !isCancelled(), let latest = focusedWindow(pid: pid), CFEqual(window, latest) else {
            return Self.empty()
        }
        let focusFrame = focus?.frame.flatMap { visible.contains($0) ? $0 : nil }
        let focusEmpty: Bool? = {
            guard let focusElem, let focus, (TurboPrivacyPolicy.isRuntimeUnrestricted || !focus.secure), Self.isInputRole(focus.role) else { return nil }
            var raw: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusElem, kAXNumberOfCharactersAttribute as CFString, &raw) == .success,
               let count = (raw as? NSNumber)?.intValue {
                return count == 0
            }
            // Never copy kAXValueAttribute on AXTextArea (Terminal/iTerm2/large editors may hold huge scrollbacks)
            // or AXSecureTextField (never pull password values into process memory).
            guard focus.role != "AXTextArea", focus.role != kAXSecureTextFieldSubrole else { return nil }
            // Chromium/Electron/WebKit single-line inputs often omit AXNumberOfCharacters; check emptiness only on stack without retaining text.
            var val: CFTypeRef?
            if AXUIElementCopyAttributeValue(focusElem, kAXValueAttribute as CFString, &val) == .success,
               let text = val as? String {
                return text.isEmpty
            }
            return nil
        }()
        let focusEditable: Bool? = {
            guard let focusElem, let focus, (TurboPrivacyPolicy.isRuntimeUnrestricted || !focus.secure) else { return nil }
            // Container / ambiguous roles cannot be judged non-editable from kAXValueAttribute alone;
            // return nil (not false) so R2/R3 container clicks and contenteditable editors stay eligible.
            let containerRoles: Set<String> = [
                "AXWebArea", "AXWindow", "AXGroup", "AXUnknown", "AXApplication"
            ]
            if containerRoles.contains(focus.role) { return nil }
            // Only query kAXValueAttribute settability on text-capable roles & AXCell.
            // Never query non-text AppKit controls (AXCheckBox, AXSwitch, AXRadioButton, AXSlider,
            // AXButton, AXDisclosureTriangle, AXScrollBar) whose boolean/numeric AXValue is also settable.
            let isSecureField = TurboPrivacyPolicy.isRuntimeUnrestricted
                && (focus.role == kAXSecureTextFieldSubrole || focus.subrole == kAXSecureTextFieldSubrole)
            let textOrCellRoles: Set<String> = [
                "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox",
                "AXDateField", "AXTimeField", "AXCell"
            ]
            guard textOrCellRoles.contains(focus.role) || isSecureField else { return false }
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(focusElem, kAXValueAttribute as CFString, &settable) == .success else {
                return nil
            }
            if isSecureField && !settable.boolValue {
                return nil
            }
            return settable.boolValue
        }()
        var focusedEditableAncestor = false
        if let focusElem, let focus, (TurboPrivacyPolicy.isRuntimeUnrestricted || !focus.secure), focusEditable != true {
            let allowEditableAncestorQuery: Bool
            if focus.role == "AXTextField" && focusEditable == false {
                // Explicitly read-only AXTextField: never promote via AXEditableAncestor.
                allowEditableAncestorQuery = false
            } else {
                allowEditableAncestorQuery = unwrappedInsideWebContainer ||
                    ["AXTextArea", "AXGroup", "AXWebArea"].contains(focus.role)
            }
            if allowEditableAncestorQuery {
                var editableAnc: CFTypeRef?
                if AXUIElementCopyAttributeValue(focusElem, "AXEditableAncestor" as CFString, &editableAnc) == .success,
                   let editableAnc, CFGetTypeID(editableAnc) == AXUIElementGetTypeID() {
                    let ancElem = editableAnc as! AXUIElement
                    if let ancNode = readNode(ancElem) {
                        if TurboPrivacyPolicy.isPrivacyEnforced, ancNode.secure { return Self.empty(secure: true) }
                        var ancOwner: pid_t = 0
                        if AXUIElementGetPid(ancElem, &ancOwner) == .success, ancOwner == pid, !ancNode.hidden {
                            focusedEditableAncestor = true
                        }
                    }
                }
            }
        }
        let windowControlCount = result.filter(\.windowControl).count
        let nonWindowControlCount = result.reduce(0) { $0 + ($1.windowControl ? 0 : 1) }
        let modalSignature = hasModalOrSheet ? modalHasher.finalize() : 0
        return AXContext(windowTitle: root.label, windowFrame: windowFrame, items: result,
                         focusedRole: focus?.role ?? "", secure: false, focusedFrame: focusFrame,
                         scrollAreas: scrollAreas, focusedIsEmpty: focusEmpty, focusedIsEditable: focusEditable,
                         textRegions: textRegions, readouts: readouts,
                         axReadable: true, axTraversalComplete: !traversalIncomplete,
                         axFocusQueryClean: axFocusQueryClean, hasNonShellAXNode: hasNonShellAXNode,
                         focusedEditableAncestor: focusedEditableAncestor,
                         windowControlCount: windowControlCount,
                         hasModalOrSheet: hasModalOrSheet,
                         modalSignature: modalSignature,
                         nonWindowControlCount: nonWindowControlCount,
                         focusedIsSecureTextField: focus?.isSecureTextField ?? false,
                         focusedLabel: focusedLabel,
                         focusedSubrole: focusedSubrole,
                         focusedIdentifier: focusedIdentifier,
                         focusedInsideWebArea: focusedInsideWebArea,
                         focusedInToolbar: focusedInToolbar,
                         focusAncestryResolved: focusAncestryResolved,
                         webAreaFrame: webAreaFrame)
    }

    private enum AsyncHitPhase1: Sendable {
        case resolved(AXItem?)
        case needsSystemWideFallback
    }

    private struct AXElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    func hitTest(pid: pid_t, point: CGPoint, allowSystemWideFallback: Bool = true) -> AXItem? {
        hitTestImpl(pid: pid, point: point, allowSystemWideFallback: allowSystemWideFallback, isCancelled: { Task.isCancelled })
    }

    func hitTestAsync(pid: pid_t, point: CGPoint, allowSystemWideFallback: Bool = true) async -> AXItem? {
        let phase1: AsyncHitPhase1 = await Self.runOffloaded(
            on: Self.axFastProbeQueue,
            cancelledValue: { .resolved(nil) },
            work: { isCancelled in
                guard !isCancelled(), self.canRead(pid), !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      let window = self.focusedWindow(pid: pid) else {
                    return .resolved(nil)
                }
                switch self.appTopmost(at: point, pid: pid) {
                case .hit(let initial):
                    var protected = false
                    let target = self.resolveControl(
                        startingAt: initial,
                        at: point,
                        pid: pid,
                        window: window,
                        onProtected: { protected = true },
                        isCancelled: isCancelled
                    )
                    return .resolved(protected ? .protectedInput(at: point) : target?.item)
                case .terminalMiss:
                    return .resolved(nil)
                case .fallbackEligible:
                    return allowSystemWideFallback ? .needsSystemWideFallback : .resolved(nil)
                }
            }
        )
        switch phase1 {
        case .resolved(let item):
            return item
        case .needsSystemWideFallback:
            guard allowSystemWideFallback, !Task.isCancelled, !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { return nil }
            let fallbackBox: AXElementBox? = await MainActor.run {
                guard !Task.isCancelled, !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      let elem = self.querySystemWideElement(at: point, pid: pid) else {
                    return nil
                }
                return AXElementBox(element: elem)
            }
            guard let fallbackBox, !Task.isCancelled else { return nil }
            return await Self.runOffloaded(
                on: Self.axFastProbeQueue,
                cancelledValue: { nil },
                work: { isCancelled in
                    guard !isCancelled(), self.canRead(pid), !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                          let window = self.focusedWindow(pid: pid) else {
                        return nil
                    }
                    var protected = false
                    let target = self.resolveControl(
                        startingAt: fallbackBox.element,
                        at: point,
                        pid: pid,
                        window: window,
                        onProtected: { protected = true },
                        isCancelled: isCancelled
                    )
                    return protected ? .protectedInput(at: point) : target?.item
                }
            )
        }
    }

    private func hitTestImpl(
        pid: pid_t,
        point: CGPoint,
        allowSystemWideFallback: Bool,
        isCancelled: () -> Bool
    ) -> AXItem? {
        guard !isCancelled(), canRead(pid), !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              let window = focusedWindow(pid: pid) else { return nil }
        var protected = false
        let target = control(
            at: point,
            pid: pid,
            window: window,
            allowSystemWideFallback: allowSystemWideFallback,
            onProtected: { protected = true },
            isCancelled: isCancelled
        )
        return protected ? .protectedInput(at:point) : target?.item
    }

    private static let disabledActionableRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXLink", "AXTab"
    ]

    /// Lightweight read-only disabled-control probe at `point`.
    /// Never reads `AXValue` or sensitive content, and never mutates `AXContext.items`.
    /// Returns `true` ONLY when an actionable UI control explicitly reports `kAXEnabledAttribute == false`.
    func isDisabledControl(pid: pid_t, at point: CGPoint) -> Bool {
        isDisabledControlImpl(pid: pid, at: point, isCancelled: { Task.isCancelled })
    }

    func isDisabledControlAsync(pid: pid_t, at point: CGPoint) async -> Bool {
        await Self.runOffloaded(
            on: Self.axFastProbeQueue,
            cancelledValue: { false },
            work: { isCancelled in
                self.isDisabledControlImpl(pid: pid, at: point, isCancelled: isCancelled)
            }
        )
    }

    private func isDisabledControlImpl(pid: pid_t, at point: CGPoint, isCancelled: () -> Bool) -> Bool {
        guard !isCancelled(), canRead(pid), !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              pid != getpid(),
              point.x.isFinite, point.y.isFinite,
              let window = focusedWindow(pid: pid),
              var current = topmost(at: point, pid: pid, allowSystemWideFallback: false) else { return false }
        let deadline = DispatchTime.now() + .milliseconds(35)
        for _ in 0..<4 {
            guard DispatchTime.now() < deadline, !isCancelled(), !CFEqual(current, window) else { return false }
            guard let v = attributes(current, [
                kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute, kAXHiddenAttribute, "AXProtectedContent"
            ]), let role = v[0] as? String else { return false }
            let subrole = v[1] as? String ?? ""
            if v[3] as? Bool == true ||
                (TurboPrivacyPolicy.isPrivacyEnforced && (
                    role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole ||
                    v[4] as? Bool == true
                )) {
                return false
            }
            if Self.disabledActionableRoles.contains(role) {
                var owner: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, kAXWindowAttribute as CFString, &owner) == .success,
                   let owner, !CFEqual(owner, window) {
                    return false
                }
                return (v[2] as? Bool) == false
            }
            guard let ancestor = parent(of: current, pid: pid) else { break }
            current = ancestor
        }
        return false
    }

    private struct FocusInfoResult: Sendable {
        let role: String
        let frame: CGRect?
        let secure: Bool
        let title: String?
        let readable: Bool

        var tuple: (role: String, frame: CGRect?, secure: Bool, title: String?, readable: Bool) {
            (role, frame, secure, title, readable)
        }

        static func cancelled() -> FocusInfoResult {
            let s = TurboPrivacyPolicy.isLiveSecureInputBlocked()
            return FocusInfoResult(
                role: s ? "AXSecureTextField" : "",
                frame: nil,
                secure: s,
                title: nil,
                readable: s
            )
        }
    }

    func focusInfo(pid: pid_t) -> (role: String, frame: CGRect?, secure: Bool, title: String?, readable: Bool) {
        focusInfoImpl(pid: pid, isCancelled: { false }).tuple
    }

    func focusInfoAsync(pid: pid_t) async -> (role: String, frame: CGRect?, secure: Bool, title: String?, readable: Bool) {
        await Self.runOffloaded(
            on: Self.axFastProbeQueue,
            cancelledValue: { FocusInfoResult.cancelled() },
            work: { isCancelled in
                self.focusInfoImpl(pid: pid, isCancelled: isCancelled)
            }
        ).tuple
    }

    private func focusInfoImpl(pid: pid_t, isCancelled: () -> Bool) -> FocusInfoResult {
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() {
            return FocusInfoResult(role: "AXSecureTextField", frame: nil, secure: true, title: nil, readable: true)
        }
        guard !isCancelled() else { return FocusInfoResult.cancelled() }
        guard canRead(pid) else {
            return FocusInfoResult(role: "", frame: nil, secure: false, title: nil, readable: false)
        }
        let app = AXUIElementCreateApplication(pid)
        guard let state = attributes(app, [kAXFrontmostAttribute, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]),
              state[0] as? Bool == true else {
            return FocusInfoResult(role: "", frame: nil, secure: false, title: nil, readable: false)
        }
        guard !isCancelled() else { return FocusInfoResult.cancelled() }
        let focus = element(state[2], pid: pid).flatMap(readNode)
        guard !isCancelled() else { return FocusInfoResult.cancelled() }
        let window = element(state[1], pid: pid).flatMap(readNode)
        let secure = TurboPrivacyPolicy.isPrivacyEnforced && (
            (focus?.secure == true) || (window?.secure == true) || TurboPrivacyPolicy.isLiveSecureInputBlocked()
        )
        return FocusInfoResult(role: focus?.role ?? "", frame: focus?.frame, secure: secure, title: window?.label, readable: window != nil)
    }

    enum FocusProtection: Sendable { case clear, protected, unavailable }

    func focusProtectionAsync(pid: pid_t) async -> FocusProtection {
        await Self.runOffloaded(
            on: Self.axFastProbeQueue,
            cancelledValue: { .protected },
            work: { isCancelled in
                self.focusProtectionImpl(pid: pid, isCancelled: isCancelled)
            }
        )
    }
    func secureInput(pid: pid_t) -> Bool {focusProtection(pid:pid) != .clear}
    private func systemWideFocusProtection(
        allowNoValue: Bool,
        isCancelled: () -> Bool = { false }
    ) -> FocusProtection {
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() { return .protected }
        guard !isCancelled() else { return .protected }
        guard AXIsProcessTrusted() else { return .unavailable }
        let sys = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &value)
        if allowNoValue && (status == .noValue || status == .attributeUnsupported || status == .notImplemented) {
            return TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .protected : .clear
        }
        if status == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() {
            guard !isCancelled() else { return .protected }
            let elem = value as! AXUIElement
            if let node = readNode(elem) {
                return (node.secure || TurboPrivacyPolicy.isLiveSecureInputBlocked()) ? .protected : .clear
            }
            return TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .protected : .clear
        }
        return .unavailable
    }
    func focusProtection(pid:pid_t) -> FocusProtection {
        focusProtectionImpl(pid: pid, isCancelled: { false })
    }
    private func focusProtectionImpl(pid: pid_t, isCancelled: () -> Bool) -> FocusProtection {
        guard !isCancelled() else { return .protected }
        if TurboPrivacyPolicy.isRuntimeUnrestricted {
            return (pid == 0 ? AXIsProcessTrusted() : canRead(pid)) ? .clear : .unavailable
        }
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() {return .protected}
        if pid == 0 { return systemWideFocusProtection(allowNoValue: true, isCancelled: isCancelled) }
        guard canRead(pid) else {return .unavailable}
        let app = AXUIElementCreateApplication(pid)
        var value: CFTypeRef?
        var status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
        if status == .cannotComplete {
            guard !isCancelled() else { return .protected }
            // Busy Electron / WebKit renderers (e.g. video players) may exceed the 55ms global timeout.
            AXUIElementSetMessagingTimeout(app, 0.16)
            status = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
            AXUIElementSetMessagingTimeout(app, 0)
        }
        if status == .noValue || status == .attributeUnsupported || status == .notImplemented {
            guard !isCancelled() else { return .protected }
            return systemWideFocusProtection(allowNoValue: true, isCancelled: isCancelled) == .protected ? .protected : .clear
        }
        // When Spotlight or a system overlay holds keyboard focus over `pid`, verify system-wide focus protection.
        guard status == .success, let value else {
            guard !isCancelled() else { return .protected }
            return systemWideFocusProtection(allowNoValue: false, isCancelled: isCancelled)
        }
        guard !isCancelled() else { return .protected }
        if let focus = element(value, pid: pid), let node = readNode(focus) {
            return node.secure || TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .protected:.clear
        }
        // Embedded Electron/WebKit child helper processes may own the focused node;
        // still inspect its role/subrole directly so password fields are always blocked.
        if CFGetTypeID(value) == AXUIElementGetTypeID() {
            guard !isCancelled() else { return .protected }
            let childFocus = value as! AXUIElement
            if let node = readNode(childFocus) {
                return node.secure || TurboPrivacyPolicy.isLiveSecureInputBlocked() ? .protected:.clear
            }
        }
        return .unavailable
    }

    /// After an attempted AXPress, re-observe before retrying. The app can be
    /// processing a modal action even if AX returns cannotComplete.
    enum PressResult { case accepted, notDispatched, uncertain }
    func press(pid: pid_t, item: AXItem, at point:CGPoint?=nil) -> PressResult {
        // An image link can span a clip boundary or contain other controls.
        // Resolve the exact point that the user/model selected, not a new one.
        let location=point ?? Self.center(item.frame)
        guard item.canPress, let identity = item.identity, canRead(pid),
              !secureInput(pid: pid), let window = focusedWindow(pid: pid),
              item.frame.contains(location),let target = control(at: location, pid: pid, window: window),
              target.item.canPress, target.item.identity == identity,
              item.role == target.item.role, item.label == target.item.label,
              item.frame.equalTo(target.item.frame), !Task.isCancelled,
              let latest = focusedWindow(pid: pid), CFEqual(window, latest),
              !secureInput(pid: pid), !Task.isCancelled else { return .notDispatched }
        guard LiveDispatchGate.mayCommit else { return .notDispatched }
        switch AXUIElementPerformAction(target.element, kAXPressAction as CFString) {
        case .success:return .accepted
        case .actionUnsupported,.notImplemented:return .notDispatched
        default:return .uncertain
        }
    }

    func scrollPage(pid: pid_t, at point: CGPoint, dx: Int = 0, dy: Int = 0) -> Bool {
        var desired = [String]()
        if dy < 0 {
            desired.append("AXScrollDownByPage")
        } else if dy > 0 {
            desired.append("AXScrollUpByPage")
        }
        if dx < 0 {
            desired.append("AXScrollRightByPage")
        } else if dx > 0 {
            desired.append("AXScrollLeftByPage")
        }
        guard !desired.isEmpty, canRead(pid), !secureInput(pid: pid), let window = focusedWindow(pid: pid),
              var current = topmost(at: point, pid: pid) else { return false }
        let deadline = DispatchTime.now() + .milliseconds(80)
        for _ in 0..<8 {
            guard DispatchTime.now() < deadline, !Task.isCancelled, !CFEqual(current, window),
                  let node = readNode(current), !node.hidden, (TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure) else { return false }
            var namesRef: CFArray?
            if AXUIElementCopyActionNames(current, &namesRef) == .success,
               let available = namesRef as? [String] {
                let matching = desired.filter { available.contains($0) }
                if !matching.isEmpty {
                    var anySucceeded = false
                    for action in matching {
                        guard LiveDispatchGate.mayCommit else { return anySucceeded }
                        if AXUIElementPerformAction(current, action as CFString) == .success {
                            anySucceeded = true
                        }
                    }
                    if anySucceeded { return true }
                }
            }
            guard let up = parent(of: current, pid: pid) else { break }
            current = up
        }
        return false
    }

    private func canRead(_ pid: pid_t) -> Bool {
        pid > 0 && AXIsProcessTrusted() && Self.timeout == .success && !Task.isCancelled
    }

    private func focusedWindow(pid: pid_t) -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        guard let state = attributes(app, [kAXFrontmostAttribute, kAXFocusedWindowAttribute]),
              state[0] as? Bool == true else { return nil }
        return element(state[1], pid: pid)
    }

    /// Read only geometry. Same-process hover panels often appear before the
    /// actual key window in the compositing order.
    func focusedWindowBounds(pid:pid_t) -> CGRect? {
        guard canRead(pid),let window=focusedWindow(pid:pid),
              let pair=attributes(window,[kAXPositionAttribute,kAXSizeAttribute]) else {return nil}
        return Self.frame(pair[0],pair[1])
    }

    /// Some web runtimes initially publish just the frame and traffic lights.
    /// Request the live accessibility tree from this foreground process only.
    /// Unsupported attributes are ignored by the receiving application.
    func requestControlTree(pid:pid_t) async -> Bool {
        guard canRead(pid),!TurboPrivacyPolicy.isLiveSecureInputBlocked(),focusedWindow(pid:pid) != nil else {return false}
        let app=AXUIElementCreateApplication(pid)
        var changed=false
        for name in ["AXManualAccessibility","AXEnhancedUserInterface"] {
            let attr=name as CFString
            var enabled:CFTypeRef?
            if AXUIElementCopyAttributeValue(app,attr,&enabled) == .success,enabled as? Bool == true {continue}
            guard !Task.isCancelled else {return changed}
            if AXUIElementSetAttributeValue(app,attr,kCFBooleanTrue) == .success {changed=true}
        }
        return changed
    }

    /// Request a normal close of a specific front window. Never terminate
    /// the app or answer a confirmation/save dialog on its behalf.
    func closeFrontWindow(pid:pid_t,expected:DesktopCapture.Window) async throws {
        try await LiveDispatchGate.beforeInput()
        guard canRead(pid),!secureInput(pid:pid),let window=focusedWindow(pid:pid),
              let root=readNode(window),root.role=="AXWindow",root.subrole=="AXStandardWindow",
              let rect=root.frame,rect.close(to:expected.bounds,tolerance:8),
              let raw=attributes(window,[kAXCloseButtonAttribute])?.first,
              let button=element(raw,pid:pid),let node=readNode(button),node.enabled,!node.hidden,
              let current=focusedWindow(pid:pid),CFEqual(current,window),
              DesktopCapture.window(for:pid)==expected else {throw DiveError("未找到当前窗口的关闭按钮。")}
        try Task.checkCancellation()
        try LiveDispatchGate.checkCommit()
        let status=AXUIElementPerformAction(button,kAXPressAction as CFString)
        if status != .success && status != .cannotComplete {throw DiveError("当前应用没有接受关闭窗口请求。")}
    }

    private func attributes(_ element: AXUIElement, _ names: [String]) -> [AnyObject]? {
        var out: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &out) == .success,
              let values = out as? [AnyObject], values.count == names.count else { return nil }
        return values
    }

    private func element(_ raw: AnyObject, pid: pid_t) -> AXUIElement? {
        guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
        let element = raw as! AXUIElement
        var owner: pid_t = 0
        guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { return nil }
        return element
    }

    private func children(_ parent: AXUIElement, pid: pid_t, limit: Int,
                          until deadline: DispatchTime) -> [AXUIElement] {
        var ignored = false
        return children(parent, pid: pid, limit: limit, until: deadline, incomplete: &ignored)
    }

    private func children(_ parent: AXUIElement, pid: pid_t, limit: Int,
                          until deadline: DispatchTime, incomplete: inout Bool) -> [AXUIElement] {
        guard limit > 0 else {
            incomplete = true
            return []
        }
        let fetchLimit = limit < Int.max ? limit + 1 : limit
        for key in [kAXVisibleChildrenAttribute, kAXChildrenAttribute] {
            guard DispatchTime.now() < deadline else {
                incomplete = true
                return []
            }
            var raw: CFArray?
            let status = AXUIElementCopyAttributeValues(parent, key as CFString, 0, fetchLimit, &raw)
            if status == .success, let values = raw as? [AnyObject] {
                if values.count > limit {
                    incomplete = true
                }
                let slice = values.prefix(limit)
                var found = [AXUIElement]()
                found.reserveCapacity(slice.count)
                for rawChild in slice {
                    if let owned = element(rawChild, pid: pid) {
                        found.append(owned)
                    } else if CFGetTypeID(rawChild) == AXUIElementGetTypeID() {
                        // Cross-PID child dropped (OOPIF / embedded helper process)
                        incomplete = true
                    }
                }
                if !found.isEmpty { return found }
            }
            if status == .cannotComplete || status == .apiDisabled {
                incomplete = true
                break
            }
        }
        return []
    }

    private func parent(of child: AXUIElement, pid: pid_t) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(child, kAXParentAttribute as CFString, &raw) == .success,
              let raw else { return nil }
        return element(raw, pid: pid)
    }

    /// Query the live menu tree. Read title/key metadata only, do not open
    /// menus, expand document lists, or execute menu-provided commands.
    func menuBinding(pid:pid_t,for intent:MenuIntent) async -> MenuBinding {
        guard canRead(pid),!secureInput(pid:pid),let window=focusedWindow(pid:pid),
              let bar=attributes(AXUIElementCreateApplication(pid),[kAXMenuBarAttribute])?.first,
              let root=element(bar,pid:pid) else {return .unavailable}
        let deadline=DispatchTime.now() + .milliseconds(240)
        func entries(_ obj:AXUIElement,limit:Int)->[AXUIElement] {
            guard !Task.isCancelled, DispatchTime.now()<deadline else {return []}
            var items:CFArray?
            guard AXUIElementCopyAttributeValues(obj,kAXChildrenAttribute as CFString,0,limit,&items) == .success,
                  let array=items as? [AnyObject] else {return []}
            return array.compactMap{element($0,pid:pid)}
        }
        var disabled=false
        var edits=EditingMenuScan(intent:intent)
        var candidates=entries(root,limit:18).flatMap{entries($0,limit:1)}
        var index=0
        while index<candidates.count,index<30,DispatchTime.now()<deadline,!Task.isCancelled {
            let menu=candidates[index]
            index+=1
            for item in entries(menu,limit:60) {
                guard !Task.isCancelled,DispatchTime.now()<deadline else {return .unavailable}
                guard let a=attributes(item,[kAXTitleAttribute,kAXEnabledAttribute,kAXMenuItemCmdCharAttribute,
                                                  kAXMenuItemCmdModifiersAttribute,kAXMenuItemCmdVirtualKeyAttribute]) else {
                    continue
                }
                if intent.editing {
                    if intent.findSubmenu(title:a[0] as? String,key:a[2] as? String,virtual:a[4] as? Int) {
                        if a[1] as? Bool == true {candidates += entries(item,limit:1)}
                        continue
                    }
                    edits.observe(title:a[0] as? String,enabled:a[1] as? Bool,key:a[2] as? String,
                                  modifiers:a[3] as? Int,virtual:a[4] as? Int)
                    continue
                }
                guard let name=a[0] as? String,intent.matches(title:name) else {continue}
                if a[1] as? Bool == false {disabled=true;continue}
                let virtual=SymbolicHotKeys.virtualKeys[a[4] as? Int ?? -1]
                var key=a[2] as? String ?? ""
                if key.isEmpty {key=virtual ?? ""}
                let mods=a[3] as? Int ?? 0
                if let keys=intent.binding(title:name,key:key,modifiers:mods),
                   let front=focusedWindow(pid:pid),CFEqual(front,window) {return .shortcut(keys)}
                if intent == .find && key.isEmpty {candidates += entries(item,limit:1)}
            }
        }
        if intent.editing {
            guard !Task.isCancelled,let front=focusedWindow(pid:pid),CFEqual(front,window),!secureInput(pid:pid) else {
                return .unavailable
            }
            return edits.binding
        }
        return disabled ? .disabled:.unavailable
    }

    func tabCount(_ pid:pid_t,in bounds:CGRect) async -> Int? {
        var count:Int?
        walk(pid,bounds:bounds,budget:120) { object,node,_ in
            guard node.role=="AXTabGroup" else {return false}
            var n=0
            if AXUIElementGetAttributeValueCount(object,kAXTabsAttribute as CFString,&n) == .success,n>0 {
                count=n
                return true
            }
            return false
        }
        return count
    }
    func frontTitle(_ pid:pid_t,in bounds:CGRect) async -> String? {
        guard canRead(pid),!secureInput(pid:pid),let window=focusedWindow(pid:pid),
              let node=readNode(window),let rect=node.frame,rect.close(to:bounds,tolerance:8),
              !node.label.isEmpty else {return nil}
        return node.label
    }

    private static func frontOccludingWindows(intersecting clip: CGRect? = nil) -> [(pid_t, CGRect)] {
        let selfPID = getpid()
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var windows = [(pid_t, CGRect)]()
        windows.reserveCapacity(min(list.count, 24))
        for info in list {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int32, owner != selfPID else { continue }
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            guard layer == 0,
                  (info[kCGWindowAlpha as String] as? Double ?? 1.0) > 0.05,
                  let dict = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  rect.width >= 48, rect.height >= 28 else { continue }
            if let clip, !rect.intersects(clip) { continue }
            windows.append((owner, rect))
        }
        return windows
    }

    private static func thirdPartyOccludes(
        point: CGPoint,
        expectedPID: pid_t,
        precomputedWindows: [(pid_t, CGRect)]? = nil
    ) -> Bool {
        let windows = precomputedWindows ?? frontOccludingWindows()
        for (owner, rect) in windows {
            if rect.contains(point) {
                return owner != expectedPID
            }
        }
        return false
    }

    private enum AppTopmostOutcome {
        case hit(AXUIElement)
        case terminalMiss
        case fallbackEligible
    }

    private func appTopmost(
        at point: CGPoint,
        pid: pid_t,
        precomputedWindows: [(pid_t, CGRect)]? = nil
    ) -> AppTopmostOutcome {
        let x = Float(point.x), y = Float(point.y)
        guard x.isFinite, y.isFinite else { return .terminalMiss }
        // Check third-party window occlusion directly via CGWindowList, completely ignoring our own
        // floating HUD capsule / pointer / overlay panels (`getpid()`) so `Panel.accessibilityHitTest -> nil`
        // can never return `kAXErrorNoValue` and flip `none -> AXTextField` when `hud` moves aside.
        guard !Self.thirdPartyOccludes(point: point, expectedPID: pid, precomputedWindows: precomputedWindows) else {
            return .terminalMiss
        }
        if pid != getpid() {
            var local: AXUIElement?
            let status = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid), x, y, &local)
            if status == .success {
                if let local, let resolved = element(local, pid: pid) {
                    return .hit(resolved)
                }
                return .terminalMiss
            }
            if status == .noValue {
                return .terminalMiss
            }
        }
        return .fallbackEligible
    }

    private func querySystemWideElement(at point: CGPoint, pid: pid_t) -> AXUIElement? {
        let x = Float(point.x), y = Float(point.y)
        guard x.isFinite, y.isFinite else { return nil }
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), x, y, &hit) == .success,
           let hit {
            var owner: pid_t = 0
            if AXUIElementGetPid(hit, &owner) == .success, owner == pid {
                return element(hit, pid: pid)
            }
        }
        return nil
    }

    private func topmost(
        at point: CGPoint,
        pid: pid_t,
        allowSystemWideFallback: Bool = true,
        precomputedWindows: [(pid_t, CGRect)]? = nil
    ) -> AXUIElement? {
        switch appTopmost(at: point, pid: pid, precomputedWindows: precomputedWindows) {
        case .hit(let elem):
            return elem
        case .terminalMiss:
            return nil
        case .fallbackEligible:
            guard allowSystemWideFallback else { return nil }
            if Thread.isMainThread {
                return querySystemWideElement(at: point, pid: pid)
            }
            return DispatchQueue.main.sync {
                self.querySystemWideElement(at: point, pid: pid)
            }
        }
    }

    private func isTarget(_ element: AXUIElement, hit: AXUIElement, pid: pid_t,
                          until deadline: DispatchTime) -> Bool {
        var current = hit
        for _ in 0..<5 {
            if CFEqual(element, current) { return true }
            guard DispatchTime.now() < deadline, let ancestor = parent(of: current, pid: pid) else { break }
            current = ancestor
        }
        return false
    }

    private func resolveControl(
        startingAt initial: AXUIElement,
        at point: CGPoint,
        pid: pid_t,
        window: AXUIElement,
        onProtected: (() -> Void)? = nil,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> (item: AXItem, element: AXUIElement)? {
        let deadline = DispatchTime.now() + .milliseconds(140)
        var current = initial
        for _ in 0..<5 {
            guard DispatchTime.now() < deadline, !isCancelled(),
                  !CFEqual(current, window), let node = readNode(current),
                  !node.hidden else { return nil }
            if TurboPrivacyPolicy.isPrivacyEnforced, node.secure {
                onProtected?()
                return nil
            }
            guard node.enabled else { return nil }
            if Self.isControlRole(node.role), let frame = node.frame, frame.contains(point) {
                var owner: CFTypeRef?
                if AXUIElementCopyAttributeValue(current, kAXWindowAttribute as CFString, &owner) == .success,
                   let owner, !CFEqual(owner, window) {
                    return nil
                }
                return (makeItem(id: 0, node: node, frame: frame, element: current, window: window), current)
            }
            guard let ancestor = parent(of: current, pid: pid) else { break }
            current = ancestor
        }
        return nil
    }

    private func control(
        at point: CGPoint,
        pid: pid_t,
        window: AXUIElement,
        allowSystemWideFallback: Bool = true,
        onProtected: (() -> Void)? = nil,
        isCancelled: () -> Bool = { Task.isCancelled }
    ) -> (item: AXItem, element: AXUIElement)? {
        guard let initial = topmost(at: point, pid: pid, allowSystemWideFallback: allowSystemWideFallback) else { return nil }
        return resolveControl(
            startingAt: initial,
            at: point,
            pid: pid,
            window: window,
            onProtected: onProtected,
            isCancelled: isCancelled
        )
    }

    private func makeItem(id: Int, node: Node, frame: CGRect, element: AXUIElement,
                          window: AXUIElement) -> AXItem {
        var actions: CFArray?
        let canPress = AXUIElementCopyActionNames(element, &actions) == .success &&
            (actions as? [String])?.contains(kAXPressAction) == true
        var item = AXItem(
            id: id,
            role: node.role,
            label: node.label,
            frame: frame,
            canPress: canPress,
            isSecureTextField: node.isSecureTextField
        )
        item.windowControl=["AXCloseButton","AXMinimizeButton","AXZoomButton","AXFullScreenButton"].contains(node.subrole)
        var hash = Hasher()
        hash.combine(CFHash(window))
        hash.combine(CFHash(element))
        hash.combine(node.subrole)
        hash.combine(node.identifier)
        item.identity = hash.finalize()
        return item
    }

    private func readNode(_ element: AXUIElement) -> Node? {
        // Deliberately omit AXValue, selected text, document content and URLs.
        guard let v = attributes(element, [
            kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
            kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute,
            kAXEnabledAttribute, kAXHiddenAttribute, "AXProtectedContent", kAXIdentifierAttribute
        ]), let role = v[0] as? String, role.count < 64 else { return nil }
        let subrole = v[1] as? String ?? ""
        let texts = [v[4], v[5], v[6]].compactMap { $0 as? String }.filter { !$0.isEmpty }
        let protectedContentAttr = v[9] as? Bool == true
        let rawSecureTextField = role == kAXSecureTextFieldSubrole
            || subrole == kAXSecureTextFieldSubrole
            || protectedContentAttr
        let protected = TurboPrivacyPolicy.isPrivacyEnforced && (
            rawSecureTextField || (Self.inputRoles.contains(role) && texts.contains(where: Self.sensitive))
        )
        let hasCredentialCue = !rawSecureTextField
            && !protected
            && texts.contains { raw in
                let head = String(raw.prefix(160))
                return !head.isEmpty
                    && !Self.containsFilteredPattern(head)
                    && IrreversibleActionClassifier.containsCredentialDomainCue(head)
            }
        let label = protected ? "" : (subrole=="AXSearchField" ? "搜索 "+Self.clean(texts.first ?? "") : Self.clean(texts.first ?? ""))
        return Node(role: role, subrole: subrole, frame: Self.frame(v[2], v[3]),
                    label: label, secure: protected, isSecureTextField: rawSecureTextField,
                    hidden: v[8] as? Bool == true,
                    enabled: v[7] as? Bool != false, identifier: v[10] as? String ?? "",
                    hasCredentialCue: hasCredentialCue)
    }

    private static func frame(_ pos: AnyObject, _ size: AnyObject) -> CGRect? {
        var origin = CGPoint.zero
        var dimensions = CGSize.zero
        guard CFGetTypeID(pos) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID(),
              AXValueGetValue(pos as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
        let frame = CGRect(origin: origin, size: dimensions)
        return valid(frame) ? frame : nil
    }

    private static func valid(_ frame: CGRect) -> Bool {
        frame.size.width > 0 && frame.size.height > 0 && frame.minX.isFinite &&
            frame.minY.isFinite && frame.maxX.isFinite && frame.maxY.isFinite
    }

    private static func center(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }

    private static func sensitive(_ text: String) -> Bool {
        let head = text.prefix(160).lowercased()
        return ["密码", "口令", "密钥", "验证码", "password", "passcode", "passphrase", "one-time",
                "api key", "access token", "secret key"].contains(where: { head.contains($0) })
    }

    private static func containsFilteredPattern(_ text: String) -> Bool {
        let lower = text.lowercased()
        if lower.contains("sk-") { return true }
        var tokenRun = 0
        var digitRun = 0
        var i = lower.startIndex
        while i < lower.endIndex {
            if lower[i...].hasPrefix("bearer") {
                let after = lower.index(i, offsetBy: 6)
                if after < lower.endIndex && lower[after].isWhitespace {
                    return true
                }
            }
            let ch = lower[i]
            let isTokenChar = (ch.isASCII && (ch.isLetter || ch.isNumber)) || "_./+-".contains(ch)
            tokenRun = isTokenChar ? (tokenRun + 1) : 0
            if tokenRun >= 24 { return true }
            let isDigit = ch.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
            digitRun = isDigit ? (digitRun + 1) : 0
            if digitRun >= 10 { return true }
            i = lower.index(after: i)
        }
        return false
    }

    private static func clean(_ text: String) -> String {
        let head = String(text.prefix(160))
        guard !head.isEmpty,
              (TurboPrivacyPolicy.isRuntimeUnrestricted || !sensitive(head)),
              !Self.containsFilteredPattern(head) else { return "" }
        return String(head.components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }.joined(separator: " ").prefix(52))
    }
}

// Address semantic controls through the application's own focused window.
// No other window's content, input values or network data are used to find them.
extension AXInspector {
    private struct Matched {
        let object:AXUIElement
        let window:AXUIElement
        let address:AddressedControl
    }

    private func walk(_ pid:pid_t, bounds:CGRect, budget:Int, stopWhen:(AXUIElement,Node,AXUIElement)->Bool) {
        guard canRead(pid),!TurboPrivacyPolicy.isLiveSecureInputBlocked(),let window=focusedWindow(pid:pid) else {return}
        let deadline=DispatchTime.now() + .milliseconds(budget)
        var seen=Set<AXUIElement>()
        var queue=[(window,0)]
        var i=0
        while i<queue.count, i<380, DispatchTime.now()<deadline,!Task.isCancelled {
            let (e,depth)=queue[i]
            i+=1
            guard seen.insert(e).inserted,let n=readNode(e),!n.hidden,(TurboPrivacyPolicy.isRuntimeUnrestricted || !n.secure) else {continue}
            if stopWhen(e,n,window) {return}
            if depth>14 || Self.inputRoles.contains(n.role) || queue.count>=520 {continue}
            let more=children(e,pid:pid,limit:min(46,520-queue.count),until:deadline)
            if n.role=="AXToolbar" {queue.insert(contentsOf:more.map{($0,depth+1)},at:i)}
            else {queue.append(contentsOf:more.map{($0,depth+1)})}
        }
    }
    // Resolve within the focused window only. Hover effects sometimes
    // expose the container, not its accessible control, at the center.
    private func transport(in frame:Observation)->(AXItem,AXUIElement,AXUIElement)? {
        var controls=[(AXItem,AXUIElement,AXUIElement)]()
        walk(frame.pid,bounds:frame.bounds,budget:235){e,n,w in
            guard ["AXButton","AXMenuButton"].contains(n.role),
                  let r=n.frame,frame.bounds.contains(r),r.width<=164,r.height<=92,
                  MediaIntent.neighbor(n.label) != 0 || (n.enabled && MediaIntent.action(n.label) != nil) else {return false}
            controls.append((makeItem(id:controls.count+1,node:n,frame:r,element:e,window:w),e,w))
            return false
        }
        guard let item=MediaIntent.control(in:controls.map{$0.0}),
              let result=controls.first(where:{$0.0.id==item.id}),
              let current=focusedWindow(pid:frame.pid),CFEqual(current,result.2) else {return nil}
        return result
    }
    func transportControl(in frame:Observation) async -> AXItem? {transport(in:frame)?.0}
    func pressTransport(_ expected:AXItem,in frame:Observation) throws -> PressResult {
        guard let (item,e,w)=transport(in:frame),item.corresponds(to:expected),
              let node=readNode(e),node.enabled,!node.hidden,(TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure),node.label==expected.label,
              let rect=node.frame,expected.frame.close(to:rect,tolerance:1),
              let current=focusedWindow(pid:frame.pid),CFEqual(current,w),
              !secureInput(pid:frame.pid) else {throw TargetMoved.beforeDispatch}
        try DesktopCapture.ensure(frame,point:rect.center)
        try LiveDispatchGate.checkCommit()
        switch AXUIElementPerformAction(e,kAXPressAction as CFString) {
        case .success:return .accepted
        case .actionUnsupported,.notImplemented:return .notDispatched
        default:return .uncertain
        }
    }
    private func address(_ element:AXUIElement,node:Node,window:AXUIElement,visuallySelected:Bool=false)->Matched? {
        guard let frame=node.frame, node.enabled else {return nil}
        var identity=Hasher()
        identity.combine(CFHash(window))
        identity.combine(node.role)
        identity.combine(node.subrole)
        identity.combine(node.identifier)
        return Matched(object:element,window:window,
                       address:AddressedControl(frame:frame,tag:identity.finalize(),visuallySelected:visuallySelected))
    }
    // The rendered search hint may rotate while a video plays underneath.
    // Resolve a model's point to a unique live editor in this window. Do not
    // infer editability from the image or include its text in the identity.
    private func editor(_ frame:Observation,at point:CGPoint,webPage:Bool=false) -> Matched? {
        guard (TurboPrivacyPolicy.isRuntimeUnrestricted || !frame.ax.secure),frame.bounds.contains(point) else {return nil}
        let allowWebRoles = webPage || frame.ax.focusedRole == "AXWebArea"
        // A direct hit can expose an editor nested far below the traversal
        // budget, or hit an inner placeholder AXStaticText / AXGroup inside the input box.
        if let window=focusedWindow(pid:frame.pid),
           let direct=control(at:point,pid:frame.pid,window:window) {
            var current: AXUIElement? = direct.element
            for _ in 0..<4 {
                guard let elem = current else { break }
                if let node=readNode(elem),let rect=node.frame,frame.bounds.contains(rect.center),
                   (TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure),!node.hidden,node.enabled,SearchEvidence.editorContains(point,rect:rect),
                   SearchEvidence.eligibleEditor(role:node.role,label:node.label,identifier:node.identifier,rect:rect,webPage:allowWebRoles),
                   let matched=address(elem,node:node,window:window,visuallySelected:true),
                   let active=focusedWindow(pid:frame.pid),CFEqual(active,window) {
                    return matched
                }
                current = parent(of: elem, pid: frame.pid)
            }
        }
        var candidates=[Matched]()
        walk(frame.pid,bounds:frame.bounds,budget:360) { e,node,window in
            guard let rect=node.frame,frame.bounds.contains(rect.center),node.enabled,
                  SearchEvidence.editorContains(point,rect:rect),
                  SearchEvidence.eligibleEditor(role:node.role,label:node.label,identifier:node.identifier,rect:rect,webPage:allowWebRoles),
                  let match=address(e,node:node,window:window,visuallySelected:true) else {return false}
            candidates.append(match)
            return candidates.count>1
        }
        guard candidates.count==1,let candidate=candidates.first,
              let current=focusedWindow(pid:frame.pid),CFEqual(candidate.window,current) else {return nil}
        if let hit=control(at:point,pid:frame.pid,window:current),
           !CFEqual(hit.element,candidate.object),!Self.inputRoles.contains(hit.item.role) {
            let isInnerPlaceholderOrIcon = ["AXStaticText","AXGroup","AXImage"].contains(hit.item.role) &&
                candidate.address.frame.insetBy(dx: -4, dy: -4).contains(hit.item.frame)
            if !isInnerPlaceholderOrIcon && hit.item.role != "AXWebArea" {
                return nil
            }
        }
        return candidate
    }
    func visualEditor(at point:CGPoint,frame:Observation,webPage:Bool=false) async -> AddressedControl? {
        editor(frame,at:point,webPage:webPage)?.address
    }
    /// Only retain an in-memory document fingerprint and host. The title or
    /// URL of the address bar must never be treated as a page search field.
    func browserSurface(_ frame:Observation) async -> BrowserSurface {
        let bounds=frame.effectiveWindowBounds
        var area:CGRect?
        var toolbarBottom:CGFloat?
        var addressBottom:CGFloat?
        var pageURL:URL?
        func localURL(_ element:AXUIElement,_ name:String)->URL? {
            guard let raw=attributes(element,[name])?.first else {return nil}
            if let url=raw as? URL {return url}
            if let value=raw as? String {return URL(string:value)}
            return nil
        }
        let active=focusedWindow(pid:frame.pid)
        if let active {pageURL=localURL(active,kAXDocumentAttribute)}
        walk(frame.pid,bounds:bounds,budget:150) { element,node,_ in
            guard let r=node.frame, r.intersects(bounds) else {return false}
            if node.role=="AXWebArea",r.width>=bounds.width*0.4,r.height>=bounds.height*0.35 {
                area=r.intersection(bounds)
                pageURL=localURL(element,kAXURLAttribute) ?? pageURL
                return true
            }
            if node.role=="AXToolbar",r.width>bounds.width*0.4,r.maxY<=bounds.minY+bounds.height*0.32 {
                toolbarBottom=max(r.maxY,toolbarBottom ?? r.maxY)
            }
            if Self.inputRoles.contains(node.role),BrowserSearch.addressShape(label:node.label,identifier:node.identifier,
                    rect:r,in:bounds,toolbar:false,afterShortcut:false) {
                addressBottom=max(r.maxY,addressBottom ?? r.maxY)
            }
            return false
        }
        // A deep document can sit below hundreds of tabs / toolbar elements.
        // Walk upward from a visible content hit if the breadth-first pass
        // ran out of time. Never read another window or an embedded frame URL.
        if (area==nil || pageURL==nil),let active,
           let leaf=topmost(at:bounds.center,pid:frame.pid) {
            var parent=leaf
            var outer:(CGRect,URL?)?
            let until=DispatchTime.now() + .milliseconds(110)
            for _ in 0..<42 {
                guard !Task.isCancelled,DispatchTime.now()<until else {break}
                if CFEqual(parent,active) {
                    if let outer {area=outer.0;pageURL=outer.1 ?? pageURL}
                    break
                }
                if let node=readNode(parent),node.role=="AXWebArea",!node.hidden,(TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure),
                   let rect=node.frame,rect.width>=bounds.width*0.4,rect.height>=bounds.height*0.35 {
                    outer=(rect.intersection(bounds),localURL(parent,kAXURLAttribute))
                }
                guard let up=self.parent(of:parent,pid:frame.pid) else {break}
                parent=up
            }
        }
        if addressBottom==nil {
            addressBottom=frame.ax.items.filter {Self.inputRoles.contains($0.role) &&
                BrowserSearch.addressShape(label:$0.label,identifier:"",rect:$0.frame,in:bounds,toolbar:false,afterShortcut:false)
            }.map{$0.frame.maxY}.max()
        }
        let top=max(area?.minY ?? toolbarBottom ?? addressBottom ?? bounds.maxY,addressBottom ?? bounds.minY)
        let content=(area ?? bounds).intersection(CGRect(x:bounds.minX,y:top,width:bounds.width,height:max(0,bounds.maxY-top)))
        let scheme=pageURL?.scheme?.lowercased()
        let isSite=scheme=="http" || scheme=="https" || scheme=="file"
        let blank=(!isSite && BrowserSearch.blankTitle(frame.ax.windowTitle)) || pageURL?.absoluteString=="about:blank"
        let title=active.flatMap {readNode($0)?.label}
        return BrowserSurface(content:content,host:isSite ? pageURL?.host:nil,
                document:isSite ? pageURL?.absoluteString.hashValue:nil,blank:blank,window:frame.windowID,
                resource:isSite ? BrowserSurface.resourceKey(pageURL):nil,
                title:title.flatMap{$0.isEmpty ? nil:$0.hashValue})
    }
    private func searchBox(_ pid:pid_t,bounds:CGRect,inside page:CGRect?=nil) -> Matched? {
        var strong=[Matched]()
        var alternatives=[Matched]()
        var editors=[Matched]()
        var buttons=[CGRect]()
        walk(pid,bounds:bounds,budget:270) { e,node,window in
            guard let rect=node.frame,bounds.contains(rect.center),node.enabled else {return false}
            if let page {
                guard page.contains(rect.center),!BrowserSearch.addressShape(label:node.label,identifier:node.identifier,
                      rect:rect,in:bounds,toolbar:false,afterShortcut:false) else {return false}
                if Self.inputRoles.contains(node.role),!SearchEvidence.eligibleEditor(role:node.role,label:node.label,identifier:node.identifier,rect:rect,webPage:true) {return false}
            }
            if node.role=="AXButton",SearchEvidence.matchesPrompt(node.label) {
                buttons.append(rect)
                return false
            }
            let allowedRoles = page != nil
                ? ["AXTextField","AXComboBox","AXSearchField","AXTextArea"]
                : ["AXTextField","AXComboBox","AXSearchField"]
            guard allowedRoles.contains(node.role),
                  (node.role != "AXTextArea" || rect.height <= 120),
                  !node.identifier.lowercased().contains("filter") else {return false}
            let field=address(e,node:node,window:window)
            let ident=node.identifier.lowercased()
            let dom=attributes(e,["AXDOMIdentifier","AXDOMClassList"]) ?? []
            let hints=dom.flatMap { value -> [String] in
                if let words=value as? [String] {return words}
                return (value as? String).map{[$0]} ?? []
            }
            if node.subrole=="AXSearchField" || node.role=="AXSearchField" ||
                SearchEvidence.searchIdentifier(ident) || ident.contains("searchfield") ||
                hints.contains(where:SearchEvidence.searchIdentifier) {
                if let field {strong.append(field)}
                return false
            }
            let excludedHints = page != nil
                ? ["地址栏","address","password","密码","url"]
                : ["message","chat","地址","消息","发送","address","password","url"]
            if let field,["搜索","查找","search","find","搜尋","尋找"].contains(where:node.label.lowercased().hasPrefix) {
                alternatives.append(field)
            } else if let field,!excludedHints.contains(where:(node.label.lowercased()+" "+ident).contains) {
                editors.append(field)
            }
            return false
        }
        var matches=strong.isEmpty ? alternatives:strong
        if matches.isEmpty && buttons.count==1 {
            matches=editors.filter{SearchEvidence.adjacent($0.address.frame,button:buttons[0])}
        }
        if matches.count==1 {return matches[0]}
        return matches.first{isFocused($0.object,pid:pid)}
    }

    /// Require a visible result description outside editable controls. Never
    /// return the text itself, even for a local-only search.
    func explicitResult(_ frame:Observation,query:String) async -> Bool {
        if SearchEvidence.explicitResult(frame.ax.windowTitle,query:query) {return true}
        if SearchEvidence.isResultReport(frame.ax.windowTitle),
           SearchEvidence.confirmedRows(frame.ax.items,query:query) {return true}
        var found=false
        walk(frame.pid,bounds:frame.bounds,budget:130) { e,node,_ in
            guard ["AXHeading","AXStaticText","AXGroup"].contains(node.role),
                  let rect=node.frame,frame.bounds.contains(rect.center) else {return false}
            if SearchEvidence.explicitResult(node.label,query:query) {found=true;return true}
            guard node.role=="AXStaticText",rect.height<=125,
                  let text=attributes(e,[kAXValueAttribute])?.first as? String,text.count<=180 else {return false}
            found=SearchEvidence.explicitResult(text,query:query)
            return found
        }
        return found
    }

    // On a start page "Search" can be a navigation row, not a text field.
    // Read only exact navigation labels. Never collect row contents as input.
    private func namesSearch(_ e:AXUIElement,node:Node,pid:pid_t)->Bool {
        func isName(_ text:String)->Bool {
            ["搜索","查找","搜尋","search","find"].contains(text.trimmed.lowercased())
        }
        if isName(node.label) {return true}
        guard node.role=="AXRow" || node.role=="AXCell" else {return false}
        let deadline=DispatchTime.now() + .milliseconds(22)
        func check(_ object:AXUIElement,_ depth:Int)->Bool {
            guard depth<=3,DispatchTime.now()<deadline,let n=readNode(object),(TurboPrivacyPolicy.isRuntimeUnrestricted || !n.secure),!n.hidden,
                  ["AXRow","AXCell","AXStaticText","AXGroup","AXImage","AXButton"].contains(n.role) else {return false}
            if isName(n.label) {return true}
            if ["AXStaticText","AXCell","AXRow"].contains(n.role),
               let value=attributes(object,[kAXValueAttribute])?.first as? String,isName(value) {return true}
            if depth==3 || n.role=="AXStaticText" || n.role=="AXImage" {return false}
            return children(object,pid:pid,limit:5,until:deadline).contains{check($0,depth+1)}
        }
        return check(e,0)
    }
    private func navigation(_ frame:Observation)->Matched? {
        var entry:Matched?
        walk(frame.pid,bounds:frame.bounds,budget:245) { e,n,window in
            guard ["AXRow","AXTab","AXRadioButton","AXButton"].contains(n.role),n.enabled,
                  let rect=n.frame,frame.bounds.contains(rect.center),rect.height<=90,
                  let owner=parent(of:e,pid:frame.pid),let p=readNode(owner) else {return false}
            let navRow=n.role=="AXRow" && ["AXOutline","AXList","AXTable"].contains(p.role)
            let navButton=["AXTab","AXRadioButton"].contains(n.role) || (n.role=="AXButton" && p.role=="AXToolbar")
            guard navRow || navButton,namesSearch(e,node:n,pid:frame.pid) else {return false}
            if let selected=attributes(e,[kAXSelectedAttribute])?.first as? Bool,selected {return false}
            entry=address(e,node:n,window:window)
            return entry != nil
        }
        return entry
    }
    func searchEntry(_ frame:Observation) async -> AddressedControl? {
        navigation(frame)?.address
    }
    func revealSearch(_ entry:AddressedControl,frame:Observation) async throws -> String? {
        try await LiveDispatchGate.beforeInput(frame)
        guard let match=navigation(frame),match.address==entry,!secureInput(pid:frame.pid),
              let window=focusedWindow(pid:frame.pid),CFEqual(window,match.window),
              let node=readNode(match.object) else {return nil}
        try DesktopCapture.ensure(frame)
        if node.role=="AXRow" {
            var settable:DarwinBoolean=false
            if AXUIElementIsAttributeSettable(match.object,kAXSelectedAttribute as CFString,&settable) == .success,settable.boolValue {
                try LiveDispatchGate.checkCommit()
                let status=AXUIElementSetAttributeValue(match.object,kAXSelectedAttribute as CFString,kCFBooleanTrue)
                if status == .success || status == .cannotComplete {return "AXSelected"}
            }
            if let list=parent(of:match.object,pid:frame.pid),
               AXUIElementIsAttributeSettable(list,kAXSelectedRowsAttribute as CFString,&settable) == .success,settable.boolValue {
                try DesktopCapture.ensure(frame)
                try LiveDispatchGate.checkCommit()
                let status=AXUIElementSetAttributeValue(list,kAXSelectedRowsAttribute as CFString,[match.object] as CFArray)
                if status == .success || status == .cannotComplete {return "AXSelectedRows"}
            }
        }
        try DesktopCapture.ensure(frame)
        try LiveDispatchGate.checkCommit()
        let status=AXUIElementPerformAction(match.object,kAXPressAction as CFString)
        return status == .success || status == .cannotComplete ? "AXPress":nil
    }

    func locateSearch(_ frame:Observation,inside page:CGRect?=nil) async -> AddressedControl? {
        var selected=searchBox(frame.pid,bounds:frame.effectiveWindowBounds,inside:page)?.address
        selected?.pageBounds=page
        return selected
    }
    private func focus(_ element:AXUIElement,pid:pid_t,window:AXUIElement) -> Bool {
        guard !Task.isCancelled,let front=focusedWindow(pid:pid),CFEqual(front,window),
              !secureInput(pid:pid) else {return false}
        if isFocused(element,pid:pid) {return true}
        guard LiveDispatchGate.mayCommit else { return false }
        return AXUIElementSetAttributeValue(element,kAXFocusedAttribute as CFString,kCFBooleanTrue) == .success
    }
    /// Chromium and Electron often report `AXWebArea` for the application-level
    /// `kAXFocusedUIElementAttribute` while the actual focused `<input>` lives
    /// nested under `AXWebArea`/`AXGroup`/`AXScrollArea`'s `kAXFocusedUIElementAttribute`.
    private func resolveFocusedChild(from rootFocus: AXUIElement, pid: pid_t) -> AXUIElement {
        let containerRoles: Set<String> = ["AXWebArea", "AXGroup", "AXScrollArea"]
        var current = rootFocus
        var seen = Set<AXUIElement>()
        seen.insert(current)
        for _ in 0..<4 {
            guard let role = attributes(current, [kAXRoleAttribute])?.first as? String,
                  containerRoles.contains(role) else { break }
            var inner: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXFocusedUIElementAttribute as CFString, &inner) == .success,
                  let inner, let child = element(inner, pid: pid),
                  seen.insert(child).inserted else { break }
            current = child
        }
        return current
    }

    private func isFocused(_ field:AXUIElement,pid:pid_t) -> Bool {
        var value:CFTypeRef?
        let app=AXUIElementCreateApplication(pid)
        let status=AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&value)
        if status == .success,let value,let appFocus=element(value,pid:pid) {
            if CFEqual(field,appFocus) {return true}
            let leaf=resolveFocusedChild(from:appFocus,pid:pid)
            if CFEqual(field,leaf) {return true}
            if let role=attributes(appFocus,[kAXRoleAttribute])?.first as? String,
               ["AXWebArea","AXGroup","AXScrollArea"].contains(role),
               attributes(field,[kAXFocusedAttribute])?.first as? Bool == true {
                return true
            }
            return false
        }
        // Some web bridges omit the application-level focused child, but
        // still expose AXFocused on the actual field. Do not override a
        // conflicting focused child or an IPC error.
        guard status == .noValue || status == .attributeUnsupported || status == .notImplemented else {return false}
        return attributes(field,[kAXFocusedAttribute])?.first as? Bool == true
    }
    private func sameSearch(_ address:AddressedControl,frame:Observation) throws -> Matched {
        try Task.checkCancellation()
        try DesktopCapture.ensure(frame)
        if let field=boundEditor(address,frame:frame) {return field}
        let inWeb = address.pageBounds != nil
        let winBounds = frame.effectiveWindowBounds
        let resolved=address.visuallySelected ? editor(frame,at:address.frame.center,webPage:inWeb):searchBox(frame.pid,bounds:winBounds,inside:address.pageBounds)
        guard let target=resolved,address.pageBounds?.contains(target.address.frame.center) != false,
              address.sameEditor(target.address) || (address.overlapsEditor(target.address) && isFocused(target.object,pid:frame.pid)),
              !secureInput(pid:frame.pid),!Task.isCancelled else {throw DiveError("搜索框已变化，未修改内容。")}
        return target
    }
    func focusSearch(_ address:AddressedControl,frame:Observation) async throws {
        try await LiveDispatchGate.beforeInput(frame)
        let match=try sameSearch(address,frame:frame)
        _=focus(match.object,pid:frame.pid,window:match.window)
    }
    func editorPoint(_ address:AddressedControl,frame:Observation) async throws -> CGPoint {
        let match=try sameSearch(address,frame:frame)
        let point=match.address.frame.center
        if let hit=control(at:point,pid:frame.pid,window:match.window) {
            guard Self.inputRoles.contains(hit.item.role),
                  match.address.overlapsEditor(.init(frame:hit.item.frame,tag:0)) else {throw TargetMoved.beforeDispatch}
        }
        try DesktopCapture.ensure(frame,point:point)
        return point
    }
    /// Compare the one requested query locally. Never return the previous input
    /// to the model, the history database or the diagnostic log.
    private func fieldValue(_ field:AXUIElement) -> String? {
        var value:CFTypeRef?
        if AXUIElementCopyAttributeValue(field,kAXValueAttribute as CFString,&value) == .success {
            if let string=value as? String {return string}
            if let rich=value as? NSAttributedString {return rich.string}
        }
        return attributes(field,[kAXValueAttribute])?.first as? String
    }
    private func hasQuery(_ field:AXUIElement,_ query:String) -> Bool {
        guard let value=fieldValue(field) else {return false}
        return SearchEvidence.queryMatches(value,query)
    }
    func fillSearch(_ address:AddressedControl,frame:Observation,query:String) async throws {
        try await LiveDispatchGate.beforeInput(frame)
        let match=try sameSearch(address,frame:frame)
        guard isFocused(match.object,pid:frame.pid) else {throw DiveError("没有定位到可编辑的搜索框。")}
        if hasQuery(match.object,query) {return}
        try DesktopCapture.ensure(frame)
        try LiveDispatchGate.checkCommit()
        guard AXUIElementSetAttributeValue(match.object,kAXValueAttribute as CFString,query as CFString) == .success
        else {throw DiveError("目标应用不接受直接写入搜索词。")}
    }
    func searchMatches(_ address:AddressedControl,frame:Observation,query:String,needFocus:Bool) async -> Bool {
        guard let match=try? sameSearch(address,frame:frame) else {return false}
        return (!needFocus || isFocused(match.object,pid:frame.pid)) && hasQuery(match.object,query)
    }
    func searchFocused(_ address:AddressedControl,frame:Observation) async -> Bool {
        guard let match=try? sameSearch(address,frame:frame) else {return false}
        return isFocused(match.object,pid:frame.pid)
    }
    /// Returns true when the search input lives inside a web-rendered container (`AXWebArea`),
    /// where setting `kAXFocusedAttribute` alone may not trigger DOM click/focus/keydown listeners.
    func isWebRenderedEditor(_ address:AddressedControl,frame:Observation) async -> Bool {
        if frame.ax.focusedRole == "AXWebArea" {return true}
        guard let match=try? sameSearch(address,frame:frame) else {return false}
        var current=match.object
        for _ in 0..<8 {
            guard let ancestor=parent(of:current,pid:frame.pid) else {break}
            if let role=attributes(ancestor,[kAXRoleAttribute])?.first as? String,role=="AXWebArea" {
                return true
            }
            current=ancestor
        }
        return false
    }
    /// Locates an explicit adjacent search submit button (e.g. "搜索" / "搜全网" / "Search") paired with `address`.
    func adjacentSearchSubmitButton(for address:AddressedControl,in frame:Observation) -> CGPoint? {
        let submitLabels=["搜全网","搜索","搜一搜","搜一下","查找","检索","search","find","go"]
        for item in frame.ax.items where !item.windowControl && ["AXButton","AXLink"].contains(item.role) {
            let clean=item.label.trimmed.lowercased()
            let matchesLabel=SearchEvidence.matchesPrompt(clean) || submitLabels.contains(clean)
            guard matchesLabel,SearchEvidence.adjacent(address.frame,button:item.frame) else {continue}
            if let page=address.pageBounds,!page.contains(item.frame.center) {continue}
            return item.frame.center
        }
        return nil
    }
    /// Read back the focused field locally. Its identifier and width may
    /// change on every keystroke, so bind by window and overlapping position.
    private func boundEditor(_ original:AddressedControl,frame:Observation) -> Matched? {
        let allowCompactTextArea = original.pageBounds != nil || original.visuallySelected
        let expectedWinBounds = frame.effectiveWindowBounds
        guard canRead(frame.pid),!secureInput(pid:frame.pid),let window=focusedWindow(pid:frame.pid),
              let winBounds=focusedWindowBounds(pid:frame.pid),winBounds.close(to:expectedWinBounds,tolerance:8),
              let raw=attributes(AXUIElementCreateApplication(frame.pid),[kAXFocusedUIElementAttribute])?.first,
              let rootFocus=element(raw,pid:frame.pid) else {return nil}
        let field=resolveFocusedChild(from:rootFocus,pid:frame.pid)
        guard let node=readNode(field),(TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure),!node.hidden,node.enabled,
              let rect=node.frame,frame.bounds.contains(rect.center),
              (["AXTextField","AXSearchField","AXComboBox"].contains(node.role) || (allowCompactTextArea && node.role=="AXTextArea" && rect.height<=120)),
              let current=address(field,node:node,window:window,visuallySelected:original.visuallySelected),
              original.overlapsEditor(current.address) || original.sameRowAfterFocus(current.address) else {return nil}
        if let page=original.pageBounds {
            guard page.contains(rect.center),!BrowserSearch.addressShape(label:node.label,identifier:node.identifier,
                      rect:rect,in:expectedWinBounds,toolbar:false,afterShortcut:false) else {return nil}
        }
        if let rawWindow=attributes(field,[kAXWindowAttribute])?.first,let owner=element(rawWindow,pid:frame.pid) {
            guard CFEqual(owner,window) else {return nil}
        }
        guard isFocused(field,pid:frame.pid),let active=focusedWindow(pid:frame.pid),CFEqual(window,active) else {return nil}
        return current
    }
    func readBack(_ address:AddressedControl,frame:Observation,query:String) async -> FieldState {
        guard let field=boundEditor(address,frame:frame),let value=fieldValue(field.object) else {return .missing}
        if SearchEvidence.queryMatches(value,query) {return .correct}
        return value.isEmpty ? .empty:.other
    }
    func validateSearch(_ address:AddressedControl,frame:Observation,query:String) async throws {
        let match=try sameSearch(address,frame:frame)
        guard isFocused(match.object,pid:frame.pid),hasQuery(match.object,query) else {
            throw DiveError("搜索词或当前焦点已变，未提交。")
        }
        try DesktopCapture.ensure(frame)
    }

    private func isReadOnlyTableLabel(_ element: AXUIElement, pid: pid_t) -> Bool {
        var writable: DarwinBoolean = false
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &writable) == .success,
           writable.boolValue {
            return false
        }
        var current = element
        for _ in 0..<5 {
            guard let ancestor = parent(of: current, pid: pid) else { break }
            if let role = attributes(ancestor, [kAXRoleAttribute])?.first as? String,
               ["AXRow", "AXCell", "AXOutline"].contains(role) {
                return true
            }
            current = ancestor
        }
        return false
    }

    func focusInput(_ item:AXItem,at point:CGPoint,pid:pid_t) -> Bool {
        guard Self.inputRoles.contains(item.role),let window=focusedWindow(pid:pid),
              let hit=control(at:point,pid:pid,window:window),item.identity==hit.item.identity,
              item.frame==hit.item.frame,
              !isReadOnlyTableLabel(hit.element,pid:pid) else {return false}
        return focus(hit.element,pid:pid,window:window)
    }

    /// Only used after the planner chose an actual single-line text field for
    /// an explicit search. Values are compared in process, never logged.
    private func focusedInput(in frame:Observation,at point:CGPoint,webPage:Bool=false) -> Matched? {
        guard !Task.isCancelled,!secureInput(pid:frame.pid),
              let window=focusedWindow(pid:frame.pid) else {return nil}
        let app=AXUIElementCreateApplication(frame.pid)
        var raw:CFTypeRef?
        let status=AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&raw)
        var candidateField:AXUIElement?
        if status == .success,let raw,let current=element(raw,pid:frame.pid) {
            let resolved=resolveFocusedChild(from:current,pid:frame.pid)
            if let n=readNode(resolved),Self.inputRoles.contains(n.role) {
                candidateField=resolved
            } else if let target=control(at:point,pid:frame.pid,window:window) {
                candidateField=target.element
            }
        } else if (status == .noValue || status == .attributeUnsupported || status == .notImplemented),
                  let target=control(at:point,pid:frame.pid,window:window) {
            candidateField=target.element
        }
        if candidateField == nil {
            walk(frame.pid, bounds: frame.effectiveWindowBounds, budget: 140) { el, node, _ in
                guard Self.inputRoles.contains(node.role), (TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure), !node.hidden, node.enabled,
                      let r = node.frame, r.insetBy(dx: -36, dy: -16).contains(point),
                      isFocused(el, pid: frame.pid) else { return false }
                candidateField = el
                return true
            }
        }
        guard let field=candidateField,
              let node=readNode(field),(TurboPrivacyPolicy.isRuntimeUnrestricted || !node.secure),!node.hidden,node.enabled,
              let r=node.frame,r.insetBy(dx:-36,dy:-16).contains(point),frame.bounds.contains(r.center),
              SearchEvidence.eligibleEditor(role:node.role,label:node.label,identifier:node.identifier,rect:r,webPage:webPage),
              isFocused(field,pid:frame.pid),let active=focusedWindow(pid:frame.pid),CFEqual(window,active) else {return nil}
        return address(field,node:node,window:window)
    }
    enum FieldState {case missing, empty, other, correct}
    /// Only for an explicit browser search in the OS-selected browser. A page
    /// field may look like an address bar. Never treat its content as browser UI.
    private func locationField(_ frame:Observation,afterShortcut:Bool) -> Matched? {
        guard canRead(frame.pid),!secureInput(pid:frame.pid),let window=focusedWindow(pid:frame.pid) else {return nil}
        let app=AXUIElementCreateApplication(frame.pid)
        var raw:CFTypeRef?
        guard AXUIElementCopyAttributeValue(app,kAXFocusedUIElementAttribute as CFString,&raw) == .success,
              let raw,let field=element(raw,pid:frame.pid),let n=readNode(field),
              !n.hidden,(TurboPrivacyPolicy.isRuntimeUnrestricted || !n.secure),n.enabled,let rect=n.frame,frame.bounds.contains(rect.center),
              ["AXTextField","AXSearchField","AXComboBox"].contains(n.role) else {return nil}
        var current=field
        var toolbar=false
        var belongs=false
        for _ in 0..<15 {
            guard let ancestor=parent(of:current,pid:frame.pid) else {break}
            if CFEqual(ancestor,window) {belongs=true;break}
            guard let role=attributes(ancestor,[kAXRoleAttribute])?.first as? String,
                  role != "AXWebArea",role != "AXSheet",role != "AXDialog" else {return nil}
            if role=="AXToolbar" {toolbar=true}
            current=ancestor
        }
        guard belongs,BrowserSearch.addressShape(label:n.label,identifier:n.identifier,rect:rect,in:frame.effectiveWindowBounds,
                        toolbar:toolbar,afterShortcut:afterShortcut),isFocused(field,pid:frame.pid) else {return nil}
        return address(field,node:n,window:window)
    }
    func locationState(_ frame:Observation,query:String,afterShortcut:Bool,
                       matching prior:AddressedControl?=nil) async -> (AddressedControl,FieldState)? {
        guard let field=locationField(frame,afterShortcut:afterShortcut) else {return nil}
        if let prior,!prior.overlapsEditor(field.address) {return nil}
        guard let value=fieldValue(field.object) else {return nil}
        return (field.address,SearchEvidence.queryMatches(value,query) ? .correct : (value.isEmpty ? .empty:.other))
    }

    /// Atomically reads value + UTF-16 selected range from a verified browser address bar.
    /// Never exports or logs raw address-bar text.
    func probeLocationAutocomplete(_ prior: AddressedControl, frame: Observation,
                                   query: String, afterShortcut: Bool) async -> SearchEvidence.AutocompleteCheck? {
        guard let field = locationField(frame, afterShortcut: afterShortcut),
              prior.overlapsEditor(field.address),
              let winBounds = focusedWindowBounds(pid: frame.pid),
              frame.effectiveWindowBounds.close(to: winBounds, tolerance: 8) else { return nil }
        guard let values = attributes(field.object, [kAXValueAttribute, kAXSelectedTextRangeAttribute]) else { return nil }
        let rawValue = values[0]
        let value: String?
        if let s = rawValue as? String {
            value = s
        } else if let rich = rawValue as? NSAttributedString {
            value = rich.string
        } else {
            value = nil
        }
        guard let value else { return nil }
        var selectedRange: CFRange?
        let rawRange = values[1]
        if CFGetTypeID(rawRange) == AXValueGetTypeID() {
            let axValue = rawRange as! AXValue
            if AXValueGetType(axValue) == .cfRange {
                var parsed = CFRange(location: 0, length: 0)
                if AXValueGetValue(axValue, .cfRange, &parsed) {
                    selectedRange = parsed
                }
            }
        }
        return SearchEvidence.inspectTrailingAutocomplete(value: value, selectedUTF16Range: selectedRange, expected: query)
    }
    // The public snapshot omits long titles and redacts identifiers. Compare
    // in process when that title was truncated, without exporting its value.
    func windowTitleMatches(_ frame:Observation,query:String) async -> Bool {
        guard canRead(frame.pid),let window=focusedWindow(pid:frame.pid),
              let bounds=focusedWindowBounds(pid:frame.pid),frame.effectiveWindowBounds.close(to:bounds,tolerance:8),
              let title=attributes(window,[kAXTitleAttribute])?.first as? String,
              let current=focusedWindow(pid:frame.pid),CFEqual(window,current) else {return false}
        return BrowserSearch.resultTitle(title,contains:query)
    }
    func fieldState(_ frame:Observation,at point:CGPoint,query:String,webPage:Bool=false) async -> FieldState {
        guard let field=focusedInput(in:frame,at:point,webPage:webPage) else {return .missing}
        guard let text=fieldValue(field.object) else {return .missing}
        return SearchEvidence.queryMatches(text,query) ? .correct : (text.isEmpty ? .empty:.other)
    }
}

struct AXDocumentOutline: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let role: String
        let text: String
        let url: String?
        let frame: CGRect?
        let depth: Int
        let headingLevel: Int?
        let inViewport: Bool
    }

    let windowTitle: String
    let pageURL: String?
    let items: [Item]
    let visitedNodes: Int
    let complete: Bool
    let secureBlocked: Bool

    static let empty = AXDocumentOutline(
        windowTitle: "",
        pageURL: nil,
        items: [],
        visitedNodes: 0,
        complete: false,
        secureBlocked: false
    )

    var formattedOutline: String {
        summaryText()
    }

    func summaryText(maxChars: Int = 2400) -> String {
        guard !secureBlocked, maxChars > 0 else { return "" }
        var lines = [String]()
        if !windowTitle.isEmpty {
            lines.append("Title: \(windowTitle)")
        }
        if let pageURL, !pageURL.isEmpty {
            lines.append("URL: \(pageURL)")
        }
        for item in items {
            let tag: String
            switch item.role {
            case "AXHeading":
                tag = item.headingLevel.map { "H\($0)" } ?? "H"
            case "AXLink":
                tag = "Link"
            default:
                tag = "Text"
            }
            if let url = item.url, !url.isEmpty, item.role == "AXLink" {
                lines.append("[\(tag)] \(item.text) (\(url))")
            } else {
                lines.append("[\(tag)] \(item.text)")
            }
        }
        let joined = lines.joined(separator: "\n")
        guard joined.count > maxChars else { return joined }
        return String(joined.prefix(max(0, maxChars - 1))) + "…"
    }
}

extension AXInspector {
    private static let outlineSkipRoles: Set<String> = [
        "AXToolbar", "AXMenuBar", "AXMenu", "AXScrollBar", "AXRuler",
        "AXImage", "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXMenuButton", "AXSlider", "AXBusyIndicator", "AXProgressIndicator",
        "AXTab", "AXStaticText"
    ]
    private static let outlineSensitiveQueryKeys: Set<String> = [
        "token", "access_token", "refresh_token", "id_token", "api_key", "apikey",
        "key", "secret", "password", "passcode", "auth", "code", "sig", "signature",
        "session", "sid", "jwt", "credential", "otp"
    ]

    private static func cleanOutlineText(_ raw: String, maxChars: Int = 180) -> String {
        guard maxChars > 0, !raw.isEmpty else { return "" }
        let preSlice = String(raw.prefix(maxChars * 4))
        let collapsed = preSlice
            .components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { return "" }
        let redactWindow = String(collapsed.prefix(maxChars + 64))
        guard TurboPrivacyPolicy.isRuntimeUnrestricted || !sensitive(redactWindow) else { return "" }
        let scrubbed = SensitivePayloadFilter.redact(redactWindow).redacted
        guard !scrubbed.isEmpty, (TurboPrivacyPolicy.isRuntimeUnrestricted || !sensitive(scrubbed)) else { return "" }
        return scrubbed.count <= maxChars ? scrubbed : String(scrubbed.prefix(maxChars))
    }

    private static func cleanOutlineURL(_ raw: AnyObject?) -> String? {
        let parsed: URL?
        if let u = raw as? URL {
            parsed = u
        } else if let s = raw as? String {
            parsed = URL(string: s.trimmed)
        } else {
            parsed = nil
        }
        guard let url = parsed, var comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = comps.scheme?.lowercased(),
              ["http", "https", "file"].contains(scheme),
              comps.user == nil, comps.password == nil else {
            return nil
        }
        if let items = comps.queryItems, !items.isEmpty {
            let filtered = items.filter { item in
                let name = item.name.lowercased()
                if outlineSensitiveQueryKeys.contains(name) ||
                    outlineSensitiveQueryKeys.contains(where: { name.contains($0) }) {
                    return false
                }
                if let val = item.value {
                    if val != val.redacted || SensitivePayloadFilter.containsSensitivePayload(val) {
                        return false
                    }
                }
                return true
            }
            comps.queryItems = filtered.isEmpty ? nil : filtered
        }
        comps.fragment = nil
        guard let result = comps.url?.absoluteString,
              !result.isEmpty,
              result == result.redacted,
              !SensitivePayloadFilter.containsSensitivePayload(result),
              (TurboPrivacyPolicy.isRuntimeUnrestricted || !sensitive(result)) else {
            return nil
        }
        return result.count <= 240 ? result : String(result.prefix(240))
    }

    private func outlineRows(of tableOrOutline: AXUIElement, pid: pid_t, until deadline: DispatchTime, incomplete: inout Bool) -> [AXUIElement] {
        guard DispatchTime.now() < deadline else {
            incomplete = true
            return []
        }
        var raw: CFArray?
        // Strictly bounded kAXRowsAttribute 0..<64; NEVER unbounded kAXChildrenAttribute on tables/outlines.
        let status = AXUIElementCopyAttributeValues(tableOrOutline, kAXRowsAttribute as CFString, 0, 65, &raw)
        guard status == .success, let values = raw as? [AnyObject] else {
            if status == .cannotComplete || status == .apiDisabled {
                incomplete = true
            }
            return []
        }
        if values.count > 64 {
            incomplete = true
        }
        var rows = [AXUIElement]()
        rows.reserveCapacity(min(64, values.count))
        for rawRow in values.prefix(64) {
            if let owned = element(rawRow, pid: pid) {
                rows.append(owned)
            } else if CFGetTypeID(rawRow) == AXUIElementGetTypeID() {
                incomplete = true
            }
        }
        return rows
    }

    private func outlineChildren(
        of parent: AXUIElement,
        role: String,
        pid: pid_t,
        limit: Int,
        until deadline: DispatchTime,
        incomplete: inout Bool
    ) -> [AXUIElement] {
        if role == "AXTable" || role == "AXOutline" {
            return outlineRows(of: parent, pid: pid, until: deadline, incomplete: &incomplete)
        }
        guard limit > 0 else {
            incomplete = true
            return []
        }
        let cappedLimit = min(limit, 64)
        let fetchLimit = cappedLimit + 1
        let keys: [String] = role == "AXWebArea"
            ? [kAXChildrenAttribute]
            : [kAXVisibleChildrenAttribute, kAXChildrenAttribute]
        for key in keys {
            guard DispatchTime.now() < deadline else {
                incomplete = true
                return []
            }
            var raw: CFArray?
            let status = AXUIElementCopyAttributeValues(parent, key as CFString, 0, fetchLimit, &raw)
            if status == .success, let values = raw as? [AnyObject] {
                if values.count > cappedLimit {
                    incomplete = true
                }
                var out = [AXUIElement]()
                out.reserveCapacity(min(cappedLimit, values.count))
                for rawChild in values.prefix(cappedLimit) {
                    if let owned = element(rawChild, pid: pid) {
                        out.append(owned)
                    } else if CFGetTypeID(rawChild) == AXUIElementGetTypeID() {
                        incomplete = true
                    }
                }
                if !out.isEmpty { return out }
            }
            if status == .cannotComplete || status == .apiDisabled {
                incomplete = true
                break
            }
        }
        return []
    }

    /// Bounded read-only structural document outline extractor for `PageReader` / `Session`.
    /// Enforces a `55ms` hard deadline, `maxNodes = 450`, `maxDepth = 24`, scoped `45ms` app
    /// messaging timeout reset to `0`, and bounded `kAXRowsAttribute` (`0..<64`) on tables/outlines.
    func readDocumentOutline(
        pid: pid_t,
        bounds: CGRect,
        maxNodes: Int = 450,
        deadlineMs: Int = 55
    ) -> AXDocumentOutline {
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() {
            return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
        }
        guard canRead(pid), Self.valid(bounds) else { return .empty }
        let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? ""
        if !bundle.isEmpty && (
            AppTarget.blocked(bundle)
            || (TurboPrivacyPolicy.isPrivacyEnforced && (
                EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle)
            ))
        ) {
            return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
        }

        let nodeBudget = min(max(1, maxNodes), 450)
        let hardDeadlineMs = min(max(1, deadlineMs), 55)
        let maxDepth = 24
        let deadline = DispatchTime.now() + .milliseconds(hardDeadlineMs)

        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.045)
        defer { AXUIElementSetMessagingTimeout(app, 0) }

        guard let state = attributes(app, [kAXFrontmostAttribute, kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute]),
              state[0] as? Bool == true else {
            return .empty
        }
        if CFGetTypeID(state[2]) == AXUIElementGetTypeID() {
            var currentFocus = state[2] as! AXUIElement
            var focusNode = readNode(currentFocus)
            if TurboPrivacyPolicy.isPrivacyEnforced, focusNode?.secure == true {
                return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
            }
            let unwrapContainers: Set<String> = ["AXWebArea", "AXGroup", "AXScrollArea"]
            var seenFocus = Set<AXUIElement>()
            seenFocus.insert(currentFocus)
            for _ in 0..<4 {
                guard let node = focusNode, unwrapContainers.contains(node.role),
                      DispatchTime.now() < deadline, !Task.isCancelled else { break }
                var inner: CFTypeRef?
                let innerStatus = AXUIElementCopyAttributeValue(currentFocus, kAXFocusedUIElementAttribute as CFString, &inner)
                guard innerStatus == .success, let inner, CFGetTypeID(inner) == AXUIElementGetTypeID() else { break }
                let childElem = inner as! AXUIElement
                guard seenFocus.insert(childElem).inserted else { break }
                let childNode = readNode(childElem)
                if TurboPrivacyPolicy.isPrivacyEnforced, childNode?.secure == true {
                    return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
                }
                var childOwner: pid_t = 0
                guard AXUIElementGetPid(childElem, &childOwner) == .success, childOwner == pid, let childNode else { break }
                currentFocus = childElem
                focusNode = childNode
            }
        }
        guard let window = element(state[1], pid: pid),
              let root = readNode(window),
              !root.hidden, (TurboPrivacyPolicy.isRuntimeUnrestricted || !root.secure),
              let windowFrame = root.frame,
              windowFrame.intersects(bounds) else {
            return .empty
        }
        let rawWindowTitle = (attributes(window, [kAXTitleAttribute])?.first as? String) ?? root.label
        if TurboPrivacyPolicy.isPrivacyEnforced && PrivacySurfacePolicy.isEphemeralOnly(
            bundle: bundle,
            windowTitle: rawWindowTitle,
            axSecure: root.secure,
            focusedRole: "",
            limitedSharing: false,
            focusProtected: false,
            checkLiveSecureInput: true
        ) {
            return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
        }

        let visible = windowFrame.intersection(bounds)
        var pageURL: String? = attributes(window, [kAXDocumentAttribute]).flatMap { Self.cleanOutlineURL($0.first) }
        var items = [AXDocumentOutline.Item]()
        var visited = Set<AXUIElement>()
        var stack: [(element: AXUIElement, depth: Int)] = [(window, 0)]
        var visitedNodes = 0
        var incomplete = false

        while let (current, depth) = stack.popLast(),
              visitedNodes < nodeBudget,
              DispatchTime.now() < deadline,
              !Task.isCancelled {
            guard visited.insert(current).inserted else { continue }
            visitedNodes += 1

            let role: String
            let subrole: String
            let hidden: Bool
            let protectedContent: Bool
            let titleText: String
            let descText: String
            let frame: CGRect?

            if depth == 0 {
                role = root.role
                subrole = root.subrole
                hidden = root.hidden
                protectedContent = TurboPrivacyPolicy.isPrivacyEnforced && root.secure
                titleText = root.label
                descText = ""
                frame = root.frame
            } else {
                guard let attrs = attributes(current, [
                    kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute,
                    "AXProtectedContent", kAXTitleAttribute, kAXDescriptionAttribute,
                    kAXPositionAttribute, kAXSizeAttribute
                ]), let parsedRole = attrs[0] as? String, parsedRole.count < 64 else {
                    incomplete = true
                    continue
                }
                role = parsedRole
                subrole = attrs[1] as? String ?? ""
                hidden = attrs[2] as? Bool == true
                protectedContent = attrs[3] as? Bool == true
                titleText = attrs[4] as? String ?? ""
                descText = attrs[5] as? String ?? ""
                frame = Self.frame(attrs[6], attrs[7])
            }

            guard !hidden else { continue }
            if TurboPrivacyPolicy.isPrivacyEnforced && (role == kAXSecureTextFieldSubrole || subrole == kAXSecureTextFieldSubrole || protectedContent) {
                continue
            }

            let inViewport = frame.map { visible.intersects($0) } ?? true

            if role == "AXWebArea" {
                if let urlRaw = attributes(current, [kAXURLAttribute])?.first,
                   let clean = Self.cleanOutlineURL(urlRaw), pageURL == nil {
                    pageURL = clean
                }
            } else if role == "AXHeading" {
                var headingLevel: Int? = nil
                var rawText = !titleText.isEmpty ? titleText : descText
                if let val = attributes(current, [kAXValueAttribute])?.first {
                    if let num = val as? NSNumber, CFGetTypeID(num as CFTypeRef) != CFBooleanGetTypeID() {
                        let lvl = num.intValue
                        if (1...6).contains(lvl) { headingLevel = lvl }
                    } else if rawText.isEmpty, let str = val as? String {
                        rawText = str
                    }
                }
                var suppressChildText = false
                if rawText.isEmpty, DispatchTime.now() < deadline {
                    let previewChildren = outlineChildren(of: current, role: role, pid: pid, limit: 4, until: deadline, incomplete: &incomplete)
                    var parts = [String]()
                    for child in previewChildren {
                        guard let cAttrs = attributes(child, [
                            kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute,
                            "AXProtectedContent", kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute
                        ]) else { continue }
                        let cRole = cAttrs[0] as? String ?? ""
                        let cSub = cAttrs[1] as? String ?? ""
                        if cAttrs[2] as? Bool == true ||
                            (TurboPrivacyPolicy.isPrivacyEnforced && (
                                cAttrs[3] as? Bool == true ||
                                cRole == kAXSecureTextFieldSubrole || cSub == kAXSecureTextFieldSubrole
                            )) {
                            continue
                        }
                        if cRole == "AXStaticText" || cRole == "AXLink" {
                            let piece = (cAttrs[6] as? String) ?? (cAttrs[4] as? String) ?? (cAttrs[5] as? String) ?? ""
                            let clean = Self.cleanOutlineText(piece, maxChars: 120)
                            if !clean.isEmpty { parts.append(clean) }
                        }
                    }
                    if !parts.isEmpty {
                        rawText = parts.joined(separator: " ")
                        suppressChildText = true
                    }
                }
                let text = Self.cleanOutlineText(rawText)
                if !text.isEmpty {
                    items.append(AXDocumentOutline.Item(
                        role: role,
                        text: text,
                        url: nil,
                        frame: frame,
                        depth: depth,
                        headingLevel: headingLevel,
                        inViewport: inViewport
                    ))
                }
                if suppressChildText { continue }
            } else if role == "AXLink" {
                let extra = attributes(current, [kAXURLAttribute, kAXValueAttribute])
                let linkURL = Self.cleanOutlineURL(extra?[0])
                var rawText = !titleText.isEmpty ? titleText : descText
                if rawText.isEmpty, let val = extra?[1] as? String {
                    rawText = val
                }
                var suppressChildText = false
                if rawText.isEmpty, DispatchTime.now() < deadline {
                    let previewChildren = outlineChildren(of: current, role: role, pid: pid, limit: 4, until: deadline, incomplete: &incomplete)
                    var parts = [String]()
                    for child in previewChildren {
                        guard let cAttrs = attributes(child, [
                            kAXRoleAttribute, kAXSubroleAttribute, kAXHiddenAttribute,
                            "AXProtectedContent", kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute
                        ]) else { continue }
                        let cRole = cAttrs[0] as? String ?? ""
                        let cSub = cAttrs[1] as? String ?? ""
                        if cAttrs[2] as? Bool == true ||
                            (TurboPrivacyPolicy.isPrivacyEnforced && (
                                cAttrs[3] as? Bool == true ||
                                cRole == kAXSecureTextFieldSubrole || cSub == kAXSecureTextFieldSubrole
                            )) {
                            continue
                        }
                        if cRole == "AXStaticText" {
                            let piece = (cAttrs[6] as? String) ?? (cAttrs[4] as? String) ?? (cAttrs[5] as? String) ?? ""
                            let clean = Self.cleanOutlineText(piece, maxChars: 120)
                            if !clean.isEmpty { parts.append(clean) }
                        }
                    }
                    if !parts.isEmpty {
                        rawText = parts.joined(separator: " ")
                        suppressChildText = true
                    }
                }
                let text = Self.cleanOutlineText(rawText)
                if !text.isEmpty || linkURL != nil {
                    items.append(AXDocumentOutline.Item(
                        role: role,
                        text: text.isEmpty ? (linkURL ?? "") : text,
                        url: linkURL,
                        frame: frame,
                        depth: depth,
                        headingLevel: nil,
                        inViewport: inViewport
                    ))
                }
                if suppressChildText { continue }
            } else if role == "AXStaticText" {
                let rawText = (attributes(current, [kAXValueAttribute])?.first as? String)
                    ?? (!titleText.isEmpty ? titleText : descText)
                let text = Self.cleanOutlineText(rawText)
                if !text.isEmpty {
                    items.append(AXDocumentOutline.Item(
                        role: role,
                        text: text,
                        url: nil,
                        frame: frame,
                        depth: depth,
                        headingLevel: nil,
                        inViewport: inViewport
                    ))
                }
                continue
            }

            if Self.inputRoles.contains(role) || Self.outlineSkipRoles.contains(role) {
                continue
            }
            if depth >= maxDepth {
                incomplete = true
                continue
            }
            let remainingBudget = nodeBudget - visitedNodes
            guard remainingBudget > 0, DispatchTime.now() < deadline else {
                incomplete = true
                continue
            }
            let descendants = outlineChildren(
                of: current,
                role: role,
                pid: pid,
                limit: remainingBudget,
                until: deadline,
                incomplete: &incomplete
            )
            // Push in reverse order so DFS pops children in natural top-to-bottom reading order.
            for child in descendants.reversed() {
                stack.append((child, depth + 1))
            }
        }

        if !stack.isEmpty || visitedNodes >= nodeBudget || DispatchTime.now() >= deadline {
            incomplete = true
        }
        if TurboPrivacyPolicy.isLiveSecureInputBlocked() {
            return AXDocumentOutline(windowTitle: "", pageURL: nil, items: [], visitedNodes: 0, complete: false, secureBlocked: true)
        }
        guard !Task.isCancelled, let latest = focusedWindow(pid: pid), CFEqual(window, latest) else {
            return .empty
        }
        let cleanTitle = Self.cleanOutlineText(root.label, maxChars: 120)
        return AXDocumentOutline(
            windowTitle: cleanTitle,
            pageURL: pageURL,
            items: items,
            visitedNodes: visitedNodes,
            complete: !incomplete && !Task.isCancelled,
            secureBlocked: false
        )
    }

    /// Unminimizes the first minimized AX window belonging to `pid` and raises it.
    /// Designed to run off `@MainActor` with a bounded per-app messaging timeout.
    func unminimizeFirstWindowIfNeeded(pid: pid_t) -> Bool {
        guard pid > 0, pid != getpid(), AXIsProcessTrusted(), !Task.isCancelled,
              let runningApp = NSRunningApplication(processIdentifier: pid),
              !runningApp.isTerminated else {
            return false
        }
        if let bundle = runningApp.bundleIdentifier, !bundle.isEmpty, AppTarget.blocked(bundle) {
            return false
        }
        _ = Self.timeout
        let deadline = DispatchTime.now() + .milliseconds(350)
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.15)
        defer { AXUIElementSetMessagingTimeout(axApp, 0) }

        var rawWindows: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows) == .success,
              let windowValues = rawWindows as? [AnyObject] else {
            return false
        }
        for rawWindow in windowValues.prefix(64) {
            if Task.isCancelled || DispatchTime.now() >= deadline { break }
            guard let window = element(rawWindow, pid: pid) else { continue }
            AXUIElementSetMessagingTimeout(window, 0.15)
            defer { AXUIElementSetMessagingTimeout(window, 0) }

            var minimizedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedRef) == .success,
                  minimizedRef as? Bool == true else {
                continue
            }
            if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success {
                _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                return true
            }
        }
        return false
    }

    /// Raises and focuses the target application via AX when cooperative activation leaves its window behind.
    /// Designed to run off `@MainActor` with a bounded per-app messaging timeout.
    func raiseAndFocusApp(pid: pid_t) -> Bool {
        guard pid > 0, pid != getpid(), AXIsProcessTrusted(), !Task.isCancelled,
              let runningApp = NSRunningApplication(processIdentifier: pid),
              !runningApp.isTerminated else {
            return false
        }
        if let bundle = runningApp.bundleIdentifier, !bundle.isEmpty, AppTarget.blocked(bundle) {
            return false
        }
        _ = Self.timeout
        let deadline = DispatchTime.now() + .milliseconds(350)
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.15)
        defer { AXUIElementSetMessagingTimeout(axApp, 0) }

        let frontmostSucceeded = AXUIElementSetAttributeValue(
            axApp,
            kAXFrontmostAttribute as CFString,
            kCFBooleanTrue
        ) == .success

        var raiseSucceeded = false
        var rawWindows: CFTypeRef?
        if DispatchTime.now() < deadline,
           AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &rawWindows) == .success,
           let windowValues = rawWindows as? [AnyObject] {
            var preferredWindow: AXUIElement?
            var fallbackWindow: AXUIElement?
            for rawWindow in windowValues.prefix(64) {
                if Task.isCancelled || DispatchTime.now() >= deadline { break }
                guard let window = element(rawWindow, pid: pid) else { continue }
                AXUIElementSetMessagingTimeout(window, 0.15)
                defer { AXUIElementSetMessagingTimeout(window, 0) }

                let isMinimized: Bool
                let subrole: String?
                if let vals = attributes(window, [kAXMinimizedAttribute, kAXSubroleAttribute]) {
                    isMinimized = vals[0] as? Bool == true
                    subrole = vals[1] as? String
                } else {
                    var minRef: CFTypeRef?
                    isMinimized = AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minRef) == .success
                        && (minRef as? Bool == true)
                    var subRef: CFTypeRef?
                    subrole = AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subRef) == .success
                        ? (subRef as? String)
                        : nil
                }
                guard !isMinimized else { continue }
                if subrole == kAXStandardWindowSubrole {
                    preferredWindow = window
                    break
                }
                if fallbackWindow == nil {
                    fallbackWindow = window
                }
            }
            if let targetWindow = preferredWindow ?? fallbackWindow,
               !Task.isCancelled,
               DispatchTime.now() < deadline {
                AXUIElementSetMessagingTimeout(targetWindow, 0.15)
                defer { AXUIElementSetMessagingTimeout(targetWindow, 0) }
                raiseSucceeded = AXUIElementPerformAction(targetWindow, kAXRaiseAction as CFString) == .success
            }
        }
        return frontmostSucceeded || raiseSucceeded
    }
}
