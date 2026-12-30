import CoreGraphics
import Foundation

/// Bounded authorization lease permitting speech-free visual watch wakeups ONLY
/// during an explicit `conditionalWait` step.
struct WatchedGoalLease: Equatable, Sendable {
    let id: UUID
    let ownerAttemptID: UUID
    let taskID: UUID
    let frozenAuthorizationSource: String
    let frozenTargetBundle: String?
    let frozenWindowID: CGWindowID?
    let maxWakeups: Int
    var remainingWakeups: Int
    let armedAt: Date
    let expiresAt: Date
}

/// Coordinates visual-watch wakeups during active `conditionalWait` while enforcing all 5 invariants:
/// 1. Lease minted ONLY during active `conditionalWait` with hard caps (`maxWakeups <= 3`, `maxWallSeconds <= 120`).
/// 2. `activeLease == nil` drops 100% of speech-free wakeups at 0 ms.
/// 3. Synchronous `revoke(reason:)` clears `activeLease = nil` immediately on stop/finish/endListening/Esc/bargeIn/ephemeralSurface.
/// 4. 750 ms refractory debounce + `plannerInFlight` gate + `remainingWakeups` decrement + expiry check + `ownerAttemptID` match.
/// 5. Anti-prompt-injection: `WakeupPayload` always preserves `lease.frozenAuthorizationSource` byte-for-byte
///    and wraps any untrusted trigger note inside `[OBSERVATION_ONLY: UNTRUSTED_VISUAL_TRIGGER]...[/OBSERVATION_ONLY]`.
@MainActor
final class VisualWatchCoordinator {
    static let maxAllowedWakeups: Int = 3
    static let maxAllowedWallSeconds: TimeInterval = 120
    static let refractoryIntervalSeconds: TimeInterval = 0.75
    static let untrustedOpenTag = "[OBSERVATION_ONLY: UNTRUSTED_VISUAL_TRIGGER]"
    static let untrustedCloseTag = "[/OBSERVATION_ONLY]"
    private static let maxUntrustedNoteChars = 400

    enum RevokeReason: String, Codable, Sendable {
        case stop
        case finish
        case endListening
        case escapeKey
        case bargeIn
        case ephemeralSurface
        case expired
        case budgetExhausted
        case superseded
        case manual
    }

    enum DropReason: String, Equatable, Sendable {
        case noActiveLease
        case plannerInFlight
        case attemptMismatch
        case leaseExpired
        case budgetExhausted
        case refractoryDebounce
        case targetMismatch
    }

    struct WakeupPayload: Equatable, Sendable {
        let leaseID: UUID
        let ownerAttemptID: UUID
        let taskID: UUID
        /// Byte-for-byte copy of `lease.frozenAuthorizationSource` (never overwritten by visual event prose).
        let frozenAuthorizationSource: String
        let frozenTargetBundle: String?
        let frozenWindowID: CGWindowID?
        /// Untrusted visual trigger description strictly boxed in `[OBSERVATION_ONLY: UNTRUSTED_VISUAL_TRIGGER]...[/OBSERVATION_ONLY]`.
        let wrappedUntrustedObservation: String?
        let wakeupIndex: Int
        let remainingWakeups: Int
        let triggeredAt: Date
    }

    enum WakeupDecision: Equatable, Sendable {
        case accepted(WakeupPayload)
        case dropped(DropReason)
    }

    private(set) var activeLease: WatchedGoalLease?
    private(set) var lastRevokeReason: RevokeReason?
    private var lastAcceptedAt: Date?
    private var lastReportedWatchActive: Bool = false
    private var expiryTask: Task<Void, Never>?

    deinit {
        expiryTask?.cancel()
    }

    /// Caller may keep this synced with Channel-2 planner liveness or pass `plannerInFlight` per call.
    var plannerInFlight: Bool = false

    /// Notifies video capture (`WebRTCTransceiver` / `ScreenVideoCapturer`) to transition `0 Hz <-> 2 Hz`.
    var onWatchStateChanged: ((Bool) -> Void)?

