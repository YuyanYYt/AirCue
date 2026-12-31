import AppKit
import Carbon
import CoreGraphics
import Foundation

// MARK: - Local Acoustic PCM Voice-Onset Tracker

/// Zero-RTT local PCM RMS voice-onset tracker (±30–50ms precision).
/// Captures monotonic `DispatchTime.now().uptimeNanoseconds` at exact speech start directly on the
/// microphone capture callback, requiring `minConsecutiveOnsetFrames` (~42ms) to reject single-buffer
/// clicks/coughs while preserving the FIRST candidate frame's exact timestamp.
struct LocalPCMOnsetTracker: Sendable {
    static let defaultOnsetRMSThreshold: Double = 0.012
    static let defaultSilenceRMSThreshold: Double = 0.005
    static let defaultSilenceResetNs: UInt64 = 300_000_000 // 300ms (aligned with server_vad 240ms)
    static let defaultMinConsecutiveOnsetFrames: Int = 2

    let onsetRMSThreshold: Double
    let silenceRMSThreshold: Double
    let silenceResetNs: UInt64
    let minConsecutiveOnsetFrames: Int

    private(set) var isSpeaking: Bool = false
    private(set) var lastOnsetTicks: UInt64? = nil
    private var silenceStartTicks: UInt64? = nil
    private var pendingOnsetFrames: Int = 0
    private var pendingFirstOnsetTicks: UInt64? = nil

    var isActiveOrPending: Bool { isSpeaking || pendingOnsetFrames > 0 }

    init(
        onsetRMSThreshold: Double = defaultOnsetRMSThreshold,
        silenceRMSThreshold: Double = defaultSilenceRMSThreshold,
        silenceResetNs: UInt64 = defaultSilenceResetNs,
        minConsecutiveOnsetFrames: Int = defaultMinConsecutiveOnsetFrames
    ) {
        self.onsetRMSThreshold = onsetRMSThreshold
        self.silenceRMSThreshold = silenceRMSThreshold
        self.silenceResetNs = silenceResetNs
        self.minConsecutiveOnsetFrames = max(1, minConsecutiveOnsetFrames)
    }

    static func computeRMS(samples: UnsafePointer<Float>, count: Int, stride step: Int = 4) -> Double {
        guard count > 0 else { return 0 }
        let s = max(1, step)
        var sum: Double = 0
        var sampled = 0
        var i = 0
        while i < count {
            let v = Double(samples[i])
            if v.isFinite {
                sum += v * v
                sampled += 1
            }
            i += s
        }
        guard sampled > 0 else { return 0 }
        return sqrt(sum / Double(sampled))
    }

    /// Processes one audio buffer's linear RMS amplitude (`[0, 1]`) at `uptimeNs`.
    /// Returns the first candidate buffer's exact onset timestamp once `minConsecutiveOnsetFrames`
    /// consecutive buffers exceed `onsetRMSThreshold`.
    mutating func process(rms: Double, uptimeNs: UInt64) -> UInt64? {
        guard rms.isFinite, rms >= 0 else { return nil }
        if !isSpeaking {
            if rms >= onsetRMSThreshold {
                if pendingOnsetFrames == 0 {
                    pendingFirstOnsetTicks = uptimeNs
                }
                pendingOnsetFrames += 1
                if pendingOnsetFrames >= minConsecutiveOnsetFrames {
                    let onset = pendingFirstOnsetTicks ?? uptimeNs
                    isSpeaking = true
                    silenceStartTicks = nil
                    pendingOnsetFrames = 0
                    pendingFirstOnsetTicks = nil
                    lastOnsetTicks = onset
                    return onset
                }
            } else {
                pendingOnsetFrames = 0
                pendingFirstOnsetTicks = nil
            }
            return nil
        }

        if rms < silenceRMSThreshold {
            if let silenceStart = silenceStartTicks {
                if uptimeNs >= silenceStart && (uptimeNs - silenceStart) >= silenceResetNs {
                    isSpeaking = false
                    silenceStartTicks = nil
                }
            } else {
                silenceStartTicks = uptimeNs
            }
        } else {
            silenceStartTicks = nil
        }
        return nil
    }

