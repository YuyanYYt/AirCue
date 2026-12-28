import CoreGraphics
import Foundation

/// Detected visual text-insertion caret inside a 1:1 native Retina ROI.
struct VisualCaretResult: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case appeared
        case blinked
    }

    let pointGlobal: CGPoint
    let clampedEditorBand: CGRect
    let kind: Kind
}

/// Detected localized interior edit-state change (e.g. placeholder disappearance or focus border activation)
/// strictly inside a divider-clamped sub-pane without whole-window switching.
struct LocalEditStateResult: Equatable, Sendable {
    let clampedEditorBand: CGRect
    let changedRatio: Double
}

/// Tolerant perceptual fingerprint of a window's chat/title header region (quantized 32×12 luma grid).
/// Tolerates minor rendering/antialiasing jitter and subtle status noise while catching recipient switches.
struct HeaderVisualFingerprint: Equatable, Sendable {
    let width: Int
    let height: Int
    let luma: [UInt8] // quantized 32x12 luma grid
    let sampleRect: CGRect

    func matches(
        _ other: HeaderVisualFingerprint,
        maxMeanDiff: Double = 9.0,
        maxChangedRatio: Double = 0.14
    ) -> Bool {
        guard width == other.width,
              height == other.height,
              luma.count == other.luma.count,
              !luma.isEmpty else {
            return false
        }
        let count = luma.count
        let cellDiffThreshold = 18
        var diffSum = 0
        var changedCells = 0

        let selfBg = Self.medianLuma(luma)
        let otherBg = Self.medianLuma(other.luma)
        var fgCount = 0
        var fgDiffSum = 0
        var fgChangedCells = 0

        for i in 0..<count {
            let a = Int(luma[i])
            let b = Int(other.luma[i])
            let d = abs(a - b)
            diffSum += d
            if d >= cellDiffThreshold {
                changedCells += 1
            }
            if abs(a - selfBg) >= 14 || abs(b - otherBg) >= 14 {
                fgCount += 1
                fgDiffSum += d
                if d >= cellDiffThreshold {
                    fgChangedCells += 1
                }
            }
        }

        let meanDiff = Double(diffSum) / Double(count)
        let changedRatio = Double(changedCells) / Double(count)
        if meanDiff > maxMeanDiff || changedRatio > maxChangedRatio {
            return false
        }

        // On wide chat headers where most cells are empty background paper, also verify the
        // foreground title/avatar cells themselves did not undergo a concentrated recipient swap.
        if fgCount >= 3 && fgChangedCells >= 3 {
            let fgMeanDiff = Double(fgDiffSum) / Double(fgCount)
            let fgChangedRatio = Double(fgChangedCells) / Double(fgCount)
            let fgMeanLimit = max(12.0, maxMeanDiff * 1.4)
            let fgRatioLimit = max(0.28, maxChangedRatio * 2.0)
            if fgMeanDiff > fgMeanLimit && fgChangedRatio > fgRatioLimit {
                return false
            }
        }
        return true
    }

    private static func medianLuma(_ values: [UInt8]) -> Int {
        guard !values.isEmpty else { return 0 }
        var hist = [Int](repeating: 0, count: 256)
        for v in values { hist[Int(v)] += 1 }
        let mid = values.count / 2
        var acc = 0
        for level in 0..<256 {
            acc += hist[level]
            if acc > mid { return level }
        }
        return 0
    }
}

/// Pure local, deterministic, zero-LLM-call 1:1 Retina ROI visual caret & local edit-state detector.
/// Operates directly on native `CGImage` pixels (zero downscaling) and uses 1D pane divider clamping
/// plus anti-false-positive guards so scrollbars, selected-row accent pills, clocks, icons, focus loss,
/// and incoming chat messages outside the clicked sub-pane can never masquerade as a text caret.
enum VisualCaretDetector {
    private struct PixelRect {
        let x0: Int
        let y0: Int
        let x1: Int
        let y1: Int

        var width: Int { max(0, x1 - x0) }
        var height: Int { max(0, y1 - y0) }
        var isEmpty: Bool { x0 >= x1 || y0 >= y1 }
    }

    private struct RGBMean {
        let r: Double
        let g: Double
        let b: Double
    }

    private struct NativeFrame {
        let rgba: [UInt8]
        let luma: [UInt8]
        let width: Int
        let height: Int
    }

    private struct Component {
        let minX: Int
        let minY: Int
        let maxX: Int
        let maxY: Int
        let pixelCount: Int
        let posCount: Int
        let negCount: Int

        var width: Int { maxX - minX + 1 }
        var height: Int { maxY - minY + 1 }
        var area: Int { width * height }
    }

    // MARK: - 1. Capture ROI Suggestion

    /// Computes a compact capture ROI in global Quartz points covering wide multiline chat boxes
    /// (e.g. clicking the right side of a WeChat input box where the caret appears top-left):
    /// `[-600...+120pt X, -130...+60pt Y]` intersected with `windowBounds`, cleanly unioned with
    /// an optional `modelHintGlobal` when nearby and capped to at most `720×240pt`.
    static func suggestedCaptureROI(
        around clickPoint: CGPoint,
        in windowBounds: CGRect,
        modelHintGlobal: CGRect? = nil
    ) -> CGRect {
        let base = CGRect(
            x: clickPoint.x - 600,
            y: clickPoint.y - 130,
            width: 720,
            height: 190
        )
        guard !windowBounds.isNull, !windowBounds.isEmpty else {
            return capRect(base, maxW: 720, maxH: 240, anchor: clickPoint, bounds: base)
        }
        var roi = base.intersection(windowBounds)
        if roi.isNull || roi.isEmpty {
            let clampedAnchor = CGPoint(
                x: min(max(clickPoint.x, windowBounds.minX), windowBounds.maxX),
                y: min(max(clickPoint.y, windowBounds.minY), windowBounds.maxY)
            )
            let fallback = CGRect(
                x: clampedAnchor.x - 600,
                y: clampedAnchor.y - 130,
                width: 720,
                height: 190
            )
            roi = fallback.intersection(windowBounds)
        }
        guard !roi.isNull, !roi.isEmpty else { return .null }

        if let hint = modelHintGlobal, !hint.isNull, !hint.isEmpty {
            let clippedHint = hint.intersection(windowBounds)
            if !clippedHint.isNull, !clippedHint.isEmpty,
               clippedHint.insetBy(dx: -120, dy: -80).contains(clickPoint) || clippedHint.intersects(roi) {
                let paddedHint = clippedHint.insetBy(dx: -12, dy: -12).intersection(windowBounds)
                if !paddedHint.isNull, !paddedHint.isEmpty {
                    roi = roi.union(paddedHint).intersection(windowBounds)
                }
            }
        }
        return capRect(roi, maxW: 720, maxH: 240, anchor: clickPoint, bounds: windowBounds)
    }

    private static func capRect(
        _ rect: CGRect,
        maxW: CGFloat,
        maxH: CGFloat,
        anchor: CGPoint,
        bounds: CGRect
    ) -> CGRect {
        var r = rect
        if r.width > maxW {
            var minX = min(r.minX, anchor.x - maxW * (600.0 / 720.0))
            minX = max(r.minX, min(minX, r.maxX - maxW))
            if anchor.x < minX + 16 { minX = anchor.x - 16 }
            if anchor.x > minX + maxW - 16 { minX = anchor.x - maxW + 16 }
            minX = max(bounds.minX, min(minX, bounds.maxX - maxW))
            r = CGRect(x: minX, y: r.minY, width: min(maxW, bounds.width), height: r.height)
        }
        if r.height > maxH {
            var minY = min(r.minY, anchor.y - maxH * 0.65)
            minY = max(r.minY, min(minY, r.maxY - maxH))
            if anchor.y < minY + 16 { minY = anchor.y - 16 }
            if anchor.y > minY + maxH - 16 { minY = anchor.y - maxH + 16 }
            minY = max(bounds.minY, min(minY, bounds.maxY - maxH))
            r = CGRect(x: r.minX, y: minY, width: r.width, height: min(maxH, bounds.height))
        }
        return r.intersection(bounds)
    }

    // MARK: - 2. 1D Pane Divider-Line Clamping

    /// Clamps `roiGlobal` strictly inside the clicked sub-pane by scanning outward up/down/left/right
    /// from `clickPoint` over a 1:1 native luma grid for continuous horizontal/vertical separator lines
    /// (uniform edge runs >= 40% of span with perpendicular contrast >= 7 luma).
    /// When `modelHintGlobal` overlaps the clamped sub-pane (`>= 40×20pt`), intersects cleanly as an
    /// advisory narrowing hint without ever expanding outside the divider-clamped sub-pane.
    static func clampSubPaneROI(
        around clickPoint: CGPoint,
        in image: CGImage,
        roiGlobal: CGRect,
        modelHintGlobal: CGRect? = nil
    ) -> CGRect {
        guard !roiGlobal.isNull, !roiGlobal.isEmpty,
              roiGlobal.width >= 8, roiGlobal.height >= 8,
              let frame = nativeFrame(image) else {
            return roiGlobal
        }
        return clampSubPaneROI(
            around: clickPoint,
            luma: frame.luma,
            width: frame.width,
            height: frame.height,
            roiGlobal: roiGlobal,
            modelHintGlobal: modelHintGlobal
        )
    }

