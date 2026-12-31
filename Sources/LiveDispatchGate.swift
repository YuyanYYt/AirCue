import Foundation

/// One instance per job. Only side effects wait here. Network reads, planning
/// and the real-time microphone remain live while a new utterance is decoded.
final class LiveDispatchGate: @unchecked Sendable {
    @TaskLocal static var current: LiveDispatchGate?
    let gateID: UUID = UUID()
    private let lock = NSLock()
    private var hardPaused = false
    private var softPaused = false
    private var untrackedHardPause = false
    private var cancelled = false
    private var waiters = [UUID: CheckedContinuation<Void, Error>]()
    private var softPauseWaiters = [UUID: CheckedContinuation<Bool, Error>]()
    private var revision: UInt64 = 0

    deinit {
        let waitingSoft = lock.withLock { () -> [CheckedContinuation<Bool, Error>] in
            let result = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return result
        }
        for item in waitingSoft {
            item.resume(throwing: CancellationError())
        }
    }

    enum PauseKind: UInt8, Equatable, Sendable {
        case soft
        case hard
    }

    // A soft pause preserves the planning generation. It still has its own
    // identity so a late utterance cannot resume a later pause in that job.
    struct Pause: Equatable, Sendable {
        let generation: UInt64
        let number: UInt64
        let kind: PauseKind
        let utteranceID: UInt64
        let gateID: UUID

        init(
            generation: UInt64,
            number: UInt64,
            kind: PauseKind = .hard,
            utteranceID: UInt64 = 0,
            gateID: UUID = UUID()
        ) {
            self.generation = generation
            self.number = number
            self.kind = kind
            self.utteranceID = utteranceID
            self.gateID = gateID
        }
    }
    typealias PauseTicket = Pause
    private var pauseNumber: UInt64 = 0

    /// Invalidation generation: bumped ONLY on hard `pause()`, `invalidate()`, `cancel()`,
    /// or `escalateSoftPauseToHardInvalidation()` — NEVER bumped by `softPause()`.
    var generation: UInt64 { lock.withLock { revision } }
    var currentPauseNumber: UInt64 { lock.withLock { pauseNumber } }
    var isHardPaused: Bool { lock.withLock { !cancelled && hardPaused } }
    var isSoftPaused: Bool { lock.withLock { !cancelled && softPaused } }
    var isPaused: Bool { lock.withLock { !cancelled && (hardPaused || softPaused) } }
    var isCancelled: Bool { lock.withLock { cancelled } }
    private var isOpenLocked: Bool { !cancelled && !hardPaused && !softPaused }
    private var open: Bool { lock.withLock { isOpenLocked } }

    /// Leaf-locked snapshot check for `SpeechExecutionLedger.atomicCommit` (Tier 2 -> Tier 3).
    func canCommitLockedSnapshot(
        expectedGateID: UUID? = nil,
        expectedGeneration: UInt64? = nil,
        expectedPauseNumber: UInt64? = nil
    ) -> Bool {
        if let expectedGateID, expectedGateID != gateID { return false }
        return lock.withLock {
            guard isOpenLocked else { return false }
            if let expectedGeneration, revision != expectedGeneration { return false }
            if let expectedPauseNumber, pauseNumber != expectedPauseNumber { return false }
            return true
        }
    }

    /// Synchronous AX reads can span an interruption after beforeInput().
    /// Check at the final mutation boundary without locking across an IPC.
    static var mayCommit: Bool {
        mayCommit(interruptBus: .shared)
    }

    static func mayCommit(interruptBus: RealtimeInterruptBus?) -> Bool {
        guard !Task.isCancelled else { return false }
        if let gate = current, !gate.open { return false }
        if let interruptBus, !interruptBus.isClear() { return false }
        return true
    }

    static func checkCommit(interruptBus: RealtimeInterruptBus? = .shared) throws {
        try Task.checkCancellation()
        guard mayCommit(interruptBus: interruptBus) else { throw TargetMoved.beforeDispatch }
    }

    struct InterruptedDrag: Error {}

