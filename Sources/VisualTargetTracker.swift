import AppKit
import CoreGraphics
import Foundation

// MARK: - Compact Downsampled Tracker Frame

/// Compact downsampled RGBA8888 frame buffer in Quartz global display/window coordinates.
/// Row 0 in `bytes` corresponds to the visual top (`frameBounds.minY`), matching Quartz coordinates.
struct TrackerFrame: Sendable {
    let width: Int
    let height: Int
    /// Tightly packed 4-byte `[R, G, B, X]` pixels (`width * height * 4` bytes).
    let bytes: [UInt8]
    /// Monotonic capture timestamp in seconds.
    let timestamp: Double
    /// Global Quartz screen bounds corresponding to `[0..<width, 0..<height]`.
    let frameBounds: CGRect

    var byteCount: Int { bytes.count }

    var isValidBuffer: Bool {
        width >= 16 && height >= 16 &&
        bytes.count == width * height * 4 &&
        frameBounds.width > 0 && frameBounds.height > 0 &&
        frameBounds.minX.isFinite && frameBounds.minY.isFinite &&
        frameBounds.width.isFinite && frameBounds.height.isFinite
    }

    init(width: Int, height: Int, bytes: [UInt8], timestamp: Double, frameBounds: CGRect) {
        self.width = width
        self.height = height
        self.bytes = bytes
        self.timestamp = timestamp
        self.frameBounds = frameBounds
    }

    static func monotonicNow() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0
    }

    /// Downsamples a `CGImage` into a compact RGBA buffer using low-quality CoreGraphics
    /// interpolation (~1-2ms on Apple Silicon). When `exactSize` is specified, renders
    /// deterministically into `(max(2, exact.width), max(2, exact.height))` with zero aspect drift;
    /// otherwise never upscales beyond native dimensions or `maxDim`.
    static func from(
        cgImage: CGImage,
        timestamp: Double = monotonicNow(),
        frameBounds: CGRect,
        exactSize: (width: Int, height: Int)? = nil,
        maxDim: Int = 640
    ) -> TrackerFrame? {
        guard cgImage.width >= 16, cgImage.height >= 16,
              frameBounds.width > 0, frameBounds.height > 0 else {
            return nil
        }
        let targetW: Int
        let targetH: Int
        if let exact = exactSize {
            targetW = max(2, exact.width)
            targetH = max(2, exact.height)
        } else {
            guard maxDim >= 16 else { return nil }
            let maxSrc = max(cgImage.width, cgImage.height)
            let scale = min(1.0, Double(maxDim) / Double(maxSrc))
            targetW = max(16, Int((Double(cgImage.width) * scale).rounded()))
            targetH = max(16, Int((Double(cgImage.height) * scale).rounded()))
        }
        var bytes = [UInt8](repeating: 0, count: targetW * targetH * 4)
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let drawn: Bool = bytes.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: targetW,
                      height: targetH,
                      bitsPerComponent: 8,
                      bytesPerRow: targetW * 4,
                      space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            return true
        }
        guard drawn else { return nil }
        return TrackerFrame(
            width: targetW,
            height: targetH,
            bytes: bytes,
            timestamp: timestamp,
            frameBounds: frameBounds
        )
    }

    func sameGeometry(as other: TrackerFrame) -> Bool {
        width == other.width &&
        height == other.height &&
        frameBounds.close(to: other.frameBounds, tolerance: 1.0)
    }

    func globalToTracker(_ point: CGPoint) -> CGPoint {
        let sx = CGFloat(width) / max(1, frameBounds.width)
        let sy = CGFloat(height) / max(1, frameBounds.height)
        return CGPoint(
            x: (point.x - frameBounds.minX) * sx,
            y: (point.y - frameBounds.minY) * sy
        )
    }

    func trackerToGlobal(_ point: CGPoint) -> CGPoint {
        let sx = frameBounds.width / CGFloat(max(1, width))
        let sy = frameBounds.height / CGFloat(max(1, height))
        return CGPoint(
            x: frameBounds.minX + point.x * sx,
            y: frameBounds.minY + point.y * sy
        )
    }

    func globalSizeToTracker(_ size: CGSize) -> CGSize {
        let sx = CGFloat(width) / max(1, frameBounds.width)
        let sy = CGFloat(height) / max(1, frameBounds.height)
        return CGSize(width: abs(size.width) * sx, height: abs(size.height) * sy)
    }

    func trackerVelocityToGlobal(_ velocity: CGPoint) -> CGPoint {
        let sx = frameBounds.width / CGFloat(max(1, width))
        let sy = frameBounds.height / CGFloat(max(1, height))
        return CGPoint(x: velocity.x * sx, y: velocity.y * sy)
    }

    func globalVelocityToTracker(_ velocity: CGPoint) -> CGPoint {
        let sx = CGFloat(width) / max(1, frameBounds.width)
        let sy = CGFloat(height) / max(1, frameBounds.height)
        return CGPoint(x: velocity.x * sx, y: velocity.y * sy)
    }
}

// MARK: - Lazy Ring Buffer (Zero Idle Memory / CPU)

/// Thread-safe lazy frame ring buffer for temporal catch-up between a grounding reference frame
/// and live video frames. Allocates and retains ZERO frames while disarmed.
final class TargetFrameBuffer: @unchecked Sendable {
    let maxFrames: Int
    let maxBytes: Int
    let maxAgeSeconds: Double

    private let lock = NSLock()
    private var _isArmed: Bool = false
    private var frames: [TrackerFrame] = []
    private var currentBytes: Int = 0

    init(
        maxFrames: Int = 60,
        maxBytes: Int = 64 * 1024 * 1024,
        maxAgeSeconds: Double = 4.0
    ) {
        self.maxFrames = max(1, maxFrames)
        self.maxBytes = max(1024 * 1024, maxBytes)
        self.maxAgeSeconds = max(0.5, maxAgeSeconds)
    }

    var isArmed: Bool {
        lock.withLock { _isArmed }
    }

    var count: Int {
        lock.withLock { frames.count }
    }

    var totalBytes: Int {
        lock.withLock { currentBytes }
    }

    var latestFrame: TrackerFrame? {
        lock.withLock { frames.last }
    }

    func arm() {
        lock.withLock {
            _isArmed = true
        }
    }

    /// Disarms the ring buffer and immediately releases 100% of retained frame memory.
    func disarm() {
        lock.withLock {
            _isArmed = false
            frames.removeAll(keepingCapacity: false)
            currentBytes = 0
        }
    }

    /// Immediately releases all buffered frames without changing armed state.
    func clear() {
        lock.withLock {
            frames.removeAll(keepingCapacity: false)
            currentBytes = 0
        }
    }

    /// Pushes a frame only while armed. Returns `true` if stored.
    @discardableResult
    func push(_ frame: TrackerFrame) -> Bool {
        guard frame.isValidBuffer else { return false }
        return lock.withLock {
            guard _isArmed else { return false }
            if let last = frames.last {
                if frame.timestamp <= last.timestamp {
                    return false
                }
                if !last.sameGeometry(as: frame) {
                    frames.removeAll(keepingCapacity: false)
                    currentBytes = 0
                }
            }
            frames.append(frame)
            currentBytes += frame.byteCount
            while frames.count > maxFrames ||
                  (frames.count > 1 && currentBytes > maxBytes) ||
                  (frames.count > 1 && frame.timestamp - frames[0].timestamp > maxAgeSeconds) {
                let removed = frames.removeFirst()
                currentBytes = max(0, currentBytes - removed.byteCount)
            }
            return true
        }
    }

    func frames(after startTimestamp: Double, upTo endTimestamp: Double = .infinity) -> [TrackerFrame] {
        lock.withLock {
            frames.filter { $0.timestamp > startTimestamp && $0.timestamp <= endTimestamp }
        }
    }

    func frameNearest(to timestamp: Double, maxDelta: Double = 0.5) -> TrackerFrame? {
        lock.withLock {
            var best: TrackerFrame?
            var bestDelta = Double.infinity
            for frame in frames {
                let d = abs(frame.timestamp - timestamp)
                if d < bestDelta {
                    bestDelta = d
                    best = frame
                }
            }
            guard bestDelta <= maxDelta else { return nil }
            return best
        }
    }

    func snapshot() -> [TrackerFrame] {
        lock.withLock { frames }
    }
}

// MARK: - Bbox-Adaptive Sparse Color+Edge Visual Tracker

struct TrackStepResult: Sendable, Equatable {
    let timestamp: Double
    let trackerPoint: CGPoint
    let globalPoint: CGPoint
    let velocityPtPerSec: CGPoint
    let score: Double
    let secondPeakScore: Double
    let distinctiveness: Double
    let unoccludedSamples: Int
    let totalSamples: Int
    let ambiguous: Bool
    let weak: Bool
    let lost: Bool
    let geometryChanged: Bool
    let failureReason: String?
}

struct CatchUpResult: Sendable, Equatable {
    let stepsReplayed: Int
    let lastStep: TrackStepResult?
    let succeeded: Bool
    let failureReason: String?
}

/// General-purpose, bbox-adaptive sparse color+edge visual target tracker with dynamic
/// self-occlusion masking, reference-frame temporal catch-up, peak-to-sidelobe ambiguity
/// detection, and fail-closed loss tracking.
final class AdaptiveVisualTracker {
    static let defaultBoxGlobal = CGSize(width: 140, height: 80)
    static let minBoxTrackerWidth: Double = 16.0
    static let maxBoxTrackerWidth: Double = 260.0
    static let minBoxTrackerHeight: Double = 16.0
    static let maxBoxTrackerHeight: Double = 220.0
    static let maxFeatures: Int = 128
    static let minRequiredSamples: Int = 6
    static let weakScoreThreshold: Double = 0.35
    static let ambiguityMargin: Double = 0.04
    static let ambiguityMinSecondPeak: Double = 0.25
    static let maxSpeedPtPerSec: Double = 2400.0
    static let defaultMaxLeadMs: Double = 85.0
    static let consecutiveWeakLimit: Int = 2

    private struct Feature {
        let ox: Int
        let oy: Int
        var weight: Double
        let isOuterMargin: Bool
        let isInnerRim: Bool
        let rInf: Double
        let lR: Int, lG: Int, lB: Int
        let rR: Int, rG: Int, rB: Int
        let uR: Int, uG: Int, uB: Int
        let dR: Int, dG: Int, dB: Int
        let gxR: Int, gxG: Int, gxB: Int
        let gyR: Int, gyG: Int, gyB: Int
        let gradNorm: Double
    }

    private struct TrailSample {
        let timestamp: Double
        let point: CGPoint
    }

    private struct PostPressIdentitySample {
        let coreSim: Double
        let coreEdge: Double
    }

    let referenceFrame: TrackerFrame
    let referenceAnchorTracker: CGPoint
    private(set) var targetBoxTracker: CGSize
    let samplingStride: Int
    let tapOffset: Int

    private var features: [Feature] = []
    private var halfFeatures: [Feature] = []
    private var trail: [TrailSample] = []
    private var hasVelocitySample: Bool = false
    private var occlusionRecalibrationCount: Int = 0
    private(set) var carrierFeatureCount: Int = 0
    private var postPressSettledFrames: Int = 0
    private var postPressCoreFeatures: [Feature] = []
    private var postPressHistory: [PostPressIdentitySample] = []

    /// Occlusion rectangle stored relative to the live pointer position in tracker pixels.
    /// Remains `nil` when no tool/cursor self-occlusion appears (100% of features participate).
    private(set) var occlusionOffsetRect: CGRect?

    private(set) var currentTrackerPoint: CGPoint
    private(set) var velocityTrackerPxPerSec: CGPoint = .zero
    private(set) var lastTimestamp: Double
    private(set) var lastScore: Double = 1.0
    private(set) var lastSecondPeakScore: Double = 0.0
    private(set) var lastDistinctiveness: Double = 1.0
    private(set) var lastUnoccludedSamples: Int = 0
    private(set) var consecutiveWeakFrames: Int = 0
    private(set) var isAmbiguous: Bool = false
    private(set) var isLost: Bool = false
    private(set) var stepsProcessed: Int = 0

    var featureCount: Int { features.count }
    var coreFeatureCount: Int { features.reduce(0) { $0 + ($1.isOuterMargin ? 0 : 1) } }
    var innerRimFeatureCount: Int { features.reduce(0) { $0 + ($1.isInnerRim ? 1 : 0) } }
    var outerMarginFeatureCount: Int { features.reduce(0) { $0 + ($1.isOuterMargin ? 1 : 0) } }
    var isValid: Bool { features.count >= Self.minRequiredSamples && referenceFrame.isValidBuffer }

    var currentGlobalPoint: CGPoint {
        referenceFrame.trackerToGlobal(currentTrackerPoint)
    }

    var velocityPtPerSec: CGPoint {
        referenceFrame.trackerVelocityToGlobal(velocityTrackerPxPerSec)
    }

    init(
        referenceFrame: TrackerFrame,
        anchorGlobal: CGPoint,
        targetBoxGlobal: CGSize? = nil,
        latestFrame: TrackerFrame? = nil
    ) {
        self.referenceFrame = referenceFrame
        let anchorTracker = referenceFrame.globalToTracker(anchorGlobal)
        let clampedAnchor = CGPoint(
            x: max(0, min(CGFloat(max(0, referenceFrame.width - 1)), anchorTracker.x)),
            y: max(0, min(CGFloat(max(0, referenceFrame.height - 1)), anchorTracker.y))
        )
        self.referenceAnchorTracker = clampedAnchor
        self.currentTrackerPoint = clampedAnchor
        self.lastTimestamp = referenceFrame.timestamp

        let effectiveBoxGlobal: CGSize = {
            if let b = targetBoxGlobal, b.width.isFinite, b.height.isFinite, b.width > 1, b.height > 1 {
                return b
            }
            return Self.defaultBoxGlobal
        }()
        let rawBoxTracker = referenceFrame.globalSizeToTracker(effectiveBoxGlobal)
        let boxW = max(Self.minBoxTrackerWidth, min(Self.maxBoxTrackerWidth, Double(rawBoxTracker.width)))
        let boxH = max(Self.minBoxTrackerHeight, min(Self.maxBoxTrackerHeight, Double(rawBoxTracker.height)))
        self.targetBoxTracker = CGSize(width: boxW, height: boxH)

        // Adaptive sampling stride so tiny 30x30pt buttons yield 30-50+ crisp samples
        // while large objects yield ~128 samples in < 2ms.
        let step = max(2, min(10, Int(min(boxW, boxH) / 7.0)))
        self.samplingStride = step
        let tap = min(boxW, boxH) <= 28.0 ? 1 : 2
        self.tapOffset = tap

        self.trail = [TrailSample(timestamp: referenceFrame.timestamp, point: clampedAnchor)]

        guard referenceFrame.isValidBuffer else {
            self.lastUnoccludedSamples = 0
            return
        }

        self.features = Self.extractFeatures(
            from: referenceFrame,
            anchorX: Int(clampedAnchor.x.rounded()),
            anchorY: Int(clampedAnchor.y.rounded()),
            boxW: boxW,
            boxH: boxH,
            step: step,
            tap: tap,
            latestFrame: latestFrame
        )
        if min(boxW, boxH) >= 24.0, referenceFrame.width >= 64, referenceFrame.height >= 64,
           let halfRef = Self.downsample2x(referenceFrame) {
            let halfLatest = latestFrame.flatMap { Self.downsample2x($0) }
            let halfBoxW = max(12.0, boxW * 0.5)
            let halfBoxH = max(12.0, boxH * 0.5)
            let halfStep = max(2, min(6, Int(min(halfBoxW, halfBoxH) / 6.0)))
            let halfExtracted = Self.extractFeatures(
                from: halfRef,
                anchorX: Int((clampedAnchor.x * 0.5).rounded()),
                anchorY: Int((clampedAnchor.y * 0.5).rounded()),
                boxW: halfBoxW,
                boxH: halfBoxH,
                step: halfStep,
                tap: 1,
                latestFrame: halfLatest,
                maxCount: 48
            )
            self.halfFeatures = halfExtracted
        }
        self.lastUnoccludedSamples = self.features.count
    }

    /// Fast 2x2 box-averaged half-resolution downsample for anti-aliased coarse pyramid search.
    private static func downsample2x(_ frame: TrackerFrame) -> TrackerFrame? {
        let hw = frame.width / 2
        let hh = frame.height / 2
        guard hw >= 16, hh >= 16, frame.isValidBuffer else { return nil }
        var out = [UInt8](repeating: 255, count: hw * hh * 4)
        let sw = frame.width
        frame.bytes.withUnsafeBufferPointer { srcBuf in
            out.withUnsafeMutableBufferPointer { dstBuf in
                guard let s = srcBuf.baseAddress, let d = dstBuf.baseAddress else { return }
                for hy in 0..<hh {
                    let sy0 = (hy * 2) * sw
                    let sy1 = sy0 + sw
                    let dRow = hy * hw
                    for hx in 0..<hw {
                        let sx = hx * 2
                        let i00 = (sy0 + sx) * 4
                        let i01 = i00 + 4
                        let i10 = (sy1 + sx) * 4
                        let i11 = i10 + 4
                        let di = (dRow + hx) * 4
                        d[di]     = UInt8((Int(s[i00])     + Int(s[i01])     + Int(s[i10])     + Int(s[i11])     + 2) >> 2)
                        d[di + 1] = UInt8((Int(s[i00 + 1]) + Int(s[i01 + 1]) + Int(s[i10 + 1]) + Int(s[i11 + 1]) + 2) >> 2)
                        d[di + 2] = UInt8((Int(s[i00 + 2]) + Int(s[i01 + 2]) + Int(s[i10 + 2]) + Int(s[i11 + 2]) + 2) >> 2)
                    }
                }
            }
        }
        return TrackerFrame(width: hw, height: hh, bytes: out, timestamp: frame.timestamp, frameBounds: frame.frameBounds)
    }

