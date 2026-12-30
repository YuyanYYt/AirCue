import CoreGraphics
import Foundation

// MARK: - RAM-Only Dual-Brain Long-Horizon Session Knowledge Base

enum PageReadTier: String, Codable, Sendable {
    case passiveOCR
    case ax
    case http
    case scrollOCR

    var priority: Int {
        switch self {
        case .passiveOCR: return 0
        case .ax: return 1
        case .scrollOCR: return 2
        case .http: return 3
        }
    }
}

struct EvidenceAnchor: Equatable, Sendable {
    let pageRef: String
    let pid: pid_t
    let windowID: CGWindowID
    let scrollIdx: Int
    let heading: String
    let unitBBox: CGRect

    init(
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        scrollIdx: Int,
        heading: String,
        unitBBox: CGRect
    ) {
        self.pageRef = pageRef
        self.pid = pid
        self.windowID = windowID
        self.scrollIdx = scrollIdx
        self.heading = heading
        self.unitBBox = CGRect(
            x: max(0.0, min(1.0, unitBBox.minX)),
            y: max(0.0, min(1.0, unitBBox.minY)),
            width: max(0.0, min(1.0, unitBBox.width)),
            height: max(0.0, min(1.0, unitBBox.height))
        )
    }

    var compactLabel: String {
        let h = heading.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = h.isEmpty ? "" : " · 「\(String(h.prefix(24)))」"
        return "\(pageRef) scroll#\(scrollIdx)\(suffix)"
    }
}

struct KBTable: Identifiable, Equatable, Sendable {
    let id: String
    let pageRef: String
    let title: String
    let headers: [String]
    let rows: [[String]]
    let anchor: EvidenceAnchor?

    var columnCount: Int {
        max(headers.count, rows.map(\.count).max() ?? 0)
    }

    func toMarkdown(maxRows: Int = 20) -> String {
        let colCount = columnCount
        guard colCount > 0 else { return "" }
        let normalizedHeaders: [String]
        if headers.isEmpty {
            normalizedHeaders = (1...colCount).map { "列\($0)" }
        } else {
            normalizedHeaders = Self.padRow(headers, to: colCount)
        }
        var lines: [String] = []
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("### \(Self.escapeMarkdownCell(title)) (\(id))")
        }
        lines.append("| " + normalizedHeaders.map(Self.escapeMarkdownCell).joined(separator: " | ") + " |")
        lines.append("| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |")
        let cap = max(0, maxRows)
        for row in rows.prefix(cap) {
            lines.append("| " + Self.padRow(row, to: colCount).map(Self.escapeMarkdownCell).joined(separator: " | ") + " |")
        }
        if rows.count > cap {
            lines.append("…（共 \(rows.count) 行，仅展示前 \(cap) 行）")
        }
        return lines.joined(separator: "\n")
    }

    func toTSV(includeHeaders: Bool = true) -> String {
        let colCount = columnCount
        guard colCount > 0 else { return "" }
        var lines: [String] = []
        if includeHeaders && !headers.isEmpty {
            lines.append(Self.padRow(headers, to: colCount).map(Self.escapeTSVCell).joined(separator: "\t"))
        }
        for row in rows {
            lines.append(Self.padRow(row, to: colCount).map(Self.escapeTSVCell).joined(separator: "\t"))
        }
        return lines.joined(separator: "\n")
    }

    private static func padRow(_ row: [String], to count: Int) -> [String] {
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }

    private static func escapeMarkdownCell(_ cell: String) -> String {
        let collapsed = cell.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return collapsed.replacingOccurrences(of: "|", with: "\\|")
    }

    private static func escapeTSVCell(_ cell: String) -> String {
        cell.replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespaces)
    }
}

struct ScrollChunk: Equatable, Sendable {
    let scrollIdx: Int
    let heading: String
    let unitBBox: CGRect
    let text: String
    let capturedAt: Date
}

struct KBPage: Identifiable, Equatable, Sendable {
    let id: UUID
    let pageRef: String
    let appBundle: String
    let appName: String
    let windowID: CGWindowID
    let windowTitle: String
    let urlSanitized: String?
    let tier: PageReadTier
    var capturedAt: Date
    var scrollScreens: Int
    var headings: [String]
    var verbatimText: String
    var tables: [KBTable]
    var scrollChunks: [ScrollChunk]
    var anchors: [EvidenceAnchor]
    var summary: String?

    var displayTitle: String {
        let cleanWin = windowTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanWin.isEmpty { return String(cleanWin.prefix(20)) }
        if let firstHeading = headings.first?.trimmingCharacters(in: .whitespacesAndNewlines), !firstHeading.isEmpty {
            return String(firstHeading.prefix(20))
        }
        let cleanApp = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanApp.isEmpty ? pageRef : String(cleanApp.prefix(16))
    }

    var totalCharCount: Int {
        var count = verbatimText.count
        for table in tables {
            count += table.title.count
            for h in table.headers { count += h.count }
            for row in table.rows {
                for cell in row { count += cell.count }
            }
        }
        return count
    }
}

struct KBDraft: Identifiable, Equatable, Sendable {
    let id: String
    let instruction: String
    let sourcePageRefs: [String]
    let outputFormat: String
    let content: String
    let createdAt: Date
}

struct KBRecallHit: Equatable, Sendable {
    let pageRef: String
    let tableRef: String?
    let draftRef: String?
    let score: Double
    let excerpt: String
    let anchor: EvidenceAnchor?
    let tableMarkdown: String?
}

struct KBRecallResult: Equatable, Sendable {
    let query: String
    let hits: [KBRecallHit]
    let formattedText: String
    let anchors: [EvidenceAnchor]
    let totalPages: Int
    let totalTables: Int
    let totalDrafts: Int

    var isEmpty: Bool { hits.isEmpty }
}

/// Strictly RAM-only, thread-safe long-horizon knowledge store shared by passive OCR harvesting,
/// Zero-Modal 3-Tier `read_page`, foreground recall (`<5ms` local BM25), and System-2 `draftFromMemory`.
/// Zero SQLite/disk persistence; wiped instantaneously via `clearAll()`.
final class SessionKnowledgeBase: @unchecked Sendable {
    static let defaultMaxPages = 64
    static let defaultMaxTotalChars = 300_000
    static let defaultMaxCharsPerPage = 16_000
    static let defaultMaxDrafts = 16
    static let defaultMaxDraftTotalChars = 120_000
    static let maxRecallOutputChars = 3_200
    static let defaultRawPagesMaxChars = 100_000

    private static let blockedDelimiters: [String] = [
        "[/OBSERVATION_ONLY",
        "[OBSERVATION_ONLY",
        "[/KNOWLEDGE_INDEX",
        "[KNOWLEDGE_INDEX",
        "[/TURN_CONTEXT_DELTA",
        "[TURN_CONTEXT_DELTA",
        "[/SCRATCHPAD_DATA",
        "[SCRATCHPAD_DATA"
    ]

    private static let authQuerySubstrings: [String] = [
        "token", "session", "auth", "ticket", "signature",
        "secret", "_key", "apikey", "passwd", "password", "credential"
    ]

    private static let authQueryExactNames: Set<String> = [
        "code", "sig", "key", "jwt", "oauth", "nonce"
    ]

    // MARK: - BM25 Internal Types

