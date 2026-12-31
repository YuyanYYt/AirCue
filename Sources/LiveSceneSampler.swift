import AppKit
import Carbon

/// One read-only capture per event burst. The realtime track gets a thumbnail.
/// Only the executor can consume the original, once, while the same window is active.
@MainActor final class LiveSceneSampler {
    enum Reason: String { case speech, speechEnd, window, result }
    nonisolated static let hotPrefetchTTLMs = 2_000
    nonisolated static let hotPrefetchTTL: TimeInterval = 2.0
    /// True only if the active WebRTC peer accepted this frame for transmission.
    var onFrame: ((CGImage) -> Bool)?
    var onMetric: ((String, Timeline.Anchor, String) -> Void)?
    var onSamplingChanged: ((Bool) -> Void)?
    /// Zero-blocking callback invoked when background `ClickAlignment` OCR finishes on a sampled frame.
    var onOCRHarvested: ((Observation, [VisualLine]) -> Void)?
    private var activeSamples = 0

    struct Surface: Equatable {
        let pid: pid_t
        let window: CGWindowID
        let bounds: CGRect
        let display: CGRect

        func matches(_ frame: Observation) -> Bool {
            pid > 0 && window != kCGNullWindowID && !bounds.isEmpty && !display.isEmpty &&
                frame.isDesktop && frame.pid == pid && frame.windowID == window &&
                frame.effectiveWindowBounds.close(to: bounds, tolerance: 0.5) &&
                frame.bounds.close(to: display, tolerance: 0.5)
        }
    }

    /// The model may have made its choice from either the first speech frame
    /// or the last one. Require agreement at the proposed control in both.
    @MainActor struct Evidence {
        let surface: Surface
        fileprivate weak var owner: LiveSceneSampler?
        fileprivate let revision: UInt64
        fileprivate let source: Observation
        fileprivate let supplement: Observation?
        // Start local recognition while the user is speaking or the model
        // is reviewing the result. Never wait on it in the click path.
        fileprivate let scan: ClickAlignment?
        fileprivate let expires: ContinuousClock.Instant

        fileprivate var current: Bool {
            guard let owner else { return false }
            return owner.revision == revision && owner.settings != nil && .now < expires &&
                owner.currentSurface() == surface
        }

        func matches(_ frame: Observation) -> Bool {
            current && surface.matches(frame) && frame.bundle == source.bundle &&
                (!TurboPrivacyPolicy.isPrivacyEnforced || (!frame.limitedSharing && !frame.ax.secure)) &&
                frame.hasStructure && (0...0.7).contains(-frame.captured.timeIntervalSinceNow)
        }

        // A title can acquire a badge or progress text while the very same
        // window is visible. Keep pixel evidence independent of that metadata.
        func stillShowsResult(in frame: Observation) -> Bool {
            matches(frame) && LiveClickReview.stableResult(from: source, to: frame)
        }

        func supports(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil) -> Bool {
            LiveControlEvidence.supports(label, at: point, in: frame, hit: hit, lines: scan?.lines)
        }

        func controlBounds(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem?) -> CGRect? {
            LiveControlEvidence.controlBounds(label, at:point, in:frame, hit:hit, lines:scan?.lines)
        }

        func permits(_ action: Action, in frame: Observation) -> Bool {
            rejection(of:action, in:frame) == nil
        }

