import AppKit
import SwiftUI

/// AirCue-original freehand highlight loop geometry, stroke timing, and screen
/// region selector. All local coordinates are flipped display points.
enum ScreenCircle {
    static let color = NSColor(srgbRed: 0.56, green: 0.56, blue: 0.56, alpha: 1)

    static func selection(from start: CGPoint, to end: CGPoint, in bounds: CGRect) -> CGRect? {
        let minX = min(start.x, end.x)
        let minY = min(start.y, end.y)
        let width = abs(start.x - end.x)
        let height = abs(start.y - end.y)
        let clipped = CGRect(x: minX, y: minY, width: width, height: height).intersection(bounds)
        guard !clipped.isNull, clipped.width >= 4, clipped.height >= 4 else { return nil }
        return clipped
    }

    static func desktop(_ local: CGRect, screen: CGRect, primaryHeight: CGFloat) -> CGRect {
        local.offsetBy(dx: screen.minX, dy: primaryHeight - screen.maxY)
    }

    /// Superellipse exponent grows smoothly from 2 (compact round targets) to
    /// 4 (wide rectangular regions) so the loop hugs the shape naturally.
    static func power(_ target: CGRect) -> CGFloat {
        let dominant = max(target.width, target.height)
        let t = min(1, max(0, (dominant - 44) / 160))
        return 2 + 2 * t
    }

    /// Equal margin added to each half-axis so the superellipse encloses all
    /// four corners of `size` with clear pen breathing room.
    static func padding(_ size: CGSize, exponent: CGFloat = 2, margin: CGFloat = 9) -> CGFloat {
        let halfW = max(1, size.width * 0.5)
        let halfH = max(1, size.height * 0.5)
        let p = max(1, exponent)
        var lo: CGFloat = 0
        var hi = hypot(halfW, halfH)
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            let lhs = pow(halfW / (halfW + mid), p) + pow(halfH / (halfH + mid), p)
            if lhs > 1 {
                lo = mid
            } else {
                hi = mid
            }
        }
        return hi + margin
    }

    struct Stroke {
        let path: CGPath
        let duration: Double
    }

    /// Deterministic PRNG seeded by stroke identifier so animation frames stay
    /// visually locked to the same hand-drawn contour.
    private struct ContourRNG {
        var state: UInt64

        init(id: String) {
            var acc: UInt64 = 0x517c_c1b7_2722_0a95
            for byte in id.utf8 {
                acc = acc &* 6364136223846793005 &+ (UInt64(byte) &+ 1442695040888963407)
            }
            state = acc == 0 ? 0x9e37_79b9_7f4a_7c15 : acc
        }

        mutating func nextSignedUnit() -> CGFloat {
            state ^= state >> 12
            state ^= state << 25
            state ^= state >> 27
            let sample = state &* 2685821657736338717
            let unit = CGFloat(sample >> 40) / CGFloat(1 << 24)
            return unit * 2 - 1
        }
    }

    static func stroke(_ target: CGRect, in bounds: CGRect, id: String, textRange: Bool = false) -> Stroke {
        let path = CGMutablePath()
        guard target.intersects(bounds), !target.isEmpty, bounds.width > 6, bounds.height > 6 else {
            return Stroke(path: path, duration: 0)
        }

        var rng = ContourRNG(id: id)
        let exponent = textRange ? max(4, min(14, target.width / 16)) : power(target)
        let pad = padding(target.size, exponent: exponent, margin: textRange ? 2.5 : 9)
        let radiusX = target.width * 0.5 + pad
        let radiusY = target.height * 0.5 + pad

        let perimeterEstimate = 2 * CGFloat.pi * hypot(radiusX, radiusY) * 0.72
        let segments = max(64, min(360, Int(ceil(perimeterEstimate / 8.0)) + Int(exponent * 8)))

        let startAngle = -CGFloat.pi * 0.6 + 0.24 * rng.nextSignedUnit()
        let totalSweep = 2 * CGFloat.pi + 0.28 + 0.08 * rng.nextSignedUnit()
        let phaseA = CGFloat.pi * rng.nextSignedUnit()
        let phaseB = CGFloat.pi * rng.nextSignedUnit()
        let organicScale = min(1, (textRange ? 20 : 90) / max(radiusX, radiusY))

        let safeBounds = bounds.insetBy(dx: 3, dy: 3)
        let invExp = 1 / exponent
        var arcLength: CGFloat = 0
        var lastPoint: CGPoint?

        for step in 0...segments {
            let progress = CGFloat(step) / CGFloat(segments)
            let theta = startAngle + totalSweep * progress
            let cosT = cos(theta)
            let sinT = sin(theta)
            let lpNorm = pow(pow(abs(cosT), exponent) + pow(abs(sinT), exponent), invExp)

            // Keep wobble strictly gentle and biased slightly outward during
            // wrap-around so target corners stay fully enclosed.
            let ripple = 0.012 * (0.5 + 0.5 * sin(2 * theta + phaseA))
                + 0.008 * (0.5 + 0.5 * cos(3 * theta + phaseB))
                + 0.025 * progress
            let radialFactor = (1 + organicScale * ripple) / max(lpNorm, 0.0001)

            let rawX = target.midX + radiusX * radialFactor * cosT
            let rawY = target.midY + radiusY * radialFactor * sinT
            let point = CGPoint(
                x: min(max(safeBounds.minX, rawX), safeBounds.maxX),
                y: min(max(safeBounds.minY, rawY), safeBounds.maxY)
            )

            if let prev = lastPoint {
                arcLength += hypot(point.x - prev.x, point.y - prev.y)
                path.addLine(to: point)
            } else {
                path.move(to: point)
            }
            lastPoint = point
        }

        let duration = min(0.52, max(0.26, Double(arcLength) / 1600))
        return Stroke(path: path, duration: duration)
    }
}

