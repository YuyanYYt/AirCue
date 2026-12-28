import AppKit
import SwiftUI

private final class OverlayPassThroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct CanvasStroke: Identifiable, Equatable {
    enum Shape: Equatable {
        case line(from: CGPoint, to: CGPoint)
        case polyline(points: [CGPoint])
        case rectangle(rect: CGRect)
        case circle(center: CGPoint, radius: CGFloat)
        case arc(center: CGPoint, radius: CGFloat, startAngle: Double, endAngle: Double)
        case arrow(from: CGPoint, to: CGPoint)
        case text1(point: CGPoint, text: String)
    }

    var id: UUID = UUID()
    var shape: Shape
    var colorName: String
    var lineWidth: CGFloat

    var centerPoint: CGPoint {
        switch shape {
        case let .line(from, to), let .arrow(from, to):
            return CGPoint(x: (from.x + to.x) * 0.5, y: (from.y + to.y) * 0.5)
        case let .polyline(points):
            guard !points.isEmpty else { return .zero }
            let sx = points.reduce(0) { $0 + $1.x }
            let sy = points.reduce(0) { $0 + $1.y }
            return CGPoint(x: sx / CGFloat(points.count), y: sy / CGFloat(points.count))
        case let .rectangle(rect):
            return CGPoint(x: rect.midX, y: rect.midY)
        case let .circle(center, _), let .arc(center, _, _, _):
            return center
        case let .text1(point, _):
            return point
        }
    }

    func translated(by dx: CGFloat, dy: CGFloat) -> CanvasStroke {
        var copy = self
        copy.id = UUID()
        switch shape {
        case let .line(from, to):
            copy.shape = .line(from: CGPoint(x: from.x + dx, y: from.y + dy), to: CGPoint(x: to.x + dx, y: to.y + dy))
        case let .polyline(points):
            copy.shape = .polyline(points: points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
        case let .rectangle(rect):
            copy.shape = .rectangle(rect: rect.offsetBy(dx: dx, dy: dy))
        case let .circle(center, radius):
            copy.shape = .circle(center: CGPoint(x: center.x + dx, y: center.y + dy), radius: radius)
        case let .arc(center, radius, startAngle, endAngle):
            copy.shape = .arc(center: CGPoint(x: center.x + dx, y: center.y + dy), radius: radius, startAngle: startAngle, endAngle: endAngle)
        case let .arrow(from, to):
            copy.shape = .arrow(from: CGPoint(x: from.x + dx, y: from.y + dy), to: CGPoint(x: to.x + dx, y: to.y + dy))
        case let .text1(point, text):
            copy.shape = .text1(point: CGPoint(x: point.x + dx, y: point.y + dy), text: text)
        }
        return copy
    }

    func hitTest(_ target: CGPoint, threshold: CGFloat) -> Bool {
        switch shape {
        case let .line(from, to), let .arrow(from, to):
            return Self.distanceToSegment(target, from, to) <= threshold
        case let .polyline(points):
            guard points.count >= 2 else { return false }
            for i in 1..<points.count {
                if Self.distanceToSegment(target, points[i - 1], points[i]) <= threshold {
                    return true
                }
            }
            return false
        case let .rectangle(rect):
            return rect.insetBy(dx: -threshold, dy: -threshold).contains(target)
        case let .circle(center, radius), let .arc(center, radius, _, _):
            let d = hypot(target.x - center.x, target.y - center.y)
            return abs(d - radius) <= threshold || d <= threshold
        case let .text1(point, _):
            return hypot(target.x - point.x, target.y - point.y) <= max(threshold, 28)
        }
    }

    private static func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x
        let dy = b.y - a.y
        let lenSq = dx * dx + dy * dy
        guard lenSq > 0.0001 else { return hypot(p.x - a.x, p.y - a.y) }
        let t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / lenSq))
        let proj = CGPoint(x: a.x + t * dx, y: a.y + t * dy)
        return hypot(p.x - proj.x, p.y - proj.y)
    }
}

private struct AnnotationOverlayView: View {
    let items: [AnnotationItem]
    let strokes: [CanvasStroke]
    let dimmingEnabled: Bool
    let dimmingColor: String
    let bgMarkerPoint: CGPoint?
    let bgMarkerDown: Bool
    let panelFrame: CGRect
    let primaryHeight: CGFloat