    private static func extractFeatures(
        from frame: TrackerFrame,
        anchorX: Int,
        anchorY: Int,
        boxW: Double,
        boxH: Double,
        step: Int,
        tap: Int,
        latestFrame: TrackerFrame?,
        maxCount: Int = maxFeatures
    ) -> [Feature] {
        let w = frame.width
        let h = frame.height
        let margin = tap + 1
        let tapBytes = tap * 4
        let rowTapBytes = tap * w * 4

        let coreHalfW = max(6, Int((boxW * 0.5).rounded()))
        let coreHalfH = max(6, Int((boxH * 0.5).rounded()))
        let collarX = min(6, max(2, Int((boxW * 0.06).rounded())))
        let collarY = min(6, max(2, Int((boxH * 0.06).rounded())))
        let sampleHalfW = coreHalfW + collarX
        let sampleHalfH = coreHalfH + collarY
        let invNormX = 1.0 / Double(max(1, sampleHalfW * sampleHalfW))
        let invNormY = 1.0 / Double(max(1, sampleHalfH * sampleHalfH))
        let subStep = step <= 3 ? 1 : 2

        var extracted: [Feature] = []
        extracted.reserveCapacity(192)
        var occupiedKeys = Set<Int>()

        func scanPass(halfW: Int, halfH: Int, minGradient: Int, allowOuter: Bool) {
            frame.bytes.withUnsafeBufferPointer { buf in
                guard let basePtr = buf.baseAddress else { return }
                var dy = -halfH
                while dy <= halfH {
                    var dx = -halfW
                    while dx <= halfW {
                        var bestGrad = minGradient - 1
                        var bestOx = 0
                        var bestOy = 0
                        var found = false

                        var j = 0
                        while j < step {
                            let oy = dy + j
                            if abs(oy) <= halfH {
                                let py = anchorY + oy
                                if py >= margin && py < h - margin {
                                    let rowOffset = py * w
                                    var i = 0
                                    while i < step {
                                        let ox = dx + i
                                        if abs(ox) <= halfW {
                                            let px = anchorX + ox
                                            if px >= margin && px < w - margin {
                                                let isOuter = abs(ox) > coreHalfW || abs(oy) > coreHalfH
                                                if allowOuter || !isOuter {
                                                    let base = (rowOffset + px) * 4
                                                    let iL = base - tapBytes
                                                    let iR = base + tapBytes
                                                    let iU = base - rowTapBytes
                                                    let iD = base + rowTapBytes
                                                    let g =
                                                        abs(Int(basePtr[iR]) - Int(basePtr[iL])) +
                                                        abs(Int(basePtr[iR + 1]) - Int(basePtr[iL + 1])) +
                                                        abs(Int(basePtr[iR + 2]) - Int(basePtr[iL + 2])) +
                                                        abs(Int(basePtr[iD]) - Int(basePtr[iU])) +
                                                        abs(Int(basePtr[iD + 1]) - Int(basePtr[iU + 1])) +
                                                        abs(Int(basePtr[iD + 2]) - Int(basePtr[iU + 2]))
                                                    if g > bestGrad {
                                                        bestGrad = g
                                                        bestOx = ox
                                                        bestOy = oy
                                                        found = true
                                                    }
                                                }
                                            }
                                        }
                                        i += subStep
                                    }
                                }
                            }
                            j += subStep
                        }

                        if found {
                            let px = anchorX + bestOx
                            let py = anchorY + bestOy
                            let key = py * w + px
                            if occupiedKeys.insert(key).inserted {
                                let base = key * 4
                                let iL = base - tapBytes
                                let iR = base + tapBytes
                                let iU = base - rowTapBytes
                                let iD = base + rowTapBytes

                                let lR = Int(basePtr[iL]), lG = Int(basePtr[iL + 1]), lB = Int(basePtr[iL + 2])
                                let rR = Int(basePtr[iR]), rG = Int(basePtr[iR + 1]), rB = Int(basePtr[iR + 2])
                                let uR = Int(basePtr[iU]), uG = Int(basePtr[iU + 1]), uB = Int(basePtr[iU + 2])
                                let dR = Int(basePtr[iD]), dG = Int(basePtr[iD + 1]), dB = Int(basePtr[iD + 2])

                                let gxR = rR - lR, gxG = rG - lG, gxB = rB - lB
                                let gyR = dR - uR, gyG = dG - uG, gyB = dB - uB
                                let gradNormSq = gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB
                                let gradNorm = sqrt(Double(gradNormSq))

                                let rInf = max(
                                    Double(abs(bestOx)) / Double(max(1, coreHalfW)),
                                    Double(abs(bestOy)) / Double(max(1, coreHalfH))
                                )
                                let isOuter = abs(bestOx) > coreHalfW || abs(bestOy) > coreHalfH
                                let isInnerRim = !isOuter && rInf >= 0.50
                                let normDistSq = Double(bestOx * bestOx) * invNormX + Double(bestOy * bestOy) * invNormY
                                let radial = 1.0 / (1.0 + 0.25 * normDistSq)
                                let outerFactor = isOuter ? 0.45 : 1.0
                                let weight = min(1.0, Double(bestGrad) / 220.0) * radial * outerFactor

                                extracted.append(Feature(
                                    ox: bestOx,
                                    oy: bestOy,
                                    weight: weight,
                                    isOuterMargin: isOuter,
                                    isInnerRim: isInnerRim,
                                    rInf: rInf,
                                    lR: lR, lG: lG, lB: lB,
                                    rR: rR, rG: rG, rB: rB,
                                    uR: uR, uG: uG, uB: uB,
                                    dR: dR, dG: dG, dB: dB,
                                    gxR: gxR, gxG: gxG, gxB: gxB,
                                    gyR: gyR, gyG: gyG, gyB: gyB,
                                    gradNorm: gradNorm
                                ))
                            }
                        }
                        dx += step
                    }
                    dy += step
                }
            }
        }

        // Primary high-gradient texture pass across core + tight external border collar.
        scanPass(halfW: sampleHalfW, halfH: sampleHalfH, minGradient: 28, allowOuter: true)
        // Secondary subtle-edge pass strictly inside the core box if the target or inner rim has soft gradients.
        let initialRimCount = extracted.reduce(0) { $0 + ($1.isInnerRim ? 1 : 0) }
        if extracted.count < 16 || initialRimCount < 8 {
            scanPass(halfW: coreHalfW, halfH: coreHalfH, minGradient: 12, allowOuter: false)
        }

        // Stratified inside-bbox quota allocation before truncating to `maxCount`:
        // ~50% Inner Perimeter Ring (0.50 <= rInf <= 1.0), ~38% Inner Core (rInf < 0.50), <= 12% Tight External Collar.
        let rimFeatures = extracted.filter { $0.isInnerRim }.sorted { $0.weight > $1.weight }
        let coreFeatures = extracted.filter { !$0.isInnerRim && !$0.isOuterMargin }.sorted { $0.weight > $1.weight }
        let outerFeatures = extracted.filter { $0.isOuterMargin }.sorted { $0.weight > $1.weight }

        let rimQuota = maxCount / 2
        let outerQuota = min(maxCount / 8, max(0, maxCount - rimQuota))
        let coreQuota = max(0, maxCount - rimQuota - outerQuota)

        var selected: [Feature] = []
        selected.reserveCapacity(min(extracted.count, maxCount))

        let takeRim = min(rimFeatures.count, rimQuota)
        let takeCore = min(coreFeatures.count, coreQuota)
        let takeOuter = min(outerFeatures.count, outerQuota)

        selected.append(contentsOf: rimFeatures.prefix(takeRim))
        selected.append(contentsOf: coreFeatures.prefix(takeCore))
        selected.append(contentsOf: outerFeatures.prefix(takeOuter))

        var remaining = maxCount - selected.count
        if remaining > 0 && rimFeatures.count > takeRim {
            let extra = min(remaining, rimFeatures.count - takeRim)
            selected.append(contentsOf: rimFeatures[takeRim..<(takeRim + extra)])
            remaining -= extra
        }
        if remaining > 0 && coreFeatures.count > takeCore {
            let extra = min(remaining, coreFeatures.count - takeCore)
            selected.append(contentsOf: coreFeatures[takeCore..<(takeCore + extra)])
            remaining -= extra
        }
        if remaining > 0 && outerFeatures.count > takeOuter {
            let extra = min(remaining, outerFeatures.count - takeOuter)
            selected.append(contentsOf: outerFeatures[takeOuter..<(takeOuter + extra)])
            remaining -= extra
        }

        selected.sort { $0.weight > $1.weight }
        extracted = selected

        // Aperture-safe background downweighting strictly restricted to `isOuterMargin` or
        // extreme corners (`rInf > 0.90`) when the target's core was ALREADY moving between
        // `referenceFrame` and `latestFrame`. Never downweights interior directional edges (`<= 0.90`).
        if let latest = latestFrame,
           latest.timestamp - frame.timestamp > 0.08,
           latest.sameGeometry(as: frame),
           latest.isValidBuffer,
           !extracted.isEmpty {
            latest.bytes.withUnsafeBufferPointer { latestBuf in
                guard let latestPtr = latestBuf.baseAddress else { return }
                var changedCore = 0
                var insideCount = 0
                var featureChanged = [Bool](repeating: false, count: extracted.count)
                for idx in extracted.indices {
                    let f = extracted[idx]
                    if !f.isOuterMargin {
                        insideCount += 1
                    }
                    let px = anchorX + f.ox
                    let py = anchorY + f.oy
                    guard px >= margin, px < w - margin, py >= margin, py < h - margin else { continue }
                    let sim = Self.singleFeatureSimilarity(
                        feature: f,
                        basePtr: latestPtr,
                        width: w,
                        px: px,
                        py: py,
                        tapBytes: tapBytes,
                        rowTapBytes: rowTapBytes
                    )
                    if sim < 0.45 {
                        featureChanged[idx] = true
                        if !f.isOuterMargin {
                            changedCore += 1
                        }
                    }
                }
                if changedCore >= max(6, insideCount / 4) {
                    for idx in extracted.indices where (extracted[idx].isOuterMargin || extracted[idx].rInf > 0.90) && !featureChanged[idx] {
                        extracted[idx].weight *= 0.15
                    }
                }
            }
        }

        return extracted
    }

    @inline(__always)
    private static func singleFeatureComponents(
        feature f: Feature,
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        px: Int,
        py: Int,
        tapBytes: Int,
        rowTapBytes: Int
    ) -> (colorSim: Double, edgeSim: Double) {
        let base = (py * width + px) * 4
        let iL = base - tapBytes
        let iR = base + tapBytes
        let iU = base - rowTapBytes
        let iD = base + rowTapBytes

        let cLR = Int(basePtr[iL]), cLG = Int(basePtr[iL + 1]), cLB = Int(basePtr[iL + 2])
        let cRR = Int(basePtr[iR]), cRG = Int(basePtr[iR + 1]), cRB = Int(basePtr[iR + 2])
        let cUR = Int(basePtr[iU]), cUG = Int(basePtr[iU + 1]), cUB = Int(basePtr[iU + 2])
        let cDR = Int(basePtr[iD]), cDG = Int(basePtr[iD + 1]), cDB = Int(basePtr[iD + 2])

        let colorErr =
            abs(f.lR - cLR) + abs(f.lG - cLG) + abs(f.lB - cLB) +
            abs(f.rR - cRR) + abs(f.rG - cRG) + abs(f.rB - cRB) +
            abs(f.uR - cUR) + abs(f.uG - cUG) + abs(f.uB - cUB) +
            abs(f.dR - cDR) + abs(f.dG - cDG) + abs(f.dB - cDB)
        let colorSim = colorErr < 360 ? (1.0 - Double(colorErr) / 360.0) : 0.0

        var edgeSim = 0.0
        if f.gradNorm > 1.0 {
            let cgxR = cRR - cLR, cgxG = cRG - cLG, cgxB = cRB - cLB
            let cgyR = cDR - cUR, cgyG = cDG - cUG, cgyB = cDB - cUB
            let dot =
                f.gxR * cgxR + f.gxG * cgxG + f.gxB * cgxB +
                f.gyR * cgyR + f.gyG * cgyG + f.gyB * cgyB
            if dot > 0 {
                let curNormSq =
                    cgxR * cgxR + cgxG * cgxG + cgxB * cgxB +
                    cgyR * cgyR + cgyG * cgyG + cgyB * cgyB
                if curNormSq > 0 {
                    let curNorm = sqrt(Double(curNormSq))
                    let cosSim = Double(dot) / (f.gradNorm * curNorm)
                    let magRatio = min(curNorm / f.gradNorm, f.gradNorm / curNorm)
                    edgeSim = cosSim * magRatio
                }
            }
        }
        return (colorSim, edgeSim)
    }

    @inline(__always)
    private static func singleFeatureSimilarity(
        feature f: Feature,
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        px: Int,
        py: Int,
        tapBytes: Int,
        rowTapBytes: Int
    ) -> Double {
        let comp = singleFeatureComponents(
            feature: f,
            basePtr: basePtr,
            width: width,
            px: px,
            py: py,
            tapBytes: tapBytes,
            rowTapBytes: rowTapBytes
        )
        return 0.65 * comp.colorSim + 0.35 * comp.edgeSim
    }

    private static func evaluateFeatures(
        _ featureList: [Feature],
        tapOffset: Int,
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        atX x: Int,
        y: Int,
        featureStride: Int,
        occlusionRect: CGRect?
    ) -> (score: Double, unoccluded: Int) {
        let margin = tapOffset + 1
        let tapBytes = tapOffset * 4
        let rowTapBytes = tapOffset * width * 4

        let hasOcc = occlusionRect != nil
        let expandedOcc = occlusionRect?.insetBy(dx: -CGFloat(tapOffset), dy: -CGFloat(tapOffset))
        let occMinX = expandedOcc?.minX ?? 0
        let occMaxX = expandedOcc?.maxX ?? 0
        let occMinY = expandedOcc?.minY ?? 0
        let occMaxY = expandedOcc?.maxY ?? 0

        var scoreSum = 0.0
        var activeWeight = 0.0
        var unoccluded = 0

        var idx = 0
        let count = featureList.count
        while idx < count {
            let f = featureList[idx]
            let px = x + f.ox
            let py = y + f.oy
            if hasOcc {
                let fx = CGFloat(px)
                let fy = CGFloat(py)
                if fx >= occMinX && fx <= occMaxX && fy >= occMinY && fy <= occMaxY {
                    idx += featureStride
                    continue
                }
            }
            activeWeight += f.weight
            if px >= margin && px < width - margin && py >= margin && py < height - margin {
                unoccluded += 1
                scoreSum += f.weight * Self.singleFeatureSimilarity(
                    feature: f,
                    basePtr: basePtr,
                    width: width,
                    px: px,
                    py: py,
                    tapBytes: tapBytes,
                    rowTapBytes: rowTapBytes
                )
            }
            idx += featureStride
        }
        guard activeWeight > 1e-6 else { return (0.0, unoccluded) }
        return (scoreSum / activeWeight, unoccluded)
    }

    private func evaluate(
        basePtr: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        atX x: Int,
        y: Int,
        featureStride: Int,
        occlusionRect: CGRect?
    ) -> (score: Double, unoccluded: Int) {
        Self.evaluateFeatures(
            features,
            tapOffset: tapOffset,
            basePtr: basePtr,
            width: width,
            height: height,
            atX: x,
            y: y,
            featureStride: featureStride,
            occlusionRect: occlusionRect
        )
    }

    // MARK: - Dynamic Self-Occlusion Calibration

    /// Detects a compact app-drawn cursor/handle/tool overlay appearing directly around the pointer
    /// right after mouseDown/hover by comparing `after` (shifted by predicted target motion) against
    /// `before`. If no compact pointer-centered occlusion appears, `occlusionOffsetRect` stays `nil`
    /// and 100% of template features participate.
    @discardableResult
    func calibrateToolOcclusion(
        before: TrackerFrame,
        after: TrackerFrame,
        pointerGlobal: CGPoint
    ) -> CGRect? {
        let ptrTracker = after.globalToTracker(pointerGlobal)
        return calibrateToolOcclusion(before: before, after: after, pointerTrackerPt: ptrTracker)
    }

    @discardableResult
    func calibrateToolOcclusion(
        before: TrackerFrame,
        after: TrackerFrame,
        pointerTrackerPt: CGPoint
    ) -> CGRect? {
        guard before.isValidBuffer, after.isValidBuffer,
              before.sameGeometry(as: after),
              before.sameGeometry(as: referenceFrame) else {
            return occlusionOffsetRect
        }
        let dt = max(0.0, min(0.35, after.timestamp - before.timestamp))
        let shiftX = Double(velocityTrackerPxPerSec.x) * dt
        let shiftY = Double(velocityTrackerPxPerSec.y) * dt
        let afterTarget = CGPoint(
            x: currentTrackerPoint.x + CGFloat(shiftX),
            y: currentTrackerPoint.y + CGFloat(shiftY)
        )
        let computed = computeToolOcclusion(
            before: before,
            after: after,
            pointerTrackerPt: pointerTrackerPt,
            beforeTarget: currentTrackerPoint,
            afterTarget: afterTarget
        )
        let rect = computed?.rect
        occlusionOffsetRect = rect
        occlusionRecalibrationCount = 0
        resetPostPressIdentityState()
        return rect
    }

