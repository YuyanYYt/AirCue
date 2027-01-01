import AppKit
import ApplicationServices
import SwiftUI
import AVFoundation
import QuartzCore
import Combine
import Darwin

final class Panel: NSPanel {
    var typing = false
    var onCancel: (() -> Void)?
    override var canBecomeKey: Bool { typing }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { typing }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        typing ? super.accessibilityHitTest(point) : nil
    }
    override func cancelOperation(_ sender: Any?) {
        if let onCancel {
            onCancel()
        } else {
            orderOut(nil)
        }
    }
}

final class PointerArt: NSView {
    static let tip = CGPoint(x: 16, y: 14)
    var pulse: CGFloat = 1 { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }

    override func draw(_ rect: NSRect) {
        if pulse < 1 {
            let progress = max(0, min(1, pulse))
            let radius: CGFloat = 3 + 14 * sin(progress * .pi)
            let ring = NSBezierPath(
                ovalIn: NSRect(x: Self.tip.x - radius, y: Self.tip.y - radius, width: radius * 2, height: radius * 2)
            )
            NSColor(white: 0.45, alpha: 0.14 * (1 - progress)).setFill()
            ring.fill()
            NSColor(white: 0.18, alpha: 0.72 * (1 - progress)).setStroke()
            ring.lineWidth = 1.3
            ring.stroke()
        }

        // Rounded black Apple-style bezier pointer silhouette whose outer white-stroke apex
        // lands at Self.tip (16, 14) inside the 48×48 view.
        guard let c = NSGraphicsContext.current?.cgContext else { return }
        c.saveGState()
        c.translateBy(x: 15.61, y: 13.43)
        let p = CGMutablePath()
        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: y) }
        p.move(to: pt(1.35, 1.25))
        p.addCurve(to: pt(4.6, 0.84), control1: pt(2.18, 0.45), control2: pt(3.2, 0.34))
        p.addLine(to: pt(13.77, 4.52))
        p.addCurve(to: pt(13.55, 9.93), control1: pt(16.72, 5.69), control2: pt(16.62, 9.02))
        p.addLine(to: pt(11.67, 10.45))
        p.addQuadCurve(to: pt(9.97, 12.26), control: pt(10.33, 10.84))
        p.addLine(to: pt(9.46, 14.07))
        p.addCurve(to: pt(4.16, 14.12), control1: pt(8.64, 16.92), control2: pt(5.04, 17.01))
        p.addLine(to: pt(0.77, 4.39))
        p.addCurve(to: pt(1.35, 1.25), control1: pt(0.29, 3), control2: pt(0.45, 2.05))
        p.closeSubpath()

        c.setShadow(
            offset: CGSize(width: 0, height: -1.2),
            blur: 2.6,
            color: NSColor.black.withAlphaComponent(0.45).cgColor
        )
        c.setLineWidth(2.3)
        c.setLineJoin(.round)
        c.setLineCap(.round)
        c.setStrokeColor(NSColor.white.cgColor)
        c.addPath(p)
        c.strokePath()

        c.setShadow(offset: .zero, blur: 0, color: nil)
        c.setFillColor(NSColor(srgbRed: 0x12 / 255.0, green: 0x12 / 255.0, blue: 0x14 / 255.0, alpha: 1.0).cgColor)
        c.addPath(p)
        c.fillPath()
        c.restoreGState()
    }
}

@MainActor
final class DisplayLinkCursor: NSObject {
    private let hostView: NSView
    private nonisolated(unsafe) var link: CADisplayLink?
    private var glideGeneration: UInt64 = 0
    private var glideState: (
        route: CursorRoute,
        start: CFTimeInterval,
        duration: CFTimeInterval,
        onPoint: @MainActor (CGPoint) throws -> Void,
        continuation: CheckedContinuation<Void, Error>?,
        nudgeSourceTarget: CGPoint?
    )?
    private var pulseState: (start: CFTimeInterval, duration: CFTimeInterval)?
    private var onPulseFrame: (@MainActor (CGFloat) -> Void)?
    private var pendingArrivalPulse: (() -> Void)?
    private var nudgeSuppression: (target: CGPoint, deadline: CFTimeInterval)?

    init(hostView: NSView) {
        self.hostView = hostView
        super.init()
    }

    deinit {
        link?.invalidate()
    }

