import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

// MARK: - RealtimeInterruptBus (Tier-3 Leaf Lock)

/// Hard-realtime, leaf-locked interrupt bus bridging audio tap / ASR stop threads
/// and HID synthetic pointer fences directly into dispatch commit boundaries.
///
/// Lock-ordering invariant: Tier-3 leaf lock ONLY.
/// - Plain integer fields only.
/// - ZERO callbacks invoked while locked.
/// - ZERO heap allocations while locked.
/// - ZERO other locks acquired while locked.
final class RealtimeInterruptBus: @unchecked Sendable {
    static let shared = RealtimeInterruptBus()

    static let takeoverPendingTTLNs: UInt64 = 500_000_000
    static let voicePendingTTLNs: UInt64 = 2_000_000_000

    private let lock = NSLock()
    private var voiceEpoch: UInt64 = 0
    private var pendingVoiceEpochValue: UInt64 = 0
    private var pendingVoiceSetTicks: UInt64 = 0
    private var takeoverEpoch: UInt64 = 0
    private var pendingTakeoverEpochValue: UInt64 = 0
    private var pendingTakeoverSetTicks: UInt64 = 0
    private var syntheticWarpUntilTicks: UInt64 = 0
    private var syntheticHIDUntilTicks: UInt64 = 0

    init() {}

    @discardableResult
    func signalVoiceInterrupt() -> UInt64 {
        lock.lock()
        let nowTicks = DispatchTime.now().uptimeNanoseconds
        voiceEpoch &+= 1
        if voiceEpoch == 0 { voiceEpoch = 1 }
        pendingVoiceEpochValue = voiceEpoch
        pendingVoiceSetTicks = nowTicks
        let epoch = voiceEpoch
        lock.unlock()
        return epoch
    }

    @discardableResult
    func signalVoiceInterrupt(atTicks nowTicks: UInt64) -> UInt64 {
        lock.lock()
        voiceEpoch &+= 1
        if voiceEpoch == 0 { voiceEpoch = 1 }
        pendingVoiceEpochValue = voiceEpoch
        pendingVoiceSetTicks = nowTicks
        let epoch = voiceEpoch
        lock.unlock()
        return epoch
    }

    func clearVoiceInterrupt(ifMatching epoch: UInt64) {
        guard epoch != 0 else { return }
        lock.lock()
        if pendingVoiceEpochValue == epoch {
            pendingVoiceEpochValue = 0
            pendingVoiceSetTicks = 0
        }
        lock.unlock()
    }

    var currentVoiceInterruptEpoch: UInt64 {
        lock.lock()
        let v = voiceEpoch
        lock.unlock()
        return v
    }

    var pendingVoiceInterruptEpoch: UInt64 {
        lock.lock()
        expirePendingLocked(atTicks: DispatchTime.now().uptimeNanoseconds)
        let v = pendingVoiceEpochValue
        lock.unlock()
        return v
    }

    var pendingVoiceEpoch: UInt64 {
        pendingVoiceInterruptEpoch
    }

    func recordSyntheticWarp(suppressMs: Int = 80) {
        let now = DispatchTime.now().uptimeNanoseconds
        recordSyntheticWarp(suppressMs: suppressMs, atTicks: now)
    }

    func recordSyntheticWarp(suppressMs: Int, atTicks nowTicks: UInt64) {
        let until = Self.saturatingDeadline(from: nowTicks, durationMs: suppressMs)
        lock.lock()
        if until > syntheticWarpUntilTicks {
            syntheticWarpUntilTicks = until
        }
        lock.unlock()
    }

    func recordSyntheticHIDPointer(suppressMs: Int = 80) {
        let now = DispatchTime.now().uptimeNanoseconds
        recordSyntheticHIDPointer(suppressMs: suppressMs, atTicks: now)
    }

    func recordSyntheticHIDPointer(suppressMs: Int, atTicks nowTicks: UInt64) {
        let until = Self.saturatingDeadline(from: nowTicks, durationMs: suppressMs)
        lock.lock()
        if until > syntheticHIDUntilTicks {
            syntheticHIDUntilTicks = until
        }
        lock.unlock()
    }

    func isWithinSyntheticPointerFence() -> Bool {
        isWithinSyntheticPointerFence(atTicks: DispatchTime.now().uptimeNanoseconds)
    }

    func isWithinSyntheticPointerFence(atTicks nowTicks: UInt64) -> Bool {
        lock.lock()
        let within = nowTicks < syntheticWarpUntilTicks || nowTicks < syntheticHIDUntilTicks
        lock.unlock()
        return within
    }

    @discardableResult
    func signalPhysicalMouseTakeover() -> UInt64 {
        lock.lock()
        let nowTicks = DispatchTime.now().uptimeNanoseconds
        takeoverEpoch &+= 1
        if takeoverEpoch == 0 { takeoverEpoch = 1 }
        pendingTakeoverEpochValue = takeoverEpoch
        pendingTakeoverSetTicks = nowTicks
        let epoch = takeoverEpoch
        lock.unlock()
        return epoch
    }

    @discardableResult
    func signalPhysicalMouseTakeover(atTicks nowTicks: UInt64) -> UInt64 {
        lock.lock()
        takeoverEpoch &+= 1
        if takeoverEpoch == 0 { takeoverEpoch = 1 }
        pendingTakeoverEpochValue = takeoverEpoch
        pendingTakeoverSetTicks = nowTicks
        let epoch = takeoverEpoch
        lock.unlock()
        return epoch
    }

    func clearPhysicalMouseTakeover(ifMatching epoch: UInt64) {
        guard epoch != 0 else { return }
        lock.lock()
        if pendingTakeoverEpochValue == epoch {
            pendingTakeoverEpochValue = 0
            pendingTakeoverSetTicks = 0
        }
        lock.unlock()
    }

    func clearPendingInterruptsForTaskBoundary() {
        lock.lock()
        pendingTakeoverEpochValue = 0
        pendingTakeoverSetTicks = 0
        pendingVoiceEpochValue = 0
        pendingVoiceSetTicks = 0
        lock.unlock()
    }

    var currentTakeoverEpoch: UInt64 {
        lock.lock()
        let v = takeoverEpoch
        lock.unlock()
        return v
    }

    var pendingTakeoverEpoch: UInt64 {
        lock.lock()
        expirePendingLocked(atTicks: DispatchTime.now().uptimeNanoseconds)
        let v = pendingTakeoverEpochValue
        lock.unlock()
        return v
    }

    func isClear(expectedVoiceEpoch: UInt64? = nil, expectedTakeoverEpoch: UInt64? = nil) -> Bool {
        lock.lock()
        let clear = isClearLocked(
            expectedVoiceEpoch: expectedVoiceEpoch,
            expectedTakeoverEpoch: expectedTakeoverEpoch,
            atTicks: DispatchTime.now().uptimeNanoseconds
        )
        lock.unlock()
        return clear
    }

    func isClear(
        expectedVoiceEpoch: UInt64? = nil,
        expectedTakeoverEpoch: UInt64? = nil,
        atTicks nowTicks: UInt64
    ) -> Bool {
        lock.lock()
        let clear = isClearLocked(
            expectedVoiceEpoch: expectedVoiceEpoch,
            expectedTakeoverEpoch: expectedTakeoverEpoch,
            atTicks: nowTicks
        )
        lock.unlock()
        return clear
    }

    private func isClearLocked(
        expectedVoiceEpoch: UInt64?,
        expectedTakeoverEpoch: UInt64?,
        atTicks nowTicks: UInt64
    ) -> Bool {
        expirePendingLocked(atTicks: nowTicks)
        if pendingVoiceEpochValue != 0 || pendingTakeoverEpochValue != 0 {
            return false
        }
        if let expectedVoiceEpoch, voiceEpoch != expectedVoiceEpoch {
            return false
        }
        if let expectedTakeoverEpoch, takeoverEpoch != expectedTakeoverEpoch {
            return false
        }
        return true
    }

    private func expirePendingLocked(atTicks nowTicks: UInt64) {
        if pendingTakeoverEpochValue != 0,
           nowTicks >= pendingTakeoverSetTicks,
           nowTicks - pendingTakeoverSetTicks >= Self.takeoverPendingTTLNs {
            pendingTakeoverEpochValue = 0
            pendingTakeoverSetTicks = 0
        }
        if pendingVoiceEpochValue != 0,
           nowTicks >= pendingVoiceSetTicks,
           nowTicks - pendingVoiceSetTicks >= Self.voicePendingTTLNs {
            pendingVoiceEpochValue = 0
            pendingVoiceSetTicks = 0
        }
    }

    func resetForTesting() {
        lock.lock()
        voiceEpoch = 0
        pendingVoiceEpochValue = 0
        pendingVoiceSetTicks = 0
        takeoverEpoch = 0
        pendingTakeoverEpochValue = 0
        pendingTakeoverSetTicks = 0
        syntheticWarpUntilTicks = 0
        syntheticHIDUntilTicks = 0
        lock.unlock()
    }

    private static func saturatingDeadline(from nowTicks: UInt64, durationMs: Int) -> UInt64 {
        guard durationMs > 0 else { return nowTicks }
        let ms = UInt64(durationMs)
        let (delta, overflow) = ms.multipliedReportingOverflow(by: 1_000_000)
        if overflow { return UInt64.max }
        let (sum, addOverflow) = nowTicks.addingReportingOverflow(delta)
        return addOverflow ? UInt64.max : sum
    }
}

// MARK: - LiveSurfaceMonitor (Tier-3 Leaf Lock + Background AXObserver)

private func liveSurfaceMonitorAXCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let tokenID = UInt64(UInt(bitPattern: refcon))
    LiveSurfaceMonitor.dispatchAXToken(tokenID, element: element, notification: notification)
}

private final class BackgroundAXRunLoop: @unchecked Sendable {
    static let shared = BackgroundAXRunLoop()

    private let initLock = NSLock()
    private var runLoop: CFRunLoop?
    private var thread: Thread?

    func ensureRunLoop() -> CFRunLoop? {
        initLock.lock()
        if let existing = runLoop {
            initLock.unlock()
            return existing
        }
        let ready = DispatchSemaphore(value: 0)
        var captured: CFRunLoop?
        let worker = Thread {
            let rl = CFRunLoopGetCurrent()
            var ctx = CFRunLoopSourceContext()
            if let keepAliveSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx) {
                CFRunLoopAddSource(rl, keepAliveSource, .defaultMode)
            }
            captured = rl
            ready.signal()
            CFRunLoopRun()
        }
        worker.name = "com.aircue.live-surface-monitor.runloop"
        worker.qualityOfService = .userInitiated
        worker.start()
        ready.wait()
        runLoop = captured
        thread = worker
        initLock.unlock()
        return captured
    }
}

