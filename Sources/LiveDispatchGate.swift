import Foundation

/// One instance per job. Only side effects wait here. Network reads, planning
/// and the real-time microphone remain live while a new utterance is decoded.
final class LiveDispatchGate: @unchecked Sendable {
    @TaskLocal static var current: LiveDispatchGate?
    private let lock = NSLock()
    private var hardPaused = false
    private var softPaused = false
    private var cancelled = false
    private var waiters = [UUID: CheckedContinuation<Void, Error>]()
    private var revision: UInt64 = 0

    /// Invalidation generation: bumped ONLY on hard `pause()`, `invalidate()`, `cancel()`,
    /// or `escalateSoftPauseToHardInvalidation()` — NEVER bumped by `softPause()`.
    var generation: UInt64 { lock.withLock { revision } }
    var isHardPaused: Bool { lock.withLock { !cancelled && hardPaused } }
    var isSoftPaused: Bool { lock.withLock { !cancelled && softPaused } }
    var isPaused: Bool { lock.withLock { !cancelled && (hardPaused || softPaused) } }
    private var isOpenLocked: Bool { !cancelled && !hardPaused && !softPaused }
    private var open: Bool { lock.withLock { isOpenLocked } }

    /// Synchronous AX reads can span an interruption after beforeInput().
    /// Check at the final mutation boundary without locking across an IPC.
    static var mayCommit: Bool { !Task.isCancelled && current?.open != false }

    static func checkCommit() throws {
        try Task.checkCancellation()
        guard mayCommit else { throw TargetMoved.beforeDispatch }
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
    @discardableResult
    func pause() -> Bool {
        lock.withLock {
            guard !cancelled, !hardPaused else { return false }
            revision &+= 1
            hardPaused = true
            softPaused = false
            return true
        }
    }

    /// Soft pause: temporarily halts dispatch WITHOUT bumping `generation` so harmless noise /
    /// additive speech can resume seamlessly without invalidating pre-planned work.
    @discardableResult
    func softPause() -> Bool {
        lock.withLock {
            guard isOpenLocked else { return false }
            softPaused = true
            return true
        }
    }

    /// Clears ONLY `isSoftPaused`, never clearing a hard pause!
    func resumeSoftPause() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard !cancelled, softPaused else { return [] }
            softPaused = false
            guard !hardPaused else { return [] }
            let result = Array(waiters.values)
            waiters.removeAll()
            return result
        }
        for item in waiting {
            item.resume()
        }
    }

    /// Promotes a soft pause (or open gate) to a hard pause AND bumps `generation`
    /// so stale pre-planned actions and batches are strictly discarded.
    @discardableResult
    func escalateSoftPauseToHardInvalidation() -> Bool {
        lock.withLock {
            guard !cancelled, !hardPaused else { return false }
            softPaused = false
            hardPaused = true
            revision &+= 1
            return true
        }
    }

    /// Bumps the invalidation generation without changing pause/cancel state.
    @discardableResult
    func invalidate() -> UInt64 {
        lock.withLock {
            revision &+= 1
            return revision
        }
    }

    func resume() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard !cancelled else { return [] }
            hardPaused = false
            softPaused = false
            let result = Array(waiters.values)
            waiters.removeAll()
            return result
        }
        for item in waiting {
            item.resume()
        }
    }

    func cancel() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard !cancelled else { return [] }
            cancelled = true
            hardPaused = false
            softPaused = false
            revision &+= 1
            let result = Array(waiters.values)
            waiters.removeAll()
            return result
        }
        for item in waiting {
            item.resume(throwing: CancellationError())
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

    /// Call only before starting an input, never between a down/up pair.
    /// Re-check the recipient after an interruption, including pauses shorter
    /// than the preceding asynchronous AX read or cursor movement.
    static func beforeInput(_ frame: Observation? = nil, at point: CGPoint? = nil,
                            since generation: UInt64? = nil) async throws {
        try Task.checkCancellation()
        guard let gate = current else { return }
        let waited = try await gate.wait()
        guard waited || (generation != nil && generation != gate.generation) else { return }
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