    private enum IndexDocKind: Sendable {
        case chunk(pageRef: String, chunkIdx: Int, heading: String, anchor: EvidenceAnchor?)
        case page(pageRef: String, heading: String, anchor: EvidenceAnchor?)
        case table(pageRef: String, tableID: String, title: String, anchor: EvidenceAnchor?)
        case draft(draftID: String, instruction: String)
    }

    private struct IndexDoc: Sendable {
        let id: Int
        let kind: IndexDocKind
        let ownerRef: String // pageRef ("P1") or draftRef ("D1")
        let length: Int
        let termFreqs: [String: Double]
        let previewText: String
    }

    // MARK: - Mutable Protected State

    private let lock = NSLock()
    private let maxPages: Int
    private let maxTotalChars: Int
    private let maxCharsPerPage: Int
    private let maxDrafts: Int
    private let maxDraftTotalChars: Int

    private var pagesByRef: [String: KBPage] = [:]
    private var pageOrder: [String] = [] // oldest -> newest updated
    private var tablesByID: [String: KBTable] = [:] // "T1" -> KBTable
    private var scopedTablesByKey: [String: String] = [:] // "P1.T1" -> "T1"
    private var draftsByID: [String: KBDraft] = [:]
    private var draftOrder: [String] = []

    private var nextPageSequence = 1
    private var nextTableSequence = 1
    private var nextDraftSequence = 1

    private var nextDocID = 1
    private var docsByID: [Int: IndexDoc] = [:]
    private var docIDsByOwner: [String: [Int]] = [:]
    private var invertedIndex: [String: [Int: Double]] = [:]
    private var totalDocLength: Int = 0

    init(
        maxPages: Int = defaultMaxPages,
        maxTotalChars: Int = defaultMaxTotalChars,
        maxCharsPerPage: Int = defaultMaxCharsPerPage,
        maxDrafts: Int = defaultMaxDrafts,
        maxDraftTotalChars: Int = defaultMaxDraftTotalChars
    ) {
        self.maxPages = max(1, maxPages)
        self.maxTotalChars = max(1_000, maxTotalChars)
        self.maxCharsPerPage = max(500, maxCharsPerPage)
        self.maxDrafts = max(1, maxDrafts)
        self.maxDraftTotalChars = max(1_000, maxDraftTotalChars)
    }

    // MARK: - Introspection

    var counts: (pages: Int, tables: Int, drafts: Int, chars: Int) {
        lock.withLock {
            let chars = pagesByRef.values.reduce(0) { $0 + $1.totalCharCount }
            return (pagesByRef.count, tablesByID.count, draftsByID.count, chars)
        }
    }

    var pageCount: Int { lock.withLock { pagesByRef.count } }
    var tableCount: Int { lock.withLock { tablesByID.count } }
    var draftCount: Int { lock.withLock { draftsByID.count } }

    func nextTableIDHint() -> Int {
        lock.withLock { nextTableSequence }
    }

    func reservePageRefForSurface(
        appBundle: String,
        windowID: CGWindowID,
        windowTitle: String,
        urlSanitized: String?
    ) -> String {
        lock.withLock {
            let cleanURL = Self.sanitizeURL(urlSanitized)
            let cleanTitle = Self.sanitizeText(windowTitle, maxChars: 240)
            if let existing = findMatchingPageLocked(
                appBundle: appBundle,
                windowID: windowID,
                windowTitle: cleanTitle,
                urlSanitized: cleanURL
            ) {
                return existing.pageRef
            }
            return "P\(nextPageSequence)"
        }
    }

    func page(ref: String) -> KBPage? {
        let key = ref.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return lock.withLock { pagesByRef[key] }
    }

    func pages(refs: [String]) -> [KBPage] {
        lock.withLock {
            if refs.isEmpty {
                return pageOrder.reversed().compactMap { pagesByRef[$0] }
            }
            var seen = Set<String>()
            var out: [KBPage] = []
            for raw in refs {
                let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard seen.insert(key).inserted, let page = pagesByRef[key] else { continue }
                out.append(page)
            }
            return out
        }
    }

    func allPages() -> [KBPage] {
        lock.withLock { pageOrder.reversed().compactMap { pagesByRef[$0] } }
    }

    func table(ref: String) -> KBTable? {
        let key = ref.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return lock.withLock {
            if let direct = tablesByID[key] { return direct }
            if let mapped = scopedTablesByKey[key] { return tablesByID[mapped] }
            return nil
        }
    }

    func draft(ref: String) -> KBDraft? {
        let key = ref.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return lock.withLock { draftsByID[key] }
    }

    // MARK: - Reset

    func clearAll() {
        lock.withLock {
            pagesByRef.removeAll()
            pageOrder.removeAll()
            tablesByID.removeAll()
            scopedTablesByKey.removeAll()
            draftsByID.removeAll()
            draftOrder.removeAll()
            docsByID.removeAll()
            docIDsByOwner.removeAll()
            invertedIndex.removeAll()
            totalDocLength = 0
            nextPageSequence = 1
            nextTableSequence = 1
            nextDraftSequence = 1
            nextDocID = 1
        }
    }

    // MARK: - Ingest Pages & Drafts

