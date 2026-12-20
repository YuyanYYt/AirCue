import Foundation

/// Coordinates are in AppKit screen points throughout this calculation.
enum OverlayPlacement {
    static func frame(visible:CGRect,size:CGSize,current:CGRect?,avoiding:[CGRect])->CGRect {
        let outer=visible.insetBy(dx:8,dy:8)
        let top=outer.maxY-size.height
        var choices=[CGRect]()
        if let current,current.size==size,visible.contains(current) {choices.append(current)}
        if let current,current.size != size {
            let anchored = CGRect(
                x: (current.midX - size.width / 2).rounded(),
                y: (current.maxY - size.height).rounded(),
                width: size.width,
                height: size.height
            )
            if visible.contains(anchored) { choices.append(anchored) }
        }
        for y in [top,outer.minY] {
            for x in [outer.midX-size.width/2,outer.maxX-size.width,outer.minX] {
                choices.append(CGRect(x:x.rounded(),y:y.rounded(),width:size.width,height:size.height))
            }
        }
        // A persistent status refresh must not undo an earlier avoidance move.
        // Try the opposite edge if a long search bar spans the whole toolbar.
        func overlap(_ rect:CGRect)->CGFloat {
            avoiding.reduce(0) {score,r in
                let cut=rect.intersection(r)
                return score+(cut.isNull ? 0:cut.width*cut.height)
            }
        }
        return choices.min{overlap($0)<overlap($1)}!
    }
    static func protectedArea(_ point:CGPoint,control:CGRect?,primaryHeight:CGFloat)->CGRect {
        let anchor=CGPoint(x:point.x,y:primaryHeight-point.y)
        let margin=CGRect(x:anchor.x-88,y:anchor.y-52,width:176,height:104)
        guard let control,control.contains(point),control.height<=124,control.width<=1800 else {return margin}
        return margin.union(CGRect(x:control.minX,y:primaryHeight-control.maxY,width:control.width,
                                   height:control.height).insetBy(dx:-16,dy:-12))
    }

    static func clampedOrigin(for origin: CGPoint, size: CGSize, screens: [CGRect]) -> CGPoint {
        guard !screens.isEmpty else { return origin }
        let center = CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
        let target = screens.first(where: { $0.contains(center) })
            ?? screens.min(by: { distanceSquared(from: center, to: $0) < distanceSquared(from: center, to: $1) })!
        let maxX = max(target.minX, target.maxX - size.width)
        let maxY = max(target.minY, target.maxY - size.height)
        return CGPoint(
            x: min(max(origin.x, target.minX), maxX).rounded(),
            y: min(max(origin.y, target.minY), maxY).rounded()
        )
    }

    static func reviewPanelFrame(visible: CGRect, size: CGSize) -> CGRect {
        let outer = visible.insetBy(dx: 8, dy: 8)
        let w = min(size.width, max(240, outer.width))
        let h = min(size.height, max(240, outer.height))
        let x = min(max(outer.minX, (outer.midX - w / 2).rounded()), max(outer.minX, outer.maxX - w))
        let y = min(max(outer.minY, (outer.midY - h / 2).rounded()), max(outer.minY, outer.maxY - h))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    private static func distanceSquared(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx: CGFloat
        if point.x < rect.minX { dx = rect.minX - point.x }
        else if point.x > rect.maxX { dx = point.x - rect.maxX }
        else { dx = 0 }
        let dy: CGFloat
        if point.y < rect.minY { dy = rect.minY - point.y }
        else if point.y > rect.maxY { dy = point.y - rect.maxY }
        else { dy = 0 }
        return dx * dx + dy * dy
    }
}
