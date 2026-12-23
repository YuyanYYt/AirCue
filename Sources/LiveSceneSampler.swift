import AppKit
import Carbon

/// One read-only capture per event burst. The realtime track gets a thumbnail.
/// Only the executor can consume the original, once, while the same window is active.
@MainActor final class LiveSceneSampler {
    enum Reason: String { case speech, speechEnd, window, result }
    /// True only if the active WebRTC peer accepted this frame for transmission.
    var onFrame: ((CGImage) -> Bool)?
    var onMetric: ((String, Timeline.Anchor, String) -> Void)?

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
        fileprivate let scan: ClickAlignment
        fileprivate let expires: ContinuousClock.Instant

        fileprivate var current: Bool {
            guard let owner else { return false }
            return owner.revision == revision && owner.settings != nil && .now < expires &&
                owner.foreground() == surface
        }

        func matches(_ frame: Observation) -> Bool {
            current && surface.matches(frame) && frame.bundle == source.bundle && source.sameWindow(frame) &&
                frame.ax.windowTitle == source.ax.windowTitle && !frame.limitedSharing &&
                !frame.ax.secure && frame.hasStructure && (0...0.7).contains(-frame.captured.timeIntervalSinceNow)
        }

        func supports(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem? = nil) -> Bool {
            LiveControlEvidence.supports(label, at: point, in: frame, hit: hit, lines: scan.lines)
        }

        func controlBounds(_ label: String, at point: CGPoint, in frame: Observation, hit: AXItem?) -> CGRect? {
            LiveControlEvidence.controlBounds(label, at:point, in:frame, hit:hit, lines:scan.lines)
        }

        var recognitionReady: Bool { scan.lines != nil }

        func permits(_ action: Action, in frame: Observation) -> Bool {
            rejection(of:action, in:frame) == nil
        }

        func rejection(of action: Action, in frame: Observation) -> String? {
            guard .now < expires else { return "evidence_expired" }
            guard (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else { return "frame_expired" }
            guard matches(frame) else { return "window_or_frame_changed" }
            guard action.isVisualTap, let x = action.x, let y = action.y, x <= 1000, y <= 1000,
                  action.from == nil, action.to == nil,
                  let point = try? action.target(in: frame), surface.bounds.contains(point),
                  surface.display.contains(point), frame.effectiveWindowBounds.contains(point) else { return "outside_window" }
            let patch = frame.picture.patch(point, in: frame.bounds)
            guard WindowFrames.hasContent(patch) else { return "blank_patch" }
            guard Picture.samePatch(source.picture.patch(point, in:source.bounds), patch, strict:true)
            else { return "speech_patch_changed" }
            if let supplement, !supplement.sameWindow(frame) ||
                !Picture.samePatch(supplement.picture.patch(point, in:supplement.bounds), patch, strict:true) {
                return "speech_end_patch_changed"
            }
            return nil
        }
    }

    typealias Capture = @Sendable (pid_t, Int, Double) async throws -> Observation
    typealias FocusCheck = @Sendable (pid_t) async -> Bool
    private let capture: Capture
    private let foreground: () -> Surface?
    private let focusClear: FocusCheck
    private var revision: UInt64 = 0
    private var evidence: Evidence?
    private var evidenceExpiry: Task<Void, Never>?
    private var settings: (limit: Int, quality: Double)?
    private var pending: (reason: Reason, surface: Surface, anchor: Timeline.Anchor)?
    private var worker: Task<Void, Never>?
    private var nextCapture = ContinuousClock.now
    private var previous: (surface: Surface, sample: [UInt8])?
    private var cached: (surface: Surface, frame: Observation, until: ContinuousClock.Instant)?
    private var expiry: Task<Void, Never>?

    convenience init() {
        let desktop = DesktopCapture()
        self.init(capture: { pid, limit, quality in
            try await desktop.observe(pid: pid, limit: limit, quality: quality)
        }, foreground: Self.frontSurface, focusClear: { pid in
            desktop.inspector.focusProtection(pid: pid) == .clear
        })
    }