/// Event-driven surface sequence monitor backed by:
/// - Leaf-locked dual integer sequences `windowTopologySeq` + `focusSeq` and `frontmostPID`
///   (`<2µs` NSWorkspace updates & `fastCheck`)
/// - Dedicated background serial `DispatchQueue` + background `CFRunLoop` for `AXObserver`
///   (NEVER touches `@MainActor` or main `CFRunLoop`)
/// - Integer `UInt64` token IDs passed as `refcon` (ZERO raw `Unmanaged` object pointers)
/// - `CFRunLoopSourceInvalidate` before source removal on teardown
final class LiveSurfaceMonitor: @unchecked Sendable {
    static let shared = LiveSurfaceMonitor(subscribeWorkspace: true)

    enum WindowCreatedBump: Equatable, Sendable {
        case none
        case focusOnly
        case topologyAndFocus
    }

    private static let topologyWindowSubroles: Set<String> = [
        "AXStandardWindow",
        "AXDialog",
        "AXSystemDialog",
        "AXSheet"
    ]

    static func classifyCreatedWindow(
        role: String?,
        subrole: String?,
        isModal: Bool,
        isMain: Bool,
        isFocused: Bool,
        hasNonEmptyTitle: Bool = false,
        hasDialogButtons: Bool = false
    ) -> WindowCreatedBump {
        if role == "AXHelpTag" || subrole == "AXHelpTag" {
            return .none
        }
        let subroleIsTopologyWindow = topologyWindowSubroles.contains(subrole ?? "")
        if (role == "AXPopover" || subrole == "AXPopover") && !isModal && !isFocused && !subroleIsTopologyWindow {
            return .none
        }
        if role == "AXMenu"
            || role == "AXSheet"
            || role == "AXDialog"
            || subroleIsTopologyWindow
            || isModal
            || isMain
            || isFocused {
            return .topologyAndFocus
        }
        return (hasNonEmptyTitle || hasDialogButtons) ? .topologyAndFocus : .none
    }

    private static let axNotifications: [CFString] = [
        kAXFocusedUIElementChangedNotification as CFString,
        kAXSheetCreatedNotification as CFString,
        kAXFocusedWindowChangedNotification as CFString,
        kAXMainWindowChangedNotification as CFString,
        kAXWindowCreatedNotification as CFString
    ]

    private static let createdWindowAttributeNames: [CFString] = [
        kAXRoleAttribute as CFString,
        kAXSubroleAttribute as CFString,
        kAXModalAttribute as CFString,
        kAXMainAttribute as CFString,
        kAXFocusedAttribute as CFString,
        kAXTitleAttribute as CFString,
        kAXCloseButtonAttribute as CFString,
        kAXDefaultButtonAttribute as CFString,
        kAXCancelButtonAttribute as CFString
    ]

    private struct WeakMonitorRef {
        weak var monitor: LiveSurfaceMonitor?
        let observedPID: pid_t
    }

    private static let tokenLock = NSLock()
    private static var nextTokenID: UInt64 = 0
    private static var tokenTable: [UInt64: WeakMonitorRef] = [:]

    private static func registerToken(for monitor: LiveSurfaceMonitor, observedPID: pid_t) -> UInt64 {
        tokenLock.lock()
        nextTokenID &+= 1
        if nextTokenID == 0 { nextTokenID = 1 }
        let id = nextTokenID
        tokenTable[id] = WeakMonitorRef(monitor: monitor, observedPID: observedPID)
        tokenLock.unlock()
        return id
    }

    fileprivate static func unregisterToken(_ id: UInt64) {
        guard id != 0 else { return }
        tokenLock.lock()
        tokenTable.removeValue(forKey: id)
        tokenLock.unlock()
    }

    fileprivate static func dispatchAXToken(
        _ tokenID: UInt64,
        element: AXUIElement,
        notification: CFString
    ) {
        guard tokenID != 0 else { return }
        tokenLock.lock()
        let entry = tokenTable[tokenID]
        let monitor = entry?.monitor
        let observedPID = entry?.observedPID ?? 0
        if monitor == nil {
            tokenTable.removeValue(forKey: tokenID)
        }
        tokenLock.unlock()
        guard let monitor else { return }
        monitor.handleAXNotification(
            notification,
            element: element,
            observedPID: observedPID,
            tokenID: tokenID
        )
    }

    private static func isAXErrorSentinel(_ raw: AnyObject) -> Bool {
        guard CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
        let value = raw as! AXValue
        return AXValueGetType(value) == .axError
    }

    private static func extractAXString(_ raw: AnyObject) -> String? {
        guard !isAXErrorSentinel(raw) else { return nil }
        return raw as? String
    }

    private static func extractAXBool(_ raw: AnyObject) -> Bool {
        guard !isAXErrorSentinel(raw) else { return false }
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return false
    }

    private static func isPresentAXAttribute(_ raw: AnyObject) -> Bool {
        guard !isAXErrorSentinel(raw) else { return false }
        return !(raw is NSNull)
    }

    /// Runs strictly OUTSIDE ALL LOCKS on `BackgroundAXRunLoop`.
    private static func inspectCreatedWindowOutsideLocks(_ element: AXUIElement) -> WindowCreatedBump {
        AXUIElementSetMessagingTimeout(element, 0.020)
        var valuesRef: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            createdWindowAttributeNames as CFArray,
            [],
            &valuesRef
        )
        if err == .invalidUIElement || err == .noValue {
            return .none
        }
        guard err == .success else {
            return .focusOnly
        }
        guard let values = valuesRef as? [AnyObject],
              values.count == createdWindowAttributeNames.count else {
            return .focusOnly
        }
        let role = extractAXString(values[0])
        let subrole = extractAXString(values[1])
        let isModal = extractAXBool(values[2])
        let isMain = extractAXBool(values[3])
        let isFocused = extractAXBool(values[4])
        let title = extractAXString(values[5])
        let hasNonEmptyTitle = !(title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let hasDialogButtons =
            isPresentAXAttribute(values[6])
            || isPresentAXAttribute(values[7])
            || isPresentAXAttribute(values[8])
        return classifyCreatedWindow(
            role: role,
            subrole: subrole,
            isModal: isModal,
            isMain: isMain,
            isFocused: isFocused,
            hasNonEmptyTitle: hasNonEmptyTitle,
            hasDialogButtons: hasDialogButtons
        )
    }

    /// Strictly accessed ONLY on `BackgroundAXRunLoop` (ZERO cross-thread sharing, ZERO locks, ZERO IPC).
    private final class AXRunLoopDedupState: @unchecked Sendable {
        var activeTokenID: UInt64 = 0
        var activeFrontmostEpoch: UInt64 = 0
        var lastFocusedWindowElement: AXUIElement?
        var lastMainWindowElement: AXUIElement?
        var lastFocusedUIElement: AXUIElement?

        func reset(forTokenID tokenID: UInt64 = 0, frontmostEpoch: UInt64 = 0) {
            activeTokenID = tokenID
            activeFrontmostEpoch = frontmostEpoch
            lastFocusedWindowElement = nil
            lastMainWindowElement = nil
            lastFocusedUIElement = nil
        }

        private func syncEpoch(tokenID: UInt64, frontmostEpoch: UInt64) {
            if activeTokenID != tokenID || activeFrontmostEpoch != frontmostEpoch {
                reset(forTokenID: tokenID, frontmostEpoch: frontmostEpoch)
            }
        }

        func shouldSkipDuplicateFocusedUIElement(
            _ element: AXUIElement,
            tokenID: UInt64 = 0,
            frontmostEpoch: UInt64 = 0
        ) -> Bool {
            syncEpoch(tokenID: tokenID, frontmostEpoch: frontmostEpoch)
            if let last = lastFocusedUIElement, CFEqual(last, element) {
                return true
            }
            lastFocusedUIElement = element
            return false
        }

        func clearFocusedUIElement(tokenID: UInt64 = 0, frontmostEpoch: UInt64 = 0) {
            syncEpoch(tokenID: tokenID, frontmostEpoch: frontmostEpoch)
            lastFocusedUIElement = nil
        }

        func shouldSkipDuplicate(
            notificationName: String,
            element: AXUIElement,
            tokenID: UInt64,
            frontmostEpoch: UInt64 = 0
        ) -> Bool {
            syncEpoch(tokenID: tokenID, frontmostEpoch: frontmostEpoch)
            if notificationName == kAXFocusedWindowChangedNotification {
                if let last = lastFocusedWindowElement, CFEqual(last, element) {
                    return true
                }
                lastFocusedWindowElement = element
                lastFocusedUIElement = nil
                return false
            }
            if notificationName == kAXMainWindowChangedNotification {
                if let last = lastMainWindowElement, CFEqual(last, element) {
                    return true
                }
                lastMainWindowElement = element
                lastFocusedUIElement = nil
                return false
            }
            return false
        }
    }

    /// Exclusively mutated on `axQueue`.
    private final class AXRegistrationState: @unchecked Sendable {
        var pid: pid_t = 0
        var observer: AXObserver?
        var appElement: AXUIElement?
        var tokenID: UInt64 = 0
        var registeredNotifications: [CFString] = []
        var runLoop: CFRunLoop?
        let dedupState: AXRunLoopDedupState

        init(dedupState: AXRunLoopDedupState) {
            self.dedupState = dedupState
        }