    private static func clampSubPaneROI(
        around clickPoint: CGPoint,
        luma: [UInt8],
        width w: Int,
        height h: Int,
        roiGlobal: CGRect,
        modelHintGlobal: CGRect?
    ) -> CGRect {
        guard w >= 16, h >= 16, !roiGlobal.isNull, !roiGlobal.isEmpty else { return roiGlobal }
        let sx = CGFloat(w) / roiGlobal.width
        let sy = CGFloat(h) / roiGlobal.height
        guard sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return roiGlobal }

        let clickX = max(0, min(w - 1, Int(((clickPoint.x - roiGlobal.minX) * sx).rounded())))
        let clickY = max(0, min(h - 1, Int(((clickPoint.y - roiGlobal.minY) * sy).rounded())))
        let marginX = max(4, Int((4.0 * sx).rounded()))
        let marginY = max(4, Int((4.0 * sy).rounded()))
        let minWidthPx = max(12, Int((24.0 * sx).rounded()))
        let minHeightPx = max(10, Int((16.0 * sy).rounded()))
        let steps = (min(sx, sy) >= 1.5) ? [1, 2] : [1]

        var leftX = 0
        var rightX = w
        var topY = 0
        var bottomY = h

        // Pass 1: Scan left & right across full ROI height to wall off vertical sidebars (e.g. contact list).
        let minVertRunPass1 = max(
            Int(ceil(Double(h) * 0.40)),
            min(Int(ceil(Double(h) * 0.72)), Int((42.0 * sy).rounded()))
        )
        if let foundLeft = scanLeftForVerticalDivider(
            luma: luma, width: w, startX: clickX - marginX, minX: 0,
            y0: 0, y1: h, minRun: minVertRunPass1, steps: steps
        ), (rightX - foundLeft) >= minWidthPx {
            leftX = foundLeft
        }
        if let foundRight = scanRightForVerticalDivider(
            luma: luma, width: w, startX: clickX + marginX, maxX: w - 1,
            y0: 0, y1: h, minRun: minVertRunPass1, steps: steps
        ), (foundRight - leftX) >= minWidthPx {
            rightX = foundRight
        }

        // Pass 2: Scan up & down strictly across the clamped horizontal span [leftX ..< rightX]
        // so horizontal dividers that only span the right chat/input pane cover ~100% of this span.
        let spanW = rightX - leftX
        let minHorizRun = max(16, Int(ceil(Double(spanW) * 0.40)))
        if let foundTop = scanUpForHorizontalDivider(
            luma: luma, width: w, startY: clickY - marginY, minY: 0,
            x0: leftX, x1: rightX, minRun: minHorizRun, steps: steps
        ), (bottomY - foundTop) >= minHeightPx {
            topY = foundTop
        }
        if let foundBottom = scanDownForHorizontalDivider(
            luma: luma, width: w, startY: clickY + marginY, maxY: h - 1,
            x0: leftX, x1: rightX, minRun: minHorizRun, steps: steps
        ), (foundBottom - topY) >= minHeightPx {
            bottomY = foundBottom
        }

        // Pass 3: Refine left & right borders inside [topY ..< bottomY] for sub-pane box borders
        // using a high coverage requirement (>= 70%) so a text caret inside the box never triggers it.
        let spanH = bottomY - topY
        if spanH < h && spanH >= 16 {
            let minVertRunPass3 = max(
                Int(ceil(Double(spanH) * 0.70)),
                min(Int(ceil(Double(spanH) * 0.80)), Int((42.0 * sy).rounded()))
            )
            if let foundLeft = scanLeftForVerticalDivider(
                luma: luma, width: w, startX: clickX - marginX, minX: leftX,
                y0: topY, y1: bottomY, minRun: minVertRunPass3, steps: steps
            ), (rightX - foundLeft) >= minWidthPx {
                leftX = max(leftX, foundLeft)
            }
            if let foundRight = scanRightForVerticalDivider(
                luma: luma, width: w, startX: clickX + marginX, maxX: rightX - 1,
                y0: topY, y1: bottomY, minRun: minVertRunPass3, steps: steps
            ), (foundRight - leftX) >= minWidthPx {
                rightX = min(rightX, foundRight)
            }
        }

        var clamped = CGRect(
            x: roiGlobal.minX + CGFloat(leftX) / sx,
            y: roiGlobal.minY + CGFloat(topY) / sy,
            width: CGFloat(max(1, rightX - leftX)) / sx,
            height: CGFloat(max(1, bottomY - topY)) / sy
        ).intersection(roiGlobal)

        if clamped.isNull || clamped.isEmpty {
            clamped = roiGlobal
        }

