import Foundation
import CoreGraphics

/// A strategy may outlive one capture. It never supplies executable input.
/// Barge-in, a goal/constraint change, a modal sheet/dialog, or a new stage retires even a pixel-identical view.
struct AdvisoryPhase: Sendable {
    struct Version: Equatable, Sendable {
        let owner: UUID
        let generation: UInt64
        let progress: Int
        let constraintEpoch: UInt64

        init(owner: UUID, generation: UInt64, progress: Int, constraintEpoch: UInt64 = 0) {
            self.owner = owner
            self.generation = generation
            self.progress = progress
            self.constraintEpoch = constraintEpoch
        }
    }

    let version: Version
    private let pid: pid_t
    private let bundle: String
    private let window: CGWindowID
    private let bounds: CGRect
    private let title: String
    private let hasModalOrSheet: Bool
    private let modalSignature: Int
    private let focus: CGRect?
    private let role: String
    private let sample: [UInt8]

    init?(_ frame: Observation, version: Version, isEphemeral: Bool = false) {
        guard !isEphemeral, !frame.limitedSharing, !frame.ax.secure, !frame.picture.sample.isEmpty else { return nil }
        self.version = version
        pid = frame.pid
        bundle = frame.bundle
        window = frame.windowID
        bounds = frame.effectiveWindowBounds
        title = frame.ax.windowTitle
        hasModalOrSheet = frame.ax.hasModalOrSheet
        modalSignature = frame.ax.modalSignature
        focus = frame.ax.focusedFrame
        role = frame.ax.focusedRole
        sample = frame.picture.sample
    }

    /// Strategic `.execute` phase match: enforces all 9 task/surface/modal invariants while
    /// tolerating toolbar/popover pixel drift and focus shifts inside the same work surface.
    func matchesStrategic(_ frame: Observation, version: Version, isEphemeral: Bool = false) -> Bool {
        self.version.owner == version.owner &&
            self.version.constraintEpoch == version.constraintEpoch &&
            self.version.generation == version.generation &&
            !isEphemeral && !frame.limitedSharing && !frame.ax.secure &&
            pid == frame.pid && bundle == frame.bundle && window == frame.windowID &&
            bounds.close(to: frame.effectiveWindowBounds, tolerance: 4) &&
            title == frame.ax.windowTitle &&
            hasModalOrSheet == frame.ax.hasModalOrSheet &&
            modalSignature == frame.ax.modalSignature &&
            self.version.progress == version.progress
    }

    /// Strict terminal frame-lock reserved for `.complete` / `done_audit` / `.ask` verdicts:
    /// requires all 9 strategic invariants plus identical focus geometry/role and `Core.change < 0.18`.
    func matchesTerminal(_ frame: Observation, version: Version, isEphemeral: Bool = false) -> Bool {
        matchesStrategic(frame, version: version, isEphemeral: isEphemeral) &&
            focus == frame.ax.focusedFrame && role == frame.ax.focusedRole &&
            sample.count == frame.picture.sample.count && Core.change(sample, frame.picture.sample) < 0.18
    }

    /// Legacy alias delegating strictly to `matchesTerminal` for backward compatibility.
    func matches(_ frame: Observation, version: Version) -> Bool {
        matchesTerminal(frame, version: version)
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