        func teardown() {
            if tokenID != 0 {
                LiveSurfaceMonitor.unregisterToken(tokenID)
                tokenID = 0
            }
            if let obs = observer {
                let source = AXObserverGetRunLoopSource(obs)
                CFRunLoopSourceInvalidate(source)
                if let rl = runLoop {
                    let dedup = dedupState
                    CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) {
                        dedup.reset()
                    }
                    CFRunLoopRemoveSource(rl, source, .defaultMode)
                    CFRunLoopWakeUp(rl)
                }
                if let elem = appElement {
                    for notif in registeredNotifications {
                        AXObserverRemoveNotification(obs, elem, notif)
                    }
                }
            }
            observer = nil
            appElement = nil
            registeredNotifications.removeAll()
            runLoop = nil
            pid = 0
        }
    }

    // Tier-3 Leaf Lock protecting ONLY `windowTopologySeq`, `focusSeq`, `currentFrontmostPID`, `observedPID`, and `frontmostSwitchEpoch`.
    // ZERO IPC, ZERO allocations, and ZERO callbacks while locked.
    private let lock = NSLock()
    private let ownPID: pid_t = getpid()
    private let subscribeWorkspace: Bool
    private var windowTopologySeq: UInt64 = 0
    private var focusSeq: UInt64 = 0
    private var currentFrontmostPID: pid_t = 0
    private var observedPID: pid_t = 0
    private var frontmostSwitchEpoch: UInt64 = 0

    private let axQueue = DispatchQueue(label: "com.aircue.live-surface-monitor.ax", qos: .userInitiated)
    private let axRunLoopDedup = AXRunLoopDedupState()
    private let axState: AXRegistrationState
    private var workspaceObservers: [NSObjectProtocol] = []

    init(subscribeWorkspace: Bool = true) {
        self.subscribeWorkspace = subscribeWorkspace
        self.axState = AXRegistrationState(dedupState: axRunLoopDedup)
        if subscribeWorkspace {
            let initialPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            lock.lock()
            currentFrontmostPID = initialPID
            lock.unlock()
            installWorkspaceObservers()
        }
    }

    deinit {
        if !workspaceObservers.isEmpty {
            let center = NSWorkspace.shared.notificationCenter
            for token in workspaceObservers {
                center.removeObserver(token)
            }
        }
        let state = axState
        axQueue.async {
            state.teardown()
        }
    }

    var currentWindowTopologySeq: UInt64 {
        lock.lock()
        let v = windowTopologySeq
        lock.unlock()
        return v
    }

    var currentFocusSeq: UInt64 {
        lock.lock()
        let v = focusSeq
        lock.unlock()
        return v
    }

    /// Backward-compatible alias for `currentWindowTopologySeq`.
    var currentSurfaceSeq: UInt64 {
        currentWindowTopologySeq
    }

    var frontmostPID: pid_t {
        lock.lock()
        let v = currentFrontmostPID
        lock.unlock()
        return v
    }

    /// Atomically reads `frontmostPID`, `windowTopologySeq`, and `focusSeq` under ONE leaf lock acquisition.
    func sequenceSnapshot() -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64) {
        lock.lock()
        let snap = (frontmostPID: currentFrontmostPID, windowTopologySeq: windowTopologySeq, focusSeq: focusSeq)
        lock.unlock()
        return snap
    }

    @discardableResult
    func bumpWindowTopologyForTesting(frontmostPID: pid_t? = nil) -> UInt64 {
        lock.lock()
        windowTopologySeq &+= 1
        focusSeq &+= 1
        if let pid = frontmostPID, pid > 0 {
            currentFrontmostPID = pid
        }
        let seq = windowTopologySeq
        lock.unlock()
        return seq
    }

    @discardableResult
    func bumpFocusOnlyForTesting() -> UInt64 {
        lock.lock()
        focusSeq &+= 1
        let seq = focusSeq
        lock.unlock()
        return seq
    }

    @discardableResult
    func bumpSurfaceSeqForTesting(frontmostPID: pid_t? = nil) -> UInt64 {
        bumpWindowTopologyForTesting(frontmostPID: frontmostPID)
    }

    @discardableResult
    func bumpSurfaceSeq(frontmostPID: pid_t? = nil) -> UInt64 {
        bumpWindowTopologyForTesting(frontmostPID: frontmostPID)
    }

    func fastCheck(
        expectedPID: pid_t,
        expectedTopologySeq: UInt64,
        expectedFocusSeq: UInt64? = nil,
        allowOwnPID: Bool = false
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let pidOK = expectedPID == 0
            || currentFrontmostPID == 0
            || currentFrontmostPID == expectedPID
            || (allowOwnPID && currentFrontmostPID == ownPID)
        guard pidOK else { return false }
        guard windowTopologySeq == expectedTopologySeq else { return false }
        if let expectedFocusSeq {
            guard focusSeq == expectedFocusSeq else { return false }
        }
        return true
    }

    func fastCheck(
        expectedPID: pid_t,
        expectedSurfaceSeq: UInt64,
        allowOwnPID: Bool = false
    ) -> Bool {
        fastCheck(
            expectedPID: expectedPID,
            expectedTopologySeq: expectedSurfaceSeq,
            expectedFocusSeq: nil,
            allowOwnPID: allowOwnPID
        )
    }

    func startObserving(pid: pid_t) {
        guard pid > 0 else { return }
        let actualFrontPID: pid_t = subscribeWorkspace
            ? (NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
            : 0
        lock.lock()
        observedPID = pid
        if subscribeWorkspace {
            // When subscribed to NSWorkspace, never overwrite `currentFrontmostPID` with `pid`;
            // only sync from real OS frontmostApplication and never bump merely for attaching
            // an AXObserver to an already-frontmost pid.
            if actualFrontPID > 0 {
                if currentFrontmostPID == 0 {
                    currentFrontmostPID = actualFrontPID
                } else if currentFrontmostPID != actualFrontPID {
                    let previousPID = currentFrontmostPID
                    currentFrontmostPID = actualFrontPID
                    if actualFrontPID != ownPID || previousPID != ownPID {
                        windowTopologySeq &+= 1
                        focusSeq &+= 1
                        frontmostSwitchEpoch &+= 1
                    }
                }
            }
        } else if currentFrontmostPID == 0 {
            currentFrontmostPID = pid
        }
        lock.unlock()

        axQueue.async { [weak self] in
            guard let self else { return }
            if self.axState.pid == pid && self.axState.observer != nil {
                return
            }
            self.axState.teardown()

            var createdObserver: AXObserver?
            let createErr = AXObserverCreate(pid, liveSurfaceMonitorAXCallback, &createdObserver)
            guard createErr == .success, let obs = createdObserver else {
                return
            }
            let appElem = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appElem, 0.045)

            let tokenID = Self.registerToken(for: self, observedPID: pid)
            let refcon = UnsafeMutableRawPointer(bitPattern: UInt(truncatingIfNeeded: tokenID))
            var added: [CFString] = []
            for notif in Self.axNotifications {
                let err = AXObserverAddNotification(obs, appElem, notif, refcon)
                if err == .success || err == .notificationAlreadyRegistered {
                    added.append(notif)
                }
            }
            guard !added.isEmpty, let runLoop = BackgroundAXRunLoop.shared.ensureRunLoop() else {
                Self.unregisterToken(tokenID)
                let source = AXObserverGetRunLoopSource(obs)
                CFRunLoopSourceInvalidate(source)
                for notif in added {
                    AXObserverRemoveNotification(obs, appElem, notif)
                }
                return
            }

            let source = AXObserverGetRunLoopSource(obs)
            CFRunLoopAddSource(runLoop, source, .defaultMode)
            CFRunLoopWakeUp(runLoop)

            self.axState.pid = pid
            self.axState.observer = obs
            self.axState.appElement = appElem
            self.axState.tokenID = tokenID
            self.axState.registeredNotifications = added
            self.axState.runLoop = runLoop
        }
    }

    func stopObserving() {
        lock.lock()
        observedPID = 0
        lock.unlock()
        let state = axState
        axQueue.async {
            state.teardown()
        }
    }

    private func handleAXNotification(
        _ notification: CFString,
        element: AXUIElement,
        observedPID: pid_t,
        tokenID: UInt64
    ) {
        let name = notification as String
        let frontEpoch = currentFrontmostEpoch()
        switch name {
        case kAXFocusedUIElementChangedNotification:
            // ZERO IPC: drop stale observer events first, then deduplicate identical AXUIElement
            // strictly on BackgroundAXRunLoop via CFEqual (0 Mach IPC) before bumping focusSeq.
            if isStaleObservedPID(observedPID) {
                return
            }
            if axRunLoopDedup.shouldSkipDuplicateFocusedUIElement(
                element,
                tokenID: tokenID,
                frontmostEpoch: frontEpoch
            ) {
                return
            }
            _ = applyObservedBump(.focusOnly, observedPID: observedPID)
        case kAXSheetCreatedNotification:
            // ZERO IPC: topology + focus bump.
            axRunLoopDedup.clearFocusedUIElement(tokenID: tokenID, frontmostEpoch: frontEpoch)
            _ = applyObservedBump(.topologyAndFocus, observedPID: observedPID)
        case kAXFocusedWindowChangedNotification,
             kAXMainWindowChangedNotification:
            // ZERO IPC: drop stale observer events first, then deduplicate identical AXUIElement
            // strictly on BackgroundAXRunLoop via CFEqual (0 Mach IPC) before bumping.
            if isStaleObservedPID(observedPID) {
                return
            }
            if axRunLoopDedup.shouldSkipDuplicate(
                notificationName: name,
                element: element,
                tokenID: tokenID,
                frontmostEpoch: frontEpoch
            ) {
                return
            }
            _ = applyObservedBump(.topologyAndFocus, observedPID: observedPID)
        case kAXWindowCreatedNotification:
            // Fast pre-check under lock so stale background observers skip AX IPC completely.
            if isStaleObservedPID(observedPID) {
                return
            }
            // Strictly OUTSIDE ALL LOCKS on BackgroundAXRunLoop.
            let bump = Self.inspectCreatedWindowOutsideLocks(element)
            guard bump != .none else { return }
            axRunLoopDedup.clearFocusedUIElement(tokenID: tokenID, frontmostEpoch: frontEpoch)
            _ = applyObservedBump(bump, observedPID: observedPID)
        default:
            return
        }
    }

    private func currentFrontmostEpoch() -> UInt64 {
        lock.lock()
        let v = frontmostSwitchEpoch
        lock.unlock()
        return v
    }

    private func isStaleObservedPID(_ observedPID: pid_t) -> Bool {
        lock.lock()
        let stale = shouldDropStaleObserverEventLocked(observedPID: observedPID)
        lock.unlock()
        return stale
    }

    @discardableResult
    private func applyObservedBump(_ bump: WindowCreatedBump, observedPID: pid_t) -> Bool {
        guard bump != .none else { return false }
        lock.lock()
        guard !shouldDropStaleObserverEventLocked(observedPID: observedPID) else {
            lock.unlock()
            return false
        }
        switch bump {
        case .none:
            break
        case .focusOnly:
            focusSeq &+= 1
        case .topologyAndFocus:
            windowTopologySeq &+= 1
            focusSeq &+= 1
        }
        lock.unlock()
        return true
    }

    private func shouldDropStaleObserverEventLocked(observedPID: pid_t) -> Bool {
        currentFrontmostPID > 0
            && observedPID > 0
            && currentFrontmostPID != observedPID
            && currentFrontmostPID != ownPID
    }

    private func handleApplicationActivated(pid: pid_t?) {
        let validPID: pid_t? = (pid ?? 0) > 0 ? pid : nil
        lock.lock()
        if let validPID {
            if validPID != currentFrontmostPID {
                currentFrontmostPID = validPID
                windowTopologySeq &+= 1
                focusSeq &+= 1
                frontmostSwitchEpoch &+= 1
            }
        } else {
            windowTopologySeq &+= 1
            focusSeq &+= 1
            frontmostSwitchEpoch &+= 1
        }
        lock.unlock()
    }

    private func handleApplicationHidden(pid hiddenPID: pid_t?) {
        lock.lock()
        let shouldBump: Bool
        if let hiddenPID, hiddenPID > 0 {
            shouldBump = (currentFrontmostPID == 0)
                || (hiddenPID == currentFrontmostPID)
                || (observedPID > 0 && hiddenPID == observedPID)
        } else {
            shouldBump = true
        }
        if shouldBump {
            windowTopologySeq &+= 1
            focusSeq &+= 1
            if let hiddenPID, hiddenPID > 0, currentFrontmostPID == hiddenPID {
                currentFrontmostPID = 0
                frontmostSwitchEpoch &+= 1
            }
        }
        lock.unlock()
    }

    private func handleActiveSpaceChanged() {
        lock.lock()
        windowTopologySeq &+= 1
        focusSeq &+= 1
        frontmostSwitchEpoch &+= 1
        lock.unlock()
    }

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let activate = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.handleApplicationActivated(pid: pid)
        }
        let hide = center.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            self?.handleApplicationHidden(pid: pid)
        }
        let space = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleActiveSpaceChanged()
        }
        workspaceObservers = [activate, hide, space]
    }
}