    private let accentBlue = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0)
    private let obsidianPill = Color(red: 20.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0)

    var body: some View {
        ZStack(alignment: .topLeading) {
            if dimmingEnabled {
                resolvedColor(dimmingColor)
                    .opacity(0.32)
            } else {
                Color.clear
            }

            ForEach(items) { item in
                let local = localRect(for: item.rect)
                itemLayer(item: item, local: local)
            }

            ForEach(strokes) { stroke in
                strokeLayer(stroke: stroke)
            }

            if let bgMarkerPoint {
                let localPt = localPoint(forQuartzPoint: bgMarkerPoint)
                Circle()
                    .fill(resolvedColor(dimmingColor).opacity(bgMarkerDown ? 0.45 : 0.2))
                    .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
                    .frame(width: bgMarkerDown ? 18 : 14, height: bgMarkerDown ? 18 : 14)
                    .position(x: localPt.x, y: localPt.y)
            }
        }
        .frame(width: panelFrame.width, height: panelFrame.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    private func localPoint(forQuartzPoint pt: CGPoint) -> CGPoint {
        let appKitY = primaryHeight - pt.y
        return CGPoint(
            x: pt.x - panelFrame.minX,
            y: panelFrame.maxY - appKitY
        )
    }

    private func localRect(for quartzRect: CGRect) -> CGRect {
        let appKitX = quartzRect.minX
        let appKitY = primaryHeight - quartzRect.maxY
        let appKitRect = CGRect(x: appKitX, y: appKitY, width: quartzRect.width, height: quartzRect.height)
        return CGRect(
            x: appKitRect.minX - panelFrame.minX,
            y: panelFrame.maxY - appKitRect.maxY,
            width: max(18, appKitRect.width),
            height: max(18, appKitRect.height)
        )
    }

    private func resolvedColor(_ name: String) -> Color {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "red": return .red
        case "blue": return accentBlue
        case "green": return .green
        case "yellow": return .yellow
        case "orange": return .orange
        case "purple": return .purple
        case "white": return .white
        case "black": return .black
        case "cyan": return .cyan
        default:
            if lower.hasPrefix("#"), (lower.count == 7 || lower.count == 9),
               let val = UInt64(lower.dropFirst(), radix: 16) {
                if lower.count == 7 {
                    let r = Double((val >> 16) & 0xFF) / 255.0
                    let g = Double((val >> 8) & 0xFF) / 255.0
                    let b = Double(val & 0xFF) / 255.0
                    return Color(red: r, green: g, blue: b)
                } else {
                    let r = Double((val >> 24) & 0xFF) / 255.0
                    let g = Double((val >> 16) & 0xFF) / 255.0
                    let b = Double((val >> 8) & 0xFF) / 255.0
                    let a = Double(val & 0xFF) / 255.0
                    return Color(red: r, green: g, blue: b, opacity: a)
                }
            }
            return accentBlue
        }
    }

    @ViewBuilder
    private func strokeLayer(stroke: CanvasStroke) -> some View {
        let color = resolvedColor(stroke.colorName)
        let lw = max(1, stroke.lineWidth)
        switch stroke.shape {
        case let .line(from, to):
            let p1 = localPoint(forQuartzPoint: from)
            let p2 = localPoint(forQuartzPoint: to)
            Path { path in
                path.move(to: p1)
                path.addLine(to: p2)
            }
            .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
            .shadow(color: color.opacity(0.35), radius: 4)

        case let .polyline(points):
            let localPts = points.map { localPoint(forQuartzPoint: $0) }
            Path { path in
                guard let first = localPts.first else { return }
                path.move(to: first)
                for pt in localPts.dropFirst() {
                    path.addLine(to: pt)
                }
            }
            .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
            .shadow(color: color.opacity(0.35), radius: 4)

        case let .rectangle(rect):
            let local = localRect(for: rect)
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(color.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(color, lineWidth: lw)
                )
                .shadow(color: color.opacity(0.4), radius: 5)
                .frame(width: local.width, height: local.height)
                .position(x: local.midX, y: local.midY)

        case let .circle(center, radius):
            let lc = localPoint(forQuartzPoint: center)
            let r = max(4, radius)
            Circle()
                .fill(color.opacity(0.10))
                .overlay(Circle().stroke(color, lineWidth: lw))
                .shadow(color: color.opacity(0.4), radius: 5)
                .frame(width: r * 2, height: r * 2)
                .position(x: lc.x, y: lc.y)

        case let .arc(center, radius, startAngle, endAngle):
            let lc = localPoint(forQuartzPoint: center)
            let r = max(4, radius)
            Path { path in
                path.addArc(
                    center: lc,
                    radius: r,
                    startAngle: .degrees(startAngle),
                    endAngle: .degrees(endAngle),
                    clockwise: false
                )
            }
            .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round))
            .shadow(color: color.opacity(0.4), radius: 4)

        case let .arrow(from, to):
            let p1 = localPoint(forQuartzPoint: from)
            let p2 = localPoint(forQuartzPoint: to)
            SegmentArrowPath(from: p1, to: p2)
                .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                .shadow(color: color.opacity(0.4), radius: 4)

        case let .text1(point, text):
            let lp = localPoint(forQuartzPoint: point)
            let px = min(max(70, lp.x), max(70, panelFrame.width - 70))
            let py = min(max(20, lp.y), max(20, panelFrame.height - 20))
            Text(text)
                .font(.system(size: max(11, min(28, stroke.lineWidth * 3.5 + 4)), weight: .semibold))
                .foregroundStyle(stroke.colorName.lowercased() == "black" ? Color.white : color)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(obsidianPill.opacity(0.88), in: Capsule())
                .overlay(Capsule().stroke(color.opacity(0.8), lineWidth: 1))
                .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                .position(x: px, y: py)
        }
    }

    @ViewBuilder
    private func itemLayer(item: AnnotationItem, local: CGRect) -> some View {
        let cx = local.midX
        let cy = local.midY
        Group {
            switch item.shape {
            case .box:
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accentBlue.opacity(0.11))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(accentBlue, lineWidth: 2.5)
                    )
                    .shadow(color: accentBlue.opacity(0.45), radius: 6)
                    .frame(width: local.width, height: local.height)
                    .position(x: cx, y: cy)
            case .circle:
                Ellipse()
                    .fill(accentBlue.opacity(0.11))
                    .overlay(Ellipse().stroke(accentBlue, lineWidth: 2.5))
                    .shadow(color: accentBlue.opacity(0.45), radius: 6)
                    .frame(width: local.width, height: local.height)
                    .position(x: cx, y: cy)
            case .arrow:
                ZStack {
                    Circle()
                        .fill(accentBlue.opacity(0.22))
                        .overlay(Circle().stroke(accentBlue, lineWidth: 2))
                        .frame(width: 22, height: 22)
                        .position(x: cx, y: cy)
                    ArrowPath(tip: CGPoint(x: cx, y: cy))
                        .stroke(accentBlue, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                        .shadow(color: .black.opacity(0.45), radius: 3)
                }
            }
            if !item.label.isEmpty {
                let placeAbove = local.minY > 44
                let pillY = placeAbove
                    ? max(20, local.minY - 18)
                    : min(panelFrame.height - 20, local.maxY + 18)
                let pillX = min(max(90, cx), max(90, panelFrame.width - 90))
                Text(item.label)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(obsidianPill.opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(accentBlue.opacity(0.85), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    .position(x: pillX, y: pillY)
            }
        }
    }
}