    private func computeToolOcclusion(
        before: TrackerFrame,
        after: TrackerFrame,
        pointerTrackerPt: CGPoint,
        beforeTarget: CGPoint,
        afterTarget: CGPoint
    ) -> (rect: CGRect, alignedTarget: CGPoint)? {
        guard before.isValidBuffer, after.isValidBuffer,
              before.sameGeometry(as: after),
              before.sameGeometry(as: referenceFrame),
              !features.isEmpty else {
            return nil
        }

        let w = after.width
        let h = after.height
        let margin = tapOffset + 1
        let tapBytes = tapOffset * 4
        let rowTapBytes = tapOffset * w * 4
        let ptrX = Int(pointerTrackerPt.x.rounded())
        let ptrY = Int(pointerTrackerPt.y.rounded())

        // Pre-align `afterTarget` within ±10px (step=2 coarse + ±1px fine) before computing `changedMask`
        // so 3..10px target acceleration or bounce across `prePress -> postShot` never floods unoccluded edges.
        let rawAfterX = max(0, min(w - 1, Int(afterTarget.x.rounded())))
        let rawAfterY = max(0, min(h - 1, Int(afterTarget.y.rounded())))
        let probeRadiusSq = 14 * 14
        let probeOutsideCount: Int = {
            guard features.count > 24 else { return 0 }
            var c = 0
            for f in features {
                let dx = (rawAfterX + f.ox) - ptrX
                let dy = (rawAfterY + f.oy) - ptrY
                if dx * dx + dy * dy > probeRadiusSq { c += 1 }
            }
            return c
        }()
        let excludeProbeDisk = features.count > 24 && probeOutsideCount >= 12

        let alignedAfterTarget: CGPoint = after.bytes.withUnsafeBufferPointer { afterBuf in
            guard let aPtr = afterBuf.baseAddress else { return afterTarget }

            func alignScore(cx: Int, cy: Int, stride: Int) -> Double {
                var sum = 0.0
                var weightSum = 0.0
                var idx = 0
                let count = features.count
                while idx < count {
                    let f = features[idx]
                    let px = cx + f.ox
                    let py = cy + f.oy
                    if excludeProbeDisk {
                        let dpx = px - ptrX
                        let dpy = py - ptrY
                        if dpx * dpx + dpy * dpy <= probeRadiusSq {
                            idx += stride
                            continue
                        }
                    }
                    weightSum += f.weight
                    if px >= margin && px < w - margin && py >= margin && py < h - margin {
                        let sim = Self.singleFeatureSimilarity(
                            feature: f,
                            basePtr: aPtr,
                            width: w,
                            px: px,
                            py: py,
                            tapBytes: tapBytes,
                            rowTapBytes: rowTapBytes
                        )
                        sum += f.weight * sim
                    }
                    idx += stride
                }
                guard weightSum > 1e-6 else { return 0.0 }
                return sum / weightSum
            }

            let alignRadius = 10
            let coarseStride = features.count > 64 ? 2 : 1
            var bestCoarseX = rawAfterX
            var bestCoarseY = rawAfterY
            var bestCoarseObj = -Double.infinity
            var dy = -alignRadius
            while dy <= alignRadius {
                let cy = rawAfterY + dy
                if cy >= 0 && cy < h {
                    var dx = -alignRadius
                    while dx <= alignRadius {
                        let cx = rawAfterX + dx
                        if cx >= 0 && cx < w {
                            let s = alignScore(cx: cx, cy: cy, stride: coarseStride)
                            let obj = s - 0.004 * (Double(dx * dx + dy * dy) / 100.0)
                            if obj > bestCoarseObj {
                                bestCoarseObj = obj
                                bestCoarseX = cx
                                bestCoarseY = cy
                            }
                        }
                        dx += 2
                    }
                }
                dy += 2
            }

            var bestFineX = bestCoarseX
            var bestFineY = bestCoarseY
            var bestFineScore = -Double.infinity
            var bestFineObj = -Double.infinity
            for fy in max(0, bestCoarseY - 1)...min(h - 1, bestCoarseY + 1) {
                for fx in max(0, bestCoarseX - 1)...min(w - 1, bestCoarseX + 1) {
                    let s = alignScore(cx: fx, cy: fy, stride: 1)
                    let dx = fx - rawAfterX
                    let dy = fy - rawAfterY
                    let obj = s - 0.004 * (Double(dx * dx + dy * dy) / 100.0)
                    if obj > bestFineObj {
                        bestFineObj = obj
                        bestFineScore = s
                        bestFineX = fx
                        bestFineY = fy
                    }
                }
            }
            let rawScore = alignScore(cx: rawAfterX, cy: rawAfterY, stride: 1)
            if rawScore >= bestFineObj {
                bestFineScore = rawScore
                bestFineX = rawAfterX
                bestFineY = rawAfterY
            }
            guard bestFineScore >= 0.08 else { return afterTarget }
            return CGPoint(x: CGFloat(bestFineX), y: CGFloat(bestFineY))
        }

        let shiftX = Int((alignedAfterTarget.x - beforeTarget.x).rounded())
        let shiftY = Int((alignedAfterTarget.y - beforeTarget.y).rounded())
        let halfSearch = max(24, min(112, Int((max(targetBoxTracker.width, targetBoxTracker.height) * 0.78).rounded())))
        let gridSide = halfSearch * 2 + 1
        var changedMask = [UInt8](repeating: 0, count: gridSide * gridSide)

        before.bytes.withUnsafeBufferPointer { beforeBuf in
            after.bytes.withUnsafeBufferPointer { afterBuf in
                guard let bPtr = beforeBuf.baseAddress, let aPtr = afterBuf.baseAddress else { return }
                for gy in 0..<gridSide {
                    let ay = ptrY - halfSearch + gy
                    let by = ay - shiftY
                    guard ay >= 0, ay < h, by >= 0, by < h else { continue }
                    let aRow = ay * w
                    let gRow = gy * gridSide
                    for gx in 0..<gridSide {
                        let ax = ptrX - halfSearch + gx
                        let bx = ax - shiftX
                        guard ax >= 0, ax < w, bx >= 0, bx < w else { continue }
                        let ai = (aRow + ax) * 4
                        let aR = Int(aPtr[ai])
                        let aG = Int(aPtr[ai + 1])
                        let aB = Int(aPtr[ai + 2])
                        // Compare against a 3x3 neighborhood around the predicted shifted position
                        // in `before` so ±1px subpixel velocity error on sharp target edges never
                        // triggers a false self-occlusion mask.
                        var minMaxDelta = Int.max
                        var minSumDelta = Int.max
                        let byMin = max(0, by - 1)
                        let byMax = min(h - 1, by + 1)
                        let bxMin = max(0, bx - 1)
                        let bxMax = min(w - 1, bx + 1)
                        for ny in byMin...byMax {
                            let bRow = ny * w
                            for nx in bxMin...bxMax {
                                let bi = (bRow + nx) * 4
                                let dR = abs(aR - Int(bPtr[bi]))
                                let dG = abs(aG - Int(bPtr[bi + 1]))
                                let dB = abs(aB - Int(bPtr[bi + 2]))
                                let mDelta = max(dR, max(dG, dB))
                                let sDelta = dR + dG + dB
                                if mDelta < minMaxDelta { minMaxDelta = mDelta }
                                if sDelta < minSumDelta { minSumDelta = sDelta }
                            }
                        }
                        if minMaxDelta > 32 && minSumDelta > 48 {
                            changedMask[gRow + gx] = 1
                        }
                    }
                }
            }
        }

        // Flood-fill only changed pixels connected to a seed disk around the pointer
        // so unrelated background changes near the search edge cannot inflate the occlusion box.
        let seedRadius = min(8, halfSearch)
        var visited = [UInt8](repeating: 0, count: gridSide * gridSide)
        var queue: [Int] = []
        queue.reserveCapacity(256)
        for dy in -seedRadius...seedRadius {
            let gy = halfSearch + dy
            for dx in -seedRadius...seedRadius where dx * dx + dy * dy <= seedRadius * seedRadius {
                let gx = halfSearch + dx
                let idx = gy * gridSide + gx
                if changedMask[idx] == 1 && visited[idx] == 0 {
                    visited[idx] = 1
                    queue.append(idx)
                }
            }
        }

        guard !queue.isEmpty else { return nil }

        var head = 0
        var minGX = gridSide, maxGX = -1, minGY = gridSide, maxGY = -1
        var changedCount = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1
            let gx = idx % gridSide
            let gy = idx / gridSide
            changedCount += 1
            if gx < minGX { minGX = gx }
            if gx > maxGX { maxGX = gx }
            if gy < minGY { minGY = gy }
            if gy > maxGY { maxGY = gy }

            for ny in max(0, gy - 1)...min(gridSide - 1, gy + 1) {
                let nRow = ny * gridSide
                for nx in max(0, gx - 1)...min(gridSide - 1, gx + 1) {
                    let nIdx = nRow + nx
                    if changedMask[nIdx] == 1 && visited[nIdx] == 0 {
                        visited[nIdx] = 1
                        queue.append(nIdx)
                    }
                }
            }
        }

        // Compactness check against full-screen scene cuts / canvas scrolls:
        // reject if fewer than 4 pixels changed OR connected mask touches >= 3 search-grid borders.
        let bordersTouched =
            (minGX == 0 ? 1 : 0) +
            (maxGX == gridSide - 1 ? 1 : 0) +
            (minGY == 0 ? 1 : 0) +
            (maxGY == gridSide - 1 ? 1 : 0)
        guard changedCount >= 4, maxGX >= minGX, maxGY >= minGY, bordersTouched < 3 else {
            return nil
        }

        let occW = maxGX - minGX + 1
        let occH = maxGY - minGY + 1
        let pad = 2
        let relMinX = CGFloat(minGX - halfSearch - pad)
        let relMinY = CGFloat(minGY - halfSearch - pad)
        let rect = CGRect(
            x: relMinX,
            y: relMinY,
            width: CGFloat(occW + pad * 2),
            height: CGFloat(occH + pad * 2)
        )

        // Scale- & aspect-ratio-invariant Gate 1: minimum surviving unoccluded template features & weight,
        // excluding any feature whose 4-tap neighborhood intersects `worldOccRect` or leaves frame bounds.
        let worldOccRect = rect.offsetBy(dx: pointerTrackerPt.x, dy: pointerTrackerPt.y)
        let expandedOcc = worldOccRect.insetBy(dx: -CGFloat(tapOffset), dy: -CGFloat(tapOffset))
        let occMinX = expandedOcc.minX
        let occMaxX = expandedOcc.maxX
        let occMinY = expandedOcc.minY
        let occMaxY = expandedOcc.maxY
        let afterTargetX = Int(alignedAfterTarget.x.rounded())
        let afterTargetY = Int(alignedAfterTarget.y.rounded())

        var totalWeight = 0.0
        var survivingCount = 0
        var survivingInnerRimCount = 0
        var survivingWeight = 0.0
        var survivingInside: [Feature] = []
        survivingInside.reserveCapacity(features.count)

        for f in features {
            totalWeight += f.weight
            let px = afterTargetX + f.ox
            let py = afterTargetY + f.oy
            guard px >= margin, px < w - margin, py >= margin, py < h - margin else { continue }
            let fx = CGFloat(px)
            let fy = CGFloat(py)
            if fx >= occMinX && fx <= occMaxX && fy >= occMinY && fy <= occMaxY {
                continue
            }
            survivingCount += 1
            if f.isInnerRim {
                survivingInnerRimCount += 1
            }
            survivingWeight += f.weight
            if !f.isOuterMargin {
                survivingInside.append(f)
            }
        }

        guard totalWeight > 1e-6,
              survivingCount >= max(10, features.count / 6),
              survivingInnerRimCount >= 4,
              survivingWeight >= 0.15 * totalWeight,
              survivingInside.count >= 6 else {
            return nil
        }

        // Scale- & aspect-ratio-invariant Gate 2: outer-annulus consistency between `before` and `after`
        // (scene-cut veto). Surviving unoccluded inside features must still match the immutable template.
        let consistencyOK: Bool = after.bytes.withUnsafeBufferPointer { afterBuf in
            guard let aPtr = afterBuf.baseAddress else { return false }

            func passesAtOffset(dx: Int, dy: Int) -> Bool {
                var validCount = 0
                var matchedCount = 0
                var simSum = 0.0
                for f in survivingInside {
                    let px = afterTargetX + dx + f.ox
                    let py = afterTargetY + dy + f.oy
                    guard px >= margin, px < w - margin, py >= margin, py < h - margin else { continue }
                    let fx = CGFloat(px)
                    let fy = CGFloat(py)
                    if fx >= occMinX && fx <= occMaxX && fy >= occMinY && fy <= occMaxY {
                        continue
                    }
                    let sim = Self.singleFeatureSimilarity(
                        feature: f,
                        basePtr: aPtr,
                        width: w,
                        px: px,
                        py: py,
                        tapBytes: tapBytes,
                        rowTapBytes: rowTapBytes
                    )
                    validCount += 1
                    simSum += sim
                    if sim >= 0.40 {
                        matchedCount += 1
                    }
                }
                guard validCount >= 6 else { return false }
                let meanSim = simSum / Double(validCount)
                if survivingInside.count >= 8 {
                    let minGood = min(max(8, Int((Double(validCount) * 0.65).rounded())), max(8, features.count / 5))
                    return validCount >= 8 && meanSim >= 0.55 && matchedCount >= minGood
                } else {
                    let minValid = max(6, min(8, survivingInside.count))
                    let minGood = max(5, Int((Double(validCount) * 0.75).rounded()))
                    return validCount >= minValid && meanSim >= 0.52 && matchedCount >= minGood
                }
            }

            if passesAtOffset(dx: 0, dy: 0) {
                return true
            }
            for dy in -2...2 {
                for dx in -2...2 where dx != 0 || dy != 0 {
                    if passesAtOffset(dx: dx, dy: dy) {
                        return true
                    }
                }
            }
            return false
        }