    init(capture: @escaping Capture, foreground: @escaping () -> Surface?,
         focusClear: @escaping FocusCheck = { _ in true }) {
        self.capture = capture
        self.foreground = foreground
        self.focusClear = focusClear
    }

    func start(prefs: Preferences) {
        stop()
        guard prefs.usesWebRTCVoiceSession, prefs.allowsWebRTCScreen else { return }
        let detailed = !prefs.strict && prefs.apiProtocol.isRealtimeProtocol && !prefs.fallbackModel.trimmed.isEmpty
        settings = (max(detailed ? 1280 : 0, prefs.pace.imageLimit),
                    max(detailed ? 0.72 : 0, prefs.pace.jpegQuality))
    }

    func stop() {
        settings = nil
        reset()
    }

    private func reset() {
        revision &+= 1
        discardEvidence()
        worker?.cancel()
        worker = nil
        pending = nil
        nextCapture = .now
        previous = nil
        discardCache()
    }

    func request(_ reason: Reason) {
        guard settings != nil else { return }
        let anchor = Timeline.Anchor()
        guard let surface = foreground() else {
            reset()
            onMetric?("live.frame", anchor, "\(reason.rawValue) · 跳过不可共享的窗口")
            return
        }
        revision &+= 1
        if reason != .speechEnd { discardEvidence() }
        discardCache()
        pending = (reason, surface, anchor)
        guard worker == nil else { return }
        worker = Task { [weak self] in await self?.drain() }
    }

