import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import Vision

// MARK: - Shared 2D Layout & Table Geometry Extractor

enum PageLayoutExtractor {
    struct Result: Sendable {
        let verbatimText: String
        let headings: [String]
        let tables: [KBTable]
        let anchors: [EvidenceAnchor]
    }

    /// Reconstructs reading-order text, typographic headings, and 2D tables via geometry clustering:
    /// - Y row clustering: `abs(midY - rowMidY) <= 0.45 * medianH`
    /// - X column binning across runs of `>= 3` multi-token rows into `>= 2` consistent columns.
    static func reconstruct(
        from lines: [VisualSearch.Line],
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        bounds: CGRect,
        scrollIdx: Int = 0,
        tableIDStart: Int = 1
    ) -> Result {
        let usable = lines.filter {
            $0.confidence >= 0.3 && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !usable.isEmpty else {
            return Result(verbatimText: "", headings: [], tables: [], anchors: [])
        }
        let safeW = max(1.0, bounds.width)
        let safeH = max(1.0, bounds.height)

        let heights = usable.map { max(1.0, $0.rect.height) }.sorted()
        let medianH = heights[heights.count / 2]
        let rowTolerance = max(3.0, medianH * 0.45)

        // 1. Cluster lines into visual rows sorted top-to-bottom (Quartz minY ascending).
        let sortedByY = usable.sorted { lhs, rhs in
            if abs(lhs.rect.midY - rhs.rect.midY) > rowTolerance {
                return lhs.rect.midY < rhs.rect.midY
            }
            return lhs.rect.minX < rhs.rect.minX
        }
        var rows: [[VisualSearch.Line]] = []
        var rowMidYs: [CGFloat] = []
        for item in sortedByY {
            if let lastMid = rowMidYs.last, abs(item.rect.midY - lastMid) <= rowTolerance {
                let idx = rows.count - 1
                rows[idx].append(item)
                let count = CGFloat(rows[idx].count)
                rowMidYs[idx] = (lastMid * (count - 1) + item.rect.midY) / count
            } else {
                rows.append([item])
                rowMidYs.append(item.rect.midY)
            }
        }
        for i in rows.indices {
            rows[i].sort { $0.rect.minX < $1.rect.minX }
        }

        // 2. Identify headings and reading-order text lines.
        var textLines: [String] = []
        var headings: [String] = []
        var anchors: [EvidenceAnchor] = []
        var currentHeading = ""

        for row in rows {
            let rowText = row.map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "  ")
            guard !rowText.isEmpty else { continue }
            textLines.append(rowText)

            let maxRowH = row.map(\.rect.height).max() ?? medianH
            let unionRect = row.reduce(row[0].rect) { $0.union($1.rect) }
            if row.count <= 2 && isHeadingLike(text: rowText, height: maxRowH, medianHeight: medianH) {
                if !headings.contains(rowText) {
                    headings.append(rowText)
                }
                currentHeading = rowText
                anchors.append(EvidenceAnchor(
                    pageRef: pageRef,
                    pid: pid,
                    windowID: windowID,
                    scrollIdx: scrollIdx,
                    heading: rowText,
                    unitBBox: unitRect(unionRect, in: bounds, safeW: safeW, safeH: safeH)
                ))
            }
        }

        if anchors.isEmpty, let first = rows.first?.first {
            let unionRect = rows.flatMap { $0 }.reduce(first.rect) { $0.union($1.rect) }
            anchors.append(EvidenceAnchor(
                pageRef: pageRef,
                pid: pid,
                windowID: windowID,
                scrollIdx: scrollIdx,
                heading: currentHeading,
                unitBBox: unitRect(unionRect, in: bounds, safeW: safeW, safeH: safeH)
            ))
        }

        // 3. Detect 2D tables from contiguous runs of >= 3 multi-token rows with consistent X column bins.
        let binTolerance = max(18.0, safeW * 0.035)
        var tables: [KBTable] = []
        var nextTID = max(1, tableIDStart)
        var rowIdx = 0
        var headingBeforeTable = ""

        while rowIdx < rows.count {
            let row = rows[rowIdx]
            let rowJoined = row.map { $0.value.trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: " ")
            if row.count <= 2 && isHeadingLike(text: rowJoined, height: row.map(\.rect.height).max() ?? medianH, medianHeight: medianH) {
                headingBeforeTable = rowJoined
            }

            guard row.count >= 2 else {
                rowIdx += 1
                continue
            }
            let runStart = rowIdx
            while rowIdx < rows.count && rows[rowIdx].count >= 2 {
                rowIdx += 1
            }
            let run = Array(rows[runStart..<rowIdx])
            guard run.count >= 3 else { continue }

            if let extracted = extractTableFromRun(
                run: run,
                binTolerance: binTolerance,
                tableID: "T\(nextTID)",
                pageRef: pageRef,
                title: headingBeforeTable,
                pid: pid,
                windowID: windowID,
                bounds: bounds,
                safeW: safeW,
                safeH: safeH,
                scrollIdx: scrollIdx
            ) {
                tables.append(extracted)
                if let a = extracted.anchor { anchors.append(a) }
                nextTID += 1
            }
        }

        return Result(
            verbatimText: textLines.joined(separator: "\n"),
            headings: headings,
            tables: tables,
            anchors: anchors
        )
    }

    static func isHeadingLike(text: String, height: CGFloat, medianHeight: CGFloat) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 96 else { return false }
        guard height >= max(12.0, medianHeight * 1.28) else { return false }
        if trimmed.hasSuffix("。") || trimmed.hasSuffix(";") || trimmed.hasSuffix("；") { return false }
        return true
    }

    private static func extractTableFromRun(
        run: [[VisualSearch.Line]],
        binTolerance: CGFloat,
        tableID: String,
        pageRef: String,
        title: String,
        pid: pid_t,
        windowID: CGWindowID,
        bounds: CGRect,
        safeW: CGFloat,
        safeH: CGFloat,
        scrollIdx: Int
    ) -> KBTable? {
        // Build X column bins from cell left edges (`minX`).
        var bins: [CGFloat] = []
        let allStarts = run.flatMap { $0.map(\.rect.minX) }.sorted()
        for x in allStarts {
            if let lastIdx = bins.indices.last, abs(x - bins[lastIdx]) <= binTolerance {
                bins[lastIdx] = (bins[lastIdx] + x) * 0.5
            } else {
                bins.append(x)
            }
        }
        guard bins.count >= 2, bins.count <= 16 else { return nil }

        // Assign cells to nearest bin; verify >= 3 rows occupy >= 2 distinct columns.
        var matrix: [[String]] = []
        var multiColRows = 0
        var occupiedBins = Set<Int>()
        for row in run {
            var cells = Array(repeating: "", count: bins.count)
            for item in row {
                let nearest = bins.indices.min(by: { abs(bins[$0] - item.rect.minX) < abs(bins[$1] - item.rect.minX) }) ?? 0
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if cells[nearest].isEmpty {
                    cells[nearest] = text
                } else {
                    cells[nearest] += " " + text
                }
            }
            let nonEmptyCols = cells.indices.filter { !cells[$0].isEmpty }
            if nonEmptyCols.count >= 2 {
                multiColRows += 1
                occupiedBins.formUnion(nonEmptyCols)
            }
            matrix.append(cells)
        }
        guard multiColRows >= 3, occupiedBins.count >= 2 else { return nil }

        // Compact unused bins so output tables remain tight.
        let keptCols = occupiedBins.sorted()
        let compacted = matrix.map { row in keptCols.map { row[$0] } }
        let headers = compacted[0]
        let bodyRows = Array(compacted.dropFirst())
        guard !bodyRows.isEmpty else { return nil }

        let allItems = run.flatMap { $0 }
        let bbox = allItems.dropFirst().reduce(allItems[0].rect) { $0.union($1.rect) }
        let anchor = EvidenceAnchor(
            pageRef: pageRef,
            pid: pid,
            windowID: windowID,
            scrollIdx: scrollIdx,
            heading: title,
            unitBBox: unitRect(bbox, in: bounds, safeW: safeW, safeH: safeH)
        )
        return KBTable(id: tableID, pageRef: pageRef, title: title, headers: headers, rows: bodyRows, anchor: anchor)
    }

    private static func unitRect(_ rect: CGRect, in bounds: CGRect, safeW: CGFloat, safeH: CGFloat) -> CGRect {
        CGRect(
            x: max(0.0, min(1.0, (rect.minX - bounds.minX) / safeW)),
            y: max(0.0, min(1.0, (rect.minY - bounds.minY) / safeH)),
            width: max(0.0, min(1.0, rect.width / safeW)),
            height: max(0.0, min(1.0, rect.height / safeH))
        )
    }
}

