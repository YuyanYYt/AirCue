import CoreGraphics
import Darwin.Mach
import Foundation

/// Delivery timing classification for single isolated left-clicks.
enum StealthClickTimingMode: String, Sendable, Equatable {
    case subFramePulse
    case hoverPrimedWeb
}

/// Nanosecond-precision timing budget for sub-frame pulse clicks and standard fallback dwell.
struct StealthClickTimingBudget: Sendable, Equatable {
    let hoverNs: UInt64
    let dwellNs: UInt64
    let postUpNs: UInt64
    let mode: StealthClickTimingMode

    init(
        hoverNs: UInt64,
        dwellNs: UInt64,
        postUpNs: UInt64,
        mode: StealthClickTimingMode
    ) {
        self.hoverNs = hoverNs
        self.dwellNs = dwellNs
        self.postUpNs = postUpNs
        self.mode = mode
    }

    var totalNs: UInt64 {
        hoverNs &+ dwellNs &+ postUpNs
    }

    /// Native `.subFramePulse`: 2.0ms hover + 2.0ms dwell + 1.5ms postUp = 5.5ms total.
    static let nativeSubFrame = StealthClickTimingBudget(
        hoverNs: 2_000_000,
        dwellNs: 2_000_000,
        postUpNs: 1_500_000,
        mode: .subFramePulse
    )

    /// SwiftUI/AppKit native control `.subFramePulse`: 3.0ms hover + 6.0ms dwell + 4.0ms postUp = 13.0ms total (< 1 60Hz frame).
    static let nativeControlSubFrame = StealthClickTimingBudget(
        hoverNs: 3_000_000,
        dwellNs: 6_000_000,
        postUpNs: 4_000_000,
        mode: .subFramePulse
    )

    /// Web/Electron `.subFramePulse`: 2.5ms hover + 2.5ms dwell + 2.0ms postUp = 7.0ms total.
    static let webSubFrame = StealthClickTimingBudget(
        hoverNs: 2_500_000,
        dwellNs: 2_500_000,
        postUpNs: 2_000_000,
        mode: .subFramePulse
    )

    /// Fallback `.hoverPrimedWeb`: mirrors `Input.swift` standard ultraFast web dwell (18ms / 24ms / 16ms).
    static let hoverPrimedWeb = StealthClickTimingBudget(
        hoverNs: 18_000_000,
        dwellNs: 24_000_000,
        postUpNs: 16_000_000,
        mode: .hoverPrimedWeb
    )

    static func budget(
        isWebOrElectron: Bool,
        fallbackPromoted: Bool,
        preferExtendedNativeDwell: Bool = false
    ) -> StealthClickTimingBudget {
        if fallbackPromoted {
            return .hoverPrimedWeb
        }
        if isWebOrElectron {
            return .webSubFrame
        }
        return preferExtendedNativeDwell ? .nativeControlSubFrame : .nativeSubFrame
    }
}

/// RAM-only lock-protected LRU cache remembering 24pt screen cells where a non-destructive
/// sub-frame pulse click produced no visible change, promoting retries in that cell to
/// standard hover-primed dwell for 30 seconds.
final class StealthFallbackCache: @unchecked Sendable {
    struct CellKey: Hashable, Sendable {
        let pid: pid_t
        let windowID: CGWindowID
        let cellX: Int
        let cellY: Int
    }

    private struct Entry {
        var recordedAt: TimeInterval
        var lastAccessSeq: UInt64
    }

    static let shared = StealthFallbackCache()
    static let cellSize: CGFloat = 24.0
    static let defaultTTL: TimeInterval = 30.0
    static let defaultMaxEntries: Int = 64

    private let lock = NSLock()
    private let ttl: TimeInterval
    private let maxEntries: Int
    private var entries = [CellKey: Entry]()
    private var accessSeq: UInt64 = 0

    init(
        ttl: TimeInterval = defaultTTL,
        maxEntries: Int = defaultMaxEntries
    ) {
        self.ttl = max(0, ttl)
        self.maxEntries = max(1, maxEntries)
    }

    static func cellKey(pid: pid_t, windowID: CGWindowID, point: CGPoint) -> CellKey? {
        guard point.x.isFinite, point.y.isFinite,
              abs(point.x) < 1e15, abs(point.y) < 1e15 else { return nil }
        let cellX = Int(floor(point.x / cellSize))
        let cellY = Int(floor(point.y / cellSize))
        return CellKey(pid: pid, windowID: windowID, cellX: cellX, cellY: cellY)
    }

