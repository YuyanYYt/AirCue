import Foundation

/// Tracks the active reply bubble target, last relative move step, scale
/// direction, layout revision, and dismissed-target tombstones across turns.
struct ReplyContext: Equatable, Sendable {
    private static let maxTombstones = 64

    var selectedReplyID: UInt64?
    var lastMoveStep: ReplyAdjustment.Step?
    var lastScaleDirection: Int?
    var layoutRevision: UInt64 = 0
    var updatedAt: Date?
    var dismissedTombstoneIDs: Set<UInt64> = []

    var dismissedTombstoneID: UInt64? {
        dismissedTombstoneIDs.max()
    }

    mutating func recordReplyShown(_ id: UInt64, at now: Date = Date()) {
        if selectedReplyID != id {
            selectedReplyID = id
            lastMoveStep = nil
            lastScaleDirection = nil
        }
        dismissedTombstoneIDs.remove(id)
        layoutRevision &+= 1
        updatedAt = now
    }

    mutating func recordMove(id: UInt64, step: ReplyAdjustment.Step, at now: Date = Date()) {
        if selectedReplyID != id {
            lastScaleDirection = nil
        }
        selectedReplyID = id
        lastMoveStep = step
        dismissedTombstoneIDs.remove(id)
        layoutRevision &+= 1
        updatedAt = now
    }

    /// Preserves `lastMoveStep` when adjusting size or tone on the same bubble
    /// so directional continuations ("再多挪一点") survive intervening tweaks.
    mutating func recordScaleOrTint(id: UInt64, scaleDirection: Int? = nil, at now: Date = Date()) {
        if selectedReplyID != id {
            lastMoveStep = nil
            lastScaleDirection = scaleDirection
        } else if let scaleDirection {
            lastScaleDirection = scaleDirection
        }
        selectedReplyID = id
        dismissedTombstoneIDs.remove(id)
        layoutRevision &+= 1
        updatedAt = now
    }

    /// Records a tombstone without silently redirecting bare follow-ups to a surviving bubble.
    mutating func markDismissed(_ id: UInt64, at now: Date = Date()) {
        dismissedTombstoneIDs.insert(id)
        while dismissedTombstoneIDs.count > Self.maxTombstones, let oldest = dismissedTombstoneIDs.min() {
            dismissedTombstoneIDs.remove(oldest)
        }
        if selectedReplyID == id || selectedReplyID == nil {
            selectedReplyID = id
            lastMoveStep = nil
            lastScaleDirection = nil
        }
        layoutRevision &+= 1
        updatedAt = now
    }

    func isTombstoned(_ id: UInt64) -> Bool {
        dismissedTombstoneIDs.contains(id)
    }

    func hasRecentReply(visibleTargets: [ReplyTarget], now: Date = Date(), window: TimeInterval = 15) -> Bool {
        if visibleTargets.contains(where: { !isTombstoned($0.id) }) {
            return true
        }
        guard let selectedReplyID, !isTombstoned(selectedReplyID), let updatedAt else {
            return false
        }
        let elapsed = now.timeIntervalSince(updatedAt)
        return elapsed >= 0 && elapsed <= window
    }

    func priorMoveStep(for id: UInt64) -> ReplyAdjustment.Step? {
        guard selectedReplyID == id, !isTombstoned(id) else { return nil }
        return lastMoveStep
    }

    mutating func reset() {
        self = ReplyContext()
    }
}