    var isWatchActive: Bool {
        guard let lease = activeLease else { return false }
        return lease.remainingWakeups > 0
    }

    var activeWatchFPS: Int {
        isWatchActive ? 2 : 0
    }

    /// Mints a bounded `WatchedGoalLease` for an active `conditionalWait`.
    /// Enforces hard caps `maxWakeups <= 3` and `maxWallSeconds <= 120`, and requires a non-empty authorization source.
    @discardableResult
    func arm(
        attemptID: UUID,
        taskID: UUID,
        frozenAuthorizationSource: String,
        frozenTargetBundle: String? = nil,
        frozenWindowID: CGWindowID? = nil,
        maxWakeups: Int = 3,
        maxWallSeconds: TimeInterval = 120,
        now: Date = Date(),
        autoExpire: Bool = true
    ) -> WatchedGoalLease? {
        expiryTask?.cancel()
        expiryTask = nil

        guard !frozenAuthorizationSource.trimmed.isEmpty else {
            revoke(reason: .manual)
            return nil
        }

        let cappedWakeups = max(1, min(Self.maxAllowedWakeups, maxWakeups))
        let cappedWallSeconds = max(1, min(Self.maxAllowedWallSeconds, maxWallSeconds))
        let cleanBundle = (frozenTargetBundle?.trimmed.isEmpty == false) ? frozenTargetBundle?.trimmed : nil

        let lease = WatchedGoalLease(
            id: UUID(),
            ownerAttemptID: attemptID,
            taskID: taskID,
            frozenAuthorizationSource: frozenAuthorizationSource,
            frozenTargetBundle: cleanBundle,
            frozenWindowID: frozenWindowID,
            maxWakeups: cappedWakeups,
            remainingWakeups: cappedWakeups,
            armedAt: now,
            expiresAt: now.addingTimeInterval(cappedWallSeconds)
        )
        activeLease = lease
        lastAcceptedAt = nil
        lastRevokeReason = nil
        emitWatchStateIfChanged()

        if autoExpire {
            let leaseID = lease.id
            expiryTask = Task { [weak self] in
                do {
                    try await Task.sleep(for: .seconds(cappedWallSeconds))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, self.activeLease?.id == leaseID else { return }
                self.revoke(reason: .expired)
            }
        }
        return lease
    }

    /// Synchronously clears `activeLease = nil` and transitions watch state to `false` (`0 Hz`).
    func revoke(reason: RevokeReason) {
        expiryTask?.cancel()
        expiryTask = nil
        lastRevokeReason = reason
        activeLease = nil
        lastAcceptedAt = nil
        emitWatchStateIfChanged()
    }

    /// Evaluates a speech-free visual wakeup trigger against all 5 invariants.
    func evaluateWakeup(
        currentAttemptID: UUID,
        plannerInFlight: Bool = false,
        untrustedTriggerNote: String? = nil,
        observedBundle: String? = nil,
        observedWindowID: CGWindowID? = nil,
        now: Date = Date()
    ) -> WakeupDecision {
        // Invariant 2: No active lease -> drop 100% at 0 ms.
        guard var lease = activeLease else {
            return .dropped(.noActiveLease)
        }

        // Invariant 4a: Owner attempt must match (revoke immediately even if plannerInFlight).
        guard lease.ownerAttemptID == currentAttemptID else {
            revoke(reason: .superseded)
            return .dropped(.attemptMismatch)
        }

        // Invariant 4b: Must be strictly within lease wall-clock deadline (revoke immediately even if plannerInFlight).
        guard now < lease.expiresAt else {
            revoke(reason: .expired)
            return .dropped(.leaseExpired)
        }

        // Invariant 4c: Remaining wakeup budget must be > 0.
        guard lease.remainingWakeups > 0 else {
            revoke(reason: .budgetExhausted)
            return .dropped(.budgetExhausted)
        }

        // Invariant 4d: Drop while planner is in flight.
        if plannerInFlight || self.plannerInFlight {
            return .dropped(.plannerInFlight)
        }

        // Fail-closed frozen target scope check: when lease freezes bundle or window, observed metadata must match.
        if let frozenBundle = lease.frozenTargetBundle {
            guard let observed = observedBundle?.trimmed, !observed.isEmpty, observed == frozenBundle else {
                return .dropped(.targetMismatch)
            }
        }
        if let frozenWin = lease.frozenWindowID {
            guard let observedWin = observedWindowID, observedWin == frozenWin else {
                return .dropped(.targetMismatch)
            }
        }

        // Invariant 4e: 750 ms refractory debounce.
        if let lastAcceptedAt, now.timeIntervalSince(lastAcceptedAt) < Self.refractoryIntervalSeconds {
            return .dropped(.refractoryDebounce)
        }

        // Accept wakeup & decrement budget.
        lease.remainingWakeups -= 1
        activeLease = lease
        lastAcceptedAt = now
        if lease.remainingWakeups == 0 {
            expiryTask?.cancel()
            expiryTask = nil
        }
        let wakeupIndex = lease.maxWakeups - lease.remainingWakeups
        emitWatchStateIfChanged()

        // Invariant 5: Byte-for-byte frozen authorization source + strictly delimited untrusted trigger note.
        let wrappedObservation = Self.wrapUntrustedObservation(untrustedTriggerNote)
        let payload = WakeupPayload(
            leaseID: lease.id,
            ownerAttemptID: lease.ownerAttemptID,
            taskID: lease.taskID,
            frozenAuthorizationSource: lease.frozenAuthorizationSource,
            frozenTargetBundle: lease.frozenTargetBundle,
            frozenWindowID: lease.frozenWindowID,
            wrappedUntrustedObservation: wrappedObservation,
            wakeupIndex: wakeupIndex,
            remainingWakeups: lease.remainingWakeups,
            triggeredAt: now
        )
        return .accepted(payload)
    }

    static func wrapUntrustedObservation(_ rawNote: String?) -> String? {
        guard let rawNote else { return nil }
        let trimmed = rawNote.trimmed
        guard !trimmed.isEmpty else { return nil }
        let redacted = SensitivePayloadFilter.redact(trimmed).redacted

        // Strip Unicode control/format scalars (Cc/Cf) and collapse whitespace/newlines to single spaces.
        var cleanedScalars = String.UnicodeScalarView()
        var prevWasSpace = false
        for scalar in redacted.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar.properties.isWhitespace || scalar == "\n" || scalar == "\r" || scalar == "\t" {
                if !prevWasSpace {
                    cleanedScalars.append(" ")
                    prevWasSpace = true
                }
                continue
            }
            if category == .control || category == .format {
                continue
            }
            cleanedScalars.append(scalar)
            prevWasSpace = false
        }

        var sanitized = String(cleanedScalars).trimmed
        guard !sanitized.isEmpty else { return nil }

        // Escape bracket/angle delimiters and neutralize any `observation_only` marker before length clamping.
        sanitized = sanitized
            .replacingOccurrences(of: "[", with: "［")
            .replacingOccurrences(of: "]", with: "］")
            .replacingOccurrences(of: "<", with: "＜")
            .replacingOccurrences(of: ">", with: "＞")
            .replacingOccurrences(of: "observation_only", with: "observation-only", options: .caseInsensitive)

        let bounded = sanitized.count <= maxUntrustedNoteChars
            ? sanitized
            : String(sanitized.prefix(maxUntrustedNoteChars))
        return "\(untrustedOpenTag)\(bounded)\(untrustedCloseTag)"
    }

    private func emitWatchStateIfChanged() {
        let nowActive = isWatchActive
        guard nowActive != lastReportedWatchActive else { return }
        lastReportedWatchActive = nowActive
        onWatchStateChanged?(nowActive)
    }
}