        guard consistencyOK else { return nil }
        return (rect, alignedAfterTarget)
    }

    func clearToolOcclusion() {
        occlusionOffsetRect = nil
        occlusionRecalibrationCount = 0
        resetPostPressIdentityState()
    }

    func resetVelocityAndTrail(at timestamp: Double) {
        velocityTrackerPxPerSec = .zero
        hasVelocitySample = false
        trail = [TrailSample(timestamp: timestamp, point: currentTrackerPoint)]
    }

    private func resetPostPressIdentityState() {
        postPressSettledFrames = 0
        postPressCoreFeatures.removeAll(keepingCapacity: false)
        postPressHistory.removeAll(keepingCapacity: false)
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 1 {
            return sorted[mid]
        }
        return 0.5 * (sorted[mid - 1] + sorted[mid])
    }

    private func capturePostPressCoreFeatures(
        from frame: TrackerFrame,
        atX centerX: Int,
        atY centerY: Int
    ) {
        let w = frame.width
        let h = frame.height
        let margin = tapOffset + 1
        let tapBytes = tapOffset * 4
        let rowTapBytes = tapOffset * w * 4

        var candidateOffsets: [(ox: Int, oy: Int)] = []
        candidateOffsets.reserveCapacity(48)
        var seen = Set<Int>()

        for f in features where !f.isOuterMargin && !f.isInnerRim {
            let key = (f.oy + 2048) * 4096 + (f.ox + 2048)
            if seen.insert(key).inserted {
                candidateOffsets.append((f.ox, f.oy))
            }
        }
        if candidateOffsets.count < 8 {
            let halfW = max(3, Int((targetBoxTracker.width * 0.25).rounded()))
            let halfH = max(3, Int((targetBoxTracker.height * 0.25).rounded()))
            let gridStep = max(2, min(samplingStride, max(2, min(halfW, halfH) / 2)))
            var oy = -halfH
            while oy <= halfH {
                var ox = -halfW
                while ox <= halfW {
                    let key = (oy + 2048) * 4096 + (ox + 2048)
                    if seen.insert(key).inserted {
                        candidateOffsets.append((ox, oy))
                    }
                    ox += gridStep
                }
                oy += gridStep
            }
        }

        var captured: [Feature] = []
        captured.reserveCapacity(min(48, candidateOffsets.count))
        frame.bytes.withUnsafeBufferPointer { buf in
            guard let basePtr = buf.baseAddress else { return }
            for (ox, oy) in candidateOffsets.prefix(48) {
                let px = centerX + ox
                let py = centerY + oy
                guard px >= margin, px < w - margin, py >= margin, py < h - margin else { continue }
                let base = (py * w + px) * 4
                let iL = base - tapBytes
                let iR = base + tapBytes
                let iU = base - rowTapBytes
                let iD = base + rowTapBytes
                let lR = Int(basePtr[iL]), lG = Int(basePtr[iL + 1]), lB = Int(basePtr[iL + 2])
                let rR = Int(basePtr[iR]), rG = Int(basePtr[iR + 1]), rB = Int(basePtr[iR + 2])
                let uR = Int(basePtr[iU]), uG = Int(basePtr[iU + 1]), uB = Int(basePtr[iU + 2])
                let dR = Int(basePtr[iD]), dG = Int(basePtr[iD + 1]), dB = Int(basePtr[iD + 2])
                let gxR = rR - lR, gxG = rG - lG, gxB = rB - lB
                let gyR = dR - uR, gyG = dG - uG, gyB = dB - uB
                let gradNorm = sqrt(Double(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB))
                captured.append(Feature(
                    ox: ox,
                    oy: oy,
                    weight: 1.0,
                    isOuterMargin: false,
                    isInnerRim: false,
                    rInf: 0.0,
                    lR: lR, lG: lG, lB: lB,
                    rR: rR, rG: rG, rB: rB,
                    uR: uR, uG: uG, uB: uB,
                    dR: dR, dG: dG, dB: dB,
                    gxR: gxR, gxG: gxG, gxB: gxB,
                    gyR: gyR, gyG: gyG, gyB: gyB,
                    gradNorm: gradNorm
                ))
            }
        }
        postPressCoreFeatures = captured
    }

    /// Layer B post-press held-state identity AND-veto.
    /// Returns `true` when post-press interior remains consistent with the settled post-press held snapshot,
    /// or `false` to veto (forcing `weak = true`) when the inner target disappears inside a static outer frame.
    private func verifyPostPressIdentity(frame: TrackerFrame, atX centerX: Int, atY centerY: Int) -> Bool {
        guard postPressCoreFeatures.count >= 4 else { return true }
        let w = frame.width
        let h = frame.height
        let margin = tapOffset + 1
        let tapBytes = tapOffset * 4
        let rowTapBytes = tapOffset * w * 4

        let (curCore, curEdge): (Double, Double) = frame.bytes.withUnsafeBufferPointer { buf in
            guard let basePtr = buf.baseAddress else { return (1.0, 1.0) }
            var bestCore = 0.0
            var bestEdge = 0.0
            var bestCombined = -1.0

            for dy in -1...1 {
                for dx in -1...1 {
                    var colorSum = 0.0
                    var colorCount = 0
                    var edgeSum = 0.0
                    var edgeCount = 0
                    for f in postPressCoreFeatures {
                        let px = centerX + dx + f.ox
                        let py = centerY + dy + f.oy
                        guard px >= margin, px < w - margin, py >= margin, py < h - margin else { continue }
                        let comp = Self.singleFeatureComponents(
                            feature: f,
                            basePtr: basePtr,
                            width: w,
                            px: px,
                            py: py,
                            tapBytes: tapBytes,
                            rowTapBytes: rowTapBytes
                        )
                        colorSum += comp.colorSim
                        colorCount += 1
                        if f.gradNorm > 12.0 {
                            edgeSum += comp.edgeSim
                            edgeCount += 1
                        }
                    }
                    guard colorCount >= 4 else { continue }
                    let meanColor = colorSum / Double(colorCount)
                    let meanEdge = edgeCount >= 3 ? (edgeSum / Double(edgeCount)) : 0.0
                    let combined = 0.65 * meanColor + 0.35 * meanEdge
                    if combined > bestCombined {
                        bestCombined = combined
                        bestCore = meanColor
                        bestEdge = meanEdge
                    }
                }
            }
            return bestCombined >= 0 ? (bestCore, bestEdge) : (1.0, 1.0)
        }

        if postPressHistory.count >= 4 {
            let baseCore = Self.median(postPressHistory.map(\.coreSim))
            let baseEdge = Self.median(postPressHistory.map(\.coreEdge))
            let coreCollapsed = baseCore > 0.32 && curCore < 0.48 * baseCore
            let edgeCollapsed = baseEdge > 0.28 && curEdge < 0.38 * baseEdge
            let jointCollapsed = baseCore > 0.32 && baseEdge > 0.28 && (curCore * curEdge) < (0.34 * baseCore * baseEdge)
            if coreCollapsed || edgeCollapsed || jointCollapsed {
                return false
            }
        }

        postPressHistory.append(PostPressIdentitySample(coreSim: curCore, coreEdge: curEdge))
        if postPressHistory.count > 9 {
            postPressHistory.removeFirst(postPressHistory.count - 9)
        }
        return true
    }

    // MARK: - Single-Frame Tracking Step

    @discardableResult
    func step(_ frame: TrackerFrame, pointerGlobal: CGPoint? = nil, isHolding: Bool = false) -> TrackStepResult {
        guard isValid else {
            isLost = true
            return TrackStepResult(
                timestamp: frame.timestamp,
                trackerPoint: currentTrackerPoint,
                globalPoint: currentGlobalPoint,
                velocityPtPerSec: velocityPtPerSec,
                score: 0,
                secondPeakScore: 0,
                distinctiveness: 0,
                unoccludedSamples: 0,
                totalSamples: features.count,
                ambiguous: false,
                weak: true,
                lost: true,
                geometryChanged: false,
                failureReason: "insufficient_texture"
            )
        }

        guard frame.isValidBuffer, frame.sameGeometry(as: referenceFrame) else {
            isLost = true
            return TrackStepResult(
                timestamp: frame.timestamp,
                trackerPoint: currentTrackerPoint,
                globalPoint: currentGlobalPoint,
                velocityPtPerSec: velocityPtPerSec,
                score: 0,
                secondPeakScore: 0,
                distinctiveness: 0,
                unoccludedSamples: 0,
                totalSamples: features.count,
                ambiguous: false,
                weak: true,
                lost: true,
                geometryChanged: true,
                failureReason: "geometry_changed"
            )
        }

        let dt = frame.timestamp - lastTimestamp
        if dt <= 1e-6 {
            return TrackStepResult(
                timestamp: lastTimestamp,
                trackerPoint: currentTrackerPoint,
                globalPoint: currentGlobalPoint,
                velocityPtPerSec: velocityPtPerSec,
                score: lastScore,
                secondPeakScore: lastSecondPeakScore,
                distinctiveness: lastDistinctiveness,
                unoccludedSamples: lastUnoccludedSamples,
                totalSamples: features.count,
                ambiguous: isAmbiguous,
                weak: consecutiveWeakFrames > 0,
                lost: isLost,
                geometryChanged: false,
                failureReason: isLost ? "lost" : (isAmbiguous ? "ambiguous" : nil)
            )
        }

        let w = frame.width
        let h = frame.height
        let speedTracker = Double(hypot(velocityTrackerPxPerSec.x, velocityTrackerPxPerSec.y))
        let predXf = Double(currentTrackerPoint.x) + Double(velocityTrackerPxPerSec.x) * dt
        let predYf = Double(currentTrackerPoint.y) + Double(velocityTrackerPxPerSec.y) * dt
        let predX = max(0, min(w - 1, Int(predXf.rounded())))
        let predY = max(0, min(h - 1, Int(predYf.rounded())))

        // Dynamic search radius scaled to target bbox + speed * dt * 1.4.
        let boxMaxDim = max(Double(targetBoxTracker.width), Double(targetBoxTracker.height))
        let searchRadius = max(16, min(96, Int((boxMaxDim * 0.65 + speedTracker * dt * 1.4).rounded())))
        let useHalfPyramid = searchRadius > 24 && halfFeatures.count >= 8 && w >= 64 && h >= 64

        var activeOcclusionRect: CGRect? = {
            guard let offset = occlusionOffsetRect else { return nil }
            let center: CGPoint
            if let pointerGlobal {
                center = frame.globalToTracker(pointerGlobal)
            } else {
                center = CGPoint(x: predXf, y: predYf)
            }
            return offset.offsetBy(dx: center.x, dy: center.y)
        }()

        let minReq = (activeOcclusionRect != nil) ? max(8, Self.minRequiredSamples) : Self.minRequiredSamples
        let minX = max(0, predX - searchRadius)
        let maxX = min(w - 1, predX + searchRadius)
        let minY = max(0, predY - searchRadius)
        let maxY = min(h - 1, predY + searchRadius)
        let priorScaleSq = max(25.0, Double(searchRadius * searchRadius) * 0.6)

        struct CoarseCandidate {
            let x: Int
            let y: Int
            let rawScore: Double
            let objective: Double
        }

        var coarseCandidates: [CoarseCandidate] = []
        coarseCandidates.reserveCapacity(512)
        var topCoarsePeaks: [CoarseCandidate] = []
        topCoarsePeaks.reserveCapacity(6)
        let fineRadius: Int

        if useHalfPyramid, let halfFrame = Self.downsample2x(frame) {
            // Stage 1 (Pyramid): Anti-aliased 2x2 box-averaged half-res scan ensures sharp
            // 1-2px UI edges/icons are never jumped over by coarse striding.
            let hw = halfFrame.width
            let hh = halfFrame.height
            let hPredX = max(0, min(hw - 1, predX / 2))
            let hPredY = max(0, min(hh - 1, predY / 2))
            let hRadius = max(8, (searchRadius + 1) / 2)
            let hMinX = max(0, hPredX - hRadius)
            let hMaxX = min(hw - 1, hPredX + hRadius)
            let hMinY = max(0, hPredY - hRadius)
            let hMaxY = min(hh - 1, hPredY + hRadius)
            let hStep = hRadius > 32 ? 2 : 1
            let halfOccRect = activeOcclusionRect.map {
                CGRect(x: $0.minX * 0.5, y: $0.minY * 0.5, width: $0.width * 0.5, height: $0.height * 0.5)
            }
            let halfMinReq = (halfOccRect != nil) ? max(4, min(6, halfFeatures.count / 4)) : 4
            fineRadius = hStep == 1 ? 2 : 3

            halfFrame.bytes.withUnsafeBufferPointer { hBuf in
                guard let hPtr = hBuf.baseAddress else { return }
                var hy = hMinY
                while hy <= hMaxY {
                    var hx = hMinX
                    while hx <= hMaxX {
                        let eval = Self.evaluateFeatures(
                            halfFeatures,
                            tapOffset: 1,
                            basePtr: hPtr,
                            width: hw,
                            height: hh,
                            atX: hx,
                            y: hy,
                            featureStride: 1,
                            occlusionRect: halfOccRect
                        )
                        let gatedScore = eval.unoccluded >= halfMinReq ? eval.score : 0.0
                        let fx = min(w - 1, hx * 2)
                        let fy = min(h - 1, hy * 2)
                        let dSq = Double((fx - predX) * (fx - predX) + (fy - predY) * (fy - predY))
                        let objective = gatedScore - 0.03 * min(1.0, dSq / priorScaleSq)
                        coarseCandidates.append(CoarseCandidate(x: fx, y: fy, rawScore: gatedScore, objective: objective))
                        hx += hStep
                    }
                    hy += hStep
                }
            }
        } else {
            // Small target / compact search radius: direct full-res coarse grid with step=2.
            let coarseStep = 2
            let coarseFeatureStride = features.count > 64 ? 2 : 1
            let coarseMinReq = max(4, minReq / coarseFeatureStride)
            fineRadius = 2
            frame.bytes.withUnsafeBufferPointer { buf in
                guard let basePtr = buf.baseAddress else { return }
                var cy = minY
                while cy <= maxY {
                    var cx = minX
                    while cx <= maxX {
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: cx,
                            y: cy,
                            featureStride: coarseFeatureStride,
                            occlusionRect: activeOcclusionRect
                        )
                        let gatedScore = eval.unoccluded >= coarseMinReq ? eval.score : 0.0
                        let dSq = Double((cx - predX) * (cx - predX) + (cy - predY) * (cy - predY))
                        let objective = gatedScore - 0.03 * min(1.0, dSq / priorScaleSq)
                        coarseCandidates.append(CoarseCandidate(x: cx, y: cy, rawScore: gatedScore, objective: objective))
                        cx += coarseStep
                    }
                    cy += coarseStep
                }
            }
        }

        // Select up to 3 spatially distinct coarse peaks to refine at full 1-pixel precision.
        let peakSepSq = Double(max(6, fineRadius * 2) * max(6, fineRadius * 2))
        let sortedByObjective = coarseCandidates.sorted { $0.objective > $1.objective }
        for cand in sortedByObjective {
            let tooClose = topCoarsePeaks.contains { existing in
                let dx = Double(cand.x - existing.x)
                let dy = Double(cand.y - existing.y)
                return dx * dx + dy * dy < peakSepSq
            }
            if !tooClose {
                topCoarsePeaks.append(cand)
                if topCoarsePeaks.count >= 3 { break }
            }
        }

        var bestFineObjective = -Double.infinity
        var bestFineRawScore = 0.0
        var bestFineUnoccluded = 0
        var bestX = predX
        var bestY = predY
        var subX = 0.0
        var subY = 0.0
        var secondPeakScore = 0.0

        frame.bytes.withUnsafeBufferPointer { buf in
            guard let basePtr = buf.baseAddress else { return }

            // 2. Fine 1-pixel refinement around the top coarse peaks and predicted position.
            var visitedFine = Set<Int>()
            visitedFine.reserveCapacity(160)
            var fineScoreMap = [Int: Double]()
            fineScoreMap.reserveCapacity(160)

            func refineAround(centerX: Int, centerY: Int) {
                let fyMin = max(0, centerY - fineRadius)
                let fyMax = min(h - 1, centerY + fineRadius)
                let fxMin = max(0, centerX - fineRadius)
                let fxMax = min(w - 1, centerX + fineRadius)
                for fy in fyMin...fyMax {
                    for fx in fxMin...fxMax {
                        let key = fy * w + fx
                        guard visitedFine.insert(key).inserted else { continue }
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: fx,
                            y: fy,
                            featureStride: 1,
                            occlusionRect: activeOcclusionRect
                        )
                        // Candidate-level coverage gate: tiny 1..7 feature slivers can never win bestX/bestY.
                        let gatedScore = eval.unoccluded >= minReq ? eval.score : 0.0
                        fineScoreMap[key] = gatedScore
                        let dSq = Double((fx - predX) * (fx - predX) + (fy - predY) * (fy - predY))
                        let objective = gatedScore - 0.03 * min(1.0, dSq / priorScaleSq)
                        if objective > bestFineObjective {
                            bestFineObjective = objective
                            bestFineRawScore = gatedScore
                            bestFineUnoccluded = eval.unoccluded
                            bestX = fx
                            bestY = fy
                        }
                    }
                }
            }

            for peak in topCoarsePeaks {
                refineAround(centerX: peak.x, centerY: peak.y)
            }
            refineAround(centerX: predX, centerY: predY)

            // 3. Parabolic subpixel refinement clamped to [-0.5, +0.5] px.
            if bestX > 0 && bestX < w - 1 {
                let sL: Double = fineScoreMap[bestY * w + (bestX - 1)] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX - 1, y: bestY, featureStride: 1, occlusionRect: activeOcclusionRect)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sR: Double = fineScoreMap[bestY * w + (bestX + 1)] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX + 1, y: bestY, featureStride: 1, occlusionRect: activeOcclusionRect)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sC = bestFineRawScore
                let denom = sL - 2.0 * sC + sR
                if sL < sC && sR < sC && abs(denom) > 1e-6 {
                    subX = max(-0.5, min(0.5, 0.5 * (sL - sR) / denom))
                }
            }
            if bestY > 0 && bestY < h - 1 {
                let sU: Double = fineScoreMap[(bestY - 1) * w + bestX] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX, y: bestY - 1, featureStride: 1, occlusionRect: activeOcclusionRect)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sD: Double = fineScoreMap[(bestY + 1) * w + bestX] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX, y: bestY + 1, featureStride: 1, occlusionRect: activeOcclusionRect)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sC = bestFineRawScore
                let denom = sU - 2.0 * sC + sD
                if sU < sC && sD < sC && abs(denom) > 1e-6 {
                    subY = max(-0.5, min(0.5, 0.5 * (sU - sD) / denom))
                }
            }

            // 4. Peak-to-sidelobe ambiguity check: find the highest-scoring distant candidate
            // (> 20% of target box away) and re-score it on the full feature set for an
            // apples-to-apples comparison against bestFineRawScore.
            let minSep = max(6.0, 0.20 * boxMaxDim)
            let minSepSq = minSep * minSep
            var runnerUps: [CoarseCandidate] = []
            runnerUps.reserveCapacity(8)
            for cand in coarseCandidates {
                let dx = Double(cand.x - bestX)
                let dy = Double(cand.y - bestY)
                guard dx * dx + dy * dy >= minSepSq else { continue }
                if runnerUps.count < 4 {
                    runnerUps.append(cand)
                    runnerUps.sort { $0.rawScore > $1.rawScore }
                } else if cand.rawScore > runnerUps[runnerUps.count - 1].rawScore {
                    runnerUps[runnerUps.count - 1] = cand
                    runnerUps.sort { $0.rawScore > $1.rawScore }
                }
            }

            for cand in runnerUps {
                let ryMin = max(0, cand.y - 2)
                let ryMax = min(h - 1, cand.y + 2)
                let rxMin = max(0, cand.x - 2)
                let rxMax = min(w - 1, cand.x + 2)
                for ry in ryMin...ryMax {
                    for rx in rxMin...rxMax {
                        let dx = Double(rx - bestX)
                        let dy = Double(ry - bestY)
                        guard dx * dx + dy * dy >= minSepSq else { continue }
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: rx,
                            y: ry,
                            featureStride: 1,
                            occlusionRect: activeOcclusionRect
                        )
                        let gatedRunner = eval.unoccluded >= minReq ? eval.score : 0.0
                        if gatedRunner > secondPeakScore {
                            secondPeakScore = gatedRunner
                        }
                    }
                }
            }
        }

        var weak = bestFineRawScore < Self.weakScoreThreshold || bestFineUnoccluded < minReq

        // Bounded 1-time late / growing-overlay calibration against immutable `referenceFrame`:
        // tolerates late tool paint timing, initial bounce, or expanding post-press overlays without weakening fail-closed loss.
        if isHolding && occlusionRecalibrationCount == 0 && weak, let pointerGlobal {
            let ptrTracker = frame.globalToTracker(pointerGlobal)
            let recalMinReq = max(8, Self.minRequiredSamples)
            var recalCenters: [(Int, Int)] = [(predX, predY)]
            if bestX != predX || bestY != predY {
                recalCenters.append((bestX, bestY))
            }
            for (cx, cy) in recalCenters {
                guard let computed = computeToolOcclusion(
                    before: referenceFrame,
                    after: frame,
                    pointerTrackerPt: ptrTracker,
                    beforeTarget: referenceAnchorTracker,
                    afterTarget: CGPoint(x: CGFloat(cx), y: CGFloat(cy))
                ) else {
                    continue
                }
                let candidateOffset = computed.rect
                let alignedCX = max(0, min(w - 1, Int(computed.alignedTarget.x.rounded())))
                let alignedCY = max(0, min(h - 1, Int(computed.alignedTarget.y.rounded())))
                let candidateWorld = candidateOffset.offsetBy(dx: ptrTracker.x, dy: ptrTracker.y)
                var reBestScore = 0.0
                var reBestUnocc = 0
                var reBestX = alignedCX
                var reBestY = alignedCY
                frame.bytes.withUnsafeBufferPointer { buf in
                    guard let basePtr = buf.baseAddress else { return }
                    for fy in max(0, alignedCY - 2)...min(h - 1, alignedCY + 2) {
                        for fx in max(0, alignedCX - 2)...min(w - 1, alignedCX + 2) {
                            let eval = evaluate(
                                basePtr: basePtr,
                                width: w,
                                height: h,
                                atX: fx,
                                y: fy,
                                featureStride: 1,
                                occlusionRect: candidateWorld
                            )
                            let gated = eval.unoccluded >= recalMinReq ? eval.score : 0.0
                            if gated > reBestScore {
                                reBestScore = gated
                                reBestUnocc = eval.unoccluded
                                reBestX = fx
                                reBestY = fy
                            }
                        }
                    }
                }
                if reBestScore >= 0.55 && reBestUnocc >= recalMinReq {
                    occlusionOffsetRect = candidateOffset
                    occlusionRecalibrationCount = 1
                    activeOcclusionRect = candidateWorld
                    bestX = reBestX
                    bestY = reBestY
                    subX = 0.0
                    subY = 0.0
                    bestFineRawScore = reBestScore
                    bestFineUnoccluded = reBestUnocc
                    weak = false
                    resetPostPressIdentityState()
                    break
                }
            }
        }

        let distinctiveness = max(0.0, bestFineRawScore - secondPeakScore)
        let ambiguous = !weak &&
            secondPeakScore > Self.ambiguityMinSecondPeak &&
            (bestFineRawScore - secondPeakScore) < Self.ambiguityMargin

        // Layer B post-press held-state identity AND-veto:
        // armed strictly when `isHolding == true && activeOcclusionRect == nil` after >= 2 clean non-weak non-ambiguous steps.
        // Skipped while `activeOcclusionRect != nil` so animated/shimmering tool overlays under the pointer
        // never false-veto (Layer A already verifies all unoccluded features against immutable `referenceFrame`).
        // Can ONLY veto (`weak = true`), never overrides a failed Layer A match.
        if isHolding && activeOcclusionRect == nil && !weak && !ambiguous {
            postPressSettledFrames += 1
            if postPressSettledFrames == 2 {
                capturePostPressCoreFeatures(
                    from: frame,
                    atX: bestX,
                    atY: bestY
                )
            } else if postPressSettledFrames >= 3 {
                if !verifyPostPressIdentity(frame: frame, atX: bestX, atY: bestY) {
                    weak = true
                }
            }
        }

        if weak {
            consecutiveWeakFrames += 1
        } else {
            consecutiveWeakFrames = 0
        }
        let lost = consecutiveWeakFrames >= Self.consecutiveWeakLimit

        let updatedPoint: CGPoint
        if weak {
            // Coast gently on a single weak frame instead of snapping onto noise; damp velocity.
            updatedPoint = CGPoint(x: predXf, y: predYf)
            velocityTrackerPxPerSec = CGPoint(
                x: velocityTrackerPxPerSec.x * 0.7,
                y: velocityTrackerPxPerSec.y * 0.7
            )
        } else {
            updatedPoint = CGPoint(x: Double(bestX) + subX, y: Double(bestY) + subY)
            trail.append(TrailSample(timestamp: frame.timestamp, point: updatedPoint))
            while trail.count > 2 && trail[1].timestamp < frame.timestamp - 0.12 {
                trail.removeFirst()
            }
            if let base = trail.first, frame.timestamp - base.timestamp > 0.001 {
                let chordDt = frame.timestamp - base.timestamp
                let chordVx = (updatedPoint.x - base.point.x) / CGFloat(chordDt)
                let chordVy = (updatedPoint.y - base.point.y) / CGFloat(chordDt)
                let blendedVx: CGFloat
                let blendedVy: CGFloat
                if !hasVelocitySample {
                    blendedVx = chordVx
                    blendedVy = chordVy
                } else {
                    blendedVx = 0.75 * chordVx + 0.25 * velocityTrackerPxPerSec.x
                    blendedVy = 0.75 * chordVy + 0.25 * velocityTrackerPxPerSec.y
                }
                hasVelocitySample = true
                velocityTrackerPxPerSec = clampTrackerVelocity(CGPoint(x: blendedVx, y: blendedVy))
            }
        }

        currentTrackerPoint = updatedPoint
        lastTimestamp = frame.timestamp
        lastScore = bestFineRawScore
        lastSecondPeakScore = secondPeakScore
        lastDistinctiveness = distinctiveness
        lastUnoccludedSamples = bestFineUnoccluded
        isAmbiguous = ambiguous
        isLost = lost
        stepsProcessed += 1

        let failureReason: String? = lost ? "lost" : (ambiguous ? "ambiguous" : nil)
        return TrackStepResult(
            timestamp: frame.timestamp,
            trackerPoint: currentTrackerPoint,
            globalPoint: currentGlobalPoint,
            velocityPtPerSec: velocityPtPerSec,
            score: bestFineRawScore,
            secondPeakScore: secondPeakScore,
            distinctiveness: distinctiveness,
            unoccludedSamples: bestFineUnoccluded,
            totalSamples: features.count,
            ambiguous: ambiguous,
            weak: weak,
            lost: lost,
            geometryChanged: false,
            failureReason: failureReason
        )
    }

    /// One-shot wider coarse-pyramid bootstrap re-acquisition across a VLM-RTT gap
    /// (`stallThresholdSeconds < dt <= maxReferenceAgeSeconds`). Requires strict score (`>= 0.48`)
    /// and distinctiveness (`>= 0.06`), and immediately resets velocity & trail so RTT never
    /// synthesizes bogus velocity overshoot.
    @discardableResult
    func bootstrapStep(_ frame: TrackerFrame) -> TrackStepResult {
        guard isValid else {
            isLost = true
            return TrackStepResult(
                timestamp: frame.timestamp,
                trackerPoint: currentTrackerPoint,
                globalPoint: currentGlobalPoint,
                velocityPtPerSec: .zero,
                score: 0,
                secondPeakScore: 0,
                distinctiveness: 0,
                unoccludedSamples: 0,
                totalSamples: features.count,
                ambiguous: false,
                weak: true,
                lost: true,
                geometryChanged: false,
                failureReason: "insufficient_texture"
            )
        }

        guard frame.isValidBuffer, frame.sameGeometry(as: referenceFrame) else {
            isLost = true
            return TrackStepResult(
                timestamp: frame.timestamp,
                trackerPoint: currentTrackerPoint,
                globalPoint: currentGlobalPoint,
                velocityPtPerSec: .zero,
                score: 0,
                secondPeakScore: 0,
                distinctiveness: 0,
                unoccludedSamples: 0,
                totalSamples: features.count,
                ambiguous: false,
                weak: true,
                lost: true,
                geometryChanged: true,
                failureReason: "geometry_changed"
            )
        }

        let w = frame.width
        let h = frame.height
        let predX = max(0, min(w - 1, Int(currentTrackerPoint.x.rounded())))
        let predY = max(0, min(h - 1, Int(currentTrackerPoint.y.rounded())))
        let boxMaxDim = max(Double(targetBoxTracker.width), Double(targetBoxTracker.height))
        let bootstrapSearchRadius = min(max(w, h) / 2, max(140, Int((boxMaxDim * 2.5).rounded())))
        let minReq = Self.minRequiredSamples
        let priorScaleSq = max(100.0, Double(bootstrapSearchRadius * bootstrapSearchRadius))

        struct CoarseCandidate {
            let x: Int
            let y: Int
            let rawScore: Double
            let objective: Double
        }

        var coarseCandidates: [CoarseCandidate] = []
        coarseCandidates.reserveCapacity(2048)
        let fineRadius: Int

        if halfFeatures.count >= 8, w >= 64, h >= 64, let halfFrame = Self.downsample2x(frame) {
            let hw = halfFrame.width
            let hh = halfFrame.height
            let hPredX = max(0, min(hw - 1, predX / 2))
            let hPredY = max(0, min(hh - 1, predY / 2))
            let hRadius = max(8, (bootstrapSearchRadius + 1) / 2)
            let hMinX = max(0, hPredX - hRadius)
            let hMaxX = min(hw - 1, hPredX + hRadius)
            let hMinY = max(0, hPredY - hRadius)
            let hMaxY = min(hh - 1, hPredY + hRadius)
            let hStep = hRadius > 32 ? 2 : 1
            let halfMinReq = 4
            fineRadius = hStep == 1 ? 2 : 3

            halfFrame.bytes.withUnsafeBufferPointer { hBuf in
                guard let hPtr = hBuf.baseAddress else { return }
                var hy = hMinY
                while hy <= hMaxY {
                    var hx = hMinX
                    while hx <= hMaxX {
                        let eval = Self.evaluateFeatures(
                            halfFeatures,
                            tapOffset: 1,
                            basePtr: hPtr,
                            width: hw,
                            height: hh,
                            atX: hx,
                            y: hy,
                            featureStride: 1,
                            occlusionRect: nil
                        )
                        let gatedScore = eval.unoccluded >= halfMinReq ? eval.score : 0.0
                        let fx = min(w - 1, hx * 2)
                        let fy = min(h - 1, hy * 2)
                        let dSq = Double((fx - predX) * (fx - predX) + (fy - predY) * (fy - predY))
                        let objective = gatedScore - 0.015 * min(1.0, dSq / priorScaleSq)
                        coarseCandidates.append(CoarseCandidate(x: fx, y: fy, rawScore: gatedScore, objective: objective))
                        hx += hStep
                    }
                    hy += hStep
                }
            }
        } else {
            let coarseStep = bootstrapSearchRadius > 64 ? 3 : 2
            let coarseFeatureStride = features.count > 64 ? 2 : 1
            let coarseMinReq = max(4, minReq / coarseFeatureStride)
            fineRadius = coarseStep
            let minX = max(0, predX - bootstrapSearchRadius)
            let maxX = min(w - 1, predX + bootstrapSearchRadius)
            let minY = max(0, predY - bootstrapSearchRadius)
            let maxY = min(h - 1, predY + bootstrapSearchRadius)

            frame.bytes.withUnsafeBufferPointer { buf in
                guard let basePtr = buf.baseAddress else { return }
                var cy = minY
                while cy <= maxY {
                    var cx = minX
                    while cx <= maxX {
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: cx,
                            y: cy,
                            featureStride: coarseFeatureStride,
                            occlusionRect: nil
                        )
                        let gatedScore = eval.unoccluded >= coarseMinReq ? eval.score : 0.0
                        let dSq = Double((cx - predX) * (cx - predX) + (cy - predY) * (cy - predY))
                        let objective = gatedScore - 0.015 * min(1.0, dSq / priorScaleSq)
                        coarseCandidates.append(CoarseCandidate(x: cx, y: cy, rawScore: gatedScore, objective: objective))
                        cx += coarseStep
                    }
                    cy += coarseStep
                }
            }
        }

        let peakSepSq = Double(max(6, fineRadius * 2) * max(6, fineRadius * 2))
        let sortedByObjective = coarseCandidates.sorted { $0.objective > $1.objective }
        var topCoarsePeaks: [CoarseCandidate] = []
        topCoarsePeaks.reserveCapacity(5)
        for cand in sortedByObjective {
            let tooClose = topCoarsePeaks.contains { existing in
                let dx = Double(cand.x - existing.x)
                let dy = Double(cand.y - existing.y)
                return dx * dx + dy * dy < peakSepSq
            }
            if !tooClose {
                topCoarsePeaks.append(cand)
                if topCoarsePeaks.count >= 5 { break }
            }
        }

        var bestFineObjective = -Double.infinity
        var bestFineRawScore = 0.0
        var bestFineUnoccluded = 0
        var bestX = predX
        var bestY = predY
        var subX = 0.0
        var subY = 0.0
        var secondPeakScore = 0.0

        frame.bytes.withUnsafeBufferPointer { buf in
            guard let basePtr = buf.baseAddress else { return }
            var visitedFine = Set<Int>()
            visitedFine.reserveCapacity(256)
            var fineScoreMap = [Int: Double]()
            fineScoreMap.reserveCapacity(256)

            func refineAround(centerX: Int, centerY: Int) {
                let fyMin = max(0, centerY - fineRadius)
                let fyMax = min(h - 1, centerY + fineRadius)
                let fxMin = max(0, centerX - fineRadius)
                let fxMax = min(w - 1, centerX + fineRadius)
                for fy in fyMin...fyMax {
                    for fx in fxMin...fxMax {
                        let key = fy * w + fx
                        guard visitedFine.insert(key).inserted else { continue }
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: fx,
                            y: fy,
                            featureStride: 1,
                            occlusionRect: nil
                        )
                        let gatedScore = eval.unoccluded >= minReq ? eval.score : 0.0
                        fineScoreMap[key] = gatedScore
                        let dSq = Double((fx - predX) * (fx - predX) + (fy - predY) * (fy - predY))
                        let objective = gatedScore - 0.015 * min(1.0, dSq / priorScaleSq)
                        if objective > bestFineObjective {
                            bestFineObjective = objective
                            bestFineRawScore = gatedScore
                            bestFineUnoccluded = eval.unoccluded
                            bestX = fx
                            bestY = fy
                        }
                    }
                }
            }

            for peak in topCoarsePeaks {
                refineAround(centerX: peak.x, centerY: peak.y)
            }
            refineAround(centerX: predX, centerY: predY)

            if bestX > 0 && bestX < w - 1 {
                let sL: Double = fineScoreMap[bestY * w + (bestX - 1)] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX - 1, y: bestY, featureStride: 1, occlusionRect: nil)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sR: Double = fineScoreMap[bestY * w + (bestX + 1)] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX + 1, y: bestY, featureStride: 1, occlusionRect: nil)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sC = bestFineRawScore
                let denom = sL - 2.0 * sC + sR
                if sL < sC && sR < sC && abs(denom) > 1e-6 {
                    subX = max(-0.5, min(0.5, 0.5 * (sL - sR) / denom))
                }
            }
            if bestY > 0 && bestY < h - 1 {
                let sU: Double = fineScoreMap[(bestY - 1) * w + bestX] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX, y: bestY - 1, featureStride: 1, occlusionRect: nil)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sD: Double = fineScoreMap[(bestY + 1) * w + bestX] ?? {
                    let e = evaluate(basePtr: basePtr, width: w, height: h, atX: bestX, y: bestY + 1, featureStride: 1, occlusionRect: nil)
                    return e.unoccluded >= minReq ? e.score : 0.0
                }()
                let sC = bestFineRawScore
                let denom = sU - 2.0 * sC + sD
                if sU < sC && sD < sC && abs(denom) > 1e-6 {
                    subY = max(-0.5, min(0.5, 0.5 * (sU - sD) / denom))
                }
            }

            let minSep = max(6.0, 0.20 * boxMaxDim)
            let minSepSq = minSep * minSep
            var runnerUps: [CoarseCandidate] = []
            runnerUps.reserveCapacity(8)
            for cand in coarseCandidates {
                let dx = Double(cand.x - bestX)
                let dy = Double(cand.y - bestY)
                guard dx * dx + dy * dy >= minSepSq else { continue }
                if runnerUps.count < 4 {
                    runnerUps.append(cand)
                    runnerUps.sort { $0.rawScore > $1.rawScore }
                } else if cand.rawScore > runnerUps[runnerUps.count - 1].rawScore {
                    runnerUps[runnerUps.count - 1] = cand
                    runnerUps.sort { $0.rawScore > $1.rawScore }
                }
            }
            for cand in runnerUps {
                let ryMin = max(0, cand.y - 2)
                let ryMax = min(h - 1, cand.y + 2)
                let rxMin = max(0, cand.x - 2)
                let rxMax = min(w - 1, cand.x + 2)
                for ry in ryMin...ryMax {
                    for rx in rxMin...rxMax {
                        let dx = Double(rx - bestX)
                        let dy = Double(ry - bestY)
                        guard dx * dx + dy * dy >= minSepSq else { continue }
                        let eval = evaluate(
                            basePtr: basePtr,
                            width: w,
                            height: h,
                            atX: rx,
                            y: ry,
                            featureStride: 1,
                            occlusionRect: nil
                        )
                        let gatedRunner = eval.unoccluded >= minReq ? eval.score : 0.0
                        if gatedRunner > secondPeakScore {
                            secondPeakScore = gatedRunner
                        }
                    }
                }
            }
        }

        let distinctiveness = max(0.0, bestFineRawScore - secondPeakScore)
        let weak = bestFineRawScore < 0.48 || bestFineUnoccluded < minReq
        let ambiguous = !weak &&
            secondPeakScore > Self.ambiguityMinSecondPeak &&
            distinctiveness < 0.06
        let lost = weak

        if !weak && !ambiguous {
            currentTrackerPoint = CGPoint(x: Double(bestX) + subX, y: Double(bestY) + subY)
            lastTimestamp = frame.timestamp
            lastScore = bestFineRawScore
            lastSecondPeakScore = secondPeakScore
            lastDistinctiveness = distinctiveness
            lastUnoccludedSamples = bestFineUnoccluded
            consecutiveWeakFrames = 0
            isAmbiguous = false
            isLost = false
            stepsProcessed += 1
            resetVelocityAndTrail(at: frame.timestamp)
        } else {
            lastScore = bestFineRawScore
            lastSecondPeakScore = secondPeakScore
            lastDistinctiveness = distinctiveness
            lastUnoccludedSamples = bestFineUnoccluded
            isAmbiguous = ambiguous
            isLost = lost
        }

        let failureReason: String? = lost ? "lost" : (ambiguous ? "ambiguous" : nil)
        return TrackStepResult(
            timestamp: frame.timestamp,
            trackerPoint: currentTrackerPoint,
            globalPoint: currentGlobalPoint,
            velocityPtPerSec: velocityPtPerSec,
            score: bestFineRawScore,
            secondPeakScore: secondPeakScore,
            distinctiveness: distinctiveness,
            unoccludedSamples: bestFineUnoccluded,
            totalSamples: features.count,
            ambiguous: ambiguous,
            weak: weak,
            lost: lost,
            geometryChanged: false,
            failureReason: failureReason
        )
    }

    private func clampTrackerVelocity(_ trackerVel: CGPoint) -> CGPoint {
        let globalVel = referenceFrame.trackerVelocityToGlobal(trackerVel)
        let speed = Double(hypot(globalVel.x, globalVel.y))
        guard speed.isFinite, speed > Self.maxSpeedPtPerSec else { return trackerVel }
        let scale = CGFloat(Self.maxSpeedPtPerSec / speed)
        return CGPoint(x: trackerVel.x * scale, y: trackerVel.y * scale)
    }

    // MARK: - Co-Moving Rigid-Carrier Expansion

    /// Discovers rigid carrier pixels strictly outside the initial `targetBoxTracker` that co-move
    /// with the target between `referenceFrame` and `movedFrame` (`displacement >= 6.0` tracker px).
    /// Uses two physical rigid-body tests (co-motion similarity `>= 0.72` AND stationary-background
    /// veto `oldSim < 0.45`), spatial connectivity flood-fill from `targetBoxTracker`, and 4-quadrant
    /// stratified selection. Adds 0 features on stationary targets or standalone sprites over static backgrounds.
    func expandCoMovingRigidCarrier(
        referenceFrame: TrackerFrame,
        movedFrame: TrackerFrame,
        movedTrackerPoint: CGPoint,
        midFrame: TrackerFrame? = nil,
        midTrackerPoint: CGPoint? = nil
    ) {
        guard isValid,
              referenceFrame.isValidBuffer,
              movedFrame.isValidBuffer,
              referenceFrame.sameGeometry(as: movedFrame),
              referenceFrame.sameGeometry(as: self.referenceFrame) else {
            return
        }

        let disp = Double(hypot(
            movedTrackerPoint.x - referenceAnchorTracker.x,
            movedTrackerPoint.y - referenceAnchorTracker.y
        ))
        guard disp >= 6.0 else { return }

        let validMid: (frame: TrackerFrame, x: Int, y: Int)? = {
            guard let mf = midFrame, let mp = midTrackerPoint,
                  mf.isValidBuffer, mf.sameGeometry(as: referenceFrame),
                  mf.timestamp > referenceFrame.timestamp,
                  mf.timestamp < movedFrame.timestamp else {
                return nil
            }
            return (mf, Int(mp.x.rounded()), Int(mp.y.rounded()))
        }()

        let w = referenceFrame.width
        let h = referenceFrame.height
        let refX = Int(referenceAnchorTracker.x.rounded())
        let refY = Int(referenceAnchorTracker.y.rounded())
        let movX = Int(movedTrackerPoint.x.rounded())
        let movY = Int(movedTrackerPoint.y.rounded())

        let coreHalfW = max(6, Int((targetBoxTracker.width * 0.5).rounded()))
        let coreHalfH = max(6, Int((targetBoxTracker.height * 0.5).rounded()))
        let maxRadius = min(
            Int(Double(max(w, h)) * 0.28),
            max(120, Int((max(targetBoxTracker.width, targetBoxTracker.height) * 2.5).rounded()))
        )
        let scanHalfW = max(coreHalfW + 24, maxRadius)
        let scanHalfH = max(coreHalfH + 24, maxRadius)
        let carrierStep = max(6, min(10, maxRadius / 14))
        let subStep = 2
        let margin = tapOffset + 1
        let tapBytes = tapOffset * 4
        let rowTapBytes = tapOffset * w * 4

        var occupiedKeys = Set<Int>()
        occupiedKeys.reserveCapacity(features.count + 256)
        for f in features {
            let px = refX + f.ox
            let py = refY + f.oy
            if px >= 0 && px < w && py >= 0 && py < h {
                occupiedKeys.insert(py * w + px)
            }
        }

        var candidates: [Feature] = []
        candidates.reserveCapacity(256)

        func runScan(midPtr: UnsafePointer<UInt8>?, midX: Int, midY: Int) {
            referenceFrame.bytes.withUnsafeBufferPointer { refBuf in
                movedFrame.bytes.withUnsafeBufferPointer { movBuf in
                    guard let refPtr = refBuf.baseAddress, let movPtr = movBuf.baseAddress else { return }

                    var dy = -scanHalfH
                    while dy <= scanHalfH {
                        var dx = -scanHalfW
                        while dx <= scanHalfW {
                            var bestGrad = 27 // minGradient = 28
                            var bestOx = 0
                            var bestOy = 0
                            var found = false

                            var j = 0
                            while j < carrierStep {
                                let oy = dy + j
                                if abs(oy) <= scanHalfH {
                                    let refPy = refY + oy
                                    let movPy = movY + oy
                                    if refPy >= margin && refPy < h - margin && movPy >= margin && movPy < h - margin {
                                        let refRow = refPy * w
                                        var i = 0
                                        while i < carrierStep {
                                            let ox = dx + i
                                            if abs(ox) <= scanHalfW && (abs(ox) > coreHalfW || abs(oy) > coreHalfH) {
                                                let refPx = refX + ox
                                                let movPx = movX + ox
                                                if refPx >= margin && refPx < w - margin && movPx >= margin && movPx < w - margin {
                                                    let base = (refRow + refPx) * 4
                                                    let iL = base - tapBytes
                                                    let iR = base + tapBytes
                                                    let iU = base - rowTapBytes
                                                    let iD = base + rowTapBytes
                                                    let g =
                                                        abs(Int(refPtr[iR]) - Int(refPtr[iL])) +
                                                        abs(Int(refPtr[iR + 1]) - Int(refPtr[iL + 1])) +
                                                        abs(Int(refPtr[iR + 2]) - Int(refPtr[iL + 2])) +
                                                        abs(Int(refPtr[iD]) - Int(refPtr[iU])) +
                                                        abs(Int(refPtr[iD + 1]) - Int(refPtr[iU + 1])) +
                                                        abs(Int(refPtr[iD + 2]) - Int(refPtr[iU + 2]))
                                                    if g > bestGrad {
                                                        bestGrad = g
                                                        bestOx = ox
                                                        bestOy = oy
                                                        found = true
                                                    }
                                                }
                                            }
                                            i += subStep
                                        }
                                    }
                                }
                                j += subStep
                            }

                            if found {
                                let refPx = refX + bestOx
                                let refPy = refY + bestOy
                                let key = refPy * w + refPx
                                if occupiedKeys.insert(key).inserted {
                                    let base = key * 4
                                    let iL = base - tapBytes
                                    let iR = base + tapBytes
                                    let iU = base - rowTapBytes
                                    let iD = base + rowTapBytes

                                    let lR = Int(refPtr[iL]), lG = Int(refPtr[iL + 1]), lB = Int(refPtr[iL + 2])
                                    let rR = Int(refPtr[iR]), rG = Int(refPtr[iR + 1]), rB = Int(refPtr[iR + 2])
                                    let uR = Int(refPtr[iU]), uG = Int(refPtr[iU + 1]), uB = Int(refPtr[iU + 2])
                                    let dR = Int(refPtr[iD]), dG = Int(refPtr[iD + 1]), dB = Int(refPtr[iD + 2])

                                    let gxR = rR - lR, gxG = rG - lG, gxB = rB - lB
                                    let gyR = dR - uR, gyG = dG - uG, gyB = dB - uB
                                    let gradNormSq = gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB
                                    let gradNorm = sqrt(Double(gradNormSq))

                                    let candFeature = Feature(
                                        ox: bestOx,
                                        oy: bestOy,
                                        weight: 1.0,
                                        isOuterMargin: false,
                                        isInnerRim: true,
                                        rInf: 1.0,
                                        lR: lR, lG: lG, lB: lB,
                                        rR: rR, rG: rG, rB: rB,
                                        uR: uR, uG: uG, uB: uB,
                                        dR: dR, dG: dG, dB: dB,
                                        gxR: gxR, gxG: gxG, gxB: gxB,
                                        gyR: gyR, gyG: gyG, gyB: gyB,
                                        gradNorm: gradNorm
                                    )

                                    // Stationary-background veto preserving self-overlapping horizontal/vertical moving borders:
                                    // stationary backgrounds match at BOTH `ref + o` and `mov + o`, whereas either vacated trailing
                                    // edges (`oldSim < 0.45`) or advancing leading edges (`refAtMovedSim < 0.45`) break at least one.
                                    let oldSim = Self.singleFeatureSimilarity(
                                        feature: candFeature,
                                        basePtr: movPtr,
                                        width: w,
                                        px: refPx,
                                        py: refPy,
                                        tapBytes: tapBytes,
                                        rowTapBytes: rowTapBytes
                                    )
                                    let refAtMovedSim = Self.singleFeatureSimilarity(
                                        feature: candFeature,
                                        basePtr: refPtr,
                                        width: w,
                                        px: movX + bestOx,
                                        py: movY + bestOy,
                                        tapBytes: tapBytes,
                                        rowTapBytes: rowTapBytes
                                    )
                                    if oldSim < 0.45 || refAtMovedSim < 0.45 {
                                        // Test A (Rigid Co-Motion Match): require strong match at moved location (±1px).
                                        var bestMovedSim = 0.0
                                        let movBaseX = movX + bestOx
                                        let movBaseY = movY + bestOy
                                        for ndy in -1...1 {
                                            let mpy = movBaseY + ndy
                                            guard mpy >= margin && mpy < h - margin else { continue }
                                            for ndx in -1...1 {
                                                let mpx = movBaseX + ndx
                                                guard mpx >= margin && mpx < w - margin else { continue }
                                                let sim = Self.singleFeatureSimilarity(
                                                    feature: candFeature,
                                                    basePtr: movPtr,
                                                    width: w,
                                                    px: mpx,
                                                    py: mpy,
                                                    tapBytes: tapBytes,
                                                    rowTapBytes: rowTapBytes
                                                )
                                                if sim > bestMovedSim {
                                                    bestMovedSim = sim
                                                }
                                            }
                                        }

                                        if bestMovedSim >= 0.72 {
                                            // 3-frame consistency check (when `midFrame != nil`): verifies the feature also
                                            // co-moved at the intermediate frame (±1px), eliminating periodic wallpaper artifacts
                                            // while keeping 100% of self-overlapping top/bottom rigid borders.
                                            var midOK = true
                                            if let midPtr {
                                                var bestMidSim = 0.0
                                                let midBaseX = midX + bestOx
                                                let midBaseY = midY + bestOy
                                                for ndy in -1...1 {
                                                    let mpy = midBaseY + ndy
                                                    guard mpy >= margin && mpy < h - margin else { continue }
                                                    for ndx in -1...1 {
                                                        let mpx = midBaseX + ndx
                                                        guard mpx >= margin && mpx < w - margin else { continue }
                                                        let sim = Self.singleFeatureSimilarity(
                                                            feature: candFeature,
                                                            basePtr: midPtr,
                                                            width: w,
                                                            px: mpx,
                                                            py: mpy,
                                                            tapBytes: tapBytes,
                                                            rowTapBytes: rowTapBytes
                                                        )
                                                        if sim > bestMidSim {
                                                            bestMidSim = sim
                                                        }
                                                    }
                                                }
                                                midOK = bestMidSim >= 0.65
                                            }
                                            if midOK {
                                                let weight = min(1.0, Double(bestGrad) / 220.0) * bestMovedSim
                                                var accepted = candFeature
                                                accepted.weight = weight
                                                candidates.append(accepted)
                                            }
                                        }
                                    }
                                }
                            }
                            dx += carrierStep
                        }
                        dy += carrierStep
                    }
                }
            }
        }

        if let validMid {
            validMid.frame.bytes.withUnsafeBufferPointer { midBuf in
                runScan(midPtr: midBuf.baseAddress, midX: validMid.x, midY: validMid.y)
            }
        } else {
            runScan(midPtr: nil, midX: 0, midY: 0)
        }

        guard !candidates.isEmpty else { return }

        // Spatial connectivity flood-fill seeded from `targetBoxTracker`:
        // prevents pulling in unrelated second objects moving at similar speed in another lane.
        let connectDist = Double(max(28, carrierStep * 4))
        let connectDistSq = connectDist * connectDist
        var isConnected = [Bool](repeating: false, count: candidates.count)
        var bfsQueue: [Int] = []
        bfsQueue.reserveCapacity(candidates.count)

        for idx in candidates.indices {
            let c = candidates[idx]
            let boxDx = max(0.0, Double(abs(c.ox) - coreHalfW))
            let boxDy = max(0.0, Double(abs(c.oy) - coreHalfH))
            if boxDx * boxDx + boxDy * boxDy <= connectDistSq {
                isConnected[idx] = true
                bfsQueue.append(idx)
            }
        }

        var head = 0
        while head < bfsQueue.count {
            let u = candidates[bfsQueue[head]]
            head += 1
            for vIdx in candidates.indices where !isConnected[vIdx] {
                let v = candidates[vIdx]
                let ddx = Double(v.ox - u.ox)
                let ddy = Double(v.oy - u.oy)
                if ddx * ddx + ddy * ddy <= connectDistSq {
                    isConnected[vIdx] = true
                    bfsQueue.append(vIdx)
                }
            }
        }

        var connected: [Feature] = []
        connected.reserveCapacity(bfsQueue.count)
        for idx in bfsQueue {
            connected.append(candidates[idx])
        }
        guard !connected.isEmpty else { return }

        // 4-Quadrant radial-band stratified selection (up to 16 per quadrant, spilling unused slots up to 64 total).
        // Within each quadrant, prioritize outer-band carrier features (10 outer + 6 inner) so the full outer
        // silhouette/wings of a rigid carrier are preserved even when a large tool covers the center.
        let q0 = connected.filter { $0.ox >= 0 && $0.oy >= 0 }
        let q1 = connected.filter { $0.ox < 0 && $0.oy >= 0 }
        let q2 = connected.filter { $0.ox < 0 && $0.oy < 0 }
        let q3 = connected.filter { $0.ox >= 0 && $0.oy < 0 }

        let maxCarrierCount = 64
        let perQuadQuota = 16
        let outerBandQuota = 10
        var selectedCarrier: [Feature] = []
        selectedCarrier.reserveCapacity(min(connected.count, maxCarrierCount))

        var overflow: [Feature] = []
        for quad in [q0, q1, q2, q3] {
            guard !quad.isEmpty else { continue }
            var minR = Double.infinity
            var maxR = 0.0
            for f in quad {
                let r = hypot(Double(f.ox), Double(f.oy))
                if r < minR { minR = r }
                if r > maxR { maxR = r }
            }
            let midR = 0.5 * (minR + maxR)
            let outerBand = quad
                .filter { hypot(Double($0.ox), Double($0.oy)) >= midR }
                .sorted {
                    if abs($0.weight - $1.weight) > 0.05 { return $0.weight > $1.weight }
                    return ($0.ox * $0.ox + $0.oy * $0.oy) > ($1.ox * $1.ox + $1.oy * $1.oy)
                }
            let innerBand = quad
                .filter { hypot(Double($0.ox), Double($0.oy)) < midR }
                .sorted { $0.weight > $1.weight }

            var quadPicked: [Feature] = []
            quadPicked.reserveCapacity(min(quad.count, perQuadQuota))
            let takeOuter = min(outerBand.count, outerBandQuota)
            quadPicked.append(contentsOf: outerBand.prefix(takeOuter))
            let innerBudget = min(innerBand.count, perQuadQuota - quadPicked.count)
            quadPicked.append(contentsOf: innerBand.prefix(innerBudget))

            var remOuterStart = takeOuter
            if quadPicked.count < perQuadQuota && outerBand.count > remOuterStart {
                let extra = min(perQuadQuota - quadPicked.count, outerBand.count - remOuterStart)
                quadPicked.append(contentsOf: outerBand[remOuterStart..<(remOuterStart + extra)])
                remOuterStart += extra
            }
            selectedCarrier.append(contentsOf: quadPicked)
            if outerBand.count > remOuterStart {
                overflow.append(contentsOf: outerBand[remOuterStart...])
            }
            if innerBand.count > innerBudget {
                overflow.append(contentsOf: innerBand[innerBudget...])
            }
        }
        if selectedCarrier.count < maxCarrierCount && !overflow.isEmpty {
            overflow.sort {
                if abs($0.weight - $1.weight) > 0.05 { return $0.weight > $1.weight }
                return ($0.ox * $0.ox + $0.oy * $0.oy) > ($1.ox * $1.ox + $1.oy * $1.oy)
            }
            let extra = min(maxCarrierCount - selectedCarrier.count, overflow.count)
            selectedCarrier.append(contentsOf: overflow.prefix(extra))
        }
        guard !selectedCarrier.isEmpty else { return }

        // Merge: keep up to (maxFeatures - selectedCarrier.count) top existing features (at least 64 when available),
        // prioritizing core + inner rim before external collar, plus up to 64 verified rigid carrier features (<= 128 total).
        let existingBudget = max(64, Self.maxFeatures - selectedCarrier.count)
        let existingInside = features.filter { !$0.isOuterMargin }.sorted { $0.weight > $1.weight }
        let existingOuter = features.filter { $0.isOuterMargin }.sorted { $0.weight > $1.weight }
        var keptExisting: [Feature] = []
        keptExisting.reserveCapacity(min(features.count, existingBudget))
        let takeInside = min(existingInside.count, existingBudget)
        keptExisting.append(contentsOf: existingInside.prefix(takeInside))
        if keptExisting.count < existingBudget && !existingOuter.isEmpty {
            let takeOuter = min(existingBudget - keptExisting.count, existingOuter.count)
            keptExisting.append(contentsOf: existingOuter.prefix(takeOuter))
        }

        // Expand `targetBoxTracker` to enclose `targetBoxTracker` union accepted carrier bounds
        // (clamped to `maxBoxTrackerWidth` / `maxBoxTrackerHeight`).
        var maxAbsOx = Double(coreHalfW)
        var maxAbsOy = Double(coreHalfH)
        for c in selectedCarrier {
            maxAbsOx = max(maxAbsOx, Double(abs(c.ox)))
            maxAbsOy = max(maxAbsOy, Double(abs(c.oy)))
        }
        let expandedW = min(Self.maxBoxTrackerWidth, max(Double(targetBoxTracker.width), maxAbsOx * 2.0))
        let expandedH = min(Self.maxBoxTrackerHeight, max(Double(targetBoxTracker.height), maxAbsOy * 2.0))
        self.targetBoxTracker = CGSize(width: expandedW, height: expandedH)

        var merged = keptExisting
        merged.append(contentsOf: selectedCarrier)
        if merged.count > Self.maxFeatures {
            merged.sort { $0.weight > $1.weight }
            merged.removeLast(merged.count - Self.maxFeatures)
        } else {
            merged.sort { $0.weight > $1.weight }
        }
        self.features = merged
        self.carrierFeatureCount = selectedCarrier.count
        self.lastUnoccludedSamples = merged.count

        // Rebuild `halfFeatures` strictly from verified full-res features on `downsample2x(referenceFrame)`
        // so coarse pyramid search uses ONLY verified target + co-moving carrier pixels (zero stationary background).
        rebuildHalfFeaturesFromVerified(keptExisting: keptExisting, carrier: selectedCarrier)
    }

    private func rebuildHalfFeaturesFromVerified(keptExisting: [Feature], carrier: [Feature]) {
        guard min(targetBoxTracker.width, targetBoxTracker.height) >= 24.0,
              referenceFrame.width >= 64, referenceFrame.height >= 64,
              let halfRef = Self.downsample2x(referenceFrame) else {
            return
        }
        let hw = halfRef.width
        let hh = halfRef.height
        let halfAnchorX = Int((referenceAnchorTracker.x * 0.5).rounded())
        let halfAnchorY = Int((referenceAnchorTracker.y * 0.5).rounded())
        let hMargin = 2 // tap = 1 -> margin = tap + 1
        let tapBytes = 4
        let rowTapBytes = hw * 4

        var seen = Set<Int>()
        seen.reserveCapacity(64)

        func sampleHalfList(_ source: [Feature], limit: Int) -> [Feature] {
            var out: [Feature] = []
            out.reserveCapacity(limit)
            halfRef.bytes.withUnsafeBufferPointer { buf in
                guard let ptr = buf.baseAddress else { return }
                for f in source {
                    guard out.count < limit else { break }
                    let hox = Int((Double(f.ox) * 0.5).rounded())
                    let hoy = Int((Double(f.oy) * 0.5).rounded())
                    let px = halfAnchorX + hox
                    let py = halfAnchorY + hoy
                    guard px >= hMargin, px < hw - hMargin, py >= hMargin, py < hh - hMargin else { continue }
                    let key = py * hw + px
                    guard seen.insert(key).inserted else { continue }
                    let base = key * 4
                    let iL = base - tapBytes
                    let iR = base + tapBytes
                    let iU = base - rowTapBytes
                    let iD = base + rowTapBytes
                    let lR = Int(ptr[iL]), lG = Int(ptr[iL + 1]), lB = Int(ptr[iL + 2])
                    let rR = Int(ptr[iR]), rG = Int(ptr[iR + 1]), rB = Int(ptr[iR + 2])
                    let uR = Int(ptr[iU]), uG = Int(ptr[iU + 1]), uB = Int(ptr[iU + 2])
                    let dR = Int(ptr[iD]), dG = Int(ptr[iD + 1]), dB = Int(ptr[iD + 2])
                    let gxR = rR - lR, gxG = rG - lG, gxB = rB - lB
                    let gyR = dR - uR, gyG = dG - uG, gyB = dB - uB
                    let gradNorm = sqrt(Double(gxR * gxR + gxG * gxG + gxB * gxB + gyR * gyR + gyG * gyG + gyB * gyB))
                    out.append(Feature(
                        ox: hox,
                        oy: hoy,
                        weight: f.weight,
                        isOuterMargin: f.isOuterMargin,
                        isInnerRim: f.isInnerRim,
                        rInf: f.rInf,
                        lR: lR, lG: lG, lB: lB,
                        rR: rR, rG: rG, rB: rB,
                        uR: uR, uG: uG, uB: uB,
                        dR: dR, dG: dG, dB: dB,
                        gxR: gxR, gxG: gxG, gxB: gxB,
                        gyR: gyR, gyG: gyG, gyB: gyB,
                        gradNorm: gradNorm
                    ))
                }
            }
            return out
        }

        // Balance half-res features (up to 48 total: up to 24 verified carrier + up to 24 original target).
        var rebuilt = sampleHalfList(carrier.sorted { $0.weight > $1.weight }, limit: 24)
        let targetBudget = max(0, 48 - rebuilt.count)
        rebuilt.append(contentsOf: sampleHalfList(keptExisting.sorted { $0.weight > $1.weight }, limit: targetBudget))
        if rebuilt.count >= 8 {
            rebuilt.sort { $0.weight > $1.weight }
            self.halfFeatures = rebuilt
        }
    }

    // MARK: - Reference-Frame Temporal Catch-Up

    /// Replays buffered frames chronologically from `referenceFrame.timestamp` up to the latest frame.
    /// Fails closed on frame gaps (`> maxFrameGapSeconds`), geometry change, loss, or ambiguity.
    @discardableResult
    func catchUp(
        through frames: [TrackerFrame],
        maxFrameGapSeconds: Double = VisualFollowSession.defaultStallThresholdSeconds,
        pointerGlobal: CGPoint? = nil
    ) -> CatchUpResult {
        catchUpWithCarrierAnchor(
            through: frames,
            maxFrameGapSeconds: maxFrameGapSeconds,
            pointerGlobal: pointerGlobal
        ).result
    }

    func catchUpWithCarrierAnchor(
        through frames: [TrackerFrame],
        maxFrameGapSeconds: Double = VisualFollowSession.defaultStallThresholdSeconds,
        pointerGlobal: CGPoint? = nil
    ) -> (
        result: CatchUpResult,
        maxMovedFrame: TrackerFrame?,
        maxMovedPoint: CGPoint?,
        maxDisplacement: Double,
        midFrame: TrackerFrame?,
        midPoint: CGPoint?
    ) {
        guard isValid else {
            return (
                CatchUpResult(stepsReplayed: 0, lastStep: nil, succeeded: false, failureReason: "insufficient_texture"),
                nil, nil, 0.0, nil, nil
            )
        }
        var replayed = 0
        var lastResult: TrackStepResult?
        var maxMovedFrame: TrackerFrame?
        var maxMovedPoint: CGPoint?
        var maxDisp = 0.0
        var replayedClean: [(frame: TrackerFrame, point: CGPoint)] = []
        let sorted = frames.filter { $0.timestamp > lastTimestamp }.sorted { $0.timestamp < $1.timestamp }
        replayedClean.reserveCapacity(sorted.count)

        func pickMid() -> (TrackerFrame?, CGPoint?) {
            guard replayedClean.count >= 3 else { return (nil, nil) }
            let mid = replayedClean[replayedClean.count / 2]
            return (mid.frame, mid.point)
        }

        for frame in sorted {
            if frame.timestamp - lastTimestamp > maxFrameGapSeconds {
                isLost = true
                let (mf, mp) = pickMid()
                return (
                    CatchUpResult(stepsReplayed: replayed, lastStep: lastResult, succeeded: false, failureReason: "stall"),
                    maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
                )
            }
            let result = step(frame, pointerGlobal: pointerGlobal)
            replayed += 1
            lastResult = result
            if result.geometryChanged {
                let (mf, mp) = pickMid()
                return (
                    CatchUpResult(stepsReplayed: replayed, lastStep: result, succeeded: false, failureReason: "geometry_changed"),
                    maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
                )
            }
            if result.lost {
                let (mf, mp) = pickMid()
                return (
                    CatchUpResult(stepsReplayed: replayed, lastStep: result, succeeded: false, failureReason: "lost"),
                    maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
                )
            }
            if result.ambiguous {
                let (mf, mp) = pickMid()
                return (
                    CatchUpResult(stepsReplayed: replayed, lastStep: result, succeeded: false, failureReason: "ambiguous"),
                    maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
                )
            }
            if !result.weak {
                replayedClean.append((frame, result.trackerPoint))
                let d = Double(hypot(
                    result.trackerPoint.x - referenceAnchorTracker.x,
                    result.trackerPoint.y - referenceAnchorTracker.y
                ))
                if d > maxDisp {
                    maxDisp = d
                    maxMovedFrame = frame
                    maxMovedPoint = result.trackerPoint
                }
            }
        }
        let (mf, mp) = pickMid()
        if let last = lastResult, last.weak {
            return (
                CatchUpResult(stepsReplayed: replayed, lastStep: last, succeeded: false, failureReason: "weak_target"),
                maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
            )
        }
        return (
            CatchUpResult(stepsReplayed: replayed, lastStep: lastResult, succeeded: true, failureReason: nil),
            maxMovedFrame, maxMovedPoint, maxDisp, mf, mp
        )
    }

    // MARK: - Lead Projection

    /// Projects the tracked global point forward by `min(now - lastTimestamp, maxLeadMs)` using
    /// clamped velocity, strictly clamped inside `referenceFrame.frameBounds`.
    func projectedGlobalPoint(
        at now: Double = TrackerFrame.monotonicNow(),
        maxLeadMs: Double = defaultMaxLeadMs
    ) -> CGPoint {
        let raw = unclampedProjectedGlobalPoint(at: now, maxLeadMs: maxLeadMs)
        return DisplayGeometry.clampQuartzPoint(raw, to: referenceFrame.frameBounds)
    }

    func unclampedProjectedGlobalPoint(
        at now: Double = TrackerFrame.monotonicNow(),
        maxLeadMs: Double = defaultMaxLeadMs
    ) -> CGPoint {
        let clampedLead = min(max(0.0, now - lastTimestamp), max(0.0, maxLeadMs) / 1000.0)
        let base = currentGlobalPoint
        let vel = velocityPtPerSec
        return CGPoint(
            x: base.x + vel.x * CGFloat(clampedLead),
            y: base.y + vel.y * CGFloat(clampedLead)
        )
    }
}