typealias WindowCreatedBump = LiveSurfaceMonitor.WindowCreatedBump

// MARK: - SpeechExecutionLedger (Tier-2 Lock)

enum LedgerActionState: UInt8, Equatable, Sendable {
    case staged
    case preflight
    case dispatched
    case verified
    case discarded
    case unsettled
}

struct LedgerEpoch: Equatable, Sendable {
    let utteranceID: UInt64
    let revision: UInt64
    let gateID: UUID
    let pauseNumber: UInt64
    let windowTopologySeq: UInt64
    let focusSeq: UInt64

    var surfaceSeq: UInt64 { windowTopologySeq }

    init(
        utteranceID: UInt64,
        revision: UInt64,
        gateID: UUID,
        pauseNumber: UInt64,
        windowTopologySeq: UInt64,
        focusSeq: UInt64
    ) {
        self.utteranceID = utteranceID
        self.revision = revision
        self.gateID = gateID
        self.pauseNumber = pauseNumber
        self.windowTopologySeq = windowTopologySeq
        self.focusSeq = focusSeq
    }

    init(
        utteranceID: UInt64,
        revision: UInt64,
        gateID: UUID,
        pauseNumber: UInt64,
        surfaceSeq: UInt64
    ) {
        self.utteranceID = utteranceID
        self.revision = revision
        self.gateID = gateID
        self.pauseNumber = pauseNumber
        self.windowTopologySeq = surfaceSeq
        self.focusSeq = surfaceSeq
    }
}

struct PreflightTicket: Equatable, Sendable {
    let actionID: UUID
    let planID: UUID
    let expectedEpoch: LedgerEpoch
    let expectedGateGeneration: UInt64?
    let targetPID: pid_t
    let targetWindowID: CGWindowID
    let targetPoint: CGPoint?
    let riskLevel: RiskLevel
    let isSendOrDestructive: Bool
    let isIsolatedUnderlay: Bool
    let verifiedAtTicks: UInt64
    let maxAgeMs: Int

    init(
        actionID: UUID,
        planID: UUID,
        expectedEpoch: LedgerEpoch,
        expectedGateGeneration: UInt64? = nil,
        targetPID: pid_t,
        targetWindowID: CGWindowID = 0,
        targetPoint: CGPoint? = nil,
        riskLevel: RiskLevel = .low,
        isSendOrDestructive: Bool = false,
        isIsolatedUnderlay: Bool = false,
        verifiedAtTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        maxAgeMs: Int = 800
    ) {
        self.actionID = actionID
        self.planID = planID
        self.expectedEpoch = expectedEpoch
        self.expectedGateGeneration = expectedGateGeneration
        self.targetPID = targetPID
        self.targetWindowID = targetWindowID
        self.targetPoint = targetPoint
        self.riskLevel = riskLevel
        self.isSendOrDestructive = isSendOrDestructive
        self.isIsolatedUnderlay = isIsolatedUnderlay
        self.verifiedAtTicks = verifiedAtTicks
        self.maxAgeMs = maxAgeMs
    }

    func isExpired(atTicks nowTicks: UInt64) -> Bool {
        guard maxAgeMs > 0 else { return true }
        guard nowTicks >= verifiedAtTicks else { return false }
        let elapsedNs = nowTicks - verifiedAtTicks
        let (maxAgeNs, overflow) = UInt64(maxAgeMs).multipliedReportingOverflow(by: 1_000_000)
        if overflow { return false }
        return elapsedNs > maxAgeNs
    }
}

enum LedgerEventKind: String, Equatable, Sendable {
    case utteranceBegan
    case utteranceRevised
    case utteranceDeduplicated
    case actionStaged
    case actionPreflighted
    case actionCommitted
    case actionCommitRejected
    case actionVerified
    case actionUnsettled
    case planDiscarded
}

struct LedgerEvent: Equatable, Sendable {
    let seq: UInt64
    let timestampTicks: UInt64
    let kind: LedgerEventKind
    let utteranceID: UInt64
    let revision: UInt64
    let planID: UUID?
    let actionID: UUID?
    let fromState: LedgerActionState?
    let toState: LedgerActionState?
    let reasonCode: String?
}

/// Transactional execution ledger unifying utterance/revision deduplication,
/// preflight tickets, `<50µs` pure-memory CAS dispatch commits, and a fixed 512-slot
/// zero-PII audit ring buffer.
///
/// 3-Tier Acyclic Lock Hierarchy:
/// `@MainActor` / async -> `SpeechExecutionLedger.lock` -> leaf locks
/// (`LiveDispatchGate.lock`, `RealtimeInterruptBus.lock`, `LiveSurfaceMonitor.lock`).
final class SpeechExecutionLedger: @unchecked Sendable {
    static let ringCapacity = 512
    private static let maxTrackedUtterances = 64
    private static let maxTrackedActions = 256

    struct ActionRecord: Equatable, Sendable {
        let actionID: UUID
        let planID: UUID
        let kind: Kind
        var state: LedgerActionState
        let epoch: LedgerEpoch
        var targetPID: pid_t
        var targetWindowID: CGWindowID
        var targetPoint: CGPoint?
        var riskLevel: RiskLevel
        var isSendOrDestructive: Bool
        var isIsolatedUnderlay: Bool
        var preflightedAtTicks: UInt64?
        var dispatchedAtTicks: UInt64?
        var settledAtTicks: UInt64?
        var lastReason: String?
    }

    private struct UtteranceRecord {
        let utteranceID: UInt64
        var revision: UInt64
        var lastHeardFingerprint: UInt64?
        var highestDeliveredRevision: UInt64
    }

    private let lock = NSLock()
    private var nextUtteranceID: UInt64 = 0
    private var activeUtteranceID: UInt64 = 0
    private var utterances: [UInt64: UtteranceRecord] = [:]
    private var utteranceOrder: [UInt64] = []

    private var actions: [UUID: ActionRecord] = [:]
    private var actionOrder: [UUID] = []

    private var ring: [LedgerEvent?] = Array(repeating: nil, count: SpeechExecutionLedger.ringCapacity)
    private var ringHead: Int = 0
    private var ringCount: Int = 0
    private var eventSeq: UInt64 = 0

    init() {}

    // MARK: - Utterance & Revision Tracking

    /// Begins a brand-new utterance with a strictly fresh `utteranceID` and `revision = 1`.
    /// Distinguishes an intentional repeat ("再大一点" spoken again) from an ASR duplicate
    /// callback on the same `utteranceID`.
    @discardableResult
    func beginUtterance(heard: String = "") -> (utteranceID: UInt64, revision: UInt64) {
        let fp = Self.normalizedFingerprint(heard)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }

        nextUtteranceID &+= 1
        if nextUtteranceID == 0 { nextUtteranceID = 1 }
        let uid = nextUtteranceID
        let initialRev: UInt64 = 1
        utterances[uid] = UtteranceRecord(
            utteranceID: uid,
            revision: initialRev,
            lastHeardFingerprint: fp,
            highestDeliveredRevision: 0
        )
        utteranceOrder.append(uid)
        activeUtteranceID = uid
        pruneUtterancesLocked()