    /// Never suspend between mouse down and mouse up. A short interruption
    /// also invalidates this gesture if the gate has already reopened.
    static func checkDrag(since generation: UInt64?) throws {
        try Task.checkCancellation()
        guard let gate = current else { return }
        guard gate.lock.withLock({ gate.isOpenLocked && gate.revision == generation }) else {
            throw InterruptedDrag()
        }
    }

    static func hold(milliseconds: Int) async throws {
        guard let gate = current else {
            try await Task.sleep(for: .milliseconds(milliseconds))
            return
        }
        let generation = gate.generation
        let until = ContinuousClock.now + .milliseconds(milliseconds)
        repeat {
            try checkDrag(since: generation)
            try await Task.sleep(until: min(until, ContinuousClock.now + .milliseconds(12)), clock: .continuous)
        } while ContinuousClock.now < until
        try checkDrag(since: generation)
    }

    /// Hard pause: halts dispatch AND bumps `generation` so stale pre-planned actions/batches are invalidated.
    /// Marks an unticketed/external hard pause owner that only unconditional `resume()` may clear.
    @discardableResult
    func pause() -> Bool {
        let outcome = lock.withLock { () -> (changed: Bool, softWaiters: [CheckedContinuation<Bool, Error>]) in
            guard !cancelled else { return (false, []) }
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            if hardPaused {
                if !untrackedHardPause {
                    revision &+= 1
                    pauseNumber &+= 1
                    untrackedHardPause = true
                }
                return (false, soft)
            }
            revision &+= 1
            pauseNumber &+= 1
            hardPaused = true
            softPaused = false
            untrackedHardPause = true
            return (true, soft)
        }
        for item in outcome.softWaiters {
            item.resume(returning: false)
        }
        return outcome.changed
    }

    /// Soft pause: temporarily halts dispatch WITHOUT bumping `generation` so harmless noise /
    /// additive speech can resume seamlessly without invalidating pre-planned work.
    @discardableResult
    func softPause() -> Bool { acquirePause(soft: true) != nil }

    func acquirePause(soft: Bool, utteranceID: UInt64 = 0) -> Pause? {
        let outcome = lock.withLock { () -> (pause: Pause?, softWaiters: [CheckedContinuation<Bool, Error>]) in
            guard !cancelled else { return (nil, []) }
            if soft {
                guard !hardPaused else { return (nil, []) }
                softPaused = true
                pauseNumber &+= 1
                return (Pause(
                    generation: revision,
                    number: pauseNumber,
                    kind: .soft,
                    utteranceID: utteranceID,
                    gateID: gateID
                ), [])
            }
            revision &+= 1
            pauseNumber &+= 1
            hardPaused = true
            softPaused = false
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return (Pause(
                generation: revision,
                number: pauseNumber,
                kind: .hard,
                utteranceID: utteranceID,
                gateID: gateID
            ), soft)
        }
        for item in outcome.softWaiters {
            item.resume(returning: false)
        }
        return outcome.pause
    }

    /// Clears ONLY `isSoftPaused`, never clearing a hard pause!
    /// When `ticket != nil`, strictly verifies `gateID`, `kind == .soft`, `generation`, `number`, and `!hardPaused`.
    @discardableResult
    func resumeSoftPause(ifMatching ticket: Pause? = nil) -> Bool {
        let outcome = lock.withLock { () -> (resumed: Bool, waiters: [CheckedContinuation<Void, Error>], softWaiters: [CheckedContinuation<Bool, Error>]) in
            guard !cancelled, softPaused, !hardPaused else { return (false, [], []) }
            if let ticket {
                guard ticket.gateID == gateID,
                      ticket.kind == .soft,
                      ticket.generation == revision,
                      ticket.number == pauseNumber else {
                    return (false, [], [])
                }
            }
            softPaused = false
            let result = Array(waiters.values)
            waiters.removeAll()
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return (true, result, soft)
        }
        for item in outcome.waiters {
            item.resume()
        }
        for item in outcome.softWaiters {
            item.resume(returning: true)
        }
        return outcome.resumed
    }