// MARK: - Visual Follow Session State Machine (Epoch/Owner Fencing + Fail-Safe)

/// High-level state machine for visual target following with epoch/owner fencing,
/// lazy frame ring buffer management, and fail-closed termination guarantees.
final class VisualFollowSession: @unchecked Sendable {
    enum EndReason: String, Sendable, Equatable {
        case lost
        case ambiguous
        case stall
        case outOfBounds = "out_of_bounds"
        case timeout
        case externalStop = "external_stop"
        case speechStop = "speech_stop"
        case speechRelease = "speech_release"
        case escapeKey = "escape_key"
        case gateCancelled = "gate_cancelled"
        case superseded
        case geometryChanged = "geometry_changed"
        case dispatchError = "dispatch_error"
        case insufficientTexture = "insufficient_texture"
        case staleReference = "stale_reference"
        case closed
    }

    struct Snapshot: Sendable, Equatable {
        let active: Bool
        let owner: UUID?
        let epoch: UInt64
        let label: String?
        let startedAt: Double
        let maxDurationSeconds: Double
        let hold: Bool
        let button: CGMouseButton
        let lastGlobalPoint: CGPoint
        let velocityPtPerSec: CGPoint
        let samplesTracked: Int
        let lastScore: Double
        let endReason: String?
    }