    mutating func reset(clearLastOnset: Bool = false) {
        isSpeaking = false
        silenceStartTicks = nil
        pendingOnsetFrames = 0
        pendingFirstOnsetTicks = nil
        if clearLastOnset {
            lastOnsetTicks = nil
        }
    }
}

// MARK: - Pending Voice Temporal Window

/// Captures the exact acoustic onset and active surface of a spoken utterance so visual grounding can
/// attach deduplicated historical scenes around `onsetTicks` across `.wait` turns until a real
/// interactive action executes or the window expires.
struct PendingVoiceWindow: Equatable, Sendable {
    static let defaultTTLNs: UInt64 = 22_000_000_000 // 22s

    let onsetTicks: UInt64
    let endTicks: UInt64
    let utterance: String
    let createdTicks: UInt64
    let pid: pid_t
    let windowID: CGWindowID
    let bundle: String

    func isExpired(nowTicks: UInt64, ttlNs: UInt64 = Self.defaultTTLNs) -> Bool {
        nowTicks >= createdTicks && (nowTicks - createdTicks) > ttlNs
    }
}

// MARK: - Scene-Change Deduplicated Voice-Onset Keyframe Timeline

/// Pure-RAM, privacy-hardened visual scene timeline aligned with local acoustic voice onset.
///
/// Key properties:
/// 1. **Scene-change deduplication**: compares incoming luma against a frozen `referenceLuma` (set on
///    frame 1 and refreshed on settled frame 2) so gradual crossfades cannot silently drift past the
///    `6.5%` threshold, while static screens pay zero JPEG encoding cost (`maxScenes = 28`).
/// 2. **Zero overhead on normal static tasks**: `buildWindow(...)` returns `nil` whenever no distinct
///    past scene exists on the same `(pid, windowID)` surface, adding 0 extra images and 0 extra tokens.
/// 3. **Exact acoustic onset alignment**: supports both past-scene onset (`[-2, -1, ★0, +1, +2]`) and
///    live-frame reaction onset (`[-2, -1]` with live frame as `★0`), strictly bounded to the current
///    episode and same `(pid, windowID)`.
/// 4. **Privacy guards**: always enforces screen lock and blocked/own apps (`AppTarget.blocked`),
///    and when `TurboPrivacyPolicy.isPrivacyEnforced` is active also blocks/purges on live secure
///    event input (`TurboPrivacyPolicy.isLiveSecureInputBlocked()`), `ax.secure`, `limitedSharing`,
///    and credential vault bundles; purges RAM immediately on screen lock or session teardown,
///    and rejects cancelled/stale writes.
final class VoiceOnsetSceneTimeline: @unchecked Sendable {
    struct SceneSlice: Sendable {
        let id: UInt64
        let pid: pid_t
        let windowID: CGWindowID
        let bundle: String
        let tStartTicks: UInt64
        var tEndTicks: UInt64
        var referenceLuma: [UInt8]
        var lastLuma: [UInt8]
        var jpegData: Data
        var frameCount: Int
    }

    struct TemporalWindow: Sendable {
        let promptHeader: String
        let labels: [String]
        let images: [Data]
        /// Index within `images` corresponding to offset `0` (exact voice onset),
        /// or `-1` when voice onset occurred on the live `currentFrame` (all attached images have negative offsets).
        let anchorIndex: Int
        let sceneOffsets: [Int]
        let matchedSceneCount: Int
    }

    static let defaultMaxScenes = 28
    static let defaultSceneChangeThreshold: Double = 0.065
    static let defaultCompactMaxEdge: CGFloat = 640
    static let defaultCompactQuality: Double = 0.55
    static let defaultLookbackNs: UInt64 = 10_000_000_000        // 10s before onset
    static let defaultPostActionGraceNs: UInt64 = 400_000_000    // 0.4s transient flash grace after action
    static let defaultOnsetToleranceNs: UInt64 = 80_000_000      // ±80ms direct match
    static let defaultFallbackToleranceNs: UInt64 = 120_000_000  // +120ms nearest-prior fallback

