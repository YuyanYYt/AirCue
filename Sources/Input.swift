import AppKit
import ApplicationServices
import Carbon

struct CursorRoute {
    let start: CGPoint
    let end: CGPoint
    var length: Double { hypot(end.x - start.x, end.y - start.y) }
    var milliseconds: Int { length < 2 ? 0 : min(280, 90 + Int(sqrt(length) * 4.6)) }
    func duration(for pace: Pace) -> Int {
        pace == .fast ? max(45, Int((Double(milliseconds) * 0.52).rounded())) : milliseconds
    }

    // Only the private indicator can move while the target is being revalidated.
    // A real pointer move can change hover state and must wait for approval.
    static func canPreview(_ action: Action, review: Review, pace: Pace, privatePointer: Bool,
                           strict: Bool, practice: Bool) -> Bool {
        action.isVisualTap && review.decision == .allow && review.effectiveRisk != .high &&
            pace == .fast && privatePointer && !strict && !practice
    }
    func point(at fraction: Double) -> CGPoint {
        let t = max(0, min(fraction, 1))
        let u = t * t * (3 - 2 * t)
        return CGPoint(x: start.x + (end.x - start.x) * u, y: start.y + (end.y - start.y) * u)
    }
}

struct PacingConfig: Equatable, Sendable {
    var clickQuietPeriodMs: Int
    var keyboardQuietPeriodMs: Int
    var pointerQuietPeriodMs: Int
    var textEventMilliseconds: Double

    init(
        clickQuietPeriodMs: Int = 60,
        keyboardQuietPeriodMs: Int = 40,
        pointerQuietPeriodMs: Int = 25,
        textEventMilliseconds: Double = 0.25
    ) {
        self.clickQuietPeriodMs = max(0, min(clickQuietPeriodMs, 2000))
        self.keyboardQuietPeriodMs = max(0, min(keyboardQuietPeriodMs, 2000))
        self.pointerQuietPeriodMs = max(0, min(pointerQuietPeriodMs, 2000))
        self.textEventMilliseconds = max(0.0, min(textEventMilliseconds, 50.0))
    }
}

/// Configurable quiet periods with cancellable `ContinuousClock` sleep
/// so steering or abort interrupts cleanly.
final class ClickPacing: @unchecked Sendable {
    enum Category: Sendable { case click, keyboard, pointer }

    private let lock = NSLock()
    private var _config: PacingConfig
    private var nextAllowed: ContinuousClock.Instant?
    private var sleepTask: Task<Void, Never>?

    var config: PacingConfig {
        get { lock.withLock { _config } }
        set { lock.withLock { _config = newValue } }
    }

    init(config: PacingConfig = PacingConfig()) {
        self._config = config
    }

    func quietPeriod(for category: Category) -> Duration {
        let cfg = config
        switch category {
        case .click: return .milliseconds(cfg.clickQuietPeriodMs)
        case .keyboard: return .milliseconds(cfg.keyboardQuietPeriodMs)
        case .pointer: return .milliseconds(cfg.pointerQuietPeriodMs)
        }
    }

    func waitIfNeeded() async throws {
        try Task.checkCancellation()
        let deadline = lock.withLock { () -> ContinuousClock.Instant? in
            guard let d = nextAllowed else { return nil }
            if ContinuousClock.now >= d {
                nextAllowed = nil
                return nil
            }
            return d
        }
        guard let deadline else { return }
        let remaining = ContinuousClock.now.duration(to: deadline)
        let waiter = Task<Void, Never> {
            _ = try? await Task.sleep(for: remaining)
        }
        lock.withLock {
            sleepTask?.cancel()
            sleepTask = waiter
        }
        defer {
            lock.withLock {
                if sleepTask == waiter { sleepTask = nil }
            }
            waiter.cancel()
        }
        await withTaskCancellationHandler {
            await waiter.value
        } onCancel: {
            waiter.cancel()
        }
        try Task.checkCancellation()
        lock.withLock {
            if let d = nextAllowed, ContinuousClock.now >= d {
                nextAllowed = nil
            }
        }
    }

    func markCompleted(_ category: Category) {
        let dur = quietPeriod(for: category)
        guard dur > .zero else { return }
        let candidate = ContinuousClock.now + dur
        lock.withLock {
            if let existing = nextAllowed {
                nextAllowed = max(existing, candidate)
            } else {
                nextAllowed = candidate
            }
        }
    }

    func waitQuietPeriod(_ category: Category) async throws {
        markCompleted(category)
        try await waitIfNeeded()
    }

    func waitEffectiveQuietPeriod(_ category: Category) async throws {
        if SpeedProfile.current == .ultraFast {
            switch category {
            case .keyboard:
                let ms = min(config.keyboardQuietPeriodMs, 8)
                guard ms > 0 else { return }
                let candidate = ContinuousClock.now + .milliseconds(ms)
                lock.withLock {
                    if let existing = nextAllowed {
                        nextAllowed = max(existing, candidate)
                    } else {
                        nextAllowed = candidate
                    }
                }
                try await waitIfNeeded()
                return
            case .pointer, .click:
                return
            }
        }
        try await waitQuietPeriod(category)
    }

    /// Start both release timers at mouse-up. Keep the cursor over the target
    /// for web views to dispatch the click, even when pacing is disabled.
    func afterMouseUp(final: Bool) async throws {
        try await afterMouseUp(final: final, postUpMs: 85, interClickMs: 75, respectQuietPeriod: true)
    }

    func afterMouseUp(
        final: Bool,
        postUpMs: Int,
        interClickMs: Int,
        respectQuietPeriod: Bool
    ) async throws {
        if final {
            if respectQuietPeriod {
                markCompleted(.click)
            }
            if postUpMs > 0 {
                try await Task.sleep(for: .milliseconds(postUpMs))
            }
            if respectQuietPeriod {
                try await waitIfNeeded()
            }
        } else if interClickMs > 0 {
            // Keep inter-click spacing tight so double-/triple-clicks stay inside fast macOS thresholds.
            try await Task.sleep(for: .milliseconds(interClickMs))
        }
    }

    func cancel() {
        let pending = lock.withLock { () -> Task<Void, Never>? in
            nextAllowed = nil
            let t = sleepTask
            sleepTask = nil
            return t
        }
        pending?.cancel()
    }
}

/// Configurable inter-event text delay with `<= 20` UTF-16 chunking.
struct DesktopText: Sendable {
    let textEventMilliseconds: Double

    init(textEventMilliseconds: Double = 0.25) {
        self.textEventMilliseconds = max(0.0, min(textEventMilliseconds, 50.0))
    }

    var chunkDelay: Duration {
        let us = Int64((textEventMilliseconds * 1000.0).rounded())
        return us > 0 ? .microseconds(us) : .zero
    }

    static func chunks(_ text: String, maxScalars: Int = .max) -> [[UInt16]] {
        // Keep grapheme clusters intact when possible. Quartz accepts at most
        // 20 UTF-16 code units per event (and up to `maxScalars` Unicode scalars
        // in batched mode). Never cut a UTF-16 surrogate pair.
        var result = [[UInt16]]()
        var part = [UInt16]()
        var scalarCount = 0
        for ch in text {
            let chScalars = ch.unicodeScalars.count
            if (!part.isEmpty) && (part.count + ch.utf16.count > 20 || scalarCount + chScalars > maxScalars) {
                result.append(part)
                part = []
                scalarCount = 0
            }
            if ch.utf16.count > 20 {
                for scalar in ch.unicodeScalars {
                    if !part.isEmpty && (part.count + scalar.utf16.count > 20 || scalarCount + 1 > maxScalars) {
                        result.append(part)
                        part = []
                        scalarCount = 0
                    }
                    part += scalar.utf16
                    scalarCount += 1
                }
            } else {
                part += ch.utf16
                scalarCount += chScalars
            }
        }
        if !part.isEmpty { result.append(part) }
        return result
    }

    static func isPurePrintableASCII(_ text: String) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
    }

    func segments(for text: String) -> [[UInt16]] {
        if Self.isPurePrintableASCII(text) || text.count > 160 {
            return Self.chunks(text)
        }
        if SpeedProfile.current == .ultraFast {
            return Self.chunks(text, maxScalars: 8)
        }
        return text.flatMap { Self.chunks(String($0)) }
    }
}

struct HIDEventPayload: Equatable, Sendable {
    enum Kind: UInt32, Sendable {
        case leftMouseDown = 1
        case leftMouseUp = 2
        case rightMouseDown = 3
        case rightMouseUp = 4
        case mouseMoved = 5
        case leftMouseDragged = 6
        case rightMouseDragged = 7
        case keyDown = 10
        case keyUp = 11
        case flagsChanged = 12
        case scrollWheel = 22
        case otherMouseDown = 25
        case otherMouseUp = 26
        case otherMouseDragged = 27
    }

    let kind: Kind
    var location: CGPoint?
    var flags: UInt32 = 0
    var keyCode: UInt16 = 0
    var buttonNumber: UInt8 = 0
    var clickState: Int32 = 1
    var scrollDeltaY: Int32 = 0
    var scrollDeltaX: Int32 = 0
    var unicodeUnits: [UInt16] = []

    static func from(event: CGEvent) -> HIDEventPayload? {
        let kind: Kind
        switch event.type {
        case .leftMouseDown: kind = .leftMouseDown
        case .leftMouseUp: kind = .leftMouseUp
        case .rightMouseDown: kind = .rightMouseDown
        case .rightMouseUp: kind = .rightMouseUp
        case .mouseMoved: kind = .mouseMoved
        case .leftMouseDragged: kind = .leftMouseDragged
        case .rightMouseDragged: kind = .rightMouseDragged
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .scrollWheel: kind = .scrollWheel
        case .otherMouseDown: kind = .otherMouseDown
        case .otherMouseUp: kind = .otherMouseUp
        case .otherMouseDragged: kind = .otherMouseDragged
        default: return nil
        }
        let isMouse: Bool = {
            switch kind {
            case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                 .mouseMoved, .leftMouseDragged, .rightMouseDragged,
                 .otherMouseDown, .otherMouseUp, .otherMouseDragged, .scrollWheel:
                return true
            case .keyDown, .keyUp, .flagsChanged:
                return false
            }
        }()
        return HIDEventPayload(
            kind: kind,
            location: isMouse ? event.location : nil,
            flags: UInt32(truncatingIfNeeded: event.flags.rawValue),
            keyCode: UInt16(clamping: event.getIntegerValueField(.keyboardEventKeycode)),
            buttonNumber: UInt8(clamping: event.getIntegerValueField(.mouseEventButtonNumber)),
            clickState: Int32(clamping: event.getIntegerValueField(.mouseEventClickState)),
            scrollDeltaY: Int32(clamping: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)),
            scrollDeltaX: Int32(clamping: event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2))
        )
    }
}

/// Primary `CGEvent` poster with `IOHIDPostEvent` (`CptHIDPostEvent`) fallback
/// and an injectable `transport` closure for unit testing without hardware HID injection.
final class VirtualInput: @unchecked Sendable {
    typealias Transport = @Sendable (HIDEventPayload) -> OSStatus
    typealias CGPoster = @Sendable (CGEvent) -> Bool

    let isLiveHardware: Bool
    private let cgPoster: CGPoster
    private let transport: Transport

    init(
        cgPoster: CGPoster? = nil,
        transport: Transport? = nil
    ) {
        self.isLiveHardware = (cgPoster == nil && transport == nil)
        self.cgPoster = cgPoster ?? { event in
            event.post(tap: .cghidEventTap)
            return true
        }
        self.transport = transport ?? { payload in
            let pt = payload.location ?? .zero
            return OSStatus(CptHIDPostEvent(
                payload.kind.rawValue,
                Double(pt.x),
                Double(pt.y),
                payload.location != nil,
                payload.flags,
                payload.keyCode,
                payload.buttonNumber,
                payload.clickState,
                payload.scrollDeltaY,
                payload.scrollDeltaX
            ))
        }
    }

    static var hasAccess: Bool {
        CptHIDHasAccess()
    }

    @discardableResult
    func post(_ event: CGEvent?, payload: HIDEventPayload) throws -> Bool {
        if let event {
            event.setIntegerValueField(.eventSourceUserData, value: Int64(0x4350544400000000) | Int64(getpid()))
            if cgPoster(event) {
                return false
            }
        }
        let status = transport(payload)
        guard status == noErr else {
            throw DiveError("虚拟输入派发失败（HID \(status)）。")
        }
        return true
    }
}

/// Tracks held mouse buttons, regular keys, and modifier flags so `release` or
/// task abort/cancellation always restores balanced up events.
final class HeldInputState: @unchecked Sendable {
    private let lock = NSLock()
    private var heldKeys = [CGKeyCode]()
    private var heldModifiers = [(code: CGKeyCode, flag: CGEventFlags)]()
    private var heldButtons = [(button: CGMouseButton, location: CGPoint)]()

    var hasHeldMouseButton: Bool {
        lock.withLock { !heldButtons.isEmpty }
    }

    var primaryHeldButton: CGMouseButton? {
        lock.withLock { heldButtons.last?.button }
    }

    var primaryHeldLocation: CGPoint? {
        lock.withLock { heldButtons.last?.location }
    }

    var primaryHeldPress: (button: CGMouseButton, location: CGPoint, owner: UUID?)? {
        lock.withLock {
            guard let last = heldButtons.last else { return nil }
            return (last.button, last.location, presses[last.button.rawValue])
        }
    }

    var hasHeldInput: Bool {
        lock.withLock { !heldKeys.isEmpty || !heldModifiers.isEmpty || !heldButtons.isEmpty }
    }

    private var presses = [UInt32: UUID]()
    @discardableResult
    func recordMouseDown(_ button: CGMouseButton, at location: CGPoint) -> UUID {
        lock.withLock {
            heldButtons.removeAll { $0.button == button }
            heldButtons.append((button, location))
            let identity = UUID()
            presses[button.rawValue] = identity
            return identity
        }
    }

    func ownsPress(_ button: CGMouseButton, owner: UUID) -> Bool {
        lock.withLock { presses[button.rawValue] == owner }
    }

    func isKeyHeld(_ code: CGKeyCode) -> Bool {
        lock.withLock { heldKeys.contains(code) }
    }

    /// Interruption may have released this press and started another one.
    /// An older gesture must not release the new owner's button.
    func takePress(_ button: CGMouseButton, owner: UUID) -> Bool {
        lock.withLock {
            guard presses[button.rawValue] == owner else { return false }
            presses[button.rawValue] = nil
            heldButtons.removeAll { $0.button == button }
            return true
        }
    }

    func updateMouseLocation(_ location: CGPoint) {
        lock.withLock {
            for i in heldButtons.indices {
                heldButtons[i].location = location
            }
        }
    }

    func recordMouseUp(_ button: CGMouseButton) {
        lock.withLock {
            presses[button.rawValue] = nil
            heldButtons.removeAll { $0.button == button }
        }
    }

    func recordKeyDown(_ code: CGKeyCode) {
        lock.withLock {
            if !heldKeys.contains(code) { heldKeys.append(code) }
        }
    }

    func recordKeyUp(_ code: CGKeyCode) {
        lock.withLock {
            heldKeys.removeAll { $0 == code }
        }
    }

    func recordModifierDown(_ code: CGKeyCode, flag: CGEventFlags) {
        lock.withLock {
            heldModifiers.removeAll { $0.code == code }
            heldModifiers.append((code, flag))
        }
    }

    func recordModifierUp(_ code: CGKeyCode) {
        lock.withLock {
            heldModifiers.removeAll { $0.code == code }
        }
    }

    func snapshotAndClear() -> (
        buttons: [(button: CGMouseButton, location: CGPoint)],
        keys: [CGKeyCode],
        modifiers: [(code: CGKeyCode, flag: CGEventFlags)]
    ) {
        lock.withLock {
            let b = heldButtons
            let k = heldKeys
            let m = heldModifiers
            heldButtons.removeAll()
            presses.removeAll()
            heldKeys.removeAll()
            heldModifiers.removeAll()
            return (b, k, m)
        }
    }

    private static func mouseUpDescriptor(
        for button: CGMouseButton
    ) -> (upType: CGEventType, payloadKind: HIDEventPayload.Kind, btnNum: UInt8) {
        switch button {
        case .right: return (.rightMouseUp, .rightMouseUp, 1)
        case .center: return (.otherMouseUp, .otherMouseUp, 2)
        default: return (.leftMouseUp, .leftMouseUp, 0)
        }
    }

    /// Atomically pops ONLY held mouse buttons and press owners (leaving held keys
    /// and modifier flags untouched) and posts matching mouse-up events outside the lock.
    @discardableResult
    func releaseHeldMouseButtons(
        using virtualInput: VirtualInput,
        origin: CGEventSource?
    ) -> [(button: CGMouseButton, location: CGPoint)] {
        let buttons: [(button: CGMouseButton, location: CGPoint)] = lock.withLock {
            let b = heldButtons
            heldButtons.removeAll()
            presses.removeAll()
            return b
        }
        for entry in buttons.reversed() {
            let desc = Self.mouseUpDescriptor(for: entry.button)
            let ev = CGEvent(
                mouseEventSource: origin,
                mouseType: desc.upType,
                mouseCursorPosition: entry.location,
                mouseButton: entry.button
            )
            ev?.flags = []
            _ = try? virtualInput.post(
                ev,
                payload: HIDEventPayload(
                    kind: desc.payloadKind,
                    location: entry.location,
                    buttonNumber: desc.btnNum,
                    clickState: 1
                )
            )
        }
        return buttons
    }

    /// Owner-fenced release of a single held mouse button (used by interrupt/error defers
    /// so an older gesture never releases a newer gesture's press).
    @discardableResult
    func releaseHeldButton(
        _ button: CGMouseButton,
        owner: UUID?,
        fallbackLocation: CGPoint,
        using virtualInput: VirtualInput,
        origin: CGEventSource?
    ) -> Bool {
        let location: CGPoint? = lock.withLock {
            if let owner {
                guard presses[button.rawValue] == owner else { return nil }
            } else {
                guard heldButtons.contains(where: { $0.button == button }) else { return nil }
            }
            let loc = heldButtons.last(where: { $0.button == button })?.location ?? fallbackLocation
            presses[button.rawValue] = nil
            heldButtons.removeAll { $0.button == button }
            return loc
        }
        guard let location else { return false }
        let desc = Self.mouseUpDescriptor(for: button)
        let ev = CGEvent(
            mouseEventSource: origin,
            mouseType: desc.upType,
            mouseCursorPosition: location,
            mouseButton: button
        )
        ev?.flags = []
        _ = try? virtualInput.post(
            ev,
            payload: HIDEventPayload(
                kind: desc.payloadKind,
                location: location,
                buttonNumber: desc.btnNum,
                clickState: 1
            )
        )
        return true
    }

    func releaseAllHeld(using virtualInput: VirtualInput, origin: CGEventSource?) {
        let state = snapshotAndClear()
        for entry in state.buttons.reversed() {
            let desc = Self.mouseUpDescriptor(for: entry.button)
            let ev = CGEvent(mouseEventSource: origin, mouseType: desc.upType, mouseCursorPosition: entry.location, mouseButton: entry.button)
            ev?.flags = []
            _ = try? virtualInput.post(
                ev,
                payload: HIDEventPayload(kind: desc.payloadKind, location: entry.location, buttonNumber: desc.btnNum, clickState: 1)
            )
        }
        for code in state.keys.reversed() {
            let ev = CGEvent(keyboardEventSource: origin, virtualKey: code, keyDown: false)
            ev?.flags = []
            _ = try? virtualInput.post(ev, payload: HIDEventPayload(kind: .keyUp, keyCode: code))
        }
        var remainingFlags = CGEventFlags()
        for m in state.modifiers { remainingFlags.insert(m.flag) }
        for m in state.modifiers.reversed() {
            remainingFlags.remove(m.flag)
            let ev = CGEvent(keyboardEventSource: origin, virtualKey: m.code, keyDown: false)
            ev?.type = .flagsChanged
            ev?.flags = remainingFlags
            _ = try? virtualInput.post(
                ev,
                payload: HIDEventPayload(kind: .flagsChanged, flags: UInt32(truncatingIfNeeded: remainingFlags.rawValue), keyCode: m.code)
            )
        }
    }
}

/// A single invocation owns this stopwatch. The caller reads it only after
/// perform returns. No event contents, UI labels or additional log writes.
final class ClickTiming: @unchecked Sendable {
    enum Phase: String, Sendable {
        case wait, focus, hit, beforeMove, hover, beforeDown, pressed, settle
    }
    private let lock = NSLock()
    private var previous: UInt64
    private var previousPhase: Phase?
    private var releaseWaitMS = 0
    private var _milliseconds = [String: Double]()
    private var _resolvedClickPoint: CGPoint?
    private var _resolvedClickHit: AXItem?
    private var _usedStealthSubFrame = false
    private var _stealthTimingMode: StealthClickTimingMode?
    private var _restoredCursor: Bool?

    var milliseconds: [String: Double] {
        lock.withLock { _milliseconds }
    }

    var resolvedClickPoint: CGPoint? {
        lock.withLock { _resolvedClickPoint }
    }

    var resolvedClickHit: AXItem? {
        lock.withLock { _resolvedClickHit }
    }

    var usedStealthSubFrame: Bool {
        lock.withLock { _usedStealthSubFrame }
    }