    /// Stores or merges a page snapshot into RAM. Enforces secret redaction, prompt-injection delimiter
    /// neutralization, passive-vs-active tier precedence, overlap deduplication, and global RAM budgets.
    @discardableResult
    func storePage(
        appBundle: String,
        appName: String,
        pid: pid_t,
        windowID: CGWindowID,
        windowTitle: String,
        urlSanitized: String? = nil,
        tier: PageReadTier,
        scrollScreens: Int = 1,
        headings: [String] = [],
        verbatimText: String,
        tables: [KBTable] = [],
        scrollChunks: [ScrollChunk] = [],
        anchors: [EvidenceAnchor] = [],
        summary: String? = nil,
        replaceExistingForActiveRead: Bool = false,
        capturedAt: Date = Date()
    ) -> KBPage {
        let cleanBundle = Self.sanitizeText(appBundle, maxChars: 160)
        let cleanAppName = Self.sanitizeText(appName, maxChars: 80)
        let cleanTitle = Self.sanitizeText(windowTitle, maxChars: 240)
        let cleanURL = Self.sanitizeURL(urlSanitized)
        let cleanHeadings = Self.dedupePreserveOrder(headings.compactMap {
            let s = Self.sanitizeText($0, maxChars: 160)
            return s.isEmpty ? nil : s
        })
        let cleanText = Self.sanitizeText(verbatimText, maxChars: maxCharsPerPage)
        let cleanSummary = summary.flatMap { raw -> String? in
            let s = Self.sanitizeText(raw, maxChars: 600)
            return s.isEmpty ? nil : s
        }
        let cleanChunks: [ScrollChunk] = scrollChunks.compactMap { chunk in
            let t = Self.sanitizeText(chunk.text, maxChars: maxCharsPerPage)
            guard !t.isEmpty else { return nil }
            let h = Self.sanitizeText(chunk.heading, maxChars: 160)
            return ScrollChunk(
                scrollIdx: chunk.scrollIdx,
                heading: h,
                unitBBox: chunk.unitBBox,
                text: t,
                capturedAt: chunk.capturedAt
            )
        }

        return lock.withLock {
            if let existing = findMatchingPageLocked(
                appBundle: cleanBundle,
                windowID: windowID,
                windowTitle: cleanTitle,
                urlSanitized: cleanURL
            ) {
                // Never downgrade an active AX/HTTP/scrollOCR page with partial passive OCR.
                if tier == .passiveOCR && existing.tier != .passiveOCR {
                    return existing
                }

                let pageRef = existing.pageRef
                let shouldReplace = replaceExistingForActiveRead || tier.priority > existing.tier.priority || (tier != .passiveOCR && existing.tier == .passiveOCR)

                let mergedText: String
                let mergedHeadings: [String]
                let mergedChunks: [ScrollChunk]
                let mergedTables: [KBTable]
                let mergedAnchors: [EvidenceAnchor]
                let mergedScreens: Int
                let effectiveTier: PageReadTier

                if shouldReplace {
                    effectiveTier = tier
                    mergedHeadings = cleanHeadings.isEmpty ? existing.headings : cleanHeadings
                    mergedText = Self.sanitizeText(cleanText, maxChars: maxCharsPerPage)
                    mergedChunks = cleanChunks.map {
                        ScrollChunk(scrollIdx: $0.scrollIdx, heading: $0.heading, unitBBox: $0.unitBBox, text: $0.text, capturedAt: $0.capturedAt)
                    }
                    removeTablesLocked(forPageRef: pageRef)
                    mergedTables = registerTablesLocked(tables, pageRef: pageRef, pid: pid, windowID: windowID)
                    mergedAnchors = Self.retargetAnchors(anchors, pageRef: pageRef, pid: pid, windowID: windowID)
                    mergedScreens = max(1, scrollScreens)
                } else {
                    // Merge passive OCR enrichments without duplicating ~22% scroll overlap bands.
                    effectiveTier = existing.tier
                    mergedHeadings = Self.dedupePreserveOrder(existing.headings + cleanHeadings)
                    let deduped = Self.deduplicateOverlap(existing: existing.verbatimText, incoming: cleanText)
                    mergedText = Self.truncatePreservingTailIfNeeded(deduped, maxChars: maxCharsPerPage)
                    var nextChunks = existing.scrollChunks
                    for chunk in cleanChunks {
                        let duplicate = nextChunks.contains { $0.scrollIdx == chunk.scrollIdx && $0.text == chunk.text }
                        if !duplicate {
                            nextChunks.append(chunk)
                        }
                    }
                    if nextChunks.count > 24 {
                        nextChunks.removeFirst(nextChunks.count - 24)
                    }
                    mergedChunks = nextChunks
                    var nextTables = existing.tables
                    let newlyAdded = registerTablesLocked(
                        tables.filter { !Self.isDuplicateTable($0, in: nextTables) },
                        pageRef: pageRef,
                        pid: pid,
                        windowID: windowID,
                        startingLocalIndex: nextTables.count + 1
                    )
                    nextTables.append(contentsOf: newlyAdded)
                    mergedTables = nextTables
                    let newAnchors = Self.retargetAnchors(anchors, pageRef: pageRef, pid: pid, windowID: windowID)
                    mergedAnchors = Self.dedupeAnchors(existing.anchors + newAnchors)
                    mergedScreens = max(existing.scrollScreens, scrollScreens)
                }

                let updated = KBPage(
                    id: existing.id,
                    pageRef: pageRef,
                    appBundle: cleanBundle.isEmpty ? existing.appBundle : cleanBundle,
                    appName: cleanAppName.isEmpty ? existing.appName : cleanAppName,
                    windowID: windowID,
                    windowTitle: cleanTitle.isEmpty ? existing.windowTitle : cleanTitle,
                    urlSanitized: cleanURL ?? existing.urlSanitized,
                    tier: effectiveTier,
                    capturedAt: capturedAt,
                    scrollScreens: mergedScreens,
                    headings: mergedHeadings,
                    verbatimText: mergedText,
                    tables: mergedTables,
                    scrollChunks: mergedChunks,
                    anchors: mergedAnchors,
                    summary: cleanSummary ?? existing.summary
                )
                pagesByRef[pageRef] = updated
                touchPageOrderLocked(pageRef)
                reindexPageLocked(updated)
                enforcePageBudgetsLocked(protecting: pageRef)
                return updated
            }

            let pageRef = "P\(nextPageSequence)"
            nextPageSequence += 1
            let registeredTables = registerTablesLocked(tables, pageRef: pageRef, pid: pid, windowID: windowID)
            let retargetedAnchors = Self.retargetAnchors(anchors, pageRef: pageRef, pid: pid, windowID: windowID)
            let page = KBPage(
                id: UUID(),
                pageRef: pageRef,
                appBundle: cleanBundle,
                appName: cleanAppName,
                windowID: windowID,
                windowTitle: cleanTitle,
                urlSanitized: cleanURL,
                tier: tier,
                capturedAt: capturedAt,
                scrollScreens: max(1, scrollScreens),
                headings: cleanHeadings,
                verbatimText: cleanText,
                tables: registeredTables,
                scrollChunks: cleanChunks,
                anchors: retargetedAnchors,
                summary: cleanSummary
            )
            pagesByRef[pageRef] = page
            touchPageOrderLocked(pageRef)
            reindexPageLocked(page)
            enforcePageBudgetsLocked(protecting: pageRef)
            return page
        }
    }

    @discardableResult
    func storeDraft(
        instruction: String,
        sourcePageRefs: [String],
        outputFormat: String,
        content: String,
        createdAt: Date = Date()
    ) -> KBDraft {
        let cleanInstruction = Self.sanitizeText(instruction, maxChars: 1_200)
        let cleanFormat = Self.sanitizeText(outputFormat, maxChars: 40)
        let cleanContent = Self.sanitizeText(content, maxChars: maxDraftTotalChars)
        let cleanRefs = Self.dedupePreserveOrder(sourcePageRefs.map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        }.filter { !$0.isEmpty })