        appendEventLocked(
            kind: .utteranceBegan,
            timestampTicks: now,
            utteranceID: uid,
            revision: initialRev,
            planID: nil,
            actionID: nil,
            fromState: nil,
            toState: nil,
            reasonCode: nil
        )
        return (uid, initialRev)
    }

    /// Updates the recognized text for an existing `utteranceID`.
    /// Identical normalized text keeps `revision` unchanged (so duplicate callbacks deduplicate);
    /// genuinely revised text bumps `revision`.
    @discardableResult
    func updateRevision(utteranceID: UInt64, heard: String) -> UInt64 {
        guard utteranceID != 0 else { return 0 }
        let fp = Self.normalizedFingerprint(heard)
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }

        guard var rec = utterances[utteranceID] else { return 0 }
        if let fp, fp != rec.lastHeardFingerprint {
            rec.revision &+= 1
            rec.lastHeardFingerprint = fp
            utterances[utteranceID] = rec
            appendEventLocked(
                kind: .utteranceRevised,
                timestampTicks: now,
                utteranceID: utteranceID,
                revision: rec.revision,
                planID: nil,
                actionID: nil,
                fromState: nil,
                toState: nil,
                reasonCode: nil
            )
        }
        return rec.revision
    }

    /// Atomically determines whether `(utteranceID, revision)` is a duplicate or stale callback.
    /// - Returns `false` once for each fresh `(utteranceID, revision)` and records delivery.
    /// - Returns `true` on duplicate callbacks for the same `(utteranceID, revision)` or older revisions.
    /// - Never deduplicates an identical spoken phrase on a NEW `utteranceID`.
    func shouldDeduplicate(utteranceID: UInt64, revision: UInt64) -> Bool {
        guard utteranceID != 0, revision != 0 else { return true }
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }

        if var rec = utterances[utteranceID] {
            if revision <= rec.highestDeliveredRevision || revision < rec.revision {
                appendEventLocked(
                    kind: .utteranceDeduplicated,
                    timestampTicks: now,
                    utteranceID: utteranceID,
                    revision: revision,
                    planID: nil,
                    actionID: nil,
                    fromState: nil,
                    toState: nil,
                    reasonCode: revision < rec.revision ? "stale_revision" : "duplicate_delivery"
                )
                return true
            }
            rec.highestDeliveredRevision = revision
            if revision > rec.revision {
                rec.revision = revision
            }
            utterances[utteranceID] = rec
            return false
        }

        // External utteranceID not created via beginUtterance: track it deterministically.
        utterances[utteranceID] = UtteranceRecord(
            utteranceID: utteranceID,
            revision: revision,
            lastHeardFingerprint: nil,
            highestDeliveredRevision: revision
        )
        utteranceOrder.append(utteranceID)
        pruneUtterancesLocked()
        return false
    }

    func currentRevision(for utteranceID: UInt64) -> UInt64? {
        lock.lock()
        let rev = utterances[utteranceID]?.revision
        lock.unlock()
        return rev
    }

    var activeUtterance: (utteranceID: UInt64, revision: UInt64) {
        lock.lock()
        let uid = activeUtteranceID
        let rev = utterances[uid]?.revision ?? 0
        lock.unlock()
        return (uid, rev)
    }

    /// Resets only the active utterance pointer while preserving monotonic `nextUtteranceID`
    /// and audit ring history so the next idle speech opens a fresh incrementing `utteranceID`.
    func clearActiveUtterance() {
        lock.lock()
        activeUtteranceID = 0
        lock.unlock()
    }

    /// Snapshots a consistent `LedgerEpoch` respecting strict Tier 2 -> Tier 3 lock order.
    func epochSnapshot(
        utteranceID: UInt64? = nil,
        gate: LiveDispatchGate? = LiveDispatchGate.current,
        surfaceMonitor: LiveSurfaceMonitor = .shared
    ) -> LedgerEpoch {
        lock.lock()
        let uid = utteranceID ?? activeUtteranceID
        let rev = utterances[uid]?.revision ?? 0
        let gateID = gate?.gateID ?? UUID()
        let pauseNumber = gate?.currentPauseNumber ?? 0
        let surface = surfaceMonitor.sequenceSnapshot()
        lock.unlock()
        return LedgerEpoch(
            utteranceID: uid,
            revision: rev,
            gateID: gateID,
            pauseNumber: pauseNumber,
            windowTopologySeq: surface.windowTopologySeq,
            focusSeq: surface.focusSeq
        )
    }

    // MARK: - Transactional Action State Machine

    @discardableResult
    func stageAction(
        actionID: UUID = UUID(),
        planID: UUID,
        kind: Kind,
        epoch: LedgerEpoch,
        targetPID: pid_t = 0,
        targetWindowID: CGWindowID = 0,
        targetPoint: CGPoint? = nil,
        riskLevel: RiskLevel = .low,
        isSendOrDestructive: Bool = false,
        isIsolatedUnderlay: Bool = false
    ) -> UUID {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        defer { lock.unlock() }

        let entry = ActionRecord(
            actionID: actionID,
            planID: planID,
            kind: kind,
            state: .staged,
            epoch: epoch,
            targetPID: targetPID,
            targetWindowID: targetWindowID,
            targetPoint: targetPoint,
            riskLevel: riskLevel,
            isSendOrDestructive: isSendOrDestructive,
            isIsolatedUnderlay: isIsolatedUnderlay,
            preflightedAtTicks: nil,
            dispatchedAtTicks: nil,
            settledAtTicks: nil,
            lastReason: nil
        )
        actions[actionID] = entry
        actionOrder.append(actionID)
        pruneActionsLocked()

        appendEventLocked(
            kind: .actionStaged,
            timestampTicks: now,
            utteranceID: epoch.utteranceID,
            revision: epoch.revision,
            planID: planID,
            actionID: actionID,
            fromState: nil,
            toState: .staged,
            reasonCode: nil
        )
        return actionID
    }

    func markPreflighted(
        actionID: UUID,
        expectedEpoch: LedgerEpoch? = nil,
        expectedGateGeneration: UInt64? = nil,
        targetPID: pid_t? = nil,
        targetWindowID: CGWindowID? = nil,
        targetPoint: CGPoint? = nil,
        riskLevel: RiskLevel? = nil,
        isSendOrDestructive: Bool? = nil,
        isIsolatedUnderlay: Bool? = nil,
        verifiedAtTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        maxAgeMs: Int = 800
    ) -> PreflightTicket? {
        lock.lock()
        defer { lock.unlock() }

        guard var rec = actions[actionID], rec.state == .staged else {
            return nil
        }
        if let expectedEpoch, rec.epoch != expectedEpoch {
            return nil
        }
        if let targetPID { rec.targetPID = targetPID }
        if let targetWindowID { rec.targetWindowID = targetWindowID }
        if let targetPoint { rec.targetPoint = targetPoint }
        if let riskLevel { rec.riskLevel = riskLevel }
        if let isSendOrDestructive { rec.isSendOrDestructive = isSendOrDestructive }
        if let isIsolatedUnderlay { rec.isIsolatedUnderlay = isIsolatedUnderlay }
        rec.state = .preflight
        rec.preflightedAtTicks = verifiedAtTicks
        actions[actionID] = rec

        appendEventLocked(
            kind: .actionPreflighted,
            timestampTicks: verifiedAtTicks,
            utteranceID: rec.epoch.utteranceID,
            revision: rec.epoch.revision,
            planID: rec.planID,
            actionID: actionID,
            fromState: .staged,
            toState: .preflight,
            reasonCode: nil
        )

        return PreflightTicket(
            actionID: actionID,
            planID: rec.planID,
            expectedEpoch: rec.epoch,
            expectedGateGeneration: expectedGateGeneration,
            targetPID: rec.targetPID,
            targetWindowID: rec.targetWindowID,
            targetPoint: rec.targetPoint,
            riskLevel: rec.riskLevel,
            isSendOrDestructive: rec.isSendOrDestructive,
            isIsolatedUnderlay: rec.isIsolatedUnderlay,
            verifiedAtTicks: verifiedAtTicks,
            maxAgeMs: maxAgeMs
        )
    }

    /// `<50µs` pure-memory CAS transitioning `preflight -> dispatched`.
    /// Checks cancellation, secure event input, screen lock, gate openness & epoch,
    /// realtime interrupt bus, live surface monitor fastCheck, and ticket expiry.
    ///
    /// Lock order: Tier 2 (`SpeechExecutionLedger.lock`) -> Tier 3 leaf locks one at a time.
    /// External OS queries (`IsSecureEventInputEnabled`, `AudioInputGuard.shared.isScreenLocked`)
    /// are evaluated BEFORE acquiring `SpeechExecutionLedger.lock`.
    func atomicCommit(
        ticket: PreflightTicket,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        gate: LiveDispatchGate? = LiveDispatchGate.current,
        interruptBus: RealtimeInterruptBus = .shared,
        surfaceMonitor: LiveSurfaceMonitor = .shared,
        expectedVoiceEpoch: UInt64? = nil,
        expectedTakeoverEpoch: UInt64? = nil,
        secureEventInput: Bool = IsSecureEventInputEnabled(),
        screenLocked: Bool = AudioInputGuard.shared.isScreenLocked
    ) -> Bool {
        let taskCancelledPre = Task.isCancelled

        lock.lock()
        defer { lock.unlock() }

        func reject(_ reason: String, currentState: LedgerActionState? = nil) -> Bool {
            appendEventLocked(
                kind: .actionCommitRejected,
                timestampTicks: nowTicks,
                utteranceID: ticket.expectedEpoch.utteranceID,
                revision: ticket.expectedEpoch.revision,
                planID: ticket.planID,
                actionID: ticket.actionID,
                fromState: currentState,
                toState: currentState,
                reasonCode: reason
            )
            return false
        }

        guard var rec = actions[ticket.actionID] else {
            return reject("unknown_action")
        }
        guard rec.state == .preflight else {
            return reject("state_mismatch", currentState: rec.state)
        }
        guard rec.planID == ticket.planID, rec.epoch == ticket.expectedEpoch else {
            return reject("epoch_mismatch", currentState: rec.state)
        }
        guard !taskCancelledPre && !Task.isCancelled else {
            return reject("cancelled", currentState: rec.state)
        }
        guard !secureEventInput else {
            return reject("secure_input", currentState: rec.state)
        }
        guard !screenLocked else {
            return reject("screen_locked", currentState: rec.state)
        }
        guard !ticket.isExpired(atTicks: nowTicks) else {
            return reject("ticket_expired", currentState: rec.state)
        }
        // Tier-3 leaf lock checks (strictly one leaf lock at a time, never nested).
        if let gate {
            guard gate.canCommitLockedSnapshot(
                expectedGateID: ticket.expectedEpoch.gateID,
                expectedGeneration: ticket.expectedGateGeneration,
                expectedPauseNumber: ticket.expectedEpoch.pauseNumber
            ) else {
                return reject("gate_blocked", currentState: rec.state)
            }
        }
        guard interruptBus.isClear(
            expectedVoiceEpoch: expectedVoiceEpoch,
            expectedTakeoverEpoch: expectedTakeoverEpoch
        ) else {
            return reject("interrupt_pending", currentState: rec.state)
        }
        let requireFocus = (rec.kind == .text) || (ticket.isSendOrDestructive && rec.kind == .key)
        guard surfaceMonitor.fastCheck(
            expectedPID: ticket.targetPID,
            expectedTopologySeq: ticket.expectedEpoch.windowTopologySeq,
            expectedFocusSeq: requireFocus ? ticket.expectedEpoch.focusSeq : nil,
            allowOwnPID: ticket.isIsolatedUnderlay
        ) else {
            return reject("surface_changed", currentState: rec.state)
        }

        rec.state = .dispatched
        rec.dispatchedAtTicks = nowTicks
        actions[ticket.actionID] = rec
        appendEventLocked(
            kind: .actionCommitted,
            timestampTicks: nowTicks,
            utteranceID: rec.epoch.utteranceID,
            revision: rec.epoch.revision,
            planID: rec.planID,
            actionID: ticket.actionID,
            fromState: .preflight,
            toState: .dispatched,
            reasonCode: nil
        )
        return true
    }

    @discardableResult
    func markVerified(actionID: UUID, atTicks nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard var rec = actions[actionID], rec.state == .dispatched || rec.state == .unsettled else {
            return false
        }
        let previous = rec.state
        rec.state = .verified
        rec.settledAtTicks = nowTicks
        rec.lastReason = nil
        actions[actionID] = rec

        appendEventLocked(
            kind: .actionVerified,
            timestampTicks: nowTicks,
            utteranceID: rec.epoch.utteranceID,
            revision: rec.epoch.revision,
            planID: rec.planID,
            actionID: actionID,
            fromState: previous,
            toState: .verified,
            reasonCode: nil
        )
        return true
    }

    @discardableResult
    func markUnsettled(
        actionID: UUID,
        reason: String,
        atTicks nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        let safeReason = Self.safeReasonCode(reason)
        lock.lock()
        defer { lock.unlock() }

        guard var rec = actions[actionID], rec.state == .dispatched else {
            return false
        }
        rec.state = .unsettled
        rec.settledAtTicks = nowTicks
        rec.lastReason = safeReason
        actions[actionID] = rec

        appendEventLocked(
            kind: .actionUnsettled,
            timestampTicks: nowTicks,
            utteranceID: rec.epoch.utteranceID,
            revision: rec.epoch.revision,
            planID: rec.planID,
            actionID: actionID,
            fromState: .dispatched,
            toState: .unsettled,
            reasonCode: safeReason
        )
        return true
    }

    @discardableResult
    func discardStaged(
        planID: UUID,
        reason: String,
        atTicks nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Int {
        let safeReason = Self.safeReasonCode(reason)
        lock.lock()
        defer { lock.unlock() }

        var discarded = 0
        var lastEpoch: LedgerEpoch?
        for id in actionOrder {
            guard var rec = actions[id], rec.planID == planID else { continue }
            guard rec.state == .staged || rec.state == .preflight else { continue }
            let previous = rec.state
            rec.state = .discarded
            rec.settledAtTicks = nowTicks
            rec.lastReason = safeReason
            actions[id] = rec
            lastEpoch = rec.epoch
            discarded += 1
            appendEventLocked(
                kind: .planDiscarded,
                timestampTicks: nowTicks,
                utteranceID: rec.epoch.utteranceID,
                revision: rec.epoch.revision,
                planID: planID,
                actionID: id,
                fromState: previous,
                toState: .discarded,
                reasonCode: safeReason
            )
        }
        if discarded == 0, lastEpoch == nil {
            appendEventLocked(
                kind: .planDiscarded,
                timestampTicks: nowTicks,
                utteranceID: activeUtteranceID,
                revision: utterances[activeUtteranceID]?.revision ?? 0,
                planID: planID,
                actionID: nil,
                fromState: nil,
                toState: .discarded,
                reasonCode: safeReason
            )
        }
        return discarded
    }

    // MARK: - Inspection

    func state(for actionID: UUID) -> LedgerActionState? {
        lock.lock()
        let st = actions[actionID]?.state
        lock.unlock()
        return st
    }

    func record(for actionID: UUID) -> ActionRecord? {
        lock.lock()
        let rec = actions[actionID]
        lock.unlock()
        return rec
    }

    func unsettledActionIDs() -> [UUID] {
        lock.lock()
        let ids = actionOrder.filter { actions[$0]?.state == .unsettled }
        lock.unlock()
        return ids
    }

    var eventCount: Int {
        lock.lock()
        let c = ringCount
        lock.unlock()
        return c
    }

    var totalEventsRecorded: UInt64 {
        lock.lock()
        let s = eventSeq
        lock.unlock()
        return s
    }

    func recentEvents(limit: Int = 64) -> [LedgerEvent] {
        guard limit > 0 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let take = min(limit, ringCount)
        guard take > 0 else { return [] }
        var result: [LedgerEvent] = []
        result.reserveCapacity(take)
        let oldestIdx = (ringHead - ringCount + Self.ringCapacity) % Self.ringCapacity
        let startOffset = ringCount - take
        for i in startOffset..<ringCount {
            let idx = (oldestIdx + i) % Self.ringCapacity
            if let ev = ring[idx] {
                result.append(ev)
            }
        }
        return result
    }

    // MARK: - Internal Helpers

    private func appendEventLocked(
        kind: LedgerEventKind,
        timestampTicks: UInt64,
        utteranceID: UInt64,
        revision: UInt64,
        planID: UUID?,
        actionID: UUID?,
        fromState: LedgerActionState?,
        toState: LedgerActionState?,
        reasonCode: String?
    ) {
        eventSeq &+= 1
        let event = LedgerEvent(
            seq: eventSeq,
            timestampTicks: timestampTicks,
            kind: kind,
            utteranceID: utteranceID,
            revision: revision,
            planID: planID,
            actionID: actionID,
            fromState: fromState,
            toState: toState,
            reasonCode: reasonCode
        )
        ring[ringHead] = event
        ringHead = (ringHead + 1) % Self.ringCapacity
        if ringCount < Self.ringCapacity {
            ringCount += 1
        }
    }

    private func pruneUtterancesLocked() {
        while utteranceOrder.count > Self.maxTrackedUtterances {
            let oldest = utteranceOrder.removeFirst()
            if oldest != activeUtteranceID {
                utterances.removeValue(forKey: oldest)
            } else {
                utteranceOrder.append(oldest)
                break
            }
        }
    }

    private func pruneActionsLocked() {
        guard actionOrder.count > Self.maxTrackedActions else { return }
        var remaining: [UUID] = []
        remaining.reserveCapacity(actionOrder.count)
        var toDrop = actionOrder.count - Self.maxTrackedActions
        for id in actionOrder {
            if toDrop > 0, let st = actions[id]?.state,
               st == .verified || st == .discarded || st == .unsettled {
                actions.removeValue(forKey: id)
                toDrop -= 1
            } else {
                remaining.append(id)
            }
        }
        while remaining.count > Self.maxTrackedActions {
            let evicted = remaining.removeFirst()
            actions.removeValue(forKey: evicted)
        }
        actionOrder = remaining
    }

    private static func normalizedFingerprint(_ raw: String) -> UInt64? {
        let norm = raw.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        guard !norm.isEmpty else { return nil }
        // 64-bit FNV-1a hash: deterministic, zero PII stored in ledger.
        var hash: UInt64 = 14695981039346656037
        for byte in norm.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }

    private static func safeReasonCode(_ raw: String) -> String {
        let cleaned = raw.redactedForLog.trimmed
        guard !cleaned.isEmpty else { return "unspecified" }
        return String(cleaned.prefix(48))
    }
}