    let maxScenes: Int
    let sceneChangeThreshold: Double
    let compactMaxEdge: CGFloat
    let compactQuality: Double
    let lookbackNs: UInt64
    let postActionGraceNs: UInt64

    private let isScreenLocked: @Sendable () -> Bool
    private let isSecureInput: @Sendable () -> Bool
    private let lock = NSLock()
    private let encodeQueue = DispatchQueue(label: "com.aircue.voice-onset-timeline", qos: .utility)
    private var scenes: [SceneSlice] = []
    private var nextID: UInt64 = 1
    private var generation: UInt64 = 0
    private var _lastSceneChangeTicks: UInt64? = nil
    private var _lastVoiceActivityTicks: UInt64? = nil

    init(
        maxScenes: Int = defaultMaxScenes,
        sceneChangeThreshold: Double = defaultSceneChangeThreshold,
        compactMaxEdge: CGFloat = defaultCompactMaxEdge,
        compactQuality: Double = defaultCompactQuality,
        lookbackNs: UInt64 = defaultLookbackNs,
        postActionGraceNs: UInt64 = defaultPostActionGraceNs,
        isScreenLocked: @escaping @Sendable () -> Bool = { AudioInputGuard.shared.isScreenLocked },
        isSecureInput: @escaping @Sendable () -> Bool = { TurboPrivacyPolicy.isLiveSecureInputBlocked() }
    ) {
        self.maxScenes = max(4, maxScenes)
        self.sceneChangeThreshold = max(0.01, sceneChangeThreshold)
        self.compactMaxEdge = max(128, compactMaxEdge)
        self.compactQuality = max(0.25, min(0.85, compactQuality))
        self.lookbackNs = lookbackNs
        self.postActionGraceNs = postActionGraceNs
        self.isScreenLocked = isScreenLocked
        self.isSecureInput = isSecureInput
    }

    var count: Int { lock.withLock { scenes.count } }
    var currentGeneration: UInt64 { lock.withLock { generation } }
    var lastSceneChangeTicks: UInt64 { lock.withLock { _lastSceneChangeTicks ?? 0 } }
    var lastVoiceActivityTicks: UInt64 { lock.withLock { _lastVoiceActivityTicks ?? 0 } }
    var allScenes: [SceneSlice] { lock.withLock { scenes } }
    var estimatedMemoryBytes: Int {
        lock.withLock {
            scenes.reduce(0) { $0 + $1.jpegData.count + $1.referenceLuma.count + $1.lastLuma.count }
        }
    }

    func noteVoiceActivity(ticks: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.withLock {
            if let prev = _lastVoiceActivityTicks {
                _lastVoiceActivityTicks = max(prev, ticks)
            } else {
                _lastVoiceActivityTicks = ticks
            }
        }
    }

    /// Progressive adaptive sampling interval:
    /// - 110ms (~9 FPS) during dynamic changes (<4s) or recent voice activity (<5s)
    /// - 280ms (~3.5 FPS) during moderate quiet (<15s)
    /// - 650ms (~1.5 FPS) on prolonged idle static desktops (>=15s)
    func recommendedSampleIntervalMs(nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds) -> Int {
        let (lastChange, lastVoice) = lock.withLock { (_lastSceneChangeTicks, _lastVoiceActivityTicks) }
        let changeAge = lastChange.flatMap { nowTicks >= $0 ? nowTicks - $0 : nil }
        let voiceAge = lastVoice.flatMap { nowTicks >= $0 ? nowTicks - $0 : nil }
        if (changeAge != nil && changeAge! < 4_000_000_000) ||
           (voiceAge != nil && voiceAge! < 5_000_000_000) {
            return 110
        }
        if (changeAge != nil && changeAge! < 15_000_000_000) ||
           (voiceAge != nil && voiceAge! < 15_000_000_000) {
            return 280
        }
        return 650
    }