        return lock.withLock {
            let draftID = "D\(nextDraftSequence)"
            nextDraftSequence += 1
            let draft = KBDraft(
                id: draftID,
                instruction: cleanInstruction,
                sourcePageRefs: cleanRefs,
                outputFormat: cleanFormat.isEmpty ? "markdown" : cleanFormat,
                content: cleanContent,
                createdAt: createdAt
            )
            draftsByID[draftID] = draft
            draftOrder.append(draftID)
            reindexDraftLocked(draft)
            enforceDraftBudgetsLocked(protecting: draftID)
            return draft
        }
    }

    // MARK: - Fast Local Recall (<5ms Zero-Regex BM25 + O(1) Direct Ref Lookup)

    func recall(
        query: String = "",
        pageRef: String? = nil,
        tableRef: String? = nil,
        draftRef: String? = nil,
        section: String? = nil,
        limit: Int = 5
    ) -> KBRecallResult {
        let clampedLimit = min(max(1, limit), 12)
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let normPageRef = pageRef?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normTableRef = tableRef?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normDraftRef = draftRef?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normSection = section?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return lock.withLock {
            let totalPages = pagesByRef.count
            let totalTables = tablesByID.count
            let totalDrafts = draftsByID.count

            // 1. O(1) Draft Lookup
            if let ref = normDraftRef, !ref.isEmpty {
                guard let draft = draftsByID[ref] else {
                    return KBRecallResult(query: cleanQuery, hits: [], formattedText: "", anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
                }
                let header = "[\(draft.id) · 稿件 · 来源:\(draft.sourcePageRefs.joined(separator: ","))]"
                let body = Self.boundedExcerpt("\(header)\n\(draft.content)", maxChars: Self.maxRecallOutputChars)
                let hit = KBRecallHit(pageRef: draft.sourcePageRefs.first ?? "", tableRef: nil, draftRef: draft.id, score: 100.0, excerpt: body, anchor: nil, tableMarkdown: nil)
                return KBRecallResult(query: cleanQuery, hits: [hit], formattedText: body, anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
            }

            // 2. O(1) Table Lookup ("T1" or "P1.T1")
            if let ref = normTableRef, !ref.isEmpty {
                let resolvedID = tablesByID[ref] != nil ? ref : scopedTablesByKey[ref]
                guard let tid = resolvedID, let table = tablesByID[tid] else {
                    return KBRecallResult(query: cleanQuery, hits: [], formattedText: "", anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
                }
                let md = table.toMarkdown(maxRows: 40)
                let anchorText = table.anchor.map { " (\($0.compactLabel))" } ?? ""
                let full = Self.boundedExcerpt("[\(table.pageRef).\(table.id)\(anchorText)]\n\(md)", maxChars: Self.maxRecallOutputChars)
                let hit = KBRecallHit(pageRef: table.pageRef, tableRef: table.id, draftRef: nil, score: 100.0, excerpt: full, anchor: table.anchor, tableMarkdown: md)
                let anchors = table.anchor.map { [$0] } ?? []
                return KBRecallResult(query: cleanQuery, hits: [hit], formattedText: full, anchors: anchors, totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
            }

            // 3. Direct Page Lookup (with optional section filter / query ranking)
            if let ref = normPageRef, !ref.isEmpty, cleanQuery.isEmpty {
                guard let page = pagesByRef[ref] else {
                    return KBRecallResult(query: cleanQuery, hits: [], formattedText: "", anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
                }
                return formatDirectPageRecallLocked(
                    page: page,
                    section: normSection,
                    query: cleanQuery,
                    totalPages: totalPages,
                    totalTables: totalTables,
                    totalDrafts: totalDrafts
                )
            }

            // 4. Zero-Regex CJK-Bigram + ASCII Token BM25 Ranking
            let queryTokens = Self.tokenize(cleanQuery)
            guard !queryTokens.isEmpty else {
                if let ref = normPageRef, let page = pagesByRef[ref] {
                    return formatDirectPageRecallLocked(
                        page: page,
                        section: normSection,
                        query: cleanQuery,
                        totalPages: totalPages,
                        totalTables: totalTables,
                        totalDrafts: totalDrafts
                    )
                }
                return KBRecallResult(query: cleanQuery, hits: [], formattedText: "", anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
            }

            let docCount = docsByID.count
            guard docCount > 0 else {
                return KBRecallResult(query: cleanQuery, hits: [], formattedText: "", anchors: [], totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
            }

            let avgDocLen = max(1.0, Double(totalDocLength) / Double(docCount))
            let k1 = 1.2
            let b = 0.75
            var scores: [Int: Double] = [:]
            var sectionMatches: [Int: Bool] = [:]

            for token in Set(queryTokens) {
                guard let postings = invertedIndex[token], !postings.isEmpty else { continue }
                let df = Double(postings.count)
                let idf = log(1.0 + (Double(docCount) - df + 0.5) / (df + 0.5))
                for (docID, tf) in postings {
                    guard let doc = docsByID[docID] else { continue }
                    if let ref = normPageRef, !ref.isEmpty {
                        if case .draft = doc.kind { continue }
                        if doc.ownerRef != ref { continue }
                    }
                    if let sec = normSection, !sec.isEmpty {
                        let matched: Bool
                        if let cached = sectionMatches[docID] {
                            matched = cached
                        } else {
                            switch doc.kind {
                            case .chunk(_, _, let heading, _), .page(_, let heading, _):
                                matched = heading.lowercased().contains(sec) || doc.previewText.lowercased().contains(sec)
                            case .table(_, _, let title, _):
                                matched = title.lowercased().contains(sec) || doc.previewText.lowercased().contains(sec)
                            case .draft:
                                matched = false
                            }
                            sectionMatches[docID] = matched
                        }
                        if !matched { continue }
                    }
                    let docLen = Double(max(1, doc.length))
                    let denom = tf + k1 * (1.0 - b + b * (docLen / avgDocLen))
                    let termScore = idf * ((tf * (k1 + 1.0)) / max(0.0001, denom))
                    scores[docID, default: 0.0] += termScore
                }
            }

            let ranked = scores.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key > rhs.key
            }.prefix(clampedLimit)

            var hits: [KBRecallHit] = []
            var anchors: [EvidenceAnchor] = []
            var blocks: [String] = []
            var remaining = Self.maxRecallOutputChars

            for (docID, score) in ranked {
                guard let doc = docsByID[docID], remaining > 40 else { continue }
                let hit = buildRecallHitLocked(doc: doc, score: score, queryTokens: queryTokens, maxChars: min(remaining, 1_100))
                hits.append(hit)
                if let anchor = hit.anchor, !anchors.contains(anchor) {
                    anchors.append(anchor)
                }
                let block = hit.excerpt
                if !block.isEmpty {
                    let cost = block.count + (blocks.isEmpty ? 0 : 2)
                    if cost <= remaining {
                        blocks.append(block)
                        remaining -= cost
                    } else if blocks.isEmpty {
                        blocks.append(Self.boundedExcerpt(block, maxChars: remaining))
                        remaining = 0
                    }
                }
            }

            return KBRecallResult(
                query: cleanQuery,
                hits: hits,
                formattedText: blocks.joined(separator: "\n\n"),
                anchors: anchors,
                totalPages: totalPages,
                totalTables: totalTables,
                totalDrafts: totalDrafts
            )
        }
    }

    /// Returns untruncated verbatim content + markdown tables (up to `maxTotalChars`, default 100,000)
    /// strictly for System-2 `draftFromMemory` synthesis.
    func rawPagesText(pageRefs: [String], maxTotalChars: Int = defaultRawPagesMaxChars) -> String {
        let cap = max(500, maxTotalChars)
        let selected = pages(refs: pageRefs)
        guard !selected.isEmpty else { return "" }

        var parts: [String] = []
        var used = 0
        for page in selected {
            guard used < cap else { break }
            var sectionLines: [String] = []
            let urlNote = page.urlSanitized.map { " | URL: \($0)" } ?? ""
            sectionLines.append("=== \(page.pageRef)「\(page.windowTitle.isEmpty ? page.displayTitle : page.windowTitle)」[\(page.appName), \(page.tier.rawValue), \(page.scrollScreens)屏]\(urlNote) ===")
            if !page.headings.isEmpty {
                sectionLines.append("标题层级：" + page.headings.joined(separator: " / "))
            }
            if !page.tables.isEmpty {
                sectionLines.append("结构化表格：")
                for table in page.tables {
                    sectionLines.append(table.toMarkdown(maxRows: 64))
                }
            }
            if !page.verbatimText.isEmpty {
                sectionLines.append("正文原文：")
                sectionLines.append(page.verbatimText)
            }
            let block = sectionLines.joined(separator: "\n")
            let remaining = cap - used
            if block.count + (parts.isEmpty ? 0 : 2) <= remaining {
                parts.append(block)
                used += block.count + (parts.count > 1 ? 2 : 0)
            } else {
                let prefixAllowance = remaining - (parts.isEmpty ? 0 : 2)
                if prefixAllowance > 64 {
                    parts.append(String(block.prefix(prefixAllowance - 1)) + "…")
                }
                break
            }
        }
        return parts.joined(separator: "\n\n")
    }

    /// Compact KV-friendly index line; returns `""` when knowledge base is empty so idle turns incur 0 token bloat.
    func compactIndexLine(maxChars: Int = 220) -> String {
        guard maxChars >= 24 else { return "" }
        return lock.withLock {
            guard !pagesByRef.isEmpty || !draftsByID.isEmpty else { return "" }
            let totalChars = pagesByRef.values.reduce(0) { $0 + $1.totalCharCount }
            var headerParts: [String] = [
                "\(pagesByRef.count)页(\(Self.formatCharCount(totalChars)))"
            ]
            if !tablesByID.isEmpty {
                let sortedIDs = tablesByID.keys.sorted { Self.numericSuffix($0) < Self.numericSuffix($1) }
                if sortedIDs.count == 1 {
                    headerParts.append("表:\(sortedIDs[0])")
                } else if let first = sortedIDs.first, let last = sortedIDs.last {
                    headerParts.append("表:\(first)-\(last)")
                }
            }
            if !draftsByID.isEmpty {
                let sortedIDs = draftsByID.keys.sorted { Self.numericSuffix($0) < Self.numericSuffix($1) }
                if sortedIDs.count == 1 {
                    headerParts.append("稿:\(sortedIDs[0])")
                } else if let first = sortedIDs.first, let last = sortedIDs.last {
                    headerParts.append("稿:\(first)-\(last)")
                }
            }
            var result = "[KNOWLEDGE_INDEX] " + headerParts.joined(separator: " ")
            guard !pageOrder.isEmpty else {
                return result.count <= maxChars ? result : String(result.prefix(maxChars - 1)) + "…"
            }

            var pageItems: [String] = []
            for ref in pageOrder.reversed() {
                guard let page = pagesByRef[ref] else { continue }
                var tags: [String] = []
                if page.scrollScreens > 1 { tags.append("\(page.scrollScreens)屏") }
                if let firstTable = page.tables.first {
                    if page.tables.count == 1 {
                        tags.append(firstTable.id)
                    } else if let lastTable = page.tables.last {
                        tags.append("\(firstTable.id)-\(lastTable.id)")
                    }
                }
                let tagText = tags.isEmpty ? "" : "(\(tags.joined(separator: ",")))"
                let entry = "\(page.pageRef)「\(String(page.displayTitle.prefix(12)))」\(tagText)"
                let candidate = result + (pageItems.isEmpty ? " | " : " ") + (pageItems + [entry]).joined(separator: " ")
                if candidate.count > maxChars {
                    break
                }
                pageItems.append(entry)
            }
            if !pageItems.isEmpty {
                result += " | " + pageItems.joined(separator: " ")
            }
            return result.count <= maxChars ? result : String(result.prefix(maxChars - 1)) + "…"
        }
    }

    // MARK: - Sanitization & Overlap Deduplication (Zero Regex)

    static func sanitizeText(_ raw: String, maxChars: Int? = nil) -> String {
        guard !raw.isEmpty else { return "" }
        var text = SensitivePayloadFilter.redact(raw).redacted
        text = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        text = neutralizeDelimiterTags(text)
        text = collapseExcessBlankLines(text)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let maxChars, maxChars > 0, text.count > maxChars {
            text = String(text.prefix(maxChars))
        }
        return text
    }

    static func neutralizeDelimiterTags(_ raw: String) -> String {
        var out = raw
        for marker in blockedDelimiters {
            var searchStart = out.startIndex
            while let range = out.range(of: marker, options: .caseInsensitive, range: searchStart..<out.endIndex) {
                let matched = String(out[range])
                let replacement = matched
                    .replacingOccurrences(of: "[", with: "［")
                    .replacingOccurrences(of: "]", with: "］")
                out.replaceSubrange(range, with: replacement)
                searchStart = out.index(range.lowerBound, offsetBy: replacement.count)
            }
        }
        return out
    }

    static func sanitizeURL(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard var comps = URLComponents(string: raw),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else {
            return nil
        }
        comps.user = nil
        comps.password = nil
        if let items = comps.queryItems, !items.isEmpty {
            let safeItems = items.filter { !isAuthQueryName($0.name) }
            comps.queryItems = safeItems.isEmpty ? nil : safeItems
        }
        if let frag = comps.fragment?.lowercased(),
           frag.contains("access_token=") || frag.contains("id_token=") || frag.contains("token=") || frag.contains("code=") {
            comps.fragment = nil
        }
        guard let cleaned = comps.string else { return nil }
        return SensitivePayloadFilter.redact(cleaned).redacted
    }

    static func isAuthQueryName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if authQueryExactNames.contains(lower) { return true }
        return authQuerySubstrings.contains(where: { lower.contains($0) })
    }

    /// Character-class & line-window overlap deduplicator for stitching consecutive scroll chunks.
    /// Never drops genuinely new lines and strips repeated ~22% overlap bands + repeated sticky headers.
    static func deduplicateOverlap(existing: String, incoming: String) -> String {
        let base = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = incoming.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.isEmpty { return next }
        if next.isEmpty { return base }
        if base.contains(next) { return base }

        let baseLines = base.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        var nextLines = next.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !baseLines.isEmpty, !nextLines.isEmpty else { return base + "\n" + next }

        let normBase = baseLines.map(normalizeOverlapLine)
        var normNext = nextLines.map(normalizeOverlapLine)
        var overlap = findLineOverlapLength(normBase: normBase, normNext: normNext)

        // Only strip 1-4 repeated sticky top header lines when unstripped overlap is 0
        // and removing them uncovers a positive suffix overlap.
        if overlap == 0 {
            let recentBaseSet = Set(normBase.suffix(min(normBase.count, 32)).filter { $0.count >= 4 })
            var stickySkip = 0
            while stickySkip < min(4, nextLines.count) {
                let norm = normNext[stickySkip]
                if norm.count >= 4 && recentBaseSet.contains(norm) {
                    stickySkip += 1
                } else {
                    break
                }
            }
            if stickySkip > 0 && stickySkip < nextLines.count {
                let candidateNorm = Array(normNext.dropFirst(stickySkip))
                let candidateOverlap = findLineOverlapLength(normBase: normBase, normNext: candidateNorm)
                if candidateOverlap > 0 {
                    nextLines = Array(nextLines.dropFirst(stickySkip))
                    normNext = candidateNorm
                    overlap = candidateOverlap
                }
            }
        }

        if overlap > 0 {
            let appended = nextLines.dropFirst(overlap)
            if appended.isEmpty { return base }
            return base + "\n" + appended.joined(separator: "\n")
        }

        // Single-line / long-paragraph character overlap fallback.
        if baseLines.count == 1 || nextLines.count == 1 {
            let charOverlap = findCharOverlapLength(base: base, next: next)
            if charOverlap >= 24 {
                let tail = next.dropFirst(charOverlap).trimmingCharacters(in: .whitespacesAndNewlines)
                return tail.isEmpty ? base : base + tail
            }
        }

        return base + "\n" + nextLines.joined(separator: "\n")
    }

    // MARK: - Zero-Regex Tokenizer (CJK Bigrams + ASCII Tokens)

    static func tokenize(_ raw: String) -> [String] {
        guard !raw.isEmpty else { return [] }
        let scalars = Array(raw.unicodeScalars)
        var tokens: [String] = []
        var i = 0

        while i < scalars.count {
            let s = scalars[i]
            if isASCIITokenChar(s) {
                var j = i
                var word = ""
                var hasDot = false
                while j < scalars.count {
                    let cur = scalars[j]
                    if isASCIITokenChar(cur) {
                        let v = cur.value
                        let lower = (v >= 65 && v <= 90) ? v + 32 : v
                        if let ls = UnicodeScalar(lower) { word.unicodeScalars.append(ls) }
                        j += 1
                    } else if cur == ".", j + 1 < scalars.count, isASCIITokenChar(scalars[j + 1]) {
                        word.append(".")
                        hasDot = true
                        j += 1
                    } else {
                        break
                    }
                }
                if !word.isEmpty {
                    tokens.append(word)
                    if hasDot {
                        for part in word.split(separator: ".") where !part.isEmpty {
                            tokens.append(String(part))
                        }
                    }
                }
                i = j
            } else if isCJKIdeograph(s) {
                var run: [UnicodeScalar] = []
                var j = i
                while j < scalars.count && isCJKIdeograph(scalars[j]) {
                    run.append(scalars[j])
                    j += 1
                }
                if run.count == 1 {
                    tokens.append(String(run[0]))
                } else {
                    for k in 0..<(run.count - 1) {
                        var bg = ""
                        bg.unicodeScalars.append(run[k])
                        bg.unicodeScalars.append(run[k + 1])
                        tokens.append(bg)
                    }
                }
                i = j
            } else if s.properties.isAlphabetic {
                var word = ""
                var j = i
                while j < scalars.count && scalars[j].properties.isAlphabetic && !isCJKIdeograph(scalars[j]) && !scalars[j].isASCII {
                    word.unicodeScalars.append(scalars[j])
                    j += 1
                }
                let lower = word.lowercased()
                if lower.count >= 2 {
                    tokens.append(lower)
                }
                i = j
            } else {
                i += 1
            }
        }
        return tokens
    }

    // MARK: - Private Locked Helpers

    private func findMatchingPageLocked(
        appBundle: String,
        windowID: CGWindowID,
        windowTitle: String,
        urlSanitized: String?
    ) -> KBPage? {
        for ref in pageOrder.reversed() {
            guard let page = pagesByRef[ref] else { continue }
            guard page.appBundle == appBundle && page.windowID == windowID else { continue }
            if let url = urlSanitized, !url.isEmpty {
                if page.urlSanitized == url { return page }
            } else if page.urlSanitized == nil && page.windowTitle == windowTitle {
                return page
            }
        }
        return nil
    }

    private func registerTablesLocked(
        _ incoming: [KBTable],
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        startingLocalIndex: Int = 1
    ) -> [KBTable] {
        var out: [KBTable] = []
        var localIdx = startingLocalIndex
        for tbl in incoming {
            let tid = "T\(nextTableSequence)"
            nextTableSequence += 1
            let cleanTitle = Self.sanitizeText(tbl.title, maxChars: 160)
            let cleanHeaders = tbl.headers.map { Self.sanitizeText($0, maxChars: 240) }
            let cleanRows = tbl.rows.map { row in row.map { Self.sanitizeText($0, maxChars: 480) } }
            let anchor = tbl.anchor.map {
                EvidenceAnchor(
                    pageRef: pageRef,
                    pid: $0.pid > 0 ? $0.pid : pid,
                    windowID: $0.windowID != 0 ? $0.windowID : windowID,
                    scrollIdx: $0.scrollIdx,
                    heading: Self.sanitizeText($0.heading, maxChars: 160),
                    unitBBox: $0.unitBBox
                )
            }
            let registered = KBTable(
                id: tid,
                pageRef: pageRef,
                title: cleanTitle,
                headers: cleanHeaders,
                rows: cleanRows,
                anchor: anchor
            )
            tablesByID[tid] = registered
            scopedTablesByKey["\(pageRef).T\(localIdx)"] = tid
            localIdx += 1
            out.append(registered)
        }
        return out
    }

    private func removeTablesLocked(forPageRef pageRef: String) {
        let matchingIDs = tablesByID.values.filter { $0.pageRef == pageRef }.map(\.id)
        for tid in matchingIDs {
            tablesByID.removeValue(forKey: tid)
        }
        let prefix = "\(pageRef)."
        scopedTablesByKey = scopedTablesByKey.filter { !$0.key.hasPrefix(prefix) }
    }

    private func touchPageOrderLocked(_ pageRef: String) {
        pageOrder.removeAll { $0 == pageRef }
        pageOrder.append(pageRef)
    }

    private func enforcePageBudgetsLocked(protecting protectedRef: String) {
        while pagesByRef.count > maxPages || currentPageTotalCharsLocked() > maxTotalChars {
            guard let victim = pageOrder.first(where: { $0 != protectedRef }) else { break }
            removePageLocked(victim)
        }
    }

    private func removePageLocked(_ pageRef: String) {
        pagesByRef.removeValue(forKey: pageRef)
        pageOrder.removeAll { $0 == pageRef }
        removeTablesLocked(forPageRef: pageRef)
        removeDocsLocked(ownerRef: pageRef)
    }

    private func currentPageTotalCharsLocked() -> Int {
        pagesByRef.values.reduce(0) { $0 + $1.totalCharCount }
    }

    private func enforceDraftBudgetsLocked(protecting protectedID: String) {
        while draftsByID.count > maxDrafts || currentDraftTotalCharsLocked() > maxDraftTotalChars {
            guard let victim = draftOrder.first(where: { $0 != protectedID }) else { break }
            draftsByID.removeValue(forKey: victim)
            draftOrder.removeAll { $0 == victim }
            removeDocsLocked(ownerRef: victim)
        }
    }

    private func currentDraftTotalCharsLocked() -> Int {
        draftsByID.values.reduce(0) { $0 + $1.content.count + $1.instruction.count }
    }

    private func removeDocsLocked(ownerRef: String) {
        guard let ids = docIDsByOwner.removeValue(forKey: ownerRef) else { return }
        for id in ids {
            guard let doc = docsByID.removeValue(forKey: id) else { continue }
            totalDocLength = max(0, totalDocLength - doc.length)
            for token in doc.termFreqs.keys {
                guard var postings = invertedIndex[token] else { continue }
                postings.removeValue(forKey: id)
                if postings.isEmpty {
                    invertedIndex.removeValue(forKey: token)
                } else {
                    invertedIndex[token] = postings
                }
            }
        }
    }

    private func addDocLocked(
        ownerRef: String,
        kind: IndexDocKind,
        bodyText: String,
        boostedTitleText: String,
        previewText: String
    ) {
        var freqs: [String: Double] = [:]
        let bodyTokens = Self.tokenize(bodyText)
        for tok in bodyTokens {
            freqs[tok, default: 0.0] += 1.0
        }
        let titleTokens = Self.tokenize(boostedTitleText)
        for tok in titleTokens {
            freqs[tok, default: 0.0] += 1.4
        }
        let length = max(1, bodyTokens.count + titleTokens.count)
        guard !freqs.isEmpty else { return }

        let id = nextDocID
        nextDocID += 1
        let doc = IndexDoc(
            id: id,
            kind: kind,
            ownerRef: ownerRef,
            length: length,
            termFreqs: freqs,
            previewText: previewText
        )
        docsByID[id] = doc
        docIDsByOwner[ownerRef, default: []].append(id)
        totalDocLength += length
        for (tok, tf) in freqs {
            invertedIndex[tok, default: [:]][id] = tf
        }
    }

    private func reindexPageLocked(_ page: KBPage) {
        removeDocsLocked(ownerRef: page.pageRef)
        let titleSeed = ([page.windowTitle, page.appName] + page.headings).joined(separator: " ")

        if !page.scrollChunks.isEmpty {
            for (idx, chunk) in page.scrollChunks.enumerated() {
                let anchor = page.anchors.first(where: { $0.scrollIdx == chunk.scrollIdx && $0.heading == chunk.heading })
                    ?? page.anchors.first(where: { $0.scrollIdx == chunk.scrollIdx })
                    ?? EvidenceAnchor(
                        pageRef: page.pageRef,
                        pid: page.anchors.first?.pid ?? 0,
                        windowID: page.windowID,
                        scrollIdx: chunk.scrollIdx,
                        heading: chunk.heading,
                        unitBBox: chunk.unitBBox
                    )
                addDocLocked(
                    ownerRef: page.pageRef,
                    kind: .chunk(pageRef: page.pageRef, chunkIdx: idx, heading: chunk.heading, anchor: anchor),
                    bodyText: chunk.text,
                    boostedTitleText: chunk.heading + " " + page.windowTitle,
                    previewText: chunk.text
                )
            }
        } else if !page.verbatimText.isEmpty {
            addDocLocked(
                ownerRef: page.pageRef,
                kind: .page(pageRef: page.pageRef, heading: page.headings.first ?? page.displayTitle, anchor: page.anchors.first),
                bodyText: page.verbatimText,
                boostedTitleText: titleSeed,
                previewText: page.verbatimText
            )
        }

        for table in page.tables {
            var cells: [String] = []
            cells.append(contentsOf: table.headers)
            for row in table.rows {
                cells.append(contentsOf: row)
            }
            let tableBody = cells.joined(separator: " ")
            addDocLocked(
                ownerRef: page.pageRef,
                kind: .table(pageRef: page.pageRef, tableID: table.id, title: table.title, anchor: table.anchor),
                bodyText: tableBody,
                boostedTitleText: table.title + " " + table.headers.joined(separator: " ") + " " + page.windowTitle,
                previewText: table.toMarkdown(maxRows: 12)
            )
        }
    }

    private func reindexDraftLocked(_ draft: KBDraft) {
        removeDocsLocked(ownerRef: draft.id)
        addDocLocked(
            ownerRef: draft.id,
            kind: .draft(draftID: draft.id, instruction: draft.instruction),
            bodyText: draft.content,
            boostedTitleText: draft.instruction,
            previewText: draft.content
        )
    }

    private func formatDirectPageRecallLocked(
        page: KBPage,
        section: String?,
        query: String,
        totalPages: Int,
        totalTables: Int,
        totalDrafts: Int
    ) -> KBRecallResult {
        var chunks = page.scrollChunks
        if let section, !section.isEmpty {
            chunks = chunks.filter {
                $0.heading.lowercased().contains(section) || $0.text.lowercased().contains(section)
            }
        }
        var lines: [String] = ["[\(page.pageRef) · \(page.displayTitle) · \(page.tier.rawValue) · \(page.scrollScreens)屏]"]
        var anchors: [EvidenceAnchor] = []
        if !page.headings.isEmpty {
            lines.append("标题：" + page.headings.prefix(12).joined(separator: " / "))
        }
        if !page.tables.isEmpty {
            for tbl in page.tables.prefix(3) {
                lines.append(tbl.toMarkdown(maxRows: 12))
                if let a = tbl.anchor { anchors.append(a) }
            }
        }
        if !chunks.isEmpty {
            for chunk in chunks.prefix(4) {
                let headingTag = chunk.heading.isEmpty ? "" : " · 「\(chunk.heading)」"
                lines.append("[scroll#\(chunk.scrollIdx)\(headingTag)]\n\(chunk.text)")
                anchors.append(EvidenceAnchor(
                    pageRef: page.pageRef,
                    pid: page.anchors.first?.pid ?? 0,
                    windowID: page.windowID,
                    scrollIdx: chunk.scrollIdx,
                    heading: chunk.heading,
                    unitBBox: chunk.unitBBox
                ))
            }
        } else if !page.verbatimText.isEmpty {
            lines.append(page.verbatimText)
            if let firstAnchor = page.anchors.first { anchors.append(firstAnchor) }
        }
        let body = Self.boundedExcerpt(lines.joined(separator: "\n\n"), maxChars: Self.maxRecallOutputChars)
        let hit = KBRecallHit(pageRef: page.pageRef, tableRef: page.tables.first?.id, draftRef: nil, score: 100.0, excerpt: body, anchor: anchors.first, tableMarkdown: page.tables.first?.toMarkdown(maxRows: 12))
        return KBRecallResult(query: query, hits: [hit], formattedText: body, anchors: anchors, totalPages: totalPages, totalTables: totalTables, totalDrafts: totalDrafts)
    }

    private func buildRecallHitLocked(
        doc: IndexDoc,
        score: Double,
        queryTokens: [String],
        maxChars: Int
    ) -> KBRecallHit {
        switch doc.kind {
        case .chunk(let pageRef, _, let heading, let anchor):
            let header = anchor.map { "[\($0.compactLabel)]" } ?? "[\(pageRef)\(heading.isEmpty ? "" : " · 「\(heading)」")]"
            let excerpt = Self.extractBestWindow(from: doc.previewText, queryTokens: queryTokens, maxChars: max(80, maxChars - header.count - 2))
            return KBRecallHit(pageRef: pageRef, tableRef: nil, draftRef: nil, score: score, excerpt: "\(header)\n\(excerpt)", anchor: anchor, tableMarkdown: nil)

        case .page(let pageRef, let heading, let anchor):
            let header = "[\(pageRef)\(heading.isEmpty ? "" : " · 「\(heading)」")]"
            let excerpt = Self.extractBestWindow(from: doc.previewText, queryTokens: queryTokens, maxChars: max(80, maxChars - header.count - 2))
            return KBRecallHit(pageRef: pageRef, tableRef: nil, draftRef: nil, score: score, excerpt: "\(header)\n\(excerpt)", anchor: anchor, tableMarkdown: nil)

        case .table(let pageRef, let tableID, _, let anchor):
            let md = tablesByID[tableID]?.toMarkdown(maxRows: 14) ?? doc.previewText
            let anchorText = anchor.map { " (\($0.compactLabel))" } ?? ""
            let header = "[\(pageRef).\(tableID)\(anchorText)]"
            let body = Self.boundedExcerpt("\(header)\n\(md)", maxChars: maxChars)
            return KBRecallHit(pageRef: pageRef, tableRef: tableID, draftRef: nil, score: score, excerpt: body, anchor: anchor, tableMarkdown: md)

        case .draft(let draftID, let instruction):
            let sourceRef = draftsByID[draftID]?.sourcePageRefs.first ?? ""
            let header = "[\(draftID) · 稿件 · 「\(String(instruction.prefix(24)))」]"
            let excerpt = Self.extractBestWindow(from: doc.previewText, queryTokens: queryTokens, maxChars: max(80, maxChars - header.count - 2))
            return KBRecallHit(pageRef: sourceRef, tableRef: nil, draftRef: draftID, score: score, excerpt: "\(header)\n\(excerpt)", anchor: nil, tableMarkdown: nil)
        }
    }

    // MARK: - String & Similarity Helpers (Zero Regex)

    private static func isASCIITokenChar(_ u: UnicodeScalar) -> Bool {
        (u.value >= 48 && u.value <= 57)
            || (u.value >= 65 && u.value <= 90)
            || (u.value >= 97 && u.value <= 122)
            || u == "_"
    }

    private static func isCJKIdeograph(_ u: UnicodeScalar) -> Bool {
        let v = u.value
        return (v >= 0x4E00 && v <= 0x9FFF)
            || (v >= 0x3400 && v <= 0x4DBF)
            || (v >= 0x20000 && v <= 0x2A6DF)
            || (v >= 0xF900 && v <= 0xFAFF)
    }

    private static func collapseExcessBlankLines(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        var out: [Substring] = []
        out.reserveCapacity(lines.count)
        var emptyStreak = 0
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces).isEmpty {
                emptyStreak += 1
                if emptyStreak <= 1 {
                    out.append("")
                }
            } else {
                emptyStreak = 0
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }

    private static func normalizeOverlapLine(_ line: String) -> String {
        var out = ""
        out.reserveCapacity(line.count)
        for scalar in line.unicodeScalars {
            if scalar.properties.isWhitespace { continue }
            if scalar.properties.generalCategory == .dashPunctuation
                || scalar.properties.generalCategory == .connectorPunctuation
                || scalar == "|" || scalar == "｜" || scalar == "│" || scalar == "·" {
                continue
            }
            if scalar.isASCII {
                let v = scalar.value
                let lower = (v >= 65 && v <= 90) ? v + 32 : v
                if let ls = UnicodeScalar(lower) { out.unicodeScalars.append(ls) }
            } else {
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    private static func extractDigits(_ s: String) -> String {
        var out = ""
        for scalar in s.unicodeScalars where scalar.value >= 48 && scalar.value <= 57 {
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    private static func lineSimilarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        if a.isEmpty || b.isEmpty { return 0.0 }
        // Numeric-safe gate: rows with differing ASCII digits (prices, SKUs, order IDs) never fuzzy-merge.
        let digitsA = extractDigits(a)
        let digitsB = extractDigits(b)
        if (!digitsA.isEmpty || !digitsB.isEmpty) && digitsA != digitsB { return 0.0 }
        let minLen = min(a.count, b.count)
        let maxLen = max(a.count, b.count)
        if Double(minLen) / Double(maxLen) < 0.72 { return 0.0 }
        if a.contains(b) || b.contains(a) { return Double(minLen) / Double(maxLen) }
        // Fast bigram Jaccard for minor OCR jitter between overlap frames
        let bgA = charBigrams(a)
        let bgB = charBigrams(b)
        if bgA.isEmpty || bgB.isEmpty { return 0.0 }
        let inter = bgA.intersection(bgB).count
        let union = bgA.count + bgB.count - inter
        return union > 0 ? Double(inter) / Double(union) : 0.0
    }

    private static func charBigrams(_ s: String) -> Set<String> {
        let chars = Array(s)
        guard chars.count >= 2 else { return s.isEmpty ? [] : [s] }
        var out = Set<String>()
        out.reserveCapacity(chars.count)
        for i in 0..<(chars.count - 1) {
            out.insert(String([chars[i], chars[i + 1]]))
        }
        return out
    }

    private static func findLineOverlapLength(normBase: [String], normNext: [String]) -> Int {
        let maxK = min(normBase.count, normNext.count, 40)
        guard maxK >= 1 else { return 0 }
        for k in stride(from: maxK, through: 1, by: -1) {
            if k == 1 {
                if normBase[normBase.count - 1] == normNext[0] {
                    return 1
                }
                continue
            }
            var matched = 0
            for offset in 0..<k {
                let a = normBase[normBase.count - k + offset]
                let b = normNext[offset]
                if lineSimilarity(a, b) >= 0.85 {
                    matched += 1
                }
            }
            if Double(matched) / Double(k) >= 0.85 {
                return k
            }
        }
        return 0
    }

    private static func findCharOverlapLength(base: String, next: String) -> Int {
        let baseChars = Array(base)
        let nextChars = Array(next)
        let maxLen = min(baseChars.count, nextChars.count, 800)
        guard maxLen >= 24 else { return 0 }
        for len in stride(from: maxLen, through: 24, by: -1) {
            var same = true
            let start = baseChars.count - len
            for i in 0..<len {
                if baseChars[start + i] != nextChars[i] {
                    same = false
                    break
                }
            }
            if same { return len }
        }
        return 0
    }

    private static func truncatePreservingTailIfNeeded(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars))
    }

    private static func boundedExcerpt(_ text: String, maxChars: Int) -> String {
        guard maxChars > 1 else { return "" }
        if text.count <= maxChars { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    private static func extractBestWindow(from text: String, queryTokens: [String], maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let tokenSet = Set(queryTokens)
        var bestIdx = 0
        var bestScore = -1
        for (idx, line) in lines.enumerated() {
            let lineTokens = Set(tokenize(line))
            let hits = lineTokens.intersection(tokenSet).count
            if hits > bestScore {
                bestScore = hits
                bestIdx = idx
            }
        }
        var chosen: [String] = []
        var used = 0
        let start = max(0, bestIdx - 1)
        for idx in start..<lines.count {
            let line = lines[idx]
            let cost = line.count + (chosen.isEmpty ? 0 : 1)
            if used + cost > maxChars {
                if chosen.isEmpty {
                    return boundedExcerpt(line, maxChars: maxChars)
                }
                break
            }
            chosen.append(line)
            used += cost
        }
        return chosen.joined(separator: "\n")
    }

    private static func dedupePreserveOrder(_ items: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in items where seen.insert(item).inserted {
            out.append(item)
        }
        return out
    }

    private static func dedupeAnchors(_ items: [EvidenceAnchor]) -> [EvidenceAnchor] {
        var out: [EvidenceAnchor] = []
        for item in items where !out.contains(item) {
            out.append(item)
        }
        return out
    }

    private static func retargetAnchors(_ anchors: [EvidenceAnchor], pageRef: String, pid: pid_t, windowID: CGWindowID) -> [EvidenceAnchor] {
        anchors.map {
            EvidenceAnchor(
                pageRef: pageRef,
                pid: $0.pid > 0 ? $0.pid : pid,
                windowID: $0.windowID != 0 ? $0.windowID : windowID,
                scrollIdx: $0.scrollIdx,
                heading: Self.sanitizeText($0.heading, maxChars: 160),
                unitBBox: $0.unitBBox
            )
        }
    }

    private static func isDuplicateTable(_ candidate: KBTable, in existing: [KBTable]) -> Bool {
        existing.contains {
            $0.headers == candidate.headers && $0.rows == candidate.rows
        }
    }

    private static func formatCharCount(_ count: Int) -> String {
        if count < 1_000 { return "\(count)字" }
        if count < 10_000 {
            let k = Double(count) / 1_000.0
            return String(format: "%.1fk字", k)
        }
        return "\(count / 1_000)k字"
    }

    private static func numericSuffix(_ ref: String) -> Int {
        var value = 0
        for scalar in ref.unicodeScalars where scalar.value >= 48 && scalar.value <= 57 {
            value = value * 10 + Int(scalar.value - 48)
        }
        return value
    }
}