    var stealthTimingMode: StealthClickTimingMode? {
        lock.withLock { _stealthTimingMode }
    }

    var restoredCursor: Bool? {
        lock.withLock { _restoredCursor }
    }

    init(start: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        self.previous = start
    }

    func recordResolvedTarget(point: CGPoint, hit: AXItem?) {
        lock.withLock {
            _resolvedClickPoint = point
            _resolvedClickHit = hit
        }
    }

    func recordStealthDelivery(mode: StealthClickTimingMode) {
        lock.withLock {
            _usedStealthSubFrame = (mode == .subFramePulse)
            _stealthTimingMode = mode
        }
    }

    func recordRestoredCursor(_ value: Bool) {
        lock.withLock {
            _restoredCursor = value
        }
    }

    func hasMarked(_ phase: Phase) -> Bool {
        lock.withLock { _milliseconds[phase.rawValue] != nil }
    }

    func mark(_ phase: Phase, at now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            guard now >= previous else { return }
            let elapsed = now - previous
            _milliseconds[phase.rawValue, default: 0] += Double(elapsed) / 1_000_000
            // Only a posted mouse-up followed by a completed dwell earns time.
            // AXPress, AXFocus and interrupted gestures never finish this pair.
            releaseWaitMS = previousPhase == .pressed && phase == .settle ? Int(elapsed / 1_000_000) : 0
            previous = now
            previousPhase = phase
        }
    }

    func takeReleaseWaitMS(for action: Action) -> Int {
        lock.withLock {
            defer { releaseWaitMS = 0 }
            guard action.kind == .click || action.kind == .clickElement,
                  (action.count ?? 1) == 1, (action.button ?? "left").lowercased() == "left" else { return 0 }
            return releaseWaitMS
        }
    }
}

struct PartialTextInterruptedError: LocalizedError, Equatable, Sendable {
    let dispatchedChars: Int
    let totalChars: Int
    let dispatchedSegments: Int
    let totalSegments: Int
    let cause: String?

    init(
        dispatchedChars: Int = 0,
        totalChars: Int = 0,
        dispatchedSegments: Int,
        totalSegments: Int,
        cause: String? = nil
    ) {
        self.dispatchedChars = max(0, dispatchedChars)
        self.totalChars = max(0, totalChars)
        self.dispatchedSegments = max(0, dispatchedSegments)
        self.totalSegments = max(0, totalSegments)
        let cleanCause = cause?.trimmed
        self.cause = (cleanCause?.isEmpty == false) ? cleanCause : nil
    }

    var errorDescription: String? {
        let detail = cause.map { "（\($0)）" } ?? ""
        if totalChars > 0 {
            return "输入途中被打断（已派发 \(dispatchedChars)/\(totalChars) 字，\(dispatchedSegments)/\(totalSegments) 段）\(detail)，输入框可能已残留部分草稿。"
        }
        return "输入途中被打断（已派发 \(dispatchedSegments)/\(totalSegments) 段）\(detail)，输入框可能已残留部分草稿。"
    }
}

/// The only module allowed to emit events. Approval is handled by the
/// coordinator before entry. No clipboard, shell commands or pasteboard access.
struct InputExecutor {
    private final class ClickTelemetryBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _usedStealthSubFrame = false
        private var _timingMode: StealthClickTimingMode?

        var lastClickUsedStealthSubFrame: Bool {
            lock.withLock { _usedStealthSubFrame }
        }

        var lastClickTimingMode: StealthClickTimingMode? {
            lock.withLock { _timingMode }
        }

        func reset() {
            lock.withLock {
                _usedStealthSubFrame = false
                _timingMode = nil
            }
        }