    /// Resolves the `(pid, windowID, bundle)` active at `ticks` from archived scenes when available.
    func surfaceAt(ticks: UInt64) -> (pid: pid_t, windowID: CGWindowID, bundle: String)? {
        let snapshot = lock.withLock { scenes }
        guard !snapshot.isEmpty else { return nil }
        let tol = Self.defaultOnsetToleranceNs
        for s in snapshot.reversed() {
            let startOK = s.tStartTicks <= Self.saturatingAdd(ticks, tol)
            let endOK = ticks <= Self.saturatingAdd(s.tEndTicks, tol)
            if startOK && endOK && s.pid > 0 && s.windowID != 0 && !s.bundle.isEmpty {
                return (s.pid, s.windowID, s.bundle)
            }
        }
        if let prior = snapshot.last(where: { $0.tStartTicks <= Self.saturatingAdd(ticks, Self.defaultFallbackToleranceNs) && $0.pid > 0 && $0.windowID != 0 && !$0.bundle.isEmpty }) {
            return (prior.pid, prior.windowID, prior.bundle)
        }
        return nil
    }

    func reset() {
        lock.withLock {
            scenes.removeAll()
            generation &+= 1
            _lastSceneChangeTicks = nil
            _lastVoiceActivityTicks = nil
        }
    }

    private func isBlockedTarget(bundle: String, isSecure: Bool, limitedSharing: Bool) -> (blocked: Bool, purgeAll: Bool) {
        if isScreenLocked() {
            return (true, true)
        }
        if TurboPrivacyPolicy.isPrivacyEnforced && EpisodicFrameArchive.isProtectedVaultBundle(bundle) {
            return (true, true)
        }
        if bundle.trimmed.isEmpty || AppTarget.blocked(bundle) {
            return (true, false)
        }
        if TurboPrivacyPolicy.isPrivacyEnforced && (isSecure || limitedSharing || isSecureInput()) {
            return (true, false)
        }
        return (false, false)
    }

    private enum SamplePlan {
        case extendOnly
        case rejectStale
        case encodeNew(generation: UInt64)
        case encodeRefreshSecondFrame(generation: UInt64, sliceID: UInt64)
    }