struct ScreenCircleInk: View {
    private let stroke: ScreenCircle.Stroke
    private let lineWidth: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var progress: CGFloat = 0

    init(target: CGRect, bounds: CGRect, id: UUID, textRange: Bool = false) {
        lineWidth = textRange ? 2 : 4
        stroke = ScreenCircle.stroke(target, in: bounds, id: id.uuidString, textRange: textRange)
    }

    var body: some View {
        Path(stroke.path)
            .trim(from: 0, to: reduceMotion ? 1 : progress)
            .stroke(
                Color(nsColor: ScreenCircle.color),
                style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
            )
            .onAppear {
                if reduceMotion {
                    progress = 1
                } else {
                    withAnimation(.easeInOut(duration: stroke.duration)) {
                        progress = 1
                    }
                }
            }
    }
}

private final class CircleOverlayPanel: NSPanel {
    var onDismiss: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onDismiss?() }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onDismiss?() }
    }
}

private final class CircleOverlayCanvas: NSView {
    let strokeID = UUID()
    var onFinish: ((CGRect?) -> Void)?
    private var anchorPoint: CGPoint?
    private var currentRect: CGRect?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .crosshair) }
    override func cancelOperation(_ sender: Any?) { onFinish?(nil) }
    override func rightMouseDown(with event: NSEvent) { onFinish?(nil) }

    override func mouseDown(with event: NSEvent) {
        anchorPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchorPoint else { return }
        let pointer = convert(event.locationInWindow, from: nil)
        currentRect = ScreenCircle.selection(from: anchorPoint, to: pointer, in: bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let anchorPoint else { return }
        self.anchorPoint = nil
        let pointer = convert(event.locationInWindow, from: nil)
        onFinish?(ScreenCircle.selection(from: anchorPoint, to: pointer, in: bounds))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(dirtyRect)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.12).cgColor)
        ctx.fill(bounds)
        guard let currentRect else { return }
        let preview = ScreenCircle.stroke(currentRect, in: bounds, id: strokeID.uuidString)
        ctx.addPath(preview.path)
        ctx.setStrokeColor(ScreenCircle.color.cgColor)
        ctx.setLineWidth(4)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.strokePath()
    }
}

/// Manages temporary full-screen selection overlays across connected displays.
/// All overlays close before reporting the selected Quartz rectangle.
@MainActor
final class ScreenCirclePicker {
    var onSelection: ((UUID, CGRect, CGRect) -> Void)?
    private var overlays = [NSPanel]()
    private var expiryTask: Task<Void, Never>?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var spaceObserver: NSObjectProtocol?
    private nonisolated(unsafe) var localKeyMonitor: Any?
    private nonisolated(unsafe) var globalKeyMonitor: Any?
    var active: Bool { !overlays.isEmpty }

    deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        if let globalKeyMonitor { NSEvent.removeMonitor(globalKeyMonitor) }
    }

    func begin() {
        cancel()
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let cursor = NSEvent.mouseLocation
        for screen in screens {
            let screenFrame = screen.frame
            let panel = CircleOverlayPanel(
                contentRect: screenFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.hidesOnDeactivate = false
            panel.animationBehavior = .none
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.sharingType = .readOnly
            panel.collectionBehavior = [.fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.onDismiss = { [weak self] in self?.cancel() }

            let canvas = CircleOverlayCanvas(frame: CGRect(origin: .zero, size: screenFrame.size))
            let id = canvas.strokeID
            canvas.onFinish = { [weak self, weak panel] rect in
                guard let self, let panel, self.overlays.contains(panel) else { return }
                self.cancel()
                guard let rect else { return }
                let displayRect = ScreenCircle.desktop(
                    CGRect(origin: .zero, size: screenFrame.size),
                    screen: screenFrame,
                    primaryHeight: primaryHeight
                )
                let globalSelection = ScreenCircle.desktop(rect, screen: screenFrame, primaryHeight: primaryHeight)
                self.onSelection?(id, globalSelection, displayRect)
            }

            panel.contentView = canvas
            panel.setFrame(screenFrame, display: false)
            overlays.append(panel)
            panel.orderFrontRegardless()
            if screenFrame.contains(cursor) {
                panel.makeKey()
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cancel() }
        }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.cancel() }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.cancel() }
                return nil
            }
            return event
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                Task { @MainActor [weak self] in self?.cancel() }
            }
        }

        expiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.cancel()
        }
    }

    func cancel() {
        expiryTask?.cancel()
        expiryTask = nil
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
            self.spaceObserver = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        for panel in overlays {
            (panel as? CircleOverlayPanel)?.onDismiss = nil
            (panel.contentView as? CircleOverlayCanvas)?.onFinish = nil
            panel.contentView = nil
            panel.ignoresMouseEvents = true
            panel.orderOut(nil)
            panel.close()
        }
        overlays.removeAll()
    }
}