// MARK: - SpeculativePlanBuffer & SpeculativeCommitValidator

struct StagedSpeculativePlan: Equatable, Sendable {
    let planID: UUID
    let utteranceID: UInt64
    let revision: UInt64
    let partialText: String
    let actions: [Action]
    let rawAssistantReply: String
    let userPromptSent: String
    let expectedKVGeneration: UInt64
    let expectedPrefixEpoch: UInt64
    let syncedMemoryEpoch: UInt64
    let syncedScratchpadEpoch: UInt64
    let turnMemo: String?
    let capturedFrameDigest: [UInt8]
    let targetPID: pid_t
    let targetWindowID: CGWindowID
    let targetBounds: CGRect
    let targetPoint: CGPoint?
    let gateGeneration: UInt64
    let windowTopologySeq: UInt64
    let createdAtTicks: UInt64
    let endpointKey: String
    let targetLabel: String

    /// Backward-compatible alias for `windowTopologySeq` (NEVER `focusSeq`).
    var surfaceSeq: UInt64 { windowTopologySeq }

    init(
        planID: UUID = UUID(),
        utteranceID: UInt64,
        revision: UInt64,
        partialText: String,
        actions: [Action],
        rawAssistantReply: String = "",
        userPromptSent: String = "",
        expectedKVGeneration: UInt64 = 0,
        expectedPrefixEpoch: UInt64 = 0,
        syncedMemoryEpoch: UInt64 = 0,
        syncedScratchpadEpoch: UInt64 = 0,
        turnMemo: String? = nil,
        capturedFrameDigest: [UInt8] = [],
        targetPID: pid_t = 0,
        targetWindowID: CGWindowID = 0,
        targetBounds: CGRect = .zero,
        targetPoint: CGPoint? = nil,
        gateGeneration: UInt64 = 0,
        surfaceSeq: UInt64 = 0,
        createdAtTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        endpointKey: String = "",
        targetLabel: String = ""
    ) {
        self.planID = planID
        self.utteranceID = utteranceID
        self.revision = revision
        self.partialText = partialText
        self.actions = actions
        self.rawAssistantReply = rawAssistantReply
        self.userPromptSent = userPromptSent
        self.expectedKVGeneration = expectedKVGeneration
        self.expectedPrefixEpoch = expectedPrefixEpoch
        self.syncedMemoryEpoch = syncedMemoryEpoch
        self.syncedScratchpadEpoch = syncedScratchpadEpoch
        self.turnMemo = turnMemo
        self.capturedFrameDigest = capturedFrameDigest
        self.targetPID = targetPID
        self.targetWindowID = targetWindowID
        self.targetBounds = targetBounds
        self.targetPoint = targetPoint
        self.gateGeneration = gateGeneration
        self.windowTopologySeq = surfaceSeq
        self.createdAtTicks = createdAtTicks
        self.endpointKey = endpointKey
        self.targetLabel = targetLabel
    }
}

/// Strictly volatile in-memory speculative staging buffer.
/// - At most 1 active in-flight slot per `(utteranceID, endpointKey)`.
/// - Superseding or discarding cancels any in-flight speculative request outside the lock.
/// - `discardAll()` leaves 0 bytes in live KV, WorkingMemory, or SQLite.
final class SpeculativePlanBuffer: @unchecked Sendable {
    struct SlotKey: Hashable, Sendable {
        let utteranceID: UInt64
        let endpointKey: String

        init(utteranceID: UInt64, endpointKey: String) {
            self.utteranceID = utteranceID
            self.endpointKey = endpointKey.trimmed.lowercased()
        }
    }

    private struct Slot {
        var inFlightPlanID: UUID?
        var cancelInFlight: (@Sendable () -> Void)?
        var stagedPlan: StagedSpeculativePlan?
    }

    private static let maxTombstones = 256

    private let lock = NSLock()
    private var slots: [SlotKey: Slot] = [:]
    private var evictedPlanIDs: Set<UUID> = []
    private var evictedPlanOrder: [UUID] = []

    init() {}

