import Foundation
import CoreGraphics

/// A local contrast hint from an already approved, AirCue-excluded desktop
/// frame. Never requests a frame, stores text or retains an image. Coordinates
/// here use Quartz points, including displays above or left of the main one.
final class ReplyBackdrop: @unchecked Sendable {
    private struct Map {
        let display: CGRect
        let acquired: UInt64
        let luma: [UInt8]
        let columns: Int
        let rows: Int
    }
    private let lock = NSLock()
    private var maps: [Map] = []
    private var roiMaps: [Map] = []
    private static let validFor: UInt64 = 15_000_000_000
    private static let minOfferInterval: UInt64 = 150_000_000
    private static let maxROIMaps = 4
    private var acceptedAfter: UInt64 = 0
    private var update: (@MainActor @Sendable () -> Void)?
    private static let columns = 40, rows = 25

    func observe(_ handler: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { update = handler }
    }

    func clear() {
        lock.withLock {
            maps.removeAll()
            roiMaps.removeAll()
            acceptedAfter = DispatchTime.now().uptimeNanoseconds
        }
    }

    func needsRefresh(for rect: CGRect, now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                      maxAge: UInt64 = 1_500_000_000) -> Bool {
        guard !rect.isEmpty, rect.isFiniteRectForReply else { return false }
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        let snapshot: Map? = lock.withLock {
            let displayMatch = maps.first { $0.display.contains(middle) }
            let roiMatch = Self.bestMatchingROI(in: roiMaps, for: rect, now: now, validFor: Self.validFor)
            if let roiMatch, displayMatch.map({ roiMatch.acquired > $0.acquired }) ?? true {
                return roiMatch
            }
            return displayMatch
        }
        guard let snapshot else { return true }
        return now < snapshot.acquired || now - snapshot.acquired >= maxAge
    }

    func offer(_ luma: [UInt8], width: Int, height: Int, display: CGRect, ticks: UInt64, force: Bool = false) {
        let columns = Self.columns, rows = Self.rows
        guard width >= 2 * columns, height >= 2 * rows, width <= luma.count, height <= luma.count / width,
              luma.count == width * height,
              !display.isEmpty, display.isFiniteRectForReply,
              lock.withLock({ update != nil && ticks >= acceptedAfter &&
                  (maps.first(where: { $0.display == display }).map { ticks > $0.acquired && (force || ticks - $0.acquired >= Self.minOfferInterval) } ?? true)
              }) else { return }

        let tiles = Self.sampleTiles(luma, width: width, height: height, columns: columns, rows: rows)

        let handler = lock.withLock { () -> (@MainActor @Sendable () -> Void)? in
            guard ticks >= acceptedAfter else { return nil }
            maps.removeAll { ticks >= $0.acquired && ticks - $0.acquired >= Self.validFor }
            roiMaps.removeAll { ticks >= $0.acquired && ticks - $0.acquired >= Self.validFor }
            let previous = maps.first { $0.display == display }
            guard previous.map({ ticks > $0.acquired }) ?? true else { return nil }
            let prevAcquired = previous?.acquired ?? 0
            let supersededNewerROI = roiMaps.contains {
                $0.display.intersects(display) && $0.acquired > prevAcquired
            }
            let changed = supersededNewerROI
                || (previous.map { Self.hasMeaningfulChange(from: $0.luma, to: tiles) } ?? true)
            maps.removeAll { $0.display == display }
            maps.insert(Map(display: display, acquired: ticks, luma: tiles, columns: columns, rows: rows), at: 0)
            if maps.count > 8 { maps.removeLast() }
            roiMaps.removeAll { display.contains($0.display) && $0.acquired < ticks }
            return changed ? update : nil
        }
        if let handler { Task { @MainActor in handler() } }
    }

