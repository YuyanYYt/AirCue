import AppKit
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

        // Rounded black Apple-style pointer silhouette anchored at Self.tip (16, 14)
        let p = NSBezierPath()
        p.move(to: NSPoint(x: 16.0, y: 14.0))
        p.line(to: NSPoint(x: 31.2, y: 23.0))
        p.curve(to: NSPoint(x: 30.9, y: 25.4),
                controlPoint1: NSPoint(x: 32.1, y: 23.6),
                controlPoint2: NSPoint(x: 32.0, y: 25.0))
        p.line(to: NSPoint(x: 24.9, y: 27.5))
        p.curve(to: NSPoint(x: 23.6, y: 29.0),
                controlPoint1: NSPoint(x: 24.3, y: 27.7),
                controlPoint2: NSPoint(x: 23.8, y: 28.3))
        p.line(to: NSPoint(x: 21.3, y: 35.1))
        p.curve(to: NSPoint(x: 18.8, y: 35.2),
                controlPoint1: NSPoint(x: 20.9, y: 36.2),
                controlPoint2: NSPoint(x: 19.3, y: 36.3))
        p.line(to: NSPoint(x: 16.0, y: 15.2))
        p.close()
        p.lineJoinStyle = .round
        p.lineCapStyle = .round

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.36)
        shadow.shadowOffset = NSSize(width: 0, height: -1.6)
        shadow.shadowBlurRadius = 3.2
        shadow.set()

        NSColor.white.setStroke()
        p.lineWidth = 2.4
        p.stroke()
        NSGraphicsContext.restoreGraphicsState()

        NSColor(srgbRed: 0.094, green: 0.098, blue: 0.106, alpha: 1.0).setFill()
        p.fill()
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
        continuation: CheckedContinuation<Void, Error>
    )?
    private var pulseState: (start: CFTimeInterval, duration: CFTimeInterval)?
    private var onPulseFrame: (@MainActor (CGFloat) -> Void)?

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
                    continuation: cont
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

    func startPulse(reduceMotion: Bool, onFrame: @escaping @MainActor (CGFloat) -> Void) {
        onPulseFrame = onFrame
        if reduceMotion {
            pulseState = nil
            onFrame(1)
            stopIfIdle()
            return
        }
        pulseState = (start: CACurrentMediaTime(), duration: 0.27)
        ensureRunning(screen: hostView.window?.screen ?? NSScreen.main ?? NSScreen.screens.first)
    }

    func stopAll() {
        cancelGlide(error: CancellationError())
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
        guard let current = glideState else { return }
        glideState = nil
        current.continuation.resume(throwing: error)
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
                    g.continuation.resume()
                }
            } catch {
                glideState = nil
                g.continuation.resume(throwing: error)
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

@MainActor
final class Controller: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    var state: Session!
    private let modelConfig = ModelConfigViewModel()
    private var setup: SetupCoordinator!
    private var dashboard: DashboardWindowController!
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
    private let annotationOverlay = AnnotationOverlayController()
    private let capsuleVisibility = CapsuleVisibilityController.shared
    private var screenSharingMonitor: ScreenSharingMonitor?
    private var deferredHUDVisible = false
    private var screenObserver: NSObjectProtocol?
    private var accessibilityObserver: NSObjectProtocol?
    private var workspaceSessionObservers: [NSObjectProtocol] = []
    private var distributedLockObserver: NSObjectProtocol?
    private var bannerCancellable: AnyCancellable?
    private var dialogueCancellable: AnyCancellable?
    private var pendingCancellable: AnyCancellable?
    private var residentCancellable: AnyCancellable?
    private var phaseCancellable: AnyCancellable?
    private var clampedPointerQuartz: CGPoint?

    /// Keep the top conversational capsule visible on the user's physical display during
    /// WebRTC streaming and screen capture (`panel.sharingType = .none` + `SCContentFilter`
    /// already exclude it from captured frames); only hide locally during OS-wide screen sharing.
    private var shouldHideCapsuleLocally: Bool {
        capsuleVisibility.hideReasons.contains(.osScreenSharing)
    }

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
        setup = SetupCoordinator(state: state)
        dashboard = DashboardWindowController(state: state, modelConfig: modelConfig, setup: setup)

        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: 400, height: 504)
        let popoverHost = NSHostingController(rootView: MenuPopoverView(state: state, modelConfigVM: modelConfig) { [weak self] in
            self?.openDashboard()
        })
        popoverHost.sizingOptions = []
        popover.contentViewController = popoverHost

        hud = panel()
        hud.isMovableByWindowBackground = true
        hud.contentView = NSHostingView(rootView: HUD(state: state, voice: state.voice))

        reviewPanel = panel()
        reviewPanel.isMovableByWindowBackground = true
        reviewPanel.contentView = NSHostingView(rootView: ReviewOverlayView(state: state))

        pointer = panel()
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
            guard let self else { return }
            self.applyCapsuleVisibility(hidden: self.shouldHideCapsuleLocally)
        }
        screenSharingMonitor = ScreenSharingMonitor(visibility: capsuleVisibility)
        screenSharingMonitor?.start()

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
            self?.syncReviewPanel()
        }
        state.onHighlight = { [weak self] p in
            self?.clampedPointerQuartz = nil
            self?.mark(p)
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
        state.onLauncherClose = { [weak self] in
            self?.closeLauncher(restoreFocus: false)
            if self?.state.listening == true { self?.displayStatus() }
        }
        annotationOverlay.onExpired = { [weak self] in
            self?.state.clearAnnotations()
        }
        state.onAnnotate = { [weak self] items, bounds in
            self?.annotationOverlay.show(items, in: bounds)
        }
        state.onApplyDrawing = { [weak self] primitives, bounds in
            self?.annotationOverlay.apply(primitives, in: bounds)
        }
        state.onClearAnnotations = { [weak self] in
            self?.annotationOverlay.clear()
        }
        state.onCapsuleVisibilityHint = { reason, active in
            CapsuleVisibilityController.shared.setReason(reason, active: active)
        }
        state.onOwnWindowIDs = { [weak self] in
            guard let self else { return [] }
            let overlayNumbers = Set(NSApp.windows.filter { w in
                w.sharingType == .none && w.ignoresMouseEvents && w !== self.pointer
            }.map(\.windowNumber))
            let keepOverlay = self.state.prefs.guideMode
            return Set(NSApp.windows.compactMap { w -> CGWindowID? in
                let num = w.windowNumber
                // macOS 26/27 AppKit synthetic windows can report windowNumber == 0x1_0000_0000 (> UInt32.max).
                guard let wid = CGWindowID(exactly: num), wid > 0 else { return nil }
                if keepOverlay && overlayNumbers.contains(num) { return nil }
                return wid
            })
        }
        state.toggleComposer = { [weak self] in self?.toggle() }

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
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.annotationOverlay.clear()
                if self.state.busy || self.state.listening {
                    self.state.stop("系统锁屏或休眠，已自动停止操作。", show: false)
                }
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
        distributedLockObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil,
            queue: .main,
            using: sessionStopHandler
        )

        bannerCancellable = state.$hudBanner
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] banner in
                guard let self else { return }
                if self.hud.isVisible || !banner.isEmpty {
                    self.displayStatus()
                }
            }

        dialogueCancellable = Publishers.Merge6(
            state.$heard.map { _ in () },
            state.$bubbleReply.map { _ in () },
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
        } else if setup.shouldAutoOpenDashboardOnLaunch {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard let self else { return }
                self.dashboard.show(
                    section: .quickstart,
                    onboardingStep: self.setup.onboardingStep
                )
            }
        }
    }

    private func panel() -> Panel {
        let p = Panel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        // Exclude HUD capsule, launcher, review panel, and pointer from all screen capture and video transmission.
        p.sharingType = .none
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
        state.clearAnnotations()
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
        if !state.busy && !state.listening { hud.orderOut(nil) }
        closeLauncher(restoreFocus: false)
        syncReviewPanel()
        guard let button = status?.button else { return }
        state.permissions()
        popover.contentSize = NSSize(width: 400, height: 504)
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.sharingType = .none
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

    func windowDidResignKey(_ notification: Notification) {
        guard (notification.object as? NSWindow) === launcher, launcher.isVisible else { return }
        closeLauncher(restoreFocus: false)
    }

    @objc func toggle() {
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
        state.setLauncherActive(true)
        launcher.alphaValue = 1
        launcher.setFrame(NSRect(x: r.midX - 220, y: r.maxY - 12 - 46, width: 440, height: 46), display: true)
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
    }

    private func applyCapsuleVisibility(hidden: Bool) {
        if hidden {
            if hud.isVisible || state.busy || state.listening {
                deferredHUDVisible = true
            }
            dismiss?.cancel()
            hud.alphaValue = 0
            hud.orderOut(nil)
            if launcher.isVisible {
                closeLauncher(restoreFocus: false)
            } else {
                launcher.alphaValue = 0
                launcher.orderOut(nil)
            }
        } else {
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
            let r = (reviewPanel.isVisible ? reviewPanel.screen?.visibleFrame : nil) ?? visible
            let frame = OverlayPlacement.reviewPanelFrame(visible: r, size: NSSize(width: 416, height: 438))
            reviewPanel.setFrame(frame, display: true)
            reviewPanel.alphaValue = 1
            reviewPanel.orderFrontRegardless()
        } else {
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
        dismiss?.cancel()
        syncReviewPanel()

        if shouldHideCapsuleLocally {
            deferredHUDVisible = true
            hud.alphaValue = 0
            hud.orderOut(nil)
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
        if !state.busy && !state.listening && state.hudBanner.isEmpty {
            dismiss = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                guard !Task.isCancelled else { return }
                self?.hud.orderOut(nil)
            }
        }
    }

    private func avoid(_ p: CGPoint) {
        guard hud.isVisible else { return }
        let pt = DesktopCapture.appKitPoint(p)
        let marker = NSRect(x: pt.x - 28, y: pt.y - 38, width: 66, height: 66)
        let collision = [reserved, marker].compactMap { $0 }
        guard collision.contains(where: { hud.frame.intersects($0) }) else { return }
        let position = OverlayPlacement.frame(
            visible: hud.screen?.visibleFrame ?? visible,
            size: hud.frame.size,
            current: hud.frame,
            avoiding: collision
        )
        hud.setFrameOrigin(position.origin)
    }

    private func mark(_ p: CGPoint) {
        avoid(p)
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let appKitY = primaryHeight - p.y
        var r = NSRect(
            x: p.x - PointerArt.tip.x,
            y: appKitY - (48 - PointerArt.tip.y),
            width: 48,
            height: 48
        )
        let screens = NSScreen.screens.map(\.visibleFrame)
        if !screens.isEmpty, !screens.contains(where: { $0.contains(NSPoint(x: r.midX, y: r.midY)) }) {
            r.origin = OverlayPlacement.clampedOrigin(for: r.origin, size: r.size, screens: screens)
        }
        if pointer.isVisible {
            pointer.setFrameOrigin(r.origin)
        } else {
            pointer.setFrame(r, display: true)
            pointer.orderFrontRegardless()
        }
    }

    private func pulse() {
        displayCursor?.startPulse(reduceMotion: state.reduceMotion) { [weak self] progress in
            (self?.pointer.contentView as? PointerArt)?.pulse = progress
        }
    }

    @objc private func listen() { state.startVoice(global: true) }
    private func showDashboard(_ section: DashboardSection) {
        popover.performClose(nil)
        closeLauncher(restoreFocus: false)
        dashboard.show(section: section)
    }
    @objc private func openDashboard() { showDashboard(.overview) }
    @objc private func openModelConfig() { showDashboard(.plans) }
    @objc private func switchProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String, !modelConfig.hasChanges else { return }
        modelConfig.switchProfile(name, in: state)
        if modelConfig.feedback?.isPositive == false { openModelConfig() }
    }

    @objc private func openPermissionGuide() { showDashboard(.permissions) }

    private func buildQuickMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ selector: Selector) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        add("打开配置中心…", #selector(openDashboard))
        menu.addItem(.separator())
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
        let dashItem = NSMenuItem(title: "打开配置中心…", action: #selector(openDashboard), keyEquivalent: ",")
        dashItem.target = self
        app.addItem(dashItem)
        app.addItem(.separator())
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
        let winMenu = NSMenu(title: "窗口")
        winMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        winMenu.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        bar.addItem(withTitle: "窗口", action: nil, keyEquivalent: "").submenu = winMenu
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

    func applicationWillTerminate(_ notification: Notification) {
        bannerCancellable?.cancel()
        dialogueCancellable?.cancel()
        pendingCancellable?.cancel()
        residentCancellable?.cancel()
        phaseCancellable?.cancel()
        screenSharingMonitor?.stop()
        annotationOverlay.clear()
        displayCursor?.stopAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let accessibilityObserver { NSWorkspace.shared.notificationCenter.removeObserver(accessibilityObserver) }
        for obs in workspaceSessionObservers { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        workspaceSessionObservers.removeAll()
        if let distributedLockObserver { DistributedNotificationCenter.default().removeObserver(distributedLockObserver) }
        state.tearDown()
    }

    private func logTest(_ message: String) {
        print(message)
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
        func logLine(_ msg: String) { print(msg); fflush(stdout) }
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
                logLine("VOICE-GOAL FAIL: WebRTC did not connect: phase=\(state.phase) flash=\(state.flash)")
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
                    logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] >>> FIRST ACTION STARTED (activeGoal=\(self.state.activeGoal)) WHILE USER STILL SPEAKING!")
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
                logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] STAGE GOAL: \(lastGoalPrinted)")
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
            logLine("  TRACE [\(row.elapsed)ms] \(row.text) | \(row.detail)")
        }
        logLine("[t=\(Int(Date().timeIntervalSince(t0)*1000))ms] DONE phase=\(state.phase) app=\(state.currentApp) result=\(state.result.compact)")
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
            screenSharingMonitor?.start()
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

            let quickMenuTitles = buildQuickMenu().items.map(\.title).filter { !$0.isEmpty }
            try checkTest(quickMenuTitles == ["打开配置中心…", "开始/停止语音", "模型方案…"] + (state.prefs.otherProfiles.isEmpty ? [] : ["切换方案"]) + ["权限引导", "退出 AirCue"],
                          "Unexpected quick menu items: \(quickMenuTitles)")

            dashboard.show(section: .overview)
            try? await Task.sleep(for: .milliseconds(160))
            try checkTest(dashboard.isVisible, "Dashboard window did not open")
            for section in DashboardSection.allCases {
                setup.selectedSection = section
                try? await Task.sleep(for: .milliseconds(40))
            }
            dashboard.close()
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(!dashboard.isVisible, "Dashboard window did not close cleanly")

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

            // 2. CapsuleVisibilityController Local Screen-Sharing Auto-Hide & WebRTC User-Visible Capsule
            screenSharingMonitor?.stop()
            capsuleVisibility.reset()
            displayStatus()
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(hud.isVisible, "HUD did not open before hide test")

            // During WebRTC video transmission, capsule remains visible on user's monitor (excluded from capture via sharingType = .none)
            capsuleVisibility.setReason(.webrtcVideoTransmission, active: true)
            try? await Task.sleep(for: .milliseconds(60))
            try checkTest(hud.isVisible && hud.sharingType == .none, "HUD should stay visible locally during WebRTC while sharingType == .none")
            capsuleVisibility.setReason(.webrtcVideoTransmission, active: false)

            capsuleVisibility.setReason(.osScreenSharing, active: true)
            try? await Task.sleep(for: .milliseconds(80))
            try checkTest(!hud.isVisible && hud.alphaValue == 0, "HUD stayed visible during osScreenSharing")
            toggle()
            try checkTest(!launcher.isVisible, "Launcher opened while capsule hidden")

            // ReviewPanel must remain visible even while top capsule is hidden
            state.pending = ReviewCard(
                title: "自检确认",
                detail: "验证独立审批面板隔离",
                reason: "高风险确认不被顶栏隐藏阻塞",
                app: "AirCue",
                action: try Core.parse(#"{"kind":"done","summary":"ok"}"#),
                point: nil,
                picture: nil,
                localOnly: true,
                risk: .high
            )
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(reviewPanel.isVisible && !hud.isVisible, "ReviewPanel isolation failed while capsule hidden")
            state.pending = nil
            try? await Task.sleep(for: .milliseconds(80))
            try checkTest(!reviewPanel.isVisible, "ReviewPanel did not close when pending cleared")

            capsuleVisibility.setReason(.osScreenSharing, active: false)
            try? await Task.sleep(for: .milliseconds(100))
            try checkTest(hud.isVisible && hud.alphaValue == 1, "HUD did not restore after hide reason cleared")
            state.onCloseHUD?()
            logTest("[2/4] CapsuleVisibilityController & ReviewPanel Isolation OK")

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
                logTest("[4/4] Live Locate: \(state.notice)")
                try checkTest(state.notice.contains("定位成功"), "Locate failed: \(state.notice)")
            } else {
                logTest("[4/4] Live Locate: skipped (configured=\(state.configured) screen=\(state.screen) access=\(state.access))")
            }

            logTest("SELF-TEST PASS")
            NSApp.terminate(nil)
        } catch {
            logTest("SELF-TEST FAIL: \(error.localizedDescription.redacted)")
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

        let previewSetup = SetupCoordinator(state: state)
        let dashSize = NSSize(width: 1060, height: 700)
        func renderDash(_ name: String, section: DashboardSection, step: OnboardingStep = .permissions) {
            previewSetup.selectedSection = section
            previewSetup.onboardingStep = step
            let view = DashboardRootView(state: state, modelConfigVM: modelConfig, setup: previewSetup)
            snapshot(view, size: dashSize, name: name + ".png")
        }
        renderDash("13_dashboard_overview_light", section: .overview)
        renderDash("14_dashboard_overview_dark", section: .overview)
        renderDash("15_dashboard_quickstart_models_light", section: .quickstart, step: .models)
        renderDash("16_dashboard_quickstart_verify_dark", section: .quickstart, step: .verification)
        renderDash("17_dashboard_permissions_light", section: .permissions)

        logTest("UI-PREVIEWS SAVED: \(dir.path)")
        NSApp.terminate(nil)
    }
}

@main
struct AirCueApp {
    @MainActor static func main() {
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
                print(error.localizedDescription.redacted)
                exit(1)
            }
            return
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

        if args.contains("--status") {
            #if AIRCUE_ISOLATED
            print("Isolated profile:", LocalFiles.defaultDirectory.path)
            let exists = FileManager.default.fileExists(atPath: LocalFiles.defaultDirectory.path)
            let p = (exists ? try? LocalFiles().read() : nil) ?? Preferences()
            #else
            let p = (try? LocalFiles().read()) ?? Preferences()
            #endif
            let active = p.activeProvider
            let visionKeyOK = Vault.configured(p.activeEndpoint)
            let asrKeyOK = p.speechRoute == .system || Vault.speechConfigured(p.speechService)
            let micOK = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            print("Provider:", active.name, "Protocol:", active.apiProtocol.rawValue, "Model:", active.model.isEmpty ? "(unset)" : active.model, "Fallback:", active.fallbackModel.isEmpty ? "(none)" : active.fallbackModel)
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
