import Foundation

enum ReplyLifetime {
    // Start counting after the final letter. A stationary cursor must not pin
    // an answer forever. Active reading gestures restart the full interval.
    static func seconds(for text: String, minimum: Double = 0) -> Double {
        min(30, max(minimum, 24, 20 + Double(text.count) / 10))
    }
}

/// One deadline per answer. A held reply retains its elapsed reading time
/// when another answer appears. Neither playback nor input waits on this task.
@MainActor
final class ReplyExpiry {
    private let interval: Duration
    private var readUntil: ContinuousClock.Instant
    private var graceUntil: ContinuousClock.Instant?
    private var deadline: ContinuousClock.Instant { max(readUntil, graceUntil ?? readUntil) }
    private nonisolated(unsafe) var task: Task<Void, Never>?

    init(seconds: Double) {
        interval = .seconds(seconds)
        readUntil = .now + interval
    }

    func read() {
        readUntil = .now + interval
        graceUntil = nil
    }

    /// Protect a command already being spoken close to expiry. Do not turn
    /// incidental noise into another complete reading interval.
    func protectSpeech() {
        graceUntil = min(readUntil + .seconds(4), .now + .seconds(4))
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func begin(reading: @escaping @MainActor () -> Bool, expired: @escaping @MainActor () -> Void) {
        cancel()
        let initial = deadline
        task = Task { @MainActor [weak self] in
            var next = initial
            while !Task.isCancelled {
                do { try await Task.sleep(until: next, tolerance: .milliseconds(25), clock: .continuous) } catch { return }
                guard let self, !Task.isCancelled else { return }
                if self.deadline > .now { next = self.deadline; continue }
                if reading() { next = .now + .milliseconds(250); continue }
                expired()
                return
            }
        }
    }

    deinit { task?.cancel() }
}

/// Reveal grapheme clusters on the display only. The model stream, task
/// receipts and speech interruption never wait for the drawing clock.
@MainActor
final class ReplyReveal {
    var onChange: (() -> Void)?
    private(set) var visible = ""
    private var pending: Substring = ""
    private var burst = 1
    private nonisolated(unsafe) var clock: Task<Void, Never>?
    var animating: Bool { !pending.isEmpty }

    deinit { clock?.cancel() }

    func reset() {
        clock?.cancel()
        clock = nil
        visible = ""
        pending = ""
    }

    func accept(_ text: String, restart: Bool, instant: Bool) {
        if restart || !text.hasPrefix(visible) { reset() }
        if instant {
            reset()
            visible = text
            return
        }
        pending = text.dropFirst(visible.count)
        if pending.isEmpty { return }
        // About 50 glyphs/s in normal speech. Catch up on a large one-shot
        // answer without making the user wait through hundreds of frames.
        burst = max(1, (pending.count + 99) / 100)
        if visible.isEmpty { advance() }
        guard clock == nil, animating else { return }
        clock = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.advance()
                self.onChange?()
                if !self.animating {
                    self.clock = nil
                    return
                }
            }
        }
    }

    func advance() {
        let next = pending.prefix(burst)
        visible.append(contentsOf: next)
        pending = pending[next.endIndex...]
    }
}