private struct SegmentArrowPath: Shape {
    let from: CGPoint
    let to: CGPoint
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: from)
        path.addLine(to: to)
        let dx = from.x - to.x
        let dy = from.y - to.y
        let len = max(1, hypot(dx, dy))
        let ux = dx / len
        let uy = dy / len
        let headLen: CGFloat = 12
        let cosA: CGFloat = 0.82
        let sinA: CGFloat = 0.57
        let w1 = CGPoint(x: to.x + headLen * (ux * cosA - uy * sinA),
                         y: to.y + headLen * (ux * sinA + uy * cosA))
        let w2 = CGPoint(x: to.x + headLen * (ux * cosA + uy * sinA),
                         y: to.y + headLen * (-ux * sinA + uy * cosA))
        path.move(to: w1)
        path.addLine(to: to)
        path.addLine(to: w2)
        return path
    }
}

private struct ArrowPath: Shape {
    let tip: CGPoint
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let dx: CGFloat = tip.x < 44 ? 32 : -32
        let dy: CGFloat = tip.y < 44 ? 32 : -32
        let start = CGPoint(x: tip.x + dx, y: tip.y + dy)
        let len = hypot(dx, dy)
        let ux = dx / len
        let uy = dy / len
        let end = CGPoint(x: tip.x + ux * 8, y: tip.y + uy * 8)
        path.move(to: start)
        path.addLine(to: end)
        let headLen: CGFloat = 11
        let cosA: CGFloat = 0.82
        let sinA: CGFloat = 0.57
        let w1 = CGPoint(x: end.x + headLen * (ux * cosA - uy * sinA),
                         y: end.y + headLen * (ux * sinA + uy * cosA))
        let w2 = CGPoint(x: end.x + headLen * (ux * cosA + uy * sinA),
                         y: end.y + headLen * (-ux * sinA + uy * cosA))
        path.move(to: w1)
        path.addLine(to: end)
        path.addLine(to: w2)
        return path
    }
}

