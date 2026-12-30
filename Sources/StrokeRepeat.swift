import CoreGraphics
import Foundation

/// Match the dispatched curve, including its traversal order. Comparing the union
/// of the vertices of both piecewise-linear paths checks every span, even when
/// the model resamples the same line or the sampler spaces its points unevenly.
struct StrokePath: Equatable, Sendable {
    let bounds: CGRect
    let points: [CGPoint]
    private let distances: [CGFloat]
    private let button: String
    private let smooth: Bool
    private let dwell: Int
    private let extent: CGFloat

    init?(action: Action, in bounds: CGRect, dispatched: [CGPoint]? = nil) {
        guard action.kind == .stroke, let raw = action.points, raw.count >= 2,
              bounds.width > 0, bounds.height > 0 else { return nil }
        self.bounds = bounds
        button = action.button?.lowercased() ?? "left"
        smooth = action.smooth ?? true
        dwell = min(1000, max(0, action.hold_end_ms ?? 45))
        let samples = dispatched ?? InputExecutor.strokeSamples(raw, in: bounds, smooth: action.smooth ?? true)
        guard let first = samples.first, samples.count >= 2 else { return nil }
        var lengths: [CGFloat] = [0]
        lengths.reserveCapacity(samples.count)
        var previous = first, span: CGFloat = 0, total: CGFloat = 0
        for p in samples.dropFirst() {
            total += hypot(p.x - previous.x, p.y - previous.y)
            lengths.append(total)
            span = max(span, max(abs(p.x - first.x), abs(p.y - first.y)))
            previous = p
        }
        self.points = samples
        distances = lengths
        extent = span
    }

    func matches(_ other: StrokePath, limit: CGFloat = 3) -> Bool {
        guard bounds == other.bounds, button == other.button, smooth == other.smooth,
              dwell == other.dwell else { return false }
        if points == other.points { return true }
        let tolerance = min(limit, min(extent, other.extent) * 0.025)
        guard let a = distances.last, let b = other.distances.last, min(a, b) > 0,
              abs(a - b) <= max(2 * tolerance, min(a, b) * 0.015) else { return false }
        func within(_ lhs: StrokePath, _ rhs: StrokePath, _ scale: CGFloat) -> Bool {
            var j = 1
            for i in lhs.points.indices {
                let d = lhs.distances[i] * scale
                while j < rhs.points.count - 1 && rhs.distances[j] < d { j += 1 }
                let start = rhs.points[j - 1], end = rhs.points[j]
                let width = rhs.distances[j] - rhs.distances[j - 1]
                let t = width > 0 ? min(1, max(0, (d - rhs.distances[j - 1]) / width)) : 0
                let dx = lhs.points[i].x - (start.x + (end.x - start.x) * t)
                let dy = lhs.points[i].y - (start.y + (end.y - start.y) * t)
                if dx * dx + dy * dy > tolerance * tolerance { return false }
            }
            return true
        }
        return within(self, other, b / a) && within(other, self, a / b)
    }

    /// Tiny marks do not provide enough independent samples to justify skipping input.
    var eligible: Bool { extent >= 24 && button == "left" }
}

/// The existing local feedback crop, kept only through verification of this action.
struct StrokePatch: Sendable {
    let rect: CGRect
    let before: [UInt8]
    let after: [UInt8]

    /// A transient, process-local digest of the observed footprint, not the
    /// cycle signature. Never serialize the crop or retain it in working memory.
    func proof(_ path: StrokePath) -> Int? {
        var hits = 0
        for (idx, p) in path.points.enumerated() {
            let x = min(158, max(1, Int((p.x - rect.minX) * 160 / rect.width)))
            let y = min(62, max(1, Int((p.y - rect.minY) * 64 / rect.height)))
            let a = path.points[max(0, idx - 1)], b = path.points[min(path.points.count - 1, idx + 1)]
            let horizontal = abs(b.x - a.x) * 160 / rect.width >= abs(b.y - a.y) * 64 / rect.height
            // Compare to both sides of the tangent. A fade or a broad popover
            // changing the entire region must not count as a path-shaped mark.
            let center = y * 160 + x
            let offset = horizontal ? 6 * 160 : 6
            guard horizontal ? (6...57).contains(y) : (6...153).contains(x) else { continue }
            let outside = max(abs(Int(before[center - offset]) - Int(after[center - offset])),
                              abs(Int(before[center + offset]) - Int(after[center + offset])))
            var found = false
            for row in (y - 1)...(y + 1) {
                let c = row * 160 + x
                for i in (c - 1)...(c + 1) where abs(Int(before[i]) - Int(after[i])) >= outside + 4 {
                    found = true
                    break
                }
                if found { break }
            }
            if found { hits += 1 }
        }
        guard hits * 2 >= path.points.count else { return nil }
        return Self.digest(after, rect: rect, path: path)
    }