// MARK: - Background Passive OCR & Light AX Harvester (0ms Foreground Cost)

/// Single-slot coalescing background harvester on a dedicated `.utility` queue.
/// NEVER shares `VisualSearch`'s `.userInitiated` queue so foreground click alignment is never head-of-line blocked.
final class PageHarvester: @unchecked Sendable {
    private struct PendingJob: @unchecked Sendable {
        let seq: UInt64
        let epoch: UInt64
        let pid: pid_t
        let bundle: String
        let appName: String
        let windowID: CGWindowID
        let windowTitle: String
        let bounds: CGRect
        let scrollIdx: Int
        let capturedAt: Date
        let image: CGImage
    }

    private let knowledgeBase: SessionKnowledgeBase
    private let ocrQueue = DispatchQueue(label: "com.aircue.mac.kb.ocr", qos: .utility)
    private let lock = NSLock()
    private var latestSurfaceSeq: UInt64 = 0
    private var cancelledEpoch: UInt64 = 0
    private var pendingJob: PendingJob?
    private var isWorkerRunning = false

    init(knowledgeBase: SessionKnowledgeBase) {
        self.knowledgeBase = knowledgeBase
    }

    /// Reuses raw unclipped `[VisualSearch.Line]` already computed by `ClickAlignment` (`0ms` extra ANE work).
    func ingestRawLines(
        lines: [VisualSearch.Line],
        frame: Observation,
        scrollIdx: Int = 0,
        checkLiveSecureInput: Bool = true
    ) {
        guard !lines.isEmpty,
              !frame.ax.secure,
              !frame.limitedSharing,
              !PrivacySurfacePolicy.isEphemeralOnly(frame: frame, checkLiveSecureInput: checkLiveSecureInput) else {
            return
        }
        let bounds = frame.bounds
        guard bounds.width > 10, bounds.height > 10 else { return }

        let pageRefHint = knowledgeBase.reservePageRefForSurface(
            appBundle: frame.bundle,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            urlSanitized: nil
        )
        let extracted = PageLayoutExtractor.reconstruct(
            from: lines,
            pageRef: pageRefHint,
            pid: frame.pid,
            windowID: frame.windowID,
            bounds: bounds,
            scrollIdx: scrollIdx,
            tableIDStart: knowledgeBase.nextTableIDHint()
        )
        guard !extracted.verbatimText.isEmpty else { return }
        let chunk = ScrollChunk(
            scrollIdx: scrollIdx,
            heading: extracted.headings.first ?? "",
            unitBBox: extracted.anchors.first?.unitBBox ?? CGRect(x: 0, y: 0, width: 1, height: 1),
            text: extracted.verbatimText,
            capturedAt: frame.captured
        )
        knowledgeBase.storePage(
            appBundle: frame.bundle,
            appName: frame.name,
            pid: frame.pid,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            urlSanitized: nil,
            tier: .passiveOCR,
            scrollScreens: 1,
            headings: extracted.headings,
            verbatimText: extracted.verbatimText,
            tables: extracted.tables,
            scrollChunks: [chunk],
            anchors: extracted.anchors,
            capturedAt: frame.captured
        )
    }

    /// Coalesces background ANE Vision OCR + light AX heading/URL grab (`<= 30ms`) on `.utility` queue.
    func harvestFrameInBackground(frame: Observation, cgImage: CGImage?, scrollIdx: Int = 0) {
        guard !frame.ax.secure,
              !frame.limitedSharing,
              !PrivacySurfacePolicy.isEphemeralOnly(frame: frame) else {
            return
        }
        let bounds = frame.bounds
        guard bounds.width > 10, bounds.height > 10 else { return }
        let image = cgImage ?? frame.picture.image
        guard image.width > 16, image.height > 16 else { return }

        let shouldStartWorker: Bool = lock.withLock {
            latestSurfaceSeq &+= 1
            pendingJob = PendingJob(
                seq: latestSurfaceSeq,
                epoch: cancelledEpoch,
                pid: frame.pid,
                bundle: frame.bundle,
                appName: frame.name,
                windowID: frame.windowID,
                windowTitle: frame.ax.windowTitle,
                bounds: bounds,
                scrollIdx: scrollIdx,
                capturedAt: frame.captured,
                image: image
            )
            if isWorkerRunning { return false }
            isWorkerRunning = true
            return true
        }
        if shouldStartWorker {
            ocrQueue.async { [weak self] in
                self?.drainLoop()
            }
        }
    }

    func cancelAll() {
        lock.withLock {
            cancelledEpoch &+= 1
            latestSurfaceSeq &+= 1
            pendingJob = nil
        }
    }

    private func drainLoop() {
        while true {
            let job: PendingJob? = lock.withLock {
                guard let next = pendingJob else {
                    isWorkerRunning = false
                    return nil
                }
                pendingJob = nil
                return next
            }
            guard let job else { return }
            guard isCurrent(job) else { continue }

            // Light AX title/URL/heading grab (hard cap <= 30ms)
            let lightAX = PageReader.lightAXMetadata(pid: job.pid, timeoutSeconds: 0.025, hardDeadlineMs: 30)
            guard isCurrent(job) else { continue }

            let recognized = PageReader.recognizeCGImage(job.image, bounds: job.bounds)
            guard isCurrent(job), !recognized.isEmpty else { continue }

            let effectiveTitle = lightAX.title.isEmpty ? job.windowTitle : lightAX.title
            guard !PrivacySurfacePolicy.isEphemeralOnly(
                bundle: job.bundle,
                windowTitle: effectiveTitle,
                checkLiveSecureInput: true
            ) else {
                continue
            }
            let cleanURL = SessionKnowledgeBase.sanitizeURL(lightAX.url?.absoluteString)
            let pageRefHint = knowledgeBase.reservePageRefForSurface(
                appBundle: job.bundle,
                windowID: job.windowID,
                windowTitle: effectiveTitle,
                urlSanitized: cleanURL
            )
            let extracted = PageLayoutExtractor.reconstruct(
                from: recognized,
                pageRef: pageRefHint,
                pid: job.pid,
                windowID: job.windowID,
                bounds: job.bounds,
                scrollIdx: job.scrollIdx,
                tableIDStart: knowledgeBase.nextTableIDHint()
            )
            guard !extracted.verbatimText.isEmpty, isCurrent(job) else { continue }

            let headings = lightAX.headings.isEmpty ? extracted.headings : (lightAX.headings + extracted.headings.filter { !lightAX.headings.contains($0) })
            let chunk = ScrollChunk(
                scrollIdx: job.scrollIdx,
                heading: headings.first ?? "",
                unitBBox: extracted.anchors.first?.unitBBox ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                text: extracted.verbatimText,
                capturedAt: job.capturedAt
            )
            knowledgeBase.storePage(
                appBundle: job.bundle,
                appName: job.appName,
                pid: job.pid,
                windowID: job.windowID,
                windowTitle: effectiveTitle,
                urlSanitized: cleanURL,
                tier: .passiveOCR,
                scrollScreens: 1,
                headings: headings,
                verbatimText: extracted.verbatimText,
                tables: extracted.tables,
                scrollChunks: [chunk],
                anchors: extracted.anchors,
                capturedAt: job.capturedAt
            )
        }
    }

