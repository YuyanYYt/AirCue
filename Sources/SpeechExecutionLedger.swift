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

    /// Clears ONLY any pending voice interrupt while strictly preserving any pending
    /// physical mouse takeover (`pendingTakeoverEpochValue` / `pendingTakeoverSetTicks`).
    func clearPendingVoiceInterrupt() {
        lock.lock()
        pendingVoiceEpochValue = 0
        pendingVoiceSetTicks = 0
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
    /// External OS queries (`TurboPrivacyPolicy.isLiveSecureInputBlocked()`, `AudioInputGuard.shared.isScreenLocked`)
    /// are evaluated BEFORE acquiring `SpeechExecutionLedger.lock`.
    func atomicCommit(
        ticket: PreflightTicket,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        gate: LiveDispatchGate? = LiveDispatchGate.current,
        interruptBus: RealtimeInterruptBus = .shared,
        surfaceMonitor: LiveSurfaceMonitor = .shared,
        expectedVoiceEpoch: UInt64? = nil,
        expectedTakeoverEpoch: UInt64? = nil,
        secureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked(),
        screenLocked: Bool = AudioInputGuard.shared.isScreenLocked
    ) -> Bool {
        let taskCancelledPre = Task.isCancelled
        let privacyEnforced = TurboPrivacyPolicy.isPrivacyEnforced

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
        guard !(privacyEnforced && secureEventInput) else {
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

// MARK: - EpochClaimLedger (Tier-2 Lock)

struct EpochClaim: Equatable, Sendable {
    let epoch: Int
    var taskID: UUID
    var committedText: String
    var step1Dispatched: Bool
    var boundDelegationID: String?
    var dispatchedSummary: String? = nil
    var sessionScope: String? = nil

    init(
        epoch: Int,
        taskID: UUID = UUID(),
        committedText: String,
        step1Dispatched: Bool = false,
        boundDelegationID: String? = nil,
        dispatchedSummary: String? = nil,
        sessionScope: String? = nil
    ) {
        self.epoch = epoch
        self.taskID = taskID
        self.committedText = committedText
        self.step1Dispatched = step1Dispatched
        self.boundDelegationID = Self.normalizedNonEmpty(boundDelegationID)
        self.dispatchedSummary = Self.normalizedNonEmpty(dispatchedSummary)
        self.sessionScope = Self.normalizedNonEmpty(sessionScope)
    }

    fileprivate static func normalizedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmed, !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

struct StreamingSlotCursor: Equatable, Sendable {
    let planID: UUID
    var epoch: Int
    var nextSlot: Int
    var aborted: Bool

    init(planID: UUID, epoch: Int, nextSlot: Int = 0, aborted: Bool = false) {
        self.planID = planID
        self.epoch = epoch
        self.nextSlot = max(0, nextSlot)
        self.aborted = aborted
    }
}

/// Tier-2 turn-epoch & streaming-slot claim ledger preventing duplicate Channel-2 execution
/// across mid-speech speculative promotion, fast-transcript launch, late Bailian `delegate_task`,
/// late OpenAI `session.delegation.created`, and progressive SSE action slots.
///
/// Lock-ordering invariant: `@MainActor` -> Tier-2 (`EpochClaimLedger.lock`) -> Tier-3 leaf locks.
/// NEVER nested inside another Tier-2 lock or any Tier-3 leaf lock; ZERO callbacks invoked while locked.
final class EpochClaimLedger: @unchecked Sendable {
    enum ClaimOutcome: Equatable, Sendable {
        case claimed(EpochClaim)
        case duplicate(existing: EpochClaim)
        case staleEpoch(floor: Int)

        var isClaimed: Bool {
            if case .claimed = self { return true }
            return false
        }
    }

    static let defaultMaxClaims = 64
    static let defaultMaxStreamingPlans = 64

    let maxClaims: Int
    let maxStreamingPlans: Int

    private let lock = NSLock()
    private var activeSessionScope: String? = nil
    private var retiredSessionScopes: Set<String> = []
    private var retiredSessionScopeOrder: [String] = []
    private var retiredEpochFloor: Int = 0
    private var claims: [Int: EpochClaim] = [:]
    private var claimOrder: [Int] = []
    private var delegationToEpoch: [String: Int] = [:]

    private var streamingCursors: [UUID: StreamingSlotCursor] = [:]
    private var streamingOrder: [UUID] = []
    private var abortedEpochs: Set<Int> = []
    private var abortedEpochOrder: [Int] = []

    init(
        maxClaims: Int = EpochClaimLedger.defaultMaxClaims,
        maxStreamingPlans: Int = EpochClaimLedger.defaultMaxStreamingPlans
    ) {
        self.maxClaims = max(1, maxClaims)
        self.maxStreamingPlans = max(1, maxStreamingPlans)
    }

    var claimCount: Int {
        lock.withLock { claims.count }
    }

    var evictedEpochFloor: Int {
        lock.withLock { retiredEpochFloor }
    }

    private func recordRetiredSessionScopeLocked(_ scope: String) {
        guard retiredSessionScopes.insert(scope).inserted else { return }
        retiredSessionScopeOrder.append(scope)
        while retiredSessionScopeOrder.count > maxClaims {
            let evicted = retiredSessionScopeOrder.removeFirst()
            retiredSessionScopes.remove(evicted)
        }
    }

    private func removeRetiredSessionScopeLocked(_ scope: String) {
        if retiredSessionScopes.remove(scope) != nil {
            retiredSessionScopeOrder.removeAll { $0 == scope }
        }
    }

    private func resetEpochClaimsLocked(newScope: String?) {
        if let old = activeSessionScope, old != newScope {
            recordRetiredSessionScopeLocked(old)
        }
        retiredEpochFloor = 0
        claims.removeAll(keepingCapacity: false)
        claimOrder.removeAll(keepingCapacity: false)
        delegationToEpoch.removeAll(keepingCapacity: false)
        abortedEpochs.removeAll(keepingCapacity: false)
        abortedEpochOrder.removeAll(keepingCapacity: false)
        for id in streamingOrder {
            streamingCursors[id]?.epoch = 0
        }
        activeSessionScope = newScope
    }

    /// Resets turn-epoch claims and aborted-epoch fences for a new voice session or reconnect scope,
    /// while strictly preserving `streamingCursors` and `streamingOrder` for any in-flight `SerialActionPipeline`.
    func resetEpochClaims(newScope: String? = nil) {
        let cleanScope = EpochClaim.normalizedNonEmpty(newScope)
        lock.withLock {
            if let incoming = cleanScope {
                removeRetiredSessionScopeLocked(incoming)
            }
            resetEpochClaimsLocked(newScope: cleanScope)
        }
    }

    /// Atomically claims `epoch` once (bounded to 64 entries with monotonic eviction floor).
    /// When a late `delegate_task` (`call_id`) or `session.delegation.created` (`delegation_id`) arrives
    /// for an already-claimed `epoch`, binds `boundDelegationID` onto the existing claim and returns `.duplicate`.
    @discardableResult
    func tryClaimEpoch(
        _ epoch: Int,
        taskID: UUID = UUID(),
        committedText: String,
        step1Dispatched: Bool = false,
        boundDelegationID: String? = nil,
        sessionScope: String? = nil
    ) -> ClaimOutcome {
        let cleanDelID = EpochClaim.normalizedNonEmpty(boundDelegationID)
        let cleanScope = EpochClaim.normalizedNonEmpty(sessionScope)
        return lock.withLock {
            guard epoch > 0 else {
                return .staleEpoch(floor: retiredEpochFloor)
            }
            if let scope = cleanScope {
                if retiredSessionScopes.contains(scope) {
                    return .staleEpoch(floor: retiredEpochFloor)
                }
                if activeSessionScope != scope {
                    resetEpochClaimsLocked(newScope: scope)
                }
            }
            guard epoch > retiredEpochFloor else {
                return .staleEpoch(floor: retiredEpochFloor)
            }
            if var existing = claims[epoch] {
                if let cleanDelID,
                   existing.boundDelegationID == nil,
                   (delegationToEpoch[cleanDelID] == nil || delegationToEpoch[cleanDelID] == epoch) {
                    existing.boundDelegationID = cleanDelID
                    claims[epoch] = existing
                    delegationToEpoch[cleanDelID] = epoch
                }
                return .duplicate(existing: existing)
            }
            if let cleanDelID,
               let mappedEpoch = delegationToEpoch[cleanDelID],
               let existing = claims[mappedEpoch] {
                return .duplicate(existing: existing)
            }

            let created = EpochClaim(
                epoch: epoch,
                taskID: taskID,
                committedText: committedText,
                step1Dispatched: step1Dispatched,
                boundDelegationID: cleanDelID,
                sessionScope: cleanScope ?? activeSessionScope
            )
            claims[epoch] = created
            claimOrder.append(epoch)
            if let cleanDelID {
                delegationToEpoch[cleanDelID] = epoch
            }
            while claimOrder.count > maxClaims {
                let evictedEpoch = claimOrder.removeFirst()
                if evictedEpoch > retiredEpochFloor {
                    retiredEpochFloor = evictedEpoch
                }
                if let evictedClaim = claims.removeValue(forKey: evictedEpoch),
                   let evictedDel = evictedClaim.boundDelegationID,
                   delegationToEpoch[evictedDel] == evictedEpoch {
                    delegationToEpoch.removeValue(forKey: evictedDel)
                }
            }
            return .claimed(created)
        }
    }

    /// Boolean CAS convenience wrapper returning `true` iff `epoch` was newly claimed by this caller.
    @discardableResult
    func claimEpoch(
        _ epoch: Int,
        taskID: UUID = UUID(),
        committedText: String,
        step1Dispatched: Bool = false,
        boundDelegationID: String? = nil,
        sessionScope: String? = nil
    ) -> Bool {
        tryClaimEpoch(
            epoch,
            taskID: taskID,
            committedText: committedText,
            step1Dispatched: step1Dispatched,
            boundDelegationID: boundDelegationID,
            sessionScope: sessionScope
        ).isClaimed
    }

    /// Atomically binds a late Bailian `call_id` or OpenAI `delegation_id` to an already-claimed `epoch`.
    @discardableResult
    func bindDelegationID(_ delegationID: String, toEpoch epoch: Int, sessionScope: String? = nil) -> EpochClaim? {
        guard let cleanDelID = EpochClaim.normalizedNonEmpty(delegationID), epoch > 0 else {
            return nil
        }
        let cleanScope = EpochClaim.normalizedNonEmpty(sessionScope)
        return lock.withLock {
            if let scope = cleanScope,
               retiredSessionScopes.contains(scope) || (activeSessionScope != nil && activeSessionScope != scope) {
                return nil
            }
            guard var existing = claims[epoch] else { return nil }
            if let oldDel = existing.boundDelegationID, oldDel != cleanDelID {
                return existing
            }
            if let mappedEpoch = delegationToEpoch[cleanDelID], mappedEpoch != epoch {
                return existing
            }
            existing.boundDelegationID = cleanDelID
            claims[epoch] = existing
            delegationToEpoch[cleanDelID] = epoch
            return existing
        }
    }

    /// Single-winner CAS marking `step1Dispatched = true` on `epoch` (`true` on `false -> true` transition).
    @discardableResult
    func markStep1Dispatched(
        epoch: Int,
        committedText: String? = nil,
        dispatchedSummary: String? = nil
    ) -> Bool {
        guard epoch > 0 else { return false }
        let cleanSummary = EpochClaim.normalizedNonEmpty(dispatchedSummary)
        return lock.withLock {
            guard var existing = claims[epoch] else { return false }
            if let committedText, !committedText.trimmed.isEmpty {
                existing.committedText = committedText
            }
            if let cleanSummary {
                existing.dispatchedSummary = cleanSummary
            }
            guard !existing.step1Dispatched else {
                claims[epoch] = existing
                return false
            }
            existing.step1Dispatched = true
            claims[epoch] = existing
            return true
        }
    }

    func dispatchedSummary(forEpoch epoch: Int) -> String? {
        guard epoch > 0 else { return nil }
        return lock.withLock { claims[epoch]?.dispatchedSummary }
    }

    @discardableResult
    func updateCommittedText(_ committedText: String, forEpoch epoch: Int) -> EpochClaim? {
        guard epoch > 0 else { return nil }
        return lock.withLock {
            guard var existing = claims[epoch] else { return nil }
            existing.committedText = committedText
            claims[epoch] = existing
            return existing
        }
    }

    func claim(forEpoch epoch: Int) -> EpochClaim? {
        lock.withLock { claims[epoch] }
    }

    func claim(forDelegationID delegationID: String) -> EpochClaim? {
        guard let cleanDelID = EpochClaim.normalizedNonEmpty(delegationID) else { return nil }
        return lock.withLock {
            guard let epoch = delegationToEpoch[cleanDelID] else { return nil }
            return claims[epoch]
        }
    }

    func isEpochClaimed(_ epoch: Int, sessionScope: String? = nil) -> Bool {
        guard epoch > 0 else { return false }
        let cleanScope = EpochClaim.normalizedNonEmpty(sessionScope)
        return lock.withLock {
            if let scope = cleanScope,
               retiredSessionScopes.contains(scope) || (activeSessionScope != nil && activeSessionScope != scope) {
                return false
            }
            return epoch <= retiredEpochFloor || claims[epoch] != nil
        }
    }

    /// Atomically rolls back an active `epoch` claim (optionally matching `taskID`) when speculative
    /// or early-clause task startup/enqueue declines, without rewinding `retiredEpochFloor`.
    @discardableResult
    func releaseEpoch(_ epoch: Int, taskID: UUID? = nil) -> Bool {
        guard epoch > 0 else { return false }
        return lock.withLock {
            guard let existing = claims[epoch] else { return false }
            if let taskID, existing.taskID != taskID {
                return false
            }
            claims.removeValue(forKey: epoch)
            claimOrder.removeAll { $0 == epoch }
            if let delID = existing.boundDelegationID, delegationToEpoch[delID] == epoch {
                delegationToEpoch.removeValue(forKey: delID)
            }
            let orphanDelKeys = delegationToEpoch.compactMap { $0.value == epoch ? $0.key : nil }
            for key in orphanDelKeys {
                delegationToEpoch.removeValue(forKey: key)
            }
            return true
        }
    }

    // MARK: - Monotonic Streaming Slot Cursor

    /// Atomic CAS for progressive streaming action execution:
    /// succeeds iff `slotIndex == nextSlot && !aborted` (and matching `epoch`), advancing `nextSlot = slotIndex + 1`.
    func claimStreamingSlot(planID: UUID, slotIndex: Int, epoch: Int) -> Bool {
        guard slotIndex >= 0 else { return false }
        return lock.withLock {
            if epoch > 0 && (epoch <= retiredEpochFloor || abortedEpochs.contains(epoch)) {
                return false
            }
            if var cursor = streamingCursors[planID] {
                guard !cursor.aborted,
                      (cursor.epoch == 0 || epoch == 0 || cursor.epoch == epoch),
                      slotIndex == cursor.nextSlot else {
                    return false
                }
                cursor.nextSlot = slotIndex + 1
                streamingCursors[planID] = cursor
                return true
            }
            guard slotIndex == 0 else { return false }
            let created = StreamingSlotCursor(
                planID: planID,
                epoch: epoch,
                nextSlot: 1,
                aborted: false
            )
            insertStreamingCursorLocked(created)
            return true
        }
    }

    /// Atomically latches `aborted = true` for `planID` (on Esc, hard-stop, or window-jump).
    /// Pre-creates an aborted tombstone cursor if slot 0 has not arrived yet so late slots fail closed.
    func abortStreamingPlan(planID: UUID) {
        lock.withLock {
            if var existing = streamingCursors[planID] {
                existing.aborted = true
                streamingCursors[planID] = existing
            } else {
                insertStreamingCursorLocked(
                    StreamingSlotCursor(planID: planID, epoch: 0, nextSlot: 0, aborted: true)
                )
            }
        }
    }

    /// Atomically aborts all streaming plans associated with `epoch` and fences future plans on `epoch`.
    func abortStreamingPlans(forEpoch epoch: Int) {
        guard epoch > 0 else { return }
        lock.withLock {
            recordAbortedEpochLocked(epoch)
            for (id, var cursor) in streamingCursors where cursor.epoch == epoch && !cursor.aborted {
                cursor.aborted = true
                streamingCursors[id] = cursor
            }
        }
    }

    /// Atomically aborts every tracked streaming plan (e.g., global Esc / emergency stop / window jump).
    func abortAllStreamingPlans() {
        lock.withLock {
            for (id, var cursor) in streamingCursors {
                if cursor.epoch > 0 {
                    recordAbortedEpochLocked(cursor.epoch)
                }
                if !cursor.aborted {
                    cursor.aborted = true
                    streamingCursors[id] = cursor
                }
            }
        }
    }

    /// Number of leading slots (`0..<consumed`) already claimed during streaming so `Session`
    /// skips them cleanly when the SSE stream closes — ZERO double-dispatch.
    func consumedSlotCount(planID: UUID) -> Int {
        lock.withLock { streamingCursors[planID]?.nextSlot ?? 0 }
    }

    func isStreamingPlanAborted(planID: UUID) -> Bool {
        lock.withLock { streamingCursors[planID]?.aborted ?? false }
    }

    func streamingCursor(for planID: UUID) -> StreamingSlotCursor? {
        lock.withLock { streamingCursors[planID] }
    }

    func reset() {
        lock.withLock {
            resetEpochClaimsLocked(newScope: nil)
            retiredSessionScopes.removeAll()
            retiredSessionScopeOrder.removeAll()
            streamingCursors.removeAll()
            streamingOrder.removeAll()
        }
    }

    private func insertStreamingCursorLocked(_ cursor: StreamingSlotCursor) {
        let isNew = (streamingCursors[cursor.planID] == nil)
        streamingCursors[cursor.planID] = cursor
        if isNew {
            streamingOrder.append(cursor.planID)
            while streamingOrder.count > maxStreamingPlans {
                let evictedID = streamingOrder.removeFirst()
                streamingCursors.removeValue(forKey: evictedID)
            }
        }
    }

    private func recordAbortedEpochLocked(_ epoch: Int) {
        guard abortedEpochs.insert(epoch).inserted else { return }
        abortedEpochOrder.append(epoch)
        while abortedEpochOrder.count > maxClaims {
            let evicted = abortedEpochOrder.removeFirst()
            abortedEpochs.remove(evicted)
        }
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

/// Thread-safe adoption handle returned by `SpeculativePlanBuffer.adoptInFlight(forEpoch:)`,
/// allowing a finalized turn to join an already-running (or already-staged) L2 VLM request
/// without firing a duplicate HTTP/WS inference call.
final class AdoptedSpeculativePlan: @unchecked Sendable {
    let planID: UUID
    let utteranceID: UInt64
    let turnEpoch: Int
    let partialText: String
    let endpointKey: String
    let revision: UInt64

    private let lock = NSLock()
    private var resolved = false
    private var resolvedPlan: StagedSpeculativePlan?
    private var waiters: [(id: UUID, cont: CheckedContinuation<StagedSpeculativePlan?, Never>)] = []
    private var cancelClosure: (@Sendable () -> Void)?

    init(
        planID: UUID,
        utteranceID: UInt64,
        turnEpoch: Int,
        partialText: String,
        endpointKey: String,
        immediatePlan: StagedSpeculativePlan? = nil,
        cancelClosure: (@Sendable () -> Void)? = nil,
        revision: UInt64 = 0
    ) {
        self.planID = planID
        self.utteranceID = utteranceID
        self.turnEpoch = turnEpoch
        self.partialText = partialText
        self.endpointKey = endpointKey
        self.revision = revision
        self.cancelClosure = cancelClosure
        if let immediatePlan {
            self.resolved = true
            self.resolvedPlan = immediatePlan
        }
    }

    var immediatePlan: StagedSpeculativePlan? {
        lock.withLock { resolved ? resolvedPlan : nil }
    }

    var isResolved: Bool {
        lock.withLock { resolved }
    }

    fileprivate func resolve(_ plan: StagedSpeculativePlan?) {
        let pendingWaiters: [CheckedContinuation<StagedSpeculativePlan?, Never>] = lock.withLock {
            guard !resolved else { return [] }
            resolved = true
            resolvedPlan = plan
            cancelClosure = nil
            let collected = waiters.map(\.cont)
            waiters.removeAll()
            return collected
        }
        for cont in pendingWaiters {
            cont.resume(returning: plan)
        }
    }

    func cancel() {
        let (pendingWaiters, cancelFn): ([CheckedContinuation<StagedSpeculativePlan?, Never>], (@Sendable () -> Void)?) = lock.withLock {
            let fn = cancelClosure
            cancelClosure = nil
            guard !resolved else { return ([], fn) }
            resolved = true
            resolvedPlan = nil
            let collected = waiters.map(\.cont)
            waiters.removeAll()
            return (collected, fn)
        }
        cancelFn?()
        for cont in pendingWaiters {
            cont.resume(returning: nil)
        }
    }

    /// Awaits completion of the adopted L2 speculative VLM request (`0ms` if already staged).
    func awaitPlan(timeoutMs: Int = 1800) async -> StagedSpeculativePlan? {
        if Task.isCancelled {
            cancel()
            return nil
        }
        let waiterID = UUID()
        let timeoutTask: Task<Void, Never>? = timeoutMs > 0 ? Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(timeoutMs))
            guard !Task.isCancelled else { return }
            self?.expireWaiter(id: waiterID)
        } : nil
        defer { timeoutTask?.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<StagedSpeculativePlan?, Never>) in
                let immediate: (hasResult: Bool, plan: StagedSpeculativePlan?) = lock.withLock {
                    if resolved {
                        return (true, resolvedPlan)
                    }
                    waiters.append((waiterID, cont))
                    return (false, nil)
                }
                if immediate.hasResult {
                    cont.resume(returning: immediate.plan)
                }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    private func expireWaiter(id: UUID) {
        let expired: CheckedContinuation<StagedSpeculativePlan?, Never>? = lock.withLock {
            guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return nil }
            return waiters.remove(at: idx).cont
        }
        expired?.resume(returning: nil)
    }
}

/// Strictly volatile in-memory speculative staging buffer.
/// - Preserves `maxInFlightSlots == 1` by default while supporting runtime capacity `1...4`
///   via `setMaxInFlightSlots(_:)` / `effectiveMaxInFlightSlots` for snowball speculation.
/// - Supports `adoptInFlight` and `adoptBestMatch` so finalized utterances select the freshest
///   compatible staged or in-flight plan and immediately cancel & tombstone all sibling slots.
/// - `discardAll()` cancels all in-flight tasks outside the lock, invokes `onDiscardAll`,
///   and leaves 0 bytes in live KV, WorkingMemory, or SQLite.
final class SpeculativePlanBuffer: @unchecked Sendable {
    struct SlotKey: Hashable, Sendable {
        let utteranceID: UInt64
        let endpointKey: String

        init(utteranceID: UInt64, endpointKey: String) {
            self.utteranceID = utteranceID
            self.endpointKey = endpointKey.trimmed.lowercased()
        }
    }

    private struct Entry {
        let planID: UUID
        let sequence: UInt64
        let utteranceID: UInt64
        let endpointKey: String
        var turnEpoch: Int
        var revision: UInt64
        var partialText: String
        var createdAtTicks: UInt64
        var inFlightPlanID: UUID?
        var cancelInFlight: (@Sendable () -> Void)?
        var stagedPlan: StagedSpeculativePlan?
        var adoptedHandle: AdoptedSpeculativePlan?

        var effectiveRevision: UInt64 {
            max(revision, stagedPlan?.revision ?? 0)
        }

        var effectivePartialText: String {
            if let staged = stagedPlan, !staged.partialText.isEmpty {
                return staged.partialText
            }
            return partialText
        }

        var effectiveCreatedAtTicks: UInt64 {
            stagedPlan?.createdAtTicks ?? createdAtTicks
        }
    }

    static let maxInFlightSlots = 1
    private static let maxTombstones = 256
    private static let maxStagedEntries = 32

    private let lock = NSLock()
    private var configuredMaxInFlightSlots: Int = SpeculativePlanBuffer.maxInFlightSlots
    private var entries: [UUID: Entry] = [:]
    private var nextSequence: UInt64 = 0
    private var evictedPlanIDs: Set<UUID> = []
    private var evictedPlanOrder: [UUID] = []
    private var onDiscardAllStorage: (@Sendable () -> Void)?

    init() {}

    var effectiveMaxInFlightSlots: Int {
        lock.withLock { configuredMaxInFlightSlots }
    }

    func setMaxInFlightSlots(_ count: Int) {
        let clamped = max(1, min(4, count))
        lock.withLock {
            configuredMaxInFlightSlots = clamped
        }
    }

    var onDiscardAll: (@Sendable () -> Void)? {
        get { lock.withLock { onDiscardAllStorage } }
        set { lock.withLock { onDiscardAllStorage = newValue } }
    }

    func setOnDiscardAll(_ handler: (@Sendable () -> Void)?) {
        lock.withLock {
            onDiscardAllStorage = handler
        }
    }

    /// Registers a new in-flight speculative task, enforcing `effectiveMaxInFlightSlots` (`1...4`).
    /// - When `effectiveMaxInFlightSlots == 1`: preserves legacy behavior by superseding any prior
    ///   entry on `(utteranceID, endpointKey)` and any un-adopted in-flight entry across all keys.
    /// - When `effectiveMaxInFlightSlots > 1`: coexists up to `K` in-flight + staged slots per
    ///   `(utteranceID, endpointKey)` and FIFO-evicts ONLY the oldest un-adopted in-flight slot(s)
    ///   when `inFlightCount >= effectiveMaxInFlightSlots`.
    @discardableResult
    func beginInFlight(
        utteranceID: UInt64,
        endpointKey: String,
        turnEpoch: Int = 0,
        partialText: String = "",
        planID: UUID = UUID(),
        revision: UInt64 = 0,
        cancel: @escaping @Sendable () -> Void
    ) -> UUID {
        let normEndpoint = Self.normalizeEndpointKey(endpointKey)
        let nowTicks = DispatchTime.now().uptimeNanoseconds
        let (cancelsToRun, handlesToFail): ([@Sendable () -> Void], [AdoptedSpeculativePlan]) = lock.withLock {
            var cancels: [@Sendable () -> Void] = []
            var handles: [AdoptedSpeculativePlan] = []

            if let duplicate = entries.removeValue(forKey: planID) {
                if let fn = duplicate.cancelInFlight {
                    cancels.append(fn)
                }
                if let ad = duplicate.adoptedHandle {
                    handles.append(ad)
                }
            }

            if configuredMaxInFlightSlots <= 1 {
                let keysToRemove = entries.compactMap { id, entry -> UUID? in
                    let isSameKey = (entry.utteranceID == utteranceID && entry.endpointKey == normEndpoint)
                    let hasActiveInFlight = (entry.inFlightPlanID != nil)
                    guard isSameKey || hasActiveInFlight else { return nil }
                    if entry.adoptedHandle != nil {
                        return nil
                    }
                    return id
                }
                for id in keysToRemove {
                    if let removed = entries.removeValue(forKey: id) {
                        if let oldID = removed.inFlightPlanID, oldID != planID {
                            recordTombstoneLocked(oldID)
                        }
                        if let oldStagedID = removed.stagedPlan?.planID, oldStagedID != planID {
                            recordTombstoneLocked(oldStagedID)
                        }
                        if let fn = removed.cancelInFlight {
                            cancels.append(fn)
                        }
                        if let ad = removed.adoptedHandle {
                            handles.append(ad)
                        }
                    }
                }
            } else {
                let unAdoptedInFlight = entries.values
                    .filter { $0.inFlightPlanID != nil && $0.adoptedHandle == nil }
                    .sorted { $0.sequence < $1.sequence }
                var activeCount = unAdoptedInFlight.count
                var idx = 0
                while activeCount >= configuredMaxInFlightSlots, idx < unAdoptedInFlight.count {
                    let victim = unAdoptedInFlight[idx]
                    idx += 1
                    if let victimID = victim.inFlightPlanID,
                       let removed = entries.removeValue(forKey: victimID) {
                        recordTombstoneLocked(victimID)
                        if let fn = removed.cancelInFlight {
                            cancels.append(fn)
                        }
                        activeCount -= 1
                    }
                }
            }

            nextSequence &+= 1
            entries[planID] = Entry(
                planID: planID,
                sequence: nextSequence,
                utteranceID: utteranceID,
                endpointKey: normEndpoint,
                turnEpoch: turnEpoch,
                revision: revision,
                partialText: partialText,
                createdAtTicks: nowTicks,
                inFlightPlanID: planID,
                cancelInFlight: cancel,
                stagedPlan: nil,
                adoptedHandle: nil
            )
            return (cancels, handles)
        }
        for fn in cancelsToRun {
            fn()
        }
        for handle in handlesToFail {
            handle.resolve(nil)
        }
        return planID
    }

    /// Stages a completed speculative plan into its `(utteranceID, endpointKey)` slot,
    /// or immediately fulfills a waiting `AdoptedSpeculativePlan` if `adoptInFlight` already claimed it.
    /// Rejects tombstoned/cancelled plans and stale completions superseded by a newer `beginInFlight`.
    @discardableResult
    func stage(_ plan: StagedSpeculativePlan, endpointKey: String? = nil) -> Bool {
        let normEndpoint = Self.normalizeEndpointKey(endpointKey ?? plan.endpointKey)
        let outcome: (accepted: Bool, adoptedHandle: AdoptedSpeculativePlan?) = lock.withLock {
            guard !evictedPlanIDs.contains(plan.planID) else {
                return (false, nil)
            }
            if var existing = entries[plan.planID] {
                if let adopted = existing.adoptedHandle {
                    // Single-use consumption upon fulfilling an adopted in-flight plan.
                    entries.removeValue(forKey: plan.planID)
                    recordTombstoneLocked(plan.planID)
                    return (true, adopted)
                }
                existing.inFlightPlanID = nil
                existing.cancelInFlight = nil
                existing.stagedPlan = plan
                existing.revision = max(existing.revision, plan.revision)
                if existing.partialText.isEmpty || !plan.partialText.isEmpty {
                    existing.partialText = plan.partialText
                }
                existing.createdAtTicks = plan.createdAtTicks
                entries[plan.planID] = existing
                pruneOldStagedLocked()
                return (true, nil)
            }

            if configuredMaxInFlightSlots <= 1 {
                let hasConflictingInFlightOnKey = entries.values.contains {
                    $0.utteranceID == plan.utteranceID &&
                    $0.endpointKey == normEndpoint &&
                    $0.inFlightPlanID != nil &&
                    $0.inFlightPlanID != plan.planID
                }
                if hasConflictingInFlightOnKey {
                    return (false, nil)
                }
                let existingStagedIDs = entries.compactMap { id, entry -> UUID? in
                    (entry.utteranceID == plan.utteranceID && entry.endpointKey == normEndpoint && entry.stagedPlan != nil) ? id : nil
                }
                for id in existingStagedIDs {
                    if let removed = entries.removeValue(forKey: id), let stagedID = removed.stagedPlan?.planID {
                        recordTombstoneLocked(stagedID)
                    }
                }
            }

            nextSequence &+= 1
            entries[plan.planID] = Entry(
                planID: plan.planID,
                sequence: nextSequence,
                utteranceID: plan.utteranceID,
                endpointKey: normEndpoint,
                turnEpoch: 0,
                revision: plan.revision,
                partialText: plan.partialText,
                createdAtTicks: plan.createdAtTicks,
                inFlightPlanID: nil,
                cancelInFlight: nil,
                stagedPlan: plan,
                adoptedHandle: nil
            )
            pruneOldStagedLocked()
            return (true, nil)
        }
        outcome.adoptedHandle?.resolve(plan)
        return outcome.accepted
    }

    /// Marks an in-flight speculative request as failed/cancelled without staging a plan,
    /// immediately waking any adopter waiting in `AdoptedSpeculativePlan.awaitPlan()` with `nil`.
    func failInFlight(planID: UUID) {
        let adopted: AdoptedSpeculativePlan? = lock.withLock {
            guard let existing = entries[planID] else {
                recordTombstoneLocked(planID)
                return nil
            }
            guard existing.inFlightPlanID == planID else {
                return nil
            }
            entries.removeValue(forKey: planID)
            recordTombstoneLocked(planID)
            return existing.adoptedHandle
        }
        adopted?.resolve(nil)
    }

    /// True when `planID` has been adopted by a finalized foreground turn via `adoptInFlight`.
    func isAdopted(planID: UUID) -> Bool {
        lock.withLock {
            guard let entry = entries[planID] else { return false }
            return entry.inFlightPlanID == planID && entry.adoptedHandle != nil
        }
    }

    /// Atomically adopts the best matching staged or in-flight L2 speculative VLM plan for `turnEpoch`,
    /// immediately cancelling and tombstoning all other un-adopted sibling slots outside the lock.
    func adoptInFlight(forEpoch epoch: Int, endpointKey: String? = nil) -> AdoptedSpeculativePlan? {
        guard epoch > 0 else { return nil }
        return adoptInternal(
            forEpoch: epoch,
            utteranceID: 0,
            finalUtterance: nil,
            endpointKey: endpointKey,
            matchExactEmptyEndpoint: false
        )
    }

    /// Overload matching by `LedgerEpoch` (`utteranceID`).
    func adoptInFlight(forEpoch ledgerEpoch: LedgerEpoch, endpointKey: String? = nil) -> AdoptedSpeculativePlan? {
        adoptInFlight(utteranceID: ledgerEpoch.utteranceID, endpointKey: endpointKey)
    }

    /// Overload matching directly by `utteranceID`.
    func adoptInFlight(utteranceID: UInt64, endpointKey: String? = nil) -> AdoptedSpeculativePlan? {
        guard utteranceID > 0 else { return nil }
        return adoptInternal(
            forEpoch: 0,
            utteranceID: utteranceID,
            finalUtterance: nil,
            endpointKey: endpointKey,
            matchExactEmptyEndpoint: true
        )
    }

    /// Selects the freshest prefix-compatible speculative plan (preferring already-staged entries over
    /// in-flight entries, sorted descending by `(revision, partialText.count, createdAtTicks)`) and
    /// immediately cancels + tombstones all other un-adopted sibling slots outside the lock.
    func adoptBestMatch(
        forEpoch epoch: Int = 0,
        utteranceID: UInt64 = 0,
        finalUtterance: String? = nil,
        endpointKey: String? = nil
    ) -> AdoptedSpeculativePlan? {
        guard epoch > 0 || utteranceID > 0 else { return nil }
        return adoptInternal(
            forEpoch: epoch,
            utteranceID: utteranceID,
            finalUtterance: finalUtterance,
            endpointKey: endpointKey,
            matchExactEmptyEndpoint: false
        )
    }

    private func adoptInternal(
        forEpoch epoch: Int,
        utteranceID: UInt64,
        finalUtterance: String?,
        endpointKey: String?,
        matchExactEmptyEndpoint: Bool
    ) -> AdoptedSpeculativePlan? {
        let normEndpoint = endpointKey.map { Self.normalizeEndpointKey($0) }
        let (handle, cancelsToRun): (AdoptedSpeculativePlan?, [@Sendable () -> Void]) = lock.withLock {
            let matching = entries.values.filter { entry in
                guard entry.adoptedHandle == nil else { return false }
                if let normEndpoint {
                    if matchExactEmptyEndpoint {
                        if entry.endpointKey != normEndpoint { return false }
                    } else if !normEndpoint.isEmpty && entry.endpointKey != normEndpoint {
                        return false
                    }
                }
                if utteranceID > 0 && entry.utteranceID == utteranceID {
                    return true
                }
                if epoch > 0 {
                    if entry.turnEpoch > 0 {
                        return entry.turnEpoch == epoch
                    }
                    return utteranceID == 0 && entry.utteranceID == UInt64(epoch)
                }
                return false
            }
            guard !matching.isEmpty else {
                return (nil, [])
            }

            let sorted = matching.sorted { Self.isFresher($0, than: $1) }
            let stagedCandidates = sorted.filter { $0.stagedPlan != nil }
            let inFlightCandidates = sorted.filter { $0.stagedPlan == nil && $0.inFlightPlanID != nil }

            let isEligible: (Entry) -> Bool = { entry in
                guard let finalUtterance else { return true }
                return SpeculativeCommitValidator.validateControlUtterance(
                    partial: entry.effectivePartialText,
                    final: finalUtterance
                ).rejection == nil
            }

            let chosen = stagedCandidates.first(where: isEligible) ?? inFlightCandidates.first(where: isEligible)

            var cancels: [@Sendable () -> Void] = []
            for sibling in sorted where sibling.planID != chosen?.planID {
                if let removed = entries.removeValue(forKey: sibling.planID) {
                    if let inFlightID = removed.inFlightPlanID {
                        recordTombstoneLocked(inFlightID)
                    }
                    if let stagedID = removed.stagedPlan?.planID {
                        recordTombstoneLocked(stagedID)
                    }
                    if let fn = removed.cancelInFlight {
                        cancels.append(fn)
                    }
                }
            }

            guard let chosen, var chosenEntry = entries[chosen.planID] else {
                return (nil, cancels)
            }
            let adopted = adoptEntryLocked(&chosenEntry, fallbackEpoch: epoch)
            return (adopted, cancels)
        }
        for cancel in cancelsToRun {
            cancel()
        }
        return handle
    }

    private func adoptEntryLocked(
        _ entry: inout Entry,
        fallbackEpoch: Int
    ) -> AdoptedSpeculativePlan? {
        if let staged = entry.stagedPlan {
            entries.removeValue(forKey: entry.planID)
            recordTombstoneLocked(staged.planID)
            return AdoptedSpeculativePlan(
                planID: staged.planID,
                utteranceID: entry.utteranceID,
                turnEpoch: entry.turnEpoch > 0 ? entry.turnEpoch : fallbackEpoch,
                partialText: staged.partialText.isEmpty ? entry.partialText : staged.partialText,
                endpointKey: entry.endpointKey,
                immediatePlan: staged,
                cancelClosure: nil,
                revision: entry.effectiveRevision
            )
        }
        guard let inFlightID = entry.inFlightPlanID else {
            return nil
        }
        let handle = AdoptedSpeculativePlan(
            planID: inFlightID,
            utteranceID: entry.utteranceID,
            turnEpoch: entry.turnEpoch > 0 ? entry.turnEpoch : fallbackEpoch,
            partialText: entry.partialText,
            endpointKey: entry.endpointKey,
            immediatePlan: nil,
            cancelClosure: entry.cancelInFlight,
            revision: entry.effectiveRevision
        )
        entry.adoptedHandle = handle
        entries[entry.planID] = entry
        return handle
    }

    func peek(utteranceID: UInt64, endpointKey: String = "") -> StagedSpeculativePlan? {
        let normEndpoint = Self.normalizeEndpointKey(endpointKey)
        return lock.withLock {
            entries.values
                .filter { $0.utteranceID == utteranceID && $0.endpointKey == normEndpoint && $0.stagedPlan != nil }
                .sorted { Self.isFresher($0, than: $1) }
                .first?
                .stagedPlan
        }
    }

    /// Atomically consumes and removes the freshest staged plan for single-use commit validation,
    /// cancelling and tombstoning all remaining un-adopted entries for `(utteranceID, endpointKey)`.
    func take(utteranceID: UInt64, endpointKey: String = "") -> StagedSpeculativePlan? {
        let normEndpoint = Self.normalizeEndpointKey(endpointKey)
        let (plan, cancels, handles): (StagedSpeculativePlan?, [@Sendable () -> Void], [AdoptedSpeculativePlan]) = lock.withLock {
            let matching = entries.values
                .filter { $0.utteranceID == utteranceID && $0.endpointKey == normEndpoint && $0.adoptedHandle == nil }
                .sorted { Self.isFresher($0, than: $1) }
            guard !matching.isEmpty else { return (nil, [], []) }

            let freshestStaged = matching.first(where: { $0.stagedPlan != nil })?.stagedPlan
            var collectedCancels: [@Sendable () -> Void] = []
            var collectedHandles: [AdoptedSpeculativePlan] = []
            for entry in matching {
                if let removed = entries.removeValue(forKey: entry.planID) {
                    if let inFlightID = removed.inFlightPlanID {
                        recordTombstoneLocked(inFlightID)
                    }
                    if let stagedID = removed.stagedPlan?.planID {
                        recordTombstoneLocked(stagedID)
                    }
                    if let fn = removed.cancelInFlight {
                        collectedCancels.append(fn)
                    }
                    if let ad = removed.adoptedHandle {
                        collectedHandles.append(ad)
                    }
                }
            }
            return (freshestStaged, collectedCancels, collectedHandles)
        }
        for cancel in cancels {
            cancel()
        }
        for handle in handles {
            handle.resolve(nil)
        }
        return plan
    }

    func supersede(utteranceID: UInt64, endpointKey: String? = nil) {
        let normEndpoint = endpointKey.map { Self.normalizeEndpointKey($0) }
        let (cancels, handles): ([@Sendable () -> Void], [AdoptedSpeculativePlan]) = lock.withLock {
            let matchingIDs = entries.values.compactMap { entry -> UUID? in
                guard entry.utteranceID == utteranceID else { return nil }
                if let normEndpoint, entry.endpointKey != normEndpoint {
                    return nil
                }
                return entry.planID
            }
            var collected: [@Sendable () -> Void] = []
            var collectedHandles: [AdoptedSpeculativePlan] = []
            for id in matchingIDs {
                if let removed = entries.removeValue(forKey: id) {
                    if let inFlightID = removed.inFlightPlanID {
                        recordTombstoneLocked(inFlightID)
                    }
                    if let stagedID = removed.stagedPlan?.planID {
                        recordTombstoneLocked(stagedID)
                    }
                    if let fn = removed.cancelInFlight {
                        collected.append(fn)
                    }
                    if let ad = removed.adoptedHandle {
                        collectedHandles.append(ad)
                    }
                }
            }
            return (collected, collectedHandles)
        }
        for cancel in cancels {
            cancel()
        }
        for handle in handles {
            handle.resolve(nil)
        }
    }

    func discardAll() {
        let (cancels, handles, discardHandler): ([@Sendable () -> Void], [AdoptedSpeculativePlan], (@Sendable () -> Void)?) = lock.withLock {
            var collected: [@Sendable () -> Void] = []
            var collectedHandles: [AdoptedSpeculativePlan] = []
            for entry in entries.values {
                if let inFlightID = entry.inFlightPlanID {
                    recordTombstoneLocked(inFlightID)
                }
                if let stagedID = entry.stagedPlan?.planID {
                    recordTombstoneLocked(stagedID)
                }
                if let fn = entry.cancelInFlight {
                    collected.append(fn)
                }
                if let ad = entry.adoptedHandle {
                    collectedHandles.append(ad)
                }
            }
            entries.removeAll()
            return (collected, collectedHandles, onDiscardAllStorage)
        }
        for cancel in cancels {
            cancel()
        }
        for handle in handles {
            handle.resolve(nil)
        }
        discardHandler?()
    }

    private func pruneOldStagedLocked() {
        let staged = entries.values
            .filter { $0.stagedPlan != nil && $0.adoptedHandle == nil }
            .sorted { $0.sequence < $1.sequence }
        guard staged.count > Self.maxStagedEntries else { return }
        let excess = staged.count - Self.maxStagedEntries
        for idx in 0..<excess {
            let victim = staged[idx]
            if let removed = entries.removeValue(forKey: victim.planID),
               let stagedID = removed.stagedPlan?.planID {
                recordTombstoneLocked(stagedID)
            }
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

    private static func normalizeEndpointKey(_ raw: String) -> String {
        raw.trimmed.lowercased()
    }

    private static func isFresher(_ lhs: Entry, than rhs: Entry) -> Bool {
        if lhs.effectiveRevision != rhs.effectiveRevision {
            return lhs.effectiveRevision > rhs.effectiveRevision
        }
        let lhsCount = lhs.effectivePartialText.count
        let rhsCount = rhs.effectivePartialText.count
        if lhsCount != rhsCount {
            return lhsCount > rhsCount
        }
        if lhs.effectiveCreatedAtTicks != rhs.effectiveCreatedAtTicks {
            return lhs.effectiveCreatedAtTicks > rhs.effectiveCreatedAtTicks
        }
        return lhs.sequence > rhs.sequence
    }

    var inFlightCount: Int {
        lock.withLock { entries.values.reduce(0) { $0 + ($1.inFlightPlanID != nil && $1.adoptedHandle == nil ? 1 : 0) } }
    }

    var activeSlotCount: Int {
        lock.withLock { entries.count }
    }

    var stagedPlanCount: Int {
        lock.withLock { entries.values.reduce(0) { $0 + ($1.stagedPlan != nil ? 1 : 0) } }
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
            isSecureEventInput: Bool = TurboPrivacyPolicy.isLiveSecureInputBlocked(),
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
        let privacyEnforced = TurboPrivacyPolicy.isPrivacyEnforced
        if privacyEnforced && context.isEphemeralSurface {
            return .reject(.g4EphemeralSurface)
        }
        if privacyEnforced && context.isSecureEventInput {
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
