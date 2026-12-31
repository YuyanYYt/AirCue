import Foundation
import CoreGraphics

typealias StrategicMatchResult = AdvisoryPhase.StrategicMatchResult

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

    struct StrategicMatchResult: Equatable, Sendable {
        let matched: Bool
        let relocated: Bool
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
        let privacyBlocked = TurboPrivacyPolicy.isPrivacyEnforced && (isEphemeral || frame.limitedSharing || frame.ax.secure)
        guard !privacyBlocked, !frame.picture.sample.isEmpty else { return nil }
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

    /// Strips leading and trailing transient unread-count badges (e.g., `"微信 (3)"`, `"微信 (99+)"`,
    /// `"(2) 收件箱"`, `"[3] 钉钉"`) so badge count changes never invalidate live strategic advice.
    static func normalizedTitleForStrategicMatch(_ title: String) -> String {
        let originalTrimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !originalTrimmed.isEmpty else { return "" }

        func isUnreadBadgeContent(_ inner: Substring) -> Bool {
            var body = inner.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            guard !body.isEmpty else { return false }
            let lower = body.lowercased()
            var hasKeyword = false
            for suffix in ["条未读", "封未读", "未读", "unread", "new"] where lower.hasSuffix(suffix) {
                body = body.dropLast(suffix.count).trimmingCharacters(in: .whitespacesAndNewlines)[...]
                hasKeyword = true
                break
            }
            let hasPlus = (body.last == "+")
            if hasPlus {
                body = body.dropLast()
            }
            guard !body.isEmpty, body.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }
            if hasKeyword || hasPlus {
                return true
            }
            // Reject bare integers > 999 and 4-digit year-like values (1900...2099)
            // so distinct documents like "报告 (2025)" vs "报告 (2026)" or "订单 (100234)" never collapse.
            guard body.count <= 3, let value = Int(body), value <= 999, !(1900...2099).contains(value) else {
                return false
            }
            return true
        }

        let pairs: [(open: Character, close: Character)] = [
            ("(", ")"),
            ("[", "]"),
            ("（", "）"),
            ("【", "】")
        ]

        var s = originalTrimmed[...]
        while true {
            var stripped = false
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            if let first = s.first, let pair = pairs.first(where: { $0.open == first }) {
                let afterOpen = s.index(after: s.startIndex)
                if let closeIdx = s[afterOpen...].firstIndex(of: pair.close),
                   isUnreadBadgeContent(s[afterOpen..<closeIdx]) {
                    s = s[s.index(after: closeIdx)...]
                    stripped = true
                }
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            if let last = s.last, let pair = pairs.first(where: { $0.close == last }) {
                let beforeClose = s.index(before: s.endIndex)
                if let openIdx = s[..<beforeClose].lastIndex(of: pair.open),
                   isUnreadBadgeContent(s[s.index(after: openIdx)..<beforeClose]) {
                    s = s[..<openIdx]
                    stripped = true
                }
            }
            if !stripped { break }
        }
        let result = String(s).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? originalTrimmed : result
    }

    private func matchesCoreSurfaceInvariants(_ frame: Observation, version: Version, isEphemeral: Bool) -> Bool {
        let privacyOK = TurboPrivacyPolicy.isRuntimeUnrestricted || (!isEphemeral && !frame.limitedSharing && !frame.ax.secure)
        return self.version.owner == version.owner &&
            self.version.constraintEpoch == version.constraintEpoch &&
            self.version.generation == version.generation &&
            privacyOK &&
            pid == frame.pid && bundle == frame.bundle && window == frame.windowID &&
            bounds.close(to: frame.effectiveWindowBounds, tolerance: 4) &&
            hasModalOrSheet == frame.ax.hasModalOrSheet &&
            modalSignature == frame.ax.modalSignature
    }

    private func pixelDriftExceeded(against frame: Observation) -> Bool {
        sample.count != frame.picture.sample.count || Core.change(sample, frame.picture.sample) >= 0.18
    }

    /// Returns `true` when strategic advice matched across a progress change (`!= self.version.progress`),
    /// raw title badge update, focus/role shift, or pixel drift (`>= 0.18`), signaling `Session` to prepend `relocatedPrefix`.
    func requiresRelocatedPrefix(for currentVersion: Version, frame: Observation? = nil) -> Bool {
        if currentVersion.progress != self.version.progress {
            return true
        }
        if let frame {
            return title != frame.ax.windowTitle ||
                focus != frame.ax.focusedFrame ||
                role != frame.ax.focusedRole ||
                pixelDriftExceeded(against: frame)
        }
        return false
    }

    /// Evaluates strategic phase compatibility while tolerating transient unread-count badge updates
    /// and up to +2 steps of forward `version.progress`, reporting whether coordinate re-verification is needed.
    func evaluateStrategic(_ frame: Observation, version: Version, isEphemeral: Bool = false) -> StrategicMatchResult {
        guard matchesCoreSurfaceInvariants(frame, version: version, isEphemeral: isEphemeral),
              Self.normalizedTitleForStrategicMatch(title) == Self.normalizedTitleForStrategicMatch(frame.ax.windowTitle) else {
            return StrategicMatchResult(matched: false, relocated: false)
        }
        let (delta, overflow) = version.progress.subtractingReportingOverflow(self.version.progress)
        guard !overflow, delta >= 0, delta <= 2 else {
            return StrategicMatchResult(matched: false, relocated: false)
        }
        let relocated = requiresRelocatedPrefix(for: version, frame: frame)
        return StrategicMatchResult(matched: true, relocated: relocated)
    }

    /// Strategic `.execute` phase match: enforces all task/surface/modal invariants while
    /// tolerating unread-count badge updates, up to +2 progress steps, and local pixel drift.
    func matchesStrategic(_ frame: Observation, version: Version, isEphemeral: Bool = false) -> Bool {
        evaluateStrategic(frame, version: version, isEphemeral: isEphemeral).matched
    }

    /// Strict terminal frame-lock reserved for `.complete` / `done_audit` / `.ask` verdicts:
    /// requires all surface invariants, exact title and progress equality, identical focus geometry/role,
    /// and `Core.change < 0.18`.
    func matchesTerminal(_ frame: Observation, version: Version, isEphemeral: Bool = false) -> Bool {
        matchesCoreSurfaceInvariants(frame, version: version, isEphemeral: isEphemeral) &&
            title == frame.ax.windowTitle &&
            self.version.progress == version.progress &&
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
