import Foundation
import CoreGraphics

/// A strategy may outlive one capture. It never supplies executable input.
/// Barge-in, a goal change or a new stage retires even a pixel-identical view.
struct AdvisoryPhase {
    struct Version: Equatable {
        let owner: UUID
        let generation: UInt64
        let progress: Int
    }

    let version: Version
    private let pid: pid_t
    private let bundle: String
    private let window: CGWindowID
    private let bounds: CGRect
    private let title: String
    private let focus: CGRect?
    private let role: String
    private let sample: [UInt8]

    init?(_ frame: Observation, version: Version) {
        guard !frame.limitedSharing, !frame.ax.secure, !frame.picture.sample.isEmpty else { return nil }
        self.version = version
        pid = frame.pid
        bundle = frame.bundle
        window = frame.windowID
        bounds = frame.effectiveWindowBounds
        title = frame.ax.windowTitle
        focus = frame.ax.focusedFrame
        role = frame.ax.focusedRole
        sample = frame.picture.sample
    }

    func matches(_ frame: Observation, version: Version) -> Bool {
        self.version == version && !frame.limitedSharing && !frame.ax.secure &&
            pid == frame.pid && bundle == frame.bundle && window == frame.windowID &&
            bounds == frame.effectiveWindowBounds && title == frame.ax.windowTitle &&
            focus == frame.ax.focusedFrame && role == frame.ax.focusedRole &&
            sample.count == frame.picture.sample.count && Core.change(sample, frame.picture.sample) < 0.18
    }
}

/// Start the clock when the concurrent request is launched. A later question
/// can spend only the unelapsed portion, even if a stall occurred earlier.
@MainActor final class LiveAdvisory {
    let phase: AdvisoryPhase
    let start = Timeline.Anchor()
    let deadline: ContinuousClock.Instant
    private(set) var ready = false
    private(set) var consumed = false
    private(set) var expired = false
    private var value: DirectorAdvice?
    private var waiter: CheckedContinuation<DirectorAdvice?, Never>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    init(phase: AdvisoryPhase, budget: Duration = .milliseconds(4500)) {
        self.phase = phase
        deadline = .now + budget
    }

    func start(_ operation: @escaping @MainActor () async -> DirectorAdvice?) {
        guard work == nil, !consumed else { return }
        work = Task { [weak self] in
            let advice = await operation()
            guard let self, !Task.isCancelled else { return }
            guard ContinuousClock.now <= self.deadline else { self.cancel(expired: true); return }
            self.timer?.cancel()
            self.ready = true
            self.value = advice
            self.resolve(advice)
        }
        let until = deadline
        timer = Task { [weak self] in
            do { try await Task.sleep(until: until, clock: .continuous) } catch { return }
            if self?.ready == false { self?.cancel(expired: true) }
        }
    }

    /// Non-blocking pickup reserved strictly for actionable `.execute` guidance so
    /// a finished `.complete` or `.ask` verdict stays intact for its terminal handler.
    func takeExecuteIfReady() -> DirectorAdvice? {
        guard !Task.isCancelled, ready, !consumed, waiter == nil,
              case .execute = value else { return nil }
        consumed = true
        return value
    }

    /// On a stall, pick up only advice already available. Wait only when the
    /// executor has no next action and otherwise would stop to ask the user.
    func take(wait: Bool) async -> DirectorAdvice? {
        guard !Task.isCancelled, !consumed, waiter == nil else { return nil }
        if ready { consumed = true; return value }
        guard wait else { return nil }
        guard work != nil, ContinuousClock.now < deadline else { cancel(expired: true); return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: nil); return }
                waiter = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    func cancel(expired: Bool = false) {
        timer?.cancel()
        work?.cancel()
        self.expired = self.expired || expired
        consumed = true
        value = nil
        resolve(nil)
    }

    private func resolve(_ advice: DirectorAdvice?) {
        guard let continuation = waiter else { return }
        waiter = nil
        consumed = true
        continuation.resume(returning: advice)
    }
}