    struct StartOutcome: Sendable, Equatable {
        let accepted: Bool
        let owner: UUID?
        let epoch: UInt64
        let initialGlobalPoint: CGPoint?
        let catchUpSteps: Int
        let score: Double
        let secondPeakScore: Double
        let rejectReason: String?

        init(
            accepted: Bool,
            owner: UUID?,
            epoch: UInt64,
            initialGlobalPoint: CGPoint?,
            catchUpSteps: Int,
            score: Double,
            secondPeakScore: Double = 0.0,
            rejectReason: String?
        ) {
            self.accepted = accepted
            self.owner = owner
            self.epoch = epoch
            self.initialGlobalPoint = initialGlobalPoint
            self.catchUpSteps = catchUpSteps
            self.score = score
            self.secondPeakScore = secondPeakScore
            self.rejectReason = rejectReason
        }
    }

    struct ObserveOutcome: Sendable, Equatable {
        enum Action: Sendable, Equatable {
            case idle
            case update(owner: UUID, epoch: UInt64, point: CGPoint, hold: Bool, button: CGMouseButton, score: Double)
            case coast(owner: UUID, epoch: UInt64, score: Double)
            case stop(owner: UUID, epoch: UInt64, reason: String, shouldReleaseMouse: Bool, lastPoint: CGPoint, button: CGMouseButton)
        }
        let action: Action
        let step: TrackStepResult?
    }