    func offerROI(_ luma: [UInt8], width: Int, height: Int, region: CGRect, ticks: UInt64, force: Bool = false) {
        let useFullGrid = width >= 2 * Self.columns && height >= 2 * Self.rows
        let columns = useFullGrid ? Self.columns : 16
        let rows = useFullGrid ? Self.rows : 10
        guard width >= 2 * columns, height >= 2 * rows, width <= luma.count, height <= luma.count / width,
              luma.count == width * height,
              !region.isEmpty, region.isFiniteRectForReply,
              lock.withLock({ update != nil && ticks >= acceptedAfter &&
                  (roiMaps.first(where: { $0.display == region }).map { ticks > $0.acquired && (force || ticks - $0.acquired >= Self.minOfferInterval) } ?? true)
              }) else { return }

        let tiles = Self.sampleTiles(luma, width: width, height: height, columns: columns, rows: rows)

        let handler = lock.withLock { () -> (@MainActor @Sendable () -> Void)? in
            guard ticks >= acceptedAfter else { return nil }
            maps.removeAll { ticks >= $0.acquired && ticks - $0.acquired >= Self.validFor }
            roiMaps.removeAll { ticks >= $0.acquired && ticks - $0.acquired >= Self.validFor }
            let previous = roiMaps.first { $0.display == region }
            guard previous.map({ ticks > $0.acquired }) ?? true else { return nil }
            let prevAcquired = previous?.acquired ?? 0
            let supersededNewerDisplay = maps.contains {
                ($0.display.contains(region.center) || $0.display.intersects(region)) && $0.acquired > prevAcquired
            }
            let changed = supersededNewerDisplay
                || (previous.map { Self.hasMeaningfulChange(from: $0.luma, to: tiles) } ?? true)
            roiMaps.removeAll { $0.display == region }
            roiMaps.insert(Map(display: region, acquired: ticks, luma: tiles, columns: columns, rows: rows), at: 0)
            while roiMaps.count > Self.maxROIMaps { roiMaps.removeLast() }
            return changed ? update : nil
        }
        if let handler { Task { @MainActor in handler() } }
    }

    func tone(under rect: CGRect, previous: ReplyTone?, now: UInt64 = DispatchTime.now().uptimeNanoseconds) -> ReplyTone? {
        guard !rect.isEmpty, rect.isFiniteRectForReply else { return nil }
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        let snapshot: Map? = lock.withLock {
            let displayMatch = maps.first {
                $0.display.contains(middle) && now >= $0.acquired && now - $0.acquired < Self.validFor
            }
            if let roiMatch = Self.bestMatchingROI(in: roiMaps, for: rect, now: now, validFor: Self.validFor),
               displayMatch.map({ roiMatch.acquired > $0.acquired }) ?? true {
                return roiMatch
            }
            return displayMatch
        }
        guard let snapshot else { return nil }
        return Self.computeTone(from: snapshot, under: rect, previous: previous)
    }

    private static func bestMatchingROI(in roiMaps: [Map], for rect: CGRect, now: UInt64, validFor: UInt64) -> Map? {
        let rectArea = rect.width * rect.height
        guard rectArea > 0 else { return nil }
        let inner = (rect.width > 4 && rect.height > 4) ? rect.insetBy(dx: 2, dy: 2) : rect
        var best: Map?
        for entry in roiMaps {
            guard now >= entry.acquired, now - entry.acquired < validFor else { continue }
            let containsInner = entry.display.contains(inner)
            let overlapOK: Bool
            if containsInner {
                overlapOK = true
            } else {
                let inter = rect.intersection(entry.display)
                overlapOK = !inter.isNull && !inter.isEmpty && (inter.width * inter.height) >= rectArea * 0.80
            }
            guard overlapOK else { continue }
            if let currentBest = best {
                if entry.acquired > currentBest.acquired { best = entry }
            } else {
                best = entry
            }
        }
        return best
    }

    private static func sampleTiles(_ luma: [UInt8], width: Int, height: Int, columns: Int, rows: Int) -> [UInt8] {
        // Take the median of 5 interior points (center + 4 quadrants) per tile
        // so thin dark text strokes on a white page (or light glyphs on a dark
        // terminal) do not distort the underlying background luminance.
        var tiles = [UInt8]()
        tiles.reserveCapacity(columns * rows)
        for row in 0..<rows {
            let y0 = row * height / rows
            let y1 = (row + 1) * height / rows
            let spanY = y1 - y0
            let cy = min(height - 1, (y0 + y1) / 2)
            let qy0 = min(height - 1, y0 + spanY / 4)
            let qy1 = min(height - 1, y0 + (spanY * 3) / 4)
            for column in 0..<columns {
                let x0 = column * width / columns
                let x1 = (column + 1) * width / columns
                let spanX = x1 - x0
                let cx = min(width - 1, (x0 + x1) / 2)
                let qx0 = min(width - 1, x0 + spanX / 4)
                let qx1 = min(width - 1, x0 + (spanX * 3) / 4)
                let median = median5(
                    luma[cy * width + cx],
                    luma[qy0 * width + qx0],
                    luma[qy0 * width + qx1],
                    luma[qy1 * width + qx0],
                    luma[qy1 * width + qx1]
                )
                tiles.append(median)
            }
        }
        return tiles
    }

