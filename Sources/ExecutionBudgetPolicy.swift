import Foundation

// MARK: - ExecutionBudgetPolicy

/// Centralized budget & load-shedding policy governing all non-foreground / speculative lanes.
/// - Hard `false` for all non-foreground lanes when `isSIWC && !allowChatGPTSpeculative`.
/// - Hard `false` for `allowTailHedge` when `isLocal || thinkingOn`.
/// - Progressive shedding ladder under `429`/`503`/`529` backpressure (`ShedLevel`).
struct ExecutionBudgetPolicy: Equatable, Sendable {
    enum ShedLevel: Int, Comparable, Sendable {
        case normal = 0
        case shedL0L2 = 1
        case shedR2Race = 2
        case shedHedge = 3
        case shedAllBackground = 4

        static func < (lhs: ShedLevel, rhs: ShedLevel) -> Bool {
            lhs.rawValue < rhs.rawValue
        }

        var next: ShedLevel {
            ShedLevel(rawValue: min(rawValue + 1, ShedLevel.shedAllBackground.rawValue)) ?? .shedAllBackground
        }
    }

    let isSIWC: Bool
    let isLocal: Bool
    let allowChatGPTSpeculative: Bool
    let rateLimitLevel: ShedLevel

    init(
        isSIWC: Bool = false,
        isLocal: Bool = false,
        allowChatGPTSpeculative: Bool = false,
        rateLimitLevel: ShedLevel = .normal
    ) {
        self.isSIWC = isSIWC
        self.isLocal = isLocal
        self.allowChatGPTSpeculative = allowChatGPTSpeculative
        self.rateLimitLevel = rateLimitLevel
    }

    private var siwcBackgroundBlocked: Bool {
        isSIWC && !allowChatGPTSpeculative
    }

    var allowHTTPWarm: Bool {
        !siwcBackgroundBlocked && rateLimitLevel < .shedAllBackground
    }

    var allowL0KVWarm: Bool {
        !siwcBackgroundBlocked && rateLimitLevel < .shedL0L2
    }

    var allowL2Speculative: Bool {
        !siwcBackgroundBlocked && rateLimitLevel < .shedL0L2
    }

    var allowR2DualGrounding: Bool {
        !siwcBackgroundBlocked && rateLimitLevel < .shedR2Race
    }

    func allowTailHedge(imageCount: Int = 1, thinkingOn: Bool = false) -> Bool {
        guard !siwcBackgroundBlocked, !isLocal, !thinkingOn, imageCount >= 0 else {
            return false
        }
        return rateLimitLevel < .shedHedge
    }

    var allowContinuousAdvisory: Bool {
        !siwcBackgroundBlocked && rateLimitLevel < .shedAllBackground
    }
}

// MARK: - EndpointTelemetryGovernor

/// Thread-safe per-endpoint telemetry & rate-limit shedding governor:
/// 1. 120-second progressive shedding ladder on HTTP `429`/`503`/`529` responses.
/// 2. Rolling 32-sample TTFT ring buffer per `(endpointKey, model, isMultiImage)` computing
///    clamped adaptive tail-hedge trigger delays.
final class EndpointTelemetryGovernor: @unchecked Sendable {
    static let shared = EndpointTelemetryGovernor()
    static let rateLimitWindowSeconds: TimeInterval = 120.0
    static let rateLimitWindowNs: UInt64 = 120_000_000_000
    static let ttftRingCapacity = 32
    private static let maxTrackedBuckets = 128

    private struct RateLimitEntry {
        var level: ExecutionBudgetPolicy.ShedLevel
        var expiresAtTicks: UInt64
    }

    private struct TTFTKey: Hashable {
        let endpointKey: String
        let model: String
        let isMultiImage: Bool
    }

    private struct TTFTRing {
        var samples: [Int] = Array(repeating: 0, count: EndpointTelemetryGovernor.ttftRingCapacity)
        var head: Int = 0
        var count: Int = 0

        mutating func append(_ ttftMs: Int) {
            let clamped = max(1, ttftMs)
            samples[head] = clamped
            head = (head + 1) % samples.count
            if count < samples.count {
                count += 1
            }
        }

        func percentile85() -> Int? {
            guard count > 0 else { return nil }
            let sorted = samples[0..<count].sorted()
            let rank = Int(ceil(Double(sorted.count) * 0.85))
            let idx = min(sorted.count - 1, max(0, rank - 1))
            return sorted[idx]
        }
    }