        func operationRejection(_ action: Action, in frame: Observation) -> String? {
            guard .now < expires else { return "evidence_expired" }
            guard (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else { return "frame_expired" }
            if TurboPrivacyPolicy.isPrivacyEnforced {
                guard !source.ax.secure, !source.limitedSharing else { return "protected_control" }
            }
            guard LiveOperation.kinds.contains(action.kind), matches(frame) else { return "window_or_frame_changed" }
            let coordinateFree: [Kind] = [.key, .text, .activate, .close]
            if action.kind != .drag && !coordinateFree.contains(action.kind) {
                guard stillShowsResult(in: frame) else {
                    return "scene_changed"
                }
            }
            if action.kind == .scroll {
                guard action.point != nil else { return "outside_window" }
            }
            if action.kind == .drag {
                guard action.point != nil, action.to != nil else { return "outside_window" }
            }
            if action.kind == .text || action.kind == .key {
                if TurboPrivacyPolicy.isPrivacyEnforced {
                    guard source.ax.focusedRole != kAXSecureTextFieldSubrole,
                          frame.ax.focusedRole != kAXSecureTextFieldSubrole else { return "protected_control" }
                    if let focusFrame = frame.ax.focusedFrame,
                       frame.ax.items.contains(where: { $0.isProtectedInput && $0.frame.intersects(focusFrame) }) {
                        return "protected_control"
                    }
                    if let srcFocus = source.ax.focusedFrame,
                       source.ax.items.contains(where: { $0.isProtectedInput && $0.frame.intersects(srcFocus) }) {
                        return "protected_control"
                    }
                }
                guard source.ax.focusedRole == frame.ax.focusedRole else { return "focus_changed" }
                switch (source.ax.focusedFrame, frame.ax.focusedFrame) {
                case (nil, nil): break
                case let (a?, b?) where a.close(to: b, tolerance: 2): break
                default: return "focus_changed"
                }
                if action.kind == .text {
                    let gateAllowed = TextInputGate.evaluate(text: action.text ?? "", in: frame, license: nil).allowed
                    let editableOrKeypad = (TextInputGate.isEditableFocus(in: frame) &&
                        (frame.ax.focusedFrame != nil || frame.ax.focusedEditableAncestor)) ||
                        TextInputGate.hasPositiveNumericKeypad(in: frame)
                    guard gateAllowed && editableOrKeypad else { return "unknown_editor" }
                }
            }
            let safeBounds = surface.bounds.insetBy(dx: -0.5, dy: -0.5)
            let safeWindow = frame.effectiveWindowBounds.insetBy(dx: -0.5, dy: -0.5)
            for unit in [action.point, action.to].compactMap({ $0 }) {
                let point = unit.global(in: frame.bounds)
                guard safeBounds.contains(point), surface.display.contains(point),
                      safeWindow.contains(point),
                      owner?.receivesPoint(surface, point) == true else { return "outside_window" }
                if frame.ax.items.contains(where: {
                    ($0.windowControl || (TurboPrivacyPolicy.isPrivacyEnforced && $0.isProtectedInput)) && $0.frame.contains(point)
                }) { return "protected_control" }
                if action.kind == .drag {
                    func dragPatchStable(_ prior: Observation) -> Bool {
                        guard surface.matches(prior), prior.bundle == frame.bundle else { return false }
                        let old = LiveClickReview.patch(in: prior, at: point, matching: frame.picture.image)
                        let new = frame.picture.patch(point, in: frame.bounds)
                        return Picture.samePatch(old, new, strict: false)
                    }
                    guard dragPatchStable(source) else { return "drag_target_changed" }
                    if let supplement, !dragPatchStable(supplement) { return "drag_target_changed" }
                }
            }
            return nil
        }

        func rejection(of action: Action, in frame: Observation) -> String? {
            guard .now < expires else { return "evidence_expired" }
            guard (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else { return "frame_expired" }
            guard matches(frame) else { return "window_or_frame_changed" }
            guard action.isVisualTap, let x = action.x, let y = action.y, x <= 1000, y <= 1000,
                  action.from == nil, action.to == nil,
                  let point = try? action.target(in: frame), surface.bounds.contains(point),
                  surface.display.contains(point), frame.effectiveWindowBounds.contains(point) else { return "outside_window" }
            guard owner?.receivesPoint(surface, point) == true else { return "window_obscured" }
            let patch = frame.picture.patch(point, in: frame.bounds)
            guard WindowFrames.hasContent(patch) else { return "blank_patch" }
            func stable(_ prior: Observation) -> Bool {
                guard surface.matches(prior), prior.bundle == frame.bundle else { return false }
                let original = LiveClickReview.patch(in:prior, at:point, matching:frame.picture.image)
                return LiveClickReview.stablePoint(original, patch)
            }
            guard stable(source) else { return "speech_patch_changed" }
            if let supplement, !stable(supplement) {
                return "speech_end_patch_changed"
            }
            return nil
        }
    }

    typealias Capture = @Sendable (pid_t, Int, Double) async throws -> Observation
    typealias FocusCheck = @Sendable (pid_t) async -> Bool
    typealias SequenceSnapshot = @Sendable () -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)
    private let capture: Capture
    private let resolve: () -> Result<Surface, SurfaceIssue>
    private let receivesPoint: (Surface, CGPoint) -> Bool
    private let focusClear: FocusCheck
    private let sequenceSnapshot: SequenceSnapshot
    enum Mode { case webrtc, prefetchOnly }
    private var mode: Mode = .webrtc
    /// When continuous WebRTC `SCStream` (`ScreenVideoCapturer.start`) is active (e.g. OpenAI Live V1 `watch`),
    /// `LiveSceneSampler` stays strictly in `.prefetchOnly` mode for Channel 2 RAM prefetch + OCR with zero `onFrame` calls.
    var continuousWebRTCStreamActive: Bool = false
    var effectiveMode: Mode { continuousWebRTCStreamActive ? .prefetchOnly : mode }
    private var directClicksEnabled = true
    var suppressSpeechCapture = false
    private var revision: UInt64 = 0
    private var evidence: Evidence?
    private var evidenceExpiry: Task<Void, Never>?
    private var settings: (limit: Int, quality: Double)?
    private var pending: (reason: Reason, surface: Surface, anchor: Timeline.Anchor, includesSpeechStart: Bool)?
    private var openingSurface: Surface?
    private var speechOpen = false
    private var deltaRetry: Surface?
    private var worker: Task<Void, Never>?
    private var nextCapture = ContinuousClock.now
    private final class WarmStamp: @unchecked Sendable {
        private let lock = NSLock()
        private var ready = false
        var isReady: Bool { lock.withLock { ready } }
        func markReady() { lock.withLock { ready = true } }
    }

    private final class ObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private var tokens: [(NotificationCenter, NSObjectProtocol)] = []

        func add(center: NotificationCenter, token: NSObjectProtocol) {
            lock.withLock { tokens.append((center, token)) }
        }

