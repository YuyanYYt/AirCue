import CoreGraphics
import Foundation

/// Pure, deterministic policy engine governing microphone intake suppression:
/// 1. **Rule 1 — Screen Lock**: When `isScreenLocked == true`, always suppresses mic audio
///    intake (`shouldSuppress(speechActive:)` returns `true`), preventing lock-screen room
///    audio from ever reaching local VAD, Apple Speech, or cloud ASR / Realtime WS.
/// 2. **Rule 2 — Physical Typing Gate (1.25s)**: When `!speechActive` (idle, waiting for
///    wakeup) and `secondsSinceLastPhysicalKeyDown < 1.25`, suppresses ambient / keyboard-clack
///    intake. Never triggers once `speechActive == true` so an active utterance or an urgent
///    live "停!" barge-in is never chopped mid-speech.
///
/// ### Hardware vs. Synthetic Keystrokes on macOS
/// `InputExecutor` emits synthetic keyboard events from `CGEventSource(stateID: .privateState)`.
/// On macOS Quartz Event Services, `.privateState` maintains an isolated per-source state table
/// whose synthetic events merge into `.combinedSessionState`, whereas `.hidSystemState` queries
/// only the kernel `IOHIDSystem` hardware HID driver table. As defense-in-depth for the rare
/// `IOHIDPostEvent` fallback path (`CptHIDPostEvent`), `secondsSinceLastSyntheticKeystroke`
/// optionally tracks self-injected HID timestamps so AirCue's own typing never mutes a user
/// trying to yell "停!" from idle.
struct AudioInputGuardPolicy: Sendable {
    static let defaultTypingHoldoffSeconds: TimeInterval = 1.25

    enum SuppressionReason: Equatable, Sendable {
        case none
        case screenLocked
        case physicalTyping
    }

    let typingHoldoffSeconds: TimeInterval
    private let isScreenLockedProvider: @Sendable () -> Bool
    private let secondsSinceLastPhysicalKeyDownProvider: @Sendable () -> TimeInterval
    private let secondsSinceLastSyntheticKeystrokeProvider: @Sendable () -> TimeInterval?

    init(
        typingHoldoffSeconds: TimeInterval = Self.defaultTypingHoldoffSeconds,
        isScreenLocked: @escaping @Sendable () -> Bool,
        secondsSinceLastPhysicalKeyDown: @escaping @Sendable () -> TimeInterval,
        secondsSinceLastSyntheticKeystroke: @escaping @Sendable () -> TimeInterval? = { nil }
    ) {
        self.typingHoldoffSeconds = max(0, typingHoldoffSeconds)
        self.isScreenLockedProvider = isScreenLocked
        self.secondsSinceLastPhysicalKeyDownProvider = secondsSinceLastPhysicalKeyDown
        self.secondsSinceLastSyntheticKeystrokeProvider = secondsSinceLastSyntheticKeystroke
    }

    func evaluate(speechActive: Bool) -> SuppressionReason {
        if isScreenLockedProvider() {
            return .screenLocked
        }
        guard !speechActive, typingHoldoffSeconds > 0 else {
            return .none
        }
        let elapsed = secondsSinceLastPhysicalKeyDownProvider()
        guard elapsed.isFinite, elapsed >= 0, elapsed < typingHoldoffSeconds else {
            return .none
        }
        if let syntheticElapsed = secondsSinceLastSyntheticKeystrokeProvider(),
           syntheticElapsed.isFinite,
           syntheticElapsed >= 0,
           syntheticElapsed < typingHoldoffSeconds,
           abs(elapsed - syntheticElapsed) <= 0.08 {
            return .none
        }
        return .physicalTyping
    }

    func shouldSuppress(speechActive: Bool) -> Bool {
        evaluate(speechActive: speechActive) != .none
    }
}

/// Thread-safe singleton & injectable guard bridging macOS `DistributedNotificationCenter`
/// screen-lock notifications and `.hidSystemState` physical keystroke timing into audio taps.
final class AudioInputGuard: @unchecked Sendable {
    static let shared = AudioInputGuard()