    /// Evaluates a live `CGImage` sample, encoding a compact JPEG strictly OUTSIDE the lock and ONLY
    /// on scene transitions or the 2nd settled frame of a new scene.
    /// Returns `true` if a new scene transition was recorded.
    @discardableResult
    func recordSample(
        pid: pid_t,
        windowID: CGWindowID,
        bundle: String,
        luma: [UInt8],
        image: CGImage,
        ticks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        isSecure: Bool = false,
        limitedSharing: Bool = false,
        expectedGeneration: UInt64? = nil,
        isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> Bool {
        guard !isCancelled() else { return false }
        let gate = isBlockedTarget(bundle: bundle, isSecure: isSecure, limitedSharing: limitedSharing)
        if gate.blocked {
            if gate.purgeAll { reset() }
            return false
        }
        guard pid > 0, windowID != 0, !luma.isEmpty else { return false }

        let plan: SamplePlan = lock.withLock {
            if let expectedGeneration, generation != expectedGeneration {
                return .rejectStale
            }
            if isCancelled() { return .rejectStale }
            guard let last = scenes.last else {
                return .encodeNew(generation: generation)
            }
            let sameSurface = Self.sameSurface(
                pidA: last.pid, winA: last.windowID, bundleA: last.bundle,
                pidB: pid, winB: windowID, bundleB: bundle
            )
            if sameSurface && ticks < last.tStartTicks {
                return .rejectStale
            }
            let delta = sameSurface ? Core.change(last.referenceLuma, luma) : 1.0
            if !sameSurface || delta >= sceneChangeThreshold {
                return .encodeNew(generation: generation)
            }
            if last.frameCount == 1 {
                return .encodeRefreshSecondFrame(generation: generation, sliceID: last.id)
            }
            scenes[scenes.count - 1].tEndTicks = max(last.tEndTicks, ticks)
            scenes[scenes.count - 1].lastLuma = luma
            scenes[scenes.count - 1].frameCount += 1
            return .extendOnly
        }

        switch plan {
        case .extendOnly, .rejectStale:
            return false
        case .encodeNew(let expectedGen):
            guard !isCancelled() else { return false }
            guard let jpeg = EpisodicFrameArchive.compactJPEG(
                from: image,
                maxEdge: compactMaxEdge,
                quality: compactQuality
            ) else { return false }
            return commitPreEncodedLocked(
                pid: pid,
                windowID: windowID,
                bundle: bundle,
                luma: luma,
                jpegData: jpeg,
                ticks: ticks,
                isSecure: isSecure,
                limitedSharing: limitedSharing,
                expectedGeneration: expectedGen,
                isCancelled: isCancelled
            )
        case .encodeRefreshSecondFrame(let expectedGen, let sliceID):
            guard !isCancelled() else { return false }
            guard let jpeg = EpisodicFrameArchive.compactJPEG(
                from: image,
                maxEdge: compactMaxEdge,
                quality: compactQuality
            ) else { return false }
            let postGate = isBlockedTarget(bundle: bundle, isSecure: isSecure, limitedSharing: limitedSharing)
            if postGate.blocked {
                if postGate.purgeAll { reset() }
                return false
            }
            return lock.withLock {
                guard !isCancelled(),
                      generation == expectedGen,
                      !isScreenLocked(),
                      (!TurboPrivacyPolicy.isPrivacyEnforced || !isSecureInput()),
                      let idx = scenes.indices.last,
                      scenes[idx].id == sliceID,
                      scenes[idx].frameCount == 1,
                      ticks >= scenes[idx].tStartTicks else { return false }
                scenes[idx].tEndTicks = max(scenes[idx].tEndTicks, ticks)
                scenes[idx].referenceLuma = luma
                scenes[idx].lastLuma = luma
                scenes[idx].jpegData = jpeg
                scenes[idx].frameCount = 2
                return false
            }
        }
    }

    /// Pre-encoded ingestion path used by deterministic unit tests and pre-compressed frames.
    /// Returns `true` if a new scene transition was recorded.
    @discardableResult
    func recordPreEncodedSample(
        pid: pid_t,
        windowID: CGWindowID,
        bundle: String,
        luma: [UInt8],
        jpegData: Data,
        ticks: UInt64,
        isSecure: Bool = false,
        limitedSharing: Bool = false,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        let gate = isBlockedTarget(bundle: bundle, isSecure: isSecure, limitedSharing: limitedSharing)
        if gate.blocked {
            if gate.purgeAll { reset() }
            return false
        }
        guard pid > 0, windowID != 0, !luma.isEmpty, !jpegData.isEmpty else { return false }
        return commitPreEncodedLocked(
            pid: pid,
            windowID: windowID,
            bundle: bundle,
            luma: luma,
            jpegData: jpegData,
            ticks: ticks,
            isSecure: isSecure,
            limitedSharing: limitedSharing,
            expectedGeneration: expectedGeneration,
            isCancelled: { false }
        )
    }

    @discardableResult
    func record(
        observation: Observation,
        ticks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        guard !observation.isIsolatedUnderlay else { return false }
        return recordSample(
            pid: observation.pid,
            windowID: observation.windowID,
            bundle: observation.bundle,
            luma: observation.picture.sample,
            image: observation.picture.image,
            ticks: ticks,
            isSecure: observation.ax.secure,
            limitedSharing: observation.limitedSharing,
            expectedGeneration: expectedGeneration
        )
    }

    /// Offloads `Observation` encoding onto a serial `.utility` queue so `@MainActor` `observe()`
    /// never blocks UI updates or Escape hotkeys on CoreGraphics JPEG compression.
    func recordAsync(
        observation: Observation,
        ticks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        expectedGeneration: UInt64? = nil
    ) {
        let gate = isBlockedTarget(
            bundle: observation.bundle,
            isSecure: observation.ax.secure,
            limitedSharing: observation.limitedSharing
        )
        if gate.blocked {
            if gate.purgeAll { reset() }
            return
        }
        guard !observation.isIsolatedUnderlay,
              observation.pid > 0,
              observation.windowID != 0 else {
            return
        }
        let gen = expectedGeneration ?? currentGeneration
        let pid = observation.pid
        let winID = observation.windowID
        let bundle = observation.bundle
        let luma = observation.picture.sample
        let cg = observation.picture.image
        encodeQueue.async { [weak self] in
            guard let self else { return }
            _ = self.recordSample(
                pid: pid,
                windowID: winID,
                bundle: bundle,
                luma: luma,
                image: cg,
                ticks: ticks,
                isSecure: false,
                limitedSharing: false,
                expectedGeneration: gen
            )
        }
    }

    private func commitPreEncodedLocked(
        pid: pid_t,
        windowID: CGWindowID,
        bundle: String,
        luma: [UInt8],
        jpegData: Data,
        ticks: UInt64,
        isSecure: Bool,
        limitedSharing: Bool,
        expectedGeneration: UInt64?,
        isCancelled: @Sendable () -> Bool
    ) -> Bool {
        let preCheck = isBlockedTarget(bundle: bundle, isSecure: isSecure, limitedSharing: limitedSharing)
        if preCheck.blocked {
            if preCheck.purgeAll { reset() }
            return false
        }
        var shouldPurge = false
        let committed: Bool = lock.withLock {
            if isScreenLocked() || (TurboPrivacyPolicy.isPrivacyEnforced && EpisodicFrameArchive.isProtectedVaultBundle(bundle)) {
                shouldPurge = true
                return false
            }
            if isCancelled() || AppTarget.blocked(bundle)
                || (TurboPrivacyPolicy.isPrivacyEnforced && (isSecure || limitedSharing || isSecureInput())) {
                return false
            }
            if let expectedGeneration, generation != expectedGeneration {
                return false
            }
            if let last = scenes.last {
                let sameSurface = Self.sameSurface(
                    pidA: last.pid, winA: last.windowID, bundleA: last.bundle,
                    pidB: pid, winB: windowID, bundleB: bundle
                )
                if sameSurface && ticks < last.tStartTicks {
                    return false
                }
                let delta = sameSurface ? Core.change(last.referenceLuma, luma) : 1.0
                if sameSurface && delta < sceneChangeThreshold {
                    scenes[scenes.count - 1].tEndTicks = max(last.tEndTicks, ticks)
                    scenes[scenes.count - 1].lastLuma = luma
                    scenes[scenes.count - 1].frameCount += 1
                    if scenes[scenes.count - 1].frameCount == 2 {
                        // Refresh with crisp settled frame ~110ms after transition.
                        scenes[scenes.count - 1].jpegData = jpegData
                        scenes[scenes.count - 1].referenceLuma = luma
                    }
                    return false
                }
                if sameSurface {
                    scenes[scenes.count - 1].tEndTicks = max(last.tEndTicks, ticks)
                }
            }
            let slice = SceneSlice(
                id: nextID,
                pid: pid,
                windowID: windowID,
                bundle: bundle.trimmed.redacted,
                tStartTicks: ticks,
                tEndTicks: ticks,
                referenceLuma: luma,
                lastLuma: luma,
                jpegData: jpegData,
                frameCount: 1
            )
            nextID &+= 1
            scenes.append(slice)
            if scenes.count > maxScenes {
                scenes.removeFirst(scenes.count - maxScenes)
            }
            _lastSceneChangeTicks = ticks
            return true
        }
        if shouldPurge { reset() }
        return committed
    }

    /// Builds an ephemeral temporal keyframe window (`[-2, -1, ★0, +1, +2]`) centered on
    /// `pending.onsetTicks` for `currentFrame`.
    /// Returns `nil` on static screens, protected contexts, expired windows, or app/window switches
    /// so normal static tasks incur zero extra images, tokens, or latency.
    func buildWindow(
        for pending: PendingVoiceWindow,
        currentFrame: Observation,
        lastNonWaitActionTicks: UInt64?,
        nowTicks: UInt64 = DispatchTime.now().uptimeNanoseconds,
        maxRadius: Int = 2
    ) -> TemporalWindow? {
        let gate = isBlockedTarget(
            bundle: currentFrame.bundle,
            isSecure: currentFrame.ax.secure,
            limitedSharing: currentFrame.limitedSharing
        )
        if gate.blocked {
            if gate.purgeAll { reset() }
            return nil
        }
        guard !pending.isExpired(nowTicks: nowTicks) else { return nil }
        guard !currentFrame.isIsolatedUnderlay else { return nil }
        guard pending.pid > 0, pending.windowID != 0, !pending.bundle.isEmpty else { return nil }
        guard currentFrame.pid > 0, currentFrame.windowID != 0, !currentFrame.bundle.isEmpty else { return nil }
        guard pending.pid == currentFrame.pid,
              pending.windowID == currentFrame.windowID,
              pending.bundle == currentFrame.bundle else { return nil }

        let snapshot = lock.withLock { scenes }
        guard !snapshot.isEmpty else { return nil }

        var surfaceScenes = snapshot.filter { slice in
            Self.matchesObservationSurface(slice: slice, frame: currentFrame)
        }
        guard !surfaceScenes.isEmpty else { return nil }

        // Exclude trailing scene ONLY when it visually duplicates the live `currentFrame`.
        // On a static single-scene screen, this empties `surfaceScenes` -> returns `nil` (0 overhead).
        // Remember `droppedTail` so if voice onset occurred ON `currentFrame` itself, past scenes
        // are accurately labeled `-1`, `-2` relative to live `★0` rather than shifted by +1.
        var droppedTail: SceneSlice? = nil
        if let tail = surfaceScenes.last,
           !currentFrame.picture.sample.isEmpty,
           Core.change(tail.referenceLuma, currentFrame.picture.sample) < sceneChangeThreshold {
            droppedTail = surfaceScenes.removeLast()
        }
        guard !surfaceScenes.isEmpty else { return nil }

        let lookbackFloor = pending.onsetTicks > lookbackNs ? (pending.onsetTicks - lookbackNs) : 0
        let postActionGraceEnd = lastNonWaitActionTicks.map { Self.saturatingAdd($0, postActionGraceNs) }

        let pastScenes = surfaceScenes.filter { slice in
            guard slice.tEndTicks >= lookbackFloor else { return false }
            if let actionTicks = lastNonWaitActionTicks, let graceEnd = postActionGraceEnd {
                // Exclude scenes that began at/before the prior interactive action OR transient
                // <400ms transition flashes that already ended within the grace window, while
                // preserving genuine post-action scenes rendered in 50–300ms that stay on screen.
                if slice.tStartTicks <= actionTicks || slice.tEndTicks <= graceEnd {
                    return false
                }
            }
            return true
        }
        guard !pastScenes.isEmpty else { return nil }

        let onset = pending.onsetTicks
        let anchorIdx: Int
        let onsetOnLiveFrame: Bool

        if let tail = droppedTail, onset >= tail.tStartTicks {
            // User began speaking after the current live screen appeared -> live frame is ★0,
            // so the most recent past scene is strictly Offset -1 ("上一画面").
            anchorIdx = pastScenes.count
            onsetOnLiveFrame = true
        } else {
            onsetOnLiveFrame = false
            // Pass 1: Exact half-open containment `[tStart, tEnd)` (closed on final past slice)
            var found = -1
            for i in pastScenes.indices {
                let s = pastScenes[i]
                let upperOK = (i == pastScenes.count - 1) ? (onset <= s.tEndTicks) : (onset < s.tEndTicks)
                if s.tStartTicks <= onset && upperOK {
                    found = i
                    break
                }
            }
            // Pass 2: Tolerance match (±80ms) picking minimum distance (ties break toward later slice)
            if found < 0 {
                let tol = Self.defaultOnsetToleranceNs
                var bestDist: UInt64 = .max
                for i in pastScenes.indices {
                    let s = pastScenes[i]
                    let dist: UInt64
                    if onset < s.tStartTicks {
                        dist = s.tStartTicks - onset
                    } else if onset > s.tEndTicks {
                        dist = onset - s.tEndTicks
                    } else {
                        dist = 0
                    }
                    if dist <= tol && dist <= bestDist {
                        bestDist = dist
                        found = i
                    }
                }
            }
            // Pass 3: Nearest-prior fallback (`tStart <= onset + 120ms`)
            if found < 0 {
                let onsetPlusFallback = Self.saturatingAdd(onset, Self.defaultFallbackToleranceNs)
                for i in pastScenes.indices.reversed() {
                    if pastScenes[i].tStartTicks <= onsetPlusFallback {
                        found = i
                        break
                    }
                }
            }
            guard found >= 0 else { return nil }
            anchorIdx = found
        }

        let radius = max(0, min(3, maxRadius))
        let lo = max(0, anchorIdx - radius)
        let hi = min(pastScenes.count - 1, anchorIdx + radius)
        guard lo <= hi else { return nil }

        var labels: [String] = []
        var images: [Data] = []
        var offsets: [Int] = []
        labels.reserveCapacity(hi - lo + 1)
        images.reserveCapacity(hi - lo + 1)
        offsets.reserveCapacity(hi - lo + 1)

        for i in lo...hi {
            let sc = pastScenes[i]
            let rel = i - anchorIdx
            let relRange = Self.formatRelativeSpan(startTicks: sc.tStartTicks, endTicks: sc.tEndTicks, onsetTicks: onset)
            let label: String
            switch rel {
            case 0:
                label = "【时间轴回溯 · ★ 偏移 0（用户开口瞬间，\(relRange)）】"
            case -1:
                label = "【时间轴回溯 · 偏移 -1（上一画面，\(relRange)）】"
            case 1:
                label = "【时间轴回溯 · 偏移 +1（下一画面，\(relRange)）】"
            default:
                let signed = rel > 0 ? "+\(rel)" : "\(rel)"
                label = "【时间轴回溯 · 偏移 \(signed)（\(relRange)）】"
            }
            labels.append(label)
            images.append(sc.jpegData)
            offsets.append(rel)
        }

        let safeUtterance = String(pending.utterance.redacted.compact.prefix(160))
        var legendParts = offsets.map { rel -> String in
            switch rel {
            case 0: return "★0=开口瞬间"
            case -1: return "-1=上一画面"
            case 1: return "+1=下一画面"
            default: return rel > 0 ? "+\(rel)" : "\(rel)"
            }
        }
        if onsetOnLiveFrame {
            legendParts.append("★0=当前最新画面")
        }
        let legend = legendParts.joined(separator: " / ")
        let header = "【开口瞬间时间轴关键帧回溯】针对用户语音「\(safeUtterance)」，系统已按声学开口时刻对齐并去重附带 \(images.count) 张历史变化画面（\(legend)）。若用户提及「这个/那个/刚才那个/上一个/下一个/前面第二个」等时序指代，请直接对照下方时间轴图片与当前最新画面精准匹配目标。"
        return TemporalWindow(
            promptHeader: header,
            labels: labels,
            images: images,
            anchorIndex: onsetOnLiveFrame ? -1 : (anchorIdx - lo),
            sceneOffsets: offsets,
            matchedSceneCount: pastScenes.count
        )
    }

    private static func saturatingAdd(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    private static func sameSurface(
        pidA: pid_t, winA: CGWindowID, bundleA: String,
        pidB: pid_t, winB: CGWindowID, bundleB: String
    ) -> Bool {
        pidA > 0 && pidB > 0 && pidA == pidB &&
        winA != 0 && winB != 0 && winA == winB &&
        !bundleA.isEmpty && bundleA == bundleB
    }

    private static func matchesObservationSurface(slice: SceneSlice, frame: Observation) -> Bool {
        frame.pid > 0 && slice.pid > 0 && slice.pid == frame.pid &&
        frame.windowID != 0 && slice.windowID != 0 && slice.windowID == frame.windowID &&
        !frame.bundle.isEmpty && slice.bundle == frame.bundle
    }

    private static func formatRelativeSpan(startTicks: UInt64, endTicks: UInt64, onsetTicks: UInt64) -> String {
        func signedSec(_ ticks: UInt64) -> String {
            let sec: Double
            if ticks >= onsetTicks {
                sec = Double(ticks - onsetTicks) / 1_000_000_000.0
            } else {
                sec = -Double(onsetTicks - ticks) / 1_000_000_000.0
            }
            if abs(sec) < 0.05 { return "0.0s" }
            return sec > 0 ? String(format: "+%.1fs", sec) : String(format: "%.1fs", sec)
        }
        return "\(signedSec(startTicks))..\(signedSec(endTicks))"
    }
}