        func removeAll() {
            let current = lock.withLock { () -> [(NotificationCenter, NSObjectProtocol)] in
                let snapshot = tokens
                tokens.removeAll()
                return snapshot
            }
            for (center, token) in current {
                center.removeObserver(token)
            }
        }

        deinit {
            removeAll()
        }
    }

    private let privacyObservers = ObserverBag()
    private var previous: (surface: Surface, sample: [UInt8])?
    private var previousWarm: (surface: Surface, sample: [UInt8], width: Int, height: Int, warmedAt: ContinuousClock.Instant, state: WarmStamp)?
    private var lastFrameSubmittedAt: ContinuousClock.Instant?
    private var lastNoWindowMetricAt: ContinuousClock.Instant?
    private var consecutiveNoWindowCount: Int = 0
    private var lastFailureIssue: SurfaceIssue?
    private var cached: (surface: Surface, frame: Observation, until: ContinuousClock.Instant, windowTopologySeq: UInt64, focusSeq: UInt64)?
    private var expiry: Task<Void, Never>?

    convenience init(replyBackdrop: ReplyBackdrop? = nil, desktop: DesktopCapture? = nil) {
        let sharedDesktop = desktop ?? DesktopCapture(replyBackdrop: replyBackdrop)
        self.init(capture: { pid, limit, quality in
            try await sharedDesktop.observe(pid: pid, limit: limit, quality: quality)
        }, resolve: Self.frontSurface, focusClear: { pid in
            guard TurboPrivacyPolicy.isPrivacyEnforced else { return true }
            guard sharedDesktop.inspector.focusProtection(pid: pid) == .clear else { return false }
            // The underlying app cannot tell us if the actual focused field
            // in our own panel is secure. Check both before publishing.
            return NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid() ||
                sharedDesktop.inspector.focusProtection(pid: 0) == .clear
        }, receivesPoint: { surface, point in
            DesktopCapture.recipient(at: point) == Int(surface.window)
        })
        installPrivacyObservers()
    }

    deinit {
        privacyObservers.removeAll()
    }