        func record(mode: StealthClickTimingMode) {
            lock.withLock {
                _usedStealthSubFrame = (mode == .subFramePulse)
                _timingMode = mode
            }
        }
    }

    private let inspector = AXInspector()
    private let isolated: Bool
    let pacing: ClickPacing
    let heldState: HeldInputState
    let virtualInput: VirtualInput
    let stealthFallbackCache: StealthFallbackCache
    let stealthPulseRunner: StealthSubFramePulseRunner
    private let clickTelemetry = ClickTelemetryBox()

    /// Whether the most recent click dispatched by this executor used sub-frame stealth pulse delivery.
    var lastClickUsedStealthSubFrame: Bool {
        clickTelemetry.lastClickUsedStealthSubFrame
    }

    /// Timing mode of the most recent physical single left-click dispatched by this executor.
    var lastClickTimingMode: StealthClickTimingMode? {
        clickTelemetry.lastClickTimingMode
    }

    /// A per-dispatch receipt. Early voice releases, thrown errors and lost
    /// button ownership never produce a completed trajectory.
    final class StrokeReceipt {
        fileprivate(set) var completed: [CGPoint]?
    }
    var strokeReceipt: StrokeReceipt?
    var onBeforeFirstSendEvent: (@Sendable () -> Void)?
    var onResetNotDispatchedSendAttempt: (@Sendable () -> Void)?

    init(isolated: Bool) {
        self.isolated = isolated
        self.pacing = ClickPacing()
        self.heldState = HeldInputState()
        self.virtualInput = VirtualInput()
        self.stealthFallbackCache = .shared
        self.stealthPulseRunner = .shared
    }

    init(
        isolated: Bool,
        pacing: ClickPacing = ClickPacing(),
        heldState: HeldInputState = HeldInputState(),
        virtualInput: VirtualInput = VirtualInput(),
        stealthFallbackCache: StealthFallbackCache = .shared,
        stealthPulseRunner: StealthSubFramePulseRunner = .shared
    ) {
        self.isolated = isolated
        self.pacing = pacing
        self.heldState = heldState
        self.virtualInput = virtualInput
        self.stealthFallbackCache = stealthFallbackCache
        self.stealthPulseRunner = stealthPulseRunner
    }

    /// Creates a `.privateState` event source with `localEventsSuppressionInterval = 0.0`
    /// (maps to `CGEventSourceSetLocalEventsSuppressionInterval(source, 0.0)`), eliminating
    /// macOS's default 250ms post-warp local hardware mouse suppression freeze.
    private static func makeEventSource() -> CGEventSource? {
        guard let source = CGEventSource(stateID: .privateState) else { return nil }
        source.localEventsSuppressionInterval = 0.0
        return source
    }

    private let origin: CGEventSource? = InputExecutor.makeEventSource()
    private let codes: [String: CGKeyCode] = [
        "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9, "B": 11, "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "O": 31, "U": 32,
        "[": 33, "I": 34, "P": 35, "RETURN": 36, "ENTER": 36, "L": 37, "J": 38, "'": 39, "K": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "N": 45, "M": 46, ".": 47, "TAB": 48,
        "SPACE": 49, "`": 50, "BACKSPACE": 51, "DELETE": 51, "ESC": 53, "ESCAPE": 53,
        "F5": 96, "F6": 97, "F7": 98, "F3": 99, "F8": 100, "F9": 101, "F11": 103, "F10": 109, "F12": 111,
        "HOME": 115, "PAGEUP": 116, "FORWARD_DELETE": 117, "F4": 118, "END": 119, "F2": 120, "PAGEDOWN": 121, "F1": 122,
        "LEFT": 123, "RIGHT": 124, "DOWN": 125, "UP": 126
    ]

    private func post(_ event: CGEvent, _ frame: Observation? = nil) throws {
        _ = frame
        if let payload = HIDEventPayload.from(event: event) {
            let usedHID = try virtualInput.post(event, payload: payload)
            if usedHID && event.type == .keyDown {
                AudioInputGuard.shared.recordSyntheticKeystroke()
            }
        } else {
            event.setIntegerValueField(.eventSourceUserData, value: Int64(0x4350544400000000) | Int64(getpid()))
            event.post(tap: .cghidEventTap)
        }
    }

    private func post(_ event: CGEvent?, payload: HIDEventPayload) throws {
        try virtualInput.post(event, payload: payload)
    }

    func postEvents(_ events: [CGEvent]) throws {
        for event in events {
            try post(event)
        }
    }

    func releaseAllHeld() {
        heldState.releaseAllHeld(using: virtualInput, origin: origin)
    }

    @discardableResult
    func releaseHeldMouseButtons() -> [(button: CGMouseButton, location: CGPoint)] {
        heldState.releaseHeldMouseButtons(using: virtualInput, origin: origin)
    }

    private func releaseOwnedButton(_ button: CGMouseButton, owner: UUID?, fallbackLocation: CGPoint) {
        _ = heldState.releaseHeldButton(
            button,
            owner: owner,
            fallbackLocation: fallbackLocation,
            using: virtualInput,
            origin: origin
        )
    }

    private var shouldSyncHardwareCursor: Bool {
        virtualInput.isLiveHardware && AXIsProcessTrusted()
    }

    private func restore(
        _ original: CGPoint?,
        after target: CGPoint,
        syntheticButton: CGMouseButton? = nil,
        timing: ClickTiming? = nil
    ) {
        guard shouldSyncHardwareCursor, isolated else { return }
        let current = CGEvent(source: nil)?.location
        func isOtherPhysicalButtonDown() -> Bool {
            let leftDown = (syntheticButton == .left)
                ? false
                : CGEventSource.buttonState(.hidSystemState, button: .left)
            let rightDown = (syntheticButton == .right)
                ? false
                : CGEventSource.buttonState(.hidSystemState, button: .right)
            return leftDown || rightDown
        }
        guard StealthPointerRestore.shouldRestore(
            saved: original,
            current: current,
            after: target,
            hasHeldMouseButton: heldState.hasHeldMouseButton,
            physicalButtonDown: isOtherPhysicalButtonDown()
        ), let original else {
            timing?.recordRestoredCursor(false)
            return
        }
        RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
        // Preserve full floating-point coordinates with zero integer truncation.
        _ = CGWarpMouseCursorPosition(original)
        // Strictly re-affirm association (`1`); NEVER pass `0`.
        _ = CGAssociateMouseAndMouseCursorPosition(1)

        let maxDrift = StealthPointerRestore.manualTakeoverDriftThreshold
        let savedFarFromTarget = hypot(original.x - target.x, original.y - target.y) > maxDrift
        let wasStaleAtSaved = savedFarFromTarget && current.map {
            hypot($0.x - original.x, $0.y - original.y) <= maxDrift
        } == true
        let afterFirstRestore = CGEvent(source: nil)?.location
        let stillNearTargetAfterRestore = savedFarFromTarget && afterFirstRestore.map {
            hypot($0.x - target.x, $0.y - target.y) <= maxDrift
        } == true
        if wasStaleAtSaved || stillNearTargetAfterRestore {
            for _ in 0..<StealthSubFramePulseRunner.postWarpDrainMaxChecks {
                StealthSubFramePulseRunner.machWait(nanoseconds: StealthSubFramePulseRunner.postWarpDrainStepNs)
                if heldState.hasHeldMouseButton || isOtherPhysicalButtonDown() {
                    break
                }
                guard let probe = CGEvent(source: nil)?.location,
                      probe.x.isFinite, probe.y.isFinite else {
                    continue
                }
                if hypot(probe.x - target.x, probe.y - target.y) <= maxDrift {
                    RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                    _ = CGWarpMouseCursorPosition(original)
                    _ = CGAssociateMouseAndMouseCursorPosition(1)
                } else if hypot(probe.x - original.x, probe.y - original.y) > maxDrift {
                    break
                }
            }
        }
        timing?.recordRestoredCursor(true)
    }

    private func ready(
        _ frame: Observation,
        at point: CGPoint? = nil,
        protection: AXInspector.FocusProtection? = nil,
        allowHeld: Bool = false,
        requiresTextFocus: Bool = false
    ) throws {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure else {
                throw DiveError("安全输入已开启，无法继续。")
            }
            switch protection ?? inspector.focusProtection(pid: frame.pid) {
            case .protected:
                throw DiveError("安全输入已开启，无法继续。")
            case .unavailable:
                if requiresTextFocus {
                    throw DiveError("窗口没有及时返回焦点信息，未继续输入。")
                }
            case .clear:
                break
            }
        }
        if !allowHeld {
            guard !held else { throw DiveError("按键或鼠标仍被按住，未派发操作。") }
        }
        try DesktopCapture.ensure(frame, point: point)
        try Task.checkCancellation()
    }

    private func readyForBulkPaste(_ frame: Observation, at point: CGPoint?) throws {
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure,
                  frame.ax.focusedRole != kAXSecureTextFieldSubrole else {
                throw DiveError("安全输入已开启，无法继续。")
            }
            if inspector.focusProtection(pid: frame.pid) == .protected {
                throw DiveError("安全输入已开启，无法继续。")
            }
            if point != nil && frame.limitedSharing {
                throw DiveError("此窗口没有可共享画面，未派发坐标点击。")
            }
        }
        if virtualInput.isLiveHardware {
            try ready(frame, at: point)
        } else {
            try Task.checkCancellation()
        }
    }

    private static let webElectronSpreadsheetBundlePrefixes: [String] = [
        "com.microsoft.excel",
        "com.apple.iwork.numbers",
        "com.kingsoft.wpsoffice",
        "org.libreoffice.script",
        "com.google.chrome",
        "com.apple.safari",
        "company.thebrowser.browser",
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "com.microsoft.vscode",
        "com.tinyspeck.slackmacgap",
        "notion.id",
        "com.figma.desktop",
        "com.electron.",
        "com.tencent.xinwechat",
        "com.bytedance.feishu",
        "com.larksuite.lark",
        "com.spotify.client",
        "com.hnc.discord",
        "com.tencent.qq",
        "com.alibaba.dingtalk",
        "com.todesktop.",
        "com.apple.music"
    ]

    private func isWebElectronOrSpreadsheet(bundle: String, ax: AXContext, hit: AXItem?) -> Bool {
        if ax.focusedRole == "AXWebArea" { return true }
        if hit?.role == "AXLink" || hit?.role == "AXWebArea" { return true }
        if ax.items.isEmpty || ax.items.contains(where: { $0.role == "AXWebArea" }) { return true }
        let b = bundle.trimmed.lowercased()
        if b.isEmpty { return true }
        return Self.webElectronSpreadsheetBundlePrefixes.contains {
            b == $0 || b.hasPrefix($0 + ".") || b.hasPrefix($0)
        }
    }

    private func isWebElectronOrSpreadsheet(_ frame: Observation, hit: AXItem?) -> Bool {
        isWebElectronOrSpreadsheet(bundle: frame.bundle, ax: frame.ax, hit: hit)
    }

    // Only repeat the preflight. Never repeat a posted click, and always
    // revalidate the process, window, focus and held keys on the second read.
    private func preflight(
        _ frame: Observation,
        at point: CGPoint?,
        protection: AXInspector.FocusProtection? = nil,
        allowHeld: Bool = false,
        requiresTextFocus: Bool = false
    ) async throws {
        do { try ready(frame, at: point, protection: protection, allowHeld: allowHeld, requiresTextFocus: requiresTextFocus) }
        catch is PointerObstruction {
            try await Task.sleep(for: .milliseconds(65))
            try ready(frame, at: point, allowHeld: allowHeld, requiresTextFocus: requiresTextFocus)
        }
    }

    // A posted key can leave its aggregate flags visible until the next event.
    // Test both switches of each modifier rather than the last event's flags.
    static func heldModifier(_ isDown: (CGKeyCode) -> Bool) -> Bool {
        [kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
         kVK_Control, kVK_RightControl].contains { isDown(CGKeyCode($0)) }
    }

    private var held: Bool {
        Self.heldModifier { CGEventSource.keyState(.hidSystemState, key: $0) } ||
        CGEventSource.buttonState(.hidSystemState, button: .left) ||
        CGEventSource.buttonState(.hidSystemState, button: .right)
    }

    private static func mouseTypes(for buttonName: String?) -> (
        down: CGEventType, up: CGEventType, drag: CGEventType,
        hidDown: HIDEventPayload.Kind, hidUp: HIDEventPayload.Kind, hidDrag: HIDEventPayload.Kind,
        button: CGMouseButton, number: UInt8
    ) {
        switch buttonName?.lowercased() {
        case "right":
            return (.rightMouseDown, .rightMouseUp, .rightMouseDragged,
                    .rightMouseDown, .rightMouseUp, .rightMouseDragged, .right, 1)
        case "middle":
            return (.otherMouseDown, .otherMouseUp, .otherMouseDragged,
                    .otherMouseDown, .otherMouseUp, .otherMouseDragged, .center, 2)
        default:
            return (.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                    .leftMouseDown, .leftMouseUp, .leftMouseDragged, .left, 0)
        }
    }

    private static func hidKind(for cgType: CGEventType) -> HIDEventPayload.Kind {
        switch cgType {
        case .leftMouseDown: return .leftMouseDown
        case .leftMouseUp: return .leftMouseUp
        case .rightMouseDown: return .rightMouseDown
        case .rightMouseUp: return .rightMouseUp
        case .otherMouseDown: return .otherMouseDown
        case .otherMouseUp: return .otherMouseUp
        case .leftMouseDragged: return .leftMouseDragged
        case .rightMouseDragged: return .rightMouseDragged
        case .otherMouseDragged: return .otherMouseDragged
        default: return .mouseMoved
        }
    }

    private func mouseEvent(
        _ kind: CGEventType,
        _ p: CGPoint,
        button: CGMouseButton = .left,
        buttonNumber: UInt8 = 0,
        count: Int = 1
    ) -> (CGEvent?, HIDEventPayload) {
        let ev = CGEvent(mouseEventSource: origin, mouseType: kind, mouseCursorPosition: p, mouseButton: button)
        ev?.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        ev?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(buttonNumber))
        ev?.flags = []
        let payload = HIDEventPayload(
            kind: Self.hidKind(for: kind),
            location: p,
            flags: 0,
            keyCode: 0,
            buttonNumber: buttonNumber,
            clickState: Int32(count)
        )
        return (ev, payload)
    }

    private func mouse(_ kind: CGEventType, _ p: CGPoint, button: CGMouseButton = .left, count: Int = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: origin, mouseType: kind, mouseCursorPosition: p, mouseButton: button) else {
            throw DiveError("系统拒绝创建鼠标事件。")
        }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        event.flags = []
        return event
    }

    private func keyPair(
        _ code: CGKeyCode,
        flags: CGEventFlags = [],
        chars: [UInt16] = [],
        upFlags: CGEventFlags? = nil
    ) throws -> (CGEvent, CGEvent) {
        guard let down = CGEvent(keyboardEventSource: origin, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: origin, virtualKey: code, keyDown: false) else {
            throw DiveError("无法创建键盘事件。")
        }
        down.flags = flags
        up.flags = upFlags ?? flags
        if !chars.isEmpty {
            chars.withUnsafeBufferPointer { buf in
                down.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
                up.keyboardSetUnicodeString(stringLength: buf.count, unicodeString: buf.baseAddress)
            }
        }
        return (down, up)
    }

    private nonisolated static let editableOrWebFocusedRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXWebArea",
        "AXDateField", "AXTimeField", "AXSecureTextField"
    ]

    private nonisolated static let extendedNativeDwellControlRoles: Set<String> = [
        "AXButton", "AXRadioButton", "AXCheckBox", "AXSwitch", "AXTab",
        "AXIncrementor", "AXStepper", "AXSlider"
    ]

    private nonisolated static let keypadSingleDigitLabels: Set<String> = [
        "0", "1", "2", "3", "4", "5", "6", "7", "8", "9"
    ]

    private nonisolated static let keypadOperatorLabels: Set<String> = [
        "+", "-", "−", "×", "*", "÷", "/", "=", ".", "%", "ac", "c", "ce",
        "加", "减", "乘", "除", "等于", "清除", "全部清除",
        "add", "plus", "subtract", "minus", "multiply", "times", "divide", "equals", "equal", "clear", "all clear"
    ]

    /// Normalizes Unicode/fullwidth arithmetic symbols strictly for Apple Calculator
    /// (`com.apple.calculator`) so keyboard-first dispatch maps directly onto hardware keypad keys.
    /// Strictly leaves text untouched for every other bundle ID.
    nonisolated static func normalizeCalculatorMathText(_ text: String, bundle: String) -> String {
        guard bundle.trimmed.lowercased() == "com.apple.calculator", !text.isEmpty else {
            return text
        }
        var out = String()
        out.reserveCapacity(text.utf8.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x00D7, 0xFF0A, 0x22C5, 0x2715: out.append("*") // ×, ＊, ⋅, ✕
            case 0x00F7, 0xFF0F, 0x2215: out.append("/")         // ÷, ／, ∕
            case 0x2212, 0x2013, 0x2014, 0xFF0D: out.append("-") // −, –, —, －
            case 0xFF0B: out.append("+")                         // ＋
            case 0xFF1D: out.append("=")                         // ＝
            case 0xFF08: out.append("(")                         // （
            case 0xFF09: out.append(")")                         // ）
            case 0xFF05: out.append("%")                         // ％
            case 0xFF0E: out.append(".")                         // ．
            case 0xFF0C: out.append(",")                         // ，
            case 0x00A0, 0x3000: out.append(" ")                 // NBSP, ideographic space
            case 0xFF10...0xFF19:                                // ０–９
                if let digit = Unicode.Scalar(0x30 + (scalar.value - 0xFF10)) {
                    out.unicodeScalars.append(digit)
                }
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// Maps a single printable ASCII scalar (`0x20...0x7E`) to its macOS hardware `CGKeyCode`
    /// and modifier flags (`[]` or `[.maskShift]` ONLY — never Command/Control/Option).
    /// When `preferNumericKeypad` is true, digits and arithmetic operators use numeric keypad
    /// keycodes with `flags = []` so they are immune to Shift-timing and IME state.
    nonisolated static func nonEditableASCIIKeySpec(
        for scalar: Unicode.Scalar,
        preferNumericKeypad: Bool
    ) -> (code: CGKeyCode, flags: CGEventFlags)? {
        let v = scalar.value
        guard v >= 0x20 && v <= 0x7E else { return nil }
        if preferNumericKeypad {
            switch v {
            case 0x30: return (CGKeyCode(kVK_ANSI_Keypad0), [])        // 0 -> 82
            case 0x31: return (CGKeyCode(kVK_ANSI_Keypad1), [])        // 1 -> 83
            case 0x32: return (CGKeyCode(kVK_ANSI_Keypad2), [])        // 2 -> 84
            case 0x33: return (CGKeyCode(kVK_ANSI_Keypad3), [])        // 3 -> 85
            case 0x34: return (CGKeyCode(kVK_ANSI_Keypad4), [])        // 4 -> 86
            case 0x35: return (CGKeyCode(kVK_ANSI_Keypad5), [])        // 5 -> 87
            case 0x36: return (CGKeyCode(kVK_ANSI_Keypad6), [])        // 6 -> 88
            case 0x37: return (CGKeyCode(kVK_ANSI_Keypad7), [])        // 7 -> 89
            case 0x38: return (CGKeyCode(kVK_ANSI_Keypad8), [])        // 8 -> 91
            case 0x39: return (CGKeyCode(kVK_ANSI_Keypad9), [])        // 9 -> 92
            case 0x2E: return (CGKeyCode(kVK_ANSI_KeypadDecimal), [])  // . -> 65
            case 0x2A: return (CGKeyCode(kVK_ANSI_KeypadMultiply), []) // * -> 67
            case 0x2B: return (CGKeyCode(kVK_ANSI_KeypadPlus), [])     // + -> 69
            case 0x2F: return (CGKeyCode(kVK_ANSI_KeypadDivide), [])   // / -> 75
            case 0x2D: return (CGKeyCode(kVK_ANSI_KeypadMinus), [])    // - -> 78
            case 0x3D: return (CGKeyCode(kVK_ANSI_KeypadEquals), [])   // = -> 81
            default: break
            }
        }
        switch v {
        case 0x20: return (CGKeyCode(kVK_Space), [])
        case 0x21: return (CGKeyCode(kVK_ANSI_1), .maskShift)            // !
        case 0x22: return (CGKeyCode(kVK_ANSI_Quote), .maskShift)        // "
        case 0x23: return (CGKeyCode(kVK_ANSI_3), .maskShift)            // #
        case 0x24: return (CGKeyCode(kVK_ANSI_4), .maskShift)            // $
        case 0x25: return (CGKeyCode(kVK_ANSI_5), .maskShift)            // %
        case 0x26: return (CGKeyCode(kVK_ANSI_7), .maskShift)            // &
        case 0x27: return (CGKeyCode(kVK_ANSI_Quote), [])                // '
        case 0x28: return (CGKeyCode(kVK_ANSI_9), .maskShift)            // (
        case 0x29: return (CGKeyCode(kVK_ANSI_0), .maskShift)            // )
        case 0x2A: return (CGKeyCode(kVK_ANSI_8), .maskShift)            // *
        case 0x2B: return (CGKeyCode(kVK_ANSI_Equal), .maskShift)        // +
        case 0x2C: return (CGKeyCode(kVK_ANSI_Comma), [])                // ,
        case 0x2D: return (CGKeyCode(kVK_ANSI_Minus), [])                // -
        case 0x2E: return (CGKeyCode(kVK_ANSI_Period), [])               // .
        case 0x2F: return (CGKeyCode(kVK_ANSI_Slash), [])                // /
        case 0x30: return (CGKeyCode(kVK_ANSI_0), [])
        case 0x31: return (CGKeyCode(kVK_ANSI_1), [])
        case 0x32: return (CGKeyCode(kVK_ANSI_2), [])
        case 0x33: return (CGKeyCode(kVK_ANSI_3), [])
        case 0x34: return (CGKeyCode(kVK_ANSI_4), [])
        case 0x35: return (CGKeyCode(kVK_ANSI_5), [])
        case 0x36: return (CGKeyCode(kVK_ANSI_6), [])
        case 0x37: return (CGKeyCode(kVK_ANSI_7), [])
        case 0x38: return (CGKeyCode(kVK_ANSI_8), [])
        case 0x39: return (CGKeyCode(kVK_ANSI_9), [])
        case 0x3A: return (CGKeyCode(kVK_ANSI_Semicolon), .maskShift)    // :
        case 0x3B: return (CGKeyCode(kVK_ANSI_Semicolon), [])            // ;
        case 0x3C: return (CGKeyCode(kVK_ANSI_Comma), .maskShift)        // <
        case 0x3D: return (CGKeyCode(kVK_ANSI_Equal), [])                // =
        case 0x3E: return (CGKeyCode(kVK_ANSI_Period), .maskShift)       // >
        case 0x3F: return (CGKeyCode(kVK_ANSI_Slash), .maskShift)        // ?
        case 0x40: return (CGKeyCode(kVK_ANSI_2), .maskShift)            // @
        case 0x41: return (CGKeyCode(kVK_ANSI_A), .maskShift)
        case 0x42: return (CGKeyCode(kVK_ANSI_B), .maskShift)
        case 0x43: return (CGKeyCode(kVK_ANSI_C), .maskShift)
        case 0x44: return (CGKeyCode(kVK_ANSI_D), .maskShift)
        case 0x45: return (CGKeyCode(kVK_ANSI_E), .maskShift)
        case 0x46: return (CGKeyCode(kVK_ANSI_F), .maskShift)
        case 0x47: return (CGKeyCode(kVK_ANSI_G), .maskShift)
        case 0x48: return (CGKeyCode(kVK_ANSI_H), .maskShift)
        case 0x49: return (CGKeyCode(kVK_ANSI_I), .maskShift)
        case 0x4A: return (CGKeyCode(kVK_ANSI_J), .maskShift)
        case 0x4B: return (CGKeyCode(kVK_ANSI_K), .maskShift)
        case 0x4C: return (CGKeyCode(kVK_ANSI_L), .maskShift)
        case 0x4D: return (CGKeyCode(kVK_ANSI_M), .maskShift)
        case 0x4E: return (CGKeyCode(kVK_ANSI_N), .maskShift)
        case 0x4F: return (CGKeyCode(kVK_ANSI_O), .maskShift)
        case 0x50: return (CGKeyCode(kVK_ANSI_P), .maskShift)
        case 0x51: return (CGKeyCode(kVK_ANSI_Q), .maskShift)
        case 0x52: return (CGKeyCode(kVK_ANSI_R), .maskShift)
        case 0x53: return (CGKeyCode(kVK_ANSI_S), .maskShift)
        case 0x54: return (CGKeyCode(kVK_ANSI_T), .maskShift)
        case 0x55: return (CGKeyCode(kVK_ANSI_U), .maskShift)
        case 0x56: return (CGKeyCode(kVK_ANSI_V), .maskShift)
        case 0x57: return (CGKeyCode(kVK_ANSI_W), .maskShift)
        case 0x58: return (CGKeyCode(kVK_ANSI_X), .maskShift)
        case 0x59: return (CGKeyCode(kVK_ANSI_Y), .maskShift)
        case 0x5A: return (CGKeyCode(kVK_ANSI_Z), .maskShift)
        case 0x5B: return (CGKeyCode(kVK_ANSI_LeftBracket), [])          // [
        case 0x5C: return (CGKeyCode(kVK_ANSI_Backslash), [])            // \
        case 0x5D: return (CGKeyCode(kVK_ANSI_RightBracket), [])         // ]
        case 0x5E: return (CGKeyCode(kVK_ANSI_6), .maskShift)            // ^
        case 0x5F: return (CGKeyCode(kVK_ANSI_Minus), .maskShift)        // _
        case 0x60: return (CGKeyCode(kVK_ANSI_Grave), [])                // `
        case 0x61: return (CGKeyCode(kVK_ANSI_A), [])
        case 0x62: return (CGKeyCode(kVK_ANSI_B), [])
        case 0x63: return (CGKeyCode(kVK_ANSI_C), [])
        case 0x64: return (CGKeyCode(kVK_ANSI_D), [])
        case 0x65: return (CGKeyCode(kVK_ANSI_E), [])
        case 0x66: return (CGKeyCode(kVK_ANSI_F), [])
        case 0x67: return (CGKeyCode(kVK_ANSI_G), [])
        case 0x68: return (CGKeyCode(kVK_ANSI_H), [])
        case 0x69: return (CGKeyCode(kVK_ANSI_I), [])
        case 0x6A: return (CGKeyCode(kVK_ANSI_J), [])
        case 0x6B: return (CGKeyCode(kVK_ANSI_K), [])
        case 0x6C: return (CGKeyCode(kVK_ANSI_L), [])
        case 0x6D: return (CGKeyCode(kVK_ANSI_M), [])
        case 0x6E: return (CGKeyCode(kVK_ANSI_N), [])
        case 0x6F: return (CGKeyCode(kVK_ANSI_O), [])
        case 0x70: return (CGKeyCode(kVK_ANSI_P), [])
        case 0x71: return (CGKeyCode(kVK_ANSI_Q), [])
        case 0x72: return (CGKeyCode(kVK_ANSI_R), [])
        case 0x73: return (CGKeyCode(kVK_ANSI_S), [])
        case 0x74: return (CGKeyCode(kVK_ANSI_T), [])
        case 0x75: return (CGKeyCode(kVK_ANSI_U), [])
        case 0x76: return (CGKeyCode(kVK_ANSI_V), [])
        case 0x77: return (CGKeyCode(kVK_ANSI_W), [])
        case 0x78: return (CGKeyCode(kVK_ANSI_X), [])
        case 0x79: return (CGKeyCode(kVK_ANSI_Y), [])
        case 0x7A: return (CGKeyCode(kVK_ANSI_Z), [])
        case 0x7B: return (CGKeyCode(kVK_ANSI_LeftBracket), .maskShift)  // {
        case 0x7C: return (CGKeyCode(kVK_ANSI_Backslash), .maskShift)    // |
        case 0x7D: return (CGKeyCode(kVK_ANSI_RightBracket), .maskShift) // }
        case 0x7E: return (CGKeyCode(kVK_ANSI_Grave), .maskShift)        // ~
        default: return nil
        }
    }

    nonisolated static func isCalculatorBundle(_ bundle: String) -> Bool {
        let b = bundle.trimmed.lowercased()
        return b == "com.apple.calculator" || b.hasSuffix(".calculator")
    }

    private nonisolated static func isWebElectronOrSpreadsheetBundle(_ bundle: String) -> Bool {
        let b = bundle.trimmed.lowercased()
        guard !b.isEmpty else { return false }
        return Self.webElectronSpreadsheetBundlePrefixes.contains {
            b == $0 || b.hasPrefix($0 + ".") || b.hasPrefix($0)
        }
    }

    private nonisolated static func isCalculatorIdentity(bundle: String, appName: String) -> Bool {
        if Self.isCalculatorBundle(bundle) { return true }
        guard !Self.isWebElectronOrSpreadsheetBundle(bundle) else { return false }
        let nameLower = appName.trimmed.lowercased()
        return nameLower == "calculator" || nameLower == "计算器"
    }

    private nonisolated static func hasPositiveNumericKeypad(
        in ax: AXContext,
        displayBounds: CGRect
    ) -> Bool {
        guard let winFrame = ax.windowFrame,
              !ax.items.isEmpty,
              (TurboPrivacyPolicy.isRuntimeUnrestricted || !ax.secure),
              ax.focusedRole != "AXWebArea",
              !ax.focusedInsideWebArea,
              ax.webAreaFrame == nil,
              !TextInputGate.nonEditableContainerRoles.contains(ax.focusedRole),
              ax.focusedRole != "AXCell" else {
            return false
        }
        let scope = winFrame.intersection(displayBounds)
        guard !scope.isNull, !scope.isEmpty else { return false }
        if ax.items.contains(where: {
            $0.role == "AXWebArea" || $0.role == "AXLink" || $0.role == "AXOutline" || $0.role == "AXBrowser"
        }) {
            return false
        }
        var foundDigits = Set<String>()
        var foundOperators = Set<String>()
        for item in ax.items where !item.windowControl && item.canPress && item.role == "AXButton" {
            guard scope.insetBy(dx: -4, dy: -4).contains(item.frame.center) else { continue }
            let raw = item.label.trimmed
            guard !raw.isEmpty, raw.count <= 12 else { continue }
            let lower = raw.lowercased()
            if Self.keypadSingleDigitLabels.contains(lower) {
                foundDigits.insert(lower)
            } else if Self.keypadOperatorLabels.contains(lower) {
                foundOperators.insert(lower)
            }
        }
        return foundDigits.count >= 6 && foundOperators.count >= 2
    }

    private nonisolated static func isStrictASCIIArithmeticText(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        var hasDigitOrOperator = false
        for scalar in text.unicodeScalars {
            guard scalar.isASCII else { return false }
            switch scalar.value {
            case 0x30...0x39,
                 0x2B, 0x2D, 0x2A, 0x2F, 0x3D, 0x2E, 0x28, 0x29, 0x25: // + - * / = . ( ) %
                hasDigitOrOperator = true
            case 0x2C, 0x20: // , space
                break
            default:
                return false
            }
        }
        return hasDigitOrOperator
    }

    private nonisolated static func nonEditablePerKeyScalars(
        from text: String,
        stripFormattingSpaces: Bool
    ) -> [Unicode.Scalar] {
        let raw = Array(text.unicodeScalars)
        guard stripFormattingSpaces else { return raw }
        let hasNonSpace = raw.contains { $0.value != 0x20 }
        guard hasNonSpace else { return raw }
        return raw.filter { $0.value != 0x20 }
    }

    /// True ONLY when the focused surface is non-editable & non-web (never editable text fields,
    /// editable `AXCell`, date/time/secure fields, or any `AXWebArea`), the target is a verified
    /// calculator/numeric-keypad window (never untrusted `windowTitle`), AND the payload is strict
    /// ASCII arithmetic so non-calculator apps never hijack numeric/OTP/formula strings.
    nonisolated static func shouldUseNonEditablePerKeyDispatch(
        normalizedText: String,
        in frame: Observation
    ) -> Bool {
        guard DesktopText.isPurePrintableASCII(normalizedText) else { return false }
        guard !ActionFeedback.isEditableTextTarget(in: frame.ax),
              !TextInputGate.isEditableFocus(in: frame, secureEventInput: false),
              !Self.editableOrWebFocusedRoles.contains(frame.ax.focusedRole),
              frame.ax.focusedRole != kAXSecureTextFieldSubrole,
              frame.ax.focusedIsEditable != true,
              !frame.ax.focusedInsideWebArea,
              frame.ax.webAreaFrame == nil,
              !frame.ax.items.contains(where: { $0.role == "AXWebArea" }) else {
            return false
        }
        let isKeypadTarget = Self.isCalculatorIdentity(bundle: frame.bundle, appName: frame.name)
            || TextInputGate.hasPositiveNumericKeypad(in: frame)
        return isKeypadTarget && Self.isStrictASCIIArithmeticText(normalizedText)
    }

    private nonisolated static func shouldUseNonEditablePerKeyDispatchOnDisplay(
        normalizedText: String,
        bundle: String,
        appName: String,
        ax: AXContext,
        displayBounds: CGRect
    ) -> Bool {
        guard DesktopText.isPurePrintableASCII(normalizedText) else { return false }
        guard !ActionFeedback.isEditableTextTarget(in: ax),
              !Self.editableOrWebFocusedRoles.contains(ax.focusedRole),
              ax.focusedRole != kAXSecureTextFieldSubrole,
              ax.focusedIsEditable != true,
              !ax.focusedInsideWebArea,
              ax.webAreaFrame == nil,
              !ax.items.contains(where: { $0.role == "AXWebArea" }) else {
            return false
        }
        let isKeypadTarget = Self.isCalculatorIdentity(bundle: bundle, appName: appName)
            || Self.hasPositiveNumericKeypad(in: ax, displayBounds: displayBounds)
        return isKeypadTarget && Self.isStrictASCIIArithmeticText(normalizedText)
    }

    /// True when a native stealth click targets a Calculator bundle or a non-editable pressable
    /// native control (`AXButton`, `AXRadioButton`, `AXCheckBox`, `AXSwitch`, `AXTab`,
    /// `AXIncrementor`, `AXStepper`, `AXSlider`), selecting the 13ms `.nativeControlSubFrame`
    /// budget while preserving 5.5ms `.nativeSubFrame` for general native clicks.
    nonisolated static func shouldPreferExtendedNativeDwell(
        bundle: String,
        resolvedHit: AXItem?
    ) -> Bool {
        if Self.isCalculatorBundle(bundle) {
            return true
        }
        guard resolvedHit?.isEditableInput != true,
              let role = resolvedHit?.role else {
            return false
        }
        return Self.extendedNativeDwellControlRoles.contains(role)
    }

    /// Builds per-character hardware `CGEvent` keyDown/keyUp pairs without emitting any standalone
    /// `flagsChanged` modifier tap (preserving active IME state). Each `keyUp` clears aggregate
    /// modifier flags (`[]`), and formatting ASCII spaces (`0x20`) are skipped for arithmetic
    /// keypad strings so Full-Keyboard-Access focused buttons are never triggered accidentally.
    func nonEditablePerKeyEvents(
        for text: String,
        preferNumericKeypad: Bool = true
    ) throws -> [(down: CGEvent, up: CGEvent)] {
        let scalars = Self.nonEditablePerKeyScalars(
            from: text,
            stripFormattingSpaces: preferNumericKeypad && Self.isStrictASCIIArithmeticText(text)
        )
        var pairs = [(down: CGEvent, up: CGEvent)]()
        pairs.reserveCapacity(scalars.count)
        for scalar in scalars {
            guard let spec = Self.nonEditableASCIIKeySpec(for: scalar, preferNumericKeypad: preferNumericKeypad) else {
                throw DiveError("包含无法映射为单键事件的字符。")
            }
            let pair = try keyPair(
                spec.code,
                flags: spec.flags,
                chars: [UInt16(scalar.value)],
                upFlags: []
            )
            pairs.append((down: pair.0, up: pair.1))
        }
        return pairs
    }

    private static func mouseTypes(for button: CGMouseButton) -> (
        down: CGEventType, up: CGEventType, drag: CGEventType,
        hidDown: HIDEventPayload.Kind, hidUp: HIDEventPayload.Kind, hidDrag: HIDEventPayload.Kind,
        button: CGMouseButton, number: UInt8
    ) {
        switch button {
        case .right:
            return (.rightMouseDown, .rightMouseUp, .rightMouseDragged,
                    .rightMouseDown, .rightMouseUp, .rightMouseDragged, .right, 1)
        case .center:
            return (.otherMouseDown, .otherMouseUp, .otherMouseDragged,
                    .otherMouseDown, .otherMouseUp, .otherMouseDragged, .center, 2)
        default:
            return (.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                    .leftMouseDown, .leftMouseUp, .leftMouseDragged, .left, 0)
        }
    }

    private static func buttonName(for button: CGMouseButton) -> String {
        switch button {
        case .right: return "right"
        case .center: return "middle"
        default: return "left"
        }
    }

    private static func splitShortcutTokens(_ keys: [String]) -> [String] {
        guard !keys.isEmpty else { return [] }
        var expanded = [String]()
        expanded.reserveCapacity(keys.count + 2)
        for raw in keys {
            let trimmed = raw.replacingOccurrences(of: "\u{FF0B}", with: "+").trimmed
            guard !trimmed.isEmpty else { return [] }
            if trimmed == "+" {
                expanded.append("=")
                continue
            }
            if trimmed.contains("+") {
                let parts = trimmed
                    .split(separator: "+", omittingEmptySubsequences: false)
                    .map { String($0).trimmed }
                if parts.count >= 3,
                   parts[parts.count - 1].isEmpty,
                   parts[parts.count - 2].isEmpty,
                   !parts[0..<(parts.count - 2)].contains(where: \.isEmpty) {
                    expanded.append(contentsOf: parts[0..<(parts.count - 2)])
                    expanded.append("=")
                } else {
                    guard !parts.contains(where: \.isEmpty) else { return [] }
                    expanded.append(contentsOf: parts)
                }
            } else {
                expanded.append(trimmed)
            }
        }
        return expanded
    }

    private func parseShortcut(_ keys: [String]) throws -> (
        modifiers: [(code: CGKeyCode, flag: CGEventFlags)],
        primaryCode: CGKeyCode,
        finalFlags: CGEventFlags
    ) {
        let normalizedKeys = Self.splitShortcutTokens(keys)
        guard let rawLast = normalizedKeys.last?.uppercased(), let code = codes[rawLast] else {
            throw DiveError("不支持这个组合键。")
        }
        var modifiers = [(code: CGKeyCode, flag: CGEventFlags)]()
        var flags = CGEventFlags()
        for rawName in normalizedKeys.dropLast() {
            let name = rawName.uppercased()
            let vk: Int, mask: CGEventFlags
            switch name {
            case "CMD", "COMMAND", "⌘": (vk, mask) = (kVK_Command, .maskCommand)
            case "SHIFT", "⇧": (vk, mask) = (kVK_Shift, .maskShift)
            case "CTRL", "CONTROL", "⌃": (vk, mask) = (kVK_Control, .maskControl)
            case "ALT", "OPT", "OPTION", "⌥": (vk, mask) = (kVK_Option, .maskAlternate)
            default: throw DiveError("不支持的修饰键。")
            }
            guard !flags.contains(mask) else { throw DiveError("组合键包含重复的修饰键。") }
            modifiers.append((CGKeyCode(vk), mask))
            flags.insert(mask)
        }
        return (modifiers, code, flags)
    }

    /// Build the entire chord before posting anything. A construction error
    /// or cancellation must never leave a modifier pressed in another app.
    func shortcutEvents(_ keys: [String]) throws -> [CGEvent] {
        let parsed = try parseShortcut(keys)
        var flags = CGEventFlags()
        var sequence = [CGEvent]()
        func change(_ code: CGKeyCode, down: Bool) throws {
            guard let event = CGEvent(keyboardEventSource: origin, virtualKey: code, keyDown: down)
            else { throw DiveError("无法创建修饰键事件。") }
            event.type = .flagsChanged
            event.flags = flags
            sequence.append(event)
        }
        for (modifier, mask) in parsed.modifiers {
            flags.insert(mask)
            try change(modifier, down: true)
        }
        let pair = try keyPair(parsed.primaryCode, flags: parsed.finalFlags)
        sequence += [pair.0, pair.1]
        for (modifier, mask) in parsed.modifiers.reversed() {
            flags.remove(mask)
            try change(modifier, down: false)
        }
        return sequence
    }

    /// Interruptible key tap / hold helper (`holdMs`: `nil` for instant tap, or clamped `25...2500` ms).
    /// When `holdMs` is non-nil, records held state, sleeps in 12ms interruptible slices checking
    /// cancellation, `LiveDispatchGate.checkDrag`, and target liveness, and ALWAYS unwinds `keyUp`
    /// and modifier flags in `defer` so no key can ever remain stuck.
    func performKeyHold(
        keys: [String],
        holdMs: Int?,
        frame: Observation? = nil,
        pid: pid_t? = nil,
        since inputGeneration: UInt64? = nil
    ) async throws {
        guard let rawHoldMs = holdMs else {
            let events = try shortcutEvents(keys)
            if let frame {
                try ready(frame)
                // Deliberately synchronous. Once started we always release the
                // primary key and unwind every modifier in reverse order.
                try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
            } else {
                try Task.checkCancellation()
                guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            onBeforeFirstSendEvent?()
            for event in events { try post(event) }
            try await pacing.waitEffectiveQuietPeriod(.keyboard)
            return
        }

        let clampedHoldMs = max(25, min(2500, rawHoldMs))
        let parsed = try parseShortcut(keys)

        // Pre-build all events before posting anything so construction errors never stick keys.
        var modifierDownEvents = [(code: CGKeyCode, flag: CGEventFlags, event: CGEvent)]()
        var runningFlags = CGEventFlags()
        for mod in parsed.modifiers {
            runningFlags.insert(mod.flag)
            guard let ev = CGEvent(keyboardEventSource: origin, virtualKey: mod.code, keyDown: true) else {
                throw DiveError("无法创建修饰键事件。")
            }
            ev.type = .flagsChanged
            ev.flags = runningFlags
            modifierDownEvents.append((mod.code, mod.flag, ev))
        }
        let pair = try keyPair(parsed.primaryCode, flags: parsed.finalFlags)

        if let frame {
            try ready(frame)
            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
        } else {
            try Task.checkCancellation()
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                throw DiveError("安全输入已开启，无法继续。")
            }
        }

        let targetPid = frame?.pid ?? pid ?? 0
        let dragGeneration = LiveDispatchGate.current?.generation
        var postedModifiers = [(code: CGKeyCode, flag: CGEventFlags)]()
        var postedPrimary = false

        func unwindPostedKeys() {
            if postedPrimary {
                postedPrimary = false
                if heldState.isKeyHeld(parsed.primaryCode) {
                    _ = try? post(pair.1)
                    heldState.recordKeyUp(parsed.primaryCode)
                }
            }
            if !postedModifiers.isEmpty {
                let toUnwind = postedModifiers
                postedModifiers.removeAll()
                var remaining = CGEventFlags()
                for m in toUnwind { remaining.insert(m.flag) }
                for m in toUnwind.reversed() {
                    remaining.remove(m.flag)
                    if let ev = CGEvent(keyboardEventSource: origin, virtualKey: m.code, keyDown: false) {
                        ev.type = .flagsChanged
                        ev.flags = remaining
                        _ = try? post(ev)
                    }
                    heldState.recordModifierUp(m.code)
                }
            }
        }

        defer { unwindPostedKeys() }

        onBeforeFirstSendEvent?()
        for mod in modifierDownEvents {
            try post(mod.event)
            heldState.recordModifierDown(mod.code, flag: mod.flag)
            postedModifiers.append((mod.code, mod.flag))
        }
        try post(pair.0)
        heldState.recordKeyDown(parsed.primaryCode)
        postedPrimary = true

        let until = ContinuousClock.now + .milliseconds(clampedHoldMs)
        var externallyReleased = false
        while ContinuousClock.now < until {
            if !heldState.isKeyHeld(parsed.primaryCode) {
                externallyReleased = true
                break
            }
            try Task.checkCancellation()
            try LiveDispatchGate.checkDrag(since: dragGeneration)
            try ensureDragTargetAlive(pid: targetPid)
            let remaining = ContinuousClock.now.duration(to: until)
            if remaining <= .zero { break }
            try await Task.sleep(for: min(remaining, .milliseconds(12)))
        }
        if !externallyReleased {
            try Task.checkCancellation()
            try LiveDispatchGate.checkDrag(since: dragGeneration)
            try ensureDragTargetAlive(pid: targetPid)
        }
        unwindPostedKeys()
        try await pacing.waitEffectiveQuietPeriod(.keyboard)
    }

    /// Only invoked for a local, user-addressed menu operation. The general
    /// model action schema cannot emit application quit or close shortcuts.
    func menuShortcut(_ keys: [String], pid: pid_t, window: DesktopCapture.Window) async throws {
        let events = try shortcutEvents(keys)
        for _ in 0..<15 {
            if !held { break }
            try await Task.sleep(for: .milliseconds(40))
        }
        try await LiveDispatchGate.beforeInput()
        guard AXIsProcessTrusted(), !held, !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              (!TurboPrivacyPolicy.isPrivacyEnforced || inspector.focusProtection(pid: pid) != .protected),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              DesktopCapture.window(for: pid) == window else { throw DiveError("目标窗口或输入状态已经变化，未派发快捷键。") }
        try Task.checkCancellation()
        for event in events { try post(event) }
    }

    static func chunks(_ text: String) -> [[UInt16]] {
        DesktopText.chunks(text)
    }

    static func strokeSamples(_ units: [UnitPoint], in bounds: CGRect, smooth: Bool) -> [CGPoint] {
        let controls = units.map { DisplayGeometry.clampQuartzPoint($0.global(in: bounds), to: bounds) }
        return sampleStrokePoints(controls, smooth: smooth).map { DisplayGeometry.clampQuartzPoint($0, to: bounds) }
    }

    /// Pure Barry–Goldman centripetal Catmull-Rom (alpha = 0.5) spline sampler.
    /// - 2 points degenerate to a cubic smoothstep straight line.
    /// - `smooth == false` performs polyline linear sampling through every control point.
    /// - Clamps total sample count to `16...200` for any path with >= 2 points.
    static func sampleStrokePoints(_ controlPoints: [CGPoint], smooth: Bool) -> [CGPoint] {
        guard controlPoints.count >= 2 else { return controlPoints }
        var cleaned = [CGPoint]()
        cleaned.reserveCapacity(controlPoints.count)
        for pt in controlPoints {
            if let last = cleaned.last, hypot(pt.x - last.x, pt.y - last.y) < 1e-4 {
                continue
            }
            cleaned.append(pt)
        }
        if let last = controlPoints.last, let prev = cleaned.last,
           hypot(last.x - prev.x, last.y - prev.y) >= 1e-4 {
            cleaned.append(last)
        }
        guard cleaned.count >= 2 else {
            return Array(repeating: controlPoints[0], count: 16)
        }

        let segCount = cleaned.count - 1
        var segLengths = [CGFloat]()
        segLengths.reserveCapacity(segCount)
        var totalLength: CGFloat = 0
        for i in 0..<segCount {
            let d = hypot(cleaned[i + 1].x - cleaned[i].x, cleaned[i + 1].y - cleaned[i].y)
            segLengths.append(d)
            totalLength += d
        }
        guard totalLength > 1e-6 else {
            return Array(repeating: cleaned[0], count: 16)
        }

        let desiredSamples = max(16, min(200, max(Int((totalLength / 6.0).rounded()) + 1, segCount * 4 + 1)))

        if cleaned.count == 2 {
            let a = cleaned[0], b = cleaned[1]
            var out = [CGPoint]()
            out.reserveCapacity(desiredSamples)
            let denom = CGFloat(desiredSamples - 1)
            for k in 0..<desiredSamples {
                let t = CGFloat(k) / denom
                let u = t * t * (3 - 2 * t)
                out.append(CGPoint(x: a.x + (b.x - a.x) * u, y: a.y + (b.y - a.y) * u))
            }
            return out
        }

        let totalSteps = desiredSamples - 1

        func distributeSteps() -> [Int]? {
            guard totalSteps >= segCount else { return nil }
            var counts = [Int](repeating: 1, count: segCount)
            let extra = totalSteps - segCount
            if extra == 0 { return counts }
            var remainders = [(idx: Int, frac: CGFloat)]()
            remainders.reserveCapacity(segCount)
            var assigned = 0
            for i in 0..<segCount {
                let exact = CGFloat(extra) * (segLengths[i] / totalLength)
                let base = Int(floor(exact))
                counts[i] += base
                assigned += base
                remainders.append((i, exact - CGFloat(base)))
            }
            let leftover = extra - assigned
            if leftover > 0 {
                remainders.sort { $0.frac > $1.frac }
                for k in 0..<leftover {
                    counts[remainders[k].idx] += 1
                }
            }
            return counts
        }

        func evalCentripetalSegment(p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint, fraction: CGFloat) -> CGPoint {
            func knotDelta(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
                max(1e-3, sqrt(hypot(b.x - a.x, b.y - a.y)))
            }
            let t0: CGFloat = 0
            let t1 = t0 + knotDelta(p0, p1)
            let t2 = t1 + knotDelta(p1, p2)
            let t3 = t2 + knotDelta(p2, p3)
            let t = t1 + max(0, min(1, fraction)) * (t2 - t1)

            func lerp(_ a: CGPoint, _ b: CGPoint, ta: CGFloat, tb: CGFloat) -> CGPoint {
                let w = (t - ta) / max(1e-6, tb - ta)
                return CGPoint(x: a.x + (b.x - a.x) * w, y: a.y + (b.y - a.y) * w)
            }
            let a1 = lerp(p0, p1, ta: t0, tb: t1)
            let a2 = lerp(p1, p2, ta: t1, tb: t2)
            let a3 = lerp(p2, p3, ta: t2, tb: t3)
            let b1 = lerp(a1, a2, ta: t0, tb: t2)
            let b2 = lerp(a2, a3, ta: t1, tb: t3)
            return lerp(b1, b2, ta: t1, tb: t2)
        }

        func phantomStart() -> CGPoint {
            CGPoint(x: 2 * cleaned[0].x - cleaned[1].x, y: 2 * cleaned[0].y - cleaned[1].y)
        }
        func phantomEnd() -> CGPoint {
            let n = cleaned.count
            return CGPoint(x: 2 * cleaned[n - 1].x - cleaned[n - 2].x, y: 2 * cleaned[n - 1].y - cleaned[n - 2].y)
        }

        if let stepCounts = distributeSteps() {
            var out = [CGPoint]()
            out.reserveCapacity(desiredSamples)
            out.append(cleaned[0])
            for i in 0..<segCount {
                let p1 = cleaned[i]
                let p2 = cleaned[i + 1]
                let steps = stepCounts[i]
                if !smooth {
                    for j in 1...steps {
                        let frac = CGFloat(j) / CGFloat(steps)
                        out.append(CGPoint(x: p1.x + (p2.x - p1.x) * frac, y: p1.y + (p2.y - p1.y) * frac))
                    }
                } else {
                    let p0 = i > 0 ? cleaned[i - 1] : phantomStart()
                    let p3 = i + 2 < cleaned.count ? cleaned[i + 2] : phantomEnd()
                    for j in 1...steps {
                        if j == steps {
                            out.append(p2)
                        } else {
                            let frac = CGFloat(j) / CGFloat(steps)
                            out.append(evalCentripetalSegment(p0: p0, p1: p1, p2: p2, p3: p3, fraction: frac))
                        }
                    }
                }
            }
            return out
        }

        var cumulative = [CGFloat](repeating: 0, count: cleaned.count)
        for i in 0..<segCount { cumulative[i + 1] = cumulative[i] + segLengths[i] }
        var out = [CGPoint]()
        out.reserveCapacity(desiredSamples)
        var segIdx = 0
        for k in 0..<desiredSamples {
            if k == 0 { out.append(cleaned[0]); continue }
            if k == desiredSamples - 1 { out.append(cleaned[cleaned.count - 1]); continue }
            let targetDist = totalLength * CGFloat(k) / CGFloat(totalSteps)
            while segIdx + 1 < segCount && cumulative[segIdx + 1] < targetDist { segIdx += 1 }
            let segLen = max(1e-6, segLengths[segIdx])
            let frac = max(0, min(1, (targetDist - cumulative[segIdx]) / segLen))
            let p1 = cleaned[segIdx], p2 = cleaned[segIdx + 1]
            if !smooth {
                out.append(CGPoint(x: p1.x + (p2.x - p1.x) * frac, y: p1.y + (p2.y - p1.y) * frac))
            } else {
                let p0 = segIdx > 0 ? cleaned[segIdx - 1] : phantomStart()
                let p3 = segIdx + 2 < cleaned.count ? cleaned[segIdx + 2] : phantomEnd()
                out.append(evalCentripetalSegment(p0: p0, p1: p1, p2: p2, p3: p3, fraction: frac))
            }
        }
        return out
    }

    private func ensureDragTargetAlive(pid: pid_t) throws {
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
            throw DiveError("安全输入已开启，无法继续。")
        }
        if virtualInput.isLiveHardware && pid > 0 {
            guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
                throw DiveError("目标应用已退出，已中止拖动。")
            }
        }
    }

    @discardableResult
    private func holdDrag(
        milliseconds: Int,
        since dragGeneration: UInt64?,
        ownedPress: (button: CGMouseButton, owner: UUID)? = nil
    ) async throws -> Bool {
        guard milliseconds > 0 else {
            if let ownedPress {
                return heldState.ownsPress(ownedPress.button, owner: ownedPress.owner)
            }
            return true
        }
        let until = ContinuousClock.now + .milliseconds(milliseconds)
        repeat {
            if let ownedPress, !heldState.ownsPress(ownedPress.button, owner: ownedPress.owner) {
                return false
            }
            try LiveDispatchGate.checkDrag(since: dragGeneration)
            let remaining = ContinuousClock.now.duration(to: until)
            if remaining <= .zero { break }
            try await Task.sleep(for: min(remaining, .milliseconds(12)))
        } while ContinuousClock.now < until
        if let ownedPress, !heldState.ownsPress(ownedPress.button, owner: ownedPress.owner) {
            return false
        }
        try LiveDispatchGate.checkDrag(since: dragGeneration)
        return true
    }

    // MARK: - Low-Latency Direct Pointer Primitives (Session & VisualFollowController)

    func currentPrimaryHeldButton() -> CGMouseButton? {
        heldState.primaryHeldButton
    }

    func currentPrimaryHeldOwner() -> UUID? {
        heldState.primaryHeldPress?.owner
    }

    /// Adopts an existing held mouse press for `button` without emitting a duplicate mouseDown,
    /// enforcing sub-millisecond non-blocking guards and updating pointer position via drag.
    /// Returns `nil` when `button` is not currently held with a live press owner.
    func adoptHeldMouseDown(
        at point: CGPoint,
        button: CGMouseButton = .left,
        frame: Observation? = nil
    ) throws -> UUID? {
        guard let existing = heldState.primaryHeldPress,
              existing.button == button,
              let owner = existing.owner else {
            return nil
        }
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
            throw DiveError("安全输入已开启，无法继续。")
        }
        if let frame {
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !frame.limitedSharing else {
                    throw DiveError("此窗口没有可共享画面，未继续拖动。")
                }
                guard !frame.ax.secure else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            try ensureDragTargetAlive(pid: frame.pid)
        }
        guard heldState.ownsPress(button, owner: owner) else {
            return nil
        }
        try postHeldPointerUpdate(to: point, button: button, frame: frame)
        return owner
    }

    /// Fast single-step pointer update (`.leftMouseDragged`/matching drag when `button != nil`,
    /// or `.mouseMoved` when `button == nil`) with zero 180ms hover sleep and zero AX IPC in the 20Hz loop.
    func postHeldPointerUpdate(
        to target: CGPoint,
        button: CGMouseButton?,
        frame: Observation? = nil
    ) throws {
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
            throw DiveError("安全输入已开启，无法继续。")
        }
        let clamped: CGPoint
        if let frame {
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !frame.limitedSharing else {
                    throw DiveError("此窗口没有可共享画面，未派发指针更新。")
                }
                guard !frame.ax.secure else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            try ensureDragTargetAlive(pid: frame.pid)
            clamped = DisplayGeometry.clampQuartzPoint(target, to: frame.bounds)
        } else {
            clamped = target
        }

        if let button {
            let spec = Self.mouseTypes(for: button)
            let (ev, payload) = mouseEvent(spec.drag, clamped, button: spec.button, buttonNumber: spec.number, count: 1)
            try post(ev, payload: payload)
            heldState.updateMouseLocation(clamped)
        } else {
            let (ev, payload) = mouseEvent(.mouseMoved, clamped)
            try post(ev, payload: payload)
        }
    }

    @discardableResult
    func dispatchMouseDown(
        at point: CGPoint,
        button: CGMouseButton = .left,
        frame: Observation? = nil
    ) throws -> UUID {
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
            throw DiveError("安全输入已开启，无法继续。")
        }
        guard !held else {
            throw DiveError("按键或鼠标仍被按住，未派发操作。")
        }
        let clamped: CGPoint
        if let frame {
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !frame.limitedSharing else {
                    throw DiveError("此窗口没有可共享画面，未派发鼠标按下。")
                }
                guard !frame.ax.secure else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            try ensureDragTargetAlive(pid: frame.pid)
            clamped = DisplayGeometry.clampQuartzPoint(point, to: frame.bounds)
        } else {
            clamped = point
        }
        let spec = Self.mouseTypes(for: button)
        let (moveEv, movePayload) = mouseEvent(.mouseMoved, clamped)
        try post(moveEv, payload: movePayload)
        let (downEv, downPayload) = mouseEvent(spec.down, clamped, button: spec.button, buttonNumber: spec.number, count: 1)
        try post(downEv, payload: downPayload)
        return heldState.recordMouseDown(spec.button, at: clamped)
    }

    @discardableResult
    func dispatchMouseUp(
        at point: CGPoint? = nil,
        button: CGMouseButton? = nil,
        owner: UUID? = nil,
        frame: Observation? = nil
    ) throws -> Bool {
        let resolvedButton = button ?? heldState.primaryHeldButton ?? .left
        let rawTarget = point ?? heldState.primaryHeldLocation ?? CGEvent(source: nil)?.location ?? frame?.bounds.center ?? .zero
        let clamped = frame.map { DisplayGeometry.clampQuartzPoint(rawTarget, to: $0.bounds) } ?? rawTarget
        if let owner {
            guard heldState.takePress(resolvedButton, owner: owner) else { return false }
        } else {
            heldState.recordMouseUp(resolvedButton)
        }
        let spec = Self.mouseTypes(for: resolvedButton)
        let (upEv, upPayload) = mouseEvent(spec.up, clamped, button: spec.button, buttonNumber: spec.number, count: 1)
        try post(upEv, payload: upPayload)
        return true
    }

    func dispatchMove(to target: CGPoint, frame: Observation? = nil) throws {
        try postHeldPointerUpdate(to: target, button: nil, frame: frame)
    }

    func dispatchDrag(to target: CGPoint, button: CGMouseButton = .left, frame: Observation? = nil) throws {
        try postHeldPointerUpdate(to: target, button: button, frame: frame)
    }

    func postHeldMove(to target: CGPoint, button: CGMouseButton? = nil, frame: Observation? = nil) throws {
        try postHeldPointerUpdate(to: target, button: button ?? heldState.primaryHeldButton, frame: frame)
    }

    private struct ExternalMouseReleaseAbort: Error {}

    func moveSystem(_ p: CGPoint, frame: Observation) throws {
        guard !isolated else { return }
        try LiveDispatchGate.checkCommit()
        try DesktopCapture.ensure(frame)
        let (ev, payload) = mouseEvent(.mouseMoved, p)
        try post(ev, payload: payload)
    }

    func moveSystemDisplay(_ p: CGPoint) throws {
        guard !isolated else { return }
        let (ev, payload) = mouseEvent(.mouseMoved, p)
        try post(ev, payload: payload)
    }

    func performTransport(_ item: AXItem, in frame: Observation) async throws -> AXInspector.PressResult {
        try await preflight(frame, at: item.frame.center)
        return try inspector.pressTransport(item, in: frame)
    }

    private func resolveMoveTarget(_ a: Action, in bounds: CGRect, currentCursor: CGPoint?) throws -> CGPoint {
        if a.relative == true {
            let base = currentCursor ?? CGEvent(source: nil)?.location ?? bounds.center
            let dxPx = CGFloat(a.dx ?? 0) / 1000.0 * bounds.width
            let dyPx = CGFloat(a.dy ?? 0) / 1000.0 * bounds.height
            return DisplayGeometry.clampQuartzPoint(CGPoint(x: base.x + dxPx, y: base.y + dyPx), to: bounds)
        }
        guard let pt = a.point?.global(in: bounds) else {
            throw DiveError("未找到移动目标坐标。")
        }
        return DisplayGeometry.clampQuartzPoint(pt, to: bounds)
    }

    @discardableResult
    private func performMove(
        from currentCursor: CGPoint? = nil,
        to target: CGPoint,
        speed: Double?,
        bounds: CGRect,
        frame: Observation?,
        moveIndicator: (@MainActor @Sendable (CGPoint) -> Void)?,
        onGlide: ((_ from: CGPoint, _ to: CGPoint, _ durationMs: Int, _ stepSystem: (@MainActor (CGPoint) throws -> Void)?) async throws -> Void)? = nil
    ) async throws -> Bool {
        let start = currentCursor ?? CGEvent(source: nil)?.location ?? bounds.center
        let normDist = hypot(
            (target.x - start.x) / max(1, bounds.width),
            (target.y - start.y) / max(1, bounds.height)
        ) * 1000.0
        let route = CursorRoute(start: start, end: target)
        let durationMs: Int
        if let speed, speed > 0, normDist >= 1 {
            durationMs = min(1500, max(16, Int((normDist / speed * 1000.0).rounded())))
        } else if !heldState.hasHeldMouseButton, route.milliseconds > 0 {
            durationMs = route.duration(for: .fast)
        } else {
            durationMs = route.milliseconds
        }

        let heldPress = heldState.primaryHeldPress
        let activeButton = heldPress?.button
        let activeOwner = heldPress?.owner
        let generation = LiveDispatchGate.current?.generation
        func stillOwnsHeldButton() -> Bool {
            guard let activeButton else { return true }
            if let activeOwner {
                return heldState.ownsPress(activeButton, owner: activeOwner)
            }
            return heldState.primaryHeldButton == activeButton
        }
        func checkMotion() throws {
            if activeButton != nil { try LiveDispatchGate.checkDrag(since: generation) }
            else { try LiveDispatchGate.checkCommit() }
        }
        let moveType: CGEventType
        let moveBtn: CGMouseButton
        let moveBtnNum: UInt8
        switch activeButton {
        case .left: (moveType, moveBtn, moveBtnNum) = (.leftMouseDragged, .left, 0)
        case .right: (moveType, moveBtn, moveBtnNum) = (.rightMouseDragged, .right, 1)
        case .center: (moveType, moveBtn, moveBtnNum) = (.otherMouseDragged, .center, 2)
        default: (moveType, moveBtn, moveBtnNum) = (.mouseMoved, .left, 0)
        }

        var lastPoint = start
        var keepHeldOnExit = (activeButton == nil)
        defer {
            if !keepHeldOnExit, let activeButton {
                releaseOwnedButton(activeButton, owner: activeOwner, fallbackLocation: lastPoint)
            }
        }

        if durationMs > 0 {
            if let onGlide {
                do {
                    try await onGlide(start, target, durationMs) { p in
                        if activeButton != nil, !stillOwnsHeldButton() {
                            throw ExternalMouseReleaseAbort()
                        }
                        let clamped = DisplayGeometry.clampQuartzPoint(p, to: bounds)
                        if activeButton == nil, let frame {
                            try DesktopCapture.ensure(frame, point: clamped)
                        } else if let frame {
                            try ensureDragTargetAlive(pid: frame.pid)
                        }
                        if !isolated || activeButton != nil {
                            try checkMotion()
                            if activeButton != nil, !stillOwnsHeldButton() {
                                throw ExternalMouseReleaseAbort()
                            }
                            let (ev, payload) = mouseEvent(moveType, clamped, button: moveBtn, buttonNumber: moveBtnNum)
                            try post(ev, payload: payload)
                        }
                        if activeButton != nil {
                            guard stillOwnsHeldButton() else {
                                throw ExternalMouseReleaseAbort()
                            }
                            heldState.updateMouseLocation(clamped)
                        }
                        lastPoint = clamped
                        moveIndicator?(clamped)
                    }
                } catch is ExternalMouseReleaseAbort {
                    keepHeldOnExit = true
                    return false
                }
                if activeButton != nil, !stillOwnsHeldButton() {
                    keepHeldOnExit = true
                    return false
                }
                if activeButton != nil {
                    heldState.updateMouseLocation(target)
                    lastPoint = target
                }
                if activeButton == nil || stillOwnsHeldButton() {
                    if let moveIndicator { await moveIndicator(target) }
                }
            } else {
                let steps = max(2, min(60, durationMs / 16))
                let glideRoute = CursorRoute(start: start, end: target)
                for i in 1...steps {
                    try Task.checkCancellation()
                    if activeButton != nil, !stillOwnsHeldButton() {
                        keepHeldOnExit = true
                        return false
                    }
                    let p = DisplayGeometry.clampQuartzPoint(glideRoute.point(at: Double(i) / Double(steps)), to: bounds)
                    if activeButton == nil, let frame {
                        try DesktopCapture.ensure(frame, point: p)
                    } else if let frame {
                        try ensureDragTargetAlive(pid: frame.pid)
                    }
                    if !isolated || activeButton != nil {
                        try checkMotion()
                        if activeButton != nil, !stillOwnsHeldButton() {
                            keepHeldOnExit = true
                            return false
                        }
                        let (ev, payload) = mouseEvent(moveType, p, button: moveBtn, buttonNumber: moveBtnNum)
                        try post(ev, payload: payload)
                    }
                    if activeButton != nil {
                        guard stillOwnsHeldButton() else {
                            keepHeldOnExit = true
                            return false
                        }
                        heldState.updateMouseLocation(p)
                    }
                    lastPoint = p
                    if let moveIndicator { await moveIndicator(p) }
                    if i < steps { try await Task.sleep(for: .milliseconds(max(1, durationMs / steps))) }
                }
            }
        } else {
            if activeButton != nil, !stillOwnsHeldButton() {
                keepHeldOnExit = true
                return false
            }
            let clampedTarget = DisplayGeometry.clampQuartzPoint(target, to: bounds)
            if activeButton == nil, let frame {
                try DesktopCapture.ensure(frame, point: clampedTarget)
            } else if let frame {
                try ensureDragTargetAlive(pid: frame.pid)
            }
            if !isolated || activeButton != nil {
                try checkMotion()
                if activeButton != nil, !stillOwnsHeldButton() {
                    keepHeldOnExit = true
                    return false
                }
                let (ev, payload) = mouseEvent(moveType, clampedTarget, button: moveBtn, buttonNumber: moveBtnNum)
                try post(ev, payload: payload)
            }
            if activeButton != nil {
                guard stillOwnsHeldButton() else {
                    keepHeldOnExit = true
                    return false
                }
                heldState.updateMouseLocation(clampedTarget)
            }
            lastPoint = clampedTarget
            if activeButton == nil || stillOwnsHeldButton() {
                if let moveIndicator { await moveIndicator(clampedTarget) }
            }
        }
        try await pacing.waitEffectiveQuietPeriod(.pointer)
        keepHeldOnExit = true
        return true
    }

    /// A click-through indicator has just been ordered out. WindowServer and
    /// the target's AX bridge can disagree for a frame. Re-read only, before
    /// any AX action or mouse event, with the same recipient and target.
    /// Universal stability predicate for lazily hydrated hover-animated cards (`none -> AXLink/AXButton`).
    /// Requires no conflicting prior AX target (`expected == nil`), two identical hitTest frames containing
    /// `point`, non-window control, and exclusion of top window navigation chrome for AXLink.
    static func canAcceptHydratedLink(expected: AXItem?, first: AXItem?, second: AXItem?, at point: CGPoint, bounds: CGRect) -> Bool {
        guard expected == nil, let first, let second,
              AXItem.sameHit(first, second),
              !second.windowControl,
              ["AXLink", "AXButton", "AXCell", "AXRow", "AXImage", "AXGroup"].contains(second.role),
              second.frame.insetBy(dx: -4, dy: -4).contains(point),
              !(second.role == "AXLink" && ClickRequest.navigationArea(point, bounds: bounds)) else {
            return false
        }
        return true
    }

    /// Belt-and-suspenders hydration probe predicate: admits `canAcceptHydratedLink` whenever
    /// `expected == nil`, even if `verifyLink` is nil, without weakening mismatched non-nil hit checks.
    static func shouldProbeHydratedLink(
        expected: AXItem?,
        first: AXItem?,
        second: AXItem?,
        at point: CGPoint,
        bounds: CGRect,
        verifyLinkProvided: Bool
    ) -> Bool {
        _ = verifyLinkProvided
        guard expected == nil,
              AXItem.sameHit(first, second),
              AXItem.controlHydrated(expected, second, at: point) else {
            return false
        }
        return canAcceptHydratedLink(expected: expected, first: first, second: second, at: point, bounds: bounds)
    }

    /// Magnetic small-control snap candidate selector: excludes secure/protected fields,
    /// ranks ALL small nearby AX items and requires a `>= 4pt` ambiguity margin BEFORE
    /// role/safety screening of `best.0` so nearby protected or window controls are never bypassed.
    static func magneticSmallControlSnap(
        clickPoint: CGPoint,
        fresh: AXItem?,
        items: [AXItem],
        preferAX: Bool
    ) -> AXItem? {
        guard fresh == nil || fresh?.canPress == false || ["AXWebArea", "AXGroup"].contains(fresh?.role ?? "") else {
            return nil
        }
        guard fresh?.isEditableInput != true else {
            return nil
        }
        guard fresh?.isSecureTextField != true, fresh?.isProtectedInput != true else {
            return nil
        }
        let smallRoles: Set<String> = [
            "AXButton", "AXTab", "AXMenuButton", "AXPopUpButton", "AXRadioButton", "AXCheckBox", "AXSwitch"
        ]
        let snapRadius: CGFloat = preferAX ? 12 : 9
        let maxDist: CGFloat = preferAX ? 16 : 12
        if items.contains(where: {
            ($0.isSecureTextField || $0.isProtectedInput)
                && $0.frame.insetBy(dx: -snapRadius, dy: -snapRadius).contains(clickPoint)
        }) {
            return nil
        }
        let candidates = items.compactMap { item -> (AXItem, CGFloat)? in
            guard item.frame.width >= 8, item.frame.width <= 72,
                  item.frame.height >= 8, item.frame.height <= 52 else { return nil }
            let expanded = item.frame.insetBy(dx: -snapRadius, dy: -snapRadius)
            guard expanded.contains(clickPoint) else { return nil }
            let dist = hypot(item.frame.midX - clickPoint.x, item.frame.midY - clickPoint.y)
            return dist <= maxDist ? (item, dist) : nil
        }.sorted { $0.1 < $1.1 }
        guard let best = candidates.first,
              candidates.count == 1 || candidates[1].1 - best.1 >= 4 else {
            return nil
        }
        let target = best.0
        guard !target.windowControl,
              !target.isSecureTextField,
              !target.isProtectedInput,
              target.canPress,
              smallRoles.contains(target.role) else {
            return nil
        }
        if items.contains(where: {
            ($0.isSecureTextField || $0.isProtectedInput) && $0.frame.intersects(target.frame)
        }) {
            return nil
        }
        return target
    }

    private struct RecheckOutcome {
        let hit: AXItem?
        let isHydratedLink: Bool
    }

    private func recheck(
        _ expected: AXItem?,
        at point: CGPoint,
        in frame: Observation,
        stage: String,
        verifyLink: (@MainActor @Sendable () async throws -> Bool)? = nil,
        report: (@MainActor @Sendable (String) -> Void)?
    ) async throws -> RecheckOutcome {
        let first = inspector.hitTest(pid: frame.pid, point: point)
        if AXItem.sameHit(expected, first) { return RecheckOutcome(hit: first, isHydratedLink: false) }
        let cause = stage + " " + AXItem.comparison(expected, first)
        try await Task.sleep(for: .milliseconds(35))
        try ready(frame, at: point)
        let second = inspector.hitTest(pid: frame.pid, point: point)
        if AXItem.sameHit(expected, second) {
            await report?(cause)
            return RecheckOutcome(hit: second, isHydratedLink: false)
        }
        let mismatch = TargetMoved.hitChanged(cause + " / " + AXItem.comparison(expected, second))
        let sameEditableRect: Bool = {
            if AXItem.sameHit(first, second) { return true }
            if let f = first, let s = second, f.isEditableInput, s.isEditableInput, f.frame.close(to: s.frame, tolerance: 6) {
                return true
            }
            return false
        }()
        if let second, second.isEditableInput,
           AXItem.controlHydrated(expected, second, at: point) {
            if sameEditableRect {
                try ready(frame, at: point)
                await report?("hydrated.input " + cause)
                return RecheckOutcome(hit: expected == nil ? nil : second, isHydratedLink: false)
            }
            try await Task.sleep(for: .milliseconds(25))
            try ready(frame, at: point)
            let third = inspector.hitTest(pid: frame.pid, point: point)
            if let third, third.isEditableInput, second.frame.close(to: third.frame, tolerance: 6) {
                await report?("hydrated.input " + cause)
                return RecheckOutcome(hit: expected == nil ? nil : third, isHydratedLink: false)
            }
        }
        let hydratedStableLink = Self.shouldProbeHydratedLink(
            expected: expected,
            first: first,
            second: second,
            at: point,
            bounds: frame.bounds,
            verifyLinkProvided: verifyLink != nil
        )
        if AXItem.sameHit(first, second),
           AXItem.controlHydrated(expected, second, at: point) {
            if let verifyLink, try await verifyLink() {
                try ready(frame, at: point)
                let last = inspector.hitTest(pid: frame.pid, point: point)
                guard AXItem.sameHit(last, second) || AXItem.sameHit(last, expected) else { throw mismatch }
                await report?("pixel " + cause)
                // The visible point and receiving window were verified, not the
                // lazily hydrated AX wrapper. Deliver real pixel click at `point`.
                return RecheckOutcome(hit: nil, isHydratedLink: hydratedStableLink || second?.role == "AXLink")
            }
            // Hover-animated / lazily hydrated web or Electron controls (`expected == nil -> stable AX target`):
            // admit across a 3rd probe in the same window even when `verifyLink == nil`, while keeping
            // mismatched non-nil hit checks strictly unchanged (`hydratedStableLink` requires `expected == nil`).
            if hydratedStableLink {
                try await Task.sleep(for: .milliseconds(25))
                try ready(frame, at: point)
                let third = inspector.hitTest(pid: frame.pid, point: point)
                if let third, !third.isProtectedInput, AXItem.sameHit(second, third), !third.windowControl,
                   third.frame.insetBy(dx: -4, dy: -4).contains(point) {
                    await report?("hydrated.link " + cause)
                    return RecheckOutcome(hit: nil, isHydratedLink: true)
                }
            }
        }
        throw mismatch
    }

    func perform(
        _ a: Action,
        frame: Observation,
        hit: AXItem?,
        preferAX: Bool = true,
        preservePoint: Bool = false,
        currentCursor: CGPoint? = nil,
        clickTiming: ClickTiming? = nil,
        verifyLink: (@MainActor @Sendable () async throws -> Bool)? = nil,
        reportRecheck: (@MainActor @Sendable (String) -> Void)? = nil,
        onGlide: ((_ from: CGPoint, _ to: CGPoint, _ durationMs: Int, _ stepSystem: (@MainActor (CGPoint) throws -> Void)?) async throws -> Void)? = nil,
        moveIndicator: (@MainActor @Sendable (CGPoint) -> Void)? = nil
    ) async throws -> String {
        let inputGeneration = LiveDispatchGate.current?.generation
        try Task.checkCancellation()
        try await pacing.waitIfNeeded()

        if a.kind == .release {
            releaseAllHeld()
            return "已释放所有按住的按键与鼠标"
        }

        let allowHeld = a.kind == .mouseUp
            || (a.kind == .move && heldState.hasHeldMouseButton)
            || (a.kind == .drag && heldState.primaryHeldButton == .left)
        if !allowHeld {
            for _ in 0..<15 {
                if !held { break }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        clickTiming?.mark(.wait)
        let point = try a.target(in: frame)
        if a.kind != .mouseUp {
            try await LiveDispatchGate.beforeInput(frame, at:point, since:inputGeneration)
        }
        let needsTextFocus = (a.kind == .text)
        // A changing results view can exceed one AX timeout. Retry only the
        // read, before any event, and never retry protected input.
        var protection: AXInspector.FocusProtection = TurboPrivacyPolicy.isPrivacyEnforced
            ? inspector.focusProtection(pid: frame.pid)
            : .clear
        if TurboPrivacyPolicy.isPrivacyEnforced && needsTextFocus {
            for delay in [45, 90] where protection == .unavailable {
                try await Task.sleep(for: .milliseconds(delay))
                try DesktopCapture.ensure(frame)
                protection = inspector.focusProtection(pid: frame.pid)
            }
        }
        try Task.checkCancellation()
        if a.kind == .mouseUp && heldState.hasHeldMouseButton {
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure, protection != .protected else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            try ensureDragTargetAlive(pid: frame.pid)
        } else {
            try await preflight(frame, at: allowHeld ? nil : point, protection: protection, allowHeld: allowHeld, requiresTextFocus: needsTextFocus)
        }
        clickTiming?.mark(.focus)

        switch a.kind {
        case .move:
            let wasHolding = heldState.hasHeldMouseButton
            let origin = heldState.primaryHeldLocation ?? currentCursor ?? CGEvent(source: nil)?.location
            let target = try resolveMoveTarget(a, in: frame.bounds, currentCursor: origin)
            let completed = try await performMove(from: origin, to: target, speed: a.speed, bounds: frame.bounds, frame: frame, moveIndicator: moveIndicator, onGlide: onGlide)
            if !completed {
                return "已由语音松开鼠标"
            }
            if !wasHolding, !heldState.hasHeldMouseButton, (!TurboPrivacyPolicy.isPrivacyEnforced || !frame.limitedSharing), a.relative != true {
                try await LiveDispatchGate.beforeInput(frame, at: target, since: inputGeneration)
                let saved = CGEvent(source: nil)?.location
                if shouldSyncHardwareCursor {
                    RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                    _ = CGWarpMouseCursorPosition(target)
                    _ = CGAssociateMouseAndMouseCursorPosition(1)
                }
                defer { restore(saved, after: target) }
                let (hoverEv, hoverPayload) = mouseEvent(.mouseMoved, target)
                try post(hoverEv, payload: hoverPayload)
                if virtualInput.isLiveHardware {
                    let moveHoverMs = SpeedProfile.current == .ultraFast ? 36 : 180
                    try? await Task.sleep(for: .milliseconds(moveHoverMs))
                }
            }
            if wasHolding || heldState.hasHeldMouseButton {
                return "已按住拖动指针到 (\(Int(target.x)), \(Int(target.y)))"
            }
            return "已悬停指针到 (\(Int(target.x)), \(Int(target.y)))"

        case .click, .clickElement:
            clickTelemetry.reset()
            guard var clickPoint = point else { throw DiveError("未找到点击位置。") }
            let canVerifyLink = (a.count ?? 1) == 1 && (a.button == nil || a.button?.lowercased() == "left")
            let recheckOutcome = try await recheck(hit, at: clickPoint, in: frame, stage: "prepress",
                                                   verifyLink: canVerifyLink ? verifyLink : nil, report: reportRecheck)
            var fresh = recheckOutcome.hit
            let isHydratedLink = recheckOutcome.isHydratedLink
            clickTiming?.mark(.hit)
            let addressed = frame.ax.items.first(where: { $0.id == a.id })
            if let addressed, let fresh, !AXItem.sameHit(addressed, fresh) {
                throw TargetMoved.hitChanged("address " + AXItem.comparison(addressed, fresh))
            }
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard hit?.isProtectedInput != true, fresh?.isProtectedInput != true,
                      addressed?.isProtectedInput != true else { throw DiveError("安全输入区域不可操作。") }
            }
            let effectiveLimitedSharing = TurboPrivacyPolicy.isPrivacyEnforced && frame.limitedSharing
            let buttonName = a.button?.lowercased() ?? "left"
            // Magnetic Small-Control Snap: when a visual click lands within snapRadius of a small pressable AX control
            // without directly hitting another pressable item, snap to its center after ambiguity + safety screening.
            var snappedSmallControl: AXItem? = nil
            if !preservePoint, a.kind == .click, (a.count ?? 1) == 1, buttonName == "left",
               let snapped = Self.magneticSmallControlSnap(
                clickPoint: clickPoint,
                fresh: fresh,
                items: frame.ax.items,
                preferAX: preferAX
               ) {
                let vetoedByLiveHit: Bool
                if virtualInput.isLiveHardware,
                   let snappedHit = inspector.hitTest(pid: frame.pid, point: snapped.frame.center) {
                    vetoedByLiveHit = snappedHit.isProtectedInput
                        || snappedHit.isSecureTextField
                        || snappedHit.windowControl
                        || snappedHit.isEditableInput
                } else {
                    vetoedByLiveHit = false
                }
                if !vetoedByLiveHit {
                    snappedSmallControl = snapped
                    clickPoint = snapped.frame.center
                    if preferAX { fresh = snapped }
                }
            }
            clickTiming?.recordResolvedTarget(
                point: clickPoint,
                hit: snappedSmallControl ?? fresh ?? addressed ?? hit
            )
            try await LiveDispatchGate.beforeInput(frame, at:clickPoint, since:inputGeneration)
            if preferAX, (a.count ?? 1) == 1, buttonName == "left", let item = fresh ?? addressed ?? snappedSmallControl {
                let isRowContainer = addressed.map { ["AXRow", "AXCell"].contains($0.role) } == true
                let editable = !isRowContainer && ["AXTextField", "AXSearchField", "AXTextArea", "AXComboBox"].contains(item.role)
                // Only short-circuit with AXFocus / AXPress when screen pixels are unavailable (`frame.limitedSharing`)
                // or when the model explicitly issued a semantic `clickElement` on a non-editable, non-link native control.
                // Coordinate clicks (`a.kind == .click`) and all editable inputs MUST receive real hardware-synced
                // `mouseMoved` + `leftMouseDown` + `leftMouseUp` events so Web DOM, Electron, React/Vue, Catalyst,
                // and native controls all activate reliably.
                if editable, effectiveLimitedSharing, frame.ax.focusedFrame?.close(to: item.frame) != true,
                   inspector.focusInput(item, at: clickPoint, pid: frame.pid) {
                    try await pacing.waitEffectiveQuietPeriod(.click)
                    return "已定位输入框，等待核对"
                }
                if !editable, item.canPress, item.role != "AXLink",
                   (a.kind == .clickElement || effectiveLimitedSharing) {
                    try DesktopCapture.ensure(frame, point: clickPoint)
                    onBeforeFirstSendEvent?()
                    switch inspector.press(pid: frame.pid, item: item, at: clickPoint) {
                    case .accepted:
                        try await pacing.waitEffectiveQuietPeriod(.click)
                        return "已调用控件，等待核对"
                    case .uncertain:
                        try await pacing.waitEffectiveQuietPeriod(.click)
                        return "已调用控件，系统响应超时。先核对新画面，不要重复点击"
                    case .notDispatched:
                        onResetNotDispatchedSendAttempt?()
                        if snappedSmallControl == nil, let expectedHit = fresh ?? hit {
                            _ = try await recheck(expectedHit, at: clickPoint, in: frame, stage: "fallback", report: reportRecheck)
                        }
                    }
                }
            }
            guard !effectiveLimitedSharing else { throw DiveError("此窗口没有可共享画面，未派发坐标点击。") }
            let spec = Self.mouseTypes(for: buttonName)
            try await preflight(frame, at: clickPoint)
            clickTiming?.mark(.beforeMove)
            try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
            let clicks = max(1, min(a.count ?? 1, 3))
            let ultraFast = SpeedProfile.current == .ultraFast
            let resolvedClickHit = snappedSmallControl ?? fresh ?? addressed ?? hit
            let needsWebRestoreMargin = isWebElectronOrSpreadsheet(
                frame,
                hit: resolvedClickHit
            )
            let fallbackPromoted = stealthFallbackCache.shouldUseStandardDwell(
                pid: frame.pid,
                windowID: frame.windowID,
                point: clickPoint
            )
            let isEditorBlurToButton = ["AXTextField", "AXTextArea", "AXSearchField"].contains(frame.ax.focusedRole)
                && resolvedClickHit?.role == "AXButton"
            let stealthEligible = StealthClickEligibility.isEligible(
                kind: a.kind,
                clicks: clicks,
                button: buttonName,
                isolated: isolated,
                shouldSyncHardwareCursor: shouldSyncHardwareCursor,
                hasHeldMouseButton: heldState.hasHeldMouseButton,
                hitRole: resolvedClickHit?.role,
                isHydratedLink: isHydratedLink,
                fallbackPromoted: fallbackPromoted,
                focusedRole: frame.ax.focusedRole,
                isEditorBlurToButton: isEditorBlurToButton
            )
            if ultraFast && stealthEligible && StealthClickEligibility.isPhysicalMouseStill() {
                try Task.checkCancellation()
                let shouldExtendNativeDwell = Self.shouldPreferExtendedNativeDwell(
                    bundle: frame.bundle,
                    resolvedHit: resolvedClickHit
                )
                let budget = StealthClickTimingBudget.budget(
                    isWebOrElectron: needsWebRestoreMargin,
                    fallbackPromoted: false,
                    preferExtendedNativeDwell: shouldExtendNativeDwell
                )
                let (moveEv, movePayload) = mouseEvent(.mouseMoved, clickPoint)
                let (downEv, downPayload) = mouseEvent(spec.down, clickPoint, button: spec.button, buttonNumber: spec.number, count: 1)
                let (upEv, upPayload) = mouseEvent(spec.up, clickPoint, button: spec.button, buttonNumber: spec.number, count: 1)
                let virtualInputRef = virtualInput
                let sendCallback = onBeforeFirstSendEvent
                let pulseGeneration = LiveDispatchGate.current?.generation
                _ = try await stealthPulseRunner.execute(
                    at: clickPoint,
                    budget: budget,
                    heldState: heldState,
                    expectedGeneration: pulseGeneration,
                    clickTiming: clickTiming,
                    onBeforeFirstSendEvent: sendCallback,
                    postMove: { _ = try virtualInputRef.post(moveEv, payload: movePayload) },
                    postDown: { _ = try virtualInputRef.post(downEv, payload: downPayload) },
                    postUp: { _ = try virtualInputRef.post(upEv, payload: upPayload) }
                )
                clickTelemetry.record(mode: budget.mode)
                return "系统点击并尝试还原指针，等待核对"
            }

            let useWebDwell = needsWebRestoreMargin || fallbackPromoted
            let isComboBoxClick = StealthClickEligibility.comboBoxRoles.contains(frame.ax.focusedRole)
                || resolvedClickHit.map { StealthClickEligibility.comboBoxRoles.contains($0.role) } == true
            let comboPostUpMs = Int(StealthClickEligibility.comboboxPostUpNs / 1_000_000)
            let hoverMs = ultraFast ? (useWebDwell ? 18 : 10) : 48
            let dwellMs = ultraFast ? (useWebDwell ? 24 : 18) : 58
            let postUpMs: Int
            if ultraFast {
                postUpMs = isComboBoxClick
                    ? comboPostUpMs
                    : (useWebDwell ? 16 : ((isolated && shouldSyncHardwareCursor) ? 6 : 0))
            } else {
                postUpMs = 85
            }
            let interClickMs = ultraFast ? (useWebDwell ? 45 : 40) : 75

            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            // Sync WindowServer hardware cursor during press/release, then silently warp back via CGWarpMouseCursorPosition
            // (which updates hardware cursor sprite WITHOUT posting `.mouseMoved`/`mouseleave`, preserving open popovers
            // while never hijacking the user's system mouse under `privatePointer`).
            if shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(clickPoint)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer {
                restore(
                    saved,
                    after: clickPoint,
                    syntheticButton: postedSyntheticButton,
                    timing: clickTiming
                )
            }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, clickPoint)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(hoverMs))
            clickTiming?.mark(.hover)
            for n in 1...clicks {
                try Task.checkCancellation()
                if n == 1 && !ultraFast {
                    try await preflight(frame, at: clickPoint)
                } else {
                    try ready(frame, at: clickPoint)
                }
                let (downEv, downPayload) = mouseEvent(spec.down, clickPoint, button: spec.button, buttonNumber: spec.number, count: n)
                let (upEv, upPayload) = mouseEvent(spec.up, clickPoint, button: spec.button, buttonNumber: spec.number, count: n)
                try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
                if n == 1 { onBeforeFirstSendEvent?() }
                postedSyntheticButton = spec.button
                try post(downEv, payload: downPayload)
                clickTiming?.mark(.beforeDown)
                let press = heldState.recordMouseDown(spec.button, at: clickPoint)
                var released = false
                defer {
                    if !released, heldState.takePress(spec.button, owner:press) {
                        _ = try? post(upEv, payload: upPayload)
                    }
                }
                try await Task.sleep(for: .milliseconds(dwellMs))
                guard heldState.takePress(spec.button, owner:press) else { throw LiveDispatchGate.InterruptedDrag() }
                try post(upEv, payload: upPayload)
                released = true
                clickTiming?.mark(.pressed)
                try await pacing.afterMouseUp(
                    final: n == clicks,
                    postUpMs: postUpMs,
                    interClickMs: interClickMs,
                    respectQuietPeriod: !ultraFast
                )
                clickTiming?.mark(.settle)
            }
            if clicks == 1 && buttonName == "left" {
                clickTelemetry.record(mode: .hoverPrimedWeb)
                clickTiming?.recordStealthDelivery(mode: .hoverPrimedWeb)
            }
            return isolated ? "系统点击并尝试还原指针，等待核对" : "系统点击，等待核对"

        case .mouseDown:
            guard let point else { throw DiveError("未找到按下坐标。") }
            guard !TurboPrivacyPolicy.isPrivacyEnforced || !frame.limitedSharing else { throw DiveError("此窗口没有可共享画面，未派发鼠标按下。") }
            let spec = Self.mouseTypes(for: a.button)
            try await LiveDispatchGate.beforeInput(frame, at: point, since: inputGeneration)
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(16))
            try ready(frame, at: point)
            let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: 1)
            try await LiveDispatchGate.beforeInput(frame, at: point, since: inputGeneration)
            onBeforeFirstSendEvent?()
            try post(downEv, payload: downPayload)
            heldState.recordMouseDown(spec.button, at: point)
            try await pacing.waitQuietPeriod(.pointer)
            return "已按下鼠标（\(a.button ?? "left")）"

        case .mouseUp:
            let resolvedButtonName: String = {
                if let explicit = a.button, !explicit.isEmpty { return explicit }
                if let heldBtn = heldState.primaryHeldButton { return Self.buttonName(for: heldBtn) }
                return "left"
            }()
            let spec = Self.mouseTypes(for: resolvedButtonName)
            let heldLoc = heldState.primaryHeldLocation
            let target = point.map { DisplayGeometry.clampQuartzPoint($0, to: frame.bounds) }
                ?? heldLoc
                ?? CGEvent(source: nil)?.location
                ?? frame.bounds.center
            if heldState.primaryHeldButton == spec.button,
               point != nil,
               let heldLoc,
               hypot(target.x - heldLoc.x, target.y - heldLoc.y) > 4 {
                let completed = try await performMove(
                    from: heldLoc,
                    to: target,
                    speed: a.speed,
                    bounds: frame.bounds,
                    frame: frame,
                    moveIndicator: moveIndicator,
                    onGlide: onGlide
                )
                if !completed || heldState.primaryHeldButton != spec.button {
                    return "已由语音松开鼠标"
                }
            }
            let (upEv, upPayload) = mouseEvent(spec.up, target, button: spec.button, buttonNumber: spec.number, count: 1)
            try post(upEv, payload: upPayload)
            heldState.recordMouseUp(spec.button)
            if let moveIndicator { await moveIndicator(target) }
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已松开鼠标（\(resolvedButtonName)）"

        case .confirm:
            guard let point else { throw DiveError("未找到长按确认坐标。") }
            guard !TurboPrivacyPolicy.isPrivacyEnforced || !frame.limitedSharing else { throw DiveError("此窗口没有可共享画面，未派发长按。") }
            let holdMs = max(1, min(10_000, a.ms ?? 400))
            let spec = Self.mouseTypes(for: a.button)
            try await LiveDispatchGate.beforeInput(frame, at: point, since: inputGeneration)
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: point, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(20))
            try ready(frame, at: point)
            let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: 1)
            let (upEv, upPayload) = mouseEvent(spec.up, point, button: spec.button, buttonNumber: spec.number, count: 1)
            try await LiveDispatchGate.beforeInput(frame, at: point, since: inputGeneration)
            onBeforeFirstSendEvent?()
            postedSyntheticButton = spec.button
            try post(downEv, payload: downPayload)
            let press = heldState.recordMouseDown(spec.button, at: point)
            defer {
                if heldState.takePress(spec.button, owner:press) {
                    _ = try? post(upEv, payload: upPayload)
                }
            }
            try await LiveDispatchGate.hold(milliseconds: holdMs)
            guard heldState.takePress(spec.button, owner:press) else { throw LiveDispatchGate.InterruptedDrag() }
            try post(upEv, payload: upPayload)
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已按住并确认 \(holdMs) 毫秒"

        case .scroll:
            let target = point ?? currentCursor ?? CGEvent(source: nil)?.location ?? frame.bounds.center
            let dx = max(-100_000, min(100_000, a.dx ?? 0))
            let dy = max(-100_000, min(100_000, a.dy ?? 0))
            let scroll = CGEvent(
                scrollWheelEvent2Source: origin,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(dy),
                wheel2: Int32(dx),
                wheel3: 0
            )
            scroll?.location = target
            let scrollPayload = HIDEventPayload(
                kind: .scrollWheel,
                location: target,
                scrollDeltaY: Int32(dy),
                scrollDeltaX: Int32(dx)
            )
            try await LiveDispatchGate.beforeInput(frame, at: target, since: inputGeneration)
            let saved = CGEvent(source: nil)?.location
            if shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(target)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer { restore(saved, after: target) }
            let ultraFastScroll = SpeedProfile.current == .ultraFast
            let scrollHoverMs = ultraFastScroll ? 4 : 22
            let scrollPostMs = ultraFastScroll ? 8 : 48
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, target)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(scrollHoverMs))
            try await preflight(frame, at: target)
            try await LiveDispatchGate.beforeInput(frame, at: target, since: inputGeneration)
            do {
                try post(scroll, payload: scrollPayload)
                try? await Task.sleep(for: .milliseconds(scrollPostMs))
            } catch {
                if inspector.scrollPage(pid: frame.pid, at: target, dx: dx, dy: dy) {
                    try await pacing.waitEffectiveQuietPeriod(.pointer)
                    return "已按页滚动"
                }
                throw error
            }
            try await pacing.waitEffectiveQuietPeriod(.pointer)
            return "已滚动"

        case .drag:
            guard let rawTo = a.to?.global(in: frame.bounds),
                  DesktopCapture.unobstructed(point: rawTo, frame: frame) else {
                throw DiveError("拖动终点不可用。")
            }
            let to = DisplayGeometry.clampQuartzPoint(rawTo, to: frame.bounds)
            let ms = max(60, a.duration_ms ?? 300)
            let n = max(3, ms / 14)

            if heldState.primaryHeldButton == .left {
                let heldPress = heldState.primaryHeldPress
                let heldOwner = heldPress?.owner
                let from = heldState.primaryHeldLocation ?? point ?? currentCursor ?? CGEvent(source: nil)?.location ?? frame.bounds.center
                var last = from
                let dragGeneration = LiveDispatchGate.current?.generation
                var keepHeldOnExit = false
                defer {
                    if !keepHeldOnExit {
                        releaseOwnedButton(.left, owner: heldOwner, fallbackLocation: last)
                    }
                }
                func stillHoldingLeft() -> Bool {
                    guard heldState.primaryHeldButton == .left else { return false }
                    if let heldOwner { return heldState.ownsPress(.left, owner: heldOwner) }
                    return true
                }
                for i in 1...n {
                    try await Task.sleep(for: .milliseconds(ms / n))
                    guard stillHoldingLeft() else {
                        keepHeldOnExit = true
                        return "已由语音松开鼠标"
                    }
                    try LiveDispatchGate.checkDrag(since: dragGeneration)
                    try ensureDragTargetAlive(pid: frame.pid)
                    guard stillHoldingLeft() else {
                        keepHeldOnExit = true
                        return "已由语音松开鼠标"
                    }
                    let t = CGFloat(i) / CGFloat(n), u = t * t * (3 - 2 * t)
                    let p = DisplayGeometry.clampQuartzPoint(
                        CGPoint(x: from.x + u * (to.x - from.x), y: from.y + u * (to.y - from.y)),
                        to: frame.bounds
                    )
                    let (dragEv, dragPayload) = mouseEvent(.leftMouseDragged, p)
                    try post(dragEv, payload: dragPayload)
                    heldState.updateMouseLocation(p)
                    last = p
                    if let moveIndicator { await moveIndicator(p) }
                }
                try await pacing.waitEffectiveQuietPeriod(.pointer)
                keepHeldOnExit = true
                return "已按住继续拖动"
            }

            guard let from = point else {
                throw DiveError("拖动终点不可用。")
            }
            var last = from
            try await LiveDispatchGate.beforeInput(frame, at: from, since: inputGeneration)
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: last, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, from)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(18))
            try ready(frame, at: from)
            let (downEv, downPayload) = mouseEvent(.leftMouseDown, from)
            try await LiveDispatchGate.beforeInput(frame, at: from, since: inputGeneration)
            try post(downEv, payload: downPayload)
            postedSyntheticButton = .left
            let press = heldState.recordMouseDown(.left, at: from)
            let dragGeneration = LiveDispatchGate.current?.generation
            func releaseDrag() {
                guard heldState.takePress(.left, owner:press) else { return }
                let (upEv, upPayload) = mouseEvent(.leftMouseUp, last)
                _ = try? post(upEv, payload: upPayload)
            }
            var dragging = true
            defer { if dragging { releaseDrag() } }
            for i in 1...n {
                try await Task.sleep(for: .milliseconds(ms / n))
                guard heldState.ownsPress(.left, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                try LiveDispatchGate.checkDrag(since: dragGeneration)
                try ensureDragTargetAlive(pid: frame.pid)
                guard heldState.ownsPress(.left, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                let t = CGFloat(i) / CGFloat(n), u = t * t * (3 - 2 * t)
                let p = DisplayGeometry.clampQuartzPoint(
                    CGPoint(x: from.x + u * (to.x - from.x), y: from.y + u * (to.y - from.y)),
                    to: frame.bounds
                )
                let (dragEv, dragPayload) = mouseEvent(.leftMouseDragged, p)
                try post(dragEv, payload: dragPayload)
                heldState.updateMouseLocation(p)
                last = p
                if let moveIndicator { await moveIndicator(p) }
            }
            guard heldState.ownsPress(.left, owner: press) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            releaseDrag()
            dragging = false
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已拖动"

        case .stroke:
            guard let rawUnits = a.points, rawUnits.count >= 2 else {
                throw DiveError("路径拖动坐标点不足。")
            }
            guard !TurboPrivacyPolicy.isPrivacyEnforced || !frame.limitedSharing else {
                throw DiveError("此窗口没有可共享画面，未派发路径拖动。")
            }
            let samples = Self.strokeSamples(rawUnits, in: frame.bounds, smooth: a.smooth ?? true)
            guard let startPt = samples.first, let endPt = samples.last, samples.count >= 2 else {
                throw DiveError("路径拖动采样失败。")
            }
            guard DesktopCapture.unobstructed(point: endPt, frame: frame) else {
                throw DiveError("路径拖动终点不可用。")
            }
            let spec = Self.mouseTypes(for: a.button)
            let ms = max(60, min(8000, a.duration_ms ?? 450))
            let holdEndMs = max(0, min(1000, a.hold_end_ms ?? 45))
            var last = startPt
            try await LiveDispatchGate.beforeInput(frame, at: startPt, since: inputGeneration)
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: last, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, startPt)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(18))
            try ready(frame, at: startPt)
            let (downEv, downPayload) = mouseEvent(spec.down, startPt, button: spec.button, buttonNumber: spec.number, count: 1)
            try await LiveDispatchGate.beforeInput(frame, at: startPt, since: inputGeneration)
            try post(downEv, payload: downPayload)
            postedSyntheticButton = spec.button
            let press = heldState.recordMouseDown(spec.button, at: startPt)
            let dragGeneration = LiveDispatchGate.current?.generation
            @discardableResult func releaseStroke() -> Bool {
                guard heldState.takePress(spec.button, owner: press) else { return false }
                let (upEv, upPayload) = mouseEvent(spec.up, last, button: spec.button, buttonNumber: spec.number, count: 1)
                do { try post(upEv, payload: upPayload); return true }
                catch { return false }
            }
            var dragging = true
            defer { if dragging { releaseStroke() } }
            // Dwell briefly after mouseDown to wake drag state machines in video/design editors.
            guard try await holdDrag(milliseconds: 26, since: dragGeneration, ownedPress: (spec.button, press)) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            let stepCount = samples.count - 1
            let loopStart = ContinuousClock.now
            for (idx, rawP) in samples.dropFirst().enumerated() {
                let targetInstant = loopStart + .microseconds(Int64(ms) * 1000 * Int64(idx + 1) / Int64(stepCount))
                let remaining = ContinuousClock.now.duration(to: targetInstant)
                if remaining > .zero {
                    try await Task.sleep(for: remaining)
                }
                guard heldState.ownsPress(spec.button, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                try LiveDispatchGate.checkDrag(since: dragGeneration)
                try ensureDragTargetAlive(pid: frame.pid)
                guard heldState.ownsPress(spec.button, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                let p = DisplayGeometry.clampQuartzPoint(rawP, to: frame.bounds)
                let (dragEv, dragPayload) = mouseEvent(spec.drag, p, button: spec.button, buttonNumber: spec.number, count: 1)
                try post(dragEv, payload: dragPayload)
                heldState.updateMouseLocation(p)
                last = p
                if let moveIndicator { await moveIndicator(p) }
            }
            // Hold at the final point so timeline magnetic snap / highlight settles before mouseUp.
            guard heldState.ownsPress(spec.button, owner: press),
                  try await holdDrag(milliseconds: holdEndMs, since: dragGeneration, ownedPress: (spec.button, press)) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            if releaseStroke() { strokeReceipt?.completed = samples }
            dragging = false
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已完成路径拖动"

        case .key:
            try await performKeyHold(keys: a.keys ?? [], holdMs: a.hold_ms, frame: frame, since: inputGeneration)
            return "已派发按键，等待核对"

        case .text:
            guard let rawText = a.text else { throw DiveError("没有要输入的文字。") }
            let normalizedText = Self.normalizeCalculatorMathText(rawText, bundle: frame.bundle)
            guard !normalizedText.contains(where: { $0.isNewline || $0 == "\u{2028}" || $0 == "\u{2029}" }),
                  !normalizedText.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw DiveError("输入文本包含非法换行控制字符，已阻止发送。")
            }
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure else {
                    throw DiveError("安全输入已开启，无法继续。")
                }
            }
            let hoistPreflight = SpeedProfile.current == .ultraFast
            if Self.shouldUseNonEditablePerKeyDispatch(normalizedText: normalizedText, in: frame) {
                let scalars = Self.nonEditablePerKeyScalars(
                    from: normalizedText,
                    stripFormattingSpaces: true
                )
                var keyEntries = [(scalar: Unicode.Scalar, spec: (code: CGKeyCode, flags: CGEventFlags))]()
                keyEntries.reserveCapacity(scalars.count)
                for scalar in scalars {
                    guard let spec = Self.nonEditableASCIIKeySpec(for: scalar, preferNumericKeypad: true) else {
                        throw DiveError("输入文本包含非法控制字符，已阻止发送。")
                    }
                    keyEntries.append((scalar: scalar, spec: spec))
                }
                if hoistPreflight {
                    try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
                    try ready(frame, requiresTextFocus: true)
                    try LiveDispatchGate.checkCommit()
                }
                for (index, entry) in keyEntries.enumerated() {
                    // Set modifier flags on keyDown alongside 1-char Unicode and clear aggregate
                    // flags (`upFlags: []`) on keyUp; never emit standalone flagsChanged(kVK_Shift)
                    // taps that toggle IME state.
                    let pair = try keyPair(
                        entry.spec.code,
                        flags: entry.spec.flags,
                        chars: [UInt16(entry.scalar.value)],
                        upFlags: []
                    )
                    do {
                        if hoistPreflight {
                            if index == 0 {
                                try LiveDispatchGate.checkCommit()
                            } else {
                                guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                                      (!TurboPrivacyPolicy.isPrivacyEnforced || !frame.ax.secure) else {
                                    throw DiveError("检测到安全输入，已中止键入。")
                                }
                                guard !AudioInputGuard.shared.isScreenLocked else {
                                    throw DiveError("屏幕已锁定，已中止键入。")
                                }
                                guard !held else {
                                    throw DiveError("按键或鼠标仍被按住，未派发操作。")
                                }
                                if virtualInput.isLiveHardware && frame.pid > 0 {
                                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                                    guard front == frame.pid || (frame.isIsolatedUnderlay && front == getpid()) else {
                                        throw TargetMoved.beforeDispatch
                                    }
                                }
                                if let inputGeneration, let gate = LiveDispatchGate.current, gate.generation != inputGeneration {
                                    throw TargetMoved.beforeDispatch
                                }
                                try LiveDispatchGate.checkCommit()
                            }
                        } else {
                            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
                            try ready(frame, requiresTextFocus: true)
                            try LiveDispatchGate.checkCommit()
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if index > 0 {
                            throw PartialTextInterruptedError(
                                dispatchedChars: index,
                                totalChars: keyEntries.count,
                                dispatchedSegments: index,
                                totalSegments: keyEntries.count
                            )
                        }
                        throw error
                    }
                    if index == 0 { onBeforeFirstSendEvent?() }
                    try post(pair.0, frame)
                    try post(pair.1, frame)
                    if index + 1 < keyEntries.count {
                        do {
                            try await Task.sleep(for: .milliseconds(2))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw PartialTextInterruptedError(
                                dispatchedChars: index + 1,
                                totalChars: keyEntries.count,
                                dispatchedSegments: index + 1,
                                totalSegments: keyEntries.count
                            )
                        }
                    }
                }
                try await pacing.waitEffectiveQuietPeriod(.keyboard)
                return "已输入 \(normalizedText.count) 个字符，等待核对"
            }

            let desktopText = DesktopText(textEventMilliseconds: pacing.config.textEventMilliseconds)
            let parts = desktopText.segments(for: normalizedText)
            let delay = desktopText.chunkDelay
            if hoistPreflight {
                try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
                try ready(frame, requiresTextFocus: true)
            }
            for (index, chars) in parts.enumerated() {
                let pair = try keyPair(0, chars: chars)
                do {
                    if hoistPreflight {
                        if index > 0 {
                            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else {
                                throw DiveError("检测到安全输入，已中止键入。")
                            }
                            if let inputGeneration, let gate = LiveDispatchGate.current, gate.generation != inputGeneration {
                                throw TargetMoved.beforeDispatch
                            }
                            try LiveDispatchGate.checkCommit()
                        }
                    } else {
                        try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
                        try ready(frame, requiresTextFocus: true)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if index > 0 {
                        let dispatchedSegments = index
                        let dispatchedChars = String(decoding: parts.prefix(dispatchedSegments).joined(), as: UTF16.self).count
                        let totalChars = normalizedText.count
                        throw PartialTextInterruptedError(
                            dispatchedChars: min(dispatchedChars, totalChars),
                            totalChars: totalChars,
                            dispatchedSegments: dispatchedSegments,
                            totalSegments: parts.count
                        )
                    }
                    throw error
                }
                if index == 0 { onBeforeFirstSendEvent?() }
                try post(pair.0, frame)
                try post(pair.1, frame)
                if index + 1 < parts.count, delay > .zero {
                    do {
                        try await Task.sleep(for: delay)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        let dispatchedSegments = index + 1
                        let dispatchedChars = String(decoding: parts.prefix(dispatchedSegments).joined(), as: UTF16.self).count
                        let totalChars = normalizedText.count
                        throw PartialTextInterruptedError(
                            dispatchedChars: min(dispatchedChars, totalChars),
                            totalChars: totalChars,
                            dispatchedSegments: dispatchedSegments,
                            totalSegments: parts.count
                        )
                    }
                }
            }
            try await pacing.waitEffectiveQuietPeriod(.keyboard)
            return "已输入 \(normalizedText.count) 个字符，等待核对"

        case .pasteText:
            guard let text = a.text, !text.isEmpty else {
                throw DiveError("缺少要粘贴的文本内容。")
            }
            return try await performPasteText(
                text: text,
                at: point,
                clearFirst: a.clearFirst ?? false,
                frame: frame,
                since: inputGeneration
            )

        case .pasteTable:
            let includeHeaders = a.includeHeaders ?? true
            let tsv: String
            let html: String
            if let rows = a.rows, !rows.isEmpty {
                tsv = PasteboardBulkPaster.serializeTSV(rows: rows, headers: nil, includeHeaders: includeHeaders)
                html = PasteboardBulkPaster.serializeHTMLTable(rows: rows, headers: nil, includeHeaders: includeHeaders)
            } else if let rawTSV = a.tsv, !rawTSV.isEmpty {
                let parsedRows = PasteboardBulkPaster.parseTSV(rawTSV)
                tsv = PasteboardBulkPaster.serializeTSV(rows: parsedRows, headers: nil, includeHeaders: includeHeaders)
                html = PasteboardBulkPaster.serializeHTMLTable(rows: parsedRows, headers: nil, includeHeaders: includeHeaders)
            } else {
                throw DiveError("缺少要粘贴的表格内容。")
            }
            return try await performPasteTable(
                tsv: tsv,
                html: html,
                at: point,
                frame: frame,
                since: inputGeneration
            )

        default:
            throw DiveError("该动作不允许直接派发。")
        }
    }

    /// Pastes multiline UTF-8 text atomically via `PasteboardBulkPaster` + `CMD+V`
    /// with optional single-click positioning and optional `CMD+A` clear-first.
    @discardableResult
    func performPasteText(
        text: String,
        at point: CGPoint? = nil,
        clearFirst: Bool = false,
        frame: Observation,
        paster: PasteboardBulkPaster = .shared,
        since inputGeneration: UInt64? = LiveDispatchGate.current?.generation
    ) async throws -> String {
        try Task.checkCancellation()
        try await pacing.waitIfNeeded()
        if virtualInput.isLiveHardware {
            for _ in 0..<15 {
                if !held { break }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure else {
                throw DiveError("安全输入已开启，无法继续。")
            }
        }
        let clampedPoint = point.map { DisplayGeometry.clampQuartzPoint($0, to: frame.bounds) }
        try readyForBulkPaste(frame, at: clampedPoint)
        guard !text.isEmpty else {
            throw DiveError("缺少要粘贴的文本内容。")
        }

        var sentFirstEvent = false
        if let clickPoint = clampedPoint {
            try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
            if virtualInput.isLiveHardware {
                try await preflight(frame, at: clickPoint)
            }
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            if shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(clickPoint)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer { restore(saved, after: clickPoint, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, clickPoint)
            try post(moveEv, payload: movePayload)
            let hoverMs = SpeedProfile.current == .ultraFast ? 18 : 30
            try await Task.sleep(for: .milliseconds(hoverMs))
            try readyForBulkPaste(frame, at: clickPoint)
            try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
            let (downEv, downPayload) = mouseEvent(.leftMouseDown, clickPoint, button: .left, buttonNumber: 0, count: 1)
            let (upEv, upPayload) = mouseEvent(.leftMouseUp, clickPoint, button: .left, buttonNumber: 0, count: 1)
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            postedSyntheticButton = .left
            try post(downEv, payload: downPayload)
            let press = heldState.recordMouseDown(.left, at: clickPoint)
            var released = false
            defer {
                if !released, heldState.takePress(.left, owner: press) {
                    _ = try? post(upEv, payload: upPayload)
                }
            }
            try await Task.sleep(for: .milliseconds(24))
            guard heldState.takePress(.left, owner: press) else { throw LiveDispatchGate.InterruptedDrag() }
            try post(upEv, payload: upPayload)
            released = true
            try await Task.sleep(for: .milliseconds(20))
        }

        if clearFirst {
            try readyForBulkPaste(frame, at: nil)
            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
            let selectAllEvents = try shortcutEvents(["CMD", "A"])
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            for ev in selectAllEvents { try post(ev) }
            try await Task.sleep(for: .milliseconds(16))
        }

        let pasteEvents = try shortcutEvents(["CMD", "V"])
        _ = try await paster.pasteText(text) {
            try readyForBulkPaste(frame, at: nil)
            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            for ev in pasteEvents { try post(ev) }
        }
        try await pacing.waitEffectiveQuietPeriod(.keyboard)
        return "已整段粘贴 \(text.count) 个字符，等待核对"
    }

    /// Pastes a structured table (TSV + HTML) atomically via `PasteboardBulkPaster` + `CMD+V`.
    /// When `point` is provided, performs a single click (`count = 1`, never `2`) with
    /// `20ms` hover + `24ms` dwell + `35ms` settle to place spreadsheet grids in Cell Selection Mode.
    /// When `point` is nil and `frame.ax.focusedRole` is `AXTextField` or `AXTextArea`, sends `ESC` + `18ms`
    /// first to exit in-cell edit mode before pasting.
    @discardableResult
    func performPasteTable(
        tsv: String,
        html: String,
        at point: CGPoint? = nil,
        frame: Observation,
        paster: PasteboardBulkPaster = .shared,
        since inputGeneration: UInt64? = LiveDispatchGate.current?.generation
    ) async throws -> String {
        try Task.checkCancellation()
        try await pacing.waitIfNeeded()
        if virtualInput.isLiveHardware {
            for _ in 0..<15 {
                if !held { break }
                try await Task.sleep(for: .milliseconds(40))
            }
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !frame.ax.secure else {
                throw DiveError("安全输入已开启，无法继续。")
            }
        }
        let clampedPoint = point.map { DisplayGeometry.clampQuartzPoint($0, to: frame.bounds) }
        try readyForBulkPaste(frame, at: clampedPoint)
        guard !tsv.isEmpty else {
            throw DiveError("缺少要粘贴的表格内容。")
        }

        var sentFirstEvent = false
        if let clickPoint = clampedPoint {
            try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
            if virtualInput.isLiveHardware {
                try await preflight(frame, at: clickPoint)
            }
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            if shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(clickPoint)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer { restore(saved, after: clickPoint, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, clickPoint)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(20))
            try readyForBulkPaste(frame, at: clickPoint)
            try await LiveDispatchGate.beforeInput(frame, at: clickPoint, since: inputGeneration)
            let (downEv, downPayload) = mouseEvent(.leftMouseDown, clickPoint, button: .left, buttonNumber: 0, count: 1)
            let (upEv, upPayload) = mouseEvent(.leftMouseUp, clickPoint, button: .left, buttonNumber: 0, count: 1)
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            postedSyntheticButton = .left
            try post(downEv, payload: downPayload)
            let press = heldState.recordMouseDown(.left, at: clickPoint)
            var released = false
            defer {
                if !released, heldState.takePress(.left, owner: press) {
                    _ = try? post(upEv, payload: upPayload)
                }
            }
            try await Task.sleep(for: .milliseconds(24))
            guard heldState.takePress(.left, owner: press) else { throw LiveDispatchGate.InterruptedDrag() }
            try post(upEv, payload: upPayload)
            released = true
            try await Task.sleep(for: .milliseconds(35))
        } else if frame.ax.focusedRole == "AXTextField" || frame.ax.focusedRole == "AXTextArea" {
            try readyForBulkPaste(frame, at: nil)
            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
            let escEvents = try shortcutEvents(["ESC"])
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            for ev in escEvents { try post(ev) }
            try await Task.sleep(for: .milliseconds(18))
        }

        let pasteEvents = try shortcutEvents(["CMD", "V"])
        _ = try await paster.pasteTable(tsv: tsv, html: html) {
            try readyForBulkPaste(frame, at: nil)
            try await LiveDispatchGate.beforeInput(frame, at: nil, since: inputGeneration)
            if !sentFirstEvent {
                onBeforeFirstSendEvent?()
                sentFirstEvent = true
            }
            for ev in pasteEvents { try post(ev) }
        }
        try await pacing.waitEffectiveQuietPeriod(.keyboard)
        return "已整表粘贴，等待核对"
    }

    @discardableResult
    func performPasteTable(
        rows: [[String]],
        headers: [String]? = nil,
        includeHeaders: Bool = true,
        at point: CGPoint? = nil,
        frame: Observation,
        paster: PasteboardBulkPaster = .shared,
        since inputGeneration: UInt64? = LiveDispatchGate.current?.generation
    ) async throws -> String {
        let tsv = PasteboardBulkPaster.serializeTSV(rows: rows, headers: headers, includeHeaders: includeHeaders)
        let html = PasteboardBulkPaster.serializeHTMLTable(rows: rows, headers: headers, includeHeaders: includeHeaders)
        return try await performPasteTable(
            tsv: tsv,
            html: html,
            at: point,
            frame: frame,
            paster: paster,
            since: inputGeneration
        )
    }

    /// Full-display 1:1 execution path for WebRTC H.264 sessions.
    /// Coordinates `[0..1000]` map directly onto the captured `displayBounds` (Quartz top-left origin)
    /// while preserving Secure Input blocking, held-key protection, AXPress-first, and balanced events.
    func performOnDisplay(
        _ a: Action,
        displayBounds: CGRect,
        ax: AXContext,
        pid: pid_t,
        currentCursor: CGPoint? = nil,
        onGlide: ((_ from: CGPoint, _ to: CGPoint, _ durationMs: Int, _ stepSystem: (@MainActor (CGPoint) throws -> Void)?) async throws -> Void)? = nil,
        moveIndicator: (@MainActor @Sendable (CGPoint) -> Void)? = nil
    ) async throws -> String {
        try Task.checkCancellation()
        try await pacing.waitIfNeeded()
        guard AXIsProcessTrusted() else { throw DiveError("需要辅助功能权限才能执行桌面操作。") }

        if a.kind == .release {
            releaseAllHeld()
            return "已释放所有按住的按键与鼠标"
        }

        let allowHeld = a.kind == .mouseUp
            || (a.kind == .move && heldState.hasHeldMouseButton)
            || (a.kind == .drag && heldState.primaryHeldButton == .left)
        if !allowHeld {
            for _ in 0..<15 {
                if !held { break }
                try await Task.sleep(for: .milliseconds(40))
            }
            try Task.checkCancellation()
            guard !held else { throw DiveError("按键或鼠标仍被按住，未派发操作。") }
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !ax.secure, inspector.focusProtection(pid: pid) != .protected else {
                throw DiveError("安全输入已开启，无法继续。")
            }
        }

        func resolvePoint() throws -> CGPoint? {
            if let id = a.id {
                guard let item = ax.items.first(where: { $0.id == id }) else {
                    throw DiveError("控件 #\(id) 已失效，请根据最新视频画面重新定位。")
                }
                return item.frame.center
            }
            return a.point?.global(in: displayBounds)
        }

        let point = try resolvePoint()
        switch a.kind {
        case .move:
            let wasHolding = heldState.hasHeldMouseButton
            let origin = heldState.primaryHeldLocation ?? currentCursor ?? CGEvent(source: nil)?.location
            let target = try resolveMoveTarget(a, in: displayBounds, currentCursor: origin)
            let completed = try await performMove(from: origin, to: target, speed: a.speed, bounds: displayBounds, frame: nil, moveIndicator: moveIndicator, onGlide: onGlide)
            if !completed {
                return "已由语音松开鼠标"
            }
            if wasHolding || heldState.hasHeldMouseButton {
                return "已按住拖动指针到 (\(Int(target.x)), \(Int(target.y)))"
            }
            return "已移动指针到 (\(Int(target.x)), \(Int(target.y)))"

        case .click, .clickElement:
            clickTelemetry.reset()
            guard let point else { throw DiveError("未找到点击坐标。") }
            let buttonName = a.button?.lowercased() ?? "left"
            var resolvedDisplayHit: AXItem? = a.id.flatMap { id in ax.items.first(where: { $0.id == id }) }
            if a.kind == .clickElement, (a.count ?? 1) == 1, buttonName == "left",
               let candidate = resolvedDisplayHit ?? inspector.hitTest(pid: pid, point: point) {
                resolvedDisplayHit = candidate
                if candidate.canPress, candidate.role != "AXLink",
                   ["AXButton", "AXRadioButton", "AXCheckBox", "AXTab", "AXSwitch", "AXMenuItem"].contains(candidate.role) {
                    switch inspector.press(pid: pid, item: candidate, at: point) {
                    case .accepted:
                        try await pacing.waitEffectiveQuietPeriod(.click)
                        return "已通过 AX 调用控件"
                    case .uncertain:
                        try await pacing.waitEffectiveQuietPeriod(.click)
                        return "已调用控件，等待画面确认"
                    case .notDispatched: break
                    }
                }
            }
            if resolvedDisplayHit == nil {
                resolvedDisplayHit = ax.items.first(where: {
                    (StealthClickEligibility.menuTrackingRoles.contains($0.role)
                        || StealthClickEligibility.comboBoxRoles.contains($0.role)) && $0.frame.contains(point)
                }) ?? ax.items.first(where: {
                    ($0.role == "AXLink" || $0.role == "AXWebArea") && $0.frame.contains(point)
                }) ?? ax.items.first(where: {
                    Self.extendedNativeDwellControlRoles.contains($0.role) && $0.frame.contains(point)
                })
            }
            let spec = Self.mouseTypes(for: buttonName)
            let clicks = max(1, min(a.count ?? 1, 3))
            let ultraFastDisp = SpeedProfile.current == .ultraFast
            let displayBundle = pid > 0 ? (NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "") : ""
            let isWebDisp = isWebElectronOrSpreadsheet(bundle: displayBundle, ax: ax, hit: resolvedDisplayHit)
            let fallbackPromotedDisp = stealthFallbackCache.shouldUseStandardDwell(
                pid: pid,
                windowID: 0,
                point: point
            )
            let isEditorBlurToButtonDisp = ["AXTextField", "AXTextArea", "AXSearchField"].contains(ax.focusedRole)
                && resolvedDisplayHit?.role == "AXButton"
            let stealthEligibleDisp = StealthClickEligibility.isEligible(
                kind: a.kind,
                clicks: clicks,
                button: buttonName,
                isolated: isolated,
                shouldSyncHardwareCursor: shouldSyncHardwareCursor,
                hasHeldMouseButton: heldState.hasHeldMouseButton,
                hitRole: resolvedDisplayHit?.role,
                isHydratedLink: false,
                fallbackPromoted: fallbackPromotedDisp,
                focusedRole: ax.focusedRole,
                isEditorBlurToButton: isEditorBlurToButtonDisp
            )
            if ultraFastDisp && stealthEligibleDisp && StealthClickEligibility.isPhysicalMouseStill() {
                let shouldExtendNativeDwellDisp = Self.shouldPreferExtendedNativeDwell(
                    bundle: displayBundle,
                    resolvedHit: resolvedDisplayHit
                )
                let budget = StealthClickTimingBudget.budget(
                    isWebOrElectron: isWebDisp,
                    fallbackPromoted: false,
                    preferExtendedNativeDwell: shouldExtendNativeDwellDisp
                )
                let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
                let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: 1)
                let (upEv, upPayload) = mouseEvent(spec.up, point, button: spec.button, buttonNumber: spec.number, count: 1)
                let virtualInputRef = virtualInput
                let sendCallback = onBeforeFirstSendEvent
                let pulseGeneration = LiveDispatchGate.current?.generation
                _ = try await stealthPulseRunner.execute(
                    at: point,
                    budget: budget,
                    heldState: heldState,
                    expectedGeneration: pulseGeneration,
                    clickTiming: nil,
                    onBeforeFirstSendEvent: sendCallback,
                    postMove: { _ = try virtualInputRef.post(moveEv, payload: movePayload) },
                    postDown: { _ = try virtualInputRef.post(downEv, payload: downPayload) },
                    postUp: { _ = try virtualInputRef.post(upEv, payload: upPayload) }
                )
                clickTelemetry.record(mode: budget.mode)
                return "已完成点击 (\(Int(point.x)), \(Int(point.y)))"
            }

            let useWebDwellDisp = isWebDisp || fallbackPromotedDisp
            let isComboBoxDisp = StealthClickEligibility.comboBoxRoles.contains(ax.focusedRole)
                || resolvedDisplayHit.map { StealthClickEligibility.comboBoxRoles.contains($0.role) } == true
            let comboPostUpDispMs = Int(StealthClickEligibility.comboboxPostUpNs / 1_000_000)
            let hoverDispMs = ultraFastDisp ? (useWebDwellDisp ? 18 : 10) : 48
            let dwellDispMs = ultraFastDisp ? (useWebDwellDisp ? 24 : 18) : 58
            let postUpDispMs: Int
            if ultraFastDisp {
                postUpDispMs = isComboBoxDisp
                    ? comboPostUpDispMs
                    : (useWebDwellDisp ? 16 : ((isolated && shouldSyncHardwareCursor) ? 6 : 0))
            } else {
                postUpDispMs = 85
            }
            let interClickDispMs = ultraFastDisp ? (useWebDwellDisp ? 45 : 40) : 75

            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            if shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(point)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer { restore(saved, after: point, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(hoverDispMs))
            for n in 1...clicks {
                try Task.checkCancellation()
                let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: n)
                let (upEv, upPayload) = mouseEvent(spec.up, point, button: spec.button, buttonNumber: spec.number, count: n)
                postedSyntheticButton = spec.button
                try post(downEv, payload: downPayload)
                let press = heldState.recordMouseDown(spec.button, at: point)
                var released = false
                defer {
                    if !released, heldState.takePress(spec.button, owner:press) {
                        _ = try? post(upEv, payload: upPayload)
                    }
                }
                try await Task.sleep(for: .milliseconds(dwellDispMs))
                guard heldState.takePress(spec.button, owner:press) else { throw LiveDispatchGate.InterruptedDrag() }
                try post(upEv, payload: upPayload)
                released = true
                try await pacing.afterMouseUp(
                    final: n == clicks,
                    postUpMs: postUpDispMs,
                    interClickMs: interClickDispMs,
                    respectQuietPeriod: !ultraFastDisp
                )
            }
            if clicks == 1 && buttonName == "left" {
                clickTelemetry.record(mode: .hoverPrimedWeb)
            }
            return "已完成点击 (\(Int(point.x)), \(Int(point.y)))"

        case .mouseDown:
            guard let point else { throw DiveError("未找到按下坐标。") }
            let spec = Self.mouseTypes(for: a.button)
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(16))
            let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: 1)
            try post(downEv, payload: downPayload)
            heldState.recordMouseDown(spec.button, at: point)
            try await pacing.waitQuietPeriod(.pointer)
            return "已按下鼠标（\(a.button ?? "left")）"

        case .mouseUp:
            let resolvedButtonName: String = {
                if let explicit = a.button, !explicit.isEmpty { return explicit }
                if let heldBtn = heldState.primaryHeldButton { return Self.buttonName(for: heldBtn) }
                return "left"
            }()
            let spec = Self.mouseTypes(for: resolvedButtonName)
            let heldLoc = heldState.primaryHeldLocation
            let target = point.map { DisplayGeometry.clampQuartzPoint($0, to: displayBounds) }
                ?? heldLoc
                ?? CGEvent(source: nil)?.location
                ?? displayBounds.center
            if heldState.primaryHeldButton == spec.button,
               point != nil,
               let heldLoc,
               hypot(target.x - heldLoc.x, target.y - heldLoc.y) > 4 {
                let completed = try await performMove(
                    from: heldLoc,
                    to: target,
                    speed: a.speed,
                    bounds: displayBounds,
                    frame: nil,
                    moveIndicator: moveIndicator,
                    onGlide: onGlide
                )
                if !completed || heldState.primaryHeldButton != spec.button {
                    return "已由语音松开鼠标"
                }
            }
            let (upEv, upPayload) = mouseEvent(spec.up, target, button: spec.button, buttonNumber: spec.number, count: 1)
            try post(upEv, payload: upPayload)
            heldState.recordMouseUp(spec.button)
            if let moveIndicator { await moveIndicator(target) }
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已松开鼠标（\(resolvedButtonName)）"

        case .confirm:
            guard let point else { throw DiveError("未找到长按确认坐标。") }
            let holdMs = max(1, min(10_000, a.ms ?? 400))
            let spec = Self.mouseTypes(for: a.button)
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: point, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, point)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(16))
            let (downEv, downPayload) = mouseEvent(spec.down, point, button: spec.button, buttonNumber: spec.number, count: 1)
            let (upEv, upPayload) = mouseEvent(spec.up, point, button: spec.button, buttonNumber: spec.number, count: 1)
            try post(downEv, payload: downPayload)
            postedSyntheticButton = spec.button
            let press = heldState.recordMouseDown(spec.button, at: point)
            defer {
                if heldState.takePress(spec.button, owner:press) {
                    _ = try? post(upEv, payload: upPayload)
                }
            }
            try await LiveDispatchGate.hold(milliseconds: holdMs)
            guard heldState.takePress(spec.button, owner:press) else { throw LiveDispatchGate.InterruptedDrag() }
            try post(upEv, payload: upPayload)
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已按住并确认 \(holdMs) 毫秒"

        case .scroll:
            let target = point ?? CGEvent(source: nil)?.location ?? displayBounds.center
            let dx = max(-100_000, min(100_000, a.dx ?? 0))
            let dy = max(-100_000, min(100_000, a.dy ?? 0))
            let scroll = CGEvent(
                scrollWheelEvent2Source: origin,
                units: .pixel,
                wheelCount: 2,
                wheel1: Int32(dy),
                wheel2: Int32(dx),
                wheel3: 0
            )
            scroll?.location = target
            let scrollPayload = HIDEventPayload(
                kind: .scrollWheel,
                location: target,
                scrollDeltaY: Int32(dy),
                scrollDeltaX: Int32(dx)
            )
            let saved = CGEvent(source: nil)?.location
            if !isolated && shouldSyncHardwareCursor {
                RealtimeInterruptBus.shared.recordSyntheticWarp(suppressMs: StealthSubFramePulseRunner.syntheticWarpSuppressMs)
                _ = CGWarpMouseCursorPosition(target)
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            }
            defer { restore(saved, after: target) }
            let ultraFastDispScroll = SpeedProfile.current == .ultraFast
            let dispScrollHoverMs = ultraFastDispScroll ? 4 : 20
            let dispScrollPostMs = ultraFastDispScroll ? 8 : 42
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, target)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(dispScrollHoverMs))
            do {
                try post(scroll, payload: scrollPayload)
                if !isolated || ultraFastDispScroll { try? await Task.sleep(for: .milliseconds(dispScrollPostMs)) }
            } catch {
                if inspector.scrollPage(pid: pid, at: target, dx: dx, dy: dy) {
                    try await pacing.waitEffectiveQuietPeriod(.pointer)
                    return "已按页滚动"
                }
                throw error
            }
            try await pacing.waitEffectiveQuietPeriod(.pointer)
            return "已滚动"

        case .drag:
            guard let rawTo = a.to?.global(in: displayBounds) else {
                throw DiveError("拖动起止坐标无效。")
            }
            let to = DisplayGeometry.clampQuartzPoint(rawTo, to: displayBounds)
            let ms = max(60, a.duration_ms ?? 300)
            let n = max(3, ms / 14)

            if heldState.primaryHeldButton == .left {
                let heldPress = heldState.primaryHeldPress
                let heldOwner = heldPress?.owner
                let from = heldState.primaryHeldLocation ?? point ?? currentCursor ?? CGEvent(source: nil)?.location ?? displayBounds.center
                var last = from
                let dragGeneration = LiveDispatchGate.current?.generation
                var keepHeldOnExit = false
                defer {
                    if !keepHeldOnExit {
                        releaseOwnedButton(.left, owner: heldOwner, fallbackLocation: last)
                    }
                }
                func stillHoldingLeft() -> Bool {
                    guard heldState.primaryHeldButton == .left else { return false }
                    if let heldOwner { return heldState.ownsPress(.left, owner: heldOwner) }
                    return true
                }
                for i in 1...n {
                    try await Task.sleep(for: .milliseconds(ms / n))
                    guard stillHoldingLeft() else {
                        keepHeldOnExit = true
                        return "已由语音松开鼠标"
                    }
                    try LiveDispatchGate.checkDrag(since: dragGeneration)
                    try ensureDragTargetAlive(pid: pid)
                    guard stillHoldingLeft() else {
                        keepHeldOnExit = true
                        return "已由语音松开鼠标"
                    }
                    let t = CGFloat(i) / CGFloat(n), u = t * t * (3 - 2 * t)
                    let p = DisplayGeometry.clampQuartzPoint(
                        CGPoint(x: from.x + u * (to.x - from.x), y: from.y + u * (to.y - from.y)),
                        to: displayBounds
                    )
                    let (dragEv, dragPayload) = mouseEvent(.leftMouseDragged, p)
                    try post(dragEv, payload: dragPayload)
                    heldState.updateMouseLocation(p)
                    last = p
                    if let moveIndicator { await moveIndicator(p) }
                }
                try await pacing.waitEffectiveQuietPeriod(.pointer)
                keepHeldOnExit = true
                return "已按住继续拖动"
            }

            guard let from = point else {
                throw DiveError("拖动起止坐标无效。")
            }
            var last = from
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: last, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, from)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(16))
            let (downEv, downPayload) = mouseEvent(.leftMouseDown, from)
            try await LiveDispatchGate.beforeInput()
            try post(downEv, payload: downPayload)
            postedSyntheticButton = .left
            let press = heldState.recordMouseDown(.left, at: from)
            let dragGeneration = LiveDispatchGate.current?.generation
            func releaseDrag() {
                guard heldState.takePress(.left, owner:press) else { return }
                let (upEv, upPayload) = mouseEvent(.leftMouseUp, last)
                _ = try? post(upEv, payload: upPayload)
            }
            var dragging = true
            defer { if dragging { releaseDrag() } }
            for i in 1...n {
                try await Task.sleep(for: .milliseconds(ms / n))
                guard heldState.ownsPress(.left, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                try LiveDispatchGate.checkDrag(since: dragGeneration)
                try ensureDragTargetAlive(pid: pid)
                guard heldState.ownsPress(.left, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                let t = CGFloat(i) / CGFloat(n), u = t * t * (3 - 2 * t)
                let p = DisplayGeometry.clampQuartzPoint(
                    CGPoint(x: from.x + u * (to.x - from.x), y: from.y + u * (to.y - from.y)),
                    to: displayBounds
                )
                let (dragEv, dragPayload) = mouseEvent(.leftMouseDragged, p)
                try post(dragEv, payload: dragPayload)
                heldState.updateMouseLocation(p)
                last = p
                if let moveIndicator { await moveIndicator(p) }
            }
            guard heldState.ownsPress(.left, owner: press) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            releaseDrag()
            dragging = false
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已完成拖动"

        case .stroke:
            guard let rawUnits = a.points, rawUnits.count >= 2 else {
                throw DiveError("路径拖动坐标点不足。")
            }
            let controlPoints = rawUnits.map {
                DisplayGeometry.clampQuartzPoint($0.global(in: displayBounds), to: displayBounds)
            }
            let samples = Self.sampleStrokePoints(controlPoints, smooth: a.smooth ?? true)
                .map { DisplayGeometry.clampQuartzPoint($0, to: displayBounds) }
            guard let startPt = samples.first, samples.count >= 2 else {
                throw DiveError("路径拖动采样失败。")
            }
            let spec = Self.mouseTypes(for: a.button)
            let ms = max(60, min(8000, a.duration_ms ?? 450))
            let holdEndMs = max(0, min(1000, a.hold_end_ms ?? 45))
            var last = startPt
            let saved = CGEvent(source: nil)?.location
            var postedSyntheticButton: CGMouseButton? = nil
            defer { restore(saved, after: last, syntheticButton: postedSyntheticButton) }
            let (moveEv, movePayload) = mouseEvent(.mouseMoved, startPt)
            try post(moveEv, payload: movePayload)
            try await Task.sleep(for: .milliseconds(16))
            let (downEv, downPayload) = mouseEvent(spec.down, startPt, button: spec.button, buttonNumber: spec.number, count: 1)
            try await LiveDispatchGate.beforeInput()
            try post(downEv, payload: downPayload)
            postedSyntheticButton = spec.button
            let press = heldState.recordMouseDown(spec.button, at: startPt)
            let dragGeneration = LiveDispatchGate.current?.generation
            func releaseStroke() {
                guard heldState.takePress(spec.button, owner: press) else { return }
                let (upEv, upPayload) = mouseEvent(spec.up, last, button: spec.button, buttonNumber: spec.number, count: 1)
                _ = try? post(upEv, payload: upPayload)
            }
            var dragging = true
            defer { if dragging { releaseStroke() } }
            guard try await holdDrag(milliseconds: 26, since: dragGeneration, ownedPress: (spec.button, press)) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            let stepCount = samples.count - 1
            let loopStart = ContinuousClock.now
            for (idx, rawP) in samples.dropFirst().enumerated() {
                let targetInstant = loopStart + .microseconds(Int64(ms) * 1000 * Int64(idx + 1) / Int64(stepCount))
                let remaining = ContinuousClock.now.duration(to: targetInstant)
                if remaining > .zero {
                    try await Task.sleep(for: remaining)
                }
                guard heldState.ownsPress(spec.button, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                try LiveDispatchGate.checkDrag(since: dragGeneration)
                try ensureDragTargetAlive(pid: pid)
                guard heldState.ownsPress(spec.button, owner: press) else {
                    dragging = false
                    return "已由语音松开鼠标"
                }
                let p = DisplayGeometry.clampQuartzPoint(rawP, to: displayBounds)
                let (dragEv, dragPayload) = mouseEvent(spec.drag, p, button: spec.button, buttonNumber: spec.number, count: 1)
                try post(dragEv, payload: dragPayload)
                heldState.updateMouseLocation(p)
                last = p
                if let moveIndicator { await moveIndicator(p) }
            }
            guard heldState.ownsPress(spec.button, owner: press),
                  try await holdDrag(milliseconds: holdEndMs, since: dragGeneration, ownedPress: (spec.button, press)) else {
                dragging = false
                return "已由语音松开鼠标"
            }
            releaseStroke()
            dragging = false
            try await pacing.waitEffectiveQuietPeriod(.click)
            return "已完成路径拖动"

        case .key:
            try await performKeyHold(keys: a.keys ?? [], holdMs: a.hold_ms, pid: pid)
            return "已派发快捷键"

        case .text, .search:
            guard let rawText = a.text, !rawText.isEmpty else { throw DiveError("没有要输入的文字。") }
            let runningApp = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
            let displayBundle = runningApp?.bundleIdentifier ?? ""
            let displayAppName = runningApp?.localizedName ?? ""
            let normalizedText = Self.normalizeCalculatorMathText(rawText, bundle: displayBundle)
            guard !normalizedText.contains(where: { $0.isNewline || $0 == "\u{2028}" || $0 == "\u{2029}" }),
                  !normalizedText.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
                throw DiveError("输入文本包含非法换行控制字符，已阻止发送。")
            }
            if a.kind == .text,
               Self.shouldUseNonEditablePerKeyDispatchOnDisplay(
                   normalizedText: normalizedText,
                   bundle: displayBundle,
                   appName: displayAppName,
                   ax: ax,
                   displayBounds: displayBounds
               ) {
                let scalars = Self.nonEditablePerKeyScalars(
                    from: normalizedText,
                    stripFormattingSpaces: true
                )
                var keyEntries = [(scalar: Unicode.Scalar, spec: (code: CGKeyCode, flags: CGEventFlags))]()
                keyEntries.reserveCapacity(scalars.count)
                for scalar in scalars {
                    guard let spec = Self.nonEditableASCIIKeySpec(for: scalar, preferNumericKeypad: true) else {
                        throw DiveError("输入文本包含非法控制字符，已阻止发送。")
                    }
                    keyEntries.append((scalar: scalar, spec: spec))
                }
                let inputGeneration = LiveDispatchGate.current?.generation
                try await LiveDispatchGate.beforeInput(since: inputGeneration)
                for (index, entry) in keyEntries.enumerated() {
                    do {
                        try Task.checkCancellation()
                        if TurboPrivacyPolicy.isPrivacyEnforced {
                            guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !ax.secure else {
                                throw DiveError("检测到安全输入，已中止键入。")
                            }
                        }
                        guard !AudioInputGuard.shared.isScreenLocked else {
                            throw DiveError("屏幕已锁定，已中止键入。")
                        }
                        guard !held else {
                            throw DiveError("按键或鼠标仍被按住，未派发操作。")
                        }
                        if virtualInput.isLiveHardware && pid > 0 {
                            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else {
                                throw TargetMoved.beforeDispatch
                            }
                        }
                        if let inputGeneration, let gate = LiveDispatchGate.current, gate.generation != inputGeneration {
                            throw TargetMoved.beforeDispatch
                        }
                        try LiveDispatchGate.checkCommit()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        if index > 0 {
                            throw PartialTextInterruptedError(
                                dispatchedChars: index,
                                totalChars: keyEntries.count,
                                dispatchedSegments: index,
                                totalSegments: keyEntries.count
                            )
                        }
                        throw error
                    }
                    if index == 0 { onBeforeFirstSendEvent?() }
                    let pair = try keyPair(
                        entry.spec.code,
                        flags: entry.spec.flags,
                        chars: [UInt16(entry.scalar.value)],
                        upFlags: []
                    )
                    try post(pair.0)
                    try post(pair.1)
                    if index + 1 < keyEntries.count {
                        do {
                            try await Task.sleep(for: .milliseconds(2))
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            throw PartialTextInterruptedError(
                                dispatchedChars: index + 1,
                                totalChars: keyEntries.count,
                                dispatchedSegments: index + 1,
                                totalSegments: keyEntries.count
                            )
                        }
                    }
                }
                try await pacing.waitEffectiveQuietPeriod(.keyboard)
                return "已输入 \(normalizedText.count) 个字符"
            }
            let desktopText = DesktopText(textEventMilliseconds: pacing.config.textEventMilliseconds)
            let parts = desktopText.segments(for: normalizedText)
            let delay = desktopText.chunkDelay
            for (index, chars) in parts.enumerated() {
                try Task.checkCancellation()
                if TurboPrivacyPolicy.isPrivacyEnforced {
                    guard !TurboPrivacyPolicy.isLiveSecureInputBlocked(), !ax.secure else { throw DiveError("检测到安全输入，已中止键入。") }
                }
                let pair = try keyPair(0, chars: chars)
                try post(pair.0)
                try post(pair.1)
                if index + 1 < parts.count, delay > .zero {
                    try await Task.sleep(for: delay)
                }
            }
            if a.kind == .search {
                let enter = try shortcutEvents(["RETURN"])
                for event in enter { try post(event) }
            }
            try await pacing.waitEffectiveQuietPeriod(.keyboard)
            return "已输入 \(normalizedText.count) 个字符"

        default:
            throw DiveError("不支持在全屏 WebRTC 模式下直接执行 \(a.kind.rawValue)。")
        }
    }
}
