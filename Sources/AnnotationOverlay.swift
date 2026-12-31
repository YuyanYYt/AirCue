import AppKit
import CoreGraphics
import SwiftUI

private final class OverlayPassThroughPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? { nil }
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

    var quartzBoundingRect: CGRect {
        let pad = max(8, lineWidth + 10)
        switch shape {
        case let .line(from, to):
            return CGRect(
                x: min(from.x, to.x),
                y: min(from.y, to.y),
                width: max(1, abs(to.x - from.x)),
                height: max(1, abs(to.y - from.y))
            ).insetBy(dx: -pad, dy: -pad)
        case let .arrow(from, to):
            let arrowPad = max(pad, 20)
            return CGRect(
                x: min(from.x, to.x),
                y: min(from.y, to.y),
                width: max(1, abs(to.x - from.x)),
                height: max(1, abs(to.y - from.y))
            ).insetBy(dx: -arrowPad, dy: -arrowPad)
        case let .polyline(points):
            guard let first = points.first else { return .null }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points.dropFirst() {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
                .insetBy(dx: -pad, dy: -pad)
        case let .rectangle(rect):
            return rect.insetBy(dx: -pad, dy: -pad)
        case let .circle(center, radius), let .arc(center, radius, _, _):
            let r = max(4, radius)
            return CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                .insetBy(dx: -pad, dy: -pad)
        case let .text1(point, _):
            return CGRect(x: point.x - 160, y: point.y - 36, width: 320, height: 72)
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

private enum OverlayPalette {
    static let accentBlue = Color(red: 10.0 / 255.0, green: 132.0 / 255.0, blue: 255.0 / 255.0)
    static let obsidianPill = Color(red: 20.0 / 255.0, green: 22.0 / 255.0, blue: 26.0 / 255.0)
    static let semanticGray = Color(red: 142.0 / 255.0, green: 142.0 / 255.0, blue: 147.0 / 255.0)

    private static func normalizedHex(_ raw: String) -> String? {
        guard raw.hasPrefix("#") else { return nil }
        let hex = raw.dropFirst().lowercased()
        guard hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        if hex.count == 3 {
            var expanded = "#"
            expanded.reserveCapacity(7)
            for ch in hex {
                expanded.append(ch)
                expanded.append(ch)
            }
            return expanded
        }
        if hex.count == 6 || hex.count == 8 {
            return "#" + hex
        }
        return nil
    }

    static func canonicalColorName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") {
            return normalizedHex(trimmed)
        }
        let lower = trimmed.lowercased()
        switch lower {
        case "red", "blue", "green", "yellow", "orange", "purple", "white", "black", "cyan", "gray":
            return lower
        case "grey":
            return "gray"
        case "violet":
            return "purple"
        case "amber":
            return "orange"
        case "teal":
            return "cyan"
        default:
            return nil
        }
    }

    static func resolvedColor(_ name: String) -> Color {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "red":
            return Color(red: 1.0, green: 59.0 / 255.0, blue: 48.0 / 255.0)
        case "blue":
            return accentBlue
        case "green":
            return Color(red: 48.0 / 255.0, green: 209.0 / 255.0, blue: 88.0 / 255.0)
        case "yellow":
            return Color(red: 1.0, green: 214.0 / 255.0, blue: 10.0 / 255.0)
        case "orange", "amber":
            return Color(red: 1.0, green: 159.0 / 255.0, blue: 10.0 / 255.0)
        case "purple", "violet":
            return Color(red: 191.0 / 255.0, green: 90.0 / 255.0, blue: 242.0 / 255.0)
        case "white":
            return .white
        case "black":
            return .black
        case "cyan", "teal":
            return Color(red: 100.0 / 255.0, green: 210.0 / 255.0, blue: 1.0)
        case "gray", "grey":
            return semanticGray
        default:
            if let hex = normalizedHex(lower), let val = UInt64(hex.dropFirst(), radix: 16) {
                if hex.count == 7 {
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

    static func haloColor(for name: String) -> Color {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "black" {
            return Color.white.opacity(0.86)
        }
        if let hex = normalizedHex(lower), let val = UInt64(hex.dropFirst(), radix: 16) {
            let r, g, b, a: Double
            if hex.count == 7 {
                r = Double((val >> 16) & 0xFF) / 255.0
                g = Double((val >> 8) & 0xFF) / 255.0
                b = Double(val & 0xFF) / 255.0
                a = 1.0
            } else {
                r = Double((val >> 24) & 0xFF) / 255.0
                g = Double((val >> 16) & 0xFF) / 255.0
                b = Double((val >> 8) & 0xFF) / 255.0
                a = Double(val & 0xFF) / 255.0
            }
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            if a > 0.3 && luma < 0.18 {
                return Color.white.opacity(0.86)
            }
        }
        return Color.black.opacity(0.68)
    }
}

private struct ColoredScreenCircleInk: View {
    private let stroke: ScreenCircle.Stroke
    private let lineWidth: CGFloat
    private let strokeColor: Color
    private let haloColor: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var progress: CGFloat = 0

    init(target: CGRect, bounds: CGRect, id: UUID, textRange: Bool = false, strokeColor: Color, haloColor: Color) {
        self.lineWidth = textRange ? 2.2 : 3.6
        self.stroke = ScreenCircle.stroke(target, in: bounds, id: id.uuidString, textRange: textRange)
        self.strokeColor = strokeColor
        self.haloColor = haloColor
    }

    var body: some View {
        ZStack {
            Path(stroke.path)
                .trim(from: 0, to: reduceMotion ? 1 : progress)
                .stroke(
                    haloColor,
                    style: StrokeStyle(lineWidth: lineWidth + 3.0, lineCap: .round, lineJoin: .round)
                )
            Path(stroke.path)
                .trim(from: 0, to: reduceMotion ? 1 : progress)
                .stroke(
                    strokeColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round)
                )
        }
        .shadow(color: .black.opacity(0.28), radius: 2.5)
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

private struct CurvedArrowGeometry {
    static func controlPoint(from: CGPoint, to: CGPoint) -> CGPoint {
        let dx = to.x - from.x
        let dy = to.y - from.y
        let dist = hypot(dx, dy)
        guard dist > 1 else { return from }
        var nx = -dy / dist
        var ny = dx / dist
        // Arch gently upward when mostly horizontal, or outward for vertical drops.
        if ny > 0.35 {
            nx = -nx
            ny = -ny
        }
        let offset = min(52.0, max(12.0, dist * 0.22))
        return CGPoint(x: (from.x + to.x) * 0.5 + nx * offset, y: (from.y + to.y) * 0.5 + ny * offset)
    }
}

private struct CurvedBezierArrowPath: Shape {
    let from: CGPoint
    let to: CGPoint

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let ctrl = CurvedArrowGeometry.controlPoint(from: from, to: to)
        path.move(to: from)
        path.addQuadCurve(to: to, control: ctrl)

        // End tangent of quadratic Bezier at t=1 is aligned along (ctrl - to).
        let tdx = ctrl.x - to.x
        let tdy = ctrl.y - to.y
        let len = max(1, hypot(tdx, tdy))
        let ux = tdx / len
        let uy = tdy / len
        let headLen: CGFloat = 13
        let cosA: CGFloat = 0.84
        let sinA: CGFloat = 0.54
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

private struct UnderlineBarPath: Shape {
    let minX: CGFloat
    let maxX: CGFloat
    let y: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: minX, y: y))
        path.addLine(to: CGPoint(x: maxX, y: y))
        return path
    }
}

private struct AnnotationOverlayView: View {
    let items: [AnnotationItem]
    let strokes: [CanvasStroke]
    let dimmingEnabled: Bool
    let dimmingColor: String
    let bgMarkerPoint: CGPoint?
    let bgMarkerDown: Bool
    let ephemeralZeroText: Bool
    let panelFrame: CGRect
    let screenFrame: CGRect
    let primaryHeight: CGFloat

    var body: some View {
        ZStack(alignment: .topLeading) {
            if dimmingEnabled {
                OverlayPalette.resolvedColor(dimmingColor)
                    .opacity(0.32)
            } else {
                Color.clear
            }

            ForEach(items) { item in
                let local = localRect(for: item.rect, minimum: item.shape == .circle ? 0 : 18)
                itemLayer(item: item, local: local)
            }

            ForEach(strokes) { stroke in
                strokeLayer(stroke: stroke)
            }

            if let bgMarkerPoint {
                let localPt = localPoint(forQuartzPoint: bgMarkerPoint)
                Circle()
                    .fill(OverlayPalette.resolvedColor(dimmingColor).opacity(bgMarkerDown ? 0.45 : 0.2))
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

    private func localRect(for quartzRect: CGRect, minimum: CGFloat = 18) -> CGRect {
        let appKitX = quartzRect.minX
        let appKitY = primaryHeight - quartzRect.maxY
        let appKitRect = CGRect(x: appKitX, y: appKitY, width: quartzRect.width, height: quartzRect.height)
        return CGRect(
            x: appKitRect.minX - panelFrame.minX,
            y: panelFrame.maxY - appKitRect.maxY,
            width: max(minimum, appKitRect.width),
            height: max(minimum, appKitRect.height)
        )
    }

    @ViewBuilder
    private func strokeLayer(stroke: CanvasStroke) -> some View {
        let color = OverlayPalette.resolvedColor(stroke.colorName)
        let halo = OverlayPalette.haloColor(for: stroke.colorName)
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
                        .stroke(halo, lineWidth: lw + 2.5)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(color, lineWidth: lw)
                )
                .shadow(color: color.opacity(0.35), radius: 4)
                .frame(width: local.width, height: local.height)
                .position(x: local.midX, y: local.midY)

        case let .circle(center, radius):
            let lc = localPoint(forQuartzPoint: center)
            let r = max(4, radius)
            Circle()
                .fill(color.opacity(0.10))
                .overlay(Circle().stroke(halo, lineWidth: lw + 2.5))
                .overlay(Circle().stroke(color, lineWidth: lw))
                .shadow(color: color.opacity(0.35), radius: 4)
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
                .stroke(halo, style: StrokeStyle(lineWidth: lw + 2.5, lineCap: .round, lineJoin: .round))
                .overlay(
                    SegmentArrowPath(from: p1, to: p2)
                        .stroke(color, style: StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round))
                )
                .shadow(color: color.opacity(0.35), radius: 4)

        case let .text1(point, text):
            if !ephemeralZeroText && !text.isEmpty {
                let lp = localPoint(forQuartzPoint: point)
                let px = min(max(70, lp.x), max(70, panelFrame.width - 70))
                let py = min(max(20, lp.y), max(20, panelFrame.height - 20))
                Text(text)
                    .font(.system(size: max(11, min(28, stroke.lineWidth * 3.5 + 4)), weight: .semibold))
                    .foregroundStyle(stroke.colorName.lowercased() == "black" ? Color.white : color)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(OverlayPalette.obsidianPill.opacity(0.88), in: Capsule())
                    .overlay(Capsule().stroke(color.opacity(0.8), lineWidth: 1))
                    .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
                    .position(x: px, y: py)
            }
        }
    }

    @ViewBuilder
    private func itemLayer(item: AnnotationItem, local: CGRect) -> some View {
        let colorKey = item.color ?? "blue"
        let semanticColor = OverlayPalette.resolvedColor(colorKey)
        let haloColor = OverlayPalette.haloColor(for: colorKey)
        let cx = local.midX
        let cy = local.midY
        let effectiveLabel = ephemeralZeroText ? "" : item.label

        Group {
            switch item.shape {
            case .box:
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(semanticColor.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(haloColor, lineWidth: 5.2)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(semanticColor, lineWidth: 2.6)
                    )
                    .shadow(color: .black.opacity(0.28), radius: 3)
                    .frame(width: local.width, height: local.height)
                    .position(x: cx, y: cy)

            case .circle:
                ColoredScreenCircleInk(
                    target: local,
                    bounds: CGRect(origin: .zero, size: panelFrame.size),
                    id: item.id,
                    textRange: item.textRange,
                    strokeColor: semanticColor,
                    haloColor: haloColor
                )

            case .underline:
                let barY = min(max(4, panelFrame.height - 4), local.maxY + 3)
                let minX = max(4, local.minX)
                let maxX = min(panelFrame.width - 4, max(minX + 18, local.maxX))
                ZStack {
                    UnderlineBarPath(minX: minX, maxX: maxX, y: barY)
                        .stroke(haloColor, style: StrokeStyle(lineWidth: 6.5, lineCap: .round))
                    UnderlineBarPath(minX: minX, maxX: maxX, y: barY)
                        .stroke(semanticColor, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                }
                .shadow(color: .black.opacity(0.28), radius: 2.5)

            case .arrow:
                if let fromPt = item.fromPoint, let toPt = item.toPoint {
                    let p1 = localPoint(forQuartzPoint: fromPt)
                    let p2 = localPoint(forQuartzPoint: toPt)
                    if hypot(p2.x - p1.x, p2.y - p1.y) >= 4 {
                        ZStack {
                            Circle()
                                .fill(semanticColor.opacity(0.22))
                                .overlay(Circle().stroke(haloColor, lineWidth: 3.5))
                                .overlay(Circle().stroke(semanticColor, lineWidth: 1.8))
                                .frame(width: 16, height: 16)
                                .position(x: p2.x, y: p2.y)
                            CurvedBezierArrowPath(from: p1, to: p2)
                                .stroke(haloColor, style: StrokeStyle(lineWidth: 6.4, lineCap: .round, lineJoin: .round))
                            CurvedBezierArrowPath(from: p1, to: p2)
                                .stroke(semanticColor, style: StrokeStyle(lineWidth: 3.2, lineCap: .round, lineJoin: .round))
                        }
                        .shadow(color: .black.opacity(0.32), radius: 3)
                    } else {
                        legacyArrow(cx: p2.x, cy: p2.y, semanticColor: semanticColor, haloColor: haloColor)
                    }
                } else {
                    legacyArrow(cx: cx, cy: cy, semanticColor: semanticColor, haloColor: haloColor)
                }
            }

            if !effectiveLabel.isEmpty {
                let appKitItemTopY = primaryHeight - item.rect.minY
                let screenTopSpace = screenFrame.maxY - appKitItemTopY
                let placeAbove = screenTopSpace > 48 && local.minY > 36
                let pillY = placeAbove
                    ? max(18, local.minY - 18)
                    : min(max(18, panelFrame.height - 18), local.maxY + 20)
                let anchorX = item.toPoint.map { localPoint(forQuartzPoint: $0).x } ?? cx
                let minPadX = min(76, panelFrame.width * 0.45)
                let pillX = min(max(minPadX, anchorX), max(minPadX, panelFrame.width - minPadX))
                Text(effectiveLabel)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.white)
                    .lineLimit(2)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(OverlayPalette.obsidianPill.opacity(0.92), in: Capsule())
                    .overlay(Capsule().stroke(semanticColor.opacity(0.88), lineWidth: 1.2))
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                    .position(x: pillX, y: pillY)
            }
        }
    }

    @ViewBuilder
    private func legacyArrow(cx: CGFloat, cy: CGFloat, semanticColor: Color, haloColor: Color) -> some View {
        ZStack {
            Circle()
                .fill(semanticColor.opacity(0.22))
                .overlay(Circle().stroke(haloColor, lineWidth: 3.6))
                .overlay(Circle().stroke(semanticColor, lineWidth: 2))
                .frame(width: 22, height: 22)
                .position(x: cx, y: cy)
            ArrowPath(tip: CGPoint(x: cx, y: cy))
                .stroke(haloColor, style: StrokeStyle(lineWidth: 6.0, lineCap: .round, lineJoin: .round))
            ArrowPath(tip: CGPoint(x: cx, y: cy))
                .stroke(semanticColor, style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round))
        }
        .shadow(color: .black.opacity(0.35), radius: 3)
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
    var onActiveMarksRectChanged: ((CGRect?) -> Void)?

    /// Raw bounding union rectangle of all currently visible marks and strokes in global
    /// **AppKit** screen coordinates (bottom-left origin; `ScreenReplyController` owns the
    /// single `+12pt` clearance padding), or `nil` when empty.
    /// (Convert to Quartz top-left coordinates via `quartzY = primaryHeight - rect.maxY`.)
    private(set) var activeMarksUnionRect: CGRect?

    /// Privacy-first zero-text mode: when `true`, labels and floating text strokes render as
    /// empty strings without ever mutating `panel.sharingType` on a visible panel.
    var ephemeralZeroText: Bool = false {
        didSet {
            guard ephemeralZeroText != oldValue, !suppressZeroTextRender, hasActiveContent else { return }
            render(in: lastBounds, resetTimer: false)
        }
    }

    private var suppressZeroTextRender = false
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnnotationOverlayView>?
    private nonisolated(unsafe) var dismissTask: Task<Void, Never>?
    private nonisolated(unsafe) var windowTrackerTask: Task<Void, Never>?
    private var trackerGeneration: UInt64 = 0
    private nonisolated(unsafe) var registeredWindowNumber: Int?
    private nonisolated(unsafe) var spaceObserver: NSObjectProtocol?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?
    private nonisolated(unsafe) var appActivateObserver: NSObjectProtocol?

    private var activeItems: [AnnotationItem] = []
    private var activeStrokes: [CanvasStroke] = []
    private var inkClipboard: [CanvasStroke] = []
    private var dimmingEnabled = false
    private var dimmingColor = "black"
    private var bgMarkerPoint: CGPoint?
    private var bgMarkerDown = false
    private var lastBounds: CGRect = .zero

    private struct AnchoredWindowState {
        let windowID: CGWindowID
        let ownerPID: pid_t
        var initialBounds: CGRect?
        var lastBounds: CGRect?
    }
    private var anchoredWindow: AnchoredWindowState?

    private var hasActiveContent: Bool {
        !activeItems.isEmpty || !activeStrokes.isEmpty || dimmingEnabled || bgMarkerPoint != nil
    }

    init() {
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let hadContent = self.hasActiveContent
                self.clear()
                if hadContent { self.onExpired?() }
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let hadContent = self.hasActiveContent
                self.clear()
                if hadContent { self.onExpired?() }
            }
        }
        appActivateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier ?? 0
            MainActor.assumeIsolated {
                guard let self, let anchor = self.anchoredWindow else { return }
                let ownPID = getpid()
                if pid != 0 && pid != anchor.ownerPID && pid != ownPID {
                    self.invalidateAnchoredMarks(
                        expectedGeneration: self.trackerGeneration,
                        expectedWindowID: anchor.windowID,
                        expectedOwnerPID: anchor.ownerPID
                    )
                }
            }
        }
    }

    deinit {
        dismissTask?.cancel()
        windowTrackerTask?.cancel()
        if let num = registeredWindowNumber, num > 0 {
            PassThroughWindowRegistry.set(num, passThrough: false)
        }
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let appActivateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivateObserver)
        }
    }

    // Called on the dedicated board for this display. User ink is never part
    // of the model's annotation list, duplicate detection or canvas clipboard.
    func addCircle(_ id: UUID, rect: CGRect, on display: CGRect) {
        if activeItems.count >= 8 { activeItems.removeFirst() }
        activeItems.append(AnnotationItem(id: id, rect: rect, shape: .circle))
        lastBounds = display
        syncAnchoredWindowTracker()
        render(in: display, resetTimer: true)
    }

    func show(_ items: [AnnotationItem], in windowBounds: CGRect, ephemeralZeroText: Bool? = nil) {
        suppressZeroTextRender = true
        if let ephemeralZeroText {
            self.ephemeralZeroText = ephemeralZeroText
        }
        suppressZeroTextRender = false
        activeItems = items
        lastBounds = windowBounds
        if !hasActiveContent {
            clear()
            return
        }
        syncAnchoredWindowTracker()
        render(in: windowBounds, resetTimer: true)
    }

    func remove(markID: String) {
        let trimmed = markID.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.caseInsensitiveCompare("all") == .orderedSame {
            clear()
            return
        }
        let beforeCount = activeItems.count
        activeItems.removeAll { item in
            if let mid = item.markID, mid.caseInsensitiveCompare(trimmed) == .orderedSame {
                return true
            }
            return item.id.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame
        }
        guard activeItems.count != beforeCount else { return }
        if !hasActiveContent {
            clear()
            return
        }
        syncAnchoredWindowTracker()
        render(in: lastBounds, resetTimer: false)
    }

    func recolor(markID: String?, color: String) {
        guard let canonical = OverlayPalette.canonicalColorName(color) else { return }
        let trimmed = markID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetAll = trimmed.isEmpty || trimmed.caseInsensitiveCompare("all") == .orderedSame
        var changed = false
        for idx in activeItems.indices {
            let matches = targetAll
                || (activeItems[idx].markID?.caseInsensitiveCompare(trimmed) == .orderedSame)
                || (activeItems[idx].id.uuidString.caseInsensitiveCompare(trimmed) == .orderedSame)
            if matches && activeItems[idx].color != canonical {
                activeItems[idx].color = canonical
                changed = true
            }
        }
        if targetAll {
            for idx in activeStrokes.indices where activeStrokes[idx].colorName != canonical {
                activeStrokes[idx].colorName = canonical
                changed = true
            }
        }
        guard changed, hasActiveContent else { return }
        render(in: lastBounds, resetTimer: false)
    }

    func apply(_ primitives: [DrawingPrimitive], in bounds: CGRect, ephemeralZeroText: Bool? = nil) {
        guard !primitives.isEmpty else { return }
        if let ephemeralZeroText {
            suppressZeroTextRender = true
            self.ephemeralZeroText = ephemeralZeroText
            suppressZeroTextRender = false
        }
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
                guard !self.ephemeralZeroText else { break }
                activeStrokes.append(CanvasStroke(
                    shape: .text1(point: point.global(in: bounds), text: SensitivePayloadFilter.redact(text).redacted),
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

        if !hasActiveContent {
            clear()
        } else {
            syncAnchoredWindowTracker()
            render(in: bounds, resetTimer: true)
        }
    }

    private func ttlSecondsForActiveItems() -> TimeInterval {
        var ttl: TimeInterval?
        for item in activeItems {
            switch item.stay?.lowercased() {
            case "awaiting":
                ttl = max(ttl ?? 0, 60)
            case "long":
                ttl = max(ttl ?? 0, 20)
            case "short":
                ttl = max(ttl ?? 0, 6)
            default:
                break
            }
        }
        return ttl ?? 12
    }

    private func itemQuartzExtent(_ item: AnnotationItem) -> CGRect {
        var extent = item.rect
        if item.shape == .circle {
            let pad = ScreenCircle.padding(item.rect.size, exponent: ScreenCircle.power(item.rect), margin: item.textRange ? 4 : 12)
            extent = extent.insetBy(dx: -pad - 8, dy: -pad - 8)
        } else if item.shape == .underline {
            extent = CGRect(x: extent.minX - 10, y: extent.minY - 8, width: max(28, extent.width) + 20, height: extent.height + 20)
        } else if item.shape == .arrow {
            if let fromPt = item.fromPoint, let toPt = item.toPoint {
                let ctrl = CurvedArrowGeometry.controlPoint(from: fromPt, to: toPt)
                let minX = min(fromPt.x, toPt.x, ctrl.x)
                let maxX = max(fromPt.x, toPt.x, ctrl.x)
                let minY = min(fromPt.y, toPt.y, ctrl.y)
                let maxY = max(fromPt.y, toPt.y, ctrl.y)
                let arrowBounds = CGRect(x: minX, y: minY, width: max(1, maxX - minX), height: max(1, maxY - minY))
                    .insetBy(dx: -24, dy: -24)
                extent = extent.union(arrowBounds)
            } else {
                extent = extent.insetBy(dx: -44, dy: -44)
            }
        } else {
            extent = extent.insetBy(dx: -14, dy: -14)
        }
        if !ephemeralZeroText && !item.label.isEmpty {
            let labelWidthPad = max(110, min(180, CGFloat(item.label.count) * 8 + 30))
            extent = CGRect(
                x: extent.minX - labelWidthPad * 0.5,
                y: extent.minY - 46,
                width: extent.width + labelWidthPad,
                height: extent.height + 92
            )
        }
        return extent
    }

    private func computeDirtyQuartzRect() -> CGRect {
        var unionRect = CGRect.null
        for item in activeItems {
            unionRect = unionRect.union(itemQuartzExtent(item))
        }
        for stroke in activeStrokes {
            if case .text1 = stroke.shape, ephemeralZeroText { continue }
            unionRect = unionRect.union(stroke.quartzBoundingRect)
        }
        if let pt = bgMarkerPoint {
            unionRect = unionRect.union(CGRect(x: pt.x - 24, y: pt.y - 24, width: 48, height: 48))
        }
        return unionRect
    }

    private func updateActiveMarksUnionRect(primaryHeight: CGFloat, screenFrame: CGRect?) {
        var rawQuartz = CGRect.null
        for item in activeItems {
            var r = item.rect
            if let f = item.fromPoint, let t = item.toPoint, item.shape == .arrow {
                let ctrl = CurvedArrowGeometry.controlPoint(from: f, to: t)
                let ab = CGRect(
                    x: min(f.x, t.x, ctrl.x),
                    y: min(f.y, t.y, ctrl.y),
                    width: max(1, max(f.x, t.x, ctrl.x) - min(f.x, t.x, ctrl.x)),
                    height: max(1, max(f.y, t.y, ctrl.y) - min(f.y, t.y, ctrl.y))
                )
                r = r.union(ab)
            }
            if item.shape == .underline {
                r = CGRect(x: r.minX, y: r.minY, width: max(18, r.width), height: r.height + 8)
            }
            rawQuartz = rawQuartz.union(r)
        }
        for stroke in activeStrokes {
            if case .text1 = stroke.shape, ephemeralZeroText { continue }
            rawQuartz = rawQuartz.union(stroke.quartzBoundingRect)
        }
        let nextRect: CGRect?
        if rawQuartz.isNull || rawQuartz.isEmpty {
            nextRect = nil
        } else {
            let appKit = CGRect(
                x: rawQuartz.minX,
                y: primaryHeight - rawQuartz.maxY,
                width: rawQuartz.width,
                height: rawQuartz.height
            )
            if let screenFrame {
                let clamped = appKit.intersection(screenFrame)
                nextRect = (!clamped.isNull && !clamped.isEmpty) ? clamped : appKit
            } else {
                nextRect = appKit
            }
        }
        if activeMarksUnionRect != nextRect {
            activeMarksUnionRect = nextRect
            onActiveMarksRectChanged?(nextRect)
        }
    }

    private func scheduleDismissTaskIfNeeded(resetTimer: Bool) {
        guard resetTimer else { return }
        dismissTask?.cancel()
        dismissTask = nil
        let ttl = ttlSecondsForActiveItems()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(ttl))
            guard !Task.isCancelled, let self else { return }
            self.clear()
            self.onExpired?()
        }
    }

    private func render(in windowBounds: CGRect, resetTimer: Bool) {
        if resetTimer {
            dismissTask?.cancel()
            dismissTask = nil
        }

        let primaryH = CGDisplayBounds(CGMainDisplayID()).height
        let appKitWindow = CGRect(
            x: windowBounds.minX,
            y: primaryH - windowBounds.maxY,
            width: max(1, windowBounds.width),
            height: max(1, windowBounds.height)
        )
        func selectBestScreen(for rect: CGRect) -> NSScreen? {
            NSScreen.screens
                .compactMap { screen -> (NSScreen, CGFloat)? in
                    let inter = screen.frame.intersection(rect)
                    guard !inter.isNull, !inter.isEmpty else { return nil }
                    return (screen, inter.width * inter.height)
                }
                .max { $0.1 < $1.1 }?
                .0
        }

        let bestScreen: NSScreen?
        let targetScreenFrame: CGRect
        let panelFrame: CGRect
        if dimmingEnabled {
            bestScreen = selectBestScreen(for: appKitWindow)
            targetScreenFrame = (bestScreen ?? NSScreen.main ?? NSScreen.screens.first)?.frame
                ?? appKitWindow.insetBy(dx: -48, dy: -48)
            updateActiveMarksUnionRect(primaryHeight: primaryH, screenFrame: bestScreen?.frame ?? NSScreen.main?.frame)
            panelFrame = targetScreenFrame
        } else {
            let dirtyQuartz = computeDirtyQuartzRect()
            guard !dirtyQuartz.isNull, !dirtyQuartz.isEmpty else {
                clear()
                return
            }
            let dirtyAppKit = CGRect(
                x: dirtyQuartz.minX,
                y: primaryH - dirtyQuartz.maxY,
                width: max(1, dirtyQuartz.width),
                height: max(1, dirtyQuartz.height)
            )
            bestScreen = selectBestScreen(for: dirtyAppKit) ?? selectBestScreen(for: appKitWindow)
            targetScreenFrame = (bestScreen ?? NSScreen.main ?? NSScreen.screens.first)?.frame
                ?? dirtyAppKit.insetBy(dx: -48, dy: -48)
            updateActiveMarksUnionRect(primaryHeight: primaryH, screenFrame: bestScreen?.frame ?? NSScreen.main?.frame)
            if let screenClampBase = (bestScreen ?? NSScreen.main)?.frame {
                let clamped = dirtyAppKit.intersection(screenClampBase)
                if !clamped.isNull && clamped.width >= 1 && clamped.height >= 1 {
                    panelFrame = clamped
                } else if bestScreen == nil {
                    panelFrame = dirtyAppKit
                } else {
                    panel?.orderOut(nil)
                    unregisterPassThrough()
                    if activeMarksUnionRect != nil {
                        activeMarksUnionRect = nil
                        onActiveMarksRectChanged?(nil)
                    }
                    scheduleDismissTaskIfNeeded(resetTimer: resetTimer)
                    return
                }
            } else {
                panelFrame = dirtyAppKit
            }
        }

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
            p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
            p.ignoresMouseEvents = true
            // Configured once at creation; never mutated on a visible panel. Privacy uses zero-text mode.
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
        let desktopClip = CGRect(
            x: panelFrame.minX,
            y: primaryH - panelFrame.maxY,
            width: panelFrame.width,
            height: panelFrame.height
        )
        let rootView = AnnotationOverlayView(
            items: activeItems.filter { desktopClip.intersects(itemQuartzExtent($0)) },
            strokes: activeStrokes,
            dimmingEnabled: dimmingEnabled,
            dimmingColor: dimmingColor,
            bgMarkerPoint: bgMarkerPoint,
            bgMarkerDown: bgMarkerDown,
            ephemeralZeroText: ephemeralZeroText,
            panelFrame: panelFrame,
            screenFrame: targetScreenFrame,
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
        registerPassThrough(overlayPanel.windowNumber)

        scheduleDismissTaskIfNeeded(resetTimer: resetTimer)
    }

    private func registerPassThrough(_ windowNumber: Int) {
        guard windowNumber > 0 else { return }
        if let previous = registeredWindowNumber, previous != windowNumber {
            PassThroughWindowRegistry.set(previous, passThrough: false)
        }
        PassThroughWindowRegistry.set(windowNumber, passThrough: true)
        registeredWindowNumber = windowNumber
    }

    private func unregisterPassThrough() {
        if let num = registeredWindowNumber, num > 0 {
            PassThroughWindowRegistry.set(num, passThrough: false)
        }
        registeredWindowNumber = nil
    }

    // MARK: - 80ms Off-Main-Thread Single-Window Translation Tracker (0% CPU when idle)

    private enum WindowProbeOutcome: Sendable {
        case unchanged
        case translated(dx: CGFloat, dy: CGFloat, currentBounds: CGRect)
        case invalidated
    }

    private nonisolated static func probeWindow(
        windowID: CGWindowID,
        ownerPID: pid_t,
        initialBounds: CGRect?,
        lastBounds: CGRect?,
        ownPID: pid_t
    ) -> WindowProbeOutcome {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return .invalidated
        }
        var targetBounds: CGRect?
        for row in rows {
            let layer = (row[kCGWindowLayer as String] as? Int) ?? -1
            let alpha = (row[kCGWindowAlpha as String] as? Double) ?? 1.0
            let onscreen = (row[kCGWindowIsOnscreen as String] as? Bool) != false
            guard layer == 0, onscreen, alpha > 0.05,
                  let dict = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  bounds.width >= 32, bounds.height >= 24,
                  bounds.midX.isFinite, bounds.midY.isFinite else {
                continue
            }
            let wid = (row[kCGWindowNumber as String] as? CGWindowID) ?? kCGNullWindowID
            let pid = (row[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if wid == windowID && pid == ownerPID {
                targetBounds = bounds
                break
            }
        }
        guard let current = targetBounds else {
            return .invalidated
        }
        // Verify no foreign normal window sits above targetBounds overlapping its area.
        for row in rows {
            let layer = (row[kCGWindowLayer as String] as? Int) ?? -1
            let alpha = (row[kCGWindowAlpha as String] as? Double) ?? 1.0
            let onscreen = (row[kCGWindowIsOnscreen as String] as? Bool) != false
            guard layer == 0, onscreen, alpha > 0.05,
                  let dict = row[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary) else {
                continue
            }
            let wid = (row[kCGWindowNumber as String] as? CGWindowID) ?? kCGNullWindowID
            let pid = (row[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            if wid == windowID && pid == ownerPID {
                break
            }
            if pid != ownPID && pid != ownerPID {
                let inter = bounds.intersection(current)
                if !inter.isNull && inter.width * inter.height > current.width * current.height * 0.35 {
                    return .invalidated
                }
            }
        }
        let baseline = initialBounds ?? current
        if abs(current.width - baseline.width) > 4.0 || abs(current.height - baseline.height) > 4.0 {
            return .invalidated
        }
        let prev = lastBounds ?? baseline
        let dx = current.minX - prev.minX
        let dy = current.minY - prev.minY
        if abs(dx) > 0.25 || abs(dy) > 0.25 {
            return .translated(dx: dx, dy: dy, currentBounds: current)
        }
        if initialBounds == nil {
            return .translated(dx: 0, dy: 0, currentBounds: current)
        }
        return .unchanged
    }

    private func syncAnchoredWindowTracker() {
        guard let firstAnchored = activeItems.first(where: { ($0.windowID ?? 0) > 0 && ($0.ownerPID ?? 0) > 0 }),
              let wid = firstAnchored.windowID,
              let pid = firstAnchored.ownerPID else {
            stopWindowTracker()
            return
        }
        trackerGeneration &+= 1
        anchoredWindow = AnchoredWindowState(
            windowID: wid,
            ownerPID: pid,
            initialBounds: nil,
            lastBounds: nil
        )
        startWindowTrackerIfNeeded()
    }

    private func startWindowTrackerIfNeeded() {
        windowTrackerTask?.cancel()
        guard let anchor = anchoredWindow else {
            windowTrackerTask = nil
            return
        }
        let gen = trackerGeneration
        let wid = anchor.windowID
        let pid = anchor.ownerPID
        let ownPID = getpid()
        var trackedInitial = anchor.initialBounds
        var trackedLast = anchor.lastBounds

        windowTrackerTask = Task.detached(priority: .utility) { [weak self] in
            var needsInitialProbe = (trackedInitial == nil)
            while !Task.isCancelled {
                if needsInitialProbe {
                    needsInitialProbe = false
                } else {
                    try? await Task.sleep(for: .milliseconds(80))
                }
                guard !Task.isCancelled, self != nil else { break }
                let outcome = AnnotationOverlayController.probeWindow(
                    windowID: wid,
                    ownerPID: pid,
                    initialBounds: trackedInitial,
                    lastBounds: trackedLast,
                    ownPID: ownPID
                )
                switch outcome {
                case .unchanged:
                    continue
                case let .translated(dx, dy, currentBounds):
                    if trackedInitial == nil { trackedInitial = currentBounds }
                    trackedLast = currentBounds
                    if abs(dx) > 0.25 || abs(dy) > 0.25 {
                        await MainActor.run { [weak self] in
                            guard let self, self.trackerGeneration == gen else { return }
                            self.applyWindowTranslation(dx: dx, dy: dy, currentBounds: currentBounds, windowID: wid, ownerPID: pid)
                        }
                    } else {
                        await MainActor.run { [weak self] in
                            guard let self, self.trackerGeneration == gen,
                                  var currentAnchor = self.anchoredWindow,
                                  currentAnchor.windowID == wid, currentAnchor.ownerPID == pid else { return }
                            if currentAnchor.initialBounds == nil { currentAnchor.initialBounds = currentBounds }
                            currentAnchor.lastBounds = currentBounds
                            self.anchoredWindow = currentAnchor
                        }
                    }
                case .invalidated:
                    await MainActor.run { [weak self] in
                        guard let self, self.trackerGeneration == gen else { return }
                        self.invalidateAnchoredMarks(expectedGeneration: gen, expectedWindowID: wid, expectedOwnerPID: pid)
                    }
                    return
                }
            }
        }
    }

    private func stopWindowTracker() {
        trackerGeneration &+= 1
        windowTrackerTask?.cancel()
        windowTrackerTask = nil
        anchoredWindow = nil
    }

    private func applyWindowTranslation(dx: CGFloat, dy: CGFloat, currentBounds: CGRect, windowID: CGWindowID, ownerPID: pid_t) {
        guard var anchor = anchoredWindow, anchor.windowID == windowID, anchor.ownerPID == ownerPID else { return }
        if anchor.initialBounds == nil { anchor.initialBounds = currentBounds }
        anchor.lastBounds = currentBounds
        anchoredWindow = anchor

        var movedAny = false
        activeItems = activeItems.map { item in
            guard item.windowID == windowID, item.ownerPID == ownerPID else { return item }
            movedAny = true
            return AnnotationItem(
                id: item.id,
                rect: item.rect.offsetBy(dx: dx, dy: dy),
                shape: item.shape,
                label: item.label,
                createdAt: item.createdAt,
                textRange: item.textRange,
                contextRect: item.contextRect?.offsetBy(dx: dx, dy: dy),
                color: item.color,
                markID: item.markID,
                stay: item.stay,
                fromPoint: item.fromPoint.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                toPoint: item.toPoint.map { CGPoint(x: $0.x + dx, y: $0.y + dy) },
                windowID: item.windowID,
                ownerPID: item.ownerPID
            )
        }
        if movedAny {
            lastBounds = currentBounds
            render(in: currentBounds, resetTimer: false)
        }
    }

    private func invalidateAnchoredMarks(
        expectedGeneration: UInt64? = nil,
        expectedWindowID: CGWindowID? = nil,
        expectedOwnerPID: pid_t? = nil
    ) {
        if let expectedGeneration, trackerGeneration != expectedGeneration { return }
        guard let anchor = anchoredWindow else { return }
        if let expectedWindowID, anchor.windowID != expectedWindowID { return }
        if let expectedOwnerPID, anchor.ownerPID != expectedOwnerPID { return }
        stopWindowTracker()
        let beforeCount = activeItems.count
        activeItems.removeAll { ($0.windowID ?? 0) > 0 && ($0.ownerPID ?? 0) > 0 }
        guard activeItems.count != beforeCount else { return }
        if !hasActiveContent {
            clear()
            onExpired?()
        } else {
            render(in: lastBounds, resetTimer: false)
        }
    }

    func clear() {
        dismissTask?.cancel()
        dismissTask = nil
        stopWindowTracker()
        activeItems.removeAll()
        activeStrokes.removeAll()
        dimmingEnabled = false
        bgMarkerPoint = nil
        bgMarkerDown = false
        panel?.orderOut(nil)
        unregisterPassThrough()
        if activeMarksUnionRect != nil {
            activeMarksUnionRect = nil
            onActiveMarksRectChanged?(nil)
        }
    }
}