    /// Registers a new in-flight speculative task for `(utteranceID, endpointKey)`,
    /// cleanly cancelling and superseding any prior in-flight task or staged plan on that slot.
    @discardableResult
    func beginInFlight(
        utteranceID: UInt64,
        endpointKey: String,
        planID: UUID = UUID(),
        cancel: @escaping @Sendable () -> Void
    ) -> UUID {
        let key = SlotKey(utteranceID: utteranceID, endpointKey: endpointKey)
        let previousCancel: (@Sendable () -> Void)? = lock.withLock {
            let previous = slots[key]
            if let oldID = previous?.inFlightPlanID, oldID != planID {
                recordTombstoneLocked(oldID)
            }
            if let oldStagedID = previous?.stagedPlan?.planID, oldStagedID != planID {
                recordTombstoneLocked(oldStagedID)
            }
            slots[key] = Slot(inFlightPlanID: planID, cancelInFlight: cancel, stagedPlan: nil)
            return previous?.cancelInFlight
        }
        previousCancel?()
        return planID
    }

    /// Stages a completed speculative plan into its `(utteranceID, endpointKey)` slot.
    /// Rejects tombstoned/cancelled plans and stale completions superseded by a newer `beginInFlight`.
    @discardableResult
    func stage(_ plan: StagedSpeculativePlan, endpointKey: String? = nil) -> Bool {
        let key = SlotKey(utteranceID: plan.utteranceID, endpointKey: endpointKey ?? plan.endpointKey)
        return lock.withLock {
            guard !evictedPlanIDs.contains(plan.planID) else {
                return false
            }
            if var existing = slots[key] {
                if let activeID = existing.inFlightPlanID, activeID != plan.planID {
                    return false
                }
                existing.inFlightPlanID = nil
                existing.cancelInFlight = nil
                existing.stagedPlan = plan
                slots[key] = existing
                return true
            }
            slots[key] = Slot(inFlightPlanID: nil, cancelInFlight: nil, stagedPlan: plan)
            return true
        }
    }

    func peek(utteranceID: UInt64, endpointKey: String = "") -> StagedSpeculativePlan? {
        let key = SlotKey(utteranceID: utteranceID, endpointKey: endpointKey)
        return lock.withLock { slots[key]?.stagedPlan }
    }

    /// Atomically consumes and removes the staged plan for single-use commit validation.
    func take(utteranceID: UInt64, endpointKey: String = "") -> StagedSpeculativePlan? {
        let key = SlotKey(utteranceID: utteranceID, endpointKey: endpointKey)
        let (plan, cancelFn): (StagedSpeculativePlan?, (@Sendable () -> Void)?) = lock.withLock {
            guard let slot = slots.removeValue(forKey: key) else { return (nil, nil) }
            if let inFlightID = slot.inFlightPlanID {
                recordTombstoneLocked(inFlightID)
            }
            if let stagedID = slot.stagedPlan?.planID {
                recordTombstoneLocked(stagedID)
            }
            return (slot.stagedPlan, slot.cancelInFlight)
        }
        cancelFn?()
        return plan
    }

    func supersede(utteranceID: UInt64, endpointKey: String? = nil) {
        let cancels: [@Sendable () -> Void] = lock.withLock {
            if let endpointKey {
                let key = SlotKey(utteranceID: utteranceID, endpointKey: endpointKey)
                guard let removed = slots.removeValue(forKey: key) else {
                    return []
                }
                if let inFlightID = removed.inFlightPlanID {
                    recordTombstoneLocked(inFlightID)
                }
                if let stagedID = removed.stagedPlan?.planID {
                    recordTombstoneLocked(stagedID)
                }
                return removed.cancelInFlight.map { [$0] } ?? []
            }
            var collected: [@Sendable () -> Void] = []
            let matchingKeys = slots.keys.filter { $0.utteranceID == utteranceID }
            for key in matchingKeys {
                if let removed = slots.removeValue(forKey: key) {
                    if let inFlightID = removed.inFlightPlanID {
                        recordTombstoneLocked(inFlightID)
                    }
                    if let stagedID = removed.stagedPlan?.planID {
                        recordTombstoneLocked(stagedID)
                    }
                    if let fn = removed.cancelInFlight {
                        collected.append(fn)
                    }
                }
            }
            return collected
        }
        for cancel in cancels {
            cancel()
        }
    }

    func discardAll() {
        let cancels: [@Sendable () -> Void] = lock.withLock {
            var collected: [@Sendable () -> Void] = []
            for slot in slots.values {
                if let inFlightID = slot.inFlightPlanID {
                    recordTombstoneLocked(inFlightID)
                }
                if let stagedID = slot.stagedPlan?.planID {
                    recordTombstoneLocked(stagedID)
                }
                if let fn = slot.cancelInFlight {
                    collected.append(fn)
                }
            }
            slots.removeAll()
            return collected
        }
        for cancel in cancels {
            cancel()
        }
    }

    private func recordTombstoneLocked(_ planID: UUID) {
        guard evictedPlanIDs.insert(planID).inserted else { return }
        evictedPlanOrder.append(planID)
        if evictedPlanOrder.count > Self.maxTombstones {
            let evicted = evictedPlanOrder.removeFirst()
            evictedPlanIDs.remove(evicted)
        }
    }

    var activeSlotCount: Int {
        lock.withLock { slots.count }
    }

    var stagedPlanCount: Int {
        lock.withLock { slots.values.reduce(0) { $0 + ($1.stagedPlan != nil ? 1 : 0) } }
    }
}

/// Deterministic `<0.1ms` 4-way speculative commit verification automaton (G1-G4).
enum SpeculativeCommitValidator {
    enum RejectionReason: Equatable, Sendable {
        case emptyActions
        case g1NonReversibleAction(Kind)
        case g1IrreversibleTargetLabel(String)
        case g2EmptyFinalUtterance
        case g2PrefixRewritten
        case g2ControlSuffixForbiddenToken(String)
        case g3PlanExpired
        case g3EpochMismatch
        case g3GateGenerationMismatch
        case g3SurfaceSeqMismatch
        case g3PIDMismatch
        case g3WindowMismatch
        case g3BoundsDrifted
        case g3VisualPatchDrifted(Double)
        case g4EphemeralSurface
        case g4SecureEventInput
        case g4ProtectedOrWindowControlRect
    }

    enum Decision: Equatable, Sendable {
        case commit(step1: Action, strippedTailCount: Int, dictationPayload: String?)
        case reject(RejectionReason)

        var isCommit: Bool {
            if case .commit = self { return true }
            return false
        }
    }

    struct ValidationContext: Sendable {
        let finalUtterance: String
        let currentEpoch: LedgerEpoch
        let expectedEpoch: LedgerEpoch?
        let currentGateGeneration: UInt64
        /// Current window topology sequence (`LiveSurfaceMonitor.currentWindowTopologySeq` ONLY; never `focusSeq`).
        let currentSurfaceSeq: UInt64
        let currentPID: pid_t
        let currentWindowID: CGWindowID
        let currentBounds: CGRect
        let currentFrameDigest: [UInt8]?
        let targetLabel: String
        let isEphemeralSurface: Bool
        let isSecureEventInput: Bool
        let targetInProtectedOrWindowControlRect: Bool
        let nowTicks: UInt64
        let maxPlanAgeMs: Int
        let maxPatchDelta: Double

        init(
            finalUtterance: String,
            currentEpoch: LedgerEpoch,
            expectedEpoch: LedgerEpoch? = nil,
            currentGateGeneration: UInt64,
            currentSurfaceSeq: UInt64,
            currentPID: pid_t,
            currentWindowID: CGWindowID,
            currentBounds: CGRect,
            currentFrameDigest: [UInt8]? = nil,
            targetLabel: String = "",
            isEphemeralSurface: Bool = false,
            isSecureEventInput: Bool = IsSecureEventInputEnabled(),
            targetInProtectedOrWindowControlRect: Bool = false,
            nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
            maxPlanAgeMs: Int = 2500,
            maxPatchDelta: Double = 0.015
        ) {
            self.finalUtterance = finalUtterance
            self.currentEpoch = currentEpoch
            self.expectedEpoch = expectedEpoch
            self.currentGateGeneration = currentGateGeneration
            self.currentSurfaceSeq = currentSurfaceSeq
            self.currentPID = currentPID
            self.currentWindowID = currentWindowID
            self.currentBounds = currentBounds
            self.currentFrameDigest = currentFrameDigest
            self.targetLabel = targetLabel
            self.isEphemeralSurface = isEphemeralSurface
            self.isSecureEventInput = isSecureEventInput
            self.targetInProtectedOrWindowControlRect = targetInProtectedOrWindowControlRect
            self.nowTicks = nowTicks
            self.maxPlanAgeMs = maxPlanAgeMs
            self.maxPatchDelta = maxPatchDelta
        }
    }

    static let reversibleStep1Kinds: Set<Kind> = [
        .activate, .click, .clickElement, .move, .scroll
    ]

    static let dictationDelimiters: [String] = [
        "发个消息说", "发消息说", "回复说", "跟他说", "对他说", "输入", "写下"
    ]

    private static let inputNounCompoundSuffixes: [String] = [
        "框", "法", "栏", "源", "端", "区", "项", "账号", "密码"
    ]

    static let controlForbiddenTokens: [String] = [
        "先别", "不要", "先不", "不用", "算了", "取消", "撤回",
        "不对", "错了", "说错", "不是", "换成", "改成", "改为",
        "或者", "还是", "等等", "等一下", "重来", "重说", "暂停",
        "不", "别", "勿", "停", "换", "改", "错", "撤", "慢", "吗", "？", "?"
    ]

    static let controlForbiddenASCIITokens: [String] = [
        "don't", "dont", "no", "not", "stop", "wait", "cancel",
        "instead", "actually", "wrong", "undo", "or"
    ]

    private static let payloadAbortRepairCues: [String] = [
        "算了", "不对", "说错", "撤回", "取消", "停下",
        "先别发", "不要发", "别发", "先别点", "不要点", "别点"
    ]

    private static let irreversibleCJKLabels: [String] = [
        "发送", "删除", "删掉", "清空", "付款", "支付", "结算",
        "购买", "下单", "提交", "注销", "移除", "关闭", "退出",
        "卸载", "转账",
        "发布", "发表", "转发", "充值", "提现", "汇款", "打款",
        "结账", "扣款", "格式化", "关机", "重启", "废纸篓",
        "登出", "退出登录", "确认", "确定", "撤销", "重置",
        "授权", "允许", "退订", "批准"
    ]

    private static let irreversibleASCIILabels: [String] = [
        "send", "delete", "pay", "submit", "remove", "close",
        "purchase", "checkout", "transfer", "clear", "quit",
        "publish", "post", "confirm", "uninstall", "logout",
        "signout", "reset", "trash", "approve", "allow",
        "unsubscribe", "discard"
    ]

    private static let ignorableControlPunctuation: Set<Character> = Set(
        "，,。.!！；;、：:\"'“”‘’「」()（）…·~～-—_"
    )