    private func isCurrent(_ job: PendingJob) -> Bool {
        lock.withLock {
            job.epoch == cancelledEpoch && job.seq == latestSurfaceSeq
        }
    }
}

// MARK: - Zero-Modal 3-Tier PageReader (AX -> Public HTML -> Burst Scroll + ANE OCR)

private final class SameHostNonLoginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirectCounts: [Int: Int] = [:]
    private let maxRedirects = 3

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let originalHost = task.originalRequest?.url?.host?.lowercased(),
              let targetURL = request.url,
              let targetHost = targetURL.host?.lowercased() else {
            completionHandler(nil)
            return
        }
        let hops = lock.withLock {
            let next = (redirectCounts[task.taskIdentifier] ?? 0) + 1
            redirectCounts[task.taskIdentifier] = next
            return next
        }
        guard hops <= maxRedirects,
              targetHost == originalHost,
              PageReader.isAllowedPublicURL(targetURL),
              !PageReader.isLoginLikePath(targetURL.path) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        _ = lock.withLock {
            redirectCounts.removeValue(forKey: task.taskIdentifier)
        }
    }
}

/// Zero-Modal 3-Tier active page reader (`read_page`) with zero AppleScript / AppleEvents.
/// - Tier 1 (`~20–50ms`): Bounded AX document & table walker (`kAXRowsAttribute` `0..<64`, never unbounded children).
/// - Tier 2 (`~150–300ms`): Ephemeral unauthenticated public `http`/`https` HTML + `<table>` extractor.
/// - Tier 3 (`~1.3s` for 8–10 screens): High-speed local burst scroll (`-78%`, `65ms` VSync) + pipelined ANE OCR (`maxConcurrent = 2`).
struct PageReader: @unchecked Sendable {
    enum Mode: String, Sendable {
        case viewport
        case fullPage = "full_page"
    }

    struct LightAXMetadata: Sendable {
        let title: String
        let url: URL?
        let headings: [String]
    }

    struct AXDocumentSnapshot: Sendable {
        let url: URL?
        let title: String
        let headings: [String]
        let text: String
        let tables: [KBTable]
        let incomplete: Bool
        let nodeCount: Int
    }

    struct ReadResult: Sendable {
        let page: KBPage
        let tierUsed: PageReadTier
        let screensCaptured: Int
        let stoppedReason: String
        let usedFallback: Bool
    }

    struct ParsedHTML: Sendable {
        let title: String
        let headings: [String]
        let tables: [KBTable]
        let text: String
    }

