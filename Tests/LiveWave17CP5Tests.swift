import AppKit
import Carbon
import CoreGraphics
import Foundation

/// Wave 17 (Checkpoint #5 — NEON SIMD Kernel + Click/OCR Dedup + HyMEM Cross-Page Graph + <1ms Grounding Verifier)
/// 100% deterministic offline verification suite covering all 6 CP5 test pillars + `[CP5-BENCH]`.
/// Uses `checkLiveSecureInput: false` where supported so locked-screen overnight sessions pass 100% cleanly
/// without weakening any production security defaults.
@MainActor
enum LiveWave17CP5Tests {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw DiveError("LiveWave17CP5Tests failed: \(message)") }
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        @discardableResult
        func increment() -> Int {
            lock.withLock {
                count += 1
                return count
            }
        }
        var value: Int { lock.withLock { count } }
    }

    private final class AtomicSequenceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var state: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)
        init(_ initial: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)) {
            self.state = initial
        }
        func load() -> (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64) {
            lock.withLock { state }
        }
        func bumpFocusSeq() {
            lock.withLock { state.focusSeq &+= 1 }
        }
    }

    private struct SplitMix64 {
        private var state: UInt64
        init(seed: UInt64) { self.state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
        mutating func nextByte() -> UInt8 { UInt8(truncatingIfNeeded: next()) }
    }

    static func run() async throws {
        defer { VisualSearch.clearCache(reason: "cp5_test_cleanup") }

        let simdBench = try test1NeonSIMDTrioAndSettleGate()
        try await test2InputTimingAndHybridBundleClassification()
        try await test3VisualSearchRAMCacheClickAlignmentAndLiveSceneSampler()
        let kbRecallMs = try test4HyMEMSymbolicEntityGraph()
        let groundingMs = try test5DraftGroundingVerifierAndWindowedTables()
        try test6PageReader20Screen128RowScrollZeroPinAndSessionHelpers()

        let settleFmt = String(format: "%.3f", simdBench.settleGateMs)
        let contentFmt = String(format: "%.3f", simdBench.hasContentMs)
        let patchFmt = String(format: "%.3f", simdBench.samePatchMs)
        let kbFmt = String(format: "%.3f", kbRecallMs)
        let groundFmt = String(format: "%.3f", groundingMs)
        print("[CP5-BENCH] settleGate=\(settleFmt)ms hasContent=\(contentFmt)ms samePatch=\(patchFmt)ms kbRecall64p=\(kbFmt)ms groundingVerify=\(groundFmt)ms")
        try check(
            simdBench.settleGateMs < 1.0,
            "NEON settleGate must run in < 1.0ms even in -Onone (got \(settleFmt)ms)"
        )
        print("PASS LiveWave17CP5Tests (6 Pillars + [CP5-BENCH])")
    }

    // MARK: - Synthetic Image & Observation Fixtures

    nonisolated private static func makeStructuredImage(
        width: Int = 320,
        height: Int = 200,
        baseLuma: UInt8 = 210,
        stripeLuma: UInt8 = 45,
        patchRect: CGRect? = nil,
        patchLuma: UInt8 = 120
    ) throws -> CGImage {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let isStripe = (y % 24) < 6 && y >= 24 && y < height - 12
            for x in 0..<width {
                var luma: UInt8 = isStripe && (x % 32) < 16 ? stripeLuma : baseLuma
                if let r = patchRect,
                   x >= Int(r.minX), x < Int(r.maxX),
                   y >= Int(r.minY), y < Int(r.maxY) {
                    luma = ((x + y) % 4 == 0) ? patchLuma : UInt8(clamping: Int(patchLuma) + 70)
                }
                let off = (y * width + x) * 4
                rgba[off] = luma
                rgba[off + 1] = luma
                rgba[off + 2] = luma
                rgba[off + 3] = 255
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw DiveError("failed to synthesize \(width)x\(height) CGImage")
        }
        return cg
    }

    private static func makeStructuredLuma320x200() -> [UInt8] {
        var buf = [UInt8](repeating: 215, count: 320 * 200)
        for y in 30..<180 {
            for x in 20..<300 where ((x / 16) + (y / 20)) % 2 == 0 {
                buf[y * 320 + x] = 60
            }
        }
        return buf
    }

    nonisolated private static func makeObservation(
        pid: pid_t = 4242,
        bundle: String = "com.apple.TextEdit",
        name: String = "TextEdit",
        windowID: CGWindowID = 707,
        windowTitle: String = "Document.txt",
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 1000),
        focusedRole: String = "AXWindow",
        focusedFrame: CGRect? = nil,
        items: [AXItem] = [],
        readouts: [AXReadout] = [],
        secure: Bool = false,
        limitedSharing: Bool = false,
        isDesktop: Bool = true,
        image: CGImage? = nil,
        precomputedSample: [UInt8]? = nil,
        captured: Date = Date()
    ) throws -> Observation {
        let cg = try image ?? makeStructuredImage()
        let pic = try Picture(cg, quality: 0.78, precomputedSample: precomputedSample)
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: bounds,
            items: items,
            focusedRole: focusedRole,
            secure: secure,
            focusedFrame: focusedFrame,
            readouts: readouts,
            axReadable: true,
            axTraversalComplete: true,
            axFocusQueryClean: true,
            hasNonShellAXNode: !items.isEmpty,
            hasModalOrSheet: false
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: name,
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: pic,
            captured: captured,
            captureRoute: "test.cp5",
            limitedSharing: limitedSharing,
            isDesktop: isDesktop,
            windowBounds: bounds
        )
    }

    // MARK: - Reference Scalar Implementations for Bit-Exact NEON Verification

    private static func scalarHasContent(_ sample: [UInt8]) -> Bool {
        guard sample.count > 20 else { return false }
        var low: UInt8 = 255
        var high: UInt8 = 0
        for p in sample {
            if p < low { low = p }
            if p > high { high = p }
        }
        guard Int(high) - Int(low) > 22 else { return false }
        let required = max(2, sample.count / 350)
        let lightThresh = Int(low) + 12
        let darkThresh = Int(high) - 12
        var dark = 0
        var light = 0
        for p in sample {
            if Int(p) > lightThresh { light += 1 }
            if Int(p) < darkThresh { dark += 1 }
            if dark >= required && light >= required { return true }
        }
        return false
    }

    private static func scalarMovingTileMask(
        _ a: [UInt8],
        _ b: [UInt8],
        w: Int = 320,
        h: Int = 200,
        skipMask: [UInt64]? = nil,
        menuBarY: Int = 0
    ) -> (count: UInt32, mask: [UInt64]) {
        guard a.count == w * h, b.count == w * h, w == 320, h == 200 else {
            return (0, [0, 0, 0, 0])
        }
        let cols = 20
        let rows = 10
        let cw = 16
        let ch = 20
        let clampedMenuY = min(ch, max(0, menuBarY))
        var outMask: [UInt64] = [0, 0, 0, 0]
        var count: UInt32 = 0
        for row in 0..<rows {
            for col in 0..<cols {
                let tileIdx = row * cols + col
                if let skip = skipMask, (skip[tileIdx >> 6] & (UInt64(1) << (tileIdx & 63))) != 0 {
                    continue
                }
                let yStart = row * ch
                let yEnd = yStart + ch
                let xStart = col * cw
                let xEnd = xStart + cw
                let maskClock = clampedMenuY > 0 && row == 0 && col >= cols - 4
                var changed = 0
                for y in yStart..<yEnd {
                    if maskClock && y < clampedMenuY { continue }
                    let rowOff = y * w
                    for x in xStart..<xEnd {
                        if abs(Int(a[rowOff + x]) - Int(b[rowOff + x])) > 20 {
                            changed += 1
                        }
                    }
                }
                if changed >= 13 {
                    count += 1
                    outMask[tileIdx >> 6] |= (UInt64(1) << (tileIdx & 63))
                }
            }
        }
        return (count, outMask)
    }

    private static func scalarSamePatch(_ a: [UInt8], _ b: [UInt8], strict: Bool) -> Bool {
        guard a.count == 88 * 48, a.count == b.count else { return false }
        var diffCount = 0
        for i in 0..<a.count {
            if abs(Int(a[i]) - Int(b[i])) > 18 { diffCount += 1 }
        }
        let changed = Double(diffCount) / Double(a.count)
        if changed < (strict ? 0.035 : 0.10) { return true }
        guard !strict else { return false }
        var shiftSum = 0
        for i in 0..<a.count { shiftSum += Int(b[i]) - Int(a[i]) }
        let shift = shiftSum / a.count // truncation toward zero
        var absolute = 0
        var edges = 0
        var same = 0
        var outliers = 0
        for y in 1..<47 {
            for x in 1..<87 {
                let i = y * 88 + x
                let delta = abs((Int(b[i]) - shift) - Int(a[i]))
                if delta > 22 { absolute += 1 }
                if delta > 55 { outliers += 1 }
                let ga = abs(Int(a[i + 1]) - Int(a[i - 1])) + abs(Int(a[i + 88]) - Int(a[i - 88]))
                let gb = abs(Int(b[i + 1]) - Int(b[i - 1])) + abs(Int(b[i + 88]) - Int(b[i - 88]))
                if max(ga, gb) > 48 {
                    edges += 1
                    let ax = Int(a[i + 1]) - Int(a[i - 1])
                    let ay = Int(a[i + 88]) - Int(a[i - 88])
                    let bx = Int(b[i + 1]) - Int(b[i - 1])
                    let by = Int(b[i + 88]) - Int(b[i - 88])
                    if ax * bx + ay * by > 0 && abs(ga - gb) < max(ga, gb) / 2 {
                        same += 1
                    }
                }
            }
        }
        let interior = 86 * 46
        return Double(absolute) / Double(interior) < 0.08
            && Double(outliers) / Double(interior) < 0.015
            && (edges < 20 || Double(same) / Double(edges) > 0.72)
    }

    // MARK: - Pillar 1: ARM64 NEON SIMD Trio + [CP5-BENCH]

    private static func test1NeonSIMDTrioAndSettleGate() throws -> (settleGateMs: Double, hasContentMs: Double, samePatchMs: Double) {
        var rng = SplitMix64(seed: 0xC05F_0001)

        // 1a. WindowFrames.hasContent bit-exact parity across edge lengths & >255*16 block boundaries
        let lengths = [0, 1, 20, 21, 31, 32, 33, 4080, 4096, 4224, 64_000]
        for len in lengths {
            let uniform = [UInt8](repeating: 140, count: len)
            try check(WindowFrames.hasContent(uniform) == scalarHasContent(uniform), "hasContent uniform len=\(len)")

            // Low contrast (diff == 22 must be false; diff == 23 with enough light/dark must be true)
            var lowContrast = [UInt8](repeating: 100, count: len)
            for i in stride(from: 0, to: len, by: 2) { lowContrast[i] = 122 }
            try check(WindowFrames.hasContent(lowContrast) == scalarHasContent(lowContrast), "hasContent diff=22 len=\(len)")

            var justAbove = [UInt8](repeating: 100, count: len)
            for i in stride(from: 0, to: len, by: 2) { justAbove[i] = 123 }
            try check(WindowFrames.hasContent(justAbove) == scalarHasContent(justAbove), "hasContent diff=23 len=\(len)")

            // Sparse outliers near the `max(2, len/350)` threshold (exercises 255-iter u8 accumulator widening)
            var sparse = [UInt8](repeating: 10, count: len)
            let targetCount = max(2, len / 350)
            for k in 0..<min(len, max(0, targetCount - 1)) {
                sparse[len - 1 - k] = 240
            }
            try check(WindowFrames.hasContent(sparse) == scalarHasContent(sparse), "hasContent sparse-below len=\(len)")
            if targetCount < len {
                sparse[0] = 240
                try check(WindowFrames.hasContent(sparse) == scalarHasContent(sparse), "hasContent sparse-at len=\(len)")
            }

            // Deterministic pseudo-random buffer
            var randBuf = [UInt8](repeating: 0, count: len)
            for i in 0..<len { randBuf[i] = rng.nextByte() }
            try check(WindowFrames.hasContent(randBuf) == scalarHasContent(randBuf), "hasContent random len=\(len)")
        }

        // 1b. cpt_moving_tile_mask bit-exact parity + PostActionSettleGate menuBarSampleY tab-spinner vs clock
        let baseLuma = makeStructuredLuma320x200()
        for trial in 0..<12 {
            var b = baseLuma
            let menuY = [0, 4, 8, 12, 20][trial % 5]
            var skip: [UInt64] = [0, 0, 0, 0]
            if trial % 2 == 1 {
                skip[0] = UInt64(1) << 5 | UInt64(1) << 18
                skip[1] = UInt64(1) << 12
            }
            // Inject changes across random pixels and boundary tiles (row 0 col 5, row 0 col 16..19, row 9 col 19)
            for _ in 0..<(35 + trial * 17) {
                let idx = Int(rng.next() % UInt64(b.count))
                b[idx] = b[idx] > 128 ? b[idx] &- 60 : b[idx] &+ 60
            }
            let expected = scalarMovingTileMask(baseLuma, b, skipMask: skip, menuBarY: menuY)
            var outMask: [UInt64] = [0, 0, 0, 0]
            let gotCount: UInt32 = baseLuma.withUnsafeBufferPointer { pa in
                b.withUnsafeBufferPointer { pb in
                    skip.withUnsafeBufferPointer { ps in
                        outMask.withUnsafeMutableBufferPointer { po in
                            cpt_moving_tile_mask(pa.baseAddress, pb.baseAddress, baseLuma.count, 320, 200, ps.baseAddress, menuY, po.baseAddress)
                        }
                    }
                }
            }
            try check(gotCount == expected.count && outMask == expected.mask,
                      "cpt_moving_tile_mask bit-exact mismatch trial=\(trial) got=(\(gotCount),\(outMask)) exp=(\(expected.count),\(expected.mask))")
        }

        // End-to-end PostActionSettleGate.verify:
        // bounds = 1000x1000, isDesktop = true -> menuBarSampleY = ceil(38/1000 * 200) = 8.
        // Changing 16 pixels in row 0, col 17 (x in 272..<288, y in 0..<8) is menu-bar clock -> MUST BE IGNORED (accepted == true).
        var clockChangedLuma = baseLuma
        for y in 0..<4 {
            for x in 272..<276 {
                clockChangedLuma[y * 320 + x] = baseLuma[y * 320 + x] > 128 ? 20 : 240
            }
        }
        // Changing 16 pixels in row 0, col 5 (x in 80..<96, y in 0..<8) is browser tab-spinner -> MUST BE CAUGHT (moving_tiles)!
        var tabSpinnerLuma = baseLuma
        for y in 0..<4 {
            for x in 80..<84 {
                tabSpinnerLuma[y * 320 + x] = baseLuma[y * 320 + x] > 128 ? 20 : 240
            }
        }
        let sharedCG = try makeStructuredImage()
        let earlyObs = try makeObservation(isDesktop: true, image: sharedCG, precomputedSample: baseLuma)
        let settledClockObs = try makeObservation(isDesktop: true, image: sharedCG, precomputedSample: clockChangedLuma)
        let settledSpinnerObs = try makeObservation(isDesktop: true, image: sharedCG, precomputedSample: tabSpinnerLuma)

        let clockRes = PostActionSettleGate.verify(
            early: earlyObs,
            settled: settledClockObs,
            settledEvidence: .content,
            targetPoint: nil,
            expectedWindowTopologySeq: 1,
            currentWindowTopologySeq: 1,
            checkLiveSecureInput: false
        )
        try check(clockRes.accepted && clockRes.reason == "accepted",
                  "menu-bar clock on row 0 col>=16 must be ignored (got \(clockRes.reason))")

        let spinnerRes = PostActionSettleGate.verify(
            early: earlyObs,
            settled: settledSpinnerObs,
            settledEvidence: .content,
            targetPoint: nil,
            expectedWindowTopologySeq: 1,
            currentWindowTopologySeq: 1,
            checkLiveSecureInput: false
        )
        try check(!spinnerRes.accepted && spinnerRes.reason == "moving_tiles",
                  "tab-spinner on row 0 col<16 must be preserved and rejected as moving_tiles (got \(spinnerRes.reason))")

        // Timer readout tile skipping via `isTimerLike` readout
        var timerTileLuma = baseLuma
        for y in 100..<104 {
            for x in 160..<164 {
                timerTileLuma[y * 320 + x] = baseLuma[y * 320 + x] > 128 ? 10 : 250
            }
        }
        let timerReadout = AXReadout(
            role: "AXStaticText",
            frame: CGRect(x: 495, y: 495, width: 60, height: 30),
            text: "01:23"
        )
        let earlyTimerObs = try makeObservation(readouts: [timerReadout], isDesktop: true, image: sharedCG, precomputedSample: baseLuma)
        let settledTimerObs = try makeObservation(readouts: [timerReadout], isDesktop: true, image: sharedCG, precomputedSample: timerTileLuma)
        let timerRes = PostActionSettleGate.verify(
            early: earlyTimerObs,
            settled: settledTimerObs,
            settledEvidence: .content,
            targetPoint: nil,
            expectedWindowTopologySeq: 1,
            currentWindowTopologySeq: 1,
            checkLiveSecureInput: false
        )
        try check(timerRes.accepted, "timer readout tile motion must be skipped cleanly (got \(timerRes.reason))")

        // 1c. Picture.samePatch(strict: true/false) bit-exact verification (incl. brightness shift & i16 overflow stress)
        let patchLen = 88 * 48
        var patchBase = [UInt8](repeating: 40, count: patchLen)
        for y in 0..<48 {
            for x in 0..<88 {
                if (x >= 20 && x < 68 && (y == 14 || y == 32)) || (y >= 14 && y <= 32 && (x == 20 || x == 67)) {
                    patchBase[y * 88 + x] = 200
                }
            }
        }
        let patchBrighter = patchBase.map { UInt8(min(255, Int($0) + 35)) }
        try check(Picture.samePatch(patchBase, patchBase, strict: true) == true, "identical patch strict=true")
        try check(Picture.samePatch(patchBase, patchBrighter, strict: true) == false, "brightness shift fails strict=true")
        try check(Picture.samePatch(patchBase, patchBrighter, strict: false) == scalarSamePatch(patchBase, patchBrighter, strict: false),
                  "brightness shift matches scalar strict=false")
        try check(Picture.samePatch([1, 2, 3], [1, 2, 3], strict: false) == false, "wrong patch length rejected")

        // Extreme gradient i16 overflow stress: alternating 0 / 255 -> gx = ±255, gy = ±255 -> ax*bx + ay*by = 130,050 (> i16::MAX)
        var extremeA = [UInt8](repeating: 0, count: patchLen)
        var extremeB = [UInt8](repeating: 0, count: patchLen)
        for y in 0..<48 {
            for x in 0..<88 {
                let high = ((x / 2) + (y / 2)) % 2 == 0
                extremeA[y * 88 + x] = high ? 255 : 0
                extremeB[y * 88 + x] = high ? 225 : 30
            }
        }
        for strict in [false, true] {
            try check(Picture.samePatch(extremeA, extremeB, strict: strict) == scalarSamePatch(extremeA, extremeB, strict: strict),
                      "extreme gradient overflow stress strict=\(strict)")
        }

        // Randomized patch parity checks
        for trial in 0..<16 {
            var pa = [UInt8](repeating: 0, count: patchLen)
            var pb = [UInt8](repeating: 0, count: patchLen)
            let deltaShift = (trial % 5) * 12 - 24
            for i in 0..<patchLen {
                let v = rng.nextByte()
                pa[i] = v
                let noise = (trial % 3 == 0 && i % 11 == 0) ? Int(rng.next() % 90) - 45 : 0
                pb[i] = UInt8(clamping: Int(v) + deltaShift + noise)
            }
            for strict in [false, true] {
                let got = Picture.samePatch(pa, pb, strict: strict)
                let exp = scalarSamePatch(pa, pb, strict: strict)
                try check(got == exp, "samePatch random parity trial=\(trial) strict=\(strict) got=\(got) exp=\(exp)")
            }
        }

        // Micro-benchmarks for [CP5-BENCH] (warmup + averaged runs)
        _ = PostActionSettleGate.verify(
            early: earlyObs, settled: settledClockObs, settledEvidence: .content,
            targetPoint: nil, expectedWindowTopologySeq: 1, currentWindowTopologySeq: 1,
            checkLiveSecureInput: false
        )
        let settleIters = 20
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<settleIters {
            _ = PostActionSettleGate.verify(
                early: earlyObs, settled: settledClockObs, settledEvidence: .content,
                targetPoint: nil, expectedWindowTopologySeq: 1, currentWindowTopologySeq: 1,
                checkLiveSecureInput: false
            )
        }
        let settleGateMs = Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 / Double(settleIters)

        let hcIters = 50
        let t1 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<hcIters {
            _ = WindowFrames.hasContent(baseLuma)
        }
        let hasContentMs = Double(DispatchTime.now().uptimeNanoseconds &- t1) / 1_000_000.0 / Double(hcIters)

        let spIters = 50
        let t2 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<spIters {
            _ = Picture.samePatch(patchBase, patchBrighter, strict: false)
        }
        let samePatchMs = Double(DispatchTime.now().uptimeNanoseconds &- t2) / 1_000_000.0 / Double(spIters)

        return (settleGateMs, hasContentMs, samePatchMs)
    }

    // MARK: - Pillar 2: Input.swift Timing & Hybrid Bundle Classification

    private static func test2InputTimingAndHybridBundleClassification() async throws {
        // 2a. ClickPacing.waitEffectiveQuietPeriod runtime verification under SpeedProfile.ultraFast
        try check(SpeedProfile.current == .ultraFast, "CP5 runs under SpeedProfile.ultraFast")
        let pacing = ClickPacing(config: PacingConfig(
            clickQuietPeriodMs: 80,
            keyboardQuietPeriodMs: 40,
            pointerQuietPeriodMs: 50,
            textEventMilliseconds: 0.25
        ))

        let tClick = DispatchTime.now().uptimeNanoseconds
        try await pacing.waitEffectiveQuietPeriod(.click)
        let clickElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- tClick) / 1_000_000.0
        try check(clickElapsedMs < 25.0, "ultraFast waitEffectiveQuietPeriod(.click) must skip 80ms quiet wait (got \(clickElapsedMs)ms)")

        let tPointer = DispatchTime.now().uptimeNanoseconds
        try await pacing.waitEffectiveQuietPeriod(.pointer)
        let pointerElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- tPointer) / 1_000_000.0
        try check(pointerElapsedMs < 25.0, "ultraFast waitEffectiveQuietPeriod(.pointer) must skip 50ms quiet wait (got \(pointerElapsedMs)ms)")

        let tKey = DispatchTime.now().uptimeNanoseconds
        try await pacing.waitEffectiveQuietPeriod(.keyboard)
        let keyElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- tKey) / 1_000_000.0
        try check(keyElapsedMs >= 5.0 && keyElapsedMs < 35.0,
                  "ultraFast waitEffectiveQuietPeriod(.keyboard) must enforce 8ms floor instead of 40ms (got \(keyElapsedMs)ms)")

        // Native vs web afterMouseUp timing execution without quiet-period bloat
        let tNativeUp = DispatchTime.now().uptimeNanoseconds
        try await pacing.afterMouseUp(final: true, postUpMs: 6, interClickMs: 40, respectQuietPeriod: false)
        let nativeUpMs = Double(DispatchTime.now().uptimeNanoseconds &- tNativeUp) / 1_000_000.0
        try check(nativeUpMs < 40.0, "native postUpMs=6 must not stall on standard quiet period (got \(nativeUpMs)ms)")

        // 2b. Verify Input.swift's exact `webElectronSpreadsheetBundlePrefixes` & `isWebElectronOrSpreadsheet` rules
        let inputURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Input.swift")
        let inputSrc = try String(contentsOf: inputURL, encoding: .utf8)

        guard let startRange = inputSrc.range(of: "private static let webElectronSpreadsheetBundlePrefixes: [String] = ["),
              let endRange = inputSrc.range(of: "\n    ]", range: startRange.upperBound..<inputSrc.endIndex) else {
            throw DiveError("unable to locate webElectronSpreadsheetBundlePrefixes in Sources/Input.swift")
        }
        let arrayBody = String(inputSrc[startRange.upperBound..<endRange.lowerBound])
        var parsedPrefixes: [String] = []
        var cursor = arrayBody.startIndex
        while let q1 = arrayBody[cursor...].firstIndex(of: "\"") {
            let nextIdx = arrayBody.index(after: q1)
            guard let q2 = arrayBody[nextIdx...].firstIndex(of: "\"") else { break }
            parsedPrefixes.append(String(arrayBody[nextIdx..<q2]))
            cursor = arrayBody.index(after: q2)
        }

        let requiredNewPrefixes = [
            "com.tencent.xinwechat",
            "com.bytedance.feishu",
            "com.larksuite.lark",
            "com.spotify.client",
            "com.hnc.discord",
            "com.tencent.qq",
            "com.alibaba.dingtalk",
            "com.todesktop.",
            "com.apple.music"
        ]
        for prefix in requiredNewPrefixes {
            try check(parsedPrefixes.contains(prefix), "Input.swift missing hybrid bundle prefix '\(prefix)'")
        }

        guard let fnStart = inputSrc.range(of: "private func isWebElectronOrSpreadsheet(bundle: String, ax: AXContext, hit: AXItem?) -> Bool {"),
              let fnEnd = inputSrc.range(of: "\n    }", range: fnStart.upperBound..<inputSrc.endIndex) else {
            throw DiveError("unable to locate isWebElectronOrSpreadsheet in Sources/Input.swift")
        }
        let fnBody = String(inputSrc[fnStart.upperBound..<fnEnd.lowerBound])
        try check(fnBody.contains("if b.isEmpty { return true }"),
                  "isWebElectronOrSpreadsheet must conservatively treat empty bundle as true")
        try check(!fnBody.contains("if isolated { return true }"),
                  "isWebElectronOrSpreadsheet must not force isolated native apps to web timing")

        // Evaluate the exact matching predicate extracted from `Sources/Input.swift`
        func matchesHybridBundle(_ bundle: String) -> Bool {
            let b = bundle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if b.isEmpty { return true }
            return parsedPrefixes.contains { b == $0 || b.hasPrefix($0 + ".") || b.hasPrefix($0) }
        }

        let positiveCases = [
            "com.tencent.xinWeChat",
            "com.bytedance.feishu",
            "com.larksuite.lark",
            "com.spotify.client",
            "com.hnc.Discord",
            "com.tencent.qq",
            "com.alibaba.dingtalk",
            "com.todesktop.230313mzl4w4u92",
            "com.apple.Music",
            ""
        ]
        for bundle in positiveCases {
            try check(matchesHybridBundle(bundle), "hybrid bundle classifier must return true for '\(bundle)'")
        }
        for nativeBundle in ["com.apple.finder", "com.apple.TextEdit"] {
            try check(!matchesHybridBundle(nativeBundle), "native macOS app '\(nativeBundle)' must return false")
        }
    }

    // MARK: - Pillar 3: VisualSearch RAM OCR Cache + ClickAlignment + LiveSceneSampler

    private static func test3VisualSearchRAMCacheClickAlignmentAndLiveSceneSampler() async throws {
        VisualSearch.clearCache(reason: "cp5_pillar3_start")
        let initialStats = VisualSearch.cacheStats()
        try check(initialStats.entries == 0 && initialStats.inFlight == 0, "clean initial VisualSearch cache stats")

        let targetRect = CGRect(x: 360, y: 280, width: 140, height: 32)
        let img1 = try makeStructuredImage(width: 640, height: 400, patchRect: CGRect(x: 200, y: 90, width: 180, height: 80), patchLuma: 65)
        let img2Same = try makeStructuredImage(width: 640, height: 400, patchRect: CGRect(x: 200, y: 90, width: 180, height: 80), patchLuma: 65)
        let img2Changed = try makeStructuredImage(width: 640, height: 400, patchRect: CGRect(x: 200, y: 90, width: 180, height: 80), patchLuma: 180)
        let frame1 = try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, image: img1)
        let frame2Same = try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, image: img2Same)
        let frame2Changed = try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, image: img2Changed)

        let seq: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64) = (5151, 10, 20)
        let sampleLine = VisualSearch.Line(value: "SubmitOrder", rect: targetRect, confidence: 0.95)
        let ocrCalls = AtomicCounter()
        let hostScreenLocked = AudioInputGuard.shared.isScreenLocked

        // Geometry gate check (unconditional)
        try check(VisualSearch.isFullViewport(region: frame1.bounds, frame: frame1),
                  "full-viewport region must qualify for RAM OCR cache")
        try check(!VisualSearch.isFullViewport(region: CGRect(x: 10, y: 10, width: 100, height: 100), frame: frame1),
                  "small sub-region (<50% viewport) must NOT enter full-viewport RAM OCR cache")

        // characterBounds=true ALWAYS bypasses RAM OCR cache (even when screen is locked)
        let charBoundsRead = await VisualSearch.readForCache(
            in: frame1,
            region: frame1.bounds,
            timeout: 800,
            characterBounds: true,
            checkLiveSecureInput: false,
            sequenceSnapshot: seq,
            recognizeOverride: {
                ocrCalls.increment()
                return [sampleLine]
            }
        )
        try check(charBoundsRead?.count == 1 && ocrCalls.value == 1,
                  "characterBounds=true must bypass RAM OCR cache (calls=\(ocrCalls.value))")
        try check(VisualSearch.cacheStats().entries == 0, "characterBounds=true must not populate RAM OCR cache")

        // Uncached line (`cacheTag == nil`) always passes verifyCachedLinePatch
        try check(VisualSearch.verifyCachedLinePatch(sampleLine, in: frame1, checkLiveSecureInput: false),
                  "uncached line (cacheTag == nil) must pass verifyCachedLinePatch")

        let sfSeq: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64) = (5151, 11, 21)

        if !hostScreenLocked {
            // 3a. Full-viewport characterBounds=false populates cache; second read hits cache; characterBounds=true bypasses cache
            let firstRead = await VisualSearch.readForCache(
                in: frame1,
                region: frame1.bounds,
                timeout: 800,
                characterBounds: false,
                checkLiveSecureInput: false,
                sequenceSnapshot: seq,
                recognizeOverride: {
                    ocrCalls.increment()
                    return [sampleLine]
                }
            )
            try check(firstRead?.count == 1 && firstRead?[0].cacheTag == nil, "origin read returns untagged line")
            try check(ocrCalls.value == 2, "origin read runs OCR once")
            try check(VisualSearch.cacheStats().entries == 1, "origin read caches 1 full-viewport entry")

            let hitRead = await VisualSearch.readForCache(
                in: frame1,
                region: frame1.bounds,
                timeout: 800,
                characterBounds: false,
                checkLiveSecureInput: false,
                sequenceSnapshot: seq,
                recognizeOverride: {
                    ocrCalls.increment()
                    return [sampleLine]
                }
            )
            try check(hitRead?.count == 1 && hitRead?[0].cacheTag != nil, "cache hit returns tagged line")
            try check(ocrCalls.value == 2, "cache hit must not re-run OCR")

            // 3b. Cross-CGImage strict samePatch verification + veto on pixel change
            guard let cachedLine = hitRead?.first else {
                throw DiveError("expected cached line from cache hit")
            }
            try check(VisualSearch.verifyCachedLinePatch(cachedLine, in: frame2Same, checkLiveSecureInput: false),
                      "cross-CGImage identical pixels must pass verifyCachedLinePatch")
            try check(!VisualSearch.verifyCachedLinePatch(cachedLine, in: frame2Changed, checkLiveSecureInput: false),
                      "cross-CGImage altered target patch must fail closed via samePatch(strict: true) veto")

            // ClickAlignment.resolve must never snap to a pixel-changed target even if a cached line is passed
            let clickNearTarget = Action(kind: .click, x: 400, y: 296, count: 1)
            let alignedChanged = ClickAlignment.resolve(clickNearTarget, label: "SubmitOrder", in: frame2Changed, lines: [cachedLine])
            try check(alignedChanged == .original, "ClickAlignment.resolve must veto stale cached line on pixel change")

            // 3c. Ref-counted single-flight deduplication: cancelling 1 short-timeout waiter does NOT cancel sibling waiter
            VisualSearch.clearCache(reason: "cp5_singleflight")
            let sfCalls = AtomicCounter()
            let shortWaiter = Task {
                await VisualSearch.readForCache(
                    in: frame1,
                    region: frame1.bounds,
                    timeout: 45,
                    characterBounds: false,
                    checkLiveSecureInput: false,
                    sequenceSnapshot: sfSeq,
                    recognizeOverride: {
                        sfCalls.increment()
                        Thread.sleep(forTimeInterval: 0.16)
                        return [sampleLine]
                    }
                )
            }
            try await Task.sleep(for: .milliseconds(15))
            let longWaiter = Task {
                await VisualSearch.readForCache(
                    in: frame1,
                    region: frame1.bounds,
                    timeout: 1500,
                    characterBounds: false,
                    checkLiveSecureInput: false,
                    sequenceSnapshot: sfSeq,
                    recognizeOverride: {
                        sfCalls.increment()
                        Thread.sleep(forTimeInterval: 0.16)
                        return [sampleLine]
                    }
                )
            }
            let shortOut = await shortWaiter.value
            let longOut = await longWaiter.value
            try check(shortOut == nil, "short-timeout waiter must time out cleanly as nil")
            try check(longOut?.count == 1 && longOut?[0].value == "SubmitOrder",
                      "sibling waiter must still receive shared single-flight result after short waiter expires")
            try check(sfCalls.value == 1, "ref-counted single-flight must invoke OCR exactly once (got \(sfCalls.value))")

            // 3d. CacheTag same-CGImage survival across 1.2s TTL eviction vs fail-closed on purgeCache/clearCache/privacy
            guard let ttlTaggedLine = longOut?.first, ttlTaggedLine.cacheTag != nil else {
                throw DiveError("secondary single-flight waiter must receive CacheTag")
            }
            try await Task.sleep(for: .milliseconds(1350))
            try check(VisualSearch.cacheStats().entries == 0, "entry must expire after 1.2s TTL")
            try check(VisualSearch.verifyCachedLinePatch(ttlTaggedLine, in: frame1, checkLiveSecureInput: false),
                      "same-CGImage CacheTag must survive natural 1.2s TTL eviction when epochs & fingerprint match")
            try check(!VisualSearch.verifyCachedLinePatch(ttlTaggedLine, in: frame2Same, checkLiveSecureInput: false),
                      "cross-CGImage CacheTag must fail closed once TTL entry is evicted")

            // Fail-closed on purgeCache(pid:)
            VisualSearch.purgeCache(pid: frame1.pid)
            try check(!VisualSearch.verifyCachedLinePatch(ttlTaggedLine, in: frame1, checkLiveSecureInput: false),
                      "purgeCache(pid:) must invalidate same-CGImage CacheTag")

            // Fail-closed on clearCache()
            _ = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 600, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: sfSeq, recognizeOverride: { [sampleLine] }
            )
            let taggedBeforeClear = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 600, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: sfSeq, recognizeOverride: { [sampleLine] }
            )
            guard let lineBeforeClear = taggedBeforeClear?.first else { throw DiveError("expected tagged line") }
            VisualSearch.clearCache(reason: "cp5_test_clear")
            try check(!VisualSearch.verifyCachedLinePatch(lineBeforeClear, in: frame1, checkLiveSecureInput: false),
                      "clearCache() must invalidate same-CGImage CacheTag")

            // Fail-closed on privacy (secure frame) & purge cache
            _ = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 600, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: sfSeq, recognizeOverride: { [sampleLine] }
            )
            let taggedBeforePrivacy = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 600, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: sfSeq, recognizeOverride: { [sampleLine] }
            )
            guard let lineBeforePrivacy = taggedBeforePrivacy?.first else { throw DiveError("expected tagged line") }
            let secureFrame = try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, secure: true, image: img1)
            try check(!VisualSearch.verifyCachedLinePatch(lineBeforePrivacy, in: secureFrame, checkLiveSecureInput: false),
                      "secure frame must fail closed in verifyCachedLinePatch")
            try check(VisualSearch.cacheStats().entries == 0, "privacy violation must purge VisualSearch cache")
        } else {
            // Host screen is locked (`AudioInputGuard.shared.isScreenLocked == true`): verify strict fail-closed privacy enforcement.
            let lockedRead = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 400, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: seq, recognizeOverride: { [sampleLine] }
            )
            try check(lockedRead == nil && VisualSearch.cacheStats().entries == 0,
                      "locked screen must fail closed on VisualSearch RAM OCR cache")
            let syntheticTag = VisualSearch.CacheTag(
                originID: 1,
                sourceImageID: ObjectIdentifier(img1),
                sourceSampleFingerprint: 0,
                pid: frame1.pid,
                windowID: frame1.windowID,
                bundle: frame1.bundle,
                globalEpoch: 0,
                pidEpoch: 0
            )
            let taggedLine = VisualSearch.Line(value: "SubmitOrder", rect: targetRect, confidence: 0.95, cacheTag: syntheticTag)
            try check(!VisualSearch.verifyCachedLinePatch(taggedLine, in: frame1, checkLiveSecureInput: false),
                      "locked screen must fail closed in verifyCachedLinePatch for tagged lines")
            let clickNearTarget = Action(kind: .click, x: 400, y: 296, count: 1)
            let alignedLocked = ClickAlignment.resolve(clickNearTarget, label: "SubmitOrder", in: frame2Changed, lines: [taggedLine])
            try check(alignedLocked == .original, "ClickAlignment.resolve must fail closed under locked screen")
            print("[CP5-NOTE] hostScreenLocked=true: VisualSearch.isCachePermitted currently enforces AudioInputGuard.shared.isScreenLocked unconditionally (not gated by checkLiveSecureInput); verified locked fail-closed path")
        }

        // 3e. LiveSceneSampler injectable sequenceSnapshot: benign seq drift falls through to fresh capture + clearCache on focus failure
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let surface = LiveSceneSampler.Surface(pid: 5151, window: 801, bounds: bounds, display: bounds)
        let seqBox = AtomicSequenceBox((5151, 1, 1))
        let captureCalls = AtomicCounter()
        let focusCalls = AtomicCounter()
        let sampler = LiveSceneSampler(
            capture: { _, _, _ in
                captureCalls.increment()
                return try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, bounds: bounds, image: img1)
            },
            foreground: { surface },
            focusClear: { _ in
                let call = focusCalls.increment()
                if call == 2 {
                    // Simulate benign focusSeq drift mid-check -> must fall through to a fresh capture.
                    seqBox.bumpFocusSeq()
                }
                return true
            },
            sequenceSnapshot: { seqBox.load() }
        )
        defer { sampler.stop() }
        var prefs = Preferences()
        prefs.useWebRTCSpeechChannel = true
        prefs.allowWebRTCScreen = true
        sampler.onFrame = { _ in true }
        sampler.start(prefs: prefs, allowDirectClicks: false)
        sampler.request(.window)
        try await Task.sleep(for: .milliseconds(250))
        try check(captureCalls.value == 1, "initial .window capture populates LiveSceneSampler cache (got \(captureCalls.value))")

        sampler.request(.speech)
        try await Task.sleep(for: .milliseconds(260))
        try check(captureCalls.value == 2,
                  "benign sequence drift during speech reuse must fall through to fresh capture (got \(captureCalls.value))")
        sampler.stop()

        // Focus failure inside LiveSceneSampler MUST clear VisualSearch RAM OCR cache
        if !hostScreenLocked {
            _ = await VisualSearch.readForCache(
                in: frame1, region: frame1.bounds, timeout: 600, characterBounds: false,
                checkLiveSecureInput: false, sequenceSnapshot: sfSeq, recognizeOverride: { [sampleLine] }
            )
            try check(VisualSearch.cacheStats().entries == 1, "cache seeded before LiveSceneSampler focus failure")
        }
        let failSampler = LiveSceneSampler(
            capture: { _, _, _ in
                try makeObservation(pid: 5151, bundle: "com.apple.TextEdit", windowID: 801, bounds: bounds, image: img1)
            },
            foreground: { surface },
            focusClear: { _ in false },
            sequenceSnapshot: { (5151, 1, 1) }
        )
        defer { failSampler.stop() }
        failSampler.startPrefetch(prefs: prefs)
        failSampler.request(.speech)
        try await Task.sleep(for: .milliseconds(220))
        try check(VisualSearch.cacheStats().entries == 0,
                  "LiveSceneSampler focusClear=false must purge VisualSearch RAM OCR cache")
        failSampler.stop()
    }

    // MARK: - Pillar 4: HyMEM SymbolicEntityIndex (SessionKnowledgeBase)

    private static func test4HyMEMSymbolicEntityGraph() throws -> Double {
        let kb = SessionKnowledgeBase()

        // 4a. Post-sanitization, post-seam, URL-query-param, and `[已隐藏]` / `［已隐藏］` exclusion
        let seamChunks = [
            ScrollChunk(scrollIdx: 0, heading: "Auth", unitBBox: .zero, text: "Token prefix sk-proj-", capturedAt: Date()),
            ScrollChunk(scrollIdx: 1, heading: "Auth", unitBBox: .zero, text: "ABCDEF1234567890abcdef1234567890 and literal ［已隐藏］ and [REDACTED] plus https://github.com/acme/nebula/pull/42?token=secretTok999&api_key=leakXYZ#frag", capturedAt: Date())
        ]
        let pSanitized = kb.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 100,
            windowID: 1,
            windowTitle: "PR #42",
            urlSanitized: "https://github.com/acme/nebula/pull/42?token=secretTok999",
            tier: .scrollOCR,
            scrollScreens: 2,
            headings: ["Auth"],
            verbatimText: "Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload.sig ghp_ABCDEFGHIJKLMNOPQRSTUVWXYZ123456 #42",
            scrollChunks: seamChunks
        )
        let sanitizedEntities = kb.entities(forPageRef: pSanitized.pageRef)
        try check(sanitizedEntities.contains("github.com/acme/nebula"),
                  "sanitized canonical host/path URL (host + <=2 path segments, stripped query/fragment) must be extracted (got \(sanitizedEntities))")
        try check(!sanitizedEntities.contains(where: {
            $0.contains("secrettok") || $0.contains("leakxyz") || $0.contains("api_key")
                || $0.contains("已隐藏") || $0.contains("redacted") || $0.contains("ghp_")
                || $0.contains("sk-proj") || $0.contains("abcdef123456")
        }), "secrets, seam splits, URL query params, and 已隐藏 tags must NEVER enter SymbolicEntityIndex (got \(sanitizedEntities))")

        // 4b. <= 32 entities per page cap
        let manyTokens = (1001...1060).map { "#\($0) WidgetSpec\($0) v1.\($0).0" }.joined(separator: " ")
        let pCapped = kb.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 100,
            windowID: 2,
            windowTitle: "Dense Catalog",
            tier: .ax,
            verbatimText: manyTokens
        )
        try check(kb.entities(forPageRef: pCapped.pageRef).count <= SymbolicEntityIndex.maxEntitiesPerPage,
                  "entities per page must be capped at <= 32 (got \(kb.entities(forPageRef: pCapped.pageRef).count))")

        // 4c. > 8 page hub suppression vs rare 2-page bridge
        let hubKB = SessionKnowledgeBase()
        for idx in 1...10 {
            let extra = (idx <= 2) ? " BridgeToken7741 #7741" : ""
            _ = hubKB.storePage(
                appBundle: "com.google.Chrome",
                appName: "Chrome",
                pid: 200,
                windowID: CGWindowID(idx),
                windowTitle: "Page \(idx)",
                urlSanitized: "https://docs.example.org/p/\(idx)",
                tier: .ax,
                verbatimText: "CommonHubRelease v9.9.9 #9999 content for item \(idx).\(extra)"
            )
        }
        let linkedFromP1 = hubKB.linkedPageRefs(forPageRef: "P1")
        try check(linkedFromP1 == ["P2"],
                  "hub entities in >8 pages must be suppressed; only P2 should link via #7741 (got \(linkedFromP1))")

        // 4d. 1-hop boost strictly < topBM25Score + 2-pass round-robin diversity + [LINKED: ...] <= 120 chars
        let hopKB = SessionKnowledgeBase()
        let p1Chunks: [ScrollChunk] = (0..<4).map { idx in
            let lead = idx == 0 ? "ZephyrCoreLatency ZephyrCoreLatency" : "ZephyrCoreLatency"
            return ScrollChunk(
                scrollIdx: idx,
                heading: "Section \(idx)",
                unitBBox: .zero,
                text: "\(lead) benchmark detail chunk \(idx) referencing #8842 and OrionEngine.",
                capturedAt: Date()
            )
        }
        _ = hopKB.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 300,
            windowID: 10,
            windowTitle: "Latency Report",
            urlSanitized: "https://docs.example.org/latency",
            tier: .scrollOCR,
            scrollScreens: 4,
            verbatimText: p1Chunks.map(\.text).joined(separator: "\n"),
            scrollChunks: p1Chunks
        )
        _ = hopKB.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 300,
            windowID: 11,
            windowTitle: "Root Cause PR",
            urlSanitized: "https://docs.example.org/pr/8842",
            tier: .ax,
            verbatimText: "Pull request #8842 fixes OrionEngine memory stalls and reduces lock contention."
        )
        _ = hopKB.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 300,
            windowID: 12,
            windowTitle: "Followup Notes",
            urlSanitized: "https://docs.example.org/notes",
            tier: .ax,
            verbatimText: "Followup telemetry note confirming ZephyrCoreLatency validation passed in staging build v4.2.1 across all integration checks."
        )
        let recallRes = hopKB.recall(query: "ZephyrCoreLatency", limit: 3)
        try check(!recallRes.hits.isEmpty, "recall must return hits")
        try check(recallRes.hits[0].pageRef == "P1",
                  "exact literal BM25 #1 on P1 must never be displaced by 1-hop boost (got \(recallRes.hits[0].pageRef))")
        let p2Hit = recallRes.hits.first { $0.pageRef == "P2" }
        try check(p2Hit != nil, "1-hop entity bridge #8842 must surface P2 even though P2 omits ZephyrCoreLatency")
        if let p2Hit {
            try check(p2Hit.score < recallRes.hits[0].score,
                      "1-hop boosted score (\(p2Hit.score)) must stay strictly < topBM25Score (\(recallRes.hits[0].score))")
        }
        let uniquePages = Set(recallRes.hits.map(\.pageRef))
        try check(uniquePages.count == 3,
                  "2-pass round-robin diversity must surface all 3 distinct pages instead of 3 chunks from P1 (got \(uniquePages))")
        let linkedLines = recallRes.formattedText
            .split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("[LINKED: ") }
        try check(linkedLines.count == 1 && linkedLines[0].count <= 120,
                  "formattedText must include one [LINKED: ...] line <= 120 chars (got \(linkedLines))")

        // 4e. compactIndexLine default 280 vs maxChars: 400
        let idxKB = SessionKnowledgeBase()
        for i in 1...12 {
            _ = idxKB.storePage(
                appBundle: "com.google.Chrome",
                appName: "Chrome",
                pid: 400,
                windowID: CGWindowID(i),
                windowTitle: "GitHub Repository Issue #\(100 + i) Performance Audit",
                urlSanitized: "https://github.com/acme/project/issues/\(100 + i)",
                tier: .ax,
                verbatimText: "Issue \(100 + i) detailed benchmark body text."
            )
        }
        let line280 = idxKB.compactIndexLine()
        let line400 = idxKB.compactIndexLine(maxChars: 400)
        try check(line280.count <= 280, "default compactIndexLine must stay <= 280 chars (got \(line280.count))")
        try check(line400.count <= 400 && line400.count > line280.count,
                  "compactIndexLine(maxChars: 400) must fit <= 400 and surface more pages than 280 (280=\(line280.count), 400=\(line400.count))")

        // 4f. Replacement pruning, eviction pruning, and clearAll()
        let evictKB = SessionKnowledgeBase(maxPages: 2)
        _ = evictKB.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 500, windowID: 1,
            windowTitle: "Doc A", urlSanitized: "https://example.org/a", tier: .ax,
            verbatimText: "UniqueOldEntity91 #9100"
        )
        _ = evictKB.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 500, windowID: 2,
            windowTitle: "Doc B", urlSanitized: "https://example.org/b", tier: .ax,
            verbatimText: "SharedLink #9100"
        )
        try check(evictKB.linkedPageRefs(forPageRef: "P2").contains("P1"), "P2 initially links to P1 via #9100")
        // Replace P1 without #9100
        _ = evictKB.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 500, windowID: 1,
            windowTitle: "Doc A", urlSanitized: "https://example.org/a", tier: .ax,
            verbatimText: "ReplacedEntity92 #9200",
            replaceExistingForActiveRead: true
        )
        try check(!evictKB.entities(forPageRef: "P1").contains("#9100"), "replacement must prune old entity #9100 from P1")
        try check(!evictKB.linkedPageRefs(forPageRef: "P2").contains("P1"), "replacement must unlink P2 from P1")
        // Evict P2 by adding P3 (maxPages == 2; P1 was just touched so P2 is LRU)
        _ = evictKB.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 500, windowID: 3,
            windowTitle: "Doc C", urlSanitized: "https://example.org/c", tier: .ax,
            verbatimText: "ThirdPage #9300"
        )
        try check(evictKB.entities(forPageRef: "P2").isEmpty, "evicted page P2 must have its entity postings pruned")
        evictKB.clearAll()
        try check(evictKB.entityCount == 0 && evictKB.pageCount == 0, "clearAll() must wipe entity index completely")

        // Benchmark kbRecall64p (64 pages with HyMEM graph enabled)
        let benchKB = SessionKnowledgeBase(maxPages: 64, maxTotalChars: 4_000_000)
        for i in 1...64 {
            let bridge = (i == 17 || i == 42) ? " #6401 NebulaKernel" : ""
            let needle = (i == 17) ? " QuantumExactRecallTarget" : ""
            _ = benchKB.storePage(
                appBundle: "com.google.Chrome",
                appName: "Chrome",
                pid: 600,
                windowID: CGWindowID(i),
                windowTitle: "Doc \(i)",
                urlSanitized: "https://bench.example.org/page/\(i)",
                tier: .ax,
                verbatimText: "Page \(i) telemetry report for service alpha-\(i) v1.\(i).0 latency 12.\(i)ms.\(bridge)\(needle)"
            )
        }
        _ = benchKB.recall(query: "QuantumExactRecallTarget", limit: 5)
        let recallIters = 10
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<recallIters {
            _ = benchKB.recall(query: "QuantumExactRecallTarget", limit: 5)
        }
        return Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 / Double(recallIters)
    }

    // MARK: - Pillar 5: <1ms DraftGroundingVerifier + 250-Row Windowed Tables (DualBrain)

    private static func test5DraftGroundingVerifierAndWindowedTables() throws -> Double {
        let kb = SessionKnowledgeBase()
        let p1 = kb.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 700,
            windowID: 1,
            windowTitle: "Plan A Pricing",
            urlSanitized: "https://example.com/p1",
            tier: .ax,
            verbatimText: "Plan A 价格 ¥199，基础版本 v2.1.0，配送费 50，页面地址 https://example.com/p1。"
        )
        let p2 = kb.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 700,
            windowID: 2,
            windowTitle: "Plan B Pricing",
            urlSanitized: "https://example.com/p2",
            tier: .ax,
            verbatimText: "Plan B 价格 ¥399，企业版本 v3.4.0，限时折扣 10%。"
        )

        // 5a. Leading `i == 0` `P1:` + "A vs B" comparison + Markdown column-header citations catching [SRC_SWAP]
        let leadRes = DraftGroundingVerifier.verify(
            draft: "P1: 售价 ¥399，版本 v2.1.0。",
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(leadRes.stats.srcSwapped == 1 && leadRes.content.contains("[SRC_SWAP]"),
                  "leading `P1:` must catch [SRC_SWAP] for ¥399 (got \(leadRes.stats.summary))")

        let vsRes = DraftGroundingVerifier.verify(
            draft: "方案A [P1] 售价 ¥399 vs 方案B [P2] 售价 ¥199。",
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(vsRes.stats.srcSwapped == 2,
                  "A vs B single-line comparison must catch [SRC_SWAP] on both sides (got \(vsRes.stats.summary))")

        let tableColRes = DraftGroundingVerifier.verify(
            draft: """
            | 指标 | 方案A (P1) | 方案B (P2) |
            | --- | --- | --- |
            | 售价 | ¥399 | ¥199 |
            """,
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(tableColRes.stats.srcSwapped == 2,
                  "Markdown column-header citations (P1)/(P2) must catch [SRC_SWAP] (got \(tableColRes.stats.summary))")

        // 5b. URL path `https://example.com/p1` NOT misparsed as `P1` citation
        let urlPathRes = DraftGroundingVerifier.verify(
            draft: "参考链接 https://example.com/p1 中的升级方案售价 ¥399。",
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(urlPathRes.stats.srcSwapped == 0 && urlPathRes.stats.unverified == 0,
                  "URL path /p1 must NOT be misparsed as [P1] citation causing false SRC_SWAP (got \(urlPathRes.stats.summary))")

        // 5c. Strict numericByCurrency[""] isolation:
        // Reject mixed-currency ¥199 + $399 = 598 & mixed-currency ratio %, while passing same-currency ¥199 + ¥399 = ¥598 & ¥199 + 50 = 249
        let mixedKB = SessionKnowledgeBase()
        let pMixed = mixedKB.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 701,
            windowID: 3,
            windowTitle: "Mixed Currency",
            tier: .ax,
            verbatimText: "国内版定价 ¥199，海外版定价 $399，附加税费 50。"
        )
        let mixedSumRes = DraftGroundingVerifier.verify(
            draft: "两项合计 598。",
            pages: [pMixed],
            outputFormat: "markdown"
        )
        try check(mixedSumRes.stats.unverified == 1,
                  "mixed-currency ¥199 + $399 = 598 MUST be rejected as unverified (got \(mixedSumRes.stats.summary))")

        let mixedPctRes = DraftGroundingVerifier.verify(
            draft: "国内版占比约 49.87%。",
            pages: [pMixed],
            outputFormat: "markdown"
        )
        try check(mixedPctRes.stats.unverified == 1,
                  "mixed-currency percentage ¥199/$399=49.87% MUST be rejected as unverified (got \(mixedPctRes.stats.summary))")

        let sameCurrRes = DraftGroundingVerifier.verify(
            draft: "总价 ¥598（含运费方案合计 249）。",
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(sameCurrRes.stats.unverified == 0 && sameCurrRes.stats.srcSwapped == 0,
                  "same-currency ¥199+¥399=¥598 and ¥199+50=249 must pass verification (got \(sameCurrRes.stats.summary))")

        // 5d. Heading outline `### 1.1` & col-0 `序号` exemptions vs `## 1.5 倍提升` / `## 营收增长 35.2%` NOT exempted
        let exemptRes = DraftGroundingVerifier.verify(
            draft: """
            ### 1.1 价格对比
            | 序号 | 方案 | 价格 |
            | --- | --- | --- |
            | 1 | Plan A | ¥199 |
            | 2 | Plan B | ¥399 |
            | 3 | 合计 | ¥598 |
            """,
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(exemptRes.stats.unverified == 0 && exemptRes.stats.srcSwapped == 0,
                  "heading outline ### 1.1 and col-0 序号 1/2/3 must be exempted (got \(exemptRes.stats.summary))")

        let metricHeadingRes = DraftGroundingVerifier.verify(
            draft: """
            ## 1.5 倍提升
            ## 营收增长 35.2%
            """,
            pages: [p1, p2],
            outputFormat: "markdown"
        )
        try check(metricHeadingRes.stats.unverified >= 2,
                  "metric headings (1.5 倍提升, 35.2%) must NOT be exempted (got \(metricHeadingRes.stats.summary))")

        // 5e. Zero mutation (annotated == false) on `json`, `table`, and `tsv`
        let badJSON = #"{"price": 9999}"#
        let badTable = "| Item | Price |\n| --- | --- |\n| X | ¥9999 |"
        let badTSV = "Item\tPrice\nX\t9999"
        for (fmt, payload) in [("json", badJSON), ("table", badTable), ("tsv", badTSV)] {
            let res = DraftGroundingVerifier.verify(draft: payload, pages: [p1], outputFormat: fmt)
            try check(res.content == payload, "\(fmt) payload must NEVER be mutated")
            try check(!res.stats.annotated && res.stats.hasIssues,
                      "\(fmt) must have annotated==false while still reporting hasIssues==true (got \(res.stats.summary))")
        }
        let mdRes = DraftGroundingVerifier.verify(draft: "价格为 ¥9999。", pages: [p1], outputFormat: "markdown")
        try check(mdRes.stats.annotated && mdRes.content.contains("[UNVERIFIED]"),
                  "markdown format must append advisory [UNVERIFIED] note")

        // 5f. Pipe-less TSV fallback for `outputFormat == "table"`
        let pipeLessTSV = "Product\tTier\tPrice\nAlpha\tPro\t¥199\nBeta\tMax\t¥399"
        let parsedTSVTables = DirectorBrainClient.parseDraftTables(from: pipeLessTSV, outputFormat: "table", sourcePageRef: "P1")
        try check(parsedTSVTables.count == 1 && parsedTSVTables[0].headers == ["Product", "Tier", "Price"] && parsedTSVTables[0].rows.count == 2,
                  "outputFormat == table must preserve pipe-less TSV fallback parsing (got \(parsedTSVTables.count) tables)")

        // 5g. 250-row complete table preservation + query-aware row windowing + tight budget >= 97 (no off-by-one drop, no mid-pipe slice)
        let rows250: [[String]] = (1...250).map { i in
            let tag = (i == 220) ? "QuantumNeedle220" : "SKU-\(i)"
            return ["Row \(i)", tag, "¥\(100 + i)"]
        }
        let bigTable = KBTable(
            id: "T1",
            pageRef: "P1",
            title: "Catalog250",
            headers: ["Idx", "Item", "Price"],
            rows: rows250,
            anchor: nil
        )
        let tableKB = SessionKnowledgeBase()
        let bigTablePage = tableKB.storePage(
            appBundle: "com.google.Chrome",
            appName: "Chrome",
            pid: 702,
            windowID: 9,
            windowTitle: "Big Table",
            tier: .ax,
            verbatimText: "Full catalog overview.",
            tables: [bigTable]
        )
        let fullFormatted = DirectorBrainClient.formatPagesForDrafting([bigTablePage], maxTotalChars: 100_000)
        try check(fullFormatted.contains("| Row 1 |") && fullFormatted.contains("| Row 250 |") && !fullFormatted.contains("仅展示前 64 行"),
                  "250-row table must be preserved completely within 100k budget")

        let windowed = bigTable.toMarkdownWindowed(maxRows: 250, maxChars: 600, query: "QuantumNeedle220")
        try check(windowed.count <= 600, "toMarkdownWindowed must stay within maxChars=600 (got \(windowed.count))")
        try check(windowed.contains("| Idx | Item | Price |") && windowed.contains("QuantumNeedle220"),
                  "query-aware row windowing must keep header and matching row 220")
        for line in windowed.split(separator: "\n").map(String.init) where line.hasPrefix("|") {
            try check(line.hasSuffix("|"), "data row must never be sliced mid-pipe: \(line)")
        }

        // Single-table tight budget >= 97 (must NOT drop off-by-one or slice data row mid-pipe)
        let tinyTable = KBTable(
            id: "T2",
            pageRef: "P1",
            title: "VeryLongTitleExceedingBudget",
            headers: ["K", "V"],
            rows: [["A", "1"], ["B", "2"], ["C", "3"]],
            anchor: nil
        )
        let tightWindow = tinyTable.toMarkdownWindowed(maxRows: 250, maxChars: 97, query: "")
        try check(!tightWindow.isEmpty && tightWindow.count <= 97 && tightWindow.contains("| K | V |"),
                  "tight budget 97 must retain table cleanly without dropping (len=\(tightWindow.count))")
        for line in tightWindow.split(separator: "\n").map(String.init) where line.hasPrefix("|") {
            try check(line.hasSuffix("|"), "tight-budget row must never slice mid-pipe: \(line)")
        }
        let tightPage = tableKB.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 702, windowID: 10,
            windowTitle: "Tight", tier: .ax, verbatimText: "", tables: [tinyTable]
        )
        let tightDraftFormatted = DirectorBrainClient.formatPagesForDrafting([tightPage], maxTotalChars: 260)
        try check(tightDraftFormatted.contains("| K | V |"),
                  "formatPagesForDrafting single-table tight budget (>=97) must retain table without off-by-one drop")

        // Benchmark groundingVerify (<1ms target)
        let benchDraft = """
        ### 1.1 方案汇总
        | 序号 | 方案 (P1) | 对比 (P2) |
        | --- | --- | --- |
        | 1 | ¥199 | ¥399 |
        | 2 | v2.1.0 | v3.4.0 |
        总计 ¥598，含运费 249，参考 https://example.com/p1。
        """
        _ = DraftGroundingVerifier.verify(draft: benchDraft, pages: [p1, p2], outputFormat: "markdown")
        let verifyIters = 50
        let t0 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<verifyIters {
            _ = DraftGroundingVerifier.verify(draft: benchDraft, pages: [p1, p2], outputFormat: "markdown")
        }
        return Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 / Double(verifyIters)
    }

    // MARK: - Pillar 6: PageReader 20-Screen / 128-Row / scroll#0 Pin / file:// AX / Session Helpers

    private static func test6PageReader20Screen128RowScrollZeroPinAndSessionHelpers() throws {
        // 6a. PageReader constants & Rust Core.parse max_screens=20 contract
        try check(PageReader.maxSupportedScreens == 20, "PageReader.maxSupportedScreens must be 20")
        try check(PageReader.defaultCaptureDeadlineMs == 3_200, "PageReader.defaultCaptureDeadlineMs must be 3200")
        try check(PageReader.axMaxTableRows == 128, "PageReader.axMaxTableRows must be 128")
        try check(PageReader.axMaxTableCellIPCCalls == 1_024, "PageReader.axMaxTableCellIPCCalls must be 1024")

        let parsed20 = try Core.parse(#"{"kind":"read_page","mode":"full","max_screens":20}"#)
        try check(parsed20.kind == .readPage && parsed20.maxScreens == 20, "Core.parse must accept max_screens=20")
        var rejected21 = false
        do {
            _ = try Core.parse(#"{"kind":"read_page","mode":"full","max_screens":21}"#)
        } catch {
            rejected21 = true
        }
        try check(rejected21, "Core.parse must reject max_screens=21")

        // 6b. isAXSnapshotSufficient: accept short native file:// docs, reject https:// SPA shells
        let shortFileSnap = PageReader.AXDocumentSnapshot(
            url: URL(string: "file:///Users/demo/spec.txt"),
            title: "spec.txt",
            headings: [],
            text: String(repeating: "Native local document line content. ", count: 5), // ~180 chars >= 120
            tables: [],
            incomplete: false,
            nodeCount: 12
        )
        try check(PageReader.isAXSnapshotSufficient(shortFileSnap, mode: .fullPage),
                  "short native file:// doc (>=120 chars, complete) must be accepted by isAXSnapshotSufficient")

        let spaShellSnap = PageReader.AXDocumentSnapshot(
            url: URL(string: "https://app.example.com/workspace"),
            title: "Dashboard",
            headings: [],
            text: "Home\nSettings\nProfile\nNotifications\nSearch\nHelp\n" + String(repeating: "Nav ", count: 40),
            tables: [],
            incomplete: false,
            nodeCount: 30
        )
        try check(!PageReader.isAXSnapshotSufficient(spaShellSnap, mode: .fullPage),
                  "short https:// SPA chrome shell must be rejected by isAXSnapshotSufficient")

        let richWebSnap = PageReader.AXDocumentSnapshot(
            url: URL(string: "https://docs.example.com/guide"),
            title: "Guide",
            headings: ["Architecture"],
            text: String(repeating: "Detailed technical prose paragraph explaining system design. ", count: 14),
            tables: [],
            incomplete: false,
            nodeCount: 80
        )
        try check(PageReader.isAXSnapshotSufficient(richWebSnap, mode: .fullPage),
                  "substantive https:// prose (>=600 chars + heading) must pass isAXSnapshotSufficient")

        // 6c. packChunksPreservingScrollZeroHeader pins scroll#0 on >48k 20-screen reads
        let chunks20: [ScrollChunk] = (0..<20).map { idx in
            let marker = idx == 0 ? "SCROLL0_PINNED_HEADER_ALPHA" : (idx == 19 ? "SCROLL19_TAIL_OMEGA" : "BODY_CHUNK_\(idx)")
            let filler = String(repeating: "x", count: 3_100)
            return ScrollChunk(
                scrollIdx: idx,
                heading: idx == 0 ? "Main Doc Title" : "Section \(idx)",
                unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                text: "\(marker) \(filler)",
                capturedAt: Date()
            )
        }
        let stitchedOver48k = chunks20.map(\.text).joined(separator: "\n")
        try check(stitchedOver48k.count > SessionKnowledgeBase.defaultMaxCharsPerPage, "fixture must exceed 48k cap")
        let packed = PageReader.packChunksPreservingScrollZeroHeader(
            chunks: chunks20,
            stitchedText: stitchedOver48k,
            titleHint: "Main Doc Title",
            headings: ["Main Doc Title", "Overview"]
        )
        try check(packed.truncated, "over-48k 20-screen read must set truncated=true")
        try check(packed.text.count <= SessionKnowledgeBase.defaultMaxCharsPerPage,
                  "packed text must stay <= 48k (got \(packed.text.count))")
        try check(packed.chunks.first?.scrollIdx == 0, "scroll#0 chunk must remain pinned at index 0")
        try check(packed.text.contains("SCROLL0_PINNED_HEADER_ALPHA") && packed.text.contains("SCROLL19_TAIL_OMEGA"),
                  "packed 20-screen text must preserve BOTH scroll#0 header and scroll#19 tail")

        // 6d. Session read_page & draft_from_memory progress, history formatting, 1-pass self-check bound, and DynamicStepBudget 32->64
        let kb = SessionKnowledgeBase()
        let beforeEmpty = Session.captureReadPageProgressSnapshots(from: kb)

        let p1Initial = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 2,
            verbatimText: "Initial screen content.",
            scrollChunks: [
                ScrollChunk(scrollIdx: 0, heading: "Intro", unitBBox: .zero, text: "Initial screen content.", capturedAt: Date())
            ]
        )
        try check(Session.didReadPageMakeVerifiedProgress(before: beforeEmpty, afterPage: p1Initial),
                  "new P1 page must count as verified progress")

        // No-op identical re-read of P1 must NOT count as verified progress
        let beforeNoop = Session.captureReadPageProgressSnapshots(from: kb)
        let p1Noop = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 2,
            verbatimText: "Initial screen content.",
            scrollChunks: [
                ScrollChunk(scrollIdx: 0, heading: "Intro", unitBBox: .zero, text: "Initial screen content.", capturedAt: Date())
            ],
            replaceExistingForActiveRead: true
        )
        try check(!Session.didReadPageMakeVerifiedProgress(before: beforeNoop, afterPage: p1Noop),
                  "identical no-op re-read of P1 must NOT set verifiedProgressInBurst")

        // Upgraded P1 (more chunks / tables / chars) MUST count as verified progress
        let extraTable = KBTable(id: "T1", pageRef: "P1", title: "Metrics", headers: ["M", "V"], rows: [["RPS", "1200"]], anchor: nil)
        let p1Upgraded = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 5,
            verbatimText: "Initial screen content plus expanded multi-screen details.",
            tables: [extraTable],
            scrollChunks: [
                ScrollChunk(scrollIdx: 0, heading: "Intro", unitBBox: .zero, text: "Initial screen content.", capturedAt: Date()),
                ScrollChunk(scrollIdx: 1, heading: "Metrics", unitBBox: .zero, text: "Expanded multi-screen details.", capturedAt: Date())
            ],
            replaceExistingForActiveRead: true
        )
        let upgradedProgress = Session.didReadPageMakeVerifiedProgress(before: beforeNoop, afterPage: p1Upgraded)
        try check(upgradedProgress, "upgraded P1 with more chunks/tables/chars must count as verified progress")

        // (a) Monotonic high-water-mark anti-gaming: reject `full -> viewport -> full` oscillation & 2-char OCR jitter
        var hwm = Session.captureReadPageProgressSnapshots(from: kb) // already holds p1Upgraded
        let p1ViewportShrink = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 1,
            verbatimText: "Short viewport.",
            scrollChunks: [ScrollChunk(scrollIdx: 0, heading: "Intro", unitBBox: .zero, text: "Short viewport.", capturedAt: Date())],
            replaceExistingForActiveRead: true
        )
        try check(!Session.recordReadPageVerifiedProgress(highWaterMarks: &hwm, afterPage: p1ViewportShrink),
                  "shrinking P1 via viewport read must NOT count as progress")
        let p1OscillatedBack = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 6,
            verbatimText: "Initial screen content plus expanded multi-screen details.!!", // +2 chars jitter only
            tables: [extraTable],
            scrollChunks: [
                ScrollChunk(scrollIdx: 0, heading: "Intro", unitBBox: .zero, text: "Initial screen content.", capturedAt: Date()),
                ScrollChunk(scrollIdx: 1, heading: "Metrics", unitBBox: .zero, text: "Expanded multi-screen details.!!", capturedAt: Date())
            ],
            replaceExistingForActiveRead: true
        )
        try check(!Session.recordReadPageVerifiedProgress(highWaterMarks: &hwm, afterPage: p1OscillatedBack),
                  "monotonic HWM must reject full -> viewport -> full oscillation and 2-char OCR jitter")

        let readResult = PageReader.ReadResult(
            page: p1Upgraded,
            tierUsed: .scrollOCR,
            screensCaptured: 5,
            stoppedReason: "deadline",
            usedFallback: true,
            truncated: true
        )
        let readHistory = Session.formatReadPageHistoryLine(step: 7, result: readResult)
        try check(readHistory.contains("stopped_reason=deadline") && readHistory.contains("truncated=true"),
                  "read_page history line must explicitly include stopped_reason and truncated (got: \(readHistory))")

        // Draft grounding 1-pass self-check tracker + history line + new D# progress
        let badStats = DraftGroundingStats(
            checked: 3, verified: 2, unverified: 1, srcSwapped: 0, exempt: 0,
            elapsedMs: 0.25, annotated: true,
            summary: "grounding: checked=3 verified=2 unverified=1 src_swapped=0 [[UNVERIFIED] ¥999]",
            findings: [DraftGroundingFinding(kind: .unverified, claim: "¥999", citedPageRef: "P1", actualPageRefs: [], lineIndex: 0)]
        )
        var tracker = Session.DraftGroundingSelfCheckTracker()
        let firstHint = tracker.consumeAdvisoryHintIfAllowed(stats: badStats, sourcePageRefs: ["P1", "P2"], outputFormat: "markdown")
        let secondHint = tracker.consumeAdvisoryHintIfAllowed(stats: badStats, sourcePageRefs: ["P2", "P1"], outputFormat: "markdown")
        try check(firstHint && !secondHint,
                  "draft grounding self-check hint must trigger at most once per draft target to prevent loops")
        let cleanHint = tracker.consumeAdvisoryHintIfAllowed(stats: .empty, sourcePageRefs: ["P3"], outputFormat: "markdown")
        try check(!cleanHint, "clean draft without issues must not emit self-check hint")

        var seenDraftIDs = Set<String>()
        var seenDraftSigs = Set<String>()
        let d1 = kb.storeDraft(instruction: "Summarize", sourcePageRefs: ["P1"], outputFormat: "markdown", content: "Summary content.")
        let draftProgress1 = Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenDraftIDs, savedDraft: d1)
        let draftProgressDup = Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenDraftIDs, savedDraft: d1)
        try check(draftProgress1 && !draftProgressDup, "new D# draft sets verified progress once per unique draft ID")

        // (b) 4-arg target-signature anti-gaming: reject identical-target fresh-D# re-drafts, accept upgraded pages / new formats
        var seenSigDraftIDs = Set<String>()
        let dSig1 = kb.storeDraft(instruction: "Compare", sourcePageRefs: ["P1"], outputFormat: "markdown", content: "First draft.")
        let dSig2SameTarget = kb.storeDraft(instruction: "Compare again", sourcePageRefs: ["P1"], outputFormat: "markdown", content: "Second draft.")
        let dSig3JsonFmt = kb.storeDraft(instruction: "Compare JSON", sourcePageRefs: ["P1"], outputFormat: "json", content: "{\"ok\":true}")
        try check(Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenSigDraftIDs, seenTargetSignatures: &seenDraftSigs, savedDraft: dSig1, sourcePages: [p1Upgraded]),
                  "first draft on (P1, markdown) must count as verified progress")
        try check(!Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenSigDraftIDs, seenTargetSignatures: &seenDraftSigs, savedDraft: dSig2SameTarget, sourcePages: [p1Upgraded]),
                  "identical-target fresh-D# re-draft over unchanged P1 must NOT count as verified progress")
        try check(Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenSigDraftIDs, seenTargetSignatures: &seenDraftSigs, savedDraft: dSig3JsonFmt, sourcePages: [p1Upgraded]),
                  "different outputFormat (json) on P1 must count as verified progress")
        let p1FurtherUpgraded = kb.storePage(
            appBundle: "com.google.Chrome", appName: "Chrome", pid: 800, windowID: 1,
            windowTitle: "Report", urlSanitized: "https://example.org/report",
            tier: .scrollOCR, scrollScreens: 8,
            verbatimText: "Initial screen content plus expanded multi-screen details and brand new appendix section with fresh figures.",
            tables: [extraTable],
            replaceExistingForActiveRead: true
        )
        let dSig4UpgradedSrc = kb.storeDraft(instruction: "Compare updated", sourcePageRefs: ["P1"], outputFormat: "markdown", content: "Updated draft.")
        try check(Session.didDraftFromMemoryMakeVerifiedProgress(seenDraftIDs: &seenSigDraftIDs, seenTargetSignatures: &seenDraftSigs, savedDraft: dSig4UpgradedSrc, sourcePages: [p1FurtherUpgraded]),
                  "re-draft over upgraded source page P1 must count as verified progress")

        // (c) Defense-in-depth redaction on groundingStats.summary while keeping `[UNVERIFIED] ¥999` intact
        let secretStats = DraftGroundingStats(
            checked: 2, verified: 0, unverified: 2, srcSwapped: 0, exempt: 0,
            elapsedMs: 0.2, annotated: true,
            summary: "grounding: checked=2 verified=0 unverified=2 src_swapped=0 [[UNVERIFIED] ¥999; [UNVERIFIED] https://x.dev/a?token=secret123 sk-1234567890abcdef]",
            findings: []
        )
        let redactedDraftHistory = Session.formatDraftFromMemoryHistoryLine(
            step: 10,
            draft: d1,
            tableRefNote: "",
            pasteHint: "请使用 paste_text(draft_ref=\"D1\") 粘贴。",
            groundingStats: secretStats,
            emitSelfCheckHint: false
        )
        try check(redactedDraftHistory.contains("[UNVERIFIED] ¥999"),
                  "redaction must preserve benign grounding findings like [UNVERIFIED] ¥999")
        try check(!redactedDraftHistory.contains("secret123") && !redactedDraftHistory.contains("sk-1234567890abcdef"),
                  "groundingStats.summary secrets (?token=secret123 / sk-...) must be redacted (got: \(redactedDraftHistory))")

        let draftHistory1 = Session.formatDraftFromMemoryHistoryLine(
            step: 8,
            draft: d1,
            tableRefNote: "",
            pasteHint: "请使用 paste_text(draft_ref=\"D1\") 粘贴。",
            groundingStats: badStats,
            emitSelfCheckHint: firstHint
        )
        try check(draftHistory1.contains("grounding=\(badStats.summary)") && draftHistory1.contains("至多自检 1 次"),
                  "first draft history must surface groundingStats.summary and 1-pass advisory hint")

        let draftHistory2 = Session.formatDraftFromMemoryHistoryLine(
            step: 9,
            draft: d1,
            tableRefNote: "",
            pasteHint: "请使用 paste_text(draft_ref=\"D1\") 粘贴。",
            groundingStats: badStats,
            emitSelfCheckHint: secondHint
        )
        try check(draftHistory2.contains("grounding=\(badStats.summary)") && !draftHistory2.contains("至多自检 1 次"),
                  "second draft history must still surface groundingStats.summary without repeating self-check hint")

        // DynamicStepBudget 32 -> 64 expansion unlocked by read_page/draft_from_memory progress, blocked on no-op
        var budget = DynamicStepBudget(configuredMaxSteps: 20, isComplexTask: true)
        try check(budget.currentBudget == 32, "ultraFast initial budget starts at 32")
        try check(!budget.tryExpand(currentStep: 30, verifiedProgressInBurst: false, cycleDetected: false, reflectorApproved: true),
                  "no-op re-read (verifiedProgressInBurst == false) must NOT expand budget")
        try check(budget.tryExpand(currentStep: 30, verifiedProgressInBurst: upgradedProgress, cycleDetected: false, reflectorApproved: true),
                  "verified read_page progress must expand budget 32 -> 44")
        try check(budget.tryExpand(currentStep: 42, verifiedProgressInBurst: draftProgress1, cycleDetected: false, reflectorApproved: true),
                  "verified draft_from_memory progress must expand budget 44 -> 56")
        try check(budget.tryExpand(currentStep: 54, verifiedProgressInBurst: true, cycleDetected: false, reflectorApproved: true),
                  "continued verified progress must reach hard ceiling 64")
        try check(budget.currentBudget == 64, "DynamicStepBudget must expand cleanly to 64 (got \(budget.currentBudget))")
    }
}