    private let lock = NSLock()
    private var rateLimits: [String: RateLimitEntry] = [:]
    private var ttftRings: [TTFTKey: TTFTRing] = [:]
    private var ttftKeyOrder: [TTFTKey] = []

    init() {}

    static func isSheddableHTTPStatus(_ statusCode: Int) -> Bool {
        statusCode == 429 || statusCode == 503 || statusCode == 529
    }

    /// Steps the endpoint's `ShedLevel` up toward `.shedAllBackground` for `120s`.
    /// When `statusCode` is provided, non-rate-limit status codes are ignored.
    @discardableResult
    func recordRateLimit(
        endpointKey: String,
        statusCode: Int? = nil,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> ExecutionBudgetPolicy.ShedLevel {
        let key = Self.normalizeKey(endpointKey)
        if let statusCode, !Self.isSheddableHTTPStatus(statusCode) {
            return shedLevel(for: key, nowTicks: nowTicks)
        }
        let (expiresAt, overflow) = nowTicks.addingReportingOverflow(Self.rateLimitWindowNs)
        let deadline = overflow ? UInt64.max : expiresAt

        return lock.withLock {
            rateLimits = rateLimits.filter { $0.value.expiresAtTicks > nowTicks }
            let current = rateLimits[key]?.level ?? .normal
            let next = current.next
            rateLimits[key] = RateLimitEntry(level: next, expiresAtTicks: deadline)
            return next
        }
    }

    func shedLevel(
        for endpointKey: String,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> ExecutionBudgetPolicy.ShedLevel {
        let key = Self.normalizeKey(endpointKey)
        return lock.withLock {
            guard let entry = rateLimits[key] else { return .normal }
            if nowTicks >= entry.expiresAtTicks {
                rateLimits.removeValue(forKey: key)
                return .normal
            }
            return entry.level
        }
    }

    func policy(
        for endpointKey: String,
        isSIWC: Bool,
        isLocal: Bool,
        allowChatGPTSpeculative: Bool = false,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> ExecutionBudgetPolicy {
        let level = shedLevel(for: endpointKey, nowTicks: nowTicks)
        return ExecutionBudgetPolicy(
            isSIWC: isSIWC,
            isLocal: isLocal,
            allowChatGPTSpeculative: allowChatGPTSpeculative,
            rateLimitLevel: level
        )
    }

    func recordTTFT(endpointKey: String, model: String, imageCount: Int, ttftMs: Int) {
        recordTTFT(
            endpointKey: endpointKey,
            model: model,
            isMultiImage: imageCount >= 2,
            ttftMs: ttftMs
        )
    }

    func recordTTFT(endpointKey: String, model: String, isMultiImage: Bool, ttftMs: Int) {
        guard ttftMs > 0 else { return }
        let key = TTFTKey(
            endpointKey: Self.normalizeKey(endpointKey),
            model: Self.normalizeKey(model),
            isMultiImage: isMultiImage
        )
        lock.withLock {
            if var ring = ttftRings[key] {
                ring.append(ttftMs)
                ttftRings[key] = ring
            } else {
                var ring = TTFTRing()
                ring.append(ttftMs)
                ttftRings[key] = ring
                ttftKeyOrder.append(key)
                if ttftKeyOrder.count > Self.maxTrackedBuckets {
                    let evicted = ttftKeyOrder.removeFirst()
                    ttftRings.removeValue(forKey: evicted)
                }
            }
        }
    }

    func rollingP85Ms(endpointKey: String, model: String, isMultiImage: Bool) -> Int? {
        let key = TTFTKey(
            endpointKey: Self.normalizeKey(endpointKey),
            model: Self.normalizeKey(model),
            isMultiImage: isMultiImage
        )
        return lock.withLock { ttftRings[key]?.percentile85() }
    }

    func adaptiveHedgeDelayMs(endpointKey: String, model: String, imageCount: Int) -> Int {
        adaptiveHedgeDelayMs(
            endpointKey: endpointKey,
            model: model,
            isMultiImage: imageCount >= 2
        )
    }

    func adaptiveHedgeDelayMs(endpointKey: String, model: String, isMultiImage: Bool) -> Int {
        let rollingP85 = rollingP85Ms(endpointKey: endpointKey, model: model, isMultiImage: isMultiImage)
        if SpeedProfile.current == .ultraFast {
            if isMultiImage {
                return max(1200, min(3400, rollingP85 ?? 1400))
            }
            return max(650, min(2600, rollingP85 ?? 800))
        }
        if isMultiImage {
            return max(1850, min(3400, rollingP85 ?? 2100))
        }
        return max(1100, min(2600, rollingP85 ?? 1300))
    }

    func reset(endpointKey: String? = nil) {
        lock.withLock {
            if let endpointKey {
                let key = Self.normalizeKey(endpointKey)
                rateLimits.removeValue(forKey: key)
                let matching = ttftKeyOrder.filter { $0.endpointKey == key }
                for bucket in matching {
                    ttftRings.removeValue(forKey: bucket)
                }
                ttftKeyOrder.removeAll { $0.endpointKey == key }
            } else {
                rateLimits.removeAll()
                ttftRings.removeAll()
                ttftKeyOrder.removeAll()
            }
        }
    }

    private static func normalizeKey(_ raw: String) -> String {
        raw.trimmed.lowercased()
    }
}

// MARK: - HedgeRaceCoordinator

/// Atomic first-valid-delta race coordinator for hedged streaming model requests.
/// - Buffers pre-winner metadata/header events per `laneID` without emitting them downstream.
/// - The first lane to deliver a valid non-empty content/tool delta atomically claims `winnerID`,
///   receives its buffered events for immediate ordered flush, and cancels every losing lane.
/// - Guarantees zero interleaved `.spokenDelta`, `.earlyClickPreview`, or duplicate token usage.
actor HedgeRaceCoordinator<Event: Sendable> {
    enum EmitDecision: Sendable {
        case buffered
        case won(flush: [Event])
        case forward(Event)
        case dropped
    }

    private(set) var winnerID: String?
    private var isClosed = false
    private var buffers: [String: [Event]] = [:]
    private var cancelClosures: [String: @Sendable () -> Void] = [:]
    private var failedLanes: Set<String> = []
    private let maxBufferedEventsPerLane: Int

    init(maxBufferedEventsPerLane: Int = 256) {
        self.maxBufferedEventsPerLane = max(1, maxBufferedEventsPerLane)
    }

    /// Registers a participating lane and its cancel closure.
    /// If another lane already won, the lane already failed, or the race is closed, cancels immediately.
    func registerLane(_ laneID: String, cancel: @escaping @Sendable () -> Void) {
        if isClosed || failedLanes.contains(laneID) || (winnerID != nil && winnerID != laneID) {
            cancel()
            return
        }
        cancelClosures[laneID] = cancel
        if buffers[laneID] == nil {
            buffers[laneID] = []
        }
    }

    /// Submits an event from `laneID`.
    /// Only `isValidContentOrToolDelta == true` (a real non-empty content/tool delta, NEVER
    /// a bare HTTP 200 status header) can claim victory.
    func submit(
        laneID: String,
        event: Event,
        isValidContentOrToolDelta: Bool
    ) -> EmitDecision {
        guard !isClosed, !failedLanes.contains(laneID) else { return .dropped }

        if let winner = winnerID {
            return winner == laneID ? .forward(event) : .dropped
        }

        if isValidContentOrToolDelta {
            winnerID = laneID
            var flush = buffers.removeValue(forKey: laneID) ?? []
            flush.append(event)
            buffers.removeAll()

            let losingCancels = cancelClosures.compactMap { key, fn in
                key == laneID ? nil : fn
            }
            cancelClosures = cancelClosures.filter { $0.key == laneID }
            for cancel in losingCancels {
                cancel()
            }
            return .won(flush: flush)
        }

        var laneBuffer = buffers[laneID] ?? []
        if laneBuffer.count >= maxBufferedEventsPerLane {
            laneBuffer.removeFirst()
        }
        laneBuffer.append(event)
        buffers[laneID] = laneBuffer
        return .buffered
    }

    func laneFailed(_ laneID: String) {
        failedLanes.insert(laneID)
        cancelClosures.removeValue(forKey: laneID)
        if winnerID != laneID {
            buffers.removeValue(forKey: laneID)
        }
    }

    func isWinner(_ laneID: String) -> Bool {
        winnerID == laneID
    }

    func hasWinner() -> Bool {
        winnerID != nil
    }

    func cancelLosers() {
        guard let winner = winnerID else { return }
        let losingCancels = cancelClosures.compactMap { key, fn in
            key == winner ? nil : fn
        }
        cancelClosures = cancelClosures.filter { $0.key == winner }
        buffers.removeAll()
        for cancel in losingCancels {
            cancel()
        }
    }

    func finishAndCancelAll() {
        isClosed = true
        buffers.removeAll()
        let cancels = Array(cancelClosures.values)
        cancelClosures.removeAll()
        for cancel in cancels {
            cancel()
        }
    }
}