    static func digest(_ values: [UInt8], rect: CGRect, path: StrokePath) -> Int {
        var hash = Hasher()
        for p in path.points {
            let x = min(158, max(1, Int((p.x - rect.minX) * 160 / rect.width)))
            let y = min(62, max(1, Int((p.y - rect.minY) * 64 / rect.height)))
            for row in (y - 1)...(y + 1) {
                let center = row * 160 + x
                let triplet = UInt32(values[center - 1]) << 16 | UInt32(values[center]) << 8 | UInt32(values[center + 1])
                hash.combine(triplet)
            }
        }
        return hash.finalize()
    }
}

/// Only constructed after a complete stroke. No image or luma grid survives
/// export to another turn. A successful second coat is progress, not a stall.
struct StrokeObservation {
    let path: StrokePath
    let window: CGRect
    let proof: Int?
    let targetChanged: Bool
    let patch: StrokePatch?
    let before: Observation
    let after: Observation

    init?(action: Action, before: Observation, after: Observation, evidence: ActionFeedback.Evidence,
          intent: String?, feedback: ActionFeedback? = nil, dispatched: [CGPoint]? = nil) {
        guard intent != "重描", [.target, .background, .screen, .unchanged].contains(evidence),
              !before.limitedSharing, !after.limitedSharing, !before.ax.secure, !after.ax.secure,
              before.bounds == after.bounds, before.effectiveWindowBounds == after.effectiveWindowBounds,
              FastBurstCycleDetector.windowKey(of: before) == FastBurstCycleDetector.windowKey(of: after),
              let path = StrokePath(action: action, in: before.bounds, dispatched: dispatched), path.eligible else { return nil }
        self.path = path
        self.before = before
        self.after = after
        window = after.effectiveWindowBounds
        let patch = (feedback ?? ActionFeedback.compare(before: before, after: after, action: action)).strokePatch
        self.patch = patch
        targetChanged = evidence == .target
        proof = targetChanged ? patch?.proof(path) : nil
    }
}

/// Compact, image-free continuation. Keep the first path as an anchor so
/// successive small offsets cannot walk away from the original stroke.
struct StrokeRun: Equatable, Sendable {
    let path: StrokePath
    let window: CGRect
    let key: String
    let rect: CGRect
    let proof: Int
    var warned = false
    var corrected = false

    func matches(_ candidate: StrokePath, window: CGRect, key: String, limit: CGFloat = 3) -> Bool {
        self.key == key && self.window == window && path.matches(candidate, limit: limit)
    }

    func stillPresent(before observation: StrokeObservation) -> Bool {
        guard let patch = observation.patch, patch.rect == rect else { return false }
        return StrokePatch.digest(patch.before, rect: rect, path: path) == proof
    }
}

/// A second pass can change the color or edges of a wide brush, even if its
/// center has identical luma. Compare a bounded full-color crop only for a
/// potential repeat. Movement anywhere in this crop favors allowing input.
/// Never export the pixels, the digest, or the ability to skip across a turn.
struct StrokeSeal: Sendable {
    private let crop: CGRect
    private let imageWidth: Int
    private let imageHeight: Int
    private let digest: Int
    let capturedTicks: UInt64

    init?(_ path: StrokePath, frame: Observation, region: CGRect) {
        let image = frame.picture.image
        let sx = CGFloat(image.width) / path.bounds.width, sy = CGFloat(image.height) / path.bounds.height
        // A smooth curve can extend beyond the control points used by ActionFeedback.
        var area = region
        for p in path.points {
            area = area.union(CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8))
        }
        let rect = CGRect(x: (area.minX - path.bounds.minX) * sx, y: (area.minY - path.bounds.minY) * sy,
                          width: area.width * sx, height: area.height * sy).integral
            .intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !rect.isEmpty, rect.width * rect.height <= 2_000_000,
              let digest = Self.digest(image, rect) else { return nil }
        self.crop = rect
        self.imageWidth = image.width
        self.imageHeight = image.height
        self.digest = digest
        capturedTicks = frame.capturedTicks
    }

    private static func digest(_ image: CGImage, _ rect: CGRect) -> Int? {
        let w = Int(rect.width), h = Int(rect.height)
        guard let part = image.cropping(to: rect),
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setBlendMode(.copy)
        context.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let bytes = context.data else { return nil }
        var hash = Hasher()
        hash.combine(bytes: UnsafeRawBufferPointer(start: bytes, count: w * h * 4))
        return hash.finalize()
    }

    func unchanged(in frame: Observation) -> Bool {
        let image = frame.picture.image
        return image.width == imageWidth && image.height == imageHeight && Self.digest(image, crop) == digest
    }
}