    private func installPrivacyObservers() {
        let distCenter = DistributedNotificationCenter.default()
        let wsCenter = NSWorkspace.shared.notificationCenter

        let resetHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reset()
            }
        }
        privacyObservers.add(
            center: distCenter,
            token: distCenter.addObserver(forName: AudioInputGuard.screenLockedNotification, object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: distCenter,
            token: distCenter.addObserver(forName: Notification.Name("com.apple.screensaver.didstart"), object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: wsCenter,
            token: wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: wsCenter,
            token: wsCenter.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: wsCenter,
            token: wsCenter.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: wsCenter,
            token: wsCenter.addObserver(forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main, using: resetHandler)
        )
        privacyObservers.add(
            center: wsCenter,
            token: wsCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
                let shouldReset: Bool
                if TurboPrivacyPolicy.isLiveSecureInputBlocked() || AudioInputGuard.shared.isScreenLocked {
                    shouldReset = true
                } else if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          app.processIdentifier != getpid() {
                    let bundle = app.bundleIdentifier ?? ""
                    shouldReset = AppTarget.blocked(bundle)
                        || (TurboPrivacyPolicy.isPrivacyEnforced
                            && (EpisodicFrameArchive.isProtectedVaultBundle(bundle)
                                || PrivacySurfacePolicy.isProtectedSystemAuthBundle(bundle)))
                } else {
                    shouldReset = false
                }
                guard shouldReset else { return }
                MainActor.assumeIsolated {
                    self?.reset()
                }
            }
        )
    }

    convenience init(capture: @escaping Capture, foreground: @escaping () -> Surface?,
                     focusClear: @escaping FocusCheck = { _ in true },
                     receivesPoint: @escaping (Surface, CGPoint) -> Bool = { _, _ in true },
                     sequenceSnapshot: @escaping SequenceSnapshot = { LiveSurfaceMonitor.shared.sequenceSnapshot() }) {
        self.init(capture:capture, resolve:{ foreground().map(Result.success) ?? .failure(.unavailable) },
                  focusClear:focusClear, receivesPoint:receivesPoint, sequenceSnapshot:sequenceSnapshot)
    }

    private init(capture: @escaping Capture, resolve: @escaping () -> Result<Surface, SurfaceIssue>,
                 focusClear: @escaping FocusCheck, receivesPoint: @escaping (Surface, CGPoint) -> Bool,
                 sequenceSnapshot: @escaping SequenceSnapshot = { LiveSurfaceMonitor.shared.sequenceSnapshot() }) {
        self.capture = capture
        self.resolve = resolve
        self.receivesPoint = receivesPoint
        self.focusClear = focusClear
        self.sequenceSnapshot = sequenceSnapshot
    }

    func currentSurface() -> Surface? {
        guard settings != nil else { return nil }
        return try? resolve().get()
    }

    func currentSurfaceResult() -> Result<Surface, SurfaceIssue> {
        guard settings != nil else { return .failure(.unavailable) }
        return resolve()
    }

    // A cancelled read may finish after the next one starts. Never unhide
    // the overlay while any capture or handoff is still in flight.
    private func beginSampling() {
        activeSamples += 1
        if activeSamples == 1 { onSamplingChanged?(true) }
    }

    private func endSampling() {
        activeSamples -= 1
        if activeSamples == 0 { onSamplingChanged?(false) }
    }

    func start(prefs: Preferences) {
        start(prefs: prefs, allowDirectClicks: !LiveModelRouting.hasDedicatedGroundingVL(prefs))
    }

    func start(prefs: Preferences, allowDirectClicks: Bool) {
        stop()
        guard prefs.usesWebRTCVoiceSession, prefs.allowsWebRTCScreen else { return }
        directClicksEnabled = allowDirectClicks
        mode = .webrtc
        settings = DesktopCapture.visualSettings(prefs)
    }

    /// Starts transport-agnostic read-only frame prefetching for WS/HTTP ASR sessions.
    /// Captures and pre-encodes lazy JPEG in background during speech/silence without
    /// requiring a WebRTC video track (`onFrame`).
    func startPrefetch(prefs: Preferences) {
        stop()
        mode = .prefetchOnly
        settings = DesktopCapture.visualSettings(prefs)
    }

    func stop() {
        settings = nil
        directClicksEnabled = true
        speechOpen = false
        deltaRetry = nil
        lastNoWindowMetricAt = nil
        consecutiveNoWindowCount = 0
        lastFailureIssue = nil
        reset()
    }

    private func reset() {
        revision &+= 1
        discardEvidence()
        worker?.cancel()
        worker = nil
        pending = nil
        openingSurface = nil
        nextCapture = .now
        previous = nil
        previousWarm = nil
        lastFrameSubmittedAt = nil
        discardCache()
        VisualSearch.clearCache(reason: "live_scene_reset")
    }

    func request(_ reason: Reason) {
        guard settings != nil else { return }
        if !directClicksEnabled && suppressSpeechCapture && (reason == .speech || reason == .speechEnd) {
            speechOpen = false
            deltaRetry = nil
            return
        }
        if reason == .speech || reason == .speechEnd {
            speechOpen = reason == .speech
            deltaRetry = nil
        }
        let anchor = Timeline.Anchor()
        let surface: Surface
        switch resolve() {
        case .success(let selected):
            lastNoWindowMetricAt = nil
            consecutiveNoWindowCount = 0
            lastFailureIssue = nil
            surface = selected
        case .failure(let issue):
            if issue == .noWindow {
                let needsReset = consecutiveNoWindowCount == 0
                    || worker != nil
                    || pending != nil
                    || evidence != nil
                    || cached != nil
                    || previous != nil
                    || previousWarm != nil
                    || openingSurface != nil
                    || deltaRetry != nil
                if needsReset {
                    reset()
                }
                let now = ContinuousClock.now
                let shouldEmit: Bool
                if consecutiveNoWindowCount == 0 || lastFailureIssue != .noWindow {
                    shouldEmit = true
                } else if let lastAt = lastNoWindowMetricAt {
                    let elapsed = lastAt.duration(to: now)
                    shouldEmit = reason == .speechEnd ? (elapsed >= .milliseconds(500)) : (elapsed >= .seconds(5))
                } else {
                    shouldEmit = true
                }
                consecutiveNoWindowCount = min(consecutiveNoWindowCount + 1, Int.max - 1)
                lastFailureIssue = .noWindow
                if shouldEmit {
                    lastNoWindowMetricAt = now
                    onMetric?("live.frame", anchor, "\(reason.rawValue) · \(issue.rawValue)")
                }
                return
            }
            lastNoWindowMetricAt = nil
            consecutiveNoWindowCount = 0
            lastFailureIssue = issue
            reset()
            onMetric?("live.frame", anchor, "\(reason.rawValue) · \(issue.rawValue)")
            return
        }
        enqueue(reason, surface:surface, anchor:anchor)
    }

    /// ASR deltas are a chance to recover a missing opening frame. They never
    /// start a new utterance, run the partial words, or poll the same image.
    func prepareSpeech() {
        guard speechOpen, worker == nil, let surface = currentSurface(),
              surface != deltaRetry, surface != evidence?.surface else { return }
        deltaRetry = surface
        enqueue(.speech, surface:surface, anchor:.init())
    }

    private func makeAlignment(for frame: Observation) -> ClickAlignment {
        ClickAlignment(frame: frame) { [weak self] lines in
            Task { @MainActor [weak self] in
                self?.onOCRHarvested?(frame, lines)
            }
        }
    }

    private func scheduleWarmEncode(for frame: Observation, surface: Surface, at start: ContinuousClock.Instant) {
        let picture = frame.picture
        let stamp = WarmStamp()
        previousWarm = (surface, picture.sample, picture.image.width, picture.image.height, start, stamp)
        Task.detached(priority: .userInitiated) {
            picture.warmJPEG()
            if picture.cachedJPEG != nil {
                stamp.markReady()
            }
        }
    }

    private func enqueue(_ reason: Reason, surface: Surface, anchor: Timeline.Anchor) {
        consecutiveNoWindowCount = 0
        lastFailureIssue = nil
        lastNoWindowMetricAt = nil
        revision &+= 1
        if reason != .speechEnd { discardEvidence() }
        if previousWarm?.surface != surface { previousWarm = nil }
        let keepCachedForSpeechReuse = !directClicksEnabled
            && reason == .speech
            && cached?.surface == surface
            && (cached.map { ContinuousClock.now < $0.until } ?? false)
        if !keepCachedForSpeechReuse {
            discardCache()
        }
        // For a short utterance speechEnd can supersede a capture still in
        // flight. Only a coalesced start on this exact surface can grant
        // one-use evidence. An isolated end event never can.
        let includesStart = reason == .speech || (reason == .speechEnd && openingSurface == surface)
        openingSurface = reason == .speech ? surface : nil
        pending = (reason, surface, anchor, includesStart)
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        while pending != nil {
            if nextCapture > .now { try? await Task.sleep(until: nextCapture, clock: .continuous) }
            guard !Task.isCancelled, let event = pending, let settings else { return }
            pending = nil
            let requestRevision = revision
            defer { if requestRevision == revision { openingSurface = nil } }
            let reason = event.reason.rawValue
            let anchor = event.anchor
            guard anchor.ms < 700 else {
                discardEvidence()
                previousWarm = nil
                onMetric?("live.frame", anchor, "\(reason) · 请求已过期")
                continue
            }
            let start = ContinuousClock.now
            nextCapture = start + .milliseconds(180)
            let isPrefetchOnly = effectiveMode == .prefetchOnly
            let cachedReuseEntry: (frame: Observation, windowTopologySeq: UInt64, focusSeq: UInt64)? = {
                guard !directClicksEnabled,
                      event.reason == .speech,
                      !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      !AudioInputGuard.shared.isScreenLocked,
                      let entry = cached,
                      entry.surface == event.surface,
                      start < entry.until,
                      let prev = previous,
                      prev.surface == event.surface else {
                    return nil
                }
                let seqNow = sequenceSnapshot()
                guard entry.windowTopologySeq == seqNow.windowTopologySeq,
                      entry.focusSeq == seqNow.focusSeq else {
                    return nil
                }
                let frame = entry.frame
                guard (!TurboPrivacyPolicy.isPrivacyEnforced
                        || (!frame.ax.secure
                            && !frame.limitedSharing
                            && !PrivacySurfacePolicy.isEphemeralOnly(frame: frame))),
                      frame.hasStructure else {
                    return nil
                }
                let elapsedOk: Bool
                if let submittedAt = lastFrameSubmittedAt {
                    elapsedOk = submittedAt.duration(to: start) < .milliseconds(2500)
                } else {
                    let age = -frame.captured.timeIntervalSinceNow
                    elapsedOk = age >= 0 && age < 2.5
                }
                guard elapsedOk else { return nil }
                let isCaretActive = TextInputGate.isEditableFocus(in: frame, secureEventInput: false)
                    || (frame.ax.focusedIsEditable == true)
                    || (frame.ax.focusedEditableAncestor == true)
                guard !isCaretActive else { return nil }
                guard Core.change(prev.sample, frame.picture.sample) < 0.002 else { return nil }
                return (frame, entry.windowTopologySeq, entry.focusSeq)
            }()
            if let reused = cachedReuseEntry {
                let focusIsClear: Bool
                if TurboPrivacyPolicy.isPrivacyEnforced {
                    focusIsClear = await focusClear(event.surface.pid)
                } else {
                    focusIsClear = true
                }
                guard !Task.isCancelled else { return }
                guard requestRevision == revision else { continue }
                guard focusIsClear,
                      currentSurface() == event.surface,
                      anchor.ms <= 700,
                      !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
                      !AudioInputGuard.shared.isScreenLocked,
                      (!TurboPrivacyPolicy.isPrivacyEnforced || !PrivacySurfacePolicy.isEphemeralOnly(frame: reused.frame)) else {
                    discardEvidence()
                    previous = nil
                    previousWarm = nil
                    lastFrameSubmittedAt = nil
                    discardCache()
                    VisualSearch.clearCache(reason: "reuse_frame_guard_failed")
                    onMetric?(isPrefetchOnly ? "prefetch.frame" : "live.frame", anchor, "\(reason) · 无法确认输入焦点安全")
                    continue
                }
                let postFocusSeq = sequenceSnapshot()
                if postFocusSeq.windowTopologySeq == reused.windowTopologySeq,
                   postFocusSeq.focusSeq == reused.focusSeq {
                    openingSurface = nil
                    let scan: ClickAlignment? = isPrefetchOnly ? makeAlignment(for: reused.frame) : nil
                    keep(Evidence(surface: event.surface, owner: self, revision: revision, source: reused.frame,
                                  supplement: nil, scan: scan, expires: start + .seconds(5)))
                    onMetric?(isPrefetchOnly ? "prefetch.frame" : "live.frame", anchor, "\(reason) · 复用缓存画面")
                    continue
                }
                // Sequence changed benignly during focus check; fall through to a fresh capture.
            }
            beginSampling()
            defer { endSampling() }
            let captureSeq = sequenceSnapshot()
            let result: (Observation, CGImage)
            do {
                result = try await Self.prepare(capture, event.surface, settings.limit, settings.quality, focusClear, buildPreview: !isPrefetchOnly)
            } catch {
                guard !Task.isCancelled else { return }
                guard requestRevision == revision else { continue }
                discardEvidence()
                previous = nil
                previousWarm = nil
                let issue = error as? SurfaceIssue ?? .capture
                onMetric?(isPrefetchOnly ? "prefetch.frame" : "live.frame", anchor, "\(reason) · \(issue.rawValue)")
                continue
            }
            guard !Task.isCancelled else { return }
            // A newer request supersedes a frame still being encoded.
            guard requestRevision == revision else { continue }
            let (frame, preview) = result
            guard currentSurface() == event.surface, anchor.ms <= 700,
                  (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else {
                discardEvidence()
                previous = nil
                previousWarm = nil
                onMetric?(isPrefetchOnly ? "prefetch.frame" : "live.frame", anchor, "\(reason) · 窗口已改变或画面已过期")
                continue
            }
            let frameImage = frame.picture.image
            if let prev = previousWarm, prev.surface != event.surface {
                previousWarm = nil
            }
            let isCaretActive = TextInputGate.isEditableFocus(in: frame, secureEventInput: false)
                || (frame.ax.focusedIsEditable == true)
                || (frame.ax.focusedEditableAncestor == true)
            let canReuseWarm = event.reason != .speechEnd && (previousWarm.map { prev in
                prev.surface == event.surface &&
                prev.width == frameImage.width &&
                prev.height == frameImage.height &&
                prev.state.isReady &&
                prev.warmedAt.duration(to: start) < .milliseconds(Self.hotPrefetchTTLMs) &&
                WindowFrames.canReuseWarmJPEG(
                    previousLuma: prev.sample,
                    currentLuma: frame.picture.sample,
                    isCaretVerificationActive: isCaretActive
                )
            } ?? false)
            var handledWarm = false
            if event.reason != .result {
                let cacheMs = Self.hotPrefetchTTLMs
                let until = start + .milliseconds(cacheMs)
                if until > .now {
                    expiry?.cancel()
                    cached = (event.surface, frame, until, captureSeq.windowTopologySeq, captureSeq.focusSeq)
                    expiry = Task { [weak self] in
                        try? await Task.sleep(until: until, clock: .continuous)
                        if !Task.isCancelled {
                            self?.cached = nil
                            self?.previousWarm = nil
                        }
                    }
                }
                // Warm lazy JPEG encoding off-MainActor immediately on capture so Step 0 JPEG encode is 0ms;
                // skip redundant re-encoding on static idle screens when the prior cached frame still matches.
                if !canReuseWarm {
                    scheduleWarmEncode(for: frame, surface: event.surface, at: start)
                }
                handledWarm = true
            }
            let warmSuffix = canReuseWarm ? " · reuse-warm" : ""
            if isPrefetchOnly {
                openingSurface = nil
                previous = (event.surface, frame.picture.sample)
                if event.reason == .result && !canReuseWarm {
                    scheduleWarmEncode(for: frame, surface: event.surface, at: start)
                }
                if event.includesSpeechStart {
                    keep(Evidence(surface: event.surface, owner: self, revision: revision, source: frame,
                                  supplement: nil, scan: makeAlignment(for: frame), expires: start + .seconds(5)))
                }
                onMetric?("prefetch.frame", anchor, "\(reason) · \(frameImage.width)×\(frameImage.height)\(warmSuffix)")
                continue
            }
            // Always submit a fresh first frame for a new utterance when direct clicks are enabled.
            // In non-click dual-channel modes, skip redundant speech-start pushes within 2.5s on the
            // same surface and skip forced duplicate speech-end refreshes, while still retaining
            // lightweight AX/focus evidence without running OCR ClickAlignment.
            let duplicate = event.reason != .speech && previous?.surface == event.surface &&
                Core.change(previous?.sample ?? [], frame.picture.sample) < 0.002
            let recentSpeechDuplicate = !directClicksEnabled && event.reason == .speech &&
                previous?.surface == event.surface &&
                (lastFrameSubmittedAt.map { $0.duration(to: start) < .milliseconds(2500) } ?? false)
            let submitted = directClicksEnabled
                ? (!duplicate || event.reason == .speechEnd)
                : (!duplicate && !recentSpeechDuplicate)
            openingSurface = nil
            guard !continuousWebRTCStreamActive, effectiveMode == .webrtc else {
                openingSurface = nil
                previous = (event.surface, frame.picture.sample)
                if !handledWarm && !canReuseWarm {
                    scheduleWarmEncode(for: frame, surface: event.surface, at: start)
                }
                if event.includesSpeechStart {
                    keep(Evidence(surface: event.surface, owner: self, revision: revision, source: frame,
                                  supplement: nil, scan: makeAlignment(for: frame), expires: start + .seconds(5)))
                }
                onMetric?("prefetch.frame", anchor, "\(reason) · \(frameImage.width)×\(frameImage.height)\(warmSuffix)")
                continue
            }
            let accepted = !submitted || onFrame?(preview) == true
            guard !Task.isCancelled else { return }
            guard requestRevision == revision else { continue }
            guard accepted else {
                previous = nil
                previousWarm = nil
                lastFrameSubmittedAt = nil
                discardEvidence()
                discardCache()
                onMetric?("live.frame", anchor, "\(reason) · 未能提交画面")
                continue
            }
            if submitted {
                previous = (event.surface, frame.picture.sample)
                lastFrameSubmittedAt = start
            }
            let scan: ClickAlignment? = directClicksEnabled ? makeAlignment(for: frame) : nil
            if event.includesSpeechStart {
                keep(Evidence(surface: event.surface, owner: self, revision: revision, source: frame,
                              supplement: nil, scan: scan, expires: start + .seconds(5)))
            } else if event.reason == .speechEnd, let first = evidence {
                guard first.surface == event.surface, first.source.bundle == frame.bundle,
                      first.expires > .now else {
                    discardEvidence()
                    previousWarm = nil
                    onMetric?("live.frame", anchor, "\(reason) · 窗口已改变或首帧已过期")
                    continue
                }
                keep(Evidence(surface: event.surface, owner: self, revision: revision, source: first.source,
                              supplement: duplicate ? nil : frame, scan: first.scan, expires: first.expires))
            }
            let message = (!submitted ? (recentSpeechDuplicate ? "复用近期画面" : "画面无明显变化") : "\(preview.width)×\(preview.height)") + warmSuffix
            onMetric?("live.frame", anchor, "\(reason) · \(message)")
        }
        if !Task.isCancelled { worker = nil }
    }

    private func keep(_ next: Evidence) {
        discardEvidence()
        evidence = next
        let deadline = next.expires
        evidenceExpiry = Task { [weak self] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            if !Task.isCancelled { self?.evidence = nil }
        }
    }

    private func discardEvidence() {
        evidenceExpiry?.cancel()
        evidenceExpiry = nil
        evidence = nil
    }

    func takeEvidence() -> Evidence? {
        defer { discardEvidence() }
        guard let evidence, evidence.current else { return nil }
        return evidence
    }

    /// Reuse the executor's post-action image. Never recapture an unrelated
    /// window or issue a second desktop read merely to follow up a tool call.
    func publishFeedback(_ frame: Observation) async -> Evidence? {
        guard effectiveMode == .webrtc,
              !Task.isCancelled, let settings, worker == nil, evidence == nil,
              let surface = currentSurface(), surface.matches(frame) else { return nil }
        reset()
        let token = revision
        let start = Timeline.Anchor()
        beginSampling()
        defer { endSampling() }
        let result = try? await Self.prepare({ _, _, _ in frame }, surface, settings.limit, settings.quality, focusClear)
        guard !Task.isCancelled, token == revision, let (_, preview) = result,
              !continuousWebRTCStreamActive, effectiveMode == .webrtc,
              currentSurface() == surface, (0...0.7).contains(-frame.captured.timeIntervalSinceNow),
              onFrame?(preview) == true, !Task.isCancelled, token == revision else { return nil }
        previous = (surface, frame.picture.sample)
        lastFrameSubmittedAt = .now
        onMetric?("live.frame", start, "feedback · \(preview.width)×\(preview.height)")
        guard token == revision else { return nil }
        return Evidence(surface: surface, owner: self, revision: token, source: frame,
                        supplement: nil, scan: directClicksEnabled ? makeAlignment(for: frame) : nil,
                        expires: .now + .seconds(5))
    }

    /// Non-consuming peek for reading dynamic AX hotwords without discarding the prefetched frame.
    func peekFreshFrame(for pid: pid_t, maxAge: TimeInterval = LiveSceneSampler.hotPrefetchTTL) -> Observation? {
        guard let cached else { return nil }
        guard (pid == 0 || pid == cached.surface.pid), currentSurface() == cached.surface, .now < cached.until,
              (!TurboPrivacyPolicy.isPrivacyEnforced || !cached.frame.ax.secure),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              (0...maxAge).contains(-cached.frame.captured.timeIntervalSinceNow) else { return nil }
        return cached.frame
    }

    /// Consumes the hot prefetched frame up to the full `2,000ms` TTL after `<0.5ms` `windowID`/`bounds` verification.
    func takeHotPrefetchFrame(for pid: pid_t, maxAge: TimeInterval = LiveSceneSampler.hotPrefetchTTL) -> Observation? {
        takeFreshFrame(for: pid, maxAge: maxAge)
    }

    func takeFreshFrame(for pid: pid_t, maxAge: TimeInterval = 0.3) -> Observation? {
        guard let cached else { return nil }
        guard (pid == 0 || pid == cached.surface.pid), currentSurface() == cached.surface, .now < cached.until,
              (!TurboPrivacyPolicy.isPrivacyEnforced || !cached.frame.ax.secure),
              !TurboPrivacyPolicy.isLiveSecureInputBlocked(),
              (0...maxAge).contains(-cached.frame.captured.timeIntervalSinceNow) else {
            discardCache()
            return nil
        }
        discardCache()
        return cached.frame
    }

    private func discardCache() {
        expiry?.cancel()
        expiry = nil
        cached = nil
    }

    enum SurfaceIssue: String, Error {
        case permission = "缺少录屏或辅助功能权限"
        case secure = "安全输入已开启"
        case focus = "无法确认输入焦点安全"
        case unavailable = "未取得前台应用或窗口列表"
        case blocked = "前台应用不可共享"
        case protectedUnderlay = "下层窗口不可共享"
        case noWindow = "没有可见的普通窗口"
        case display = "窗口不在有效显示器内"
        case moved = "采集时窗口已改变"
        case limited = "系统限制共享画面"
        case blank = "画面为空白"
        case expired = "画面已过期"
        case capture = "采集失败"
        case encode = "缩略图生成失败"
    }

    // Resolve the visible stacking order every time. Only this process can
    // stand in front of the selected app. A different blocked app, an unknown
    // owner or a private window must never be skipped to find a lower one.
    static func selectSurface(frontPID: pid_t, frontBundle: String, ownPID: pid_t,
                              windows: [[String: Any]], shareableApp: (pid_t) -> Bool,
                              display: (CGPoint) -> CGRect?) -> Result<Surface, SurfaceIssue> {
        let behindMenu = frontPID == ownPID
        guard frontPID > 0, behindMenu || !AppTarget.blocked(frontBundle) else { return .failure(.blocked) }
        for row in windows {
            guard let window = DesktopCapture.normalWindow(row) else { continue }
            guard let pid = row[kCGWindowOwnerPID as String] as? pid_t, pid > 0 else {
                if behindMenu { return .failure(.protectedUnderlay) }
                continue
            }
            if pid == ownPID { continue }
            if behindMenu {
                let sharingOK = !TurboPrivacyPolicy.isPrivacyEnforced
                    || (row[kCGWindowSharingState as String] as? Int) != 0
                guard shareableApp(pid), sharingOK
                else { return .failure(.protectedUnderlay) }
            } else if pid != frontPID { continue }
            guard let screen = display(window.bounds.center), screen.contains(window.bounds.center)
            else { return .failure(.display) }
            return .success(Surface(pid:pid, window:window.id, bounds:window.bounds, display:screen))
        }
        return .failure(.noWindow)
    }

    // No AX messaging on the input thread. Before capture, block our own
    // secure field even if the system has not raised secure event input yet.
    private static func frontSurface() -> Result<Surface, SurfaceIssue> {
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else { return .failure(.permission) }
        guard !TurboPrivacyPolicy.isLiveSecureInputBlocked() else { return .failure(.secure) }
        guard let app = NSWorkspace.shared.frontmostApplication else { return .failure(.unavailable) }
        if TurboPrivacyPolicy.isPrivacyEnforced,
           app.processIdentifier == getpid(), let responder = NSApp?.keyWindow?.firstResponder,
           responder is NSSecureTextField || (responder as? NSTextView)?.delegate is NSSecureTextField {
            return .failure(.secure)
        }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else {
            return .failure(.unavailable)
        }
        return selectSurface(frontPID:app.processIdentifier, frontBundle:app.bundleIdentifier ?? "",
                             ownPID:getpid(), windows:windows, shareableApp:{ pid in
            guard let candidate = NSRunningApplication(processIdentifier:pid) else { return false }
            return !candidate.isTerminated && !candidate.isHidden && candidate.activationPolicy == .regular &&
                !AppTarget.blocked(candidate.bundleIdentifier ?? "")
        }, display:{ DisplayGeometry.display(containingQuartzPoint:$0)?.quartzBounds })
    }

    private nonisolated static func prepare(_ capture: Capture, _ surface: Surface, _ limit: Int, _ quality: Double,
                                            _ focusClear: FocusCheck, buildPreview: Bool = true)
        async throws -> (Observation, CGImage) {
        try Task.checkCancellation()
        let frame = try await capture(surface.pid, limit, quality)
        try Task.checkCancellation()
        guard surface.matches(frame) else { throw SurfaceIssue.moved }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard !frame.ax.secure else {
                VisualSearch.clearCache(reason: "ephemeral_surface")
                throw SurfaceIssue.secure
            }
            guard !frame.limitedSharing else {
                VisualSearch.clearCache(reason: "limited_sharing")
                throw SurfaceIssue.limited
            }
            guard !PrivacySurfacePolicy.isEphemeralOnly(frame: frame) else {
                VisualSearch.clearCache(reason: "ephemeral_surface")
                throw SurfaceIssue.secure
            }
        }
        guard frame.hasStructure else { throw SurfaceIssue.blank }
        guard (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else { throw SurfaceIssue.expired }
        let image = frame.picture.image
        let preview: CGImage
        if buildPreview {
            let size = DesktopCapture.dimensions(CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                                 limit: min(1280, max(image.width, image.height)))
            guard let scaled = WindowFrames.scaleCGImageFast(image, toWidth: size.width, height: size.height) else {
                throw SurfaceIssue.encode
            }
            preview = scaled
        } else {
            preview = image
        }
        if TurboPrivacyPolicy.isPrivacyEnforced {
            guard await focusClear(surface.pid) else {
                VisualSearch.clearCache(reason: "focus_not_clear")
                throw SurfaceIssue.focus
            }
        }
        try Task.checkCancellation()
        return (frame, preview)
    }
}