    func glide(
        from: CGPoint,
        to: CGPoint,
        durationMs: Int,
        reduceMotion: Bool,
        onPoint: @escaping @MainActor (CGPoint) throws -> Void
    ) async throws {
        cancelGlide(error: CancellationError())
        nudgeSuppression = nil
        glideGeneration &+= 1
        let generation = glideGeneration
        let route = CursorRoute(start: from, end: to)
        let effectiveMs = reduceMotion ? 0 : max(0, durationMs)
        if effectiveMs == 0 || (hypot(to.x - from.x, to.y - from.y) < 1) {
            try onPoint(to)
            return
        }
        try onPoint(from)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(DesktopCapture.appKitPoint(from)) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(DesktopCapture.appKitPoint(to)) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                glideState = (
                    route: route,
                    start: CACurrentMediaTime(),
                    duration: Double(effectiveMs) / 1000.0,
                    onPoint: onPoint,
                    continuation: cont,
                    nudgeSourceTarget: nil
                )
                ensureRunning(screen: screen)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.glideGeneration == generation else { return }
                self.cancelGlide(error: CancellationError())
            }
        }
    }

    func startAsyncGlide(
        from: CGPoint,
        to: CGPoint,
        durationMs: Int,
        reduceMotion: Bool,
        nudgeSourceTarget: CGPoint? = nil,
        onPoint: @escaping @MainActor (CGPoint) -> Void
    ) {
        let now = CACurrentMediaTime()
        let effectiveFrom: CGPoint
        if let g = glideState, g.continuation == nil, g.nudgeSourceTarget == nil {
            let currentProgress = g.duration <= 0 ? 1.0 : min(1.0, max(0.0, (now - g.start) / g.duration))
            effectiveFrom = g.route.point(at: currentProgress)
        } else {
            effectiveFrom = from
        }
        cancelGlide(error: CancellationError())
        glideGeneration &+= 1
        if let nudgeSource = nudgeSourceTarget {
            pendingArrivalPulse = nil
            nudgeSuppression = (target: nudgeSource, deadline: now + 0.18)
        } else {
            nudgeSuppression = nil
            if pulseState != nil {
                pulseState = nil
                onPulseFrame?(1)
            }
        }
        let route = CursorRoute(start: effectiveFrom, end: to)
        let effectiveMs = reduceMotion ? 0 : max(0, durationMs)
        if effectiveMs == 0 || (hypot(to.x - effectiveFrom.x, to.y - effectiveFrom.y) < 1) {
            onPoint(to)
            stopIfIdle()
            return
        }
        onPoint(effectiveFrom)
        let screen = NSScreen.screens.first(where: { $0.frame.contains(DesktopCapture.appKitPoint(effectiveFrom)) })
            ?? NSScreen.screens.first(where: { $0.frame.contains(DesktopCapture.appKitPoint(to)) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        glideState = (
            route: route,
            start: now,
            duration: Double(effectiveMs) / 1000.0,
            onPoint: { pt in onPoint(pt) },
            continuation: nil,
            nudgeSourceTarget: nudgeSourceTarget
        )
        ensureRunning(screen: screen)
    }

    func shouldDeferHighlight(at p: CGPoint) -> Bool {
        if let suppression = nudgeSuppression {
            if CACurrentMediaTime() <= suppression.deadline {
                if hypot(suppression.target.x - p.x, suppression.target.y - p.y) <= 2.0 {
                    return true
                }
            } else {
                nudgeSuppression = nil
            }
        }
        guard let g = glideState, g.continuation == nil else { return false }
        if let nudgeSource = g.nudgeSourceTarget,
           hypot(nudgeSource.x - p.x, nudgeSource.y - p.y) <= 2.0 {
            return true
        }
        return hypot(g.route.end.x - p.x, g.route.end.y - p.y) <= 1.0
    }

    func cancelAsyncGlide() {
        nudgeSuppression = nil
        guard let g = glideState, g.continuation == nil else { return }
        glideState = nil
        pendingArrivalPulse = nil
        stopIfIdle()
    }

    func startPulse(reduceMotion: Bool, onFrame: @escaping @MainActor (CGFloat) -> Void) {
        onPulseFrame = onFrame
        if reduceMotion {
            pendingArrivalPulse = nil
            pulseState = nil
            onFrame(1)
            stopIfIdle()
            return
        }
        if let g = glideState, g.continuation == nil, g.nudgeSourceTarget == nil {
            pendingArrivalPulse = { [weak self] in
                guard let self else { return }
                self.onPulseFrame = onFrame
                self.pulseState = (start: CACurrentMediaTime(), duration: 0.27)
                self.ensureRunning(screen: self.hostView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)
            }
            return
        }
        pendingArrivalPulse = nil
        pulseState = (start: CACurrentMediaTime(), duration: 0.27)
        ensureRunning(screen: hostView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)
    }

    func stopAll() {
        cancelGlide(error: CancellationError())
        nudgeSuppression = nil
        pendingArrivalPulse = nil
        pulseState = nil
        onPulseFrame?(1)
        stopIfIdle()
    }

    private func ensureRunning(screen: NSScreen? = nil) {
        guard link == nil else { return }
        let targetScreen = screen ?? hostView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
        let dl = targetScreen?.displayLink(target: self, selector: #selector(step(_:)))
            ?? hostView.displayLink(target: self, selector: #selector(step(_:)))
        dl.add(to: .main, forMode: .common)
        link = dl
    }

    private func stopIfIdle() {
        guard glideState == nil, pulseState == nil else { return }
        link?.invalidate()
        link = nil
    }

    private func cancelGlide(error: Error) {
        pendingArrivalPulse = nil
        guard let current = glideState else { return }
        glideState = nil
        current.continuation?.resume(throwing: error)
        stopIfIdle()
    }

    @objc private func step(_ sender: CADisplayLink) {
        let now = CACurrentMediaTime()

        if let g = glideState {
            let progress = g.duration <= 0 ? 1.0 : min(1.0, max(0.0, (now - g.start) / g.duration))
            let pt = g.route.point(at: progress)
            do {
                try g.onPoint(pt)
                if progress >= 1.0 {
                    glideState = nil
                    g.continuation?.resume()
                    if let arrivalPulse = pendingArrivalPulse {
                        pendingArrivalPulse = nil
                        arrivalPulse()
                    }
                }
            } catch {
                glideState = nil
                pendingArrivalPulse = nil
                g.continuation?.resume(throwing: error)
            }
        }

        if let p = pulseState {
            let progress = min(1.0, max(0.0, (now - p.start) / p.duration))
            onPulseFrame?(CGFloat(progress))
            if progress >= 1.0 {
                pulseState = nil
            }
        }

        stopIfIdle()
    }
}

/// Dedicated lightweight accessibility + workspace watcher for real-time adaptive reply bubble
/// contrast (`A5-B3`). Completely isolated from execution-time `LiveSurfaceMonitor.shared`.
/// Only binds a foreground `AXObserver` while automatic-tone bubbles are visible and idle.
@MainActor
final class ReplyBackdropAXWatcher {
    private var isActive = false
    private var observedPID: pid_t = 0
    private nonisolated(unsafe) var axObserver: AXObserver?
    private nonisolated(unsafe) var observedAppElement: AXUIElement?
    private nonisolated(unsafe) var observedWindowElement: AXUIElement?
    private var debounceTask: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var distributedThemeObserver: NSObjectProtocol?
    private var screenParamsObserver: NSObjectProtocol?

    var onRefreshNeeded: ((_ clearBackdrop: Bool, _ invalidateCache: Bool) -> Void)?

    private static let appNotifications: [String] = [
        kAXFocusedWindowChangedNotification,
        kAXMainWindowChangedNotification,
        kAXTitleChangedNotification,
        kAXMovedNotification,
        kAXResizedNotification
    ]

    private static let windowNotifications: [String] = [
        kAXTitleChangedNotification,
        kAXMovedNotification,
        kAXResizedNotification
    ]

    init() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    let frontPID = pid ?? NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
                    guard frontPID > 0, frontPID != getpid() else { return }
                    self.bindAX(to: frontPID)
                    self.onRefreshNeeded?(false, false)
                }
            }
        )
        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isActive else { return }
                    self.rebindCurrentFrontmostApp()
                    self.onRefreshNeeded?(true, false)
                }
            }
        )
        screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.onRefreshNeeded?(true, true)
            }
        }
        distributedThemeObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AppleInterfaceThemeChangedNotification"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                self.onRefreshNeeded?(true, false)
            }
        }
    }

    deinit {
        debounceTask?.cancel()
        if let observer = axObserver {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
        }
        if let distributedThemeObserver {
            DistributedNotificationCenter.default().removeObserver(distributedThemeObserver)
        }
    }

    func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            rebindCurrentFrontmostApp()
        } else {
            unbindAX()
        }
    }

    func stopAll() {
        isActive = false
        unbindAX()
        for obs in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
        }
        workspaceObservers.removeAll()
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
            self.screenParamsObserver = nil
        }
        if let distributedThemeObserver {
            DistributedNotificationCenter.default().removeObserver(distributedThemeObserver)
            self.distributedThemeObserver = nil
        }
    }

    private func rebindCurrentFrontmostApp() {
        guard let front = NSWorkspace.shared.frontmostApplication else {
            unbindAX()
            return
        }
        let pid = front.processIdentifier
        guard pid > 0, pid != getpid() else { return }
        bindAX(to: pid)
    }

    private func bindAX(to pid: pid_t) {
        guard AXIsProcessTrusted(), pid > 0, pid != getpid() else {
            unbindAX()
            return
        }
        if observedPID == pid, axObserver != nil {
            refreshFocusedWindowRegistration()
            return
        }
        unbindAX()

        var created: AXObserver?
        let callback: AXObserverCallback = { _, _, notification, refcon in
            guard let refcon else { return }
            let watcher = Unmanaged<ReplyBackdropAXWatcher>.fromOpaque(refcon).takeUnretainedValue()
            let notifName = notification as String
            MainActor.assumeIsolated {
                watcher.handleAXNotification(notifName)
            }
        }
        guard AXObserverCreate(pid, callback, &created) == .success, let observer = created else {
            return
        }
        let appElement = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.appNotifications {
            _ = AXObserverAddNotification(observer, appElement, name as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        self.axObserver = observer
        self.observedAppElement = appElement
        self.observedPID = pid
        refreshFocusedWindowRegistration()
    }

    private func refreshFocusedWindowRegistration() {
        guard let observer = axObserver, let appElement = observedAppElement else { return }
        if let oldWin = observedWindowElement {
            for name in Self.windowNotifications {
                _ = AXObserverRemoveNotification(observer, oldWin, name as CFString)
            }
            observedWindowElement = nil
        }
        var rawWin: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &rawWin) == .success,
              let rawWin, CFGetTypeID(rawWin) == AXUIElementGetTypeID() else {
            return
        }
        let winElement = unsafeBitCast(rawWin, to: AXUIElement.self)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for name in Self.windowNotifications {
            _ = AXObserverAddNotification(observer, winElement, name as CFString, refcon)
        }
        observedWindowElement = winElement
    }

    private func unbindAX() {
        debounceTask?.cancel()
        debounceTask = nil
        if let observer = axObserver {
            if let oldWin = observedWindowElement {
                for name in Self.windowNotifications {
                    _ = AXObserverRemoveNotification(observer, oldWin, name as CFString)
                }
            }
            if let appElement = observedAppElement {
                for name in Self.appNotifications {
                    _ = AXObserverRemoveNotification(observer, appElement, name as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
        axObserver = nil
        observedAppElement = nil
        observedWindowElement = nil
        observedPID = 0
    }

    private func handleAXNotification(_ name: String) {
        guard isActive else { return }
        if name == kAXFocusedWindowChangedNotification || name == kAXMainWindowChangedNotification {
            refreshFocusedWindowRegistration()
        }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(120))
            } catch {
                return
            }
            guard !Task.isCancelled, let self, self.isActive else { return }
            self.onRefreshNeeded?(false, false)
        }
    }
}

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    var state: Session!
    private let modelConfig = ModelConfigViewModel()
    private var popover: NSPopover!
    private var hud: Panel!
    private var launcher: Panel!
    private var reviewPanel: Panel!
    private var pointer: Panel!
    private var status: NSStatusItem?
    private var dismiss: Task<Void, Never>?
    private var displayCursor: DisplayLinkCursor?
    private var reserved: CGRect?
    private var priorApp: NSRunningApplication?
    private static let floatingProgressPillEnabled = false
    private static let abortedCleanlyCueTexts: Set<String> = [
        ExecutionCue.abortedCleanly(alreadyClicked: false).text,
        ExecutionCue.abortedCleanly(alreadyClicked: true).text
    ]

    private let annotationOverlay = AnnotationOverlayController()
    private nonisolated(unsafe) var annotationScrollMonitor: Any?
    private let reply = ScreenReplies()
    private let progressOverlay = ExecutionProgressPanelController(presentationEnabled: Controller.floatingProgressPillEnabled)
    private let confirmCapsule = ConfirmCapsuleController()
    private let circlePicker = ScreenCirclePicker()
    private var replyCancellable: AnyCancellable?
    private var interactionCancellable: AnyCancellable?
    private var prefsCancellable: AnyCancellable?
    private var backdropSampleTasks: [CGDirectDisplayID: (id: UUID, task: Task<Void, Never>)] = [:]
    private var latestBackdropSampleRect: [CGDirectDisplayID: CGRect] = [:]
    private var lastBackdropSampleTicks: [CGDirectDisplayID: UInt64] = [:]
    private let backdropAXWatcher = ReplyBackdropAXWatcher()
    private var backdropTickerTask: Task<Void, Never>?
    private var workspaceSpaceObserver: NSObjectProtocol?
    private var circleBoards = [NSValue: AnnotationOverlayController]()
    private let capsuleVisibility = CapsuleVisibilityController.shared
    private var deferredHUDVisible = false
    private var screenObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var workspaceSessionObservers: [NSObjectProtocol] = []
    private var distributedSessionObservers: [NSObjectProtocol] = []
    private var bannerCancellable: AnyCancellable?
    private var dialogueCancellable: AnyCancellable?
    private var pendingCancellable: AnyCancellable?
    private var residentCancellable: AnyCancellable?
    private var phaseCancellable: AnyCancellable?
    private var autoUpdateStateCancellable: AnyCancellable?
    private var autoUpdateIdleCancellable: AnyCancellable?
    private var clampedPointerQuartz: CGPoint?

    /// External screen recording and screen sharing always see AirCue's UI (`sharingType = .readOnly`),
    /// while AirCue's own AI capture excludes the entire AirCue process via `SCContentFilter(excludingApplications: ownApps)`.
    private var shouldHideCapsuleLocally: Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-ui-previews"), idx + 1 < args.count {
            let dir = URL(fileURLWithPath: args[idx + 1], isDirectory: true)
            let sandbox = dir.appendingPathComponent("preview-" + UUID().uuidString, isDirectory: true)
            Vault.setDirectoryForTesting(sandbox)
            state = Session(directory: sandbox, ephemeral: true)
            Task { @MainActor in await self.renderUIPreviews(to: dir) }
            return
        }
        state = Session()
        modelConfig.loadIfNeeded(from: state)

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 400, height: 504)
        let popoverHost = NSHostingController(
            rootView: MenuPopoverView(
                state: state,
                modelConfigVM: modelConfig,
                onInstallUpdate: { [weak self] in _ = self?.installStagedUpdate() }
            )
        )
        popoverHost.sizingOptions = []
        popover.contentViewController = popoverHost

        hud = panel()
        hud.isMovableByWindowBackground = true
        hud.contentView = NSHostingView(rootView: HUD(state: state, voice: state.voice))

        reviewPanel = panel()
        reviewPanel.isMovableByWindowBackground = true
        reviewPanel.contentView = NSHostingView(rootView: ReviewOverlayView(state: state))

        pointer = panel()
        if pointer.windowNumber > 0 {
            PassThroughWindowRegistry.set(pointer.windowNumber, passThrough: true)
        }
        pointer.ignoresMouseEvents = true
        pointer.hasShadow = false
        pointer.animationBehavior = .none
        pointer.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        pointer.setAccessibilityElement(false)
        pointer.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.maximumWindow)) - 1)
        let pointerView = PointerArt(frame: NSRect(x: 0, y: 0, width: 48, height: 48))
        pointer.contentView = pointerView
        displayCursor = DisplayLinkCursor(hostView: pointerView)

        launcher = panel()
        launcher.typing = true
        launcher.isMovableByWindowBackground = true
        launcher.delegate = self
        launcher.onCancel = { [weak self] in self?.cancelLauncher() }

        capsuleVisibility.onVisibilityChanged = { [weak self] _ in
            guard let self, self.shouldHideCapsuleLocally || self.deferredHUDVisible else { return }
            self.applyCapsuleVisibility(hidden: self.shouldHideCapsuleLocally)
        }

        state.onMain = { [weak self] in self?.openMain() }
        state.onHideMain = { [weak self] in
            self?.popover.performClose(nil)
            self?.closeLauncher(restoreFocus: false)
        }
        state.onHUD = { [weak self] in self?.displayStatus() }
        state.onCloseHUD = { [weak self] in
            self?.reserved = nil
            self?.deferredHUDVisible = false
            self?.hud.orderOut(nil)
            self?.progressOverlay.updateAnchorRect(nil)
            self?.syncReviewPanel()
        }
        state.onHighlight = { [weak self] p in
            guard let self else { return }
            if self.displayCursor?.shouldDeferHighlight(at: p) == true { return }
            self.displayCursor?.cancelAsyncGlide()
            self.clampedPointerQuartz = nil
            self.mark(p)
        }
        state.onClearTarget = { [weak self] point, control in
            self?.reserved = OverlayPlacement.protectedArea(
                point, control: control, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height
            )
            self?.avoid(point)
        }
        state.onPulse = { [weak self] in self?.pulse() }
        state.onUnhighlight = { [weak self] in
            guard let self else { return }
            self.displayCursor?.stopAll()
            (self.pointer.contentView as? PointerArt)?.pulse = 1
            // Keep the black rounded pointer globally resident across all Spaces whenever voice is active.
            if self.state.isVoiceResident {
                let pt = self.clampedPointerQuartz
                    ?? self.state.cursorPosition
                    ?? CGEvent(source: nil)?.location
                    ?? CGPoint(x: CGDisplayBounds(CGMainDisplayID()).midX, y: CGDisplayBounds(CGMainDisplayID()).midY)
                self.mark(pt)
                return
            }
            if self.state.busy && self.state.prefs.showIndicator && !self.state.practiceMode {
                let pt = self.clampedPointerQuartz
                    ?? self.state.cursorPosition
                    ?? CGEvent(source: nil)?.location
                    ?? CGPoint(x: CGDisplayBounds(CGMainDisplayID()).midX, y: CGDisplayBounds(CGMainDisplayID()).midY)
                self.mark(pt)
                return
            }
            self.clampedPointerQuartz = nil
            self.pointer.orderOut(nil)
        }
        state.onGlide = { [weak self] from, to, durationMs, stepSystem in
            guard let self, let cursor = self.displayCursor else { return }
            try await cursor.glide(
                from: from,
                to: to,
                durationMs: durationMs,
                reduceMotion: self.state.reduceMotion
            ) { pt in
                if let stepSystem {
                    try stepSystem(pt)
                }
                if self.state.isVoiceResident || self.state.prefs.showIndicator {
                    self.clampedPointerQuartz = nil
                    self.mark(pt)
                }
            }
        }
        state.onAsyncOverlayGlide = { [weak self] from, to, durationMs in
            guard let self else { return }
            self.displayCursor?.startAsyncGlide(
                from: from, to: to, durationMs: durationMs,
                reduceMotion: self.state.reduceMotion
            ) { pt in
                if self.state.isVoiceResident || self.state.prefs.showIndicator {
                    self.clampedPointerQuartz = nil
                    self.mark(pt)
                }
            }
        }
        state.onLauncherClose = { [weak self] in
            self?.closeLauncher(restoreFocus: false)
            if self?.state.listening == true { self?.displayStatus() }
        }
        installScreenReplies()
        annotationOverlay.onActiveMarksRectChanged = { [weak self] rect in
            self?.reply.setAvoidanceRect(rect)
        }
        annotationOverlay.onExpired = { [weak self] in
            self?.removeAnnotationScrollMonitor()
            self?.state.handleAnnotationOverlayExpired()
        }
        state.onAnnotate = { [weak self] items, bounds, ephemeralZeroText in
            guard let self else { return }
            self.annotationOverlay.show(items, in: bounds, ephemeralZeroText: ephemeralZeroText)
            if items.isEmpty {
                self.removeAnnotationScrollMonitor()
            } else {
                self.installAnnotationScrollMonitorIfNeeded()
            }
        }
        state.onApplyDrawing = { [weak self] primitives, bounds, ephemeralZeroText in
            guard let self else { return }
            self.annotationOverlay.apply(primitives, in: bounds, ephemeralZeroText: ephemeralZeroText)
            if self.annotationOverlay.activeMarksUnionRect != nil || !self.state.annotations.isEmpty {
                self.installAnnotationScrollMonitorIfNeeded()
            } else {
                self.removeAnnotationScrollMonitor()
            }
        }
        state.onClearAnnotations = { [weak self] in
            self?.removeAnnotationScrollMonitor()
            self?.annotationOverlay.clear()
        }
        state.onCapsuleVisibilityHint = { reason, active in
            CapsuleVisibilityController.shared.setReason(reason, active: active)
        }
        state.toggleComposer = { [weak self] in self?.toggle() }
        state.onPresentConfirmCapsule = { [weak self] request in
            guard let self else {
                return ConfirmCapsuleDecision(
                    requestID: request.id,
                    generation: request.generation,
                    proceed: false,
                    resolution: .cancelledBySystemEvent
                )
            }
            return await self.confirmCapsule.present(
                request,
                hudFrame: self.hud.isVisible ? self.hud.frame : .zero,
                onBindHotkeysWithDeadline: { [weak self] enabled, deadline, onTab, onEscape in
                    self?.state.keys.setConfirmCapsuleHotkeys(
                        enabled: enabled,
                        deadlineSeconds: deadline,
                        onTab: onTab,
                        onEscape: onEscape
                    )
                }
            )
        }
        state.onConfirmCapsuleSpeechBegan = { [weak self] ticks in
            self?.confirmCapsule.notifySpeechBegan(atTicks: ticks)
        }
        state.onConfirmCapsuleSpeechUpdate = { [weak self] open, partial in
            self?.confirmCapsule.notifySpeechActivityUpdate(
                isSpeechOpen: open,
                hasPartialOrAwaitingTranscript: partial
            )
        }
        state.onConfirmCapsuleVoiceDecision = { [weak self] action in
            self?.confirmCapsule.resolveFromVoice(decision: action) ?? false
        }
        state.onConfirmCapsuleStateQuery = { [weak self] in
            guard let c = self?.confirmCapsule else { return (false, nil, nil, nil) }
            return (c.isActive, c.activePresentedTicks, c.activeVerb, c.activeGeneration)
        }
        state.onConfirmCapsuleCancelForSystem = { [weak self] in
            _ = self?.confirmCapsule.cancelForSystemEvent()
        }
        state.onConfirmCapsulePointerNudgeAside = { [weak self] target in
            self?.nudgePointerAside(from: target)
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenChange()
            }
        }

        accessibilityObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.state.refreshDisplayAccessibility()
            }
        }

        let sessionStopHandler: @Sendable (Notification) -> Void = { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.cancelUrgentOverlaysForSystemEvent()
                }
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.cancelUrgentOverlaysForSystemEvent()
                self.circlePicker.cancel()
                self.progressOverlay.hide()
                self.state.clearAnnotations()
                self.state.clearScreenReplies()
                self.state.replyBackdrop.clear()
                self.stopBackdropRefreshEngine()
                self.cancelAllBackdropSamples()
                if self.state.busy || self.state.listening {
                    self.state.stop("系统锁屏或休眠，已自动停止操作。", show: false)
                }
            }
        }
        workspaceSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.circlePicker.cancel()
            }
        }
        for name in [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification
        ] {
            workspaceSessionObservers.append(
                NSWorkspace.shared.notificationCenter.addObserver(
                    forName: name,
                    object: nil,
                    queue: .main,
                    using: sessionStopHandler
                )
            )
        }
        for name in [
            Notification.Name("com.apple.screenIsLocked"),
            Notification.Name("com.apple.screensaver.didstart")
        ] {
            distributedSessionObservers.append(
                DistributedNotificationCenter.default().addObserver(
                    forName: name,
                    object: nil,
                    queue: .main,
                    using: sessionStopHandler
                )
            )
        }

        bannerCancellable = state.$hudBanner
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] banner in
                guard let self else { return }
                if self.hud.isVisible || !banner.isEmpty {
                    self.displayStatus()
                }
            }

        dialogueCancellable = Publishers.Merge5(
            state.$heard.map { _ in () },
            state.$capsuleIntentTag.map { _ in () },
            state.$slowConnection.map { _ in () },
            state.$result.map { _ in () },
            state.$listening.map { _ in () }
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _ in
            guard let self else { return }
            if self.hud.isVisible || self.state.listening || self.state.busy {
                self.displayStatus()
            }
        }

        pendingCancellable = state.$pending
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncReviewPanel()
            }

        residentCancellable = state.$listening
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] listening in
                self?.syncVoiceResidentPointer(listening: listening)
            }

        phaseCancellable = state.$phase
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                if !self.state.isVoiceResident && !phase.active {
                    self.clampedPointerQuartz = nil
                    self.displayCursor?.stopAll()
                    (self.pointer.contentView as? PointerArt)?.pulse = 1
                    self.pointer.orderOut(nil)
                }
            }

        state.install()
        installMenus()

        AutoUpdater.shared.scheduleBootHealthReceiptIfNeeded()
        AutoUpdater.shared.isIdlePredicate = { [weak self] in
            guard let self else { return false }
            return !self.state.busy
                && !self.state.listening
                && !self.state.testing
                && self.state.pending == nil
                && !self.confirmCapsule.isVisible
                && !self.confirmCapsule.isActive
                && !self.circlePicker.active
                && !(self.popover?.isShown ?? false)
                && !(self.launcher?.isVisible ?? false)
        }
        AutoUpdater.shared.startBackgroundMonitoringIfEligible()
        autoUpdateStateCancellable = AutoUpdater.shared.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.maybeAutoDownloadUpdateIfIdle()
            }
        autoUpdateIdleCancellable = Publishers.Merge5(
            state.$prefs.map(\.autoUpdateAutoInstall).removeDuplicates().map { _ in () },
            state.$phase.map { _ in () },
            state.$listening.map { _ in () },
            state.$testing.map { _ in () },
            state.$pending.map { _ in () }
        )
        .dropFirst()
        .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
        .sink { [weak self] _ in
            self?.maybeAutoDownloadUpdateIfIdle()
        }

        if CommandLine.arguments.contains("--self-test") {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                await self?.runSelfTest()
            }
        } else if let idx = CommandLine.arguments.firstIndex(of: "--run-voice-goal"),
                  idx + 1 < CommandLine.arguments.count {
            let goalText = CommandLine.arguments[idx + 1]
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                await self?.runVoiceGoalTest(goalText)
            }
        }
    }

    private func installScreenReplies() {
        reply.preferredSize = state.prefs.preferredReplySize
        reply.preferredTone = state.prefs.preferredReplyTone
        reply.onPreferenceChanged = { [weak self] size, tone in
            self?.state.updateReplyPreferences(size: size, tone: tone)
        }
        prefsCancellable = state.$prefs
            .dropFirst()
            .sink { [weak self] prefs in
                guard let self else { return }
                if self.reply.preferredSize != prefs.preferredReplySize {
                    self.reply.preferredSize = prefs.preferredReplySize
                }
                if self.reply.preferredTone != prefs.preferredReplyTone {
                    self.reply.applyPersistentTonePreference(prefs.preferredReplyTone, persist: false)
                    if prefs.preferredReplyTone == .automatic {
                        self.sampleAutomaticFramesAfterSwitch()
                    }
                }
                self.syncBackdropRefreshEngine()
            }
        backdropAXWatcher.onRefreshNeeded = { [weak self] clearBackdrop, invalidateCache in
            guard let self, !self.state.practiceMode, !self.state.busy,
                  !self.state.prefs.usesWebRTCVoiceSession || self.state.prefs.allowsWebRTCScreen else { return }
            if invalidateCache {
                self.state.invalidateBackdropShareableCache()
            }
            if clearBackdrop {
                self.state.replyBackdrop.clear()
            }
            self.sampleAutomaticFramesAfterSwitch()
        }
        reply.onClose = { [weak self] id in
            self?.state.dismissScreenReply(manual: true, ifShowing: id)
            self?.syncBackdropRefreshEngine()
        }
        state.isReadingReply = { [weak self] id in
            self?.reply.controller(id)?.reading == true || self?.circlePicker.active == true || self?.state.pending != nil
        }
        state.replyTargets = { [weak self] ticks in self?.reply.targets(at: ticks) ?? [] }
        state.onKeepReply = { [weak self] id in self?.reply.keep(id) == true }
        state.onRemoveReply = { [weak self] id in
            self?.reply.dismiss(id)
            self?.syncBackdropRefreshEngine()
        }
        state.onClearReplies = { [weak self] in
            self?.reply.hide()
            self?.syncBackdropRefreshEngine()
        }
        state.onClearUnpinnedReplies = { [weak self] in
            self?.reply.clearUnpinned()
            self?.syncBackdropRefreshEngine()
        }
        state.onShowReply = { [weak self] _, _, _, ephemeral in
            self?.displayScreenReply(ephemeral: ephemeral)
        }
        reply.onDragStart = { [weak self] rect in
            self?.requestBackdropSample(for: rect, afterAppSwitch: false)
        }
        reply.onDragged = { [weak self] in self?.state.resetReplyDirection() }
        reply.onDragEnded = { [weak self] in
            guard let self else { return }
            self.state.notifyReplyDragEnded()
            self.sampleAutomaticFramesAfterSwitch()
            self.syncBackdropRefreshEngine()
        }
        state.onPreparePointerTarget = { [weak self] quartzRect in
            guard let self else { return false }
            return self.reply.prepareForPointerTarget(self.appKitRect(quartzRect))
        }
        state.onMoveReply = { [weak self] id, step in
            guard let self, let controller = self.reply.controller(id) else { return false }
            return controller.nudgeOutcome(by: step, avoiding: self.reply.siblingFrame(of: id)) == .moved
        }
        state.onNudgeReply = { [weak self] id, step in
            guard let self, let controller = self.reply.controller(id) else { return .unavailable }
            return controller.nudgeOutcome(by: step, avoiding: self.reply.siblingFrame(of: id))
        }
        state.onMoveReplyAnchor = { [weak self] id, anchor in
            guard let self, let controller = self.reply.controller(id) else { return .unavailable }
            return controller.moveToAnchor(anchor, avoiding: self.reply.siblingFrame(of: id))
        }
        state.onMoveReplyPoint = { [weak self] id, pt in
            guard let self, let controller = self.reply.controller(id) else { return .unavailable }
            return controller.moveToScreenPoint(pt)
        }
        state.onExecutionCue = { [weak self] cue, forceReplace in
            guard let self else { return }
            if Self.floatingProgressPillEnabled {
                let anchor = self.hud.isVisible ? self.hud.frame : nil
                self.progressOverlay.show(cue, anchorRect: anchor, forceReplace: forceReplace)
                return
            }
            guard self.isCriticalSafetyCue(cue),
                  cue.isSafeForOBSDisplay,
                  let cleanText = ExecutionCue.sanitized(
                      cue.text,
                      kind: cue.kind,
                      isEphemeralSurface: self.progressOverlay.isEphemeralSurface,
                      isStructuredTemplate: cue.isStructuredTemplate
                  ) else {
                return
            }
            let dismissMs = cue.autoDismissMs ?? 1600
            self.state.showBanner(cleanText, durationMs: dismissMs)
        }
        state.onCancelPendingExecutionCue = { [weak self] kind in
            self?.progressOverlay.cancelPending(ifKind: kind)
        }
        state.onHideExecutionCue = { [weak self] in
            self?.progressOverlay.hide()
        }
        state.onExecutionEphemeralSurfaceChanged = { [weak self] isEphemeral in
            self?.progressOverlay.setEphemeralSurface(isEphemeral)
        }
        state.onResizeReply = { [weak self] id, step in
            guard let self, let controller = self.reply.controller(id) else { return false }
            return controller.resize(by: step, beside: self.reply.siblingFrame(of: id))
        }
        state.onSetReplySize = { [weak self] id, size in
            guard let self, let controller = self.reply.controller(id) else { return false }
            return controller.setSize(size, beside: self.reply.siblingFrame(of: id))
        }
        state.onResetReplySize = { [weak self] id in
            guard let self, let controller = self.reply.controller(id) else { return false }
            return controller.resetSize(beside: self.reply.siblingFrame(of: id))
        }
        state.onTintReply = { [weak self] id, tone in
            guard let self, let item = self.reply.controller(id) else { return false }
            item.tint(tone, persist: false)
            self.syncBackdropRefreshEngine()
            if tone == .automatic {
                self.sampleAutomaticFramesAfterSwitch()
            }
            return true
        }
        state.onPersistentReplyTone = { [weak self] tone in
            guard let self else { return }
            self.state.updateReplyPreferences(size: self.state.prefs.preferredReplySize, tone: tone)
            if self.reply.preferredTone != tone || self.reply.hasActivePanelWithDifferentTone(tone) {
                self.reply.applyPersistentTonePreference(tone, persist: false)
                if tone == .automatic {
                    self.sampleAutomaticFramesAfterSwitch()
                }
                self.syncBackdropRefreshEngine()
            }
        }
        reply.backdropTone = { [weak self] rect, previous in
            guard let self, !self.state.practiceMode,
                  !self.state.prefs.usesWebRTCVoiceSession || self.state.prefs.allowsWebRTCScreen else { return nil }
            // AppKit and Quartz use opposite vertical axes about the primary screen.
            return self.state.replyBackdrop.tone(under: self.appKitRect(rect), previous: previous)
        }
        reply.needsBackdropRefresh = { [weak self] rect in
            guard let self else { return false }
            return self.state.replyBackdrop.needsRefresh(for: self.appKitRect(rect))
        }
        reply.onNeedBackdropSample = { [weak self] rect in
            self?.requestBackdropSample(for: rect, afterAppSwitch: false)
        }
        state.replyBackdrop.observe { [weak self] in
            if self?.reply.frame != nil { self?.reply.refreshTone(allowSample: false) }
        }
        state.onCircleRequest = { [weak self] in
            guard let self, self.state.canCircle else { return }
            self.popover.performClose(nil)
            self.circlePicker.begin()
        }
        reply.onRead = { [weak self] id in self?.state.noteReplyInteraction(id) }
        state.onCancelCircle = { [weak self] in self?.circlePicker.cancel() }
        state.onClearCircles = { [weak self] in
            guard let self else { return }
            self.circleBoards.values.forEach { $0.clear() }
            self.circleBoards.removeAll()
        }
        circlePicker.onSelection = { [weak self] id, rect, screen in
            guard let self, self.state.canCircle else { return }
            let key = NSValue(rect: screen)
            let board = self.circleBoards[key] ?? AnnotationOverlayController()
            self.circleBoards[key] = board
            board.onExpired = { [weak self, weak board] in
                guard let self, let board, self.circleBoards[key] === board else { return }
                self.circleBoards[key] = nil
                self.state.hasManualCircles = !self.circleBoards.isEmpty
            }
            board.addCircle(id, rect: rect, on: screen)
            self.state.hasManualCircles = true
            self.reply.avoid(self.appKitRect(rect))
        }
        // Coalesce bursts without adding an await, network request or screen
        // capture to the planner, voice or input path.
        replyCancellable = state.$bubbleReply
            .dropFirst()
            .throttle(for: .milliseconds(32), scheduler: RunLoop.main, latest: true)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.displayScreenReply() }
        interactionCancellable = Publishers.CombineLatest4(state.$phase, state.$pending, state.$practiceMode, state.$passiveExecution)
            .dropFirst()
            .sink { [weak self] phase, pending, practice, passive in
                guard let self else { return }
                let canCircle = Session.allowsCircle(phase, pending: pending, practice: practice)
                if !canCircle { self.circlePicker.cancel() }
                if practice {
                    self.cancelAllBackdropSamples()
                    self.reply.hide()
                }
                let mode: ReplyInteractionMode
                if pending != nil || practice {
                    mode = .hidden
                } else if phase == .executing && passive == nil {
                    mode = .passThrough
                } else {
                    mode = .interactive
                }
                self.reply.setInteractionMode(mode)
                self.progressOverlay.setSuspended(pending != nil || practice)
                self.syncBackdropRefreshEngine()
            }
    }

    private var shouldRunAdaptiveBackdropRefresh: Bool {
        !reply.automaticFrames.isEmpty
            && !state.busy
            && !state.practiceMode
            && (!state.prefs.usesWebRTCVoiceSession || state.prefs.allowsWebRTCScreen)
    }

    private func syncBackdropRefreshEngine() {
        let shouldRun = shouldRunAdaptiveBackdropRefresh
        backdropAXWatcher.setActive(shouldRun)
        if !shouldRun {
            backdropTickerTask?.cancel()
            backdropTickerTask = nil
            return
        }
        guard backdropTickerTask == nil else { return }
        backdropTickerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(750))
                } catch {
                    break
                }
                guard let self, !Task.isCancelled else { break }
                guard self.shouldRunAdaptiveBackdropRefresh else { break }
                var seenDisplays = Set<CGDirectDisplayID>()
                for frame in self.reply.automaticFrames {
                    let quartzRect = self.appKitRect(frame)
                    guard let displayID = self.displayID(forQuartzRect: quartzRect),
                          seenDisplays.insert(displayID).inserted else { continue }
                    await self.state.sampleReplyBackdropIfNeeded(for: quartzRect, force: true)
                    guard !Task.isCancelled, self.shouldRunAdaptiveBackdropRefresh else { break }
                    self.lastBackdropSampleTicks[displayID] = DispatchTime.now().uptimeNanoseconds
                }
                if !Task.isCancelled, self.reply.frame != nil {
                    self.reply.refreshTone(allowSample: false)
                }
            }
            if let self {
                self.backdropTickerTask = nil
                if !self.shouldRunAdaptiveBackdropRefresh {
                    self.backdropAXWatcher.setActive(false)
                }
            }
        }
    }

    private func stopBackdropRefreshEngine() {
        backdropTickerTask?.cancel()
        backdropTickerTask = nil
        backdropAXWatcher.setActive(false)
    }

    private func displayID(forQuartzRect quartzRect: CGRect) -> CGDirectDisplayID? {
        guard !quartzRect.isNull, !quartzRect.isEmpty,
              quartzRect.minX.isFinite, quartzRect.minY.isFinite,
              quartzRect.maxX.isFinite, quartzRect.maxY.isFinite else { return nil }
        let mid = CGPoint(x: quartzRect.midX, y: quartzRect.midY)
        var id: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(mid, 1, &id, &count) == .success, count > 0 else { return nil }
        return id
    }

    private func cancelAllBackdropSamples() {
        backdropSampleTasks.values.forEach { $0.task.cancel() }
        backdropSampleTasks.removeAll()
        latestBackdropSampleRect.removeAll()
    }

    private func sampleAutomaticFramesAfterSwitch() {
        var seenDisplays = Set<CGDirectDisplayID>()
        for frame in reply.automaticFrames {
            let quartzRect = appKitRect(frame)
            guard let displayID = displayID(forQuartzRect: quartzRect),
                  seenDisplays.insert(displayID).inserted else { continue }
            requestBackdropSample(for: frame, afterAppSwitch: true)
        }
    }

    private func requestBackdropSample(for rect: CGRect, afterAppSwitch: Bool = false) {
        guard !state.practiceMode,
              !state.prefs.usesWebRTCVoiceSession || state.prefs.allowsWebRTCScreen else { return }
        let quartzRect = appKitRect(rect)
        guard let displayID = displayID(forQuartzRect: quartzRect) else { return }
        latestBackdropSampleRect[displayID] = quartzRect
        if !afterAppSwitch, backdropSampleTasks[displayID] != nil { return }
        let previous = backdropSampleTasks[displayID]?.task
        if afterAppSwitch { previous?.cancel() }
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.backdropSampleTasks[displayID]?.id == token {
                    self?.backdropSampleTasks[displayID] = nil
                }
            }
            if afterAppSwitch {
                _ = await previous?.result
                guard let self, !Task.isCancelled else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                let last = self.lastBackdropSampleTicks[displayID] ?? 0
                let elapsed = now >= last ? (now - last) : 0
                let remainingFrom260ms: UInt64 = (last > 0 && elapsed < 260_000_000) ? (260_000_000 - elapsed) : 0
                let delayNs = max(160_000_000, remainingFrom260ms)
                try? await Task.sleep(for: .nanoseconds(Int64(delayNs)))
            } else {
                guard let self, !Task.isCancelled else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                let last = self.lastBackdropSampleTicks[displayID] ?? 0
                let elapsed = now >= last ? (now - last) : 0
                if last > 0 && elapsed < 260_000_000 {
                    let delayNs = 260_000_000 - elapsed
                    try? await Task.sleep(for: .nanoseconds(Int64(delayNs)))
                }
            }
            guard let self, !Task.isCancelled,
                  !self.state.practiceMode,
                  !self.state.prefs.usesWebRTCVoiceSession || self.state.prefs.allowsWebRTCScreen else { return }
            let targetRect = self.latestBackdropSampleRect[displayID] ?? quartzRect
            await self.state.sampleReplyBackdropIfNeeded(for: targetRect, force: afterAppSwitch)
            guard !Task.isCancelled else { return }
            self.lastBackdropSampleTicks[displayID] = DispatchTime.now().uptimeNanoseconds
            if self.backdropSampleTasks[displayID]?.id == token {
                self.backdropSampleTasks[displayID] = nil
            }
            guard self.reply.frame != nil else { return }
            self.reply.refreshTone(allowSample: false)
        }
        backdropSampleTasks[displayID] = (token, task)
    }

    private func appKitRect(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: CGDisplayBounds(CGMainDisplayID()).height - rect.maxY,
               width: rect.width, height: rect.height)
    }

    private func displayScreenReply(ephemeral: Bool? = nil) {
        let value = state.bubbleReply.trimmed
        guard !value.isEmpty, !state.practiceMode else { return }
        let targets = state.annotations.reversed().map { appKitRect($0.rect) }
        let target = targets.first
        let point = target.map { CGPoint(x: $0.midX, y: $0.midY) } ?? NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main else { return }
        let occupied = targets + [reserved, hud.isVisible ? hud.frame : nil,
                        pointer.isVisible ? pointer.frame : nil, launcher.isVisible ? launcher.frame : nil]
            .compactMap { $0 }
        reply.show(value, id: state.replyRevision, on: screen, avoiding: occupied,
                   color: state.replyColor, hasTarget: target != nil,
                   ephemeral: ephemeral ?? state.replyIsEphemeral)
        syncBackdropRefreshEngine()
    }

    private func panel() -> Panel {
        let p = Panel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        // Visible to external screen recording / sharing; AI's own capture excludes AirCue via SCContentFilter(excludingApplications: ownApps).
        p.sharingType = .readOnly
        p.backgroundColor = .clear
        p.isOpaque = false
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.hasShadow = true
        p.isFloatingPanel = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        return p
    }

    private var visible: NSRect {
        (NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1000, height: 760)
    }

    private func handleScreenChange() {
        circlePicker.cancel()
        state.invalidateBackdropShareableCache()
        state.replyBackdrop.clear()
        cancelAllBackdropSamples()
        state.clearAnnotations()
        reply.screensChanged()
        sampleAutomaticFramesAfterSwitch()
        syncBackdropRefreshEngine()
        if hud.isVisible { displayStatus() }
        if launcher.isVisible {
            let r = visible
            launcher.setFrame(NSRect(x: r.midX - 220, y: r.maxY - 12 - 46, width: 440, height: 46), display: true)
        }
        if reviewPanel.isVisible {
            syncReviewPanel()
        }
        if pointer.isVisible {
            let screens = NSScreen.screens.map(\.visibleFrame)
            let clamped = OverlayPlacement.clampedOrigin(for: pointer.frame.origin, size: pointer.frame.size, screens: screens)
            pointer.setFrameOrigin(clamped)
            let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
            let clampedTipCocoa = NSPoint(
                x: clamped.x + PointerArt.tip.x,
                y: clamped.y + (pointer.frame.height - PointerArt.tip.y)
            )
            let clampedQuartz = CGPoint(x: clampedTipCocoa.x, y: primaryHeight - clampedTipCocoa.y)
            clampedPointerQuartz = clampedQuartz
            state.setCursorPosition(clampedQuartz)
        }
    }

    @objc func openMain() {
        if !state.busy && !state.listening {
            hud.orderOut(nil)
            progressOverlay.updateAnchorRect(nil)
        }
        closeLauncher(restoreFocus: false)
        syncReviewPanel()
        guard let button = status?.button else { return }
        state.permissions()
        popover.contentSize = NSSize(width: 400, height: 504)
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.sharingType = .readOnly
        popover.contentViewController?.view.window?.makeKey()
    }

    @objc private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            openMain()
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let showQuickMenu = event?.type == .rightMouseUp ||
            (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        if showQuickMenu {
            popover.performClose(nil)
            if let status {
                status.menu = buildQuickMenu()
                sender.performClick(nil)
                status.menu = nil
            }
        } else {
            togglePopover()
        }
    }

    func popoverDidClose(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.maybeAutoDownloadUpdateIfIdle()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === launcher, launcher.isVisible else { return }
        closeLauncher(restoreFocus: false)
        if state.listening || state.busy {
            displayStatus()
        }
    }

    @objc func toggle() {
        circlePicker.cancel()
        if launcher.isVisible {
            cancelLauncher()
            return
        }
        guard !shouldHideCapsuleLocally else { return }
        popover.performClose(nil)
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            priorApp = front
        } else {
            priorApp = nil
        }
        state.selectedID = state.activeID()
        state.refreshApps()
        let r = visible
        launcher.contentView = NSHostingView(
            rootView: Launcher(state: state) { [weak self] in self?.cancelLauncher() }
        )
        hud.orderOut(nil)
        progressOverlay.updateAnchorRect(nil)
        state.setLauncherActive(true)
        launcher.alphaValue = 1
        launcher.setFrame(NSRect(x: r.midX - 220, y: r.maxY - 12 - 46, width: 440, height: 46), display: true)
        reply.avoid(launcher.frame)
        launcher.makeKeyAndOrderFront(nil)
    }

    private func cancelLauncher() {
        closeLauncher(restoreFocus: true)
        if state.listening || state.busy {
            displayStatus()
        }
    }

    private func closeLauncher(restoreFocus: Bool) {
        let wasVisible = launcher.isVisible
        launcher.alphaValue = 0
        launcher.orderOut(nil)
        state.setLauncherActive(false)
        let appToRestore = priorApp
        priorApp = nil
        if restoreFocus, wasVisible, let appToRestore, !appToRestore.isTerminated {
            appToRestore.activate(options: [])
        }
        maybeAutoDownloadUpdateIfIdle()
    }

    private func applyCapsuleVisibility(hidden: Bool) {
        if hidden {
            if hud.isVisible || state.busy || state.listening {
                deferredHUDVisible = true
            }
            dismiss?.cancel()
            hud.alphaValue = 0
            hud.orderOut(nil)
            progressOverlay.updateAnchorRect(nil)
            if launcher.isVisible {
                closeLauncher(restoreFocus: false)
            } else {
                launcher.alphaValue = 0
                launcher.orderOut(nil)
            }
        } else {
            guard !launcher.isVisible else { return }
            hud.alphaValue = 1
            launcher.alphaValue = 1
            if deferredHUDVisible || state.busy || state.listening {
                deferredHUDVisible = false
                displayStatus()
            }
        }
    }

    private func syncReviewPanel() {
        if state.pending != nil && !state.practiceMode {
            // The interaction subscription temporarily orders the reply out.
            // Keep the drag anchor and the in-progress text until review ends.
            let r = (reviewPanel.isVisible ? reviewPanel.screen?.visibleFrame : nil) ?? visible
            let frame = OverlayPlacement.reviewPanelFrame(visible: r, size: NSSize(width: 416, height: 438))
            reviewPanel.setFrame(frame, display: true)
            reviewPanel.alphaValue = 1
            reviewPanel.orderFrontRegardless()
        } else {
            if reviewPanel.isVisible { displayScreenReply() }
            reviewPanel.orderOut(nil)
        }
    }

    private func syncVoiceResidentPointer(listening: Bool) {
        if listening || state.isVoiceResident {
            let pt = clampedPointerQuartz
                ?? state.cursorPosition
                ?? CGEvent(source: nil)?.location
                ?? CGPoint(x: CGDisplayBounds(CGMainDisplayID()).midX, y: CGDisplayBounds(CGMainDisplayID()).midY)
            mark(pt)
        } else if !state.busy {
            clampedPointerQuartz = nil
            displayCursor?.stopAll()
            (pointer.contentView as? PointerArt)?.pulse = 1
            pointer.orderOut(nil)
        }
    }

    private func displayStatus() {
        guard !launcher.isVisible else { return }
        dismiss?.cancel()
        syncReviewPanel()

        if shouldHideCapsuleLocally {
            deferredHUDVisible = true
            hud.alphaValue = 0
            hud.orderOut(nil)
            progressOverlay.updateAnchorRect(nil)
            return
        }

        deferredHUDVisible = false
        hud.alphaValue = 1
        if !hud.isVisible { reserved = nil }
        let r = (hud.isVisible ? hud.screen?.visibleFrame : nil) ?? visible
        let size = HUD.preferredSize(for: state)
        let occupied = [reserved, pointer.isVisible ? pointer.frame : nil].compactMap { $0 }
        let position = OverlayPlacement.frame(visible: r, size: size, current: hud.isVisible ? hud.frame : nil, avoiding: occupied)
        if !hud.isVisible || hud.frame != position {
            hud.setFrame(position, display: true)
        }
        hud.orderFrontRegardless()
        progressOverlay.updateAnchorRect(hud.frame)
        if !state.busy && !state.listening && state.hudBanner.isEmpty {
            dismiss = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                self?.hud.orderOut(nil)
                self?.progressOverlay.updateAnchorRect(nil)
            }
        }
    }

    private func avoid(_ p: CGPoint) {
        guard hud.isVisible || reply.frame != nil else { return }
        let pt = DesktopCapture.appKitPoint(p)
        let marker = NSRect(x: pt.x - 28, y: pt.y - 38, width: 66, height: 66)
        if let reserved { reply.avoid(reserved) }
        reply.avoid(marker)
        guard hud.isVisible else { return }
        let collision = [reserved, marker].compactMap { $0 }
        guard collision.contains(where: { hud.frame.intersects($0) }) else { return }
        let position = OverlayPlacement.frame(
            visible: hud.screen?.visibleFrame ?? visible,
            size: hud.frame.size,
            current: hud.frame,
            avoiding: collision
        )
        hud.setFrameOrigin(position.origin)
        progressOverlay.updateAnchorRect(hud.frame)
    }

    private func isCriticalSafetyCue(_ cue: ExecutionCue) -> Bool {
        cue.kind == .mouseTakeover || Self.abortedCleanlyCueTexts.contains(cue.text)
    }

    private func cancelUrgentOverlaysForSystemEvent() {
        _ = confirmCapsule.cancelForSystemEvent()
        state.keys.setConfirmCapsuleHotkeys(enabled: false)
        state.showBanner("")
    }

    private func maybeAutoDownloadUpdateIfIdle() {
        guard state.prefs.autoUpdateAutoInstall,
              case .available(let manifest) = AutoUpdater.shared.state,
              AutoUpdater.shared.eligibility.isEnabled,
              (AutoUpdater.shared.isIdlePredicate?() ?? false) else {
            return
        }
        AutoUpdater.shared.downloadAndStage(manifest)
    }

    private func closedRectContains(_ rect: CGRect, point: CGPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }

    private func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = point.x < rect.minX ? rect.minX - point.x : (point.x > rect.maxX ? point.x - rect.maxX : 0)
        let dy = point.y < rect.minY ? rect.minY - point.y : (point.y > rect.maxY ? point.y - rect.maxY : 0)
        return dx * dx + dy * dy
    }

    private func screenForQuartzPoint(_ p: CGPoint) -> NSScreen? {
        let appKitPt = DesktopCapture.appKitPoint(p)
        if let exact = NSScreen.screens.first(where: { closedRectContains($0.frame, point: appKitPt) }) {
            return exact
        }
        if let nearest = NSScreen.screens.min(by: {
            distanceSquared(from: appKitPt, to: $0.frame) < distanceSquared(from: appKitPt, to: $1.frame)
        }) {
            return nearest
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func roundToBackingScale(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        let s = scale > 0 ? scale : 1.0
        return (value * s).rounded() / s
    }

    private func nudgePointerAside(from targetQuartz: CGPoint) {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let screen = screenForQuartzPoint(targetQuartz)
        let screenFrame = screen?.frame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let quartzBounds = CGRect(
            x: screenFrame.minX,
            y: primaryHeight - screenFrame.maxY,
            width: screenFrame.width,
            height: screenFrame.height
        ).insetBy(dx: 2, dy: 2)
        let candidates: [(CGFloat, CGFloat)] = [(20, 20), (-20, 20), (20, -20), (-20, -20)]
        var chosen = targetQuartz
        for (dx, dy) in candidates {
            let clamped = CGPoint(
                x: min(max(targetQuartz.x + dx, quartzBounds.minX), quartzBounds.maxX),
                y: min(max(targetQuartz.y + dy, quartzBounds.minY), quartzBounds.maxY)
            )
            if hypot(clamped.x - targetQuartz.x, clamped.y - targetQuartz.y) >= 12 {
                chosen = clamped
                break
            }
        }
        guard hypot(chosen.x - targetQuartz.x, chosen.y - targetQuartz.y) >= 1 else { return }
        let start = clampedPointerQuartz ?? targetQuartz
        clampedPointerQuartz = chosen
        state.setCursorPosition(chosen)
        guard pointer.isVisible || state.isVoiceResident || state.prefs.showIndicator else { return }
        displayCursor?.startAsyncGlide(
            from: start,
            to: chosen,
            durationMs: 180,
            reduceMotion: state.reduceMotion,
            nudgeSourceTarget: targetQuartz
        ) { [weak self] pt in
            guard let self else { return }
            if self.pointer.isVisible || self.state.isVoiceResident || self.state.prefs.showIndicator {
                self.mark(pt)
            }
        }
    }

    private func mark(_ p: CGPoint) {
        avoid(p)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let scale = screenForQuartzPoint(p)?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1.0
        let tipX = roundToBackingScale(p.x, scale: scale)
        let tipY = roundToBackingScale(primaryHeight - p.y, scale: scale)
        var r = NSRect(
            x: tipX - PointerArt.tip.x,
            y: tipY - (48 - PointerArt.tip.y),
            width: 48,
            height: 48
        )
        let screens = NSScreen.screens.map(\.frame)
        if !screens.isEmpty, !screens.contains(where: { closedRectContains($0, point: NSPoint(x: tipX, y: tipY)) }) {
            r.origin = OverlayPlacement.clampedOrigin(for: r.origin, size: r.size, screens: screens)
        }
        if pointer.isVisible {
            pointer.setFrameOrigin(r.origin)
        } else {
            pointer.setFrame(r, display: true)
            pointer.orderFrontRegardless()
        }
        if pointer.windowNumber > 0 {
            PassThroughWindowRegistry.set(pointer.windowNumber, passThrough: true)
        }
    }

    private func pulse() {
        displayCursor?.startPulse(reduceMotion: state.reduceMotion) { [weak self] progress in
            (self?.pointer.contentView as? PointerArt)?.pulse = progress
        }
    }

    @objc private func listen() { state.startVoice(global: true) }
    @objc private func openModelConfig() {
        modelConfig.channelTab = .overview
        state.page = .settings
        openMain()
    }
    @objc private func switchProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, !modelConfig.hasChanges else { return }
        modelConfig.switchProfile(name, in: state)
        if modelConfig.feedback?.isPositive == false { openModelConfig() }
    }

    @objc private func openPermissionGuide() {
        state.page = .access
        openMain()
    }

    @objc private func checkForUpdatesAction() {
        AutoUpdater.shared.checkForUpdatesManually()
    }

    @objc private func installStagedUpdateAction() {
        _ = installStagedUpdate()
    }

    @discardableResult
    private func installStagedUpdate() -> Bool {
        AutoUpdater.shared.installStagedUpdateAndRelaunch(flushWAL: { [weak self] in
            guard let self else { return }
            if self.state.busy || self.state.listening {
                self.state.stop("正在重启以完成更新…", show: false)
            }
            self.state.flushStorageForUpdate()
        })
    }

    private func quickMenuUpdateItemDescriptor() -> (title: String, selector: Selector?)? {
        guard AutoUpdater.shared.eligibility.isEnabled else { return nil }
        switch AutoUpdater.shared.state {
        case .disabled:
            return nil
        case .readyToInstall(let staged):
            return ("重启更新至 v\(staged.candidateVersion)…", #selector(installStagedUpdateAction))
        case .available(let manifest):
            return ("发现新版本 v\(manifest.version)…", #selector(openMain))
        case .checking:
            return ("正在检查更新…", nil)
        case .downloading(let version, let progress):
            return ("正在下载 v\(version) (\(Int(max(0, min(1, progress)) * 100))%)…", nil)
        case .verifying(let version):
            return ("正在校验 v\(version)…", nil)
        case .idle, .upToDate, .rolledBackNotice, .failed:
            return ("检查更新…", #selector(checkForUpdatesAction))
        }
    }

    private func buildQuickMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ selector: Selector) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("开始/停止语音", #selector(listen))
        add("模型方案…", #selector(openModelConfig))
        if !state.prefs.otherProfiles.isEmpty {
            let profiles = NSMenu()
            profiles.autoenablesItems = false
            let active = profiles.addItem(withTitle: state.prefs.profileTitle, action: nil, keyEquivalent: "")
            active.state = .on
            active.isEnabled = false
            for profile in state.prefs.otherProfiles {
                let item = profiles.addItem(withTitle: profile.name, action: #selector(switchProfile(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = profile.name
                item.isEnabled = !state.busy && !state.listening && !state.testing && !modelConfig.hasChanges
            }
            menu.addItem(withTitle: "切换方案", action: nil, keyEquivalent: "").submenu = profiles
        }
        add("权限引导", #selector(openPermissionGuide))
        if let update = quickMenuUpdateItemDescriptor() {
            if let selector = update.selector {
                add(update.title, selector)
            } else {
                let item = NSMenuItem(title: update.title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "退出 AirCue", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return menu
    }

    private func menuBarImage() -> NSImage {
        if let url = Bundle.main.url(forResource: "AirCueMenuBar", withExtension: "svg"),
           let svg = NSImage(contentsOf: url) {
            svg.size = NSSize(width: 18, height: 18)
            svg.isTemplate = true
            return svg
        }
        let fallback = NSImage(systemSymbolName: "cursorarrow.motionlines", accessibilityDescription: "AirCue")
            ?? NSImage(size: NSSize(width: 18, height: 18))
        fallback.isTemplate = true
        return fallback
    }

    private func installMenus() {
        let bar = NSMenu()
        let root = bar.addItem(withTitle: "AirCue", action: nil, keyEquivalent: "")
        let app = NSMenu(title: "AirCue")
        app.addItem(withTitle: "退出 AirCue", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        root.submenu = app
        let edit = NSMenu(title: "编辑")
        for (title, action, key) in [
            ("撤销", "undo:", "z"),
            ("剪切", "cut:", "x"),
            ("拷贝", "copy:", "c"),
            ("粘贴", "paste:", "v"),
            ("全选", "selectAll:", "a")
        ] {
            edit.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        bar.addItem(withTitle: "编辑", action: nil, keyEquivalent: "").submenu = edit
        NSApp.mainMenu = bar

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let btn = item.button {
            btn.image = menuBarImage()
            btn.toolTip = "AirCue · 左键打开 / 右键菜单"
            btn.target = self
            btn.action = #selector(statusItemClicked(_:))
            btn.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        status = item
    }

    private func installAnnotationScrollMonitorIfNeeded() {
        guard annotationScrollMonitor == nil else { return }
        annotationScrollMonitor = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let delta = abs(event.scrollingDeltaY) + abs(event.scrollingDeltaX)
            let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 6.0 : 1.0
            guard delta >= threshold else { return }
            let mouse = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.annotationScrollMonitor != nil else { return }
                guard !self.isPointInsideAirCueReadableWindow(mouse) else { return }
                self.state.clearAnnotations()
            }
        }
    }

    private func removeAnnotationScrollMonitor() {
        guard let monitor = annotationScrollMonitor else { return }
        annotationScrollMonitor = nil
        NSEvent.removeMonitor(monitor)
    }

    private func isPointInsideAirCueReadableWindow(_ point: NSPoint) -> Bool {
        if let frame = reply.latest.frame, frame.contains(point) { return true }
        if let frame = reply.earlier?.frame, frame.contains(point) { return true }
        if popover?.isShown == true,
           let frame = popover.contentViewController?.view.window?.frame,
           frame.contains(point) { return true }
        if reviewPanel?.isVisible == true, reviewPanel.frame.contains(point) { return true }
        if confirmCapsule.isVisible,
           confirmCapsule.windowNumber > 0,
           confirmCapsule.containsScreenPoint(point) { return true }
        if hud?.isVisible == true, hud.frame.contains(point) { return true }
        if launcher?.isVisible == true, launcher.frame.contains(point) { return true }
        return false
    }

    deinit {
        if let monitor = annotationScrollMonitor {
            annotationScrollMonitor = nil
            NSEvent.removeMonitor(monitor)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        _ = confirmCapsule.cancelForSystemEvent()
        state.keys.setConfirmCapsuleHotkeys(enabled: false)
        AutoUpdater.shared.markCleanQuit()
        autoUpdateStateCancellable?.cancel()
        autoUpdateIdleCancellable?.cancel()
        replyCancellable?.cancel()
        interactionCancellable?.cancel()
        prefsCancellable?.cancel()
        backdropAXWatcher.stopAll()
        stopBackdropRefreshEngine()
        cancelAllBackdropSamples()
        circlePicker.cancel()
        circleBoards.values.forEach { $0.clear() }
        circleBoards.removeAll()
        reply.hide()
        progressOverlay.hide()
        bannerCancellable?.cancel()
        state.showBanner("")
        dialogueCancellable?.cancel()
        pendingCancellable?.cancel()
        residentCancellable?.cancel()
        phaseCancellable?.cancel()
        removeAnnotationScrollMonitor()
        annotationOverlay.clear()
        if let p = pointer, p.windowNumber > 0 {
            PassThroughWindowRegistry.set(p.windowNumber, passThrough: false)
        }
        displayCursor?.stopAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        if let workspaceSpaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceSpaceObserver) }
        for obs in workspaceSessionObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        workspaceSessionObservers.removeAll()
        for obs in distributedSessionObservers { DistributedNotificationCenter.default().removeObserver(obs) }
        distributedSessionObservers.removeAll()
        state.tearDown()
    }

    private func logTest(_ message: String) {
        print(message.redactedForLog)
        fflush(stdout)
    }

    private func waitUntil(timeoutSec: Double, _ predicate: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSec)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return predicate()
    }

    private func runVoiceGoalTest(_ goal: String) async {
        func logLine(_ msg: String) { print(msg.redactedForLog); fflush(stdout) }
        func waitUntil(timeoutSec: Double, _ cond: @escaping @MainActor () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeoutSec)
            while Date() < deadline {
                if cond() { return true }
                try? await Task.sleep(for: .milliseconds(60))
            }
            return cond()
        }
        let t0 = Date()
        if state.prefs.usesWebRTCVoiceSession {
            state.startVoice(global: true)
            let up = await waitUntil(timeoutSec: 15) {
                self.state.webrtc.isConnected && self.state.listening && self.state.phase == .idle
            }
            guard up else {
                logLine("VOICE-GOAL FAIL: WebRTC did not connect: phase=\(state.phase) flash=\(state.flash.redactedForLog)")
                exit(1)
            }
            logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] WebRTC Dual-Channel Ready (300ms VAD + live stash)")
        } else {
            state.refreshApps()
            state.listening = true
            state.showResidentPointerIfNeeded()
            logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] WS Streaming ASR + HTTP Vision Brain (\(state.prefs.model)) Ready")
        }
        var deltas = [String]()
        var cur = goal.startIndex
        while cur < goal.endIndex {
            let next = goal.index(cur, offsetBy: 3, limitedBy: goal.endIndex) ?? goal.endIndex
            deltas.append(String(goal[cur..<next]))
            cur = next
        }
        var firstBusyLogged = false
        let monitor = Task { @MainActor in
            while !Task.isCancelled {
                if self.state.busy && !firstBusyLogged {
                    firstBusyLogged = true
                    logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] >>> FIRST ACTION STARTED (activeGoal=\(self.state.activeGoal.redactedForLog)) WHILE USER STILL SPEAKING!")
                }
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
        if state.prefs.usesWebRTCVoiceSession {
            await state.webrtc.injectTestTranscript(deltas: deltas, final: goal, chunkDelayMs: 260)
        } else {
            var wsCursor = TranscriptCursor()
            var cumulative = ""
            for chunk in deltas {
                cumulative += chunk
                self.state.voice.onPartial?(cumulative)
                let ready = wsCursor.update(SpeechPacket(text: cumulative, parts: [], last: false), settled: false)
                for line in ready where !line.trimmed.isEmpty {
                    self.state.voice.onResult?(line)
                }
                if let tail = wsCursor.livePartial {
                    self.state.voice.onUncommittedPartial?(tail)
                }
                try? await Task.sleep(for: .milliseconds(240))
            }
            let finals = wsCursor.update(SpeechPacket(text: goal.trimmed, parts: [], last: true), settled: true)
            for line in finals where !line.trimmed.isEmpty {
                self.state.voice.onResult?(line)
            }
        }
        logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] --- USER FINISHED SPEAKING (backlog=\(state.backlog.count), busy=\(state.busy)) ---")
        monitor.cancel()
        _ = await waitUntil(timeoutSec: 5) { self.state.busy || !self.state.trace.isEmpty }
        var idleStable = 0
        var lastGoalPrinted = ""
        let deadline = Date().addingTimeInterval(150)
        while Date() < deadline {
            if !state.activeGoal.isEmpty && state.activeGoal != lastGoalPrinted {
                lastGoalPrinted = state.activeGoal
                logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] STAGE GOAL: \(lastGoalPrinted.redactedForLog)")
            }
            if !state.busy && state.backlog.isEmpty && state.pending == nil {
                idleStable += 1
                if idleStable >= 8 { break }
            } else {
                idleStable = 0
            }
            try? await Task.sleep(for: .milliseconds(150))
        }
        for row in state.trace {
            logLine("  TRACE [\(row.elapsed)ms] \(row.text.redactedForLog) | \(row.detail.redactedForLog)")
        }
        logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] DONE phase=\(state.phase) app=\(state.currentApp) result=\(state.result.compact.redactedForLog)")
        state.stop("测试完成")
        try? await Task.sleep(for: .milliseconds(250))
        NSApp.terminate(nil)
    }

    private func runSelfTest() async {
        func checkTest(_ cond: Bool, _ msg: String) throws {
            guard cond else { throw DiveError(msg) }
        }

        defer {
            capsuleVisibility.reset()
            state.pending = nil
            state.listening = false
            state.clearAnnotations()
            if state.prefs.guideMode { state.toggleGuideMode(false) }
            state.timeline.flush()
        }

        do {
            // 1. Menu-bar .accessory & Compact Apple-Native Frosted MenuPopoverView (400x504) & Quick Menu
            try checkTest(NSApp.activationPolicy() == .accessory, "Expected .accessory activation policy")
            try checkTest(status?.button?.image?.isTemplate == true, "Expected template status bar image")
            try checkTest(popover.contentSize == NSSize(width: 400, height: 504), "Expected compact 400x504 popover")
            state.permissions()

            let updateTitles = quickMenuUpdateItemDescriptor().map { [$0.title] } ?? []
            let quickMenuTitles = buildQuickMenu().items.map(\.title).filter { !$0.isEmpty }
            try checkTest(quickMenuTitles == ["开始/停止语音", "模型方案…"] + (state.prefs.otherProfiles.isEmpty ? [] : ["切换方案"]) + ["权限引导"] + updateTitles + ["退出 AirCue"],
                          "Unexpected quick menu items: \(quickMenuTitles)")

            openMain()
            try? await Task.sleep(for: .milliseconds(200))
            try checkTest(popover.isShown, "Popover did not open")
            state.page = .access
            try? await Task.sleep(for: .milliseconds(80))
            try checkTest(WorkbenchSection(page: state.page) == .permissions, "Tab sync failed for .access")
            state.page = .settings
            try? await Task.sleep(for: .milliseconds(80))
            try checkTest(WorkbenchSection(page: state.page) == .models, "Tab sync failed for .settings")
            popover.performClose(nil)
            try? await Task.sleep(for: .milliseconds(120))

            toggle()
            try? await Task.sleep(for: .milliseconds(150))
            try checkTest(launcher.isVisible, "Launcher did not open")
            let expectedMaxY = visible.maxY - 12
            try checkTest(abs(launcher.frame.maxY - expectedMaxY) <= 2.0,
                          "Launcher top offset mismatch: \(launcher.frame.maxY) vs \(expectedMaxY)")
            cancelLauncher()
            try? await Task.sleep(for: .milliseconds(120))
            try checkTest(!launcher.isVisible, "Launcher did not close")
            logTest("[1/4] Apple-Native Frosted MenuPopoverView (400x504) & QuickMenu OK")

            // 2. External Screen-Recording Visibility (.readOnly panels) & Launcher/HUD Non-Overlap
            capsuleVisibility.reset()
            displayStatus()
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(hud.isVisible && hud.sharingType == .readOnly && pointer.sharingType == .readOnly && launcher.sharingType == .readOnly,
                          "HUD, pointer, and launcher should remain .readOnly for external screen recording/sharing")
            capsuleVisibility.setReason(.webrtcVideoTransmission, active: true)
            try? await Task.sleep(for: .milliseconds(60))
            try checkTest(hud.isVisible && hud.sharingType == .readOnly && hud.alphaValue == 1,
                          "HUD stays visible (.readOnly) locally during WebRTC")
            capsuleVisibility.setReason(.webrtcVideoTransmission, active: false)

            capsuleVisibility.setReason(.osScreenSharing, active: true)
            try? await Task.sleep(for: .milliseconds(60))
            try checkTest(hud.isVisible && hud.alphaValue == 1,
                          "HUD stays visible during screen recording and screen sharing")
            capsuleVisibility.setReason(.osScreenSharing, active: false)

            // Verify Launcher blocks HUD pop-over while typing
            toggle()
            try? await Task.sleep(for: .milliseconds(80))
            displayStatus()
            try checkTest(launcher.isVisible && !hud.isVisible,
                          "HUD must never pop over an active Launcher")
            cancelLauncher()
            try? await Task.sleep(for: .milliseconds(80))

            state.onCloseHUD?()
            logTest("[2/4] Recording-Visible HUD (.readOnly) OK")

            // 3. Globally Resident Voice Pointer & Screen Clamping
            state.listening = true
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(state.isVoiceResident && pointer.isVisible, "Voice resident pointer did not appear")
            state.onUnhighlight?()
            try? await Task.sleep(for: .milliseconds(80))
            try checkTest(pointer.isVisible, "onUnhighlight hid pointer while isVoiceResident == true")

            pointer.setFrameOrigin(NSPoint(x: -50_000, y: -50_000))
            handleScreenChange()
            let validFrame = NSScreen.screens.first(where: { $0.visibleFrame.intersects(pointer.frame) })?.visibleFrame
            try checkTest(validFrame != nil, "handleScreenChange did not clamp pointer into valid NSScreen.visibleFrame")
            if let clampedPos = state.cursorPosition, let validFrame {
                let primaryH = CGDisplayBounds(CGMainDisplayID()).height
                let appKitPt = NSPoint(x: clampedPos.x, y: primaryH - clampedPos.y)
                try checkTest(validFrame.contains(appKitPt), "state.cursorPosition was not synced to clamped screen frame")
            } else {
                throw DiveError("state.cursorPosition was nil after handleScreenChange clamping")
            }

            state.listening = false
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(!pointer.isVisible, "Pointer stayed visible after voice stopped")
            logTest("[3/4] Globally Resident Voice Pointer & Clamping OK")

            // 4. Optional Live Model Locate Check (when configured & TCC ready)
            if state.configured && state.screen && state.access {
                state.test(state.prefs, key: "")
                let locateDone = await waitUntil(timeoutSec: 30) { !self.state.testing }
                try checkTest(locateDone, "Locate test timed out")
                logTest("[4/4] Live Locate: \(state.notice.redactedForLog)")
                try checkTest(state.notice.contains("定位成功"), "Locate failed: \(state.notice.redactedForLog)")
            } else {
                logTest("[4/4] Live Locate: skipped (configured=\(state.configured) screen=\(state.screen) access=\(state.access))")
            }

            logTest("SELF-TEST PASS")
            NSApp.terminate(nil)
        } catch {
            logTest("SELF-TEST FAIL: \(error.localizedDescription.redactedForLog)")
            exit(1)
        }
    }

    private func renderUIPreviews(to dir: URL) async {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        func snapshot<V: View>(_ view: V, size: NSSize, name: String) {
            let win = NSWindow(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            win.appearance = NSAppearance(named: name.hasSuffix("_light.png") ? .aqua : .darkAqua)
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(origin: .zero, size: size)
            win.contentView = host
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent(name))
            }
        }

        let size = NSSize(width: 400, height: 504)
        func render(_ name: String, page: Page = .settings, tab: ConfigChannelTab = .overview) {
            state.page = page
            modelConfig.channelTab = tab
            let view = MenuPopoverView(state: state, modelConfigVM: modelConfig)
            snapshot(view.background(Color.paper), size: size, name: name + ".png")
        }
        modelConfig.syncSavedForm(from: state)
        render("01_console", page: .home)
        render("02_empty")
        render("02_empty_light")
        modelConfig.chooseMode(realtime: true)
        render("03_rtc_import", tab: .speech)
        modelConfig.form.activeProvider.baseURL = "http://127.0.0.1:9400/v1"
        modelConfig.form.activeProvider.model = "media-realtime"
        modelConfig.form.profileName = "实时控制"
        modelConfig.apply(to: state)
        modelConfig.beginProfile(from: state, copy: false)
        modelConfig.form.profileName = "日常听写"
        modelConfig.selectSpeech(.webSocket)
        modelConfig.form.customSpeechEndpoint = "https://voice.example.com/v1"
        modelConfig.form.customSpeechModel = "streaming-asr"
        modelConfig.form.activeProvider.baseURL = "https://vision.example.com/v1"
        modelConfig.form.activeProvider.model = "vision-large"
        modelConfig.setVisualProtocol(.responses)
        modelConfig.apply(to: state)
        render("04_asr")
        render("04_asr_light")
        render("05_speech", tab: .speech)
        render("06_vision", tab: .brain)
        render("07_advanced", tab: .advanced)
        render("08_console", page: .home)
        modelConfig.editAddress(ArkSpeech.endpoint, for: .speech)
        render("05_ark_plan", tab: .speech)
        modelConfig.syncSavedForm(from: state)
        modelConfig.switchProfile("实时控制", in: state)
        render("09_rtc")
        render("09_rtc_light")
        render("10_rtc_vision", tab: .brain)
        modelConfig.setLinked(false)
        modelConfig.form.activeProvider.baseURL = "http://127.0.0.1:9500/v1"
        modelConfig.form.activeProvider.model = "vision-large"
        render("11_separate_vision", tab: .brain)
        render("12_separate_vision_light", tab: .brain)

        logTest("UI-PREVIEWS SAVED: \(dir.path)")
        NSApp.terminate(nil)
    }
}

@main
struct AirCueApp {
    @MainActor static func main() {
        if let helperExitCode = AutoUpdateHelper.runIfRequested() {
            exit(helperExitCode)
        }
        if SpeedProfile.current == .ultraFast {
            TurboPrivacyPolicy.enableAppRuntimeUnrestricted()
        }
        let args = CommandLine.arguments
        if args.contains("--configure-stdin") {
            do {
                guard let providerInput = readLine(), let rawSecret = readLine() else {
                    throw DiveError("缺少连接参数。")
                }
                let secret = rawSecret.trimmed
                guard !secret.isEmpty else { throw DiveError("密钥为空。") }
                let files = try LocalFiles()
                var p = (try? files.read()) ?? Preferences()
                let targetAccount: String
                if providerInput.trimmed == "ark" {
                    targetAccount = ArkSpeech.planURL
                    try Vault.put(secret, for: targetAccount)
                    p.recognition = .ark
                } else {
                    let normalized = try Endpoint.normalize(providerInput)
                    if let existing = p.providers.first(where: { (try? Endpoint.normalize($0.baseURL)) == normalized }) {
                        p.activeProviderID = existing.id
                    } else {
                        let hostName = URLComponents(string: normalized)?.host ?? "自定义供应商"
                        let custom = ProviderPreset(name: hostName, baseURL: normalized, apiProtocol: .chat)
                        p.activeProvider = custom
                    }
                    if normalized.lowercased().contains("aliyuncs.com") {
                        p.bailianSpeechEndpoint = normalized
                    }
                    targetAccount = p.activeEndpoint
                    try Vault.put(secret, for: targetAccount)
                }
                try files.save(p)
                guard try Vault.key(for: targetAccount) == secret else {
                    throw DiveError("密钥验证失败。")
                }
                print("Saved and verified in local credentials file.")
            } catch {
                print(error.localizedDescription.redactedForLog)
                exit(1)
            }
            return
        }

        if args.contains("--chatgpt-login") {
            let fresh = args.contains("--fresh")
            var exitCode: Int32 = 0
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                do {
                    let status = try await ChatGPTSubscriptionManager.shared.login(fresh: fresh)
                    let emailDisplay = status.email.trimmed.isEmpty ? "none" : status.email.trimmed
                    print("ChatGPT Subscription Login OK")
                    print("SignedIn:", status.signedIn, "DirectScope:", status.hasDirectScope, "Ready:", status.ready, "Email:", emailDisplay)
                } catch {
                    let safeErr = ChatGPTSubscriptionManager.shared.redact(error.localizedDescription).redactedForLog
                    print("ChatGPT Subscription Login Failed:", safeErr)
                    exitCode = 1
                }
                fflush(stdout)
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
            exit(exitCode)
        }

        if args.contains("--chatgpt-logout") {
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                let result = await ChatGPTSubscriptionManager.shared.logout()
                print("ChatGPT Subscription Logout Complete (LocalCleared: \(result.localCleared), RemoteRevoked: \(result.remoteRevoked))")
                fflush(stdout)
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
            exit(0)
        }

        if args.contains("--chatgpt-status") {
            let status = ChatGPTSubscriptionManager.shared.reloadFromDisk()
            let emailDisplay = status.email.trimmed.isEmpty ? "none" : status.email.trimmed
            print("SignedIn:", status.signedIn, "DirectScope:", status.hasDirectScope, "Ready:", status.ready, "Email:", emailDisplay, "Halted:", status.stoppedReason != nil)
            fflush(stdout)
            exit(0)
        }

        if args.contains("--probe-webrtc") {
            let modelArg: String? = args.firstIndex(of: "--probe-webrtc").flatMap { idx in
                let next = idx + 1
                return next < args.count && !args[next].hasPrefix("--") ? args[next] : nil
            }
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await WebRTCProbe.run(modelArg: modelArg)
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
            return
        }

        if args.contains("--probe-realtime") {
            let modelArg: String? = args.firstIndex(of: "--probe-realtime").flatMap { idx in
                let next = idx + 1
                return next < args.count && !args[next].hasPrefix("--") ? args[next] : nil
            }
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await RealtimeProbe.run(modelArg: modelArg)
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
            return
        }

        if args.contains("--probe-openai-live") {
            let modelArg: String? = args.firstIndex(of: "--probe-openai-live").flatMap { idx in
                let next = idx + 1
                return next < args.count && !args[next].hasPrefix("--") ? args[next] : nil
            }
            let semaphore = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await OpenAILiveProbe.run(modelArg: modelArg)
                semaphore.signal()
            }
            while semaphore.wait(timeout: .now() + .milliseconds(25)) == .timedOut {
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.025))
            }
            return
        }

        if args.contains("--status") {
            #if AIRCUE_ISOLATED
            print("Isolated profile:", LocalFiles.defaultDirectory.path)
            let exists = FileManager.default.fileExists(atPath: LocalFiles.defaultDirectory.path)
            let p = (exists ? try? LocalFiles().read() : nil) ?? Preferences()
            #else
            let p = (try? LocalFiles().read()) ?? Preferences()
            #endif
            let active = p.activeProvider
            let visionKeyOK = active.isCredentialConfigured
            let asrKeyOK = p.speechRoute == .system || Vault.speechConfigured(p.speechService, allowSharedLLMFallback: p.allowsSharedSpeechKeyFallback)
            let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            print("Provider:", active.name, "Protocol:", active.apiProtocol.rawValue, "Model:", active.model.isEmpty ? "(unset)" : active.model, "Fallback:", active.fallbackModel.isEmpty ? "(none)" : active.fallbackModel)
            if active.isChatGPTSubscription {
                let chatgptStatus = ChatGPTSubscriptionManager.shared.reloadFromDisk()
                let visionReady = !active.model.trimmed.isEmpty && chatgptStatus.ready
                print("Auth:", active.authMode.rawValue, "SignedIn:", chatgptStatus.signedIn, "VisionReady:", visionReady)
            } else {
                let visionReady = !active.model.trimmed.isEmpty && visionKeyOK
                print("Auth:", active.authMode.rawValue, "VisionReady:", visionReady)
            }
            print("Credentials:", "local(0600)", "VisionKey:", visionKeyOK, "Voice:", p.speechRoute.title, "VoiceKey:", asrKeyOK, "GuideMode:", p.guideMode)
            print("Screen:", CGPreflightScreenCaptureAccess(), "Accessibility:", AXIsProcessTrusted(), "Microphone:", micOK)
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let controller = Controller()
        app.delegate = controller
        withExtendedLifetime(controller) { app.run() }
    }
}