    private static func computeTone(from snapshot: Map, under rect: CGRect, previous: ReplyTone?) -> ReplyTone? {
        let screen = snapshot.display
        let area = rect.intersection(screen)
        guard !area.isEmpty, area.width * area.height >= rect.width * rect.height * 0.5 else { return nil }
        let columns = snapshot.columns, rows = snapshot.rows
        func col(_ x: CGFloat) -> CGFloat { (x - screen.minX) * CGFloat(columns) / screen.width }
        func row(_ y: CGFloat) -> CGFloat { (y - screen.minY) * CGFloat(rows) / screen.height }
        let x0 = max(0, Int(floor(col(area.minX)))), x1 = min(columns, Int(ceil(col(area.maxX))))
        let y0 = max(0, Int(floor(row(area.minY)))), y1 = min(rows, Int(ceil(row(area.maxY))))
        guard x1 > x0, y1 > y0 else { return nil }

        let tileW = screen.width / CGFloat(columns)
        let tileH = screen.height / CGFloat(rows)
        let tileArea = tileW * tileH
        guard tileArea > 0 else { return nil }

        var allTiles = [(luma: UInt8, weight: CGFloat)]()
        allTiles.reserveCapacity((x1 - x0) * (y1 - y0))
        for y in y0..<y1 {
            let ty0 = screen.minY + CGFloat(y) * tileH
            let overlapH = max(0, min(area.maxY, ty0 + tileH) - max(area.minY, ty0))
            guard overlapH > 0 else { continue }
            let offset = y * columns
            for x in x0..<x1 {
                let tx0 = screen.minX + CGFloat(x) * tileW
                let overlapW = max(0, min(area.maxX, tx0 + tileW) - max(area.minX, tx0))
                let overlapArea = overlapW * overlapH
                guard overlapArea > 0 else { continue }
                allTiles.append((snapshot.luma[offset + x], overlapArea))
            }
        }
        guard !allTiles.isEmpty else { return nil }

        // Avoid 1pt border bleed on short single-line bubbles by requiring >= 25%
        // tile overlap when touching multiple tiles; fall back if none qualifies.
        var weighted = allTiles
        if allTiles.count > 1 {
            let significant = allTiles.filter { $0.weight >= tileArea * 0.25 }
            if !significant.isEmpty { weighted = significant }
        }
        weighted.sort { $0.luma < $1.luma }
        let totalWeight = weighted.reduce(CGFloat.zero) { $0 + $1.weight }
        let midpoint = totalWeight * 0.5
        var cumulative: CGFloat = 0
        var medianLuma = Int(weighted[weighted.count - 1].luma)
        for entry in weighted {
            cumulative += entry.weight
            if cumulative >= midpoint {
                medianLuma = Int(entry.luma)
                break
            }
        }

        if medianLuma <= 115 { return .white }
        if medianLuma >= 145 { return .black }
        // Mid-gray hysteresis band (116...144) avoids flickering on borderline backdrops.
        if previous == .white || previous == .black { return previous }
        return medianLuma >= 130 ? .black : .white
    }

    private static func median5(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8, _ e: UInt8) -> UInt8 {
        var v0 = a, v1 = b, v2 = c, v3 = d, v4 = e
        if v0 > v1 { swap(&v0, &v1) }
        if v3 > v4 { swap(&v3, &v4) }
        if v0 > v2 { swap(&v0, &v2) }
        if v1 > v2 { swap(&v1, &v2) }
        if v0 > v3 { swap(&v0, &v3) }
        if v2 > v3 { swap(&v2, &v3) }
        if v1 > v4 { swap(&v1, &v4) }
        if v1 > v2 { swap(&v1, &v2) }
        if v2 > v3 { swap(&v2, &v3) }
        return v2
    }

    private static func band(_ value: UInt8) -> Int {
        if value <= 115 { return 0 }
        if value >= 145 { return 2 }
        return 1
    }

    private static func hasMeaningfulChange(from old: [UInt8], to new: [UInt8]) -> Bool {
        guard old.count == new.count else { return true }
        for i in 0..<old.count {
            if band(old[i]) != band(new[i]) || abs(Int(old[i]) - Int(new[i])) >= 12 {
                return true
            }
        }
        return false
    }
}

private extension CGRect {
    var isFiniteRectForReply: Bool { minX.isFinite && minY.isFinite && maxX.isFinite && maxY.isFinite }
}