    struct StopOutcome: Sendable, Equatable {
        let stopped: Bool
        let owner: UUID?
        let reason: String
        let shouldReleaseMouse: Bool
        let lastGlobalPoint: CGPoint?
        let button: CGMouseButton
        let samplesTracked: Int
        let heldSeconds: Double
    }

    static let defaultDurationMs: Int = 15_000
    static let maxDurationMs: Int = 30_000
    static let minDurationMs: Int = 250
    static let defaultStallThresholdSeconds: Double = 0.50
    static let defaultMaxLeadMs: Double = AdaptiveVisualTracker.defaultMaxLeadMs
    static let maxReferenceAgeSeconds: Double = 4.0

    let frameBuffer: TargetFrameBuffer
    let stallThresholdSeconds: Double
    let maxLeadMs: Double

    private let lock = NSLock()
    private var _active: Bool = false
    private var _owner: UUID?
    private var _epoch: UInt64 = 0
    private var _label: String?
    private var _startedAt: Double = 0
    private var _maxDurationSeconds: Double = Double(defaultDurationMs) / 1000.0
    private var _hold: Bool = false
    private var _button: CGMouseButton = .left
    private var _lastGlobalPoint: CGPoint = .zero
    private var _velocityPtPerSec: CGPoint = .zero
    private var _samplesTracked: Int = 0
    private var _lastScore: Double = 0
    private var _lastFrameTimestamp: Double = 0
    private var _endReason: String?
    private var tracker: AdaptiveVisualTracker?

    init(
        frameBuffer: TargetFrameBuffer = TargetFrameBuffer(),
        stallThresholdSeconds: Double = defaultStallThresholdSeconds,
        maxLeadMs: Double = defaultMaxLeadMs
    ) {
        self.frameBuffer = frameBuffer
        self.stallThresholdSeconds = max(0.08, stallThresholdSeconds)
        self.maxLeadMs = max(0.0, min(200.0, maxLeadMs))
    }

    var active: Bool { lock.withLock { _active } }
    var owner: UUID? { lock.withLock { _owner } }
    var epoch: UInt64 { lock.withLock { _epoch } }
    var startedAt: Double { lock.withLock { _startedAt } }
    var maxDurationSeconds: Double { lock.withLock { _maxDurationSeconds } }
    var hold: Bool { lock.withLock { _hold } }
    var button: CGMouseButton { lock.withLock { _button } }
    var lastGlobalPoint: CGPoint { lock.withLock { _lastGlobalPoint } }
    var velocityPtPerSec: CGPoint { lock.withLock { _velocityPtPerSec } }
    var samplesTracked: Int { lock.withLock { _samplesTracked } }
    var endReason: String? { lock.withLock { _endReason } }
    var referenceExactSize: (width: Int, height: Int)? {
        lock.withLock {
            guard _active, let t = tracker else { return nil }
            return (t.referenceFrame.width, t.referenceFrame.height)
        }
    }

    var snapshot: Snapshot {
        lock.withLock {
            Snapshot(
                active: _active,
                owner: _owner,
                epoch: _epoch,
                label: _label,
                startedAt: _startedAt,
                maxDurationSeconds: _maxDurationSeconds,
                hold: _hold,
                button: _button,
                lastGlobalPoint: _lastGlobalPoint,
                velocityPtPerSec: _velocityPtPerSec,
                samplesTracked: _samplesTracked,
                lastScore: _lastScore,
                endReason: _endReason
            )
        }
    }

    /// Synchronously advances the epoch to fence any in-flight `start` or `observe` call.
    @discardableResult
    func invalidateEpoch() -> UInt64 {
        lock.withLock {
            _epoch &+= 1
            return _epoch
        }
    }

    func armBuffer() {
        frameBuffer.arm()
    }

    func disarmBuffer() {
        frameBuffer.disarm()
    }

    func start(
        referenceFrame: TrackerFrame,
        anchorGlobal: CGPoint,
        targetBoxGlobal: CGSize? = nil,
        hold: Bool = true,
        button: CGMouseButton = .left,
        durationMs: Int? = nil,
        label: String? = nil,
        expectedEpoch: UInt64? = nil,
        now: Double = TrackerFrame.monotonicNow()
    ) -> StartOutcome {
        func rejectLocked(
            _ reason: EndReason,
            epoch: UInt64,
            catchUpSteps: Int = 0,
            score: Double = 0.0,
            secondPeakScore: Double = 0.0
        ) -> StartOutcome {
            if !_active {
                frameBuffer.disarm()
            }
            return StartOutcome(
                accepted: false,
                owner: nil,
                epoch: epoch,
                initialGlobalPoint: nil,
                catchUpSteps: catchUpSteps,
                score: score,
                secondPeakScore: secondPeakScore,
                rejectReason: reason.rawValue
            )
        }

        func rejectUnlocked(
            _ reason: EndReason,
            epoch: UInt64,
            catchUpSteps: Int = 0,
            score: Double = 0.0,
            secondPeakScore: Double = 0.0
        ) -> StartOutcome {
            lock.withLock {
                if !_active {
                    frameBuffer.disarm()
                }
            }
            return StartOutcome(
                accepted: false,
                owner: nil,
                epoch: epoch,
                initialGlobalPoint: nil,
                catchUpSteps: catchUpSteps,
                score: score,
                secondPeakScore: secondPeakScore,
                rejectReason: reason.rawValue
            )
        }

        let initialEpoch = lock.withLock { _epoch }
        if let expectedEpoch, expectedEpoch != initialEpoch {
            return rejectUnlocked(.superseded, epoch: initialEpoch)
        }
        guard referenceFrame.isValidBuffer else {
            return rejectUnlocked(.insufficientTexture, epoch: initialEpoch)
        }
        guard referenceFrame.frameBounds.insetBy(dx: -1, dy: -1).contains(anchorGlobal) else {
            return rejectUnlocked(.outOfBounds, epoch: initialEpoch)
        }
        guard now - referenceFrame.timestamp <= Self.maxReferenceAgeSeconds else {
            return rejectUnlocked(.staleReference, epoch: initialEpoch)
        }

        let bufferedAfter = frameBuffer.frames(after: referenceFrame.timestamp, upTo: now)
        let latest = bufferedAfter.last ?? referenceFrame
        if now - latest.timestamp > stallThresholdSeconds {
            return rejectUnlocked(bufferedAfter.isEmpty ? .staleReference : .stall, epoch: initialEpoch)
        }

        let newTracker = AdaptiveVisualTracker(
            referenceFrame: referenceFrame,
            anchorGlobal: anchorGlobal,
            targetBoxGlobal: targetBoxGlobal,
            latestFrame: bufferedAfter.last
        )
        guard newTracker.isValid else {
            return rejectUnlocked(.insufficientTexture, epoch: initialEpoch)
        }

        var catchUpSteps = 0
        var maxMovedFrame: TrackerFrame?
        var maxMovedPoint: CGPoint?
        var maxMovedDisp: Double = 0.0
        var latestMovedFrame: TrackerFrame?
        var latestMovedPoint: CGPoint?
        var midMovedFrame: TrackerFrame?
        var midMovedPoint: CGPoint?

        if !bufferedAfter.isEmpty {
            let first = bufferedAfter[0]
            let initialGap = first.timestamp - referenceFrame.timestamp
            if initialGap > stallThresholdSeconds && initialGap <= Self.maxReferenceAgeSeconds {
                // Single preProbe after VLM RTT OR partial early-frame eviction in ring buffer:
                // run one-shot wide coarse-pyramid bootstrap from `referenceFrame -> first`,
                // reset velocity & trail so RTT never synthesizes bogus overshoot, then replay `bufferedAfter[1...]`.
                let boot = newTracker.bootstrapStep(first)
                catchUpSteps += 1
                if boot.geometryChanged {
                    return rejectUnlocked(
                        .geometryChanged,
                        epoch: initialEpoch,
                        catchUpSteps: catchUpSteps,
                        score: boot.score,
                        secondPeakScore: boot.secondPeakScore
                    )
                }
                if boot.ambiguous {
                    return rejectUnlocked(
                        .ambiguous,
                        epoch: initialEpoch,
                        catchUpSteps: catchUpSteps,
                        score: boot.score,
                        secondPeakScore: boot.secondPeakScore
                    )
                }
                if boot.lost || boot.weak {
                    return rejectUnlocked(
                        .lost,
                        epoch: initialEpoch,
                        catchUpSteps: catchUpSteps,
                        score: boot.score,
                        secondPeakScore: boot.secondPeakScore
                    )
                }
                newTracker.resetVelocityAndTrail(at: first.timestamp)
                let bootDisp = Double(hypot(
                    boot.trackerPoint.x - newTracker.referenceAnchorTracker.x,
                    boot.trackerPoint.y - newTracker.referenceAnchorTracker.y
                ))
                maxMovedFrame = first
                maxMovedPoint = boot.trackerPoint
                maxMovedDisp = bootDisp
                latestMovedFrame = first
                latestMovedPoint = boot.trackerPoint

                if bufferedAfter.count > 1 {
                    let tail = Array(bufferedAfter.dropFirst())
                    let catchUpInfo = newTracker.catchUpWithCarrierAnchor(through: tail, maxFrameGapSeconds: stallThresholdSeconds)
                    let catchUp = catchUpInfo.result
                    catchUpSteps += catchUp.stepsReplayed
                    guard catchUp.succeeded else {
                        let failReason = EndReason(rawValue: catchUp.failureReason ?? "") ?? .lost
                        let failScore = catchUp.lastStep?.score ?? newTracker.lastScore
                        let failSecondPeak = catchUp.lastStep?.secondPeakScore ?? newTracker.lastSecondPeakScore
                        return rejectUnlocked(
                            failReason,
                            epoch: initialEpoch,
                            catchUpSteps: catchUpSteps,
                            score: failScore,
                            secondPeakScore: failSecondPeak
                        )
                    }
                    if let mf = catchUpInfo.maxMovedFrame, let mp = catchUpInfo.maxMovedPoint, catchUpInfo.maxDisplacement > maxMovedDisp {
                        maxMovedFrame = mf
                        maxMovedPoint = mp
                        maxMovedDisp = catchUpInfo.maxDisplacement
                    }
                    if let midF = catchUpInfo.midFrame, let midP = catchUpInfo.midPoint {
                        midMovedFrame = midF
                        midMovedPoint = midP
                    } else {
                        midMovedFrame = first
                        midMovedPoint = boot.trackerPoint
                    }
                    if let lastF = tail.last {
                        latestMovedFrame = lastF
                        latestMovedPoint = newTracker.currentTrackerPoint
                    }
                }
            } else {
                let catchUpInfo = newTracker.catchUpWithCarrierAnchor(through: bufferedAfter, maxFrameGapSeconds: stallThresholdSeconds)
                let catchUp = catchUpInfo.result
                catchUpSteps = catchUp.stepsReplayed
                guard catchUp.succeeded else {
                    let failReason = EndReason(rawValue: catchUp.failureReason ?? "") ?? .lost
                    let failScore = catchUp.lastStep?.score ?? (catchUpSteps > 0 ? newTracker.lastScore : 0.0)
                    let failSecondPeak = catchUp.lastStep?.secondPeakScore ?? (catchUpSteps > 0 ? newTracker.lastSecondPeakScore : 0.0)
                    return rejectUnlocked(
                        failReason,
                        epoch: initialEpoch,
                        catchUpSteps: catchUpSteps,
                        score: failScore,
                        secondPeakScore: failSecondPeak
                    )
                }
                maxMovedFrame = catchUpInfo.maxMovedFrame
                maxMovedPoint = catchUpInfo.maxMovedPoint
                maxMovedDisp = catchUpInfo.maxDisplacement
                midMovedFrame = catchUpInfo.midFrame
                midMovedPoint = catchUpInfo.midPoint
                if let lastF = bufferedAfter.last {
                    latestMovedFrame = lastF
                    latestMovedPoint = newTracker.currentTrackerPoint
                }
            }
        }

        // General co-moving rigid-carrier expansion right after catchUp (before mousePressed):
        // prefer `latestMovedFrame` if displacement >= 6px, else the largest-displacement catch-up frame.
        if let lf = latestMovedFrame, let lp = latestMovedPoint,
           Double(hypot(lp.x - newTracker.referenceAnchorTracker.x, lp.y - newTracker.referenceAnchorTracker.y)) >= 6.0 {
            newTracker.expandCoMovingRigidCarrier(
                referenceFrame: referenceFrame,
                movedFrame: lf,
                movedTrackerPoint: lp,
                midFrame: midMovedFrame,
                midTrackerPoint: midMovedPoint
            )
        } else if let mf = maxMovedFrame, let mp = maxMovedPoint, maxMovedDisp >= 6.0 {
            newTracker.expandCoMovingRigidCarrier(
                referenceFrame: referenceFrame,
                movedFrame: mf,
                movedTrackerPoint: mp,
                midFrame: midMovedFrame,
                midTrackerPoint: midMovedPoint
            )
        }

        let unclampedInitial = newTracker.unclampedProjectedGlobalPoint(at: now, maxLeadMs: maxLeadMs)
        guard referenceFrame.frameBounds.insetBy(dx: -8, dy: -8).contains(unclampedInitial) else {
            return rejectUnlocked(
                .outOfBounds,
                epoch: initialEpoch,
                catchUpSteps: catchUpSteps,
                score: newTracker.lastScore,
                secondPeakScore: newTracker.lastSecondPeakScore
            )
        }
        let clampedInitial = DisplayGeometry.clampQuartzPoint(unclampedInitial, to: referenceFrame.frameBounds)

        let clampedDurationMs = max(
            Self.minDurationMs,
            min(Self.maxDurationMs, durationMs ?? Self.defaultDurationMs)
        )

        return lock.withLock {
            if let expectedEpoch, expectedEpoch != _epoch {
                return rejectLocked(
                    .superseded,
                    epoch: _epoch,
                    catchUpSteps: catchUpSteps,
                    score: newTracker.lastScore,
                    secondPeakScore: newTracker.lastSecondPeakScore
                )
            }
            frameBuffer.arm()
            _epoch &+= 1
            let newOwner = UUID()
            _active = true
            _owner = newOwner
            _label = label
            _startedAt = now
            _maxDurationSeconds = Double(clampedDurationMs) / 1000.0
            _hold = hold
            _button = button
            _lastGlobalPoint = clampedInitial
            _velocityPtPerSec = newTracker.velocityPtPerSec
            _samplesTracked = 0
            _lastScore = newTracker.lastScore
            _lastFrameTimestamp = latest.timestamp
            _endReason = nil
            tracker = newTracker

            return StartOutcome(
                accepted: true,
                owner: newOwner,
                epoch: _epoch,
                initialGlobalPoint: clampedInitial,
                catchUpSteps: catchUpSteps,
                score: newTracker.lastScore,
                secondPeakScore: newTracker.lastSecondPeakScore,
                rejectReason: nil
            )
        }
    }