    static let screenLockedNotification = Notification.Name("com.apple.screenIsLocked")
    static let screenUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var isScreenLocked = false
        var hasReceivedLockNotification = false
        var isMonitoring = false
        var observers = [NSObjectProtocol]()
        var lastSyntheticKeystrokeAt: Date?
        var lastSyntheticKeystrokeUptimeNs: UInt64 = 0
    }

    private let state = State()
    private let usesCustomPolicy: Bool
    private let effectivePolicy: AudioInputGuardPolicy

    init(typingHoldoffSeconds: TimeInterval = AudioInputGuardPolicy.defaultTypingHoldoffSeconds) {
        let box = state
        let holdoff = max(0, typingHoldoffSeconds)
        self.usesCustomPolicy = false
        self.effectivePolicy = AudioInputGuardPolicy(
            typingHoldoffSeconds: holdoff,
            isScreenLocked: {
                box.lock.withLock { box.isScreenLocked }
            },
            secondsSinceLastPhysicalKeyDown: {
                CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
            },
            secondsSinceLastSyntheticKeystroke: {
                let lastNs = box.lock.withLock { box.lastSyntheticKeystrokeUptimeNs }
                guard lastNs > 0 else { return nil }
                let nowNs = DispatchTime.now().uptimeNanoseconds
                guard nowNs >= lastNs else { return 0 }
                return Double(nowNs - lastNs) / 1_000_000_000.0
            }
        )
    }

    init(policy: AudioInputGuardPolicy) {
        self.usesCustomPolicy = true
        self.effectivePolicy = policy
    }

    deinit {
        let tokens = state.lock.withLock { () -> [NSObjectProtocol] in
            let current = state.observers
            state.observers.removeAll()
            state.isMonitoring = false
            return current
        }
        if !tokens.isEmpty {
            let center = DistributedNotificationCenter.default()
            for token in tokens {
                center.removeObserver(token)
            }
        }
    }

    var isScreenLocked: Bool {
        if !usesCustomPolicy {
            startMonitoring()
        }
        return state.lock.withLock { state.isScreenLocked }
    }

    var lastSyntheticKeystrokeAt: Date? {
        state.lock.withLock { state.lastSyntheticKeystrokeAt }
    }

    func recordSyntheticKeystroke(
        at now: Date = Date(),
        uptimeNs: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) {
        state.lock.withLock {
            state.lastSyntheticKeystrokeAt = now
            state.lastSyntheticKeystrokeUptimeNs = uptimeNs
        }
    }

    /// Lazily subscribes once to macOS `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`
    /// distributed notifications first, then seeds initial lock state from `CGSessionCopyCurrentDictionary()`
    /// only if no lock/unlock notification arrived during registration.
    func startMonitoring() {
        guard !usesCustomPolicy else { return }
        let alreadyMonitoring = state.lock.withLock { () -> Bool in
            if state.isMonitoring { return true }
            state.isMonitoring = true
            return false
        }
        if alreadyMonitoring { return }

        let center = DistributedNotificationCenter.default()
        let box = state
        let lockedToken = center.addObserver(
            forName: Self.screenLockedNotification,
            object: nil,
            queue: nil
        ) { _ in
            box.lock.withLock {
                box.hasReceivedLockNotification = true
                box.isScreenLocked = true
            }
        }
        let unlockedToken = center.addObserver(
            forName: Self.screenUnlockedNotification,
            object: nil,
            queue: nil
        ) { _ in
            box.lock.withLock {
                box.hasReceivedLockNotification = true
                box.isScreenLocked = false
            }
        }
        state.lock.withLock {
            state.observers = [lockedToken, unlockedToken]
        }

        let initialLocked: Bool = {
            guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any],
                  let flag = dict["CGSSessionScreenIsLocked"] as? NSNumber else {
                return false
            }
            return flag.boolValue
        }()

        state.lock.withLock {
            if !state.hasReceivedLockNotification {
                state.isScreenLocked = initialLocked
            }
        }
    }

    func evaluate(speechActive: Bool) -> AudioInputGuardPolicy.SuppressionReason {
        if !usesCustomPolicy {
            startMonitoring()
        }
        return effectivePolicy.evaluate(speechActive: speechActive)
    }

    func shouldSuppress(speechActive: Bool) -> Bool {
        effectivePolicy.shouldSuppress(speechActive: speechActive)
    }
}