@MainActor
final class AnnotationOverlayController {
    var onExpired: (() -> Void)?
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnnotationOverlayView>?
    private var dismissTask: Task<Void, Never>?
    private nonisolated(unsafe) var spaceObserver: NSObjectProtocol?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    private var activeItems: [AnnotationItem] = []
    private var activeStrokes: [CanvasStroke] = []
    private var inkClipboard: [CanvasStroke] = []
    private var dimmingEnabled = false
    private var dimmingColor = "black"
    private var bgMarkerPoint: CGPoint?
    private var bgMarkerDown = false
    private var lastBounds: CGRect = .zero

    init() {
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.clear() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.clear() }
        }
    }

    deinit {
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func show(_ items: [AnnotationItem], in windowBounds: CGRect) {
        activeItems = items
        lastBounds = windowBounds
        if activeItems.isEmpty && activeStrokes.isEmpty && !dimmingEnabled && bgMarkerPoint == nil {
            clear()
            return
        }
        render(in: windowBounds)
    }

    func apply(_ primitives: [DrawingPrimitive], in bounds: CGRect) {
        guard !primitives.isEmpty else { return }
        lastBounds = bounds

        for primitive in primitives {
            switch primitive {
            case let .line(from, to, color, size, _):
                activeStrokes.append(CanvasStroke(
                    shape: .line(from: from.global(in: bounds), to: to.global(in: bounds)),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .polyline(points, color, size, _):
                let mapped = points.map { $0.global(in: bounds) }
                if mapped.count >= 2 {
                    activeStrokes.append(CanvasStroke(
                        shape: .polyline(points: mapped),
                        colorName: color,
                        lineWidth: CGFloat(size)
                    ))
                }
            case let .rectangle(rect, color, size, _):
                let px = bounds.minX + bounds.width * rect.minX / 1000.0
                let py = bounds.minY + bounds.height * rect.minY / 1000.0
                let rw = max(4, bounds.width * rect.width / 1000.0)
                let rh = max(4, bounds.height * rect.height / 1000.0)
                activeStrokes.append(CanvasStroke(
                    shape: .rectangle(rect: CGRect(x: px, y: py, width: rw, height: rh)),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .circle(center, radius, color, size, _):
                let c = center.global(in: bounds)
                let r = max(4, min(bounds.width, bounds.height) * CGFloat(radius) / 1000.0)
                activeStrokes.append(CanvasStroke(
                    shape: .circle(center: c, radius: r),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .arc(center, radius, startAngle, endAngle, color, size, _):
                let c = center.global(in: bounds)
                let r = max(4, min(bounds.width, bounds.height) * CGFloat(radius) / 1000.0)
                activeStrokes.append(CanvasStroke(
                    shape: .arc(center: c, radius: r, startAngle: startAngle, endAngle: endAngle),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .arrow(from, to, color, size, _):
                activeStrokes.append(CanvasStroke(
                    shape: .arrow(from: from.global(in: bounds), to: to.global(in: bounds)),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .text1(point, text, color, size):
                activeStrokes.append(CanvasStroke(
                    shape: .text1(point: point.global(in: bounds), text: text.redacted),
                    colorName: color,
                    lineWidth: CGFloat(size)
                ))
            case let .background(bg):
                switch bg {
                case let .on(color):
                    dimmingEnabled = true
                    dimmingColor = color
                case .off:
                    dimmingEnabled = false
                    bgMarkerDown = false
                case let .move(point):
                    let next = point.global(in: bounds)
                    if bgMarkerDown, let prev = bgMarkerPoint {
                        activeStrokes.append(CanvasStroke(
                            shape: .line(from: prev, to: next),
                            colorName: dimmingColor,
                            lineWidth: 3
                        ))
                    }
                    bgMarkerPoint = next
                case .down:
                    bgMarkerDown = true
                case .up:
                    bgMarkerDown = false
                }
            case let .erase(point):
                let target = point.global(in: bounds)
                activeStrokes.removeAll { $0.hitTest(target, threshold: 28) }
                activeItems.removeAll { $0.rect.insetBy(dx: -24, dy: -24).contains(target) }
            case let .selection(sel):
                // Strictly local canvas-ink operation — never touches the OS pasteboard.
                switch sel {
                case .copy:
                    inkClipboard = activeStrokes
                case .cut:
                    inkClipboard = activeStrokes
                    activeStrokes.removeAll()
                case let .paste(point):
                    guard !inkClipboard.isEmpty else { break }
                    if let point {
                        let dest = point.global(in: bounds)
                        let centers = inkClipboard.map(\.centerPoint)
                        let avgX = centers.reduce(0) { $0 + $1.x } / CGFloat(centers.count)
                        let avgY = centers.reduce(0) { $0 + $1.y } / CGFloat(centers.count)
                        let dx = dest.x - avgX
                        let dy = dest.y - avgY
                        activeStrokes.append(contentsOf: inkClipboard.map { $0.translated(by: dx, dy: dy) })
                    } else {
                        activeStrokes.append(contentsOf: inkClipboard.map { $0.translated(by: 16, dy: 16) })
                    }
                }
            case .clear:
                activeItems.removeAll()
                activeStrokes.removeAll()
                dimmingEnabled = false
                bgMarkerPoint = nil
                bgMarkerDown = false
            }
        }

        if activeItems.isEmpty && activeStrokes.isEmpty && !dimmingEnabled && bgMarkerPoint == nil {
            clear()
        } else {
            render(in: bounds)
        }
    }

    private func render(in windowBounds: CGRect) {
        dismissTask?.cancel()
        dismissTask = nil

        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        let appKitWindow = CGRect(
            x: windowBounds.minX,
            y: primaryH - windowBounds.maxY,
            width: max(1, windowBounds.width),
            height: max(1, windowBounds.height)
        )
        let bestScreen: NSScreen? = NSScreen.screens
            .compactMap { screen -> (NSScreen, CGFloat)? in
                let inter = screen.frame.intersection(appKitWindow)
                guard !inter.isNull else { return nil }
                return (screen, inter.width * inter.height)
            }
            .max { $0.1 < $1.1 }?
            .0
        let panelFrame = (bestScreen ?? NSScreen.main)?.frame ?? appKitWindow.insetBy(dx: -48, dy: -48)

        let overlayPanel: NSPanel
        if let existing = panel {
            overlayPanel = existing
        } else {
            let p = OverlayPassThroughPanel(
                contentRect: panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.level = .screenSaver
            p.ignoresMouseEvents = true
            // Visible to external screen recording / OBS; AI's own SCContentFilter excludes ownApps.
            p.sharingType = .readOnly
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.setAccessibilityElement(false)
            p.isReleasedWhenClosed = false
            panel = p
            overlayPanel = p
        }

        overlayPanel.setFrame(panelFrame, display: false)
        let rootView = AnnotationOverlayView(
            items: activeItems,
            strokes: activeStrokes,
            dimmingEnabled: dimmingEnabled,
            dimmingColor: dimmingColor,
            bgMarkerPoint: bgMarkerPoint,
            bgMarkerDown: bgMarkerDown,
            panelFrame: panelFrame,
            primaryHeight: primaryH
        )
        if let hostingView {
            hostingView.rootView = rootView
            hostingView.frame = CGRect(origin: .zero, size: panelFrame.size)
        } else {
            let host = NSHostingView(rootView: rootView)
            host.frame = CGRect(origin: .zero, size: panelFrame.size)
            hostingView = host
            overlayPanel.contentView = host
        }
        overlayPanel.orderFrontRegardless()

        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled, let self else { return }
            self.clear()
            self.onExpired?()
        }
    }

    func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        activeItems.removeAll()
        activeStrokes.removeAll()
        dimmingEnabled = false
        bgMarkerPoint = nil
        bgMarkerDown = false
        panel?.orderOut(nil)
    }
}