    private func drain() async {
        while pending != nil {
            if nextCapture > .now { try? await Task.sleep(until: nextCapture, clock: .continuous) }
            guard !Task.isCancelled, let event = pending, let settings else { return }
            pending = nil
            let requestRevision = revision
            let reason = event.reason.rawValue
            let anchor = event.anchor
            guard anchor.ms < 700 else {
                discardEvidence()
                onMetric?("live.frame", anchor, "\(reason) · 请求已过期")
                continue
            }
            let start = ContinuousClock.now
            nextCapture = start + .milliseconds(180)
            let result = try? await Self.prepare(capture, event.surface, settings.limit, settings.quality, focusClear)
            guard !Task.isCancelled else { return }
            // A newer request supersedes a frame still being encoded.
            guard requestRevision == revision else { continue }
            guard let (frame, preview) = result, foreground() == event.surface, anchor.ms <= 700,
                  (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else {
                discardEvidence()
                previous = nil
                onMetric?("live.frame", anchor, "\(reason) · 无可用的当前画面")
                continue
            }
            if event.reason != .result {
                let until = start + .milliseconds(300)
                if until > .now {
                    cached = (event.surface, frame, until)
                    expiry = Task { [weak self] in
                        try? await Task.sleep(until: until, clock: .continuous)
                        if !Task.isCancelled { self?.cached = nil }
                    }
                }
            }
            // Always submit a fresh first frame for a new utterance. A prior
            // turn's preview cannot authorize an identical-looking new one.
            let duplicate = event.reason != .speech && previous?.surface == event.surface &&
                Core.change(previous?.sample ?? [], frame.picture.sample) < 0.002
            // Refresh the last frame of speech even on a static page. A
            // single initial RTP frame can be missed while the encoder starts.
            let submitted = !duplicate || event.reason == .speechEnd
            let accepted = !submitted || onFrame?(preview) == true
            guard !Task.isCancelled else { return }
            guard requestRevision == revision else { continue }
            guard accepted else {
                previous = nil
                discardEvidence()
                discardCache()
                onMetric?("live.frame", anchor, "\(reason) · 未能提交画面")
                continue
            }
            if submitted { previous = (event.surface, frame.picture.sample) }
            if event.reason == .speech {
                keep(Evidence(surface: event.surface, owner: self, revision: revision, source: frame,
                              supplement: nil, scan: ClickAlignment(frame: frame), expires: start + .seconds(5)))
            } else if event.reason == .speechEnd, let first = evidence {
                guard first.surface == event.surface, first.source.bundle == frame.bundle,
                      first.source.ax.windowTitle == frame.ax.windowTitle, first.expires > .now else {
                    discardEvidence()
                    onMetric?("live.frame", anchor, "\(reason) · 窗口已改变或首帧已过期")
                    continue
                }
                keep(Evidence(surface: event.surface, owner: self, revision: revision, source: first.source,
                              supplement: duplicate ? nil : frame, scan: first.scan, expires: first.expires))
            }
            let message = !submitted ? "画面无明显变化" : "\(preview.width)×\(preview.height)"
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
        guard !Task.isCancelled, let settings, worker == nil, evidence == nil,
              let surface = foreground(), surface.matches(frame) else { return nil }
        reset()
        let token = revision
        let start = Timeline.Anchor()
        let result = try? await Self.prepare({ _, _, _ in frame }, surface, settings.limit, settings.quality, focusClear)
        guard !Task.isCancelled, token == revision, let (_, preview) = result,
              foreground() == surface, (0...0.7).contains(-frame.captured.timeIntervalSinceNow),
              onFrame?(preview) == true, !Task.isCancelled, token == revision else { return nil }
        previous = (surface, frame.picture.sample)
        onMetric?("live.frame", start, "feedback · \(preview.width)×\(preview.height)")
        guard token == revision else { return nil }
        return Evidence(surface: surface, owner: self, revision: token, source: frame,
                        supplement: nil, scan: ClickAlignment(frame:frame), expires: .now + .seconds(5))
    }

    func takeFreshFrame(for pid: pid_t) -> Observation? {
        guard let cached else { return nil }
        discardCache()
        guard pid == cached.surface.pid, foreground() == cached.surface, .now < cached.until,
              (0...0.3).contains(-cached.frame.captured.timeIntervalSinceNow) else { return nil }
        return cached.frame
    }

    private func discardCache() {
        expiry?.cancel()
        expiry = nil
        cached = nil
    }

    // No AX messaging on the input thread. Check the top normal window of the
    // foreground app independently of DesktopCapture's display-wide bounds.
    private static func frontSurface() -> Surface? {
        guard CGPreflightScreenCaptureAccess(), AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, !AppTarget.blocked(app.bundleIdentifier ?? ""),
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                        kCGNullWindowID) as? [[String: Any]] else { return nil }
        let pid = app.processIdentifier
        for row in windows where row[kCGWindowOwnerPID as String] as? pid_t == pid {
            guard row[kCGWindowLayer as String] as? Int == 0,
                  (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let id = row[kCGWindowNumber as String] as? CGWindowID,
                  let rect = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: rect as CFDictionary), !bounds.isEmpty,
                  let display = DisplayGeometry.display(containingQuartzPoint: bounds.center) else { continue }
            return Surface(pid: pid, window: id, bounds: bounds, display: display.quartzBounds)
        }
        return nil
    }

    private nonisolated static func prepare(_ capture: Capture, _ surface: Surface, _ limit: Int, _ quality: Double,
                                            _ focusClear: FocusCheck)
        async throws -> (Observation, CGImage)? {
        try Task.checkCancellation()
        let frame = try await capture(surface.pid, limit, quality)
        try Task.checkCancellation()
        guard surface.matches(frame), !frame.ax.secure, !frame.limitedSharing, frame.hasStructure,
              (0...0.7).contains(-frame.captured.timeIntervalSinceNow) else { return nil }
        let image = frame.picture.image
        let size = DesktopCapture.dimensions(CGRect(x: 0, y: 0, width: image.width, height: image.height),
                                             limit: min(768, max(image.width, image.height)))
        guard let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        guard let preview = context.makeImage(), await focusClear(surface.pid) else { return nil }
        try Task.checkCancellation()
        return (frame, preview)
    }
}