    /// Promotes a soft pause (or open gate) to a hard pause AND bumps `generation`
    /// so stale pre-planned actions and batches are strictly discarded.
    @discardableResult
    func escalateSoftPauseToHardInvalidation() -> Bool { pause() }

    /// Bumps the invalidation generation without changing pause/cancel state.
    @discardableResult
    func invalidate() -> UInt64 {
        let outcome = lock.withLock { () -> (revision: UInt64, softWaiters: [CheckedContinuation<Bool, Error>]) in
            revision &+= 1
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return (revision, soft)
        }
        for item in outcome.softWaiters {
            item.resume(returning: false)
        }
        return outcome.revision
    }

    /// Resumes the gate. When `ticket != nil`, strictly verifies `gateID`, `generation`, `number`,
    /// refuses to clear a hard pause using a `.soft` ticket, and refuses to override an active
    /// unticketed external `pause()` owner.
    @discardableResult
    func resume(ifMatching ticket: Pause? = nil) -> Bool {
        let outcome = lock.withLock { () -> (resumed: Bool, wasHardPaused: Bool, waiters: [CheckedContinuation<Void, Error>], softWaiters: [CheckedContinuation<Bool, Error>]) in
            guard !cancelled, hardPaused || softPaused else { return (false, false, [], []) }
            if let ticket {
                guard ticket.gateID == gateID,
                      ticket.generation == revision,
                      ticket.number == pauseNumber else {
                    return (false, false, [], [])
                }
                if ticket.kind == .soft && hardPaused {
                    return (false, false, [], [])
                }
                if untrackedHardPause {
                    return (false, false, [], [])
                }
            }
            let wasHard = hardPaused
            hardPaused = false
            softPaused = false
            untrackedHardPause = false
            let result = Array(waiters.values)
            waiters.removeAll()
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return (true, wasHard, result, soft)
        }
        for item in outcome.waiters {
            item.resume()
        }
        for item in outcome.softWaiters {
            item.resume(returning: !outcome.wasHardPaused)
        }
        return outcome.resumed
    }

    func cancel() {
        let waiting = lock.withLock { () -> (waiters: [CheckedContinuation<Void, Error>], softWaiters: [CheckedContinuation<Bool, Error>]) in
            guard !cancelled else { return ([], []) }
            cancelled = true
            hardPaused = false
            softPaused = false
            untrackedHardPause = false
            revision &+= 1
            let result = Array(waiters.values)
            waiters.removeAll()
            let soft = Array(softPauseWaiters.values)
            softPauseWaiters.removeAll()
            return (result, soft)
        }
        for item in waiting.waiters {
            item.resume(throwing: CancellationError())
        }
        for item in waiting.softWaiters {
            item.resume(throwing: CancellationError())
        }
    }

