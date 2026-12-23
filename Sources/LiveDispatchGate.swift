import Foundation

/// One instance per job. Only side effects wait here. Network reads, planning
/// and the real-time microphone remain live while a new utterance is decoded.
final class LiveDispatchGate: @unchecked Sendable {
    @TaskLocal static var current: LiveDispatchGate?
    private let lock = NSLock()
    private enum State { case open, paused, cancelled }
    private var state = State.open
    private var waiters = [UUID: CheckedContinuation<Void, Error>]()
    private var revision: UInt64 = 0

    var generation: UInt64 { lock.withLock { revision } }
    var isPaused: Bool { lock.withLock { state == .paused } }
    private var open: Bool { lock.withLock { state == .open } }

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
        guard gate.lock.withLock({ gate.state == .open && gate.revision == generation }) else {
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

    @discardableResult
    func pause() -> Bool {
        lock.withLock {
            guard state == .open else { return false }
            revision &+= 1
            state = .paused
            return true
        }
    }

    func resume() { settle(.open) }
    func cancel() { settle(.cancelled) }

    private func settle(_ next: State) {
        let waiting = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard state != .cancelled else { return [] }
            state = next
            let result = Array(waiters.values)
            waiters.removeAll()
            return result
        }
        for item in waiting {
            if next == .cancelled { item.resume(throwing: CancellationError()) }
            else { item.resume() }
        }
    }

    /// No timers on the dispatch path. Re-check the state after waking so a
    /// second speech start cannot lend an old waiter a stale permission.
    @discardableResult
    func wait() async throws -> Bool {
        var suspended = false
        while true {
            try Task.checkCancellation()
            switch lock.withLock({ state }) {
            case .open: return suspended
            case .cancelled: throw CancellationError()
            case .paused: break
            }
            suspended = true
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let parked = lock.withLock {
                        guard state == .paused, !Task.isCancelled else { return false }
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