    private static let defaultHTTPDelegate = SameHostNonLoginRedirectDelegate()
    private static let defaultHTTPSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 1.5
        config.timeoutIntervalForResource = 1.5
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config, delegate: defaultHTTPDelegate, delegateQueue: nil)
    }()

    private static let tier3OCRQueue = DispatchQueue(
        label: "com.aircue.mac.pagereader.ocr",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private static let loginPathMarkers: [String] = [
        "/login", "/signin", "/sign-in", "/auth/", "/oauth", "/sso", "/account/login", "/passport", "/verify"
    ]

    let knowledgeBase: SessionKnowledgeBase
    let axTimeoutSeconds: TimeInterval
    let axHardDeadlineMs: Int
    let axMaxNodes: Int
    let axMaxDepth: Int
    let maxHTMLBytes: Int
    let httpSession: URLSession

    init(
        knowledgeBase: SessionKnowledgeBase,
        axTimeoutSeconds: TimeInterval = 0.045,
        axHardDeadlineMs: Int = 55,
        axMaxNodes: Int = 450,
        axMaxDepth: Int = 24,
        maxHTMLBytes: Int = 1_500_000,
        httpSession: URLSession? = nil
    ) {
        self.knowledgeBase = knowledgeBase
        self.axTimeoutSeconds = axTimeoutSeconds
        self.axHardDeadlineMs = axHardDeadlineMs
        self.axMaxNodes = axMaxNodes
        self.axMaxDepth = axMaxDepth
        self.maxHTMLBytes = maxHTMLBytes
        self.httpSession = httpSession ?? Self.defaultHTTPSession
    }

    // MARK: - Privacy Pre-Gate

    static func isBlocked(frame: Observation) -> Bool {
        PrivacySurfacePolicy.isEphemeralOnly(frame: frame)
            || frame.ax.secure
            || frame.limitedSharing
            || IsSecureEventInputEnabled()
    }

    // MARK: - Unified 3-Tier Orchestrator

    func readPage(
        frame: Observation,
        mode: Mode = .fullPage,
        maxScreens: Int = 8,
        scrollProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil,
        captureScreen: (@Sendable () async throws -> (CGImage, [UInt8], CGRect))? = nil,
        scrollDown: (@Sendable (Int32) async throws -> Void)? = nil
    ) async throws -> ReadResult {
        guard !Self.isBlocked(frame: frame) else {
            throw DiveError("当前窗口处于隐私或受保护输入状态，已阻止读取页面内容。")
        }
        try Task.checkCancellation()

        let pageRefHint = knowledgeBase.reservePageRefForSurface(
            appBundle: frame.bundle,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            urlSanitized: nil
        )

        // Tier 1: Bounded deep AX document & table walk (~20-50ms)
        let axSnap = readAXDocument(
            pid: frame.pid,
            bounds: frame.effectiveWindowBounds,
            pageRef: pageRefHint,
            windowID: frame.windowID
        )
        let axURLSanitized = SessionKnowledgeBase.sanitizeURL(axSnap.url?.absoluteString)
        let axSufficient = mode == .viewport || (!axSnap.incomplete && (axSnap.text.count >= 120 || !axSnap.tables.isEmpty))
        if axSufficient && (!axSnap.text.isEmpty || !axSnap.tables.isEmpty) {
            let chunk = ScrollChunk(
                scrollIdx: 0,
                heading: axSnap.headings.first ?? "",
                unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                text: axSnap.text,
                capturedAt: Date()
            )
            let anchor = EvidenceAnchor(
                pageRef: pageRefHint,
                pid: frame.pid,
                windowID: frame.windowID,
                scrollIdx: 0,
                heading: axSnap.headings.first ?? "",
                unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1)
            )
            let page = knowledgeBase.storePage(
                appBundle: frame.bundle,
                appName: frame.name,
                pid: frame.pid,
                windowID: frame.windowID,
                windowTitle: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
                urlSanitized: axURLSanitized,
                tier: .ax,
                scrollScreens: 1,
                headings: axSnap.headings,
                verbatimText: axSnap.text,
                tables: axSnap.tables,
                scrollChunks: axSnap.text.isEmpty ? [] : [chunk],
                anchors: [anchor],
                replaceExistingForActiveRead: true
            )
            return ReadResult(page: page, tierUsed: .ax, screensCaptured: 1, stoppedReason: "ax_sufficient", usedFallback: false)
        }

        // Tier 2: Public unauthenticated HTML + <table> extractor (~150-300ms)
        if let rawURL = axSnap.url, Self.isAllowedPublicURL(rawURL) {
            try Task.checkCancellation()
            if let parsed = await fetchAndExtractHTML(
                url: rawURL,
                tier1Title: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
                tier1Headings: axSnap.headings,
                pageRef: pageRefHint,
                pid: frame.pid,
                windowID: frame.windowID
            ) {
                let effectiveTitle = parsed.title.isEmpty ? (axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title) : parsed.title
                let chunk = ScrollChunk(
                    scrollIdx: 0,
                    heading: parsed.headings.first ?? "",
                    unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                    text: parsed.text,
                    capturedAt: Date()
                )
                let anchor = EvidenceAnchor(
                    pageRef: pageRefHint,
                    pid: frame.pid,
                    windowID: frame.windowID,
                    scrollIdx: 0,
                    heading: parsed.headings.first ?? "",
                    unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1)
                )
                let page = knowledgeBase.storePage(
                    appBundle: frame.bundle,
                    appName: frame.name,
                    pid: frame.pid,
                    windowID: frame.windowID,
                    windowTitle: effectiveTitle,
                    urlSanitized: axURLSanitized,
                    tier: .http,
                    scrollScreens: 1,
                    headings: parsed.headings,
                    verbatimText: parsed.text,
                    tables: parsed.tables,
                    scrollChunks: [chunk],
                    anchors: [anchor],
                    replaceExistingForActiveRead: true
                )
                return ReadResult(page: page, tierUsed: .http, screensCaptured: 1, stoppedReason: "http_extracted", usedFallback: true)
            }
        }

        // Tier 3: Burst Scroll + Pipelined ANE Vision OCR (~1.3s for 8-10 screens)
        let cappedScreens = min(max(1, maxScreens), 12)
        if let captureScreen, let scrollDown, mode == .fullPage {
            return try await readByScrollOCR(
                frame: frame,
                titleHint: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
                urlSanitized: axURLSanitized,
                pageRefHint: pageRefHint,
                maxScreens: cappedScreens,
                scrollProgress: scrollProgress,
                captureScreen: captureScreen,
                scrollDown: scrollDown
            )
        }

        // Viewport-only fallback when AX was empty/insufficient: OCR current frame without scrolling.
        let recognized = Self.recognizeCGImage(frame.picture.image, bounds: frame.bounds)
        let layout = PageLayoutExtractor.reconstruct(
            from: recognized,
            pageRef: pageRefHint,
            pid: frame.pid,
            windowID: frame.windowID,
            bounds: frame.bounds,
            scrollIdx: 0,
            tableIDStart: knowledgeBase.nextTableIDHint()
        )
        let mergedText = layout.verbatimText.isEmpty ? axSnap.text : layout.verbatimText
        let mergedHeadings = layout.headings.isEmpty ? axSnap.headings : layout.headings
        let mergedTables = layout.tables.isEmpty ? axSnap.tables : layout.tables
        let chunk = ScrollChunk(
            scrollIdx: 0,
            heading: mergedHeadings.first ?? "",
            unitBBox: layout.anchors.first?.unitBBox ?? CGRect(x: 0, y: 0, width: 1, height: 1),
            text: mergedText,
            capturedAt: Date()
        )
        let page = knowledgeBase.storePage(
            appBundle: frame.bundle,
            appName: frame.name,
            pid: frame.pid,
            windowID: frame.windowID,
            windowTitle: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
            urlSanitized: axURLSanitized,
            tier: .scrollOCR,
            scrollScreens: 1,
            headings: mergedHeadings,
            verbatimText: mergedText,
            tables: mergedTables,
            scrollChunks: mergedText.isEmpty ? [] : [chunk],
            anchors: layout.anchors,
            replaceExistingForActiveRead: true
        )
        return ReadResult(page: page, tierUsed: .scrollOCR, screensCaptured: 1, stoppedReason: mode == .viewport ? "viewport_ocr" : "single_frame_ocr", usedFallback: true)
    }

    // MARK: - Tier 1: Bounded Deep AX Document & Table Walker

    func readAXDocument(
        pid: pid_t,
        bounds: CGRect,
        pageRef: String = "P0",
        windowID: CGWindowID = 0
    ) -> AXDocumentSnapshot {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Float(axTimeoutSeconds))
        defer { AXUIElementSetMessagingTimeout(app, 0) }

        let deadline = DispatchTime.now() + .milliseconds(axHardDeadlineMs)
        var incomplete = false

        guard let rootWindow = Self.primaryWindow(for: app) else {
            return AXDocumentSnapshot(url: nil, title: "", headings: [], text: "", tables: [], incomplete: true, nodeCount: 0)
        }

        let title = Self.stringAttribute(rootWindow, kAXTitleAttribute as String) ?? ""
        var docURL = Self.urlAttribute(rootWindow, kAXDocumentAttribute as String)

        var stack: [(element: AXUIElement, depth: Int)] = [(rootWindow, 0)]
        var visited = Set<CFHashCode>()
        var nodeCount = 0
        var headings: [String] = []
        var textLines: [String] = []
        var tables: [KBTable] = []
        var nextTableIdx = knowledgeBase.nextTableIDHint()
        var currentHeading = ""

        while let current = stack.popLast() {
            if DispatchTime.now() >= deadline {
                incomplete = true
                break
            }
            if nodeCount >= axMaxNodes {
                incomplete = true
                break
            }
            let hash = CFHash(current.element)
            if !visited.insert(hash).inserted { continue }
            nodeCount += 1

            let role = Self.stringAttribute(current.element, kAXRoleAttribute as String) ?? ""
            let subrole = Self.stringAttribute(current.element, kAXSubroleAttribute as String) ?? ""
            if role == "AXSecureTextField" || subrole == kAXSecureTextFieldSubrole || role == "AXMenuBar" || role == "AXScrollBar" {
                continue
            }
            if let hidden = Self.boolAttribute(current.element, "AXHidden"), hidden {
                continue
            }

            if role == "AXWebArea" {
                if docURL == nil {
                    docURL = Self.urlAttribute(current.element, kAXURLAttribute as String)
                }
            }

            if role == "AXTable" || role == "AXOutline" || role == "AXList" {
                let tableResult = Self.readAXTableOrList(
                    element: current.element,
                    role: role,
                    pageRef: pageRef,
                    pid: pid,
                    windowID: windowID,
                    title: currentHeading,
                    tableID: "T\(nextTableIdx)",
                    deadline: deadline,
                    bounds: bounds
                )
                if tableResult.incomplete { incomplete = true }
                if let table = tableResult.table {
                    tables.append(table)
                    nextTableIdx += 1
                } else if !tableResult.listLines.isEmpty {
                    textLines.append(contentsOf: tableResult.listLines)
                }
                // Never fall through to unbounded `kAXChildrenAttribute` on table/outline/list.
                continue
            }

            if role == "AXHeading" {
                let text = Self.extractNodeText(current.element, allowShallowChild: true, deadline: deadline)
                if !text.isEmpty {
                    if !headings.contains(text) { headings.append(text) }
                    currentHeading = text
                    textLines.append(text)
                }
                continue
            }

            if role == "AXStaticText" || role == "AXLink" {
                let text = Self.extractNodeText(current.element, allowShallowChild: false, deadline: deadline)
                if !text.isEmpty && textLines.last != text {
                    textLines.append(text)
                }
                if role == "AXStaticText" { continue }
            }

            if role == "AXTextArea" {
                if let val = Self.stringAttribute(current.element, kAXValueAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !val.isEmpty {
                    textLines.append(String(val.prefix(4_096)))
                }
                continue
            }

            guard current.depth < axMaxDepth else {
                incomplete = true
                continue
            }
            if ["AXWindow", "AXWebArea", "AXScrollArea", "AXSplitGroup", "AXGroup", "AXLayoutArea", "AXTabGroup", "AXLink", "AXGenericElement", "AXArticle", "AXSection", "AXMain"].contains(role) || role.isEmpty {
                let (children, truncated) = Self.cappedChildren(current.element, limit: 64)
                if truncated { incomplete = true }
                for child in children.reversed() {
                    stack.append((child, current.depth + 1))
                }
            }
        }

        let joined = textLines.joined(separator: "\n")
        return AXDocumentSnapshot(
            url: docURL,
            title: title,
            headings: headings,
            text: SessionKnowledgeBase.sanitizeText(joined, maxChars: SessionKnowledgeBase.defaultMaxCharsPerPage),
            tables: tables,
            incomplete: incomplete,
            nodeCount: nodeCount
        )
    }

    static func lightAXMetadata(pid: pid_t, timeoutSeconds: TimeInterval = 0.025, hardDeadlineMs: Int = 30) -> LightAXMetadata {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Float(timeoutSeconds))
        defer { AXUIElementSetMessagingTimeout(app, 0) }
        let deadline = DispatchTime.now() + .milliseconds(hardDeadlineMs)

        guard let win = primaryWindow(for: app) else {
            return LightAXMetadata(title: "", url: nil, headings: [])
        }
        let title = stringAttribute(win, kAXTitleAttribute as String) ?? ""
        var url = urlAttribute(win, kAXDocumentAttribute as String)
        var headings: [String] = []
        var queue: [(AXUIElement, Int)] = [(win, 0)]
        var visited = 0

        while !queue.isEmpty && visited < 64 && DispatchTime.now() < deadline {
            let (elem, depth) = queue.removeFirst()
            visited += 1
            let role = stringAttribute(elem, kAXRoleAttribute as String) ?? ""
            if role == "AXSecureTextField" || role == "AXMenuBar" { continue }
            if role == "AXWebArea" && url == nil {
                url = urlAttribute(elem, kAXURLAttribute as String)
            }
            if role == "AXHeading" {
                let h = extractNodeText(elem, allowShallowChild: true, deadline: deadline)
                if !h.isEmpty && !headings.contains(h) {
                    headings.append(h)
                    if headings.count >= 6 { break }
                }
                continue
            }
            if depth < 8 {
                let (children, _) = cappedChildren(elem, limit: 16)
                for child in children {
                    queue.append((child, depth + 1))
                }
            }
        }
        return LightAXMetadata(title: title, url: url, headings: headings)
    }

    // MARK: - Tier 2: Public Unauthenticated HTML + <table> Extractor

    static func isAllowedPublicURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            return false
        }
        if url.user != nil || url.password != nil { return false }
        guard let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawHost.isEmpty else {
            return false
        }
        var host = rawHost
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".internal") || host.hasSuffix(".home.arpa") || host.hasSuffix(".lan") {
            return false
        }
        if isPrivateOrSpecialIPOrNumericHost(host) {
            return false
        }
        if !host.contains(":") && !host.contains(".") {
            return false
        }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return false
        }
        if let items = comps.queryItems,
           items.contains(where: { SessionKnowledgeBase.isAuthQueryName($0.name) }) {
            return false
        }
        return true
    }

    static func isLoginLikePath(_ path: String) -> Bool {
        let lower = path.lowercased()
        return loginPathMarkers.contains(where: { lower.contains($0) })
    }

    func fetchAndExtractHTML(
        url: URL,
        tier1Title: String,
        tier1Headings: [String],
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID
    ) async -> ParsedHTML? {
        guard Self.isAllowedPublicURL(url), !Self.isLoginLikePath(url.path) else {
            return nil
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 1.5
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        do {
            let (stream, response) = try await httpSession.bytes(for: request)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            if let finalURL = http.url {
                guard Self.isAllowedPublicURL(finalURL),
                      finalURL.host?.lowercased() == url.host?.lowercased(),
                      !Self.isLoginLikePath(finalURL.path) else {
                    return nil
                }
            }
            if let mime = http.mimeType?.lowercased(),
               !mime.contains("html") && !mime.contains("xhtml") {
                return nil
            }
            var data = Data()
            data.reserveCapacity(min(65_536, maxHTMLBytes))
            for try await byte in stream {
                try Task.checkCancellation()
                data.append(byte)
                if data.count > maxHTMLBytes {
                    return nil
                }
            }
            guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                return nil
            }
            let parsed = Self.parseHTML(
                html,
                pageRef: pageRef,
                pid: pid,
                windowID: windowID,
                tableIDStart: knowledgeBase.nextTableIDHint()
            )
            // SPA shell gate (< 200 chars)
            guard parsed.text.count >= 200 else { return nil }
            // Verify Tier 1's visible title or headings appear in HTML to catch stale/hydrated SPAs.
            guard Self.matchesTier1Anchors(parsed: parsed, tier1Title: tier1Title, tier1Headings: tier1Headings) else {
                return nil
            }
            return parsed
        } catch {
            return nil
        }
    }

    static func matchesTier1Anchors(parsed: ParsedHTML, tier1Title: String, tier1Headings: [String]) -> Bool {
        let strippedTitle = stripBrowserWindowSuffix(tier1Title).trimmingCharacters(in: .whitespacesAndNewlines)
        var probes: [String] = []
        if strippedTitle.count >= 2 { probes.append(strippedTitle) }
        for h in tier1Headings {
            let trimmed = h.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count >= 2 { probes.append(trimmed) }
        }
        guard !probes.isEmpty else { return true }
        let haystack = (parsed.title + "\n" + parsed.headings.joined(separator: "\n") + "\n" + parsed.text).lowercased()
        for probe in probes {
            let lower = probe.lowercased()
            if haystack.contains(lower) { return true }
            // Also check substantial prefix/tokens if window title included extra unread metadata
            let tokens = SessionKnowledgeBase.tokenize(lower).filter { $0.count >= 2 }
            if !tokens.isEmpty {
                let hitCount = tokens.filter { haystack.contains($0) }.count
                if Double(hitCount) / Double(tokens.count) >= 0.6 {
                    return true
                }
            }
        }
        return false
    }

    /// Zero-regex single-pass HTML text, heading (`<h1>..<h6>`), and `<table>` extractor.
    static func parseHTML(
        _ html: String,
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        tableIDStart: Int = 1
    ) -> ParsedHTML {
        let chars = Array(html)
        let n = chars.count
        var i = 0

        var pageTitle = ""
        var headings: [String] = []
        var tables: [KBTable] = []
        var bodyParts: [String] = []
        var currentHeading = ""
        var nextTID = max(1, tableIDStart)

        var skipUntilCloseTag: String?
        var inTitle = false
        var titleBuffer = ""
        var activeHeadingTag: String?
        var headingBuffer = ""

        var inTableDepth = 0
        var inRow = false
        var inCell = false
        var currentCellBuffer = ""
        var currentRowCells: [String] = []
        var currentRowWasHeader = false
        var currentTableHeaders: [String] = []
        var currentTableRows: [[String]] = []

        func flushLineBreak() {
            if let last = bodyParts.last, last.hasSuffix("\n") { return }
            bodyParts.append("\n")
        }

        while i < n {
            if let skip = skipUntilCloseTag {
                if chars[i] == "<", i + 1 < n, chars[i + 1] == "/" {
                    var nameEnd = i + 2
                    while nameEnd < n && !chars[nameEnd].isWhitespace && chars[nameEnd] != ">" && chars[nameEnd] != "/" {
                        nameEnd += 1
                    }
                    let tagName = String(chars[(i + 2)..<nameEnd]).lowercased()
                    if tagName == skip {
                        var closePos = nameEnd
                        while closePos < n && chars[closePos] != ">" {
                            closePos += 1
                        }
                        if closePos < n {
                            i = closePos + 1
                            skipUntilCloseTag = nil
                            continue
                        }
                        break
                    }
                }
                i += 1
                continue
            }

            if chars[i] == "<" {
                // HTML comment
                if i + 3 < n && chars[i + 1] == "!" && chars[i + 2] == "-" && chars[i + 3] == "-" {
                    i += 4
                    while i + 2 < n {
                        if chars[i] == "-" && chars[i + 1] == "-" && chars[i + 2] == ">" {
                            i += 3
                            break
                        }
                        i += 1
                    }
                    continue
                }
                // Parse tag name & closing marker
                let tagStart = i + 1
                guard tagStart < n else { break }
                var closePos = tagStart
                while closePos < n && chars[closePos] != ">" {
                    closePos += 1
                }
                guard closePos < n else { break }
                var isClosing = false
                var nameStart = tagStart
                if chars[nameStart] == "/" {
                    isClosing = true
                    nameStart += 1
                }
                var nameEnd = nameStart
                while nameEnd < closePos && !chars[nameEnd].isWhitespace && chars[nameEnd] != "/" {
                    nameEnd += 1
                }
                let tagName = String(chars[nameStart..<nameEnd]).lowercased()
                i = closePos + 1

                if !isClosing && ["script", "style", "nav", "noscript", "svg"].contains(tagName) {
                    skipUntilCloseTag = tagName
                    continue
                }

                if tagName == "title" {
                    if !isClosing {
                        inTitle = true
                        titleBuffer = ""
                    } else {
                        inTitle = false
                        let decoded = decodeHTMLEntities(titleBuffer).trimmingCharacters(in: .whitespacesAndNewlines)
                        if pageTitle.isEmpty && !decoded.isEmpty {
                            pageTitle = decoded
                        }
                    }
                    continue
                }

                if ["h1", "h2", "h3", "h4", "h5", "h6"].contains(tagName) {
                    if !isClosing {
                        activeHeadingTag = tagName
                        headingBuffer = ""
                        flushLineBreak()
                    } else if activeHeadingTag == tagName {
                        activeHeadingTag = nil
                        let clean = decodeHTMLEntities(headingBuffer).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                        if !clean.isEmpty {
                            if !headings.contains(clean) { headings.append(clean) }
                            currentHeading = clean
                        }
                        flushLineBreak()
                    }
                    continue
                }

                if tagName == "table" {
                    if !isClosing {
                        if inTableDepth == 0 {
                            currentTableHeaders = []
                            currentTableRows = []
                            inRow = false
                            inCell = false
                        }
                        inTableDepth += 1
                    } else if inTableDepth > 0 {
                        inTableDepth -= 1
                        if inTableDepth == 0 {
                            if inCell {
                                currentRowCells.append(cleanCell(currentCellBuffer))
                                inCell = false
                                currentCellBuffer = ""
                            }
                            if inRow && !currentRowCells.isEmpty {
                                if currentTableHeaders.isEmpty && currentRowWasHeader {
                                    currentTableHeaders = currentRowCells
                                } else {
                                    currentTableRows.append(currentRowCells)
                                }
                                currentRowCells = []
                                inRow = false
                            }
                            let hasEnoughData = (!currentTableHeaders.isEmpty && !currentTableRows.isEmpty)
                                || currentTableRows.count >= 2
                            if hasEnoughData {
                                let headers = currentTableHeaders.isEmpty ? currentTableRows.removeFirst() : currentTableHeaders
                                let rows = currentTableRows
                                let maxCols = max(headers.count, rows.map(\.count).max() ?? 0)
                                if maxCols >= 2 && !rows.isEmpty {
                                    let anchor = EvidenceAnchor(
                                        pageRef: pageRef,
                                        pid: pid,
                                        windowID: windowID,
                                        scrollIdx: 0,
                                        heading: currentHeading,
                                        unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1)
                                    )
                                    tables.append(KBTable(
                                        id: "T\(nextTID)",
                                        pageRef: pageRef,
                                        title: currentHeading,
                                        headers: headers,
                                        rows: rows,
                                        anchor: anchor
                                    ))
                                    nextTID += 1
                                }
                            }
                            currentTableHeaders = []
                            currentTableRows = []
                        }
                    }
                    flushLineBreak()
                    continue
                }

                if inTableDepth == 1 {
                    if tagName == "tr" {
                        if !isClosing {
                            inRow = true
                            currentRowCells = []
                            currentRowWasHeader = false
                        } else if inRow {
                            if inCell {
                                currentRowCells.append(cleanCell(currentCellBuffer))
                                inCell = false
                                currentCellBuffer = ""
                            }
                            if currentRowCells.contains(where: { !$0.isEmpty }) {
                                if currentTableHeaders.isEmpty && currentRowWasHeader {
                                    currentTableHeaders = currentRowCells
                                } else {
                                    currentTableRows.append(currentRowCells)
                                }
                            }
                            currentRowCells = []
                            inRow = false
                        }
                        flushLineBreak()
                        continue
                    }
                    if tagName == "th" || tagName == "td" {
                        if !isClosing {
                            if inCell {
                                currentRowCells.append(cleanCell(currentCellBuffer))
                            }
                            inCell = true
                            currentCellBuffer = ""
                            if tagName == "th" { currentRowWasHeader = true }
                        } else if inCell {
                            currentRowCells.append(cleanCell(currentCellBuffer))
                            inCell = false
                            currentCellBuffer = ""
                        }
                        if !isClosing { bodyParts.append(" ") }
                        continue
                    }
                }

                if ["br", "p", "div", "li", "blockquote", "pre", "section", "article", "header", "footer", "tr"].contains(tagName) {
                    flushLineBreak()
                }
                continue
            }

            var textEnd = i
            while textEnd < n && chars[textEnd] != "<" {
                textEnd += 1
            }
            let chunk = String(chars[i..<textEnd])
            i = textEnd
            if inTitle {
                titleBuffer += chunk
                continue
            }
            if activeHeadingTag != nil {
                headingBuffer += chunk
            }
            if inCell {
                currentCellBuffer += chunk
            }
            let decoded = decodeHTMLEntities(chunk)
            if !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyParts.append(decoded)
            } else if decoded.contains(" ") || decoded.contains("\n") {
                bodyParts.append(" ")
            }
        }

        let rawText = bodyParts.joined()
        let cleanedLines = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let finalText = SessionKnowledgeBase.sanitizeText(
            cleanedLines.joined(separator: "\n"),
            maxChars: SessionKnowledgeBase.defaultMaxCharsPerPage
        )
        return ParsedHTML(
            title: SessionKnowledgeBase.sanitizeText(pageTitle, maxChars: 240),
            headings: headings.map { SessionKnowledgeBase.sanitizeText($0, maxChars: 160) }.filter { !$0.isEmpty },
            tables: tables,
            text: finalText
        )
    }

    // MARK: - Tier 3: Burst Scroll + Pipelined ANE Vision OCR

    func readByScrollOCR(
        frame: Observation,
        titleHint: String,
        urlSanitized: String?,
        pageRefHint: String,
        maxScreens: Int = 8,
        scrollProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil,
        captureScreen: @Sendable () async throws -> (CGImage, [UInt8], CGRect),
        scrollDown: @Sendable (Int32) async throws -> Void
    ) async throws -> ReadResult {
        guard !Self.isBlocked(frame: frame) else {
            throw DiveError("当前窗口处于隐私或受保护输入状态，已阻止滚动读取。")
        }
        let cappedScreens = min(max(1, maxScreens), 12)
        let pid = frame.pid
        let windowID = frame.windowID

        struct ScreenOCRResult: Sendable {
            let scrollIdx: Int
            let bounds: CGRect
            let layout: PageLayoutExtractor.Result
        }

        final class InFlightTracker: @unchecked Sendable {
            private let lock = NSLock()
            var tasks: [Task<ScreenOCRResult, Error>] = []
            func append(_ task: Task<ScreenOCRResult, Error>) {
                lock.withLock { tasks.append(task) }
            }
            func cancelAll() {
                let copy = lock.withLock { tasks }
                for t in copy { t.cancel() }
            }
            func popOldestIfAtCap(_ cap: Int) -> Task<ScreenOCRResult, Error>? {
                lock.withLock {
                    guard tasks.count >= cap else { return nil }
                    return tasks.removeFirst()
                }
            }
            func drainAll() -> [Task<ScreenOCRResult, Error>] {
                lock.withLock {
                    defer { tasks.removeAll() }
                    return tasks
                }
            }
        }

        let tracker = InFlightTracker()
        defer { tracker.cancelAll() }

        var completed: [ScreenOCRResult] = []
        var prevLuma: [UInt8]?
        var identicalChunkStreak = 0
        var lastChunkText = ""
        var runningTableCount = 0
        var runningRowCount = 0
        var screensCaptured = 0
        var stoppedReason = "max_screens"
        let baseTableID = knowledgeBase.nextTableIDHint()

        func recordCompleted(_ result: ScreenOCRResult) {
            completed.append(result)
            runningTableCount += result.layout.tables.count
            runningRowCount += result.layout.tables.reduce(0) { $0 + $1.rows.count }
            scrollProgress?(result.scrollIdx + 1, cappedScreens, runningTableCount, runningRowCount)
            if !result.layout.verbatimText.isEmpty && result.layout.verbatimText == lastChunkText {
                identicalChunkStreak += 1
            } else {
                identicalChunkStreak = 0
                lastChunkText = result.layout.verbatimText
            }
        }

        for idx in 0..<cappedScreens {
            try Task.checkCancellation()
            let (cgImage, luma, bounds) = try await captureScreen()
            if let prev = prevLuma, prev.count == luma.count, !luma.isEmpty {
                let delta = Core.change(prev, luma)
                if delta < 0.008 {
                    stoppedReason = "luma_settled"
                    break
                }
            }
            prevLuma = luma
            screensCaptured += 1

            // Keep maxConcurrent = 2 OCR tasks pipelined alongside scrolling.
            if let oldest = tracker.popOldestIfAtCap(2) {
                let res = try await oldest.value
                recordCompleted(res)
                if identicalChunkStreak >= 2 {
                    stoppedReason = "identical_chunks"
                    break
                }
            }

            let capturedBounds = bounds
            let tableHint = baseTableID + idx * 4
            let ocrTask = Task<ScreenOCRResult, Error> {
                try Task.checkCancellation()
                let lines = await Self.recognizeCGImageAsync(cgImage, bounds: capturedBounds)
                try Task.checkCancellation()
                let layout = PageLayoutExtractor.reconstruct(
                    from: lines,
                    pageRef: pageRefHint,
                    pid: pid,
                    windowID: windowID,
                    bounds: capturedBounds,
                    scrollIdx: idx,
                    tableIDStart: tableHint
                )
                return ScreenOCRResult(scrollIdx: idx, bounds: capturedBounds, layout: layout)
            }
            tracker.append(ocrTask)

            if idx + 1 < cappedScreens {
                let scrollPixels = Int32(-max(120, Int((bounds.height * 0.78).rounded())))
                try await scrollDown(scrollPixels)
                try await Task.sleep(for: .milliseconds(65))
            }
        }

        for pending in tracker.drainAll() {
            let res = try await pending.value
            recordCompleted(res)
        }

        completed.sort { $0.scrollIdx < $1.scrollIdx }

        var stitchedText = ""
        var headings: [String] = []
        var tables: [KBTable] = []
        var chunks: [ScrollChunk] = []
        var anchors: [EvidenceAnchor] = []
        let now = Date()

        for res in completed {
            let chunkText = res.layout.verbatimText
            stitchedText = SessionKnowledgeBase.deduplicateOverlap(existing: stitchedText, incoming: chunkText)
            for h in res.layout.headings where !headings.contains(h) {
                headings.append(h)
            }
            for tbl in res.layout.tables {
                let dup = tables.contains { $0.headers == tbl.headers && $0.rows == tbl.rows }
                if !dup { tables.append(tbl) }
            }
            anchors.append(contentsOf: res.layout.anchors)
            if !chunkText.isEmpty {
                chunks.append(ScrollChunk(
                    scrollIdx: res.scrollIdx,
                    heading: res.layout.headings.first ?? headings.last ?? "",
                    unitBBox: res.layout.anchors.first?.unitBBox ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                    text: chunkText,
                    capturedAt: now
                ))
            }
        }

        let page = knowledgeBase.storePage(
            appBundle: frame.bundle,
            appName: frame.name,
            pid: pid,
            windowID: windowID,
            windowTitle: titleHint,
            urlSanitized: urlSanitized,
            tier: .scrollOCR,
            scrollScreens: max(1, screensCaptured),
            headings: headings,
            verbatimText: stitchedText,
            tables: tables,
            scrollChunks: chunks,
            anchors: anchors,
            replaceExistingForActiveRead: true,
            capturedAt: now
        )
        return ReadResult(
            page: page,
            tierUsed: .scrollOCR,
            screensCaptured: max(1, screensCaptured),
            stoppedReason: stoppedReason,
            usedFallback: true
        )
    }

    // MARK: - Vision OCR Helpers

    static func recognizeCGImage(_ image: CGImage, bounds: CGRect) -> [VisualSearch.Line] {
        guard image.width > 16, image.height > 16, bounds.width > 10, bounds.height > 10 else {
            return []
        }
        let req = VNRecognizeTextRequest()
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = false
        req.minimumTextHeight = Float(min(0.2, 7.0 / max(1.0, bounds.height)))

        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([req])
        } catch {
            return []
        }
        guard let results = req.results else { return [] }
        return results.compactMap { item in
            guard let top = item.topCandidates(1).first, top.confidence >= 0.3 else { return nil }
            let box = item.boundingBox
            let rect = CGRect(
                x: bounds.minX + bounds.width * box.minX,
                y: bounds.minY + bounds.height * (1.0 - box.maxY),
                width: bounds.width * box.width,
                height: bounds.height * box.height
            )
            return VisualSearch.Line(value: top.string, rect: rect, confidence: top.confidence)
        }
    }

    private static func recognizeCGImageAsync(_ image: CGImage, bounds: CGRect) async -> [VisualSearch.Line] {
        await withCheckedContinuation { continuation in
            tier3OCRQueue.async {
                continuation.resume(returning: recognizeCGImage(image, bounds: bounds))
            }
        }
    }

    // MARK: - AX Low-Level Helpers

    private static func primaryWindow(for app: AXUIElement) -> AXUIElement? {
        if let focused = elementAttribute(app, kAXFocusedWindowAttribute as String) {
            return focused
        }
        if let main = elementAttribute(app, kAXMainWindowAttribute as String) {
            return main
        }
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &raw) == .success,
           let list = raw as? [AXUIElement], let first = list.first {
            return first
        }
        return nil
    }

    private static func elementAttribute(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let ref = raw,
              CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func stringAttribute(_ element: AXUIElement, _ name: String) -> String? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let ref = raw else {
            return nil
        }
        if let str = ref as? String { return str }
        if let attr = ref as? NSAttributedString { return attr.string }
        return nil
    }

    private static func boolAttribute(_ element: AXUIElement, _ name: String) -> Bool? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let ref = raw else {
            return nil
        }
        return ref as? Bool
    }

    private static func urlAttribute(_ element: AXUIElement, _ name: String) -> URL? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success,
              let ref = raw else {
            return nil
        }
        if let url = ref as? URL { return url }
        if let str = ref as? String { return URL(string: str) }
        return nil
    }

    private static func frameAttribute(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pVal = posRef, CFGetTypeID(pVal) == AXValueGetTypeID(),
              let sVal = sizeRef, CFGetTypeID(sVal) == AXValueGetTypeID() else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(pVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func cappedChildren(_ element: AXUIElement, limit: Int) -> ([AXUIElement], Bool) {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw) == .success,
              let list = raw as? [AXUIElement] else {
            return ([], false)
        }
        if list.count > limit {
            return (Array(list.prefix(limit)), true)
        }
        return (list, false)
    }

    private static func extractNodeText(_ element: AXUIElement, allowShallowChild: Bool, deadline: DispatchTime) -> String {
        if let val = stringAttribute(element, kAXValueAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
            return val
        }
        if let title = stringAttribute(element, kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        if let desc = stringAttribute(element, kAXDescriptionAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            return desc
        }
        guard allowShallowChild, DispatchTime.now() < deadline else { return "" }
        let (children, _) = cappedChildren(element, limit: 8)
        var parts: [String] = []
        for child in children {
            if DispatchTime.now() >= deadline { break }
            let role = stringAttribute(child, kAXRoleAttribute as String) ?? ""
            if role == "AXSecureTextField" { continue }
            let t = extractNodeText(child, allowShallowChild: false, deadline: deadline)
            if !t.isEmpty { parts.append(t) }
        }
        return parts.joined(separator: " ")
    }

    private static func readAXTableOrList(
        element: AXUIElement,
        role: String,
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        title: String,
        tableID: String,
        deadline: DispatchTime,
        bounds: CGRect
    ) -> (table: KBTable?, listLines: [String], incomplete: Bool) {
        var incomplete = false
        var headers: [String] = []

        var headerRaw: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXColumnHeaderUIElements" as CFString, &headerRaw) == .success,
           let headerElems = headerRaw as? [AXUIElement] {
            for elem in headerElems.prefix(24) {
                if DispatchTime.now() >= deadline { incomplete = true; break }
                headers.append(extractNodeText(elem, allowShallowChild: true, deadline: deadline))
            }
        }

        // Strict `kAXRowsAttribute` bounded slice `0..<64` (never unbounded `kAXChildrenAttribute`).
        var rowsRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRowsAttribute as CFString, &rowsRaw) == .success,
              let rowElems = rowsRaw as? [AXUIElement] else {
            return (nil, [], role != "AXList")
        }
        if rowElems.count > 64 { incomplete = true }

        var matrix: [[String]] = []
        var listLines: [String] = []
        for rowElem in rowElems.prefix(64) {
            if DispatchTime.now() >= deadline {
                incomplete = true
                break
            }
            let (cells, trunc) = cappedChildren(rowElem, limit: 24)
            if trunc { incomplete = true }
            let cellTexts = cells.map { cell -> String in
                let cellRole = stringAttribute(cell, kAXRoleAttribute as String) ?? ""
                if cellRole == "AXSecureTextField" { return "" }
                return extractNodeText(cell, allowShallowChild: true, deadline: deadline)
            }
            if cellTexts.contains(where: { !$0.isEmpty }) {
                matrix.append(cellTexts)
                listLines.append(cellTexts.filter { !$0.isEmpty }.joined(separator: "  "))
            }
        }

        let maxCols = max(headers.count, matrix.map(\.count).max() ?? 0)
        if maxCols >= 2 && (!headers.isEmpty || matrix.count >= 2) {
            let safeW = max(1.0, bounds.width)
            let safeH = max(1.0, bounds.height)
            let rect = frameAttribute(element) ?? bounds
            let unit = CGRect(
                x: max(0.0, min(1.0, (rect.minX - bounds.minX) / safeW)),
                y: max(0.0, min(1.0, (rect.minY - bounds.minY) / safeH)),
                width: max(0.0, min(1.0, rect.width / safeW)),
                height: max(0.0, min(1.0, rect.height / safeH))
            )
            let anchor = EvidenceAnchor(pageRef: pageRef, pid: pid, windowID: windowID, scrollIdx: 0, heading: title, unitBBox: unit)
            let tbl = KBTable(id: tableID, pageRef: pageRef, title: title, headers: headers, rows: matrix, anchor: anchor)
            return (tbl, listLines, incomplete)
        }
        return (nil, listLines, incomplete)
    }

    // MARK: - IP / HTML Utility Helpers (Zero Regex)

    private static func isPrivateOrSpecialIPOrNumericHost(_ host: String) -> Bool {
        let stripped = host.hasPrefix("[") && host.hasSuffix("]")
            ? String(host.dropFirst().dropLast())
            : host

        // Reject scoped/zone-qualified hosts outright (never valid public web destinations).
        if stripped.contains("%") {
            return true
        }
        let zoneStripped = stripped.split(separator: "%", maxSplits: 1).first.map(String.init) ?? stripped

        // IPv4 literal check
        var ipv4 = in_addr()
        if inet_pton(AF_INET, zoneStripped, &ipv4) == 1 {
            let addr = UInt32(bigEndian: ipv4.s_addr)
            let a = (addr >> 24) & 0xFF
            let b = (addr >> 16) & 0xFF
            if a == 0 || a == 10 || a == 127 || a >= 224 { return true }
            if a == 169 && b == 254 { return true }
            if a == 172 && (16...31).contains(b) { return true }
            if a == 192 && b == 168 { return true }
            if a == 100 && (64...127).contains(b) { return true }
            return false
        }

        // IPv6 literal check
        var ipv6 = in6_addr()
        if inet_pton(AF_INET6, zoneStripped, &ipv6) == 1 {
            let bytes = withUnsafeBytes(of: ipv6) { Array($0) }
            if bytes.count == 16 {
                if bytes.prefix(12).allSatisfy({ $0 == 0 }) { return true } // ::, ::1, IPv4-compatible ::w.x.y.z
                if (bytes[0] & 0xFE) == 0xFC { return true } // fc00::/7 ULA
                if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true } // fe80::/10 link-local
                if bytes[0] == 0xFF { return true } // multicast
                if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                    return true // IPv4-mapped ::ffff:...
                }
                if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xFF && bytes[3] == 0x9B && bytes[4..<12].allSatisfy({ $0 == 0 }) {
                    return true // NAT64 64:ff9b::/96
                }
                if bytes[0] == 0x20 && bytes[1] == 0x02 {
                    return true // 6to4 2002::/16
                }
            }
            return false
        }

        // Any host containing ':' (or '%') that failed inet_pton(AF_INET6) is malformed/non-public.
        if stripped.contains(":") {
            return true
        }

        // Reject decimal/hex/octal encoded single-token or numeric-only IPv4 obfuscations (e.g. 2130706433, 0x7f000001).
        if stripped.hasPrefix("0x") || stripped.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return true
        }
        let parts = stripped.split(separator: ".")
        if !parts.isEmpty && parts.allSatisfy({ part in
            !part.isEmpty && (part.hasPrefix("0x") || part.allSatisfy { $0.isASCII && $0.isNumber })
        }) {
            return true
        }
        return false
    }

    private static func stripBrowserWindowSuffix(_ title: String) -> String {
        let suffixes = [" - Google Chrome", " — Google Chrome", " - Safari", " — Safari", " - Arc", " - Microsoft Edge", " - Firefox"]
        for s in suffixes where title.hasSuffix(s) {
            return String(title.dropLast(s.count))
        }
        return title
    }

    private static func cleanCell(_ raw: String) -> String {
        decodeHTMLEntities(raw)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func decodeHTMLEntities(_ raw: String) -> String {
        guard raw.contains("&") else { return raw }
        let scalars = Array(raw.unicodeScalars)
        var out = ""
        out.reserveCapacity(raw.count)
        var i = 0
        while i < scalars.count {
            if scalars[i] == "&" {
                var semi = i + 1
                while semi < min(scalars.count, i + 12) && scalars[semi] != ";" && scalars[semi] != "&" {
                    semi += 1
                }
                if semi < scalars.count && scalars[semi] == ";" {
                    let entity = String(String.UnicodeScalarView(scalars[(i + 1)..<semi]))
                    if let decoded = resolveEntity(entity) {
                        out.append(decoded)
                        i = semi + 1
                        continue
                    }
                }
            }
            out.unicodeScalars.append(scalars[i])
            i += 1
        }
        return out
    }

    private static func resolveEntity(_ entity: String) -> String? {
        switch entity.lowercased() {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos", "#39": return "'"
        case "nbsp": return " "
        default:
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
               let code = UInt32(entity.dropFirst(2), radix: 16),
               let scalar = UnicodeScalar(code) {
                return String(scalar)
            }
            if entity.hasPrefix("#"),
               let code = UInt32(entity.dropFirst(1), radix: 10),
               let scalar = UnicodeScalar(code) {
                return String(scalar)
            }
            return nil
        }
    }
}