    @discardableResult
    func calibrateToolOcclusion(
        before: TrackerFrame,
        after: TrackerFrame,
        pointerGlobal: CGPoint,
        owner expectedOwner: UUID? = nil
    ) -> CGRect? {
        lock.withLock {
            guard _active, let tracker else { return nil }
            if let expectedOwner, _owner != expectedOwner { return nil }
            return tracker.calibrateToolOcclusion(before: before, after: after, pointerGlobal: pointerGlobal)
        }
    }

    func observe(
        _ frame: TrackerFrame,
        now: Double = TrackerFrame.monotonicNow(),
        pointerGlobal: CGPoint? = nil,
        respectDispatchGate: Bool = true
    ) -> ObserveOutcome {
        if frameBuffer.isArmed {
            _ = frameBuffer.push(frame)
        }

        return lock.withLock {
            guard _active, let currentOwner = _owner, let activeTracker = tracker else {
                return ObserveOutcome(action: .idle, step: nil)
            }

            func terminateLocked(_ reason: String, step: TrackStepResult? = nil) -> ObserveOutcome {
                let prevHold = _hold
                let prevPoint = _lastGlobalPoint
                let prevButton = _button
                let prevEpoch = _epoch
                _active = false
                _owner = nil
                _epoch &+= 1
                _endReason = reason
                tracker = nil
                frameBuffer.disarm()
                return ObserveOutcome(
                    action: .stop(
                        owner: currentOwner,
                        epoch: prevEpoch,
                        reason: reason,
                        shouldReleaseMouse: prevHold,
                        lastPoint: prevPoint,
                        button: prevButton
                    ),
                    step: step
                )
            }

            if respectDispatchGate, !LiveDispatchGate.mayCommit {
                return terminateLocked(EndReason.gateCancelled.rawValue)
            }

            if now - _startedAt >= _maxDurationSeconds {
                return terminateLocked(EndReason.timeout.rawValue)
            }

            if frame.timestamp - _lastFrameTimestamp > stallThresholdSeconds ||
               now - frame.timestamp > stallThresholdSeconds {
                return terminateLocked(EndReason.stall.rawValue)
            }

            if frame.timestamp <= _lastFrameTimestamp {
                return ObserveOutcome(
                    action: .coast(owner: currentOwner, epoch: _epoch, score: _lastScore),
                    step: nil
                )
            }

            let step = activeTracker.step(frame, pointerGlobal: pointerGlobal ?? _lastGlobalPoint, isHolding: _hold)
            _lastFrameTimestamp = frame.timestamp
            _velocityPtPerSec = step.velocityPtPerSec
            _lastScore = step.score

            if step.geometryChanged {
                return terminateLocked(EndReason.geometryChanged.rawValue, step: step)
            }
            if step.lost {
                return terminateLocked(EndReason.lost.rawValue, step: step)
            }
            if step.ambiguous {
                return terminateLocked(EndReason.ambiguous.rawValue, step: step)
            }
            if step.weak {
                return ObserveOutcome(
                    action: .coast(owner: currentOwner, epoch: _epoch, score: step.score),
                    step: step
                )
            }

            let unclampedProjected = activeTracker.unclampedProjectedGlobalPoint(at: now, maxLeadMs: maxLeadMs)
            if !frame.frameBounds.contains(step.globalPoint) ||
               !frame.frameBounds.insetBy(dx: -8, dy: -8).contains(unclampedProjected) {
                return terminateLocked(EndReason.outOfBounds.rawValue, step: step)
            }

            let projected = DisplayGeometry.clampQuartzPoint(unclampedProjected, to: frame.frameBounds)
            _lastGlobalPoint = projected
            _samplesTracked += 1

            return ObserveOutcome(
                action: .update(
                    owner: currentOwner,
                    epoch: _epoch,
                    point: projected,
                    hold: _hold,
                    button: _button,
                    score: step.score
                ),
                step: step
            )
        }
    }

    /// Periodic watchdog for stream stalls or hard duration timeouts when no frames arrive.
    @discardableResult
    func checkWatchdog(
        now: Double = TrackerFrame.monotonicNow(),
        expectedOwner: UUID? = nil
    ) -> StopOutcome? {
        let stopReason: EndReason? = lock.withLock {
            guard _active else { return nil }
            if let expectedOwner, _owner != expectedOwner { return nil }
            if now - _startedAt >= _maxDurationSeconds {
                return .timeout
            }
            if now - _lastFrameTimestamp >= stallThresholdSeconds {
                return .stall
            }
            return nil
        }
        guard let stopReason else { return nil }
        return stop(reason: stopReason, owner: expectedOwner, now: now)
    }

    @discardableResult
    func stop(
        reason: EndReason,
        owner expectedOwner: UUID? = nil,
        disarmBuffer: Bool = true,
        now: Double = TrackerFrame.monotonicNow()
    ) -> StopOutcome {
        stop(reason: reason.rawValue, owner: expectedOwner, disarmBuffer: disarmBuffer, now: now)
    }

    @discardableResult
    func stop(
        reason: String,
        owner expectedOwner: UUID? = nil,
        disarmBuffer: Bool = true,
        now: Double = TrackerFrame.monotonicNow()
    ) -> StopOutcome {
        lock.withLock {
            guard _active, let currentOwner = _owner else {
                if disarmBuffer { frameBuffer.disarm() }
                return StopOutcome(
                    stopped: false,
                    owner: nil,
                    reason: reason,
                    shouldReleaseMouse: false,
                    lastGlobalPoint: nil,
                    button: _button,
                    samplesTracked: _samplesTracked,
                    heldSeconds: 0
                )
            }
            if let expectedOwner, expectedOwner != currentOwner {
                return StopOutcome(
                    stopped: false,
                    owner: currentOwner,
                    reason: reason,
                    shouldReleaseMouse: false,
                    lastGlobalPoint: nil,
                    button: _button,
                    samplesTracked: _samplesTracked,
                    heldSeconds: 0
                )
            }
            let prevHold = _hold
            let prevPoint = _lastGlobalPoint
            let prevButton = _button
            let prevSamples = _samplesTracked
            let heldSeconds = max(0.0, now - _startedAt)

            _active = false
            _owner = nil
            _epoch &+= 1
            _endReason = reason
            tracker = nil
            if disarmBuffer {
                frameBuffer.disarm()
            }

            return StopOutcome(
                stopped: true,
                owner: currentOwner,
                reason: reason,
                shouldReleaseMouse: prevHold,
                lastGlobalPoint: prevPoint,
                button: prevButton,
                samplesTracked: prevSamples,
                heldSeconds: heldSeconds
            )
        }
    }
}

// MARK: - High-Level Visual Follow Controller (Bridges Session + InputExecutor)

/// Connects `VisualFollowSession` to `InputExecutor` primitives with zero idle overhead,
/// automatic post-press self-occlusion calibration, and guaranteed fail-safe mouse release.
final class VisualFollowController: @unchecked Sendable {
    let session: VisualFollowSession

    private struct Binding {
        let owner: UUID
        let button: CGMouseButton
        let executor: InputExecutor
        let observation: Observation?
        let pressOwner: UUID?
        let moveIndicator: (@MainActor @Sendable (CGPoint) -> Void)?
        var prePressFrame: TrackerFrame?
        var needsOcclusionCalibration: Bool
    }

    private let lock = NSLock()
    private var startingOwner: UUID?
    private var binding: Binding?

    init(session: VisualFollowSession = VisualFollowSession()) {
        self.session = session
    }

    var isActive: Bool { session.active }
    var frameBuffer: TargetFrameBuffer { session.frameBuffer }

    @discardableResult
    func start(
        referenceFrame: TrackerFrame,
        anchorGlobal: CGPoint,
        targetBoxGlobal: CGSize? = nil,
        hold: Bool = true,
        button: CGMouseButton = .left,
        durationMs: Int? = nil,
        label: String? = nil,
        executor: InputExecutor,
        observation: Observation? = nil,
        moveIndicator: (@MainActor @Sendable (CGPoint) -> Void)? = nil,
        expectedEpoch: UInt64? = nil,
        now: Double = TrackerFrame.monotonicNow()
    ) throws -> VisualFollowSession.StartOutcome {
        if isActive || lock.withLock({ binding != nil }) {
            _ = stop(reason: .superseded, disarmBuffer: false, now: now)
        }

        let prePressFrame = session.frameBuffer.latestFrame ?? referenceFrame
        let outcome = session.start(
            referenceFrame: referenceFrame,
            anchorGlobal: anchorGlobal,
            targetBoxGlobal: targetBoxGlobal,
            hold: hold,
            button: button,
            durationMs: durationMs,
            label: label,
            expectedEpoch: expectedEpoch,
            now: now
        )
        guard outcome.accepted, let owner = outcome.owner, let initialPt = outcome.initialGlobalPoint else {
            if !session.active {
                session.disarmBuffer()
            }
            return outcome
        }

        lock.withLock {
            startingOwner = owner
        }

        do {
            if hold, let observation, executor.virtualInput.isLiveHardware {
                try DesktopCapture.ensureInteractiveTarget(observation, point: initialPt)
            }
            let pressOwner: UUID?
            if hold {
                // Already-held button adoption: if our own session already holds this button,
                // adopt the existing press with a held drag update instead of emitting a duplicate mouseDown.
                if let existingPress = executor.heldState.primaryHeldPress,
                   existingPress.button == button {
                    try executor.postHeldPointerUpdate(to: initialPt, button: button, frame: observation)
                    pressOwner = existingPress.owner
                } else {
                    pressOwner = try executor.dispatchMouseDown(at: initialPt, button: button, frame: observation)
                }
            } else {
                try executor.postHeldPointerUpdate(to: initialPt, button: nil, frame: observation)
                pressOwner = nil
            }

            let committed: Bool = lock.withLock {
                guard startingOwner == owner, session.active, session.owner == owner else {
                    if startingOwner == owner {
                        startingOwner = nil
                    }
                    return false
                }
                startingOwner = nil
                binding = Binding(
                    owner: owner,
                    button: button,
                    executor: executor,
                    observation: observation,
                    pressOwner: pressOwner,
                    moveIndicator: moveIndicator,
                    prePressFrame: prePressFrame,
                    needsOcclusionCalibration: hold
                )
                return true
            }

            guard committed else {
                if hold {
                    if let pressOwner {
                        _ = try? executor.dispatchMouseUp(at: initialPt, button: button, owner: pressOwner, frame: observation)
                    } else {
                        _ = executor.releaseHeldMouseButtons()
                    }
                }
                _ = session.stop(reason: .superseded, owner: owner, now: now)
                return VisualFollowSession.StartOutcome(
                    accepted: false,
                    owner: nil,
                    epoch: session.epoch,
                    initialGlobalPoint: nil,
                    catchUpSteps: outcome.catchUpSteps,
                    score: outcome.score,
                    secondPeakScore: outcome.secondPeakScore,
                    rejectReason: VisualFollowSession.EndReason.superseded.rawValue
                )
            }

            if let moveIndicator {
                Task { @MainActor in moveIndicator(initialPt) }
            }
            return outcome
        } catch {
            lock.withLock {
                if startingOwner == owner {
                    startingOwner = nil
                }
            }
            _ = session.stop(reason: .dispatchError, owner: owner, now: now)
            throw error
        }
    }

    /// Zero-idle-overhead entry point for live video frame callbacks: returns `nil` immediately
    /// without touching `CGContext` or allocating memory unless armed or actively following.
    @discardableResult
    func onCGImage(
        _ cgImage: CGImage,
        timestamp: Double = TrackerFrame.monotonicNow(),
        frameBounds: CGRect,
        exactSize: (width: Int, height: Int)? = nil,
        maxDim: Int = 640,
        now: Double = TrackerFrame.monotonicNow()
    ) -> VisualFollowSession.ObserveOutcome? {
        guard session.active || session.frameBuffer.isArmed else { return nil }
        let effectiveExactSize = exactSize ?? session.referenceExactSize
        guard let trackerFrame = TrackerFrame.from(
            cgImage: cgImage,
            timestamp: timestamp,
            frameBounds: frameBounds,
            exactSize: effectiveExactSize,
            maxDim: maxDim
        ) else {
            return nil
        }
        return onFrame(trackerFrame, now: now)
    }

    @discardableResult
    func onFrame(
        _ trackerFrame: TrackerFrame,
        now: Double = TrackerFrame.monotonicNow()
    ) -> VisualFollowSession.ObserveOutcome {
        let calibrationInfo: (owner: UUID, prePress: TrackerFrame)? = lock.withLock {
            guard var b = binding, b.needsOcclusionCalibration, let pre = b.prePressFrame,
                  trackerFrame.timestamp > pre.timestamp else {
                return nil
            }
            b.needsOcclusionCalibration = false
            b.prePressFrame = nil
            binding = b
            return (b.owner, pre)
        }
        if let cal = calibrationInfo {
            _ = session.calibrateToolOcclusion(
                before: cal.prePress,
                after: trackerFrame,
                pointerGlobal: session.lastGlobalPoint,
                owner: cal.owner
            )
        }

        let outcome = session.observe(trackerFrame, now: now)
        switch outcome.action {
        case .idle, .coast:
            break

        case let .update(owner, epoch, point, hold, button, _):
            let activeBinding = lock.withLock { () -> Binding? in
                guard let b = binding, b.owner == owner else { return nil }
                return b
            }
            guard let activeBinding else { break }

            // Respect 0ms external voice release: if our press was already released externally,
            // terminate cleanly without emitting any trailing drag event.
            if hold, let pressOwner = activeBinding.pressOwner,
               !activeBinding.executor.heldState.ownsPress(button, owner: pressOwner) {
                _ = stop(reason: .speechRelease, owner: owner, now: now)
                return VisualFollowSession.ObserveOutcome(
                    action: .stop(
                        owner: owner,
                        epoch: epoch,
                        reason: VisualFollowSession.EndReason.speechRelease.rawValue,
                        shouldReleaseMouse: false,
                        lastPoint: point,
                        button: button
                    ),
                    step: outcome.step
                )
            }

            do {
                try activeBinding.executor.postHeldPointerUpdate(
                    to: point,
                    button: hold ? button : nil,
                    frame: activeBinding.observation
                )
                if let moveIndicator = activeBinding.moveIndicator {
                    Task { @MainActor in moveIndicator(point) }
                }
            } catch {
                _ = stop(reason: .dispatchError, owner: owner, now: now)
                return VisualFollowSession.ObserveOutcome(
                    action: .stop(
                        owner: owner,
                        epoch: epoch,
                        reason: VisualFollowSession.EndReason.dispatchError.rawValue,
                        shouldReleaseMouse: hold,
                        lastPoint: point,
                        button: button
                    ),
                    step: outcome.step
                )
            }

        case let .stop(owner, _, _, shouldReleaseMouse, lastPoint, button):
            let prev = lock.withLock { () -> Binding? in
                guard let b = binding, b.owner == owner else { return nil }
                binding = nil
                return b
            }
            if shouldReleaseMouse, let prev {
                releaseBindingMouse(prev, at: lastPoint, button: button)
            }
        }
        return outcome
    }

    @discardableResult
    func checkWatchdog(
        now: Double = TrackerFrame.monotonicNow(),
        expectedOwner: UUID? = nil
    ) -> VisualFollowSession.StopOutcome? {
        if let expectedOwner {
            let matches = lock.withLock { () -> Bool in
                if let b = binding {
                    return b.owner == expectedOwner
                }
                if let starting = startingOwner {
                    return starting == expectedOwner
                }
                return session.owner == expectedOwner
            }
            guard matches else { return nil }
        }
        guard let stopped = session.checkWatchdog(now: now, expectedOwner: expectedOwner),
              stopped.stopped else { return nil }
        let prev = lock.withLock { () -> Binding? in
            guard let b = binding, b.owner == stopped.owner else { return nil }
            binding = nil
            return b
        }
        if stopped.shouldReleaseMouse, let prev {
            releaseBindingMouse(prev, at: stopped.lastGlobalPoint, button: stopped.button)
        }
        return stopped
    }

    @discardableResult
    func stop(
        reason: VisualFollowSession.EndReason,
        owner expectedOwner: UUID? = nil,
        disarmBuffer: Bool = true,
        now: Double = TrackerFrame.monotonicNow()
    ) -> VisualFollowSession.StopOutcome {
        stop(reason: reason.rawValue, owner: expectedOwner, disarmBuffer: disarmBuffer, now: now)
    }

    @discardableResult
    func stop(
        reason: String,
        owner expectedOwner: UUID? = nil,
        disarmBuffer: Bool = true,
        now: Double = TrackerFrame.monotonicNow()
    ) -> VisualFollowSession.StopOutcome {
        lock.withLock {
            if expectedOwner == nil || startingOwner == expectedOwner {
                startingOwner = nil
            }
        }
        let outcome = session.stop(reason: reason, owner: expectedOwner, disarmBuffer: disarmBuffer, now: now)
        let prev = lock.withLock { () -> Binding? in
            guard let b = binding else { return nil }
            if let expectedOwner, b.owner != expectedOwner { return nil }
            if let stoppedOwner = outcome.owner, b.owner != stoppedOwner { return nil }
            binding = nil
            return b
        }
        if let prev {
            let shouldRelease = (outcome.stopped && outcome.shouldReleaseMouse) || (!outcome.stopped && prev.pressOwner != nil)
            if shouldRelease {
                let releasePoint = outcome.lastGlobalPoint ?? prev.executor.heldState.primaryHeldLocation
                let releaseButton = outcome.stopped ? outcome.button : prev.button
                releaseBindingMouse(prev, at: releasePoint, button: releaseButton)
            }
        }
        return outcome
    }

    private func releaseBindingMouse(_ b: Binding, at point: CGPoint?, button: CGMouseButton) {
        if let pressOwner = b.pressOwner {
            _ = try? b.executor.dispatchMouseUp(at: point, button: button, owner: pressOwner, frame: b.observation)
        } else {
            _ = b.executor.releaseHeldMouseButtons()
        }
    }
}