        // Advisory narrowing with modelHintGlobal only when it overlaps the clamped sub-pane cleanly.
        if let hint = modelHintGlobal, !hint.isNull, !hint.isEmpty {
            let inter = clamped.intersection(hint)
            if !inter.isNull && inter.width >= 40 && inter.height >= 20 {
                clamped = inter
            }
        }
        return clamped
    }

    private static let dividerEdgeContrastThreshold = 7

    private static func scanUpForHorizontalDivider(
        luma: [UInt8],
        width w: Int,
        startY: Int,
        minY: Int,
        x0: Int,
        x1: Int,
        minRun: Int,
        steps: [Int]
    ) -> Int? {
        guard startY >= minY, x1 - x0 >= minRun else { return nil }
        for y in stride(from: startY, through: minY, by: -1) {
            for step in steps {
                let innerY = y + step
                guard innerY < luma.count / w else { continue }
                if hasHorizontalEdgeRun(luma: luma, width: w, y: y, innerY: innerY, x0: x0, x1: x1, minRun: minRun) {
                    return min(startY, y + step)
                }
            }
        }
        return nil
    }

    private static func scanDownForHorizontalDivider(
        luma: [UInt8],
        width w: Int,
        startY: Int,
        maxY: Int,
        x0: Int,
        x1: Int,
        minRun: Int,
        steps: [Int]
    ) -> Int? {
        guard startY <= maxY, x1 - x0 >= minRun else { return nil }
        for y in startY...maxY {
            for step in steps {
                let innerY = y - step
                guard innerY >= 0 else { continue }
                if hasHorizontalEdgeRun(luma: luma, width: w, y: y, innerY: innerY, x0: x0, x1: x1, minRun: minRun) {
                    return max(startY + 1, y - (step - 1))
                }
            }
        }
        return nil
    }

    private static func scanLeftForVerticalDivider(
        luma: [UInt8],
        width w: Int,
        startX: Int,
        minX: Int,
        y0: Int,
        y1: Int,
        minRun: Int,
        steps: [Int]
    ) -> Int? {
        guard startX >= minX, y1 - y0 >= minRun else { return nil }
        for x in stride(from: startX, through: minX, by: -1) {
            for step in steps {
                let innerX = x + step
                guard innerX < w else { continue }
                if hasVerticalEdgeRun(luma: luma, width: w, x: x, innerX: innerX, y0: y0, y1: y1, minRun: minRun) {
                    return min(startX, x + step)
                }
            }
        }
        return nil
    }

    private static func scanRightForVerticalDivider(
        luma: [UInt8],
        width w: Int,
        startX: Int,
        maxX: Int,
        y0: Int,
        y1: Int,
        minRun: Int,
        steps: [Int]
    ) -> Int? {
        guard startX <= maxX, y1 - y0 >= minRun else { return nil }
        for x in startX...maxX {
            for step in steps {
                let innerX = x - step
                guard innerX >= 0 else { continue }
                if hasVerticalEdgeRun(luma: luma, width: w, x: x, innerX: innerX, y0: y0, y1: y1, minRun: minRun) {
                    return max(startX + 1, x - (step - 1))
                }
            }
        }
        return nil
    }

    private static func hasHorizontalEdgeRun(
        luma: [UInt8],
        width w: Int,
        y: Int,
        innerY: Int,
        x0: Int,
        x1: Int,
        minRun: Int
    ) -> Bool {
        let rowBase = y * w
        let innerBase = innerY * w
        let thresh = dividerEdgeContrastThreshold
        var posRun = 0
        var negRun = 0
        var posGap = 0
        var negGap = 0
        var lastPosLuma: Int? = nil
        var lastNegLuma: Int? = nil
        let maxGap = 2

        for x in x0..<x1 {
            let cur = Int(luma[rowBase + x])
            let diff = cur - Int(luma[innerBase + x])

            if diff >= thresh && (lastPosLuma == nil || abs(cur - lastPosLuma!) <= 8) {
                posRun += 1
                posGap = 0
                lastPosLuma = cur
                if posRun >= minRun { return true }
            } else if posRun > 0 && posGap < maxGap {
                posGap += 1
            } else if diff >= thresh {
                posRun = 1
                posGap = 0
                lastPosLuma = cur
                if posRun >= minRun { return true }
            } else {
                posRun = 0
                posGap = 0
                lastPosLuma = nil
            }

            if diff <= -thresh && (lastNegLuma == nil || abs(cur - lastNegLuma!) <= 8) {
                negRun += 1
                negGap = 0
                lastNegLuma = cur
                if negRun >= minRun { return true }
            } else if negRun > 0 && negGap < maxGap {
                negGap += 1
            } else if diff <= -thresh {
                negRun = 1
                negGap = 0
                lastNegLuma = cur
                if negRun >= minRun { return true }
            } else {
                negRun = 0
                negGap = 0
                lastNegLuma = nil
            }
        }
        return false
    }

    private static func hasVerticalEdgeRun(
        luma: [UInt8],
        width w: Int,
        x: Int,
        innerX: Int,
        y0: Int,
        y1: Int,
        minRun: Int
    ) -> Bool {
        let thresh = dividerEdgeContrastThreshold
        var posRun = 0
        var negRun = 0
        var posGap = 0
        var negGap = 0
        var lastPosLuma: Int? = nil
        var lastNegLuma: Int? = nil
        let maxGap = 2

        for y in y0..<y1 {
            let row = y * w
            let cur = Int(luma[row + x])
            let diff = cur - Int(luma[row + innerX])

            if diff >= thresh && (lastPosLuma == nil || abs(cur - lastPosLuma!) <= 8) {
                posRun += 1
                posGap = 0
                lastPosLuma = cur
                if posRun >= minRun { return true }
            } else if posRun > 0 && posGap < maxGap {
                posGap += 1
            } else if diff >= thresh {
                posRun = 1
                posGap = 0
                lastPosLuma = cur
                if posRun >= minRun { return true }
            } else {
                posRun = 0
                posGap = 0
                lastPosLuma = nil
            }

            if diff <= -thresh && (lastNegLuma == nil || abs(cur - lastNegLuma!) <= 8) {
                negRun += 1
                negGap = 0
                lastNegLuma = cur
                if negRun >= minRun { return true }
            } else if negRun > 0 && negGap < maxGap {
                negGap += 1
            } else if diff <= -thresh {
                negRun = 1
                negGap = 0
                lastNegLuma = cur
                if negRun >= minRun { return true }
            } else {
                negRun = 0
                negGap = 0
                lastNegLuma = nil
            }
        }
        return false
    }

    // MARK: - 3. Search Strip Spatial Guard

    /// True when `point` falls inside the top search/toolbar strip (`y < minY + 68`) or
    /// the top-left sidebar search box (`x < minX + min(260, width * 0.28)` && `y < minY + 120`).
    static func isSearchStripPoint(_ point: CGPoint, in windowBounds: CGRect) -> Bool {
        guard !windowBounds.isNull, !windowBounds.isEmpty else { return false }
        if point.y < windowBounds.minY + 68 {
            return true
        }
        let leftStripWidth = min(260, windowBounds.width * 0.28)
        if point.x < windowBounds.minX + leftStripWidth && point.y < windowBounds.minY + 120 {
            return true
        }
        return false
    }

    // MARK: - 4. Visual Caret Detection (Appearance & Blink)

    /// Detects a newly appeared vertical I-beam text caret between `before` and `after`
    /// on 1:1 native Retina pixels inside the divider-clamped sub-pane.
    static func detectCaretAppearance(
        before: CGImage,
        after: CGImage,
        roiGlobal: CGRect,
        clickPoint: CGPoint,
        windowBounds: CGRect,
        backingScale: CGFloat,
        modelHintGlobal: CGRect? = nil,
        isMessagingGoal: Bool = false
    ) -> VisualCaretResult? {
        detectCaret(
            frameA: before,
            frameB: after,
            roiGlobal: roiGlobal,
            clickPoint: clickPoint,
            windowBounds: windowBounds,
            backingScale: backingScale,
            modelHintGlobal: modelHintGlobal,
            allowBlockCaret: false,
            isMessagingGoal: isMessagingGoal,
            requireAppearanceInB: true,
            kind: .appeared
        )
    }

    /// Detects a blinking text caret toggling ON/OFF between `frameA` and `frameB`
    /// on 1:1 native Retina pixels inside the divider-clamped sub-pane.
    static func detectCaretBlink(
        frameA: CGImage,
        frameB: CGImage,
        roiGlobal: CGRect,
        clickPoint: CGPoint?,
        windowBounds: CGRect,
        backingScale: CGFloat,
        modelHintGlobal: CGRect? = nil,
        allowBlockCaret: Bool = false,
        isMessagingGoal: Bool = false
    ) -> VisualCaretResult? {
        detectCaret(
            frameA: frameA,
            frameB: frameB,
            roiGlobal: roiGlobal,
            clickPoint: clickPoint,
            windowBounds: windowBounds,
            backingScale: backingScale,
            modelHintGlobal: modelHintGlobal,
            allowBlockCaret: allowBlockCaret,
            isMessagingGoal: isMessagingGoal,
            requireAppearanceInB: false,
            kind: .blinked
        )
    }

    private static func detectCaret(
        frameA: CGImage,
        frameB: CGImage,
        roiGlobal: CGRect,
        clickPoint: CGPoint?,
        windowBounds: CGRect,
        backingScale: CGFloat,
        modelHintGlobal: CGRect?,
        allowBlockCaret: Bool,
        isMessagingGoal: Bool,
        requireAppearanceInB: Bool,
        kind: VisualCaretResult.Kind
    ) -> VisualCaretResult? {
        guard frameA.width == frameB.width,
              frameA.height == frameB.height,
              frameA.width >= 16,
              frameA.height >= 16,
              !roiGlobal.isNull, !roiGlobal.isEmpty,
              roiGlobal.width >= 8, roiGlobal.height >= 8 else {
            return nil
        }
        guard let nfA = nativeFrame(frameA),
              let nfB = nativeFrame(frameB),
              nfA.width == nfB.width,
              nfA.height == nfB.height else {
            return nil
        }
        return detectCaret(
            nfA: nfA,
            nfB: nfB,
            roiGlobal: roiGlobal,
            clickPoint: clickPoint,
            windowBounds: windowBounds,
            backingScale: backingScale,
            modelHintGlobal: modelHintGlobal,
            allowBlockCaret: allowBlockCaret,
            isMessagingGoal: isMessagingGoal,
            requireAppearanceInB: requireAppearanceInB,
            kind: kind
        )
    }

    private static func detectCaret(
        nfA: NativeFrame,
        nfB: NativeFrame,
        roiGlobal: CGRect,
        clickPoint: CGPoint?,
        windowBounds: CGRect,
        backingScale: CGFloat,
        modelHintGlobal: CGRect?,
        allowBlockCaret: Bool,
        isMessagingGoal: Bool,
        requireAppearanceInB: Bool,
        kind: VisualCaretResult.Kind
    ) -> VisualCaretResult? {
        let w = nfA.width
        let h = nfA.height
        let sx = CGFloat(w) / roiGlobal.width
        let sy = CGFloat(h) / roiGlobal.height
        guard sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return nil }
        let scale = max(1.0, backingScale.isFinite ? backingScale : min(sx, sy))

        let clampedBand: CGRect
        if let click = clickPoint {
            clampedBand = clampSubPaneROI(
                around: click,
                luma: nfA.luma,
                width: w,
                height: h,
                roiGlobal: roiGlobal,
                modelHintGlobal: modelHintGlobal
            )
        } else if let hint = modelHintGlobal, !hint.isNull, !hint.isEmpty {
            let inter = roiGlobal.intersection(hint)
            clampedBand = (!inter.isNull && inter.width >= 24 && inter.height >= 16) ? inter : roiGlobal
        } else {
            clampedBand = roiGlobal
        }

        let bx0 = max(0, min(w, Int(((clampedBand.minX - roiGlobal.minX) * sx).rounded(.down))))
        let by0 = max(0, min(h, Int(((clampedBand.minY - roiGlobal.minY) * sy).rounded(.down))))
        let bx1 = max(bx0, min(w, Int(((clampedBand.maxX - roiGlobal.minX) * sx).rounded(.up))))
        let by1 = max(by0, min(h, Int(((clampedBand.maxY - roiGlobal.minY) * sy).rounded(.up))))
        let bandW = bx1 - bx0
        let bandH = by1 - by0
        guard bandW >= 8, bandH >= 8 else { return nil }

        // Guard 1a: Dual luma + maxRGB delta >= 24 (catches dark/light AND iso-luminant colored carets
        // such as WeChat #07C160 green or macOS #007AFF blue on gray/white backgrounds).
        let diffThreshold = 24
        let maxChangedCap = max(512, Int(ceil(800.0 * scale * scale)))
        var mask = [Int8](repeating: 0, count: bandW * bandH)
        var changedCount = 0

        for y in by0..<by1 {
            let row = y * w
            let mRow = (y - by0) * bandW
            for x in bx0..<bx1 {
                let (mag, sign) = pixelDeltaAndSign(frameA: nfA, frameB: nfB, pixelIndex: row + x)
                if mag >= diffThreshold {
                    mask[mRow + (x - bx0)] = sign
                    changedCount += 1
                    if changedCount > maxChangedCap { return nil }
                }
            }
        }
        guard changedCount > 0 else { return nil }

        // Connected components (8-connectivity) inside clampedEditorBand: enforce a single isolated changed stroke.
        guard let components = connectedComponents(
            mask: mask, bandW: bandW, bandH: bandH, originX: bx0, originY: by0, maxComponents: 4
        ), !components.isEmpty else {
            return nil
        }

        let secondaryClusterMinPx = max(2, Int(ceil(scale)))
        let maxSecondaryTotalPx = max(3, Int(ceil(1.5 * scale * scale)))
        guard let primary = components.max(by: { $0.pixelCount < $1.pixelCount }) else { return nil }
        var secondaryTotal = 0
        for comp in components where !(comp.minX == primary.minX && comp.minY == primary.minY && comp.maxX == primary.maxX && comp.maxY == primary.maxY) {
            if comp.pixelCount >= secondaryClusterMinPx { return nil }
            secondaryTotal += comp.pixelCount
            if secondaryTotal > maxSecondaryTotalPx { return nil }
        }

        // Guard 1b: Uniform perceptual polarity (>= 0.85 same sign) — kills digit flips, spinners, emoji animations.
        let sameSignRatio = Double(max(primary.posCount, primary.negCount)) / Double(max(1, primary.pixelCount))
        guard sameSignRatio >= 0.85 else { return nil }

        // Guard 2: Strict 1:1 physical geometry (1–3pt × 8–38pt vertical bar, or block caret when allowed).
        let cw = primary.width
        let ch = primary.height
        let minHeight = max(1, Int(8.0 * scale))
        let maxHeight = max(minHeight, Int(38.0 * scale))
        guard ch >= minHeight && ch <= maxHeight else { return nil }

        let fillRatio = Double(primary.pixelCount) / Double(max(1, primary.area))
        let maxIBeamWidth = max(6, Int(ceil(3.0 * scale)))
        let isIBeam = cw >= 1 && cw <= maxIBeamWidth &&
            (Double(ch) / Double(cw) >= 2.5) &&
            fillRatio >= 0.78

        let isBlock: Bool
        if allowBlockCaret {
            let minBlockW = max(5, Int((5.0 * scale).rounded(.down)))
            let maxBlockW = max(minBlockW, Int((14.0 * scale).rounded(.up)))
            isBlock = cw >= minBlockW && cw <= maxBlockW && fillRatio >= 0.70
        } else {
            isBlock = false
        }
        guard isIBeam || isBlock else { return nil }

        // Guard 3: Right-edge scrollbar exclusion (reject within 18pt of clampedEditorBand.maxX).
        let candMaxXGlobal = roiGlobal.minX + CGFloat(primary.maxX + 1) / sx
        let candMidXGlobal = roiGlobal.minX + (CGFloat(primary.minX) + CGFloat(cw) * 0.5) / sx
        let candMidYGlobal = roiGlobal.minY + (CGFloat(primary.minY) + CGFloat(ch) * 0.5) / sy
        guard clampedBand.maxX - candMaxXGlobal >= 18.0 && clampedBand.maxX - candMidXGlobal >= 18.0 else {
            return nil
        }

        // Guard 4: RGB-aware ON/OFF contrast & background paper well verification.
        // Uses quiet neighbor strips OR dominant paper color in ±14pt static halo so a crisp
        // 1–3pt × 10–36pt caret appearing between existing characters (e.g. "我喜|欢你") is accepted
        // while focus-loss disappearance and noisy photo/video edges are still rejected.
        let strokeRect = PixelRect(x0: primary.minX, y0: primary.minY, x1: primary.maxX + 1, y1: primary.maxY + 1)
        let searchBounds = PixelRect(x0: bx0, y0: by0, x1: bx1, y1: by1)
        guard let strokeStatsA = rgbMeanAndStd(rgba: nfA.rgba, width: w, rects: [strokeRect]),
              let strokeStatsB = rgbMeanAndStd(rgba: nfB.rgba, width: w, rects: [strokeRect]),
              let bgA = estimateLocalBackgroundRGB(
                  frame: nfA, target: strokeRect, searchBounds: searchBounds, sx: sx, sy: sy
              ),
              let bgB = estimateLocalBackgroundRGB(
                  frame: nfB, target: strokeRect, searchBounds: searchBounds, sx: sx, sy: sy
              ) else {
            return nil
        }

        let contrastA = rgbMaxDist(strokeStatsA.mean, bgA.mean)
        let contrastB = rgbMaxDist(strokeStatsB.mean, bgB.mean)

        if requireAppearanceInB {
            // In appearance detection, `before` MUST be OFF and `after` MUST be ON (reject focus-loss disappearance).
            guard contrastB > contrastA + 12.0, contrastA <= 20.0 else { return nil }
        } else {
            guard max(contrastA, contrastB) >= 20.0,
                  abs(contrastA - contrastB) >= 12.0,
                  min(contrastA, contrastB) <= 20.0 else { return nil }
        }

        let offFrame = (contrastA <= contrastB) ? nfA : nfB
        let offBg = (contrastA <= contrastB) ? bgA : bgB
        let offStrokeStd = (contrastA <= contrastB) ? strokeStatsA.maxStd : strokeStatsB.maxStd
        guard offBg.coverage >= 0.40 else { return nil }
        if offStrokeStd > 5.5 {
            let matchRatio = fractionMatchingRGB(
                rgba: offFrame.rgba, width: w, rect: strokeRect, ref: offBg.mean, tolerance: 14.0
            )
            guard matchRatio >= 0.72 else { return nil }
        }

        // Guard 5: Low-threshold neighbor row-highlight veto (RGB-aware mean shift <= 2.5 across
        // [r.maxX + 4pt .. r.maxX + 64pt, r.minY .. r.maxY], killing 2x20pt selected-row accent pills).
        let rightStart = min(bx1, primary.maxX + 1 + Int((4.0 * sx).rounded()))
        let rightEnd = min(bx1, primary.maxX + 1 + Int((64.0 * sx).rounded()))
        if rightEnd - rightStart >= max(4, Int((4.0 * sx).rounded())) {
            let meanShift = meanMaxRGBShift(
                frameA: nfA, frameB: nfB,
                rect: PixelRect(x0: rightStart, y0: primary.minY, x1: rightEnd, y1: primary.maxY + 1)
            )
            guard meanShift <= 2.5 else { return nil }
        } else {
            let leftEnd = max(bx0, primary.minX - Int((4.0 * sx).rounded()))
            let leftStart = max(bx0, primary.minX - Int((64.0 * sx).rounded()))
            if leftEnd - leftStart >= max(4, Int((4.0 * sx).rounded())) {
                let meanShift = meanMaxRGBShift(
                    frameA: nfA, frameB: nfB,
                    rect: PixelRect(x0: leftStart, y0: primary.minY, x1: leftEnd, y1: primary.maxY + 1)
                )
                guard meanShift <= 2.5 else { return nil }
            }
        }

        // Spatial binding: reject search-strip carets during messaging goals.
        let pointGlobal = CGPoint(x: candMidXGlobal, y: candMidYGlobal)
        if isMessagingGoal && isSearchStripPoint(pointGlobal, in: windowBounds) {
            return nil
        }
        return VisualCaretResult(
            pointGlobal: pointGlobal,
            clampedEditorBand: clampedBand,
            kind: kind
        )
    }

    // MARK: - 5. Local Edit-State Change Detection

    /// Detects genuine localized edit-state activation strictly inside `clampedEditorBand`:
    /// requires EITHER a monotonic placeholder fade OR a hollow focus border/ring activation,
    /// while vetoing caret disappearance (focus loss), sidebar selection accent pills,
    /// compact solid icon hover blobs, mixed-polarity digit/clock ticks, right-edge scrollbars,
    /// messaging search strips, and wide window transitions.
    static func detectLocalEditStateChange(
        before: CGImage,
        after: CGImage,
        roiGlobal: CGRect,
        clickPoint: CGPoint,
        windowBounds: CGRect,
        backingScale: CGFloat,
        modelHintGlobal: CGRect? = nil,
        wholeWindowChange: Double,
        isMessagingGoal: Bool = false
    ) -> LocalEditStateResult? {
        guard wholeWindowChange.isFinite, wholeWindowChange < 0.015 else { return nil }
        if isMessagingGoal && isSearchStripPoint(clickPoint, in: windowBounds) {
            return nil
        }
        guard before.width == after.width,
              before.height == after.height,
              before.width >= 16, before.height >= 16,
              !roiGlobal.isNull, !roiGlobal.isEmpty,
              roiGlobal.width >= 8, roiGlobal.height >= 8 else {
            return nil
        }
        guard let nfA = nativeFrame(before),
              let nfB = nativeFrame(after),
              nfA.width == nfB.width,
              nfA.height == nfB.height else {
            return nil
        }

        let w = nfA.width
        let h = nfA.height
        let sx = CGFloat(w) / roiGlobal.width
        let sy = CGFloat(h) / roiGlobal.height
        guard sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return nil }
        let scale = max(1.0, backingScale.isFinite ? backingScale : min(sx, sy))

        // Veto 1 (direct reverse caret check): Caret disappearance (focus LOSS) is NEVER focus gain!
        if detectCaret(
            nfA: nfB,
            nfB: nfA,
            roiGlobal: roiGlobal,
            clickPoint: clickPoint,
            windowBounds: windowBounds,
            backingScale: backingScale,
            modelHintGlobal: modelHintGlobal,
            allowBlockCaret: true,
            isMessagingGoal: false,
            requireAppearanceInB: true,
            kind: .appeared
        ) != nil {
            return nil
        }

        let clampedBand = clampSubPaneROI(
            around: clickPoint,
            luma: nfA.luma,
            width: w,
            height: h,
            roiGlobal: roiGlobal,
            modelHintGlobal: modelHintGlobal
        )
        let bx0 = max(0, min(w, Int(((clampedBand.minX - roiGlobal.minX) * sx).rounded(.down))))
        let by0 = max(0, min(h, Int(((clampedBand.minY - roiGlobal.minY) * sy).rounded(.down))))
        let bx1 = max(bx0, min(w, Int(((clampedBand.maxX - roiGlobal.minX) * sx).rounded(.up))))
        let by1 = max(by0, min(h, Int(((clampedBand.maxY - roiGlobal.minY) * sy).rounded(.up))))
        let scrollbarInsetPx = clampedBand.width > 40 ? Int((18.0 * sx).rounded()) : 0
        let effBx1 = max(bx0 + 4, bx1 - scrollbarInsetPx)
        let effW = effBx1 - bx0
        let effH = by1 - by0
        guard effW >= 8, effH >= 8 else { return nil }

        let totalPixels = effW * effH
        guard totalPixels >= 64 else { return nil }

        var mask = [Int8](repeating: 0, count: totalPixels)
        var changedPixels = 0
        var posPixels = 0
        var negPixels = 0
        var allMinX = Int.max
        var allMaxX = Int.min
        var allMinY = Int.max
        var allMaxY = Int.min

        for y in by0..<by1 {
            let row = y * w
            let mRow = (y - by0) * effW
            for x in bx0..<effBx1 {
                let (mag, sign) = pixelDeltaAndSign(frameA: nfA, frameB: nfB, pixelIndex: row + x)
                if mag >= 18 {
                    mask[mRow + (x - bx0)] = sign
                    changedPixels += 1
                    if sign > 0 { posPixels += 1 } else { negPixels += 1 }
                    if x < allMinX { allMinX = x }
                    if x > allMaxX { allMaxX = x }
                    if y < allMinY { allMinY = y }
                    if y > allMaxY { allMaxY = y }
                }
            }
        }
        let minChangedPixels = max(6, Int((4.0 * scale * scale).rounded()))
        guard changedPixels >= minChangedPixels, allMinX <= allMaxX, allMinY <= allMaxY else {
            return nil
        }

        let ratio = Double(changedPixels) / Double(totalPixels)
        guard ratio > 0.00012 && ratio < 0.35 else { return nil }

        let bboxPxW = allMaxX - allMinX + 1
        let bboxPxH = allMaxY - allMinY + 1
        let bboxW = CGFloat(bboxPxW) / sx
        let bboxH = CGFloat(bboxPxH) / sy
        let sameSignRatio = Double(max(posPixels, negPixels)) / Double(changedPixels)
        let searchBounds = PixelRect(x0: bx0, y0: by0, x1: effBx1, y1: by1)

        // Veto 1b & Veto 2: Component-level caret disappearance veto + sidebar selection accent pill veto.
        if bboxW <= 6.5 && bboxH >= 8.0 && bboxH <= 38.0 {
            // Standalone narrow vertical bar (vanishing/appearing caret or sidebar selection accent pill).
            return nil
        }
        if let components = connectedComponents(
            mask: mask, bandW: effW, bandH: effH, originX: bx0, originY: by0, maxComponents: 12
        ) {
            for comp in components {
                let cwPt = CGFloat(comp.width) / sx
                let chPt = CGFloat(comp.height) / sy
                let compFill = Double(comp.pixelCount) / Double(max(1, comp.area))
                let compSameSign = Double(max(comp.posCount, comp.negCount)) / Double(max(1, comp.pixelCount))
                // Caret disappearance component (crisp vertical bar with higher contrast in `before` than `after`)
                if cwPt <= 4.5 && chPt >= 8.0 && chPt <= 38.0 &&
                    (chPt / max(0.5, cwPt) >= 2.2) && compFill >= 0.65 && compSameSign >= 0.85 {
                    let cRect = PixelRect(x0: comp.minX, y0: comp.minY, x1: comp.maxX + 1, y1: comp.maxY + 1)
                    if let sA = rgbMeanAndStd(rgba: nfA.rgba, width: w, rects: [cRect]),
                       let sB = rgbMeanAndStd(rgba: nfB.rgba, width: w, rects: [cRect]),
                       let bg = estimateLocalBackgroundRGB(frame: nfA, target: cRect, searchBounds: searchBounds, sx: sx, sy: sy) {
                        let cA = rgbMaxDist(sA.mean, bg.mean)
                        let cB = rgbMaxDist(sB.mean, bg.mean)
                        if cA > cB + 12.0 {
                            return nil
                        }
                    }
                }
                // Sidebar selection accent pill (width <= 6pt, height 8..32pt) with subtle row background tint
                if cwPt <= 6.5 && chPt >= 8.0 && chPt <= 32.5 &&
                    (chPt / max(0.5, cwPt) >= 1.6) && compFill >= 0.55 {
                    let rStart = min(effBx1, comp.maxX + 1 + Int((4.0 * sx).rounded()))
                    let rEnd = min(effBx1, comp.maxX + 1 + Int((64.0 * sx).rounded()))
                    let lEnd = max(bx0, comp.minX - Int((4.0 * sx).rounded()))
                    let lStart = max(bx0, comp.minX - Int((64.0 * sx).rounded()))
                    let rShift = (rEnd - rStart >= 4)
                        ? meanMaxRGBShift(frameA: nfA, frameB: nfB, rect: PixelRect(x0: rStart, y0: comp.minY, x1: rEnd, y1: comp.maxY + 1))
                        : 0
                    let lShift = (lEnd - lStart >= 4)
                        ? meanMaxRGBShift(frameA: nfA, frameB: nfB, rect: PixelRect(x0: lStart, y0: comp.minY, x1: lEnd, y1: comp.maxY + 1))
                        : 0
                    if max(rShift, lShift) > 2.5 || components.count <= 2 {
                        return nil
                    }
                }
            }
        }

        // Veto 3: Compact solid icon hover blobs (square-ish <= 28x28pt).
        if bboxW <= 28.5 && bboxH <= 28.5 {
            let aspect = max(bboxW, bboxH) / max(1.0, min(bboxW, bboxH))
            if aspect < 2.0 {
                return nil
            }
        }

        // Veto 4: Mixed-polarity digit / clock ticks inside a small bounding box.
        if bboxW <= 60.0 && bboxH <= 40.0 && sameSignRatio < 0.78 {
            return nil
        }

        let bboxRect = PixelRect(x0: allMinX, y0: allMinY, x1: allMaxX + 1, y1: allMaxY + 1)

        // Structural Evidence 1: Placeholder fade (horizontal text-like run fading monotonically toward local bg).
        let isPlaceholderFade: Bool = {
            guard bboxW >= 24.0,
                  bboxH >= 5.0, bboxH <= 28.0,
                  (bboxW / bboxH) >= 2.0,
                  sameSignRatio >= 0.85 else {
                return false
            }
            // Reject deselected sidebar row with a high-contrast left/right accent pill (<= 6pt edge much stronger than body).
            if bboxW >= 36.0 && bboxH >= 8.0 {
                let edgePx = max(2, min(Int((6.0 * sx).rounded()), bboxPxW / 4))
                let leftEdge = PixelRect(x0: allMinX, y0: allMinY, x1: allMinX + edgePx, y1: allMaxY + 1)
                let rightEdge = PixelRect(x0: allMaxX + 1 - edgePx, y0: allMinY, x1: allMaxX + 1, y1: allMaxY + 1)
                let midSpan = PixelRect(x0: allMinX + edgePx, y0: allMinY, x1: allMaxX + 1 - edgePx, y1: allMaxY + 1)
                if !midSpan.isEmpty {
                    let midShift = meanMaxRGBShift(frameA: nfA, frameB: nfB, rect: midSpan)
                    let leftShift = meanMaxRGBShift(frameA: nfA, frameB: nfB, rect: leftEdge)
                    let rightShift = meanMaxRGBShift(frameA: nfA, frameB: nfB, rect: rightEdge)
                    if midShift > 0.5 && max(leftShift, rightShift) >= max(45.0, midShift * 2.2) {
                        return false
                    }
                }
            }
            guard let bg = estimateLocalBackgroundRGB(
                frame: nfB, target: bboxRect, searchBounds: searchBounds, sx: sx, sy: sy
            ), bg.coverage >= 0.35 else {
                return false
            }
            var distASum = 0.0
            var distBSum = 0.0
            var closerCount = 0
            var count = 0
            for y in allMinY...allMaxY {
                let row = y * w
                let mRow = (y - by0) * effW
                for x in allMinX...allMaxX {
                    guard mask[mRow + (x - bx0)] != 0 else { continue }
                    let base = (row + x) * 4
                    let dA = rgbMaxDist(
                        RGBMean(r: Double(nfA.rgba[base]), g: Double(nfA.rgba[base + 1]), b: Double(nfA.rgba[base + 2])),
                        bg.mean
                    )
                    let dB = rgbMaxDist(
                        RGBMean(r: Double(nfB.rgba[base]), g: Double(nfB.rgba[base + 1]), b: Double(nfB.rgba[base + 2])),
                        bg.mean
                    )
                    distASum += dA
                    distBSum += dB
                    if dB + 8.0 < dA {
                        closerCount += 1
                    }
                    count += 1
                }
            }
            guard count >= minChangedPixels else { return false }
            let meanDistA = distASum / Double(count)
            let meanDistB = distBSum / Double(count)
            let closerRatio = Double(closerCount) / Double(count)
            return meanDistA > meanDistB + 12.0 && closerRatio >= 0.85
        }()

        // Structural Evidence 2: Hollow focus border / ring (perimeter concentrated on >= 2 edges,
        // spanning >= 60×20pt, very low interior changed pixel density < 0.08, and focus-gain contrast).
        let isHollowFocusRing: Bool = {
            guard bboxW >= 60.0, bboxH >= 20.0 else { return false }
            let borderBandX = min(max(2, Int(ceil(4.5 * sx))), max(1, bboxPxW / 4))
            let borderBandY = min(max(2, Int(ceil(4.5 * sy))), max(1, bboxPxH / 4))
            let inX0 = allMinX + borderBandX
            let inX1 = allMaxX + 1 - borderBandX
            let inY0 = allMinY + borderBandY
            let inY1 = allMaxY + 1 - borderBandY
            guard inX1 > inX0, inY1 > inY0 else { return false }

            let interiorArea = (inX1 - inX0) * (inY1 - inY0)
            var interiorChanged = 0
            var perimChanged = 0
            var perimPos = 0
            var perimNeg = 0
            var topCols = [UInt8](repeating: 0, count: bboxPxW)
            var bottomCols = [UInt8](repeating: 0, count: bboxPxW)
            var leftRows = [UInt8](repeating: 0, count: bboxPxH)
            var rightRows = [UInt8](repeating: 0, count: bboxPxH)

            for y in allMinY...allMaxY {
                let mRow = (y - by0) * effW
                let isTop = y < allMinY + borderBandY
                let isBottom = y >= allMaxY + 1 - borderBandY
                let ry = y - allMinY
                for x in allMinX...allMaxX {
                    let sign = mask[mRow + (x - bx0)]
                    guard sign != 0 else { continue }
                    let isLeft = x < allMinX + borderBandX
                    let isRight = x >= allMaxX + 1 - borderBandX
                    if isTop || isBottom || isLeft || isRight {
                        perimChanged += 1
                        if sign > 0 { perimPos += 1 } else { perimNeg += 1 }
                        let rx = x - allMinX
                        if isTop { topCols[rx] = 1 }
                        if isBottom { bottomCols[rx] = 1 }
                        if isLeft { leftRows[ry] = 1 }
                        if isRight { rightRows[ry] = 1 }
                    } else {
                        interiorChanged += 1
                    }
                }
            }

            guard perimChanged >= minChangedPixels else { return false }
            let interiorDensity = Double(interiorChanged) / Double(max(1, interiorArea))
            guard interiorDensity < 0.08 else { return false }
            let perimShare = Double(perimChanged) / Double(changedPixels)
            guard perimShare >= 0.72 else { return false }
            let perimSameSign = Double(max(perimPos, perimNeg)) / Double(perimChanged)
            guard perimSameSign >= 0.78 else { return false }

            let topCov = Double(topCols.reduce(0) { $0 + Int($1) }) / Double(bboxPxW)
            let bottomCov = Double(bottomCols.reduce(0) { $0 + Int($1) }) / Double(bboxPxW)
            let leftCov = Double(leftRows.reduce(0) { $0 + Int($1) }) / Double(bboxPxH)
            let rightCov = Double(rightRows.reduce(0) { $0 + Int($1) }) / Double(bboxPxH)
            var activeEdges = 0
            if topCov >= 0.50 { activeEdges += 1 }
            if bottomCov >= 0.50 { activeEdges += 1 }
            if leftCov >= 0.50 { activeEdges += 1 }
            if rightCov >= 0.50 { activeEdges += 1 }
            guard activeEdges >= 2 else { return false }

            // Verify focus-ring activation (higher contrast against interior/local bg in `after` than `before`,
            // rejecting focus-ring deactivation on focus loss).
            let interiorRect = PixelRect(x0: inX0, y0: inY0, x1: inX1, y1: inY1)
            let bgMean: RGBMean
            if let interBg = rgbMeanAndStd(rgba: nfA.rgba, width: w, rects: [interiorRect]) {
                bgMean = interBg.mean
            } else if let est = estimateLocalBackgroundRGB(
                frame: nfA, target: bboxRect, searchBounds: searchBounds, sx: sx, sy: sy
            ) {
                bgMean = est.mean
            } else {
                return false
            }
            var perimDistASum = 0.0
            var perimDistBSum = 0.0
            for y in allMinY...allMaxY {
                let row = y * w
                let mRow = (y - by0) * effW
                let isTop = y < allMinY + borderBandY
                let isBottom = y >= allMaxY + 1 - borderBandY
                for x in allMinX...allMaxX {
                    guard mask[mRow + (x - bx0)] != 0 else { continue }
                    let isLeft = x < allMinX + borderBandX
                    let isRight = x >= allMaxX + 1 - borderBandX
                    guard isTop || isBottom || isLeft || isRight else { continue }
                    let base = (row + x) * 4
                    perimDistASum += rgbMaxDist(
                        RGBMean(r: Double(nfA.rgba[base]), g: Double(nfA.rgba[base + 1]), b: Double(nfA.rgba[base + 2])),
                        bgMean
                    )
                    perimDistBSum += rgbMaxDist(
                        RGBMean(r: Double(nfB.rgba[base]), g: Double(nfB.rgba[base + 1]), b: Double(nfB.rgba[base + 2])),
                        bgMean
                    )
                }
            }
            let meanPerimA = perimDistASum / Double(perimChanged)
            let meanPerimB = perimDistBSum / Double(perimChanged)
            return meanPerimB > meanPerimA + 8.0
        }()

        guard isPlaceholderFade || isHollowFocusRing else { return nil }
        return LocalEditStateResult(clampedEditorBand: clampedBand, changedRatio: ratio)
    }

    // MARK: - 6. Header Visual Fingerprint & Legacy Patch Digest

    /// Sampling rectangle for the chat/title header region:
    /// - Wide split-pane windows (`width >= 520pt`): strictly the right/chat header
    ///   (`x: [0.30..0.92]`, `y: [+4 .. +min(56, height*0.12)]`), completely excluding left-sidebar badges.
    /// - Narrow single-pane windows (`width < 520pt`): `x: [0.14..0.90]`, `y: [+4 .. +min(56, height*0.12)]`.
    static func headerSampleRect(in windowBounds: CGRect) -> CGRect {
        guard !windowBounds.isNull, !windowBounds.isEmpty,
              windowBounds.width >= 16, windowBounds.height >= 16 else {
            return .null
        }
        let xStart: CGFloat
        let xEnd: CGFloat
        if windowBounds.width >= 520 {
            xStart = windowBounds.minX + windowBounds.width * 0.30
            xEnd = windowBounds.minX + windowBounds.width * 0.92
        } else {
            xStart = windowBounds.minX + windowBounds.width * 0.14
            xEnd = windowBounds.minX + windowBounds.width * 0.90
        }
        let yStart = windowBounds.minY + 4
        let rawYEnd = windowBounds.minY + min(56, windowBounds.height * 0.12)
        let yEnd = min(windowBounds.maxY, max(yStart + min(8, max(0, windowBounds.maxY - yStart)), rawYEnd))
        guard xEnd > xStart + 4, yEnd > yStart + 2 else { return .null }
        return CGRect(x: xStart, y: yStart, width: xEnd - xStart, height: yEnd - yStart)
    }

    /// Computes a tolerant quantized 32×12 `HeaderVisualFingerprint` over the chat/title header region.
    /// Pass `frameBounds` when `picture` covers a full desktop display larger than `windowBounds`;
    /// omit `frameBounds` when `picture` directly represents `windowBounds`.
    static func headerFingerprint(
        in picture: Picture,
        windowBounds: CGRect,
        frameBounds: CGRect? = nil
    ) -> HeaderVisualFingerprint? {
        let image = picture.image
        let sampleRect = headerSampleRect(in: windowBounds)
        guard !sampleRect.isNull, !sampleRect.isEmpty,
              image.width >= 8, image.height >= 8 else {
            return nil
        }
        let refBounds = frameBounds ?? windowBounds
        guard !refBounds.isNull, !refBounds.isEmpty,
              refBounds.width > 0, refBounds.height > 0 else {
            return nil
        }
        let clipped = sampleRect.intersection(refBounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 4, clipped.height >= 4 else {
            return nil
        }
        let sx = CGFloat(image.width) / refBounds.width
        let sy = CGFloat(image.height) / refBounds.height
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let cropRect = CGRect(
            x: (clipped.minX - refBounds.minX) * sx,
            y: (clipped.minY - refBounds.minY) * sy,
            width: clipped.width * sx,
            height: clipped.height * sy
        ).integral.intersection(imageBounds)
        guard !cropRect.isNull, cropRect.width >= 4, cropRect.height >= 4,
              let cropped = image.cropping(to: cropRect),
              let rawGrid = lumaGrid(cropped, targetWidth: 32, targetHeight: 12, interpolation: .medium) else {
            return nil
        }
        let quantized = rawGrid.map { $0 & 0xFC }
        return HeaderVisualFingerprint(
            width: 32,
            height: 12,
            luma: quantized,
            sampleRect: clipped
        )
    }

    /// Convenience wrapper computing `HeaderVisualFingerprint` for an `Observation` (handles desktop bounds automatically).
    static func headerFingerprint(for frame: Observation) -> HeaderVisualFingerprint? {
        let win = frame.effectiveWindowBounds.intersection(frame.bounds)
        guard !win.isNull, !win.isEmpty else { return nil }
        return headerFingerprint(in: frame.picture, windowBounds: win, frameBounds: frame.bounds)
    }

    /// Legacy exact 64-bit FNV-1a perceptual digest over a downsampled 32×12 luma grid.
    /// Kept for compatibility with callers not yet migrated to `HeaderVisualFingerprint`.
    static func patchDigest(
        of image: CGImage,
        regionGlobal: CGRect,
        frameBounds: CGRect
    ) -> UInt64? {
        guard !regionGlobal.isNull, !regionGlobal.isEmpty,
              !frameBounds.isNull, !frameBounds.isEmpty,
              frameBounds.width > 0, frameBounds.height > 0,
              image.width >= 8, image.height >= 8 else {
            return nil
        }
        let clipped = regionGlobal.intersection(frameBounds)
        guard !clipped.isNull, !clipped.isEmpty, clipped.width >= 4, clipped.height >= 4 else {
            return nil
        }

        let sx = CGFloat(image.width) / frameBounds.width
        let sy = CGFloat(image.height) / frameBounds.height
        let imageBounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let cropRect = CGRect(
            x: (clipped.minX - frameBounds.minX) * sx,
            y: (clipped.minY - frameBounds.minY) * sy,
            width: clipped.width * sx,
            height: clipped.height * sy
        ).integral.intersection(imageBounds)
        guard !cropRect.isNull, cropRect.width >= 4, cropRect.height >= 4,
              let cropped = image.cropping(to: cropRect),
              let grid = lumaGrid(cropped, targetWidth: 32, targetHeight: 12, interpolation: .medium) else {
            return nil
        }

        var hash: UInt64 = 14695981039346656037
        let prime: UInt64 = 1099511628211
        for px in grid {
            hash ^= UInt64(px >> 3)
            hash &*= prime
        }
        return hash
    }

    // MARK: - Native Pixel Helpers

    @inline(__always)
    private static func pixelDeltaAndSign(
        frameA: NativeFrame,
        frameB: NativeFrame,
        pixelIndex idx: Int
    ) -> (mag: Int, sign: Int8) {
        let dLuma = Int(frameB.luma[idx]) - Int(frameA.luma[idx])
        let base = idx * 4
        let dr = Int(frameB.rgba[base]) - Int(frameA.rgba[base])
        let dg = Int(frameB.rgba[base + 1]) - Int(frameA.rgba[base + 1])
        let db = Int(frameB.rgba[base + 2]) - Int(frameA.rgba[base + 2])
        let absR = abs(dr)
        let absG = abs(dg)
        let absB = abs(db)
        let maxRGB = max(absR, max(absG, absB))
        let absLuma = abs(dLuma)
        let mag = max(absLuma, maxRGB)
        let sign: Int8
        // Scale-invariant polarity selection: uses luma sign when luma shift dominates (>= 50% of maxRGB),
        // and dominant RGB channel sign for iso-luminant colored strokes (consistent across anti-aliased edges).
        if absLuma * 2 >= maxRGB {
            sign = dLuma >= 0 ? 1 : -1
        } else {
            let dominant: Int
            if absG >= absR && absG >= absB {
                dominant = dg
            } else if absR >= absB {
                dominant = dr
            } else {
                dominant = db
            }
            sign = dominant >= 0 ? 1 : -1
        }
        return (mag, sign)
    }

    private static func connectedComponents(
        mask: [Int8],
        bandW: Int,
        bandH: Int,
        originX: Int,
        originY: Int,
        maxComponents: Int
    ) -> [Component]? {
        var visited = [UInt8](repeating: 0, count: bandW * bandH)
        var queue = [Int]()
        queue.reserveCapacity(256)
        var components = [Component]()

        for ly in 0..<bandH {
            for lx in 0..<bandW {
                let startIdx = ly * bandW + lx
                guard mask[startIdx] != 0, visited[startIdx] == 0 else { continue }
                visited[startIdx] = 1
                queue.removeAll(keepingCapacity: true)
                queue.append(startIdx)
                var head = 0
                var cMinX = lx
                var cMaxX = lx
                var cMinY = ly
                var cMaxY = ly
                var posCount = 0
                var negCount = 0

                while head < queue.count {
                    let cur = queue[head]
                    head += 1
                    let cy = cur / bandW
                    let cx = cur - cy * bandW
                    if mask[cur] > 0 { posCount += 1 } else { negCount += 1 }
                    if cx < cMinX { cMinX = cx }
                    if cx > cMaxX { cMaxX = cx }
                    if cy < cMinY { cMinY = cy }
                    if cy > cMaxY { cMaxY = cy }

                    let ny0 = max(0, cy - 1)
                    let ny1 = min(bandH - 1, cy + 1)
                    let nx0 = max(0, cx - 1)
                    let nx1 = min(bandW - 1, cx + 1)
                    for ny in ny0...ny1 {
                        let nRow = ny * bandW
                        for nx in nx0...nx1 {
                            let nIdx = nRow + nx
                            if mask[nIdx] != 0 && visited[nIdx] == 0 {
                                visited[nIdx] = 1
                                queue.append(nIdx)
                            }
                        }
                    }
                }
                components.append(Component(
                    minX: originX + cMinX,
                    minY: originY + cMinY,
                    maxX: originX + cMaxX,
                    maxY: originY + cMaxY,
                    pixelCount: posCount + negCount,
                    posCount: posCount,
                    negCount: negCount
                ))
                if components.count > maxComponents { return nil }
            }
        }
        return components
    }

    private static func nativeFrame(_ image: CGImage) -> NativeFrame? {
        let w = image.width
        let h = image.height
        guard w >= 1, h >= 1, w <= 8192, h <= 4096 else { return nil }
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        let count = w * h
        var luma = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let base = i * 4
            let r = Int(rgba[base])
            let g = Int(rgba[base + 1])
            let b = Int(rgba[base + 2])
            luma[i] = UInt8(clamping: (77 * r + 150 * g + 29 * b + 128) >> 8)
        }
        return NativeFrame(rgba: rgba, luma: luma, width: w, height: h)
    }

    private static func lumaGrid(
        _ image: CGImage,
        targetWidth w: Int,
        targetHeight h: Int,
        interpolation: CGInterpolationQuality
    ) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let drawn: Bool = rgba.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else { return false }
            ctx.interpolationQuality = interpolation
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        let count = w * h
        var luma = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let base = i * 4
            let r = Int(rgba[base])
            let g = Int(rgba[base + 1])
            let b = Int(rgba[base + 2])
            luma[i] = UInt8(clamping: (77 * r + 150 * g + 29 * b + 128) >> 8)
        }
        return luma
    }

    @inline(__always)
    private static func rgbMaxDist(_ a: RGBMean, _ b: RGBMean) -> Double {
        max(abs(a.r - b.r), max(abs(a.g - b.g), abs(a.b - b.b)))
    }

    private static func rgbMeanAndStd(
        rgba: [UInt8],
        width w: Int,
        rects: [PixelRect]
    ) -> (mean: RGBMean, maxStd: Double)? {
        var count = 0
        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        for r in rects where !r.isEmpty {
            for y in r.y0..<r.y1 {
                let row = y * w
                for x in r.x0..<r.x1 {
                    let base = (row + x) * 4
                    sumR += Double(rgba[base])
                    sumG += Double(rgba[base + 1])
                    sumB += Double(rgba[base + 2])
                    count += 1
                }
            }
        }
        guard count > 0 else { return nil }
        let inv = 1.0 / Double(count)
        let mean = RGBMean(r: sumR * inv, g: sumG * inv, b: sumB * inv)
        var varR = 0.0
        var varG = 0.0
        var varB = 0.0
        for r in rects where !r.isEmpty {
            for y in r.y0..<r.y1 {
                let row = y * w
                for x in r.x0..<r.x1 {
                    let base = (row + x) * 4
                    let dr = Double(rgba[base]) - mean.r
                    let dg = Double(rgba[base + 1]) - mean.g
                    let db = Double(rgba[base + 2]) - mean.b
                    varR += dr * dr
                    varG += dg * dg
                    varB += db * db
                }
            }
        }
        let maxStd = max((varR * inv).squareRoot(), max((varG * inv).squareRoot(), (varB * inv).squareRoot()))
        return (mean, maxStd)
    }

    private static func fractionMatchingRGB(
        rgba: [UInt8],
        width w: Int,
        rect: PixelRect,
        ref: RGBMean,
        tolerance: Double
    ) -> Double {
        guard !rect.isEmpty else { return 0 }
        var matched = 0
        var total = 0
        for y in rect.y0..<rect.y1 {
            let row = y * w
            for x in rect.x0..<rect.x1 {
                let base = (row + x) * 4
                let d = max(
                    abs(Double(rgba[base]) - ref.r),
                    max(abs(Double(rgba[base + 1]) - ref.g), abs(Double(rgba[base + 2]) - ref.b))
                )
                if d <= tolerance { matched += 1 }
                total += 1
            }
        }
        return total > 0 ? Double(matched) / Double(total) : 0
    }

    /// Estimates the local paper/background RGB around `target` inside `searchBounds`.
    /// Prefers a quiet immediate neighbor strip (left/right/above/below); when static text sits on
    /// adjacent sides (e.g. `"我喜|欢你"`), falls back to the modal background color in a ±14pt halo.
    private static func estimateLocalBackgroundRGB(
        frame: NativeFrame,
        target: PixelRect,
        searchBounds: PixelRect,
        sx: CGFloat,
        sy: CGFloat
    ) -> (mean: RGBMean, coverage: Double)? {
        let gapX = max(1, Int(sx.rounded()))
        let gapY = max(1, Int(sy.rounded()))
        let bandW = max(3, Int((4.0 * sx).rounded()))
        let bandH = max(3, Int((4.0 * sy).rounded()))
        let minW = max(2, Int((2.0 * sx).rounded()))
        let minH = max(2, Int((2.0 * sy).rounded()))

        let leftBand = PixelRect(
            x0: max(searchBounds.x0, target.x0 - gapX - bandW),
            y0: target.y0,
            x1: max(searchBounds.x0, target.x0 - gapX),
            y1: target.y1
        )
        let rightBand = PixelRect(
            x0: min(searchBounds.x1, target.x1 + gapX),
            y0: target.y0,
            x1: min(searchBounds.x1, target.x1 + gapX + bandW),
            y1: target.y1
        )
        let aboveBand = PixelRect(
            x0: target.x0,
            y0: max(searchBounds.y0, target.y0 - gapY - bandH),
            x1: target.x1,
            y1: max(searchBounds.y0, target.y0 - gapY)
        )
        let belowBand = PixelRect(
            x0: target.x0,
            y0: min(searchBounds.y1, target.y1 + gapY),
            x1: target.x1,
            y1: min(searchBounds.y1, target.y1 + gapY + bandH)
        )

        var quietest: (mean: RGBMean, maxStd: Double)? = nil
        let strips: [(PixelRect, Bool)] = [
            (leftBand, leftBand.width >= minW && leftBand.height >= 2),
            (rightBand, rightBand.width >= minW && rightBand.height >= 2),
            (aboveBand, aboveBand.height >= minH && aboveBand.width >= 2),
            (belowBand, belowBand.height >= minH && belowBand.width >= 2)
        ]
        for (strip, ok) in strips where ok {
            if let stats = rgbMeanAndStd(rgba: frame.rgba, width: frame.width, rects: [strip]),
               stats.maxStd <= 4.5 {
                if quietest == nil || stats.maxStd < quietest!.maxStd {
                    quietest = stats
                }
            }
        }
        if let q = quietest {
            return (q.mean, 1.0)
        }

        // Fallback: dominant (modal) RGB color in a ±14pt static halo around `target` (excluding `target`).
        let padX = max(8, Int((14.0 * sx).rounded()))
        let padY = max(8, Int((14.0 * sy).rounded()))
        let halo = PixelRect(
            x0: max(searchBounds.x0, target.x0 - padX),
            y0: max(searchBounds.y0, target.y0 - padY),
            x1: min(searchBounds.x1, target.x1 + padX),
            y1: min(searchBounds.y1, target.y1 + padY)
        )
        var counts = [Int: Int]()
        counts.reserveCapacity(64)
        var total = 0
        for y in halo.y0..<halo.y1 {
            let row = y * frame.width
            let inTargetY = y >= target.y0 && y < target.y1
            for x in halo.x0..<halo.x1 {
                if inTargetY && x >= target.x0 && x < target.x1 { continue }
                let base = (row + x) * 4
                let key = (Int(frame.rgba[base] >> 3) << 10) |
                    (Int(frame.rgba[base + 1] >> 3) << 5) |
                    Int(frame.rgba[base + 2] >> 3)
                counts[key, default: 0] += 1
                total += 1
            }
        }
        guard total > 0, let bestKey = counts.max(by: { $0.value < $1.value })?.key else {
            return nil
        }
        let centerR = Double(((bestKey >> 10) & 0x1F) * 8 + 4)
        let centerG = Double(((bestKey >> 5) & 0x1F) * 8 + 4)
        let centerB = Double((bestKey & 0x1F) * 8 + 4)

        var sumR = 0.0
        var sumG = 0.0
        var sumB = 0.0
        var nearCount = 0
        for y in halo.y0..<halo.y1 {
            let row = y * frame.width
            let inTargetY = y >= target.y0 && y < target.y1
            for x in halo.x0..<halo.x1 {
                if inTargetY && x >= target.x0 && x < target.x1 { continue }
                let base = (row + x) * 4
                let r = Double(frame.rgba[base])
                let g = Double(frame.rgba[base + 1])
                let b = Double(frame.rgba[base + 2])
                if abs(r - centerR) <= 12.0 && abs(g - centerG) <= 12.0 && abs(b - centerB) <= 12.0 {
                    sumR += r
                    sumG += g
                    sumB += b
                    nearCount += 1
                }
            }
        }
        guard nearCount > 0 else { return nil }
        let inv = 1.0 / Double(nearCount)
        return (
            mean: RGBMean(r: sumR * inv, g: sumG * inv, b: sumB * inv),
            coverage: Double(nearCount) / Double(total)
        )
    }

    private static func meanMaxRGBShift(
        frameA: NativeFrame,
        frameB: NativeFrame,
        rect: PixelRect
    ) -> Double {
        guard !rect.isEmpty else { return 0 }
        var sum = 0
        var count = 0
        for y in rect.y0..<rect.y1 {
            let row = y * frameA.width
            for x in rect.x0..<rect.x1 {
                let base = (row + x) * 4
                let dr = abs(Int(frameB.rgba[base]) - Int(frameA.rgba[base]))
                let dg = abs(Int(frameB.rgba[base + 1]) - Int(frameA.rgba[base + 1]))
                let db = abs(Int(frameB.rgba[base + 2]) - Int(frameA.rgba[base + 2]))
                sum += max(dr, max(dg, db))
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        return Double(sum) / Double(count)
    }
}