    func shouldUseStandardDwell(
        pid: pid_t,
        windowID: CGWindowID,
        point: CGPoint,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) -> Bool {
        guard let key = Self.cellKey(pid: pid, windowID: windowID, point: point) else {
            return false
        }
        return lock.withLock {
            pruneExpiredLocked(now: now)
            guard var entry = entries[key] else {
                return false
            }
            accessSeq &+= 1
            entry.lastAccessSeq = accessSeq
            entries[key] = entry
            return true
        }
    }

    /// Records an unchanged sub-frame click ONLY when `isNonDestructive == true`.
    /// Destructive or irreversible clicks are never promoted or retried via this cache.
    func recordUnchangedSubFrameClick(
        pid: pid_t,
        windowID: CGWindowID,
        point: CGPoint,
        isNonDestructive: Bool,
        now: TimeInterval = Date().timeIntervalSinceReferenceDate
    ) {
        guard isNonDestructive,
              let key = Self.cellKey(pid: pid, windowID: windowID, point: point) else {
            return
        }
        lock.withLock {
            pruneExpiredLocked(now: now)
            accessSeq &+= 1
            entries[key] = Entry(recordedAt: now, lastAccessSeq: accessSeq)
            evictOverflowLocked()
        }
    }

    func clear(pid: pid_t? = nil) {
        lock.withLock {
            if let pid {
                entries = entries.filter { $0.key.pid != pid }
            } else {
                entries.removeAll()
            }
        }
    }

    var count: Int {
        lock.withLock { entries.count }
    }

    func count(now: TimeInterval) -> Int {
        lock.withLock {
            pruneExpiredLocked(now: now)
            return entries.count
        }
    }

    private func pruneExpiredLocked(now: TimeInterval) {
        guard !entries.isEmpty else { return }
        entries = entries.filter { _, entry in
            (now - entry.recordedAt) < ttl
        }
    }

    private func evictOverflowLocked() {
        while entries.count > maxEntries {
            guard let lruKey = entries.min(by: { $0.value.lastAccessSeq < $1.value.lastAccessSeq })?.key else {
                break
            }
            entries.removeValue(forKey: lruKey)
        }
    }
}

/// Pure static eligibility predicate for sub-frame stealth click routing.
enum StealthClickEligibility {
    static let menuTrackingRoles: Set<String> = [
        "AXMenuItem",
        "AXMenu",
        "AXPopUpButton",
        "AXMenuBarItem",
        "AXMenuButton",
        "AXMenuBar",
        "NSMenu",
    ]

    static let comboBoxRoles: Set<String> = [
        "AXComboBox",
        "AXPopUpButton",
        "AXMenuButton",
    ]

    static let comboboxPostUpNs: UInt64 = 28_000_000
    static let defaultMouseStillThresholdSeconds: TimeInterval = 0.035

    static func isEligible(
        kind: Kind,
        clicks: Int,
        button: String,
        isolated: Bool,
        shouldSyncHardwareCursor: Bool,
        hasHeldMouseButton: Bool,
        hitRole: String?,
        isHydratedLink: Bool,
        fallbackPromoted: Bool,
        focusedRole: String = "",
        isEditorBlurToButton: Bool = false
    ) -> Bool {
        guard kind == .click || kind == .clickElement else { return false }
        guard clicks == 1 else { return false }
        guard button.lowercased() == "left" else { return false }
        guard isolated else { return false }
        guard shouldSyncHardwareCursor else { return false }
        guard !hasHeldMouseButton else { return false }
        guard !isHydratedLink else { return false }
        guard !fallbackPromoted else { return false }
        guard !isEditorBlurToButton else { return false }
        if comboBoxRoles.contains(focusedRole) {
            return false
        }
        if let hitRole, menuTrackingRoles.contains(hitRole) || comboBoxRoles.contains(hitRole) {
            return false
        }
        return true
    }

    static func isPhysicalMouseStill(
        thresholdSeconds: TimeInterval = defaultMouseStillThresholdSeconds
    ) -> Bool {
        let sinceMove = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .mouseMoved)
        let leftDown = CGEventSource.buttonState(.hidSystemState, button: .left)
        let rightDown = CGEventSource.buttonState(.hidSystemState, button: .right)
        return isPhysicalMouseStill(
            secondsSinceMouseMove: sinceMove,
            leftButtonDown: leftDown,
            rightButtonDown: rightDown,
            thresholdSeconds: thresholdSeconds
        )
    }

    static func isPhysicalMouseStill(
        secondsSinceMouseMove: TimeInterval,
        leftButtonDown: Bool,
        rightButtonDown: Bool = false,
        thresholdSeconds: TimeInterval = defaultMouseStillThresholdSeconds
    ) -> Bool {
        secondsSinceMouseMove >= thresholdSeconds && !leftButtonDown && !rightButtonDown
    }
}

