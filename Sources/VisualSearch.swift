import AppKit
import Carbon
import CoreGraphics
import CoreText
import Foundation
import Vision

/// Local fallback for an editor without an AX value. Recognition never leaves
/// this process. Return only geometry or the comparison result, not UI text.
enum VisualSearch {
    struct CacheTag: Equatable, Sendable {
        let originID: UInt64
        let sourceImageID: ObjectIdentifier
        let sourceSampleFingerprint: UInt64
        let pid: pid_t
        let windowID: CGWindowID
        let bundle: String
        let globalEpoch: UInt64
        let pidEpoch: UInt64
    }

    struct Line {
        let value:String
        let rect:CGRect
        let confidence:Float
        // Only the transient, foreground annotation request asks for character geometry.
        var candidate: VNRecognizedText? = nil
        // Lightweight provenance set on every cache hit and secondary single-flight waiter (zero CGImage retention).
        var cacheTag: CacheTag? = nil
        var cacheOriginID: UInt64? { cacheTag?.originID }

        func bounds(of range: Range<String.Index>, in display: CGRect) -> CGRect? {
            if range == value.startIndex..<value.endIndex { return rect }
            guard let candidate, candidate.string == value,
                  let box = try? candidate.boundingBox(for: range)?.boundingBox else { return nil }
            return CGRect(x: display.minX + display.width * box.minX, y: display.minY + display.height * (1 - box.maxY),
                          width: display.width * box.width, height: display.height * box.height)
        }
    }
    static func region(around point:CGPoint,in bounds:CGRect)->CGRect {
        CGRect(x:point.x-315,y:point.y-26,width:630,height:52).intersection(bounds)
    }
    static func matches(_ value:String,query:String) -> Bool {
        let cleanup=CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn:"│｜|▏"))
        func collapseHanSpaces(_ text:String)->String {
            var out=""
            out.reserveCapacity(text.count)
            var pendingSpace=""
            var lastNonSpace:UnicodeScalar?
            for scalar in text.unicodeScalars {
                if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    pendingSpace.unicodeScalars.append(scalar)
                } else {
                    if !pendingSpace.isEmpty {
                        let bothHan = (lastNonSpace?.properties.isIdeographic == true) && scalar.properties.isIdeographic
                        if !bothHan { out.append(pendingSpace) }
                        pendingSpace.removeAll(keepingCapacity:true)
                    }
                    out.unicodeScalars.append(scalar)
                    lastNonSpace=scalar
                }
            }
            if !pendingSpace.isEmpty { out.append(pendingSpace) }
            return out
        }
        func normalize(_ text:String)->String {
            collapseHanSpaces(text.trimmingCharacters(in:cleanup).precomposedStringWithCanonicalMapping)
        }
        let expected=normalize(query)
        return !expected.isEmpty && expected==normalize(value)
    }
    private static let recognition=DispatchQueue(label:"com.aircue.mac.local.ocr",qos:.userInitiated)
    private static let preheatQueue=DispatchQueue(label:"com.aircue.mac.local.ocr.preheat",qos:.utility)
    // Vision can spend seconds loading the language model on first use. Get
    // this out of the input and recognition queues so cold model load never
    // causes head-of-line blocking. Render only a small local sample.
    private static let preheat:Void = {
        preheatQueue.async {
            guard let ctx=CGContext(data:nil,width:384,height:96,bitsPerComponent:8,bytesPerRow:0,
                space:CGColorSpaceCreateDeviceGray(),bitmapInfo:CGImageAlphaInfo.none.rawValue) else {return}
            ctx.setFillColor(gray:1,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:384,height:96))
            let sample = NSAttributedString(string:"文字 Aa 123", attributes:[
                NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName("Helvetica" as CFString,40,nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String):CGColor.black])
            ctx.textPosition = CGPoint(x:24,y:28)
            CTLineDraw(CTLineCreateWithAttributedString(sample),ctx)
            guard let image=ctx.makeImage() else {return}
            try? VNImageRequestHandler(cgImage:image,options:[:]).perform([request(height:96)])
        }
    }()
    static func prepare() {_=preheat}
    private static func request(height:CGFloat)->VNRecognizeTextRequest {
        let req=VNRecognizeTextRequest()
        req.recognitionLanguages=["zh-Hans","en-US"]
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection=false
        req.minimumTextHeight=Float(min(0.2,7/height))
        return req
    }
    // MARK: - RAM-Only Privacy-Isolated Full-Viewport OCR Cache

    static let cacheTTL: Duration = .milliseconds(1200)
    private static let maxCacheEntries = 4

    private struct CacheKey: Hashable, Sendable {
        let pid: pid_t
        let windowID: CGWindowID
        let bundle: String
        let winX: Int
        let winY: Int
        let winW: Int
        let winH: Int
        let regionX: Int
        let regionY: Int
        let regionW: Int
        let regionH: Int
        let windowTopologySeq: UInt64
        let focusSeq: UInt64
    }

    private struct CacheEntry {
        let originID: UInt64
        let key: CacheKey
        let sourceImage: CGImage
        let sourceImageID: ObjectIdentifier
        let sourceBounds: CGRect
        let tag: CacheTag
        let taggedLines: [Line]
        let expiresAt: ContinuousClock.Instant
    }

    private final class WaiterState: @unchecked Sendable {
        let id: UInt64
        var continuation: CheckedContinuation<[Line]?, Never>?
        var flight: SharedFlight?
        var finished = false

        init(id: UInt64) {
            self.id = id
        }
    }

    private final class SharedFlight: @unchecked Sendable {
        let key: CacheKey
        let originID: UInt64
        let originWaiterID: UInt64
        let globalEpoch: UInt64
        let pidEpoch: UInt64
        let sourceImage: CGImage
        let sourceImageID: ObjectIdentifier
        let sourceSampleFingerprint: UInt64
        let sourceBounds: CGRect
        let tag: CacheTag
        var waiters: [UInt64: WaiterState] = [:]
        var cancelled = false
        var completed = false

        init(
            key: CacheKey,
            originID: UInt64,
            originWaiterID: UInt64,
            globalEpoch: UInt64,
            pidEpoch: UInt64,
            sourceImage: CGImage,
            sourceSampleFingerprint: UInt64,
            sourceBounds: CGRect
        ) {
            self.key = key
            self.originID = originID
            self.originWaiterID = originWaiterID
            self.globalEpoch = globalEpoch
            self.pidEpoch = pidEpoch
            self.sourceImage = sourceImage
            let imgID = ObjectIdentifier(sourceImage)
            self.sourceImageID = imgID
            self.sourceSampleFingerprint = sourceSampleFingerprint
            self.sourceBounds = sourceBounds
            self.tag = CacheTag(
                originID: originID,
                sourceImageID: imgID,
                sourceSampleFingerprint: sourceSampleFingerprint,
                pid: key.pid,
                windowID: key.windowID,
                bundle: key.bundle,
                globalEpoch: globalEpoch,
                pidEpoch: pidEpoch
            )
        }
    }

    private static let cacheLock = NSLock()
    private static var cacheEntries: [CacheKey: CacheEntry] = [:]
    private static var entriesByOrigin: [UInt64: CacheEntry] = [:]
    private static var inFlightFlights: [CacheKey: SharedFlight] = [:]
    private static var globalCacheEpoch: UInt64 = 0
    private static var pidCacheEpochs: [pid_t: UInt64] = [:]
    private static var nextOriginID: UInt64 = 1
    private static var nextWaiterID: UInt64 = 1
    private static var sweepGeneration: UInt64 = 0
    private static var sweepScheduled = false
    private static let sweepQueue = DispatchQueue(label: "com.aircue.mac.local.ocr.sweep", qos: .utility)
    private static let terminateObserver: NSObjectProtocol = {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: nil
        ) { note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                purgeCache(pid: app.processIdentifier)
            } else {
                clearCache(reason: "app_terminated_unknown_pid")
            }
        }
    }()

    private static func ensureCacheObservers() {
        _ = terminateObserver
    }

    private static func sampleFingerprint(_ sample: [UInt8]) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        let prime: UInt64 = 1_099_511_628_211
        sample.withUnsafeBytes { raw in
            var offset = 0
            let total = raw.count
            while offset + 8 <= total {
                var word: UInt64 = 0
                withUnsafeMutableBytes(of: &word) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + 8)]))
                }
                hash ^= word
                hash &*= prime
                offset += 8
            }
            while offset < total {
                hash ^= UInt64(raw[offset])
                hash &*= prime
                offset += 1
            }
        }
        hash ^= UInt64(sample.count)
        hash &*= prime
        return hash
    }

    private static func scheduleSweepLocked(now: ContinuousClock.Instant = .now) {
        guard !sweepScheduled else { return }
        guard let soonest = cacheEntries.values.map(\.expiresAt).min()
            ?? entriesByOrigin.values.map(\.expiresAt).min() else { return }
        let remaining = now.duration(to: soonest)
        let remainingMs = Int(remaining.components.seconds * 1000)
            + Int(remaining.components.attoseconds / 1_000_000_000_000_000)
        let delayMs = max(50, min(1250, remainingMs + 50))
        sweepScheduled = true
        let gen = sweepGeneration
        sweepQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
            cacheLock.withLock {
                guard sweepGeneration == gen else { return }
                sweepScheduled = false
                let fireNow = ContinuousClock.now
                evictExpiredLocked(now: fireNow)
                scheduleSweepLocked(now: fireNow)
            }
        }
    }

    /// Synchronously clears all RAM-only OCR cache entries and cancels all in-flight shared OCR flights.
    static func clearCache(reason: String = "") {
        _ = reason
        let continuations: [CheckedContinuation<[Line]?, Never>] = cacheLock.withLock {
            globalCacheEpoch &+= 1
            sweepGeneration &+= 1
            sweepScheduled = false
            cacheEntries.removeAll()
            entriesByOrigin.removeAll()
            var pending: [CheckedContinuation<[Line]?, Never>] = []
            for flight in inFlightFlights.values {
                flight.cancelled = true
                flight.completed = true
                for waiter in flight.waiters.values {
                    waiter.finished = true
                    if let cont = waiter.continuation {
                        waiter.continuation = nil
                        pending.append(cont)
                    }
                    waiter.flight = nil
                }
                flight.waiters.removeAll()
            }
            inFlightFlights.removeAll()
            return pending
        }
        for cont in continuations {
            cont.resume(returning: nil)
        }
    }

    /// Purges RAM-only OCR cache entries and in-flight shared OCR flights for a specific PID.
    static func purgeCache(pid: pid_t) {
        if pid <= 0 {
            clearCache(reason: "purge_unknown_pid")
            return
        }
        let continuations: [CheckedContinuation<[Line]?, Never>] = cacheLock.withLock {
            pidCacheEpochs[pid, default: 0] &+= 1
            let staleKeys = cacheEntries.keys.filter { $0.pid == pid }
            for key in staleKeys {
                if let entry = cacheEntries.removeValue(forKey: key) {
                    entriesByOrigin.removeValue(forKey: entry.originID)
                }
            }
            let staleOrigins = entriesByOrigin.values.filter { $0.key.pid == pid }.map(\.originID)
            for originID in staleOrigins {
                entriesByOrigin.removeValue(forKey: originID)
            }
            var pending: [CheckedContinuation<[Line]?, Never>] = []
            let staleFlightKeys = inFlightFlights.keys.filter { $0.pid == pid }
            for key in staleFlightKeys {
                if let flight = inFlightFlights.removeValue(forKey: key) {
                    flight.cancelled = true
                    flight.completed = true
                    for waiter in flight.waiters.values {
                        waiter.finished = true
                        if let cont = waiter.continuation {
                            waiter.continuation = nil
                            pending.append(cont)
                        }
                        waiter.flight = nil
                    }
                    flight.waiters.removeAll()
                }
            }
            return pending
        }
        for cont in continuations {
            cont.resume(returning: nil)
        }
    }

    /// Diagnostic snapshot of live RAM OCR cache entry count and active shared single-flight count.
    static func cacheStats() -> (entries: Int, inFlight: Int) {
        let now = ContinuousClock.now
        return cacheLock.withLock {
            evictExpiredLocked(now: now)
            return (cacheEntries.count, inFlightFlights.count)
        }
    }

    private static func evictExpiredLocked(now: ContinuousClock.Instant) {
        let expiredKeys = cacheEntries.compactMap { $0.value.expiresAt <= now ? $0.key : nil }
        for key in expiredKeys {
            if let entry = cacheEntries.removeValue(forKey: key) {
                entriesByOrigin.removeValue(forKey: entry.originID)
            }
        }
        let expiredOrigins = entriesByOrigin.compactMap { $0.value.expiresAt <= now ? $0.key : nil }
        for originID in expiredOrigins {
            entriesByOrigin.removeValue(forKey: originID)
        }
    }

    private static func isCachePermitted(for frame: Observation, checkLiveSecureInput: Bool) -> Bool {
        guard !AudioInputGuard.shared.isScreenLocked else { return false }
        if TurboPrivacyPolicy.isRuntimeUnrestricted { return true }
        guard !frame.ax.secure, !frame.limitedSharing else { return false }
        return !PrivacySurfacePolicy.isEphemeralOnly(
            frame: frame,
            focusProtected: false,
            checkLiveSecureInput: checkLiveSecureInput
        )
    }

    private static func purgeIfDisallowed(for frame: Observation, checkLiveSecureInput: Bool) {
        if AudioInputGuard.shared.isScreenLocked || (checkLiveSecureInput && TurboPrivacyPolicy.isLiveSecureInputBlocked()) {
            clearCache(reason: "secure_or_locked")
        } else {
            purgeCache(pid: frame.pid)
        }
    }

    static func isFullViewport(region: CGRect, frame: Observation) -> Bool {
        guard !region.isEmpty, !region.isNull, !frame.bounds.isEmpty else { return false }
        let clipped = region.intersection(frame.bounds)
        guard !clipped.isEmpty, !clipped.isNull, clipped.height >= 80 else { return false }
        let viewport = frame.effectiveWindowBounds.intersection(frame.bounds)
        let ref = (viewport.isEmpty || viewport.isNull) ? frame.bounds : viewport
        guard ref.width > 0, ref.height > 0 else { return false }
        return clipped.width >= ref.width * 0.5 && clipped.height >= ref.height * 0.5
    }

    private static func makeCacheKey(
        frame: Observation,
        region: CGRect,
        snapshot: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)
    ) -> CacheKey {
        let win = frame.effectiveWindowBounds
        let clipped = region.intersection(frame.bounds)
        return CacheKey(
            pid: frame.pid,
            windowID: frame.windowID,
            bundle: frame.bundle,
            winX: Int(win.minX.rounded()),
            winY: Int(win.minY.rounded()),
            winW: Int(win.width.rounded()),
            winH: Int(win.height.rounded()),
            regionX: Int(clipped.minX.rounded()),
            regionY: Int(clipped.minY.rounded()),
            regionW: Int(clipped.width.rounded()),
            regionH: Int(clipped.height.rounded()),
            windowTopologySeq: snapshot.windowTopologySeq,
            focusSeq: snapshot.focusSeq
        )
    }

    private static func patch(
        from image: CGImage,
        bounds: CGRect,
        at point: CGPoint,
        matching reference: CGImage
    ) -> [UInt8] {
        guard bounds.width > 0, bounds.height > 0, reference.width > 0, reference.height > 0 else {
            return []
        }
        let dx = (image.width == reference.width) ? CGFloat(1) : CGFloat(image.width) / CGFloat(reference.width)
        let dy = (image.height == reference.height) ? CGFloat(1) : CGFloat(image.height) / CGFloat(reference.height)
        let x = (point.x - bounds.minX) * CGFloat(image.width) / bounds.width
        let y = (point.y - bounds.minY) * CGFloat(image.height) / bounds.height
        let rect = CGRect(x: x - 44 * dx, y: y - 24 * dy, width: 88 * dx, height: 48 * dy).integral
        guard let part = image.cropping(to: rect) else { return [] }
        return (try? Picture.luma(part, width: 88, height: 48)) ?? []
    }

    /// Verifies that a cached OCR line's target local region still matches the live frame via
    /// strict `Picture.samePatch`. Returns `true` immediately for uncached lines (`cacheTag == nil`).
    /// Fails closed (`false`) if privacy fails, a purge occurred, or a cross-`CGImage` entry expired.
    /// Same-`CGImage` hot-prefetched frames survive natural 1.2s TTL eviction only when image identity,
    /// sample fingerprint, surface identity, and global/PID cache epochs all still match.
    static func verifyCachedLinePatch(
        _ line: Line,
        in frame: Observation,
        checkLiveSecureInput: Bool = true
    ) -> Bool {
        guard let tag = line.cacheTag else { return true }
        guard isCachePermitted(for: frame, checkLiveSecureInput: checkLiveSecureInput) else {
            purgeIfDisallowed(for: frame, checkLiveSecureInput: checkLiveSecureInput)
            return false
        }
        let now = ContinuousClock.now
        let snapshot: (entry: CacheEntry?, globalEpoch: UInt64, pidEpoch: UInt64) = cacheLock.withLock {
            evictExpiredLocked(now: now)
            return (
                entriesByOrigin[tag.originID],
                globalCacheEpoch,
                pidCacheEpochs[frame.pid] ?? 0
            )
        }
        let liveImageID = ObjectIdentifier(frame.picture.image)
        if let entry = snapshot.entry {
            guard entry.key.pid == frame.pid,
                  entry.key.windowID == frame.windowID,
                  entry.key.bundle == frame.bundle else { return false }
            // `entry.sourceImage` stays strongly retained while `entry` is alive, so address reuse cannot occur.
            if entry.sourceImageID == liveImageID {
                return true
            }
            let target = line.rect.center
            let oldPatch = patch(from: entry.sourceImage, bounds: entry.sourceBounds, at: target, matching: frame.picture.image)
            let newPatch = frame.picture.patch(target, in: frame.bounds)
            guard !oldPatch.isEmpty, oldPatch.count == newPatch.count else { return false }
            return Picture.samePatch(oldPatch, newPatch, strict: true)
        }
        guard tag.sourceImageID == liveImageID,
              tag.pid == frame.pid,
              tag.windowID == frame.windowID,
              tag.bundle == frame.bundle,
              snapshot.globalEpoch == tag.globalEpoch,
              snapshot.pidEpoch == tag.pidEpoch,
              tag.sourceSampleFingerprint == sampleFingerprint(frame.picture.sample) else {
            return false
        }
        return true
    }

    private static func cancelWaiter(_ waiter: WaiterState) {
        let cont: CheckedContinuation<[Line]?, Never>? = cacheLock.withLock {
            guard !waiter.finished else { return nil }
            waiter.finished = true
            let callback = waiter.continuation
            waiter.continuation = nil
            if let flight = waiter.flight {
                waiter.flight = nil
                flight.waiters.removeValue(forKey: waiter.id)
                if flight.waiters.isEmpty && !flight.completed {
                    flight.cancelled = true
                    if inFlightFlights[flight.key] === flight {
                        inFlightFlights.removeValue(forKey: flight.key)
                    }
                }
            }
            return callback
        }
        cont?.resume(returning: nil)
    }

    private static func finishFlight(
        _ flight: SharedFlight,
        rawResult: [Line]?,
        frame: Observation,
        checkLiveSecureInput: Bool
    ) {
        let privacyOK = rawResult != nil && isCachePermitted(for: frame, checkLiveSecureInput: checkLiveSecureInput)
        if !privacyOK && rawResult != nil {
            purgeIfDisallowed(for: frame, checkLiveSecureInput: checkLiveSecureInput)
        }
        let untagged = (rawResult ?? []).map { line in
            Line(value: line.value, rect: line.rect, confidence: line.confidence, candidate: nil, cacheTag: nil)
        }
        let tagged = untagged.map { line in
            Line(value: line.value, rect: line.rect, confidence: line.confidence, candidate: nil, cacheTag: flight.tag)
        }
        let now = ContinuousClock.now
        let resolutions: [(CheckedContinuation<[Line]?, Never>, [Line]?)] = cacheLock.withLock {
            guard !flight.cancelled, !flight.completed else { return [] }
            flight.completed = true
            if inFlightFlights[flight.key] === flight {
                inFlightFlights.removeValue(forKey: flight.key)
            }
            let canStore = privacyOK
                && flight.globalEpoch == globalCacheEpoch
                && flight.pidEpoch == (pidCacheEpochs[flight.key.pid] ?? 0)
            if canStore {
                evictExpiredLocked(now: now)
                if let old = cacheEntries.removeValue(forKey: flight.key) {
                    entriesByOrigin.removeValue(forKey: old.originID)
                }
                while cacheEntries.count >= maxCacheEntries {
                    guard let oldest = cacheEntries.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key else { break }
                    if let removed = cacheEntries.removeValue(forKey: oldest) {
                        entriesByOrigin.removeValue(forKey: removed.originID)
                    }
                }
                let entry = CacheEntry(
                    originID: flight.originID,
                    key: flight.key,
                    sourceImage: flight.sourceImage,
                    sourceImageID: flight.sourceImageID,
                    sourceBounds: flight.sourceBounds,
                    tag: flight.tag,
                    taggedLines: tagged,
                    expiresAt: now + cacheTTL
                )
                cacheEntries[flight.key] = entry
                entriesByOrigin[flight.originID] = entry
                scheduleSweepLocked(now: now)
            }
            var pairs: [(CheckedContinuation<[Line]?, Never>, [Line]?)] = []
            pairs.reserveCapacity(flight.waiters.count)
            for waiter in flight.waiters.values {
                waiter.finished = true
                waiter.flight = nil
                guard let cont = waiter.continuation else { continue }
                waiter.continuation = nil
                if rawResult == nil || !privacyOK || !canStore {
                    pairs.append((cont, nil))
                } else if waiter.id == flight.originWaiterID {
                    pairs.append((cont, untagged))
                } else {
                    pairs.append((cont, tagged))
                }
            }
            flight.waiters.removeAll()
            return pairs
        }
        for (cont, value) in resolutions {
            cont.resume(returning: value)
        }
    }

    private final class Attempt:@unchecked Sendable {
        private let lock=NSLock()
        private var completion: CheckedContinuation<[Line]?, Never>?
        private var finished = false
        func begin(_ continuation: CheckedContinuation<[Line]?, Never>) -> Bool {
            lock.withLock {
                guard !finished else { return false }
                completion = continuation
                return true
            }
        }
        var pending: Bool { lock.withLock { completion != nil } }
        func finish(_ result: [Line]?) {
            let callback = lock.withLock {
                finished = true
                defer { completion = nil }
                return completion
            }
            callback?.resume(returning: result)
        }
    }
    // A cold Vision request may keep running after the caller no longer
    // needs it. Never block the speech queue or start stale queued requests.
    static func lineCount(in frame:Observation) async -> Int {
        // Diagnostic only. Do not return or persist any recognized strings.
        await lines(in:frame,region:frame.bounds,timeout:2200).count
    }
    // Do not place a full-page read in front of a latency-sensitive editor check.
    private static let annotationQueue = DispatchQueue(label: "com.aircue.mac.circle.ocr", qos: .userInitiated)
    static func lines(in frame:Observation,region:CGRect,timeout:Int=650, characterBounds: Bool = false) async -> [Line] {
        await read(in: frame, region: region, timeout: timeout, characterBounds: characterBounds) ?? []
    }

    // Distinguish an image with no words from an unsuccessful inspection.
    // A failed inspection cannot validate even an icon-only proposal.
    static func annotationLines(in frame: Observation) async -> [Line]? {
        await read(in: frame, region: frame.bounds, timeout: 25_000, characterBounds: true)
    }

    /// Testable entry point exercising the exact production cache & ref-counted single-flight path.
    static func readForCache(
        in frame: Observation,
        region: CGRect,
        timeout: Int = 650,
        characterBounds: Bool = false,
        checkLiveSecureInput: Bool = true,
        sequenceSnapshot: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)? = nil,
        recognizeOverride: (@Sendable () -> [Line]?)? = nil
    ) async -> [Line]? {
        await read(
            in: frame,
            region: region,
            timeout: timeout,
            characterBounds: characterBounds,
            checkLiveSecureInput: checkLiveSecureInput,
            sequenceSnapshot: sequenceSnapshot,
            recognizeOverride: recognizeOverride
        )
    }

    private static func read(
        in frame: Observation,
        region: CGRect,
        timeout: Int,
        characterBounds: Bool,
        checkLiveSecureInput: Bool = true,
        sequenceSnapshot: (frontmostPID: pid_t, windowTopologySeq: UInt64, focusSeq: UInt64)? = nil,
        recognizeOverride: (@Sendable () -> [Line]?)? = nil
    ) async -> [Line]? {
        guard !Task.isCancelled, (TurboPrivacyPolicy.isRuntimeUnrestricted || !frame.ax.secure) else { return nil }
        // `characterBounds == true` ALWAYS bypasses cache so substring boxes stay exact.
        if !characterBounds, isFullViewport(region: region, frame: frame) {
            ensureCacheObservers()
            guard isCachePermitted(for: frame, checkLiveSecureInput: checkLiveSecureInput) else {
                purgeIfDisallowed(for: frame, checkLiveSecureInput: checkLiveSecureInput)
                return nil
            }
            let seq = sequenceSnapshot ?? LiveSurfaceMonitor.shared.sequenceSnapshot()
            let key = makeCacheKey(frame: frame, region: region, snapshot: seq)
            let waiter = WaiterState(id: cacheLock.withLock {
                defer { nextWaiterID &+= 1 }
                return nextWaiterID
            })
            let sourceSampleFP = sampleFingerprint(frame.picture.sample)
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let now = ContinuousClock.now
                    var immediateHit: [Line]? = nil
                    var cancelledEarly = false
                    var startFlight: SharedFlight? = nil
                    cacheLock.withLock {
                        if waiter.finished {
                            cancelledEarly = true
                            return
                        }
                        evictExpiredLocked(now: now)
                        if let entry = cacheEntries[key] {
                            waiter.finished = true
                            immediateHit = entry.taggedLines
                            return
                        }
                        let flight: SharedFlight
                        if let existing = inFlightFlights[key], !existing.cancelled, !existing.completed {
                            flight = existing
                        } else {
                            let originID = nextOriginID
                            nextOriginID &+= 1
                            flight = SharedFlight(
                                key: key,
                                originID: originID,
                                originWaiterID: waiter.id,
                                globalEpoch: globalCacheEpoch,
                                pidEpoch: pidCacheEpochs[key.pid] ?? 0,
                                sourceImage: frame.picture.image,
                                sourceSampleFingerprint: sourceSampleFP,
                                sourceBounds: frame.bounds
                            )
                            inFlightFlights[key] = flight
                            startFlight = flight
                        }
                        waiter.continuation = continuation
                        waiter.flight = flight
                        flight.waiters[waiter.id] = waiter
                    }
                    if cancelledEarly {
                        continuation.resume(returning: nil)
                        return
                    }
                    if let immediateHit {
                        continuation.resume(returning: immediateHit)
                        return
                    }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(timeout)) {
                        cancelWaiter(waiter)
                    }
                    if let flight = startFlight {
                        recognition.async {
                            let stillPending = cacheLock.withLock {
                                !flight.cancelled && !flight.completed && !flight.waiters.isEmpty
                            }
                            guard stillPending else { return }
                            let raw: [Line]?
                            if let recognizeOverride {
                                raw = recognizeOverride()
                            } else {
                                raw = recognize(in: frame, region: region, characterBounds: false) {
                                    cacheLock.withLock {
                                        !flight.cancelled && !flight.completed && !flight.waiters.isEmpty
                                    }
                                }
                            }
                            finishFlight(flight, rawResult: raw, frame: frame, checkLiveSecureInput: checkLiveSecureInput)
                        }
                    }
                }
            } onCancel: {
                cancelWaiter(waiter)
            }
        }
        let job = Attempt()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard job.begin(continuation) else { continuation.resume(returning: nil); return }
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(timeout)) {
                    job.finish(nil)
                }
                let queue = characterBounds ? annotationQueue : recognition
                queue.async {
                    guard job.pending else { return }
                    if let recognizeOverride {
                        job.finish(recognizeOverride())
                    } else {
                        job.finish(recognize(in: frame, region: region, characterBounds: characterBounds, isPending: { job.pending }))
                    }
                }
            }
        } onCancel: { job.finish(nil) }
    }
    private static func recognize(in frame:Observation,region:CGRect, characterBounds: Bool, isPending: () -> Bool) -> [Line]? {
        guard isPending(), (TurboPrivacyPolicy.isRuntimeUnrestricted || !frame.ax.secure), !region.isEmpty, !region.isNull else {return nil}
        let image=frame.picture.image
        let sx=CGFloat(image.width)/frame.bounds.width,sy=CGFloat(image.height)/frame.bounds.height
        let box=CGRect(x:(region.minX-frame.bounds.minX)*sx,y:(region.minY-frame.bounds.minY)*sy,
                       width:region.width*sx,height:region.height*sy).integral
        guard let crop=image.cropping(to:box),crop.width>10,crop.height>8 else {return nil}
        let req=request(height:region.height)
        let handler=VNImageRequestHandler(cgImage:crop,options:[:])
        do {try handler.perform([req])} catch {return nil}
        guard isPending(), let results = req.results else {return nil}
        return results.compactMap { item in
            guard let t=item.topCandidates(1).first,t.confidence>=0.3 else {return nil}
            let r=item.boundingBox
            return Line(value:t.string,rect:CGRect(x:region.minX+region.width*r.minX,
                        y:region.minY+region.height*(1-r.maxY),
                        width:region.width*r.width,height:region.height*r.height),confidence:t.confidence,
                        candidate: characterBounds ? t : nil)
        }
    }
    static func prompt(near point:CGPoint,in frame:Observation) async -> CGRect? {
        let matches=await lines(in:frame,region:region(around:point,in:frame.bounds)).filter {
            abs($0.rect.midY-point.y)<18 && $0.rect.minX<point.x+24 &&
                SearchEvidence.matchesPrompt($0.value)
        }
        return matches.count==1 ? matches[0].rect:nil
    }
    static func activatedPrompt(before:Observation,after:Observation,at point:CGPoint?=nil) async -> CGPoint? {
        let largeTextArea = after.ax.focusedRole == "AXTextArea" && (after.ax.focusedFrame?.height ?? 999) > 120
        guard before.pid==after.pid,before.windowID==after.windowID,
              before.bounds.close(to:after.bounds,tolerance:1),
              !largeTextArea,(TurboPrivacyPolicy.isRuntimeUnrestricted || after.ax.focusedRole != "AXSecureTextField") else {return nil}
        let prior:CGRect?
        if let point {
            prior=await prompt(near:point,in:before)
        } else {
            let band=CGRect(x:before.bounds.minX,y:before.bounds.minY,width:before.bounds.width,
                            height:min(before.bounds.height,200))
            let prompts=await lines(in:before,region:band).filter{SearchEvidence.matchesPrompt($0.value)}
            prior=prompts.count==1 ? prompts.first?.rect:nil
        }
        guard let rect=prior else {return nil}
        let focus=rect.center
        let lhs=before.picture.patch(focus,in:before.bounds)
        let rhs=after.picture.patch(focus,in:after.bounds)
        guard !lhs.isEmpty,lhs.count==rhs.count,Core.change(lhs,rhs)>0.012 else {return nil}
        let vicinity=await lines(in:after,region:region(around:focus,in:after.bounds))
        guard !vicinity.contains(where:{$0.rect.intersects(rect.insetBy(dx:-3,dy:0)) && $0.value.count>1}) else {return nil}
        if let input=after.ax.focusedFrame,["AXTextField","AXSearchField","AXComboBox","AXTextArea"].contains(after.ax.focusedRole),
           !input.insetBy(dx:-3,dy:-3).contains(focus) {return nil}
        return focus
    }

    static func contains(_ query:String,near point:CGPoint,in frame:Observation,inside area:CGRect?=nil) async -> Bool {
        let scope=region(around:point,in:frame.bounds).intersection(area ?? frame.bounds)
        let candidates=await lines(in:frame,region:scope).filter {
            abs($0.rect.midY-point.y)<min(18,area==nil ? 18:12) && $0.confidence>=0.5 &&
                matches($0.value,query:query)
        }
        if area != nil {
            // A result or suggestion in another row is not an input receipt.
            guard candidates.count==1,let line=candidates.first else {return false}
            return line.rect.insetBy(dx:-24,dy:-6).contains(point)
        }
        return !candidates.isEmpty
    }
}