    static func validate(plan: StagedSpeculativePlan, context: ValidationContext) -> Decision {
        // G1: Step-1 reversible action algebra only (strip batch tail a2...).
        guard let step1 = plan.actions.first else {
            return .reject(.emptyActions)
        }
        if let g1Failure = isReversibleStep1(
            step1,
            targetLabel: context.targetLabel,
            extraLabels: [plan.targetLabel]
        ) {
            return .reject(g1Failure)
        }

        // G2: Dictation-delimited zero-negation control & payload abort/self-repair check.
        let g2 = validateControlUtterance(partial: plan.partialText, final: context.finalUtterance)
        if let g2Failure = g2.rejection {
            return .reject(g2Failure)
        }

        // G3: Fail-closed expiry + monotonic LedgerEpoch + gateGeneration + windowTopologySeq (NEVER focusSeq) + window/bounds (±2pt) + patch match.
        guard context.maxPlanAgeMs > 0, context.nowTicks >= plan.createdAtTicks else {
            return .reject(.g3PlanExpired)
        }
        let elapsedNs = context.nowTicks - plan.createdAtTicks
        let (limitNs, overflow) = UInt64(context.maxPlanAgeMs).multipliedReportingOverflow(by: 1_000_000)
        if !overflow && elapsedNs > limitNs {
            return .reject(.g3PlanExpired)
        }
        guard context.currentEpoch.utteranceID == plan.utteranceID,
              context.currentEpoch.revision >= plan.revision else {
            return .reject(.g3EpochMismatch)
        }
        if let expected = context.expectedEpoch {
            guard context.currentEpoch.utteranceID == expected.utteranceID,
                  context.currentEpoch.gateID == expected.gateID,
                  context.currentEpoch.pauseNumber == expected.pauseNumber,
                  context.currentEpoch.windowTopologySeq == expected.windowTopologySeq,
                  context.currentEpoch.revision >= expected.revision else {
                return .reject(.g3EpochMismatch)
            }
        }
        guard context.currentGateGeneration == plan.gateGeneration else {
            return .reject(.g3GateGenerationMismatch)
        }
        guard context.currentSurfaceSeq == plan.windowTopologySeq,
              context.currentEpoch.windowTopologySeq == plan.windowTopologySeq else {
            return .reject(.g3SurfaceSeqMismatch)
        }
        let requiresSurfaceAnchor = step1.kind == .click || step1.kind == .clickElement || step1.kind == .scroll
        if requiresSurfaceAnchor {
            guard plan.targetPID > 0 else { return .reject(.g3PIDMismatch) }
            guard plan.targetWindowID != 0 else { return .reject(.g3WindowMismatch) }
            guard !plan.targetBounds.isEmpty else { return .reject(.g3BoundsDrifted) }
        }
        if plan.targetPID > 0 && context.currentPID != plan.targetPID {
            return .reject(.g3PIDMismatch)
        }
        if plan.targetWindowID != 0 && context.currentWindowID != plan.targetWindowID {
            return .reject(.g3WindowMismatch)
        }
        if !plan.targetBounds.isEmpty {
            let tol: CGFloat = 2.0
            let boundsMatch =
                abs(plan.targetBounds.minX - context.currentBounds.minX) <= tol &&
                abs(plan.targetBounds.minY - context.currentBounds.minY) <= tol &&
                abs(plan.targetBounds.width - context.currentBounds.width) <= tol &&
                abs(plan.targetBounds.height - context.currentBounds.height) <= tol
            if !boundsMatch {
                return .reject(.g3BoundsDrifted)
            }
        }
        if !plan.capturedFrameDigest.isEmpty,
           let currentDigest = context.currentFrameDigest,
           !currentDigest.isEmpty {
            let delta = Core.change(plan.capturedFrameDigest, currentDigest)
            if !(delta < context.maxPatchDelta) {
                return .reject(.g3VisualPatchDrifted(delta))
            }
        }

        // G4: Privacy, secure event input & protected/window-control guard.
        if context.isEphemeralSurface {
            return .reject(.g4EphemeralSurface)
        }
        if context.isSecureEventInput {
            return .reject(.g4SecureEventInput)
        }
        if context.targetInProtectedOrWindowControlRect {
            return .reject(.g4ProtectedOrWindowControlRect)
        }

        return .commit(
            step1: step1,
            strippedTailCount: max(0, plan.actions.count - 1),
            dictationPayload: g2.payload
        )
    }

    static func isReversibleStep1(
        _ action: Action,
        targetLabel: String = "",
        extraLabels: [String] = []
    ) -> RejectionReason? {
        guard reversibleStep1Kinds.contains(action.kind) else {
            return .g1NonReversibleAction(action.kind)
        }
        if action.kind == .click {
            let clickCount = action.count ?? 1
            let rawButton = action.button?.trimmed.lowercased() ?? ""
            let effectiveButton = rawButton.isEmpty ? "left" : rawButton
            guard clickCount == 1 && effectiveButton == "left" else {
                return .g1NonReversibleAction(.click)
            }
        }
        let labels = [targetLabel, action.label ?? ""] + extraLabels
        for raw in labels {
            let trimmed = raw.trimmed
            guard !trimmed.isEmpty else { continue }
            if let hit = firstIrreversibleLabelToken(in: trimmed) {
                return .g1IrreversibleTargetLabel(hit)
            }
        }
        return nil
    }

    /// Splits an utterance at the first explicit dictation payload delimiter into
    /// `(controlIncludingDelimiter, payloadAfterDelimiter)`.
    /// Guards `"输入"` against UI noun compounds (e.g. `"输入框"`, `"输入法"`, `"输入栏"`).
    static func splitDictation(_ text: String) -> (control: String, payload: String?) {
        var bestRange: Range<String.Index>?
        for delimiter in dictationDelimiters {
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: delimiter, range: searchStart..<text.endIndex) {
                if delimiter == "输入" {
                    let after = text[range.upperBound...]
                    if inputNounCompoundSuffixes.contains(where: { after.hasPrefix($0) }) {
                        searchStart = range.upperBound
                        continue
                    }
                }
                if let current = bestRange {
                    if range.lowerBound < current.lowerBound ||
                        (range.lowerBound == current.lowerBound &&
                         text.distance(from: range.lowerBound, to: range.upperBound) >
                         text.distance(from: current.lowerBound, to: current.upperBound)) {
                        bestRange = range
                    }
                } else {
                    bestRange = range
                }
                break
            }
        }
        guard let splitRange = bestRange else {
            return (text, nil)
        }
        let control = String(text[..<splitRange.upperBound])
        let payload = String(text[splitRange.upperBound...])
        return (control, payload)
    }

    static func validateControlUtterance(
        partial: String,
        final: String
    ) -> (payload: String?, rejection: RejectionReason?) {
        let trimmedFinal = final.trimmed
        guard !trimmedFinal.isEmpty else {
            return (nil, .g2EmptyFinalUtterance)
        }

        let finalSplit = splitDictation(trimmedFinal)
        let partialSplit = splitDictation(partial.trimmed)

        let normPartial = normalizeControlPreservingQuestions(partialSplit.control)
        let normFinal = normalizeControlPreservingQuestions(finalSplit.control)

        if !normPartial.isEmpty {
            guard normFinal.hasPrefix(normPartial) else {
                return (nil, .g2PrefixRewritten)
            }
        }

        // Check forbidden CJK/question tokens across the ENTIRE normalized control prefix
        // (catches pre-existing negations, questions, and boundary-split pairs like "不" | "对").
        if let forbidden = firstForbiddenControlToken(in: normFinal) {
            return (nil, .g2ControlSuffixForbiddenToken(forbidden))
        }
        // Check word-boundary-matched English cancel/negation/wait tokens on raw control text.
        if let forbiddenASCII = firstASCIIWordToken(in: finalSplit.control, tokens: controlForbiddenASCIITokens) {
            return (nil, .g2ControlSuffixForbiddenToken(forbiddenASCII))
        }

        // When a non-empty dictation payload exists, allow natural prose ("我不去了") while still
        // rejecting explicit stop commands or abort/self-repair cues inside the payload.
        if let rawPayload = finalSplit.payload {
            let trimmedPayload = rawPayload.trimmed
            if !trimmedPayload.isEmpty {
                if SpeechBargeIn.isStop(trimmedPayload, partial: false) {
                    return (nil, .g2ControlSuffixForbiddenToken("stop"))
                }
                if let stopSplit = SpeechBargeIn.splitStop(trimmedPayload, partial: false) {
                    return (nil, .g2ControlSuffixForbiddenToken(stopSplit.stop))
                }
                let normPayload = normalizeControlPreservingQuestions(trimmedPayload)
                for cue in payloadAbortRepairCues {
                    if normPayload.contains(cue) {
                        return (nil, .g2ControlSuffixForbiddenToken(cue))
                    }
                }
            }
        }

        return (finalSplit.payload, nil)
    }

    private static func normalizeControlPreservingQuestions(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text.lowercased() {
            if ch.isWhitespace || ignorableControlPunctuation.contains(ch) {
                continue
            }
            out.append(ch)
        }
        return out
    }

    private static func firstForbiddenControlToken(in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        for token in controlForbiddenTokens {
            if text.contains(token) {
                return token
            }
        }
        return nil
    }

    private static func firstIrreversibleLabelToken(in label: String) -> String? {
        for token in irreversibleCJKLabels {
            if label.contains(token) {
                return token
            }
        }
        return firstASCIIWordToken(in: label, tokens: irreversibleASCIILabels)
    }

    private static func firstASCIIWordToken(in raw: String, tokens: [String]) -> String? {
        guard !raw.isEmpty else { return nil }
        let normalized = raw
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
            .lowercased()
        let scalars = Array(normalized.unicodeScalars)
        let n = scalars.count
        func isASCIIWordChar(_ u: UnicodeScalar) -> Bool {
            (u.value >= 97 && u.value <= 122) || (u.value >= 48 && u.value <= 57) || u == "_"
        }
        for token in tokens {
            let needle = Array(token.unicodeScalars)
            let m = needle.count
            guard m <= n else { continue }
            var i = 0
            while i <= n - m {
                var matched = true
                for k in 0..<m {
                    if scalars[i + k] != needle[k] {
                        matched = false
                        break
                    }
                }
                if matched {
                    let leftOK = (i == 0) || !isASCIIWordChar(scalars[i - 1])
                    let rightOK = (i + m == n) || !isASCIIWordChar(scalars[i + m])
                    if leftOK && rightOK {
                        return token
                    }
                }
                i += 1
            }
        }
        return nil
    }
}