    /// Waits only while a soft pause persists at the entry generation.
    /// Returns `true` when soft pause cleared without escalation/invalidation,
    /// `false` immediately upon hard pause or generation invalidation, or throws `CancellationError`.
    func waitWhileSoftPaused() async throws -> Bool {
        enum State {
            case cancelled
            case hardOrInvalidated
            case open
            case softPaused(UInt64)
        }
        let initial: State = lock.withLock {
            if cancelled || Task.isCancelled { return .cancelled }
            if hardPaused { return .hardOrInvalidated }
            if !softPaused { return .open }
            return .softPaused(revision)
        }
        let entryGen: UInt64
        switch initial {
        case .cancelled:
            throw CancellationError()
        case .hardOrInvalidated:
            return false
        case .open:
            return true
        case .softPaused(let gen):
            entryGen = gen
        }

        while true {
            try Task.checkCancellation()
            let waiterID = UUID()
            let resumedAsSoft = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, Error>) in
                    enum Immediate {
                        case cancelled
                        case hardOrInvalidated
                        case open
                    }
                    let immediate: Immediate? = lock.withLock {
                        if cancelled || Task.isCancelled { return .cancelled }
                        if hardPaused || revision != entryGen { return .hardOrInvalidated }
                        if !softPaused { return .open }
                        softPauseWaiters[waiterID] = continuation
                        return nil
                    }
                    switch immediate {
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .hardOrInvalidated:
                        continuation.resume(returning: false)
                    case .open:
                        continuation.resume(returning: true)
                    case nil:
                        break
                    }
                }
            } onCancel: {
                let item = self.lock.withLock { self.softPauseWaiters.removeValue(forKey: waiterID) }
                item?.resume(throwing: CancellationError())
            }
            if !resumedAsSoft {
                return false
            }
            let postWake: State = lock.withLock {
                if cancelled || Task.isCancelled { return .cancelled }
                if hardPaused || revision != entryGen { return .hardOrInvalidated }
                if !softPaused { return .open }
                return .softPaused(revision)
            }
            switch postWake {
            case .cancelled:
                throw CancellationError()
            case .hardOrInvalidated:
                return false
            case .open:
                return true
            case .softPaused:
                continue
            }
        }
    }

    /// No timers on the dispatch path. Re-check the state after waking so a
    /// second speech start cannot lend an old waiter a stale permission.
    @discardableResult
    func wait() async throws -> Bool {
        var suspended = false
        while true {
            try Task.checkCancellation()
            let state: (cancelled: Bool, paused: Bool) = lock.withLock {
                (cancelled, hardPaused || softPaused)
            }
            if state.cancelled { throw CancellationError() }
            if !state.paused { return suspended }
            suspended = true
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let parked = lock.withLock {
                        guard !cancelled, (hardPaused || softPaused), !Task.isCancelled else { return false }
                        waiters[id] = continuation
                        return true
                    }
                    if !parked { continuation.resume() }
                }
            } onCancel: {
                let item = self.lock.withLock { self.waiters.removeValue(forKey:id) }
                item?.resume(throwing: CancellationError())
            }
        }
    }

    struct WaitOutcome: Equatable, Sendable {
        let waited: Bool
        let elapsedMs: Int
        let generationChanged: Bool
    }

    /// Measures explicit wait duration and detects whether generation changed while waiting.
    func waitMeasuringDuration() async throws -> WaitOutcome {
        let initialGen = generation
        let start = ContinuousClock.now
        let waited = try await wait()
        let endGen = generation
        let elapsed = start.duration(to: ContinuousClock.now)
        let elapsedMs = waited
            ? max(0, Int(elapsed.components.seconds * 1000) + Int(elapsed.components.attoseconds / 1_000_000_000_000_000))
            : 0
        return WaitOutcome(waited: waited, elapsedMs: elapsedMs, generationChanged: endGen != initialGen)
    }

    /// Call only before starting an input, never between a down/up pair.
    /// Re-check the recipient after an interruption, including pauses shorter
    /// than the preceding asynchronous AX read or cursor movement.
    /// A short soft-pause wake (<= 450ms) with matching generation skips redundant IPC overhead.
    static func beforeInput(_ frame: Observation? = nil, at point: CGPoint? = nil,
                            since generation: UInt64? = nil) async throws {
        try Task.checkCancellation()
        guard let gate = current else { return }
        let outcome = try await gate.waitMeasuringDuration()
        let currentGen = gate.generation
        let generationMismatch = (generation != nil && generation != currentGen) || outcome.generationChanged
        guard outcome.waited || generationMismatch else { return }
        if outcome.waited && !generationMismatch && outcome.elapsedMs <= 450 && !gate.isHardPaused {
            return
        }
        if let frame {
            try DesktopCapture.ensure(frame, point:point)
            guard !frame.ax.secure, AXInspector().focusProtection(pid:frame.pid) != .protected else {
                throw DiveError("当前输入受到保护，未继续操作。")
            }
            if let point, AXInspector().hitTest(pid:frame.pid, point:point)?.isProtectedInput == true {
                throw DiveError("当前输入受到保护，未继续操作。")
            }
        }
        try await gate.wait()
    }
}