/// Fractional-preserving hardware cursor restore predicate with manual-takeover yield.
enum StealthPointerRestore {
    static let manualTakeoverDriftThreshold: CGFloat = 3.5

    static func shouldRestore(
        saved: CGPoint?,
        current: CGPoint?,
        after target: CGPoint,
        hasHeldMouseButton: Bool,
        physicalButtonDown: Bool,
        maxDrift: CGFloat = manualTakeoverDriftThreshold
    ) -> Bool {
        guard !hasHeldMouseButton,
              !physicalButtonDown,
              let saved, saved.x.isFinite, saved.y.isFinite,
              let current, current.x.isFinite, current.y.isFinite,
              target.x.isFinite, target.y.isFinite else {
            return false
        }
        let nearTarget = hypot(current.x - target.x, current.y - target.y) <= maxDrift
        let staleAtSaved = hypot(current.x - saved.x, current.y - saved.y) <= maxDrift
        return nearTarget || staleAtSaved
    }
}

/// Single-flight `.userInteractive` sub-frame click pulse executor using monotonic `mach_wait_until`.
///
/// Safety invariants:
/// - Never dissociates the hardware mouse from the cursor, never toggles global cursor visibility,
///   and never reads background mouse delta APIs.
/// - Never creates decoy cursor overlay windows.
/// - Never calls screen-capture validation, window-recipient lookup, or synchronous main-queue IPC
///   inside the `.userInteractive` queue (all preflight and event construction occur before entry).
final class StealthSubFramePulseRunner: @unchecked Sendable {
    static let shared = StealthSubFramePulseRunner()
    static let syntheticWarpSuppressMs: Int = 40
    static let postWarpDrainStepNs: UInt64 = 600_000
    static let postWarpDrainMaxChecks: Int = 4

    struct PulseResult: Sendable, Equatable {
        let mode: StealthClickTimingMode
        let budget: StealthClickTimingBudget
        let downPosted: Bool
        let upPosted: Bool
        let restoredCursor: Bool
        let hoverAtNs: UInt64
        let beforeDownAtNs: UInt64
        let pressedAtNs: UInt64
        let settleAtNs: UInt64
    }

    struct Environment: @unchecked Sendable {
        var nowNs: @Sendable () -> UInt64
        var waitNs: @Sendable (UInt64) -> Void
        var cursorLocation: @Sendable () -> CGPoint?
        var warpCursor: @Sendable (CGPoint) -> Void
        var isPhysicalButtonDown: @Sendable () -> Bool
        var interruptBus: RealtimeInterruptBus

        static let live = Environment(
            nowNs: { DispatchTime.now().uptimeNanoseconds },
            waitNs: { StealthSubFramePulseRunner.machWait(nanoseconds: $0) },
            cursorLocation: { CGEvent(source: nil)?.location },
            warpCursor: { point in
                _ = CGWarpMouseCursorPosition(point)
                // Strictly re-affirm association (`1`); NEVER pass `0`.
                _ = CGAssociateMouseAndMouseCursorPosition(1)
            },
            isPhysicalButtonDown: {
                // Only check non-synthetic `.right` during post-click restore; reading `.hidSystemState`
                // `.left` right after posting synthetic `.leftMouseUp` can transiently reflect our own click.
                CGEventSource.buttonState(.hidSystemState, button: .right)
            },
            interruptBus: .shared
        )
    }

    private final class CancelFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled: Bool

        init(initial: Bool) {
            self.cancelled = initial
        }

        var isCancelled: Bool {
            lock.lock()
            let value = cancelled
            lock.unlock()
            return value
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        _ = mach_timebase_info(&info)
        if info.numer == 0 || info.denom == 0 {
            info.numer = 1
            info.denom = 1
        }
        return info
    }()

    private let queue: DispatchQueue
    private let environment: Environment

    init(
        environment: Environment = .live,
        queueLabel: String = "com.aircue.stealth-click"
    ) {
        self.queue = DispatchQueue(label: queueLabel, qos: .userInteractive)
        self.environment = environment
    }

    static func machTicks(forNanoseconds nanoseconds: UInt64) -> UInt64 {
        guard nanoseconds > 0 else { return 0 }
        let info = timebaseInfo
        if info.numer == info.denom {
            return nanoseconds
        }
        let numer = UInt64(info.numer)
        let denom = UInt64(info.denom)
        let product = nanoseconds.multipliedFullWidth(by: denom)
        if product.high >= numer {
            return UInt64.max
        }
        let (quotient, remainder) = numer.dividingFullWidth(product)
        return remainder > 0 && quotient < UInt64.max ? quotient + 1 : quotient
    }

    static func machWait(nanoseconds: UInt64) {
        guard nanoseconds > 0 else { return }
        let deltaTicks = machTicks(forNanoseconds: nanoseconds)
        guard deltaTicks > 0 else { return }
        let now = mach_absolute_time()
        let (target, overflow) = now.addingReportingOverflow(deltaTicks)
        guard !overflow else { return }
        while mach_absolute_time() < target {
            if mach_wait_until(target) == KERN_SUCCESS {
                break
            }
        }
    }

    func execute(
        at clickPoint: CGPoint,
        budget: StealthClickTimingBudget,
        heldState: HeldInputState,
        expectedGeneration: UInt64? = nil,
        clickTiming: ClickTiming? = nil,
        onBeforeFirstSendEvent: (@Sendable () -> Void)? = nil,
        postMove: @escaping @Sendable () throws -> Void,
        postDown: @escaping @Sendable () throws -> Void,
        postUp: @escaping @Sendable () throws -> Void
    ) async throws -> PulseResult {
        let cancelFlag = CancelFlag(initial: Task.isCancelled)
        let gate = LiveDispatchGate.current
        let snapshotGeneration = expectedGeneration ?? gate?.generation
        let env = self.environment

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    do {
                        let result = try Self.runPulseSync(
                            at: clickPoint,
                            budget: budget,
                            heldState: heldState,
                            cancelFlag: cancelFlag,
                            gate: gate,
                            expectedGeneration: snapshotGeneration,
                            clickTiming: clickTiming,
                            onBeforeFirstSendEvent: onBeforeFirstSendEvent,
                            environment: env,
                            postMove: postMove,
                            postDown: postDown,
                            postUp: postUp
                        )
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    private static func runPulseSync(
        at clickPoint: CGPoint,
        budget: StealthClickTimingBudget,
        heldState: HeldInputState,
        cancelFlag: CancelFlag,
        gate: LiveDispatchGate?,
        expectedGeneration: UInt64?,
        clickTiming: ClickTiming?,
        onBeforeFirstSendEvent: (@Sendable () -> Void)?,
        environment env: Environment,
        postMove: () throws -> Void,
        postDown: () throws -> Void,
        postUp: () throws -> Void
    ) throws -> PulseResult {
        func checkAbort() throws {
            if cancelFlag.isCancelled {
                throw CancellationError()
            }
            if let gate, !gate.canCommitLockedSnapshot(expectedGeneration: expectedGeneration) {
                throw TargetMoved.beforeDispatch
            }
            if !env.interruptBus.isClear() {
                throw TargetMoved.beforeDispatch
            }
        }

        // 1. Abort check BEFORE touching hardware cursor.
        try checkAbort()

        // 2. Snapshot full floating-point cursor coordinates before warping.
        let saved = env.cursorLocation()
        var downPosted = false
        var upPosted = false
        var pressOwner: UUID?
        var pressConsumed = false
        var warped = false
        var didWarp = false
        var restoredCursor = false

        var beforeMoveAtNs: UInt64?
        var hoverAtNs: UInt64?
        var beforeDownAtNs: UInt64?
        var pressedAtNs: UInt64?
        var settleAtNs: UInt64?
        var completedPulse = false

        // Registered FIRST -> executes LAST (after mouseUp balance + cursor restore)
        // so zero dictionary mutations happen during the sub-frame warp window.
        defer {
            if let clickTiming {
                if let t = beforeMoveAtNs, !clickTiming.hasMarked(.beforeMove) {
                    clickTiming.mark(.beforeMove, at: t)
                }
                if let t = hoverAtNs { clickTiming.mark(.hover, at: t) }
                if let t = beforeDownAtNs { clickTiming.mark(.beforeDown, at: t) }
                if let t = pressedAtNs { clickTiming.mark(.pressed, at: t) }
                if let t = settleAtNs { clickTiming.mark(.settle, at: t) }
                if completedPulse {
                    clickTiming.recordStealthDelivery(mode: budget.mode)
                }
                if didWarp {
                    clickTiming.recordRestoredCursor(restoredCursor)
                }
            }
        }

        func restoreCursorIfEligible() {
            guard warped else { return }
            warped = false
            let current = env.cursorLocation()
            let physicalButtonDown = env.isPhysicalButtonDown()
            guard StealthPointerRestore.shouldRestore(
                saved: saved,
                current: current,
                after: clickPoint,
                hasHeldMouseButton: heldState.hasHeldMouseButton,
                physicalButtonDown: physicalButtonDown
            ), let saved else {
                return
            }
            env.interruptBus.recordSyntheticWarp(suppressMs: syntheticWarpSuppressMs)
            env.warpCursor(saved)
            restoredCursor = true

            let maxDrift = StealthPointerRestore.manualTakeoverDriftThreshold
            let savedFarFromTarget = hypot(saved.x - clickPoint.x, saved.y - clickPoint.y) > maxDrift
            let wasStaleAtSaved = savedFarFromTarget && current.map {
                hypot($0.x - saved.x, $0.y - saved.y) <= maxDrift
            } == true
            let afterFirstRestore = env.cursorLocation()
            let stillNearTargetAfterRestore = savedFarFromTarget && afterFirstRestore.map {
                hypot($0.x - clickPoint.x, $0.y - clickPoint.y) <= maxDrift
            } == true
            if wasStaleAtSaved || stillNearTargetAfterRestore {
                for _ in 0..<Self.postWarpDrainMaxChecks {
                    env.waitNs(Self.postWarpDrainStepNs)
                    if heldState.hasHeldMouseButton || env.isPhysicalButtonDown() {
                        break
                    }
                    guard let probe = env.cursorLocation(),
                          probe.x.isFinite, probe.y.isFinite else {
                        continue
                    }
                    if hypot(probe.x - clickPoint.x, probe.y - clickPoint.y) <= maxDrift {
                        env.interruptBus.recordSyntheticWarp(suppressMs: syntheticWarpSuppressMs)
                        env.warpCursor(saved)
                    } else if hypot(probe.x - saved.x, probe.y - saved.y) > maxDrift {
                        break
                    }
                }
            }
        }

        // Registered SECOND -> executes FIRST on scope exit:
        // balance any unpaired mouseDown, then restore fractional `saved` position
        // (yielding cleanly if user physically moved the cursor > 3.5pt).
        defer {
            if downPosted && !upPosted {
                let shouldBalanceUp: Bool
                if let owner = pressOwner {
                    shouldBalanceUp = !pressConsumed && heldState.takePress(.left, owner: owner)
                } else {
                    shouldBalanceUp = !pressConsumed
                }
                if shouldBalanceUp {
                    pressConsumed = true
                    _ = try? postUp()
                }
                upPosted = true
            }
            restoreCursorIfEligible()
        }

        beforeMoveAtNs = env.nowNs()

        // 3. Sub-frame warp -> mouseMoved -> hover wait -> abort recheck -> down -> dwell -> up -> postUp.
        env.interruptBus.recordSyntheticWarp(suppressMs: syntheticWarpSuppressMs)
        env.warpCursor(clickPoint)
        warped = true
        didWarp = true

        try postMove()
        env.waitNs(budget.hoverNs)
        hoverAtNs = env.nowNs()

        try checkAbort()

        onBeforeFirstSendEvent?()
        try postDown()
        downPosted = true
        pressOwner = heldState.recordMouseDown(.left, at: clickPoint)
        beforeDownAtNs = env.nowNs()

        env.waitNs(budget.dwellNs)

        guard let owner = pressOwner, heldState.takePress(.left, owner: owner) else {
            pressConsumed = true
            upPosted = true
            throw LiveDispatchGate.InterruptedDrag()
        }
        pressConsumed = true
        try postUp()
        upPosted = true
        pressedAtNs = env.nowNs()

        env.waitNs(budget.postUpNs)
        let finalSettleNs = env.nowNs()
        settleAtNs = finalSettleNs
        completedPulse = true

        // Restore cursor eagerly before returning `PulseResult` so `restoredCursor`
        // accurately reflects the outcome inside the returned value (`warped` becomes false).
        restoreCursorIfEligible()

        return PulseResult(
            mode: budget.mode,
            budget: budget,
            downPosted: downPosted,
            upPosted: upPosted,
            restoredCursor: restoredCursor,
            hoverAtNs: hoverAtNs ?? finalSettleNs,
            beforeDownAtNs: beforeDownAtNs ?? finalSettleNs,
            pressedAtNs: pressedAtNs ?? finalSettleNs,
            settleAtNs: finalSettleNs
        )
    }
}
