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
    let rowScrollIndices: [Int]
    let conflicts: [String]

    init(
        id: String,
        pageRef: String,
        title: String,
        headers: [String],
        rows: [[String]],
        anchor: EvidenceAnchor? = nil,
        rowScrollIndices: [Int] = [],
        conflicts: [String] = []
    ) {
        self.id = id
        self.pageRef = pageRef
        self.title = title
        self.headers = headers
        self.rows = rows
        self.anchor = anchor
        self.rowScrollIndices = rowScrollIndices
        self.conflicts = conflicts
    }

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
        if !conflicts.isEmpty {
            lines.append("> ⚠️ 跨屏冲突：" + conflicts.prefix(4).joined(separator: "；"))
        }
        return lines.joined(separator: "\n")
    }

    /// Renders up to `maxRows` (default 250) into Markdown; when the full table exceeds `maxChars`,
    /// preserves the header/separator and selects the highest query-relevance rows (or balanced
    /// head+tail rows if no query terms match) without ever dropping the table or slicing data rows mid-pipe.
    func toMarkdownWindowed(
        maxRows: Int = SessionKnowledgeBase.maxRowsPerTable,
        maxChars: Int,
        query: String = ""
    ) -> String {
        let capRows = max(0, min(maxRows, SessionKnowledgeBase.maxRowsPerTable))
        let charBudget = max(96, maxChars)
        let full = toMarkdown(maxRows: capRows)
        if full.count <= charBudget {
            return full
        }

        let colCount = columnCount
        guard colCount > 0 else { return "" }
        let normalizedHeaders: [String] = headers.isEmpty
            ? (1...colCount).map { "列\($0)" }
            : Self.padRow(headers, to: colCount)

        let tableHead = "| " + normalizedHeaders.map(Self.escapeMarkdownCell).joined(separator: " | ") + " |"
        let tableSep = "| " + Array(repeating: "---", count: colCount).joined(separator: " | ") + " |"
        let baseHeaderLines = [tableHead, tableSep]
        let baseHeaderBlock = baseHeaderLines.joined(separator: "\n")

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let titleHeaderLines: [String] = cleanTitle.isEmpty
            ? baseHeaderLines
            : ["### \(Self.escapeMarkdownCell(cleanTitle)) (\(id))", tableHead, tableSep]
        let titleHeaderBlock = titleHeaderLines.joined(separator: "\n")

        let candidateRows = Array(rows.prefix(capRows))
        let renderedRows: [String] = candidateRows.map { row in
            "| " + Self.padRow(row, to: colCount).map(Self.escapeMarkdownCell).joined(separator: " | ") + " |"
        }

        // Drop `### Title (id)` first if it overflows `charBudget` or crowds out row 0 while `tableHead + tableSep + row0` fits.
        let minRowCost = renderedRows.first.map { 1 + $0.count } ?? 0
        let useTitle: Bool
        if cleanTitle.isEmpty {
            useTitle = false
        } else if titleHeaderBlock.count + minRowCost <= charBudget {
            useTitle = true
        } else if baseHeaderBlock.count + minRowCost <= charBudget {
            useTitle = false
        } else {
            useTitle = titleHeaderBlock.count <= charBudget
        }
        let headerLines = useTitle ? titleHeaderLines : baseHeaderLines
        let headerBlock = useTitle ? titleHeaderBlock : baseHeaderBlock

        if headerBlock.count >= charBudget {
            return String(headerBlock.prefix(max(1, charBudget - 1))) + "…"
        }
        guard !candidateRows.isEmpty else { return headerBlock }

        let weightedQuery = SessionKnowledgeBase.tokenizeWeighted(query)
        var queryWeights: [String: Double] = [:]
        for item in weightedQuery {
            queryWeights[item.token] = max(queryWeights[item.token] ?? 0.0, item.weight)
        }

        func footerLine(keptCount: Int, usedQuery: Bool) -> String {
            let reason = usedQuery ? "按查询保留" : "保留关键"
            return "…（共 \(rows.count) 行，\(reason) \(keptCount) 行）"
        }

        func canFitRow(_ rowIdx: Int, currentUsed: Int, currentCount: Int, usedQuery: Bool) -> Bool {
            let nextCount = currentCount + 1
            let rowCost = 1 + renderedRows[rowIdx].count
            let footerCost = nextCount < rows.count ? (1 + footerLine(keptCount: nextCount, usedQuery: usedQuery).count) : 0
            if headerBlock.count + currentUsed + rowCost + footerCost <= charBudget {
                return true
            }
            // Accept row 0 without footer ONLY if the complete un-sliced row fits cleanly under `charBudget`.
            if currentCount == 0 && headerBlock.count + rowCost <= charBudget {
                return true
            }
            return false
        }

        var chosenIndices: [Int] = []
        var usedRowChars = 0
        var usedQuerySelection = false

        if !queryWeights.isEmpty {
            let scored: [(idx: Int, score: Double)] = candidateRows.enumerated().map { idx, row in
                let rowTokens = Set(SessionKnowledgeBase.tokenize(row.joined(separator: " ")))
                var s = 0.0
                for tok in rowTokens {
                    if let w = queryWeights[tok] { s += w }
                }
                return (idx, s)
            }
            let matching = scored.filter { $0.score > 0 }.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.idx < rhs.idx
            }
            if !matching.isEmpty {
                usedQuerySelection = true
                var pickedSet = Set<Int>()
                for item in matching {
                    if canFitRow(item.idx, currentUsed: usedRowChars, currentCount: chosenIndices.count, usedQuery: true) {
                        chosenIndices.append(item.idx)
                        pickedSet.insert(item.idx)
                        usedRowChars += 1 + renderedRows[item.idx].count
                    }
                }
                // Fill remaining room with top/bottom context rows if budget still allows.
                var fillOrder: [Int] = []
                if !pickedSet.contains(0) { fillOrder.append(0) }
                if candidateRows.count > 1 && !pickedSet.contains(candidateRows.count - 1) {
                    fillOrder.append(candidateRows.count - 1)
                }
                for idx in 1..<(candidateRows.count - 1) where !pickedSet.contains(idx) {
                    fillOrder.append(idx)
                }
                for idx in fillOrder {
                    if canFitRow(idx, currentUsed: usedRowChars, currentCount: chosenIndices.count, usedQuery: true) {
                        chosenIndices.append(idx)
                        pickedSet.insert(idx)
                        usedRowChars += 1 + renderedRows[idx].count
                    }
                }
            }
        }

        if chosenIndices.isEmpty {
            // Balanced head + tail selection so opening records and bottom totals/summaries both stay visible.
            var headIdx = 0
            var tailIdx = candidateRows.count - 1
            var takeHead = true
            while headIdx <= tailIdx {
                let idx = takeHead ? headIdx : tailIdx
                if canFitRow(idx, currentUsed: usedRowChars, currentCount: chosenIndices.count, usedQuery: false) {
                    chosenIndices.append(idx)
                    usedRowChars += 1 + renderedRows[idx].count
                    if takeHead { headIdx += 1 } else { tailIdx -= 1 }
                    takeHead.toggle()
                } else {
                    break
                }
            }
        }

        chosenIndices.sort()
        var outLines = headerLines
        var currentLen = headerBlock.count
        for idx in chosenIndices {
            let line = renderedRows[idx]
            outLines.append(line)
            currentLen += 1 + line.count
        }
        if chosenIndices.count < rows.count {
            let fLine = footerLine(keptCount: chosenIndices.count, usedQuery: usedQuerySelection)
            if currentLen + 1 + fLine.count <= charBudget {
                outLines.append(fLine)
                currentLen += 1 + fLine.count
            }
        }
        if !conflicts.isEmpty {
            let conflictLine = "> ⚠️ 跨屏冲突：" + conflicts.prefix(2).joined(separator: "；")
            if currentLen + 1 + conflictLine.count <= charBudget {
                outLines.append(conflictLine)
            }
        }
        return outLines.joined(separator: "\n")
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
    let linkedSummary: String?

    init(
        query: String,
        hits: [KBRecallHit],
        formattedText: String,
        anchors: [EvidenceAnchor],
        totalPages: Int,
        totalTables: Int,
        totalDrafts: Int,
        linkedSummary: String? = nil
    ) {
        self.query = query
        self.hits = hits
        self.formattedText = formattedText
        self.anchors = anchors
        self.totalPages = totalPages
        self.totalTables = totalTables
        self.totalDrafts = totalDrafts
        self.linkedSummary = linkedSummary
    }

    var isEmpty: Bool { hits.isEmpty }
}

// MARK: - HyMEM Zero-Regex Pure-RAM Cross-Page Symbolic Entity Graph

/// Pure-RAM symbolic entity inverted graph linking pages via exact domain/path, version,
/// issue/PR/commit/code identifier, currency, table-key, and named entities.
/// - Zero regex: strictly single-pass `UnicodeScalar` scanning.
/// - Strictly runs AFTER `sanitizeText`, `sanitizeChunkSeams`, and `sanitizeURL`.
/// - Capped at `<= 32` entities per page; skips hub entities appearing in `> 8` pages during traversal.
struct SymbolicEntityIndex: Sendable {
    static let maxEntitiesPerPage = 32
    static let maxHubPageCount = 8
    static let maxLinkedSummaryChars = 120

    struct EntityRecord: Equatable, Sendable {
        let key: String
        let display: String
        let priority: Int
    }

    struct HopLink: Equatable, Sendable {
        let fromPageRef: String
        let toPageRef: String
        let entityKey: String
        let entityDisplay: String
        let idf: Double
        let boost: Double
    }

    private static let blockedFragments: [String] = [
        "redacted", "已隐藏", "observation_only", "knowledge_index", "turn_context_delta",
        "scratchpad_data", "password", "passwd", "apikey", "api_key", "access_token",
        "refresh_token", "client_secret", "authorization", "bearer", "github_pat_"
    ]

    private static let genericStopwords: Set<String> = [
        "the", "and", "for", "with", "from", "that", "this", "have", "will", "into",
        "true", "false", "null", "none", "http", "https", "www", "html", "text",
        "page", "home", "menu", "next", "prev", "back", "open", "close", "save",
        "edit", "view", "help", "file", "data", "item", "list", "note", "info",
        "table", "total", "count", "value", "price", "name", "type", "status",
        "summary", "overview", "details", "description", "unknown", "default",
        "概述", "简介", "说明", "备注", "详情", "总计", "合计", "小计", "项目",
        "名称", "类型", "状态", "时间", "日期", "编号", "序号", "操作", "内容",
        "正文", "标题", "目录", "首页", "更多", "全部", "其他", "其它", "未知"
    ]

    private static let knownCodeExtensions: Set<String> = [
        "swift", "rs", "ts", "tsx", "js", "jsx", "py", "go", "java", "kt", "c", "h",
        "cpp", "hpp", "json", "yaml", "yml", "toml", "md", "sql", "sh", "xml", "csv", "tsv"
    ]

    private var pageToEntities: [String: [String]] = [:]
    private var entityToPages: [String: Set<String>] = [:]
    private var entityDisplay: [String: String] = [:]

    var entityCount: Int { entityToPages.count }
    var indexedPageCount: Int { pageToEntities.count }

    func entities(forPageRef pageRef: String) -> [String] {
        pageToEntities[pageRef] ?? []
    }

    func displayName(forEntityKey key: String) -> String {
        entityDisplay[key] ?? key
    }

    func pageRefs(forEntityKey key: String) -> Set<String> {
        entityToPages[key] ?? []
    }

    func linkedPageRefs(forPageRef pageRef: String) -> Set<String> {
        guard let keys = pageToEntities[pageRef] else { return [] }
        var out = Set<String>()
        for key in keys {
            guard let pages = entityToPages[key], pages.count > 1, pages.count <= Self.maxHubPageCount else {
                continue
            }
            for other in pages where other != pageRef {
                out.insert(other)
            }
        }
        return out
    }

    mutating func upsertPage(_ page: KBPage) {
        removePage(page.pageRef)
        let extracted = Self.extractEntities(from: page, maxEntities: Self.maxEntitiesPerPage)
        guard !extracted.isEmpty else { return }
        var keys: [String] = []
        keys.reserveCapacity(extracted.count)
        for rec in extracted {
            keys.append(rec.key)
            entityToPages[rec.key, default: []].insert(page.pageRef)
            if entityDisplay[rec.key] == nil {
                entityDisplay[rec.key] = rec.display
            }
        }
        pageToEntities[page.pageRef] = keys
    }

    mutating func removePage(_ pageRef: String) {
        guard let keys = pageToEntities.removeValue(forKey: pageRef) else { return }
        for key in keys {
            guard var postings = entityToPages[key] else { continue }
            postings.remove(pageRef)
            if postings.isEmpty {
                entityToPages.removeValue(forKey: key)
                entityDisplay.removeValue(forKey: key)
            } else {
                entityToPages[key] = postings
            }
        }
    }

    mutating func clearAll() {
        pageToEntities.removeAll()
        entityToPages.removeAll()
        entityDisplay.removeAll()
    }

    /// Computes 1-hop entity boosts from seed pages: `0.45 * seedScore * idf_e`.
    /// Ignores overly generic hub entities appearing in `> 8` pages.
    func computeOneHopBoosts(
        seedScoresByPage: [(pageRef: String, score: Double)],
        totalPageCount: Int,
        validPageRefs: Set<String>
    ) -> (boostByPage: [String: Double], links: [HopLink]) {
        guard !seedScoresByPage.isEmpty, totalPageCount >= 2 else { return ([:], []) }
        let n = Double(max(1, totalPageCount))
        var boostByPage: [String: Double] = [:]
        var links: [HopLink] = []
        var seenEdges = Set<String>()

        for (seedRef, seedScore) in seedScoresByPage where seedScore > 0 {
            guard let seedEntities = pageToEntities[seedRef], !seedEntities.isEmpty else { continue }
            for key in seedEntities {
                guard let postings = entityToPages[key], postings.count >= 2, postings.count <= Self.maxHubPageCount else {
                    continue
                }
                let df = Double(postings.count)
                let idf = log(1.0 + (n - df + 0.5) / (df + 0.5))
                let hopBoost = 0.45 * seedScore * idf
                guard hopBoost > 0 else { continue }
                let display = entityDisplay[key] ?? key
                for neighbor in postings where neighbor != seedRef && validPageRefs.contains(neighbor) {
                    let edgeKey = "\(seedRef)|\(neighbor)|\(key)"
                    guard seenEdges.insert(edgeKey).inserted else { continue }
                    boostByPage[neighbor, default: 0.0] += hopBoost
                    links.append(HopLink(
                        fromPageRef: seedRef,
                        toPageRef: neighbor,
                        entityKey: key,
                        entityDisplay: display,
                        idf: idf,
                        boost: hopBoost
                    ))
                }
            }
        }
        return (boostByPage, links)
    }

    static func formatLinkedSummary(
        links: [HopLink],
        surfacedPageRefs: Set<String>,
        maxChars: Int = maxLinkedSummaryChars
    ) -> String? {
        let cap = max(24, maxChars)
        let relevant = links.filter { surfacedPageRefs.contains($0.toPageRef) }
        guard !relevant.isEmpty else { return nil }

        let ordered = relevant.sorted { lhs, rhs in
            if lhs.boost != rhs.boost { return lhs.boost > rhs.boost }
            if lhs.fromPageRef != rhs.fromPageRef { return lhs.fromPageRef < rhs.fromPageRef }
            if lhs.toPageRef != rhs.toPageRef { return lhs.toPageRef < rhs.toPageRef }
            return lhs.entityKey < rhs.entityKey
        }

        var seenPairs = Set<String>()
        var items: [String] = []
        let prefix = "[LINKED: "
        let suffix = "]"

        for link in ordered {
            let a = min(link.fromPageRef, link.toPageRef)
            let b = max(link.fromPageRef, link.toPageRef)
            let dedupeKey = "\(a)|\(b)|\(link.entityKey)"
            guard seenPairs.insert(dedupeKey).inserted else { continue }

            let shortEntity = link.entityDisplay.count <= 20
                ? link.entityDisplay
                : String(link.entityDisplay.prefix(19)) + "…"
            let candidateItem = "\(link.fromPageRef)↔\(link.toPageRef)(\(shortEntity))"
            let nextJoined = items.isEmpty ? candidateItem : (items.joined(separator: ", ") + ", " + candidateItem)
            if prefix.count + nextJoined.count + suffix.count <= cap {
                items.append(candidateItem)
            } else if items.isEmpty {
                let avail = cap - prefix.count - suffix.count - link.fromPageRef.count - link.toPageRef.count - 3
                if avail >= 3 {
                    let clipped = String(link.entityDisplay.prefix(max(1, avail - 1))) + "…"
                    items.append("\(link.fromPageRef)↔\(link.toPageRef)(\(clipped))")
                }
                break
            } else {
                break
            }
        }
        guard !items.isEmpty else { return nil }
        return prefix + items.joined(separator: ", ") + suffix
    }

    // MARK: - Zero-Regex Entity Extraction (Strictly Post-Sanitization)

    static func extractEntities(from page: KBPage, maxEntities: Int = maxEntitiesPerPage) -> [EntityRecord] {
        var ranked: [String: (display: String, priority: Int, freq: Int)] = [:]

        func record(_ rawDisplay: String, priority: Int) {
            let trimmed = rawDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 64 else { return }
            let key = canonicalKey(trimmed)
            guard isSafeEntity(key: key, raw: trimmed) else { return }
            if var existing = ranked[key] {
                existing.freq += 1
                if priority > existing.priority {
                    existing.priority = priority
                    existing.display = trimmed
                }
                ranked[key] = existing
            } else {
                ranked[key] = (display: trimmed, priority: priority, freq: 1)
            }
        }

        // 1. Sanitized page URL -> canonical host/path entity (no query params or credentials).
        if let urlStr = page.urlSanitized, let urlEntity = normalizeURLEntity(urlStr) {
            record(urlEntity, priority: 95)
        }

        // 2. Table titles & key-column (col 0) entities (high signal for cross-page tabular joins).
        for table in page.tables {
            let cleanTitle = table.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleanTitle.count >= 2 && cleanTitle.count <= 28 {
                record(cleanTitle, priority: 78)
            }
            for row in table.rows.prefix(64) {
                guard let keyCell = row.first?.trimmingCharacters(in: .whitespacesAndNewlines),
                      keyCell.count >= 2, keyCell.count <= 32,
                      !isPureNumberLike(keyCell) else { continue }
                record(keyCell, priority: 84)
            }
        }

        // 3. Headings & window title.
        for heading in page.headings.prefix(16) {
            extractFromText(heading, basePriorityBoost: 8, into: record)
            let h = heading.trimmingCharacters(in: .whitespacesAndNewlines)
            if h.count >= 2 && h.count <= 24 && isCompactNamedPhrase(h) {
                record(h, priority: 72)
            }
        }
        if !page.windowTitle.isEmpty {
            extractFromText(page.windowTitle, basePriorityBoost: 6, into: record)
        }

        // 4. Body text: strictly prefer seam-sanitized `scrollChunks` when present so cross-seam secrets can never enter.
        if !page.scrollChunks.isEmpty {
            for chunk in page.scrollChunks {
                extractFromText(chunk.text, basePriorityBoost: 0, into: record)
            }
        } else if !page.verbatimText.isEmpty {
            extractFromText(page.verbatimText, basePriorityBoost: 0, into: record)
        }

        // Also scan non-key table cells for symbolic tokens (versions, IDs, currencies, URLs).
        for table in page.tables {
            for row in table.rows.prefix(64) {
                for cell in row.dropFirst() where !cell.isEmpty {
                    extractFromText(cell, basePriorityBoost: 2, into: record)
                }
            }
        }

        let sorted = ranked.map { (key: $0.key, display: $0.value.display, priority: $0.value.priority, freq: $0.value.freq) }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                if lhs.freq != rhs.freq { return lhs.freq > rhs.freq }
                return lhs.key < rhs.key
            }
        return sorted.prefix(max(1, maxEntities)).map {
            EntityRecord(key: $0.key, display: $0.display, priority: $0.priority)
        }
    }

    static func extractEntities(fromText text: String, maxEntities: Int = maxEntitiesPerPage) -> [EntityRecord] {
        let sanitizedText = SessionKnowledgeBase.sanitizeText(text)
        var ranked: [String: (display: String, priority: Int, freq: Int)] = [:]
        func record(_ rawDisplay: String, priority: Int) {
            let trimmed = rawDisplay.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2, trimmed.count <= 64 else { return }
            let key = canonicalKey(trimmed)
            guard isSafeEntity(key: key, raw: trimmed) else { return }
            if var existing = ranked[key] {
                existing.freq += 1
                if priority > existing.priority {
                    existing.priority = priority
                    existing.display = trimmed
                }
                ranked[key] = existing
            } else {
                ranked[key] = (display: trimmed, priority: priority, freq: 1)
            }
        }
        extractFromText(sanitizedText, basePriorityBoost: 0, into: record)
        let sorted = ranked.map { (key: $0.key, display: $0.value.display, priority: $0.value.priority, freq: $0.value.freq) }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority > rhs.priority }
                if lhs.freq != rhs.freq { return lhs.freq > rhs.freq }
                return lhs.key < rhs.key
            }
        return sorted.prefix(max(1, maxEntities)).map {
            EntityRecord(key: $0.key, display: $0.display, priority: $0.priority)
        }
    }

    private static func extractFromText(
        _ text: String,
        basePriorityBoost: Int,
        into emit: (String, Int) -> Void
    ) {
        guard !text.isEmpty else { return }
        let scalars = Array(text.unicodeScalars)
        let n = scalars.count
        var i = 0

        @inline(__always) func isDigit(_ u: UnicodeScalar) -> Bool { u.value >= 48 && u.value <= 57 }
        @inline(__always) func isUpper(_ u: UnicodeScalar) -> Bool { u.value >= 65 && u.value <= 90 }
        @inline(__always) func isLower(_ u: UnicodeScalar) -> Bool { u.value >= 97 && u.value <= 122 }
        @inline(__always) func isLetter(_ u: UnicodeScalar) -> Bool { isUpper(u) || isLower(u) }
        @inline(__always) func isAlnum(_ u: UnicodeScalar) -> Bool { isLetter(u) || isDigit(u) }
        @inline(__always) func isTokenPart(_ u: UnicodeScalar) -> Bool {
            isAlnum(u) || u == "_" || u == "-" || u == "." || u == "/" || u == ":" || u == "#"
        }
        @inline(__always) func isCJK(_ u: UnicodeScalar) -> Bool {
            let v = u.value
            return (v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF) || (v >= 0xF900 && v <= 0xFAFF)
        }

        while i < n {
            let u = scalars[i]

            // Skip bracketed redaction/delimiter tags completely (`[REDACTED]`, `[已隐藏]`, `[OBSERVATION_ONLY]`, etc.)
            if u == "[" || u == "［" {
                var j = i + 1
                while j < min(n, i + 48) && scalars[j] != "]" && scalars[j] != "］" && scalars[j] != "\n" {
                    j += 1
                }
                if j < n && (scalars[j] == "]" || scalars[j] == "］") {
                    let inner = String(String.UnicodeScalarView(scalars[(i + 1)..<j])).lowercased()
                    if inner.contains("redacted")
                        || inner.contains("已隐藏")
                        || inner.contains("observation")
                        || inner.contains("knowledge")
                        || inner.contains("scratchpad")
                        || inner.contains("turn_context") {
                        i = j + 1
                        continue
                    }
                }
                i += 1
                continue
            }

            // 1. Quoted / bracketed CJK or mixed named entities: 「...」, 《...》, 【...】
            if u == "「" || u == "《" || u == "【" {
                let closeScalar: UnicodeScalar = (u == "「") ? "」" : (u == "《" ? "》" : "】")
                var j = i + 1
                while j < min(n, i + 32) && scalars[j] != closeScalar && scalars[j] != "\n" {
                    j += 1
                }
                if j < n && scalars[j] == closeScalar {
                    let inner = String(String.UnicodeScalarView(scalars[(i + 1)..<j])).trimmingCharacters(in: .whitespacesAndNewlines)
                    if inner.count >= 2 && inner.count <= 24 && !isPureNumberLike(inner) {
                        emit(inner, 76 + basePriorityBoost)
                    }
                    i = j + 1
                    continue
                }
                i += 1
                continue
            }

            // 2. Currency values ($199.50, ¥399, €49.99, £120)
            if u == "$" || u == "¥" || u == "￥" || u == "€" || u == "£" {
                var j = i + 1
                while j < n && scalars[j] == " " { j += 1 }
                if j < n && isDigit(scalars[j]) {
                    let numStart = j
                    var hasDot = false
                    while j < n {
                        let cur = scalars[j]
                        if isDigit(cur) {
                            j += 1
                        } else if cur == ",", j + 3 < n, isDigit(scalars[j + 1]), isDigit(scalars[j + 2]), isDigit(scalars[j + 3]) {
                            j += 1
                        } else if cur == ".", !hasDot, j + 1 < n, isDigit(scalars[j + 1]) {
                            hasDot = true
                            j += 1
                        } else {
                            break
                        }
                    }
                    var numStr = String(String.UnicodeScalarView(scalars[numStart..<j])).replacingOccurrences(of: ",", with: "")
                    if j < n && (scalars[j] == "万" || scalars[j] == "亿") {
                        numStr.unicodeScalars.append(scalars[j])
                        j += 1
                    }
                    let sym = (u == "￥") ? "¥" : String(u)
                    emit(sym + numStr, 74 + basePriorityBoost)
                    i = j
                    continue
                }
                i += 1
                continue
            }

            // 3. Issue/PR number `#1234` (preceded by start, whitespace, or punctuation)
            if u == "#", i + 1 < n, isDigit(scalars[i + 1]),
               (i == 0 || !isAlnum(scalars[i - 1])) {
                var j = i + 1
                while j < n && isDigit(scalars[j]) { j += 1 }
                let digitLen = j - (i + 1)
                if digitLen >= 2 && digitLen <= 7 {
                    let tok = String(String.UnicodeScalarView(scalars[i..<j]))
                    emit(tok, 88 + basePriorityBoost)
                }
                i = j
                continue
            }

            // 4. ASCII symbolic / code / URL / version / identifier / proper-noun spans
            if isAlnum(u) || u == "_" {
                var j = i
                while j < n && isTokenPart(scalars[j]) {
                    // Stop before trailing punctuation like "." or ":" at end of sentence
                    if (scalars[j] == "." || scalars[j] == ":" || scalars[j] == "/" || scalars[j] == "-" || scalars[j] == "#") {
                        if j + 1 >= n || !(isAlnum(scalars[j + 1]) || scalars[j + 1] == "/" || scalars[j + 1] == "_") {
                            break
                        }
                    }
                    j += 1
                }
                // Trim trailing punctuation inside token
                var end = j
                while end > i && (scalars[end - 1] == "." || scalars[end - 1] == ":" || scalars[end - 1] == "/" || scalars[end - 1] == "-" || scalars[end - 1] == "#") {
                    end -= 1
                }
                let rawTok = String(String.UnicodeScalarView(scalars[i..<end]))
                let tokScalars = Array(scalars[i..<end])

                if rawTok.count >= 2 {
                    let lower = rawTok.lowercased()

                    // 4a. URL / domain/path (`https://...`, `http://...`, `github.com/org/repo`)
                    // Skip any inline `?query` / `#fragment` suffix cleanly so query params/tokens never enter the entity graph
                    // while immediately-adjacent non-ASCII prose (e.g. `?id=1详情`) stays intact.
                    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
                        if let norm = normalizeURLEntity(rawTok) {
                            emit(norm, 95 + basePriorityBoost)
                        }
                        var urlEnd = end
                        if urlEnd < n && (scalars[urlEnd] == "?" || scalars[urlEnd] == "#") {
                            while urlEnd < n {
                                let cur = scalars[urlEnd]
                                if !cur.isASCII || cur.properties.isWhitespace
                                    || cur == ")" || cur == "]" || cur == ">" || cur == "\"" || cur == "'" || cur == "|" || cur == "`" {
                                    break
                                }
                                urlEnd += 1
                            }
                        }
                        i = max(urlEnd, i + 1)
                        continue
                    } else if rawTok.contains("/") && rawTok.contains(".") && !rawTok.hasPrefix("/") {
                        if let norm = normalizeBareDomainPath(rawTok) {
                            emit(norm, 92 + basePriorityBoost)
                            var urlEnd = end
                            if urlEnd < n && (scalars[urlEnd] == "?" || scalars[urlEnd] == "#") {
                                while urlEnd < n {
                                    let cur = scalars[urlEnd]
                                    if !cur.isASCII || cur.properties.isWhitespace
                                        || cur == ")" || cur == "]" || cur == ">" || cur == "\"" || cur == "'" || cur == "|" || cur == "`" {
                                        break
                                    }
                                    urlEnd += 1
                                }
                            }
                            i = max(urlEnd, i + 1)
                            continue
                        }
                    }
                    // 4b. File path / source filename (`Sources/DualBrain.swift`, `PageReader.swift`, `lib.rs`)
                    else if let dotIdx = rawTok.lastIndex(of: "."),
                            knownCodeExtensions.contains(String(rawTok[rawTok.index(after: dotIdx)...]).lowercased()),
                            rawTok.count >= 4 {
                        emit(rawTok, 90 + basePriorityBoost)
                    }
                    // 4c. Version string (`v0.7.1`, `v1.2`, `14.2.0`, `v2.0.1-beta.1`)
                    else if isVersionToken(tokScalars) {
                        emit(rawTok, 91 + basePriorityBoost)
                    }
                    // 4d. Issue / PR / Order / Error code (`ORD-9821`, `PR#42`, `CVE-2026-1234`, `ERR_TIMEOUT`, `CP5-W3`)
                    else if isStructuredCodeIdentifier(tokScalars) {
                        emit(rawTok, 93 + basePriorityBoost)
                    }
                    // 4e. Git commit SHA (7..12 mixed hex, or 40-char full hex canonicalized to 7-char)
                    else if isCommitHashToken(tokScalars) {
                        let canonical = tokScalars.count >= 12 ? String(rawTok.prefix(7)).lowercased() : lower
                        emit(canonical, 89 + basePriorityBoost)
                    }
                    // 4f. CamelCase / PascalCase / snake_case code symbol (`SessionKnowledgeBase`, `max_screens`)
                    else if isCodeSymbolToken(tokScalars) {
                        emit(rawTok, 86 + basePriorityBoost)
                    }
                    // 4g. All-caps acronym (e.g. `SIMD`, `NEON`, `SSRF`, `BM25`, `HTTP2`)
                    else if tokScalars.count >= 2 && tokScalars.count <= 8
                                && tokScalars.allSatisfy({ isUpper($0) || isDigit($0) })
                                && tokScalars.contains(where: isUpper)
                                && !isPageOrTableRef(tokScalars) {
                        emit(rawTok, 70 + basePriorityBoost)
                    }
                    // 4h. Multi-word Capitalized Proper Noun (`AirCue Pro`, `Apple Silicon`, `GitHub Actions`)
                    else if tokScalars.count >= 2 && isUpper(tokScalars[0]) && tokScalars.dropFirst().contains(where: isLower) {
                        var phraseEnd = end
                        var words = 1
                        var cursor = end
                        while words < 3 && cursor + 1 < n && scalars[cursor] == " " && isUpper(scalars[cursor + 1]) {
                            var wEnd = cursor + 1
                            while wEnd < n && isAlnum(scalars[wEnd]) { wEnd += 1 }
                            if wEnd > cursor + 1 {
                                phraseEnd = wEnd
                                cursor = wEnd
                                words += 1
                            } else {
                                break
                            }
                        }
                        if words >= 2 {
                            let phrase = String(String.UnicodeScalarView(scalars[i..<phraseEnd]))
                            emit(phrase, 77 + basePriorityBoost)
                            i = phraseEnd
                            continue
                        } else if rawTok.count >= 4 {
                            emit(rawTok, 64 + basePriorityBoost)
                        }
                    }
                    // 4i. Bare number immediately followed by CJK currency (`399元`, `1284万元`, `1284 万元`, `2.5亿元`) -> canonical `¥...`
                    else if isPureNumberLike(rawTok), end < n {
                        var currEnd = end
                        if currEnd < n && scalars[currEnd] == " " {
                            currEnd += 1
                        }
                        var multStr = ""
                        if currEnd < n && (scalars[currEnd] == "万" || scalars[currEnd] == "亿") {
                            multStr = String(scalars[currEnd])
                            currEnd += 1
                        }
                        if currEnd < n && scalars[currEnd] == "元" {
                            let cleanNum = rawTok.replacingOccurrences(of: ",", with: "")
                            emit("¥" + cleanNum + multStr, 74 + basePriorityBoost)
                            i = currEnd + 1
                            continue
                        }
                    }
                }
                i = max(end, i + 1)
                continue
            }

            // 5. Compact CJK named entities (bounded by start/end/space/punctuation/ASCII/digits)
            if isCJK(u) {
                var j = i
                while j < n && isCJK(scalars[j]) { j += 1 }
                let len = j - i
                if len >= 2 && len <= 8 && basePriorityBoost > 0 {
                    let word = String(String.UnicodeScalarView(scalars[i..<j]))
                    emit(word, 68 + basePriorityBoost)
                } else if len >= 2 && len <= 6 {
                    let word = String(String.UnicodeScalarView(scalars[i..<j]))
                    emit(word, 52)
                }
                i = j
                continue
            }

            i += 1
        }
    }

    private static func canonicalKey(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func isSafeEntity(key: String, raw: String) -> Bool {
        guard key.count >= 2, key.count <= 64 else { return false }
        if genericStopwords.contains(key) { return false }
        if key.hasPrefix("sk-") || key.hasPrefix("ark-") || key.hasPrefix("ghp_") || key.hasPrefix("eyj") {
            return false
        }
        for frag in blockedFragments where key.contains(frag) {
            return false
        }
        if raw.contains("[REDACTED") || raw.contains("已隐藏") || raw.contains("［") || raw.contains("］") {
            return false
        }
        return true
    }

    private static func normalizeURLEntity(_ raw: String) -> String? {
        guard let sanitized = SessionKnowledgeBase.sanitizeURL(raw),
              let comps = URLComponents(string: sanitized),
              let rawHost = comps.host, !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.lowercased().hasPrefix("www.") ? String(rawHost.dropFirst(4)).lowercased() : rawHost.lowercased()
        let segs = comps.path.split(separator: "/").prefix(2).map(String.init)
        let combined = segs.isEmpty ? host : "\(host)/\(segs.joined(separator: "/"))"
        return combined.count <= 64 ? combined : String(combined.prefix(64))
    }

    private static func normalizeBareDomainPath(_ raw: String) -> String? {
        let lower = raw.lowercased()
        guard let slashIdx = lower.firstIndex(of: "/") else { return nil }
        let hostPart = String(lower[..<slashIdx])
        guard hostPart.contains("."), !hostPart.hasPrefix("."), !hostPart.hasSuffix(".") else { return nil }
        let tlds: Set<String> = ["com", "org", "io", "dev", "ai", "cn", "net", "gov", "edu", "app", "co"]
        guard let lastDot = hostPart.lastIndex(of: "."),
              tlds.contains(String(hostPart[hostPart.index(after: lastDot)...])) else {
            return nil
        }
        let cleanHost = hostPart.hasPrefix("www.") ? String(hostPart.dropFirst(4)) : hostPart
        let pathPart = String(lower[lower.index(after: slashIdx)...])
        let segs = pathPart.split(separator: "/").prefix(2).map(String.init)
        guard !segs.isEmpty else { return cleanHost }
        let combined = "\(cleanHost)/\(segs.joined(separator: "/"))"
        return combined.count <= 64 ? combined : String(combined.prefix(64))
    }

    private static func isVersionToken(_ scalars: [UnicodeScalar]) -> Bool {
        guard scalars.count >= 3 else { return false }
        @inline(__always) func isDigit(_ u: UnicodeScalar) -> Bool { u.value >= 48 && u.value <= 57 }
        var start = 0
        let hasVPrefix = (scalars[0] == "v" || scalars[0] == "V")
        if hasVPrefix {
            guard scalars.count >= 4, isDigit(scalars[1]) else { return false }
            start = 1
        } else {
            guard isDigit(scalars[0]) else { return false }
        }
        var dotCount = 0
        var prevDot = false
        var digitGroups = 0
        var inDigits = false
        for idx in start..<scalars.count {
            let u = scalars[idx]
            if isDigit(u) {
                if !inDigits { digitGroups += 1; inDigits = true }
                prevDot = false
            } else if u == "." {
                if prevDot || !inDigits { return false }
                dotCount += 1
                prevDot = true
                inDigits = false
            } else if u == "-" && dotCount >= (hasVPrefix ? 1 : 2) {
                break // pre-release suffix like -beta.1 or -rc1
            } else {
                return false
            }
        }
        if prevDot { return false }
        if hasVPrefix { return dotCount >= 1 && dotCount <= 3 && digitGroups >= 2 }
        return dotCount == 2 && digitGroups == 3
    }

    private static func isStructuredCodeIdentifier(_ scalars: [UnicodeScalar]) -> Bool {
        guard scalars.count >= 4 else { return false }
        @inline(__always) func isDigit(_ u: UnicodeScalar) -> Bool { u.value >= 48 && u.value <= 57 }
        @inline(__always) func isUpper(_ u: UnicodeScalar) -> Bool { u.value >= 65 && u.value <= 90 }
        @inline(__always) func isLetter(_ u: UnicodeScalar) -> Bool { isUpper(u) || (u.value >= 97 && u.value <= 122) }

        // e.g. PR#42, ISSUE#128
        if let hashIdx = scalars.firstIndex(of: "#"), hashIdx >= 1, hashIdx + 1 < scalars.count {
            let prefix = scalars[..<hashIdx]
            let suffix = scalars[(hashIdx + 1)...]
            if prefix.allSatisfy(isLetter) && suffix.allSatisfy(isDigit) {
                return true
            }
        }

        // e.g. ORD-9821, CVE-2026-1234, CP5-W3, JIRA-102, HTTP-502, ERR_TIMEOUT
        let hasSep = scalars.contains("-") || scalars.contains("_")
        guard hasSep else { return false }
        var hasUpper = false
        var hasDigit = false
        var hasLetter = false
        for u in scalars {
            if isUpper(u) { hasUpper = true; hasLetter = true }
            else if isLetter(u) { hasLetter = true }
            else if isDigit(u) { hasDigit = true }
            else if u != "-" && u != "_" { return false }
        }
        // Reject pure dates (`2026-12-31`) and secret prefixes (`sk-...`).
        guard hasLetter else { return false }
        if scalars[0] == "s" && scalars[1] == "k" && scalars[2] == "-" { return false }
        if hasUpper && hasDigit { return true }
        // ALL_CAPS_CONSTANT like `OLDEST_CHUNK_DROP`, `ERR_TIMEOUT`
        if scalars.contains("_") && scalars.allSatisfy({ isUpper($0) || isDigit($0) || $0 == "_" }) && scalars.count >= 5 {
            return true
        }
        return false
    }

    private static func isCommitHashToken(_ scalars: [UnicodeScalar]) -> Bool {
        let len = scalars.count
        guard (len >= 7 && len <= 12) || len == 40 else { return false }
        var digitCount = 0
        var hexAlphaCount = 0
        for u in scalars {
            if u.value >= 48 && u.value <= 57 {
                digitCount += 1
            } else if (u.value >= 97 && u.value <= 102) || (u.value >= 65 && u.value <= 70) {
                hexAlphaCount += 1
            } else {
                return false
            }
        }
        return digitCount >= 2 && hexAlphaCount >= 2
    }

    private static func isCodeSymbolToken(_ scalars: [UnicodeScalar]) -> Bool {
        guard scalars.count >= 4 else { return false }
        @inline(__always) func isDigit(_ u: UnicodeScalar) -> Bool { u.value >= 48 && u.value <= 57 }
        @inline(__always) func isUpper(_ u: UnicodeScalar) -> Bool { u.value >= 65 && u.value <= 90 }
        @inline(__always) func isLower(_ u: UnicodeScalar) -> Bool { u.value >= 97 && u.value <= 122 }
        @inline(__always) func isAlnum(_ u: UnicodeScalar) -> Bool { isUpper(u) || isLower(u) || isDigit(u) }

        guard scalars.allSatisfy({ isAlnum($0) || $0 == "_" }) else { return false }
        if scalars.contains("_") {
            let parts = scalars.split(separator: "_")
            return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty } && scalars.contains(where: { isLower($0) || isUpper($0) })
        }
        // CamelCase / PascalCase internal transition (`aB` or `ABc`)
        var hasLower = false
        var hasInternalUpper = false
        for idx in scalars.indices {
            if isLower(scalars[idx]) { hasLower = true }
            if idx > 0 && isUpper(scalars[idx]) && isLower(scalars[idx - 1]) {
                hasInternalUpper = true
            }
            if idx > 1 && isLower(scalars[idx]) && isUpper(scalars[idx - 1]) && isUpper(scalars[idx - 2]) {
                hasInternalUpper = true
            }
        }
        return hasLower && hasInternalUpper
    }

    private static func isPageOrTableRef(_ scalars: [UnicodeScalar]) -> Bool {
        guard scalars.count >= 2 else { return false }
        let restDigits: (ArraySlice<UnicodeScalar>) -> Bool = { slice in
            !slice.isEmpty && slice.allSatisfy { $0.value >= 48 && $0.value <= 57 }
        }
        if (scalars[0] == "P" || scalars[0] == "T" || scalars[0] == "D") && restDigits(scalars.dropFirst()) {
            return true
        }
        if scalars.count >= 3 && scalars[0] == "T" && scalars[1] == "D" && restDigits(scalars.dropFirst(2)) {
            return true
        }
        return false
    }

    private static func isPureNumberLike(_ text: String) -> Bool {
        var hasDigit = false
        for u in text.unicodeScalars {
            if u.value >= 48 && u.value <= 57 {
                hasDigit = true
            } else if u == "." || u == "," || u == "-" || u == "+" || u == "%" || u == " " {
                continue
            } else {
                return false
            }
        }
        return hasDigit
    }

    private static func isCompactNamedPhrase(_ text: String) -> Bool {
        if text.contains("。") || text.contains("，") || text.contains("！") || text.contains("？") {
            return false
        }
        return !isPureNumberLike(text)
    }
}

/// Strictly RAM-only, thread-safe long-horizon knowledge store shared by passive OCR harvesting,
/// Zero-Modal 3-Tier `read_page`, foreground recall (`<5ms` local BM25), and System-2 `draftFromMemory`.
/// Zero SQLite/disk persistence; wiped instantaneously via `clearAll()`.
final class SessionKnowledgeBase: @unchecked Sendable {
    static let defaultMaxPages = 64
    static let defaultMaxTotalChars = 300_000
    static let defaultMaxCharsPerPage = 48_000
    static let maxTablesPerPage = 16
    static let maxRowsPerTable = 250
    static let defaultChunkTargetChars = 2_000
    static let defaultMaxPinnedRefs = 24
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
    private var pinnedRefs: Set<String> = []
    private var pinOrder: [String] = [] // oldest -> newest pinned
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
    private var entityIndex = SymbolicEntityIndex()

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
    var entityCount: Int { lock.withLock { entityIndex.entityCount } }

    func entities(forPageRef pageRef: String) -> [String] {
        let key = pageRef.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return lock.withLock { entityIndex.entities(forPageRef: key) }
    }

    func linkedPageRefs(forPageRef pageRef: String) -> Set<String> {
        let key = pageRef.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return lock.withLock { entityIndex.linkedPageRefs(forPageRef: key) }
    }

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
                pinPageLocked(key)
                out.append(page)
            }
            return out
        }
    }

    func pinPages(_ refs: [String]) {
        lock.withLock {
            for raw in refs {
                let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                guard !key.isEmpty, pagesByRef[key] != nil else { continue }
                pinPageLocked(key)
            }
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
            pinnedRefs.removeAll()
            pinOrder.removeAll()
            tablesByID.removeAll()
            scopedTablesByKey.removeAll()
            draftsByID.removeAll()
            draftOrder.removeAll()
            docsByID.removeAll()
            docIDsByOwner.removeAll()
            invertedIndex.removeAll()
            entityIndex.clearAll()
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
        let cleanChunks = Self.shardScrollChunks(
            scrollChunks,
            fallbackText: cleanText,
            fallbackHeading: cleanHeadings.first ?? "",
            targetChunkChars: Self.defaultChunkTargetChars,
            maxTotalChars: maxCharsPerPage
        )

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
                    mergedChunks = Self.sanitizeChunkSeams(cleanChunks)
                    removeTablesLocked(forPageRef: pageRef)
                    let cappedIncoming = Array(tables.prefix(Self.maxTablesPerPage))
                    mergedTables = registerTablesLocked(cappedIncoming, pageRef: pageRef, pid: pid, windowID: windowID)
                    mergedAnchors = Self.retargetAnchors(anchors, pageRef: pageRef, pid: pid, windowID: windowID)
                    mergedScreens = max(1, scrollScreens)
                } else {
                    // Merge passive OCR enrichments without duplicating ~22% scroll overlap bands.
                    effectiveTier = existing.tier
                    mergedHeadings = Self.dedupePreserveOrder(existing.headings + cleanHeadings)
                    let deduped = Self.deduplicateOverlap(existing: existing.verbatimText, incoming: cleanText)
                    mergedText = Self.sanitizeText(deduped, maxChars: maxCharsPerPage)
                    var nextChunks = existing.scrollChunks
                    for chunk in cleanChunks {
                        let duplicate = nextChunks.contains { $0.scrollIdx == chunk.scrollIdx && $0.text == chunk.text }
                        if !duplicate {
                            nextChunks.append(chunk)
                        }
                    }
                    nextChunks = Self.sanitizeChunkSeams(Self.boundChunksToCharBudget(nextChunks, maxTotalChars: maxCharsPerPage))
                    mergedChunks = nextChunks
                    var nextTables = existing.tables
                    let remainingTableSlots = max(0, Self.maxTablesPerPage - nextTables.count)
                    if remainingTableSlots > 0 {
                        let candidateNew = tables.filter { !Self.isDuplicateTable($0, in: nextTables) }
                        let newlyAdded = registerTablesLocked(
                            Array(candidateNew.prefix(remainingTableSlots)),
                            pageRef: pageRef,
                            pid: pid,
                            windowID: windowID,
                            startingLocalIndex: nextTables.count + 1
                        )
                        nextTables.append(contentsOf: newlyAdded)
                    }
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
                return pagesByRef[pageRef] ?? updated
            }

            let pageRef = "P\(nextPageSequence)"
            nextPageSequence += 1
            let cappedIncoming = Array(tables.prefix(Self.maxTablesPerPage))
            let registeredTables = registerTablesLocked(cappedIncoming, pageRef: pageRef, pid: pid, windowID: windowID)
            let retargetedAnchors = Self.retargetAnchors(anchors, pageRef: pageRef, pid: pid, windowID: windowID)
            let sanitizedChunks = Self.sanitizeChunkSeams(cleanChunks)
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
                scrollChunks: sanitizedChunks,
                anchors: retargetedAnchors,
                summary: cleanSummary
            )
            pagesByRef[pageRef] = page
            touchPageOrderLocked(pageRef)
            reindexPageLocked(page)
            enforcePageBudgetsLocked(protecting: pageRef)
            return pagesByRef[pageRef] ?? page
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
            for ref in cleanRefs {
                pinPageLocked(ref)
            }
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
                for srcRef in draft.sourcePageRefs {
                    pinPageLocked(srcRef)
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
                pinPageLocked(table.pageRef)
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
                pinPageLocked(page.pageRef)
                return formatDirectPageRecallLocked(
                    page: page,
                    section: normSection,
                    query: cleanQuery,
                    totalPages: totalPages,
                    totalTables: totalTables,
                    totalDrafts: totalDrafts
                )
            }

            // 4. Zero-Regex CJK-Bigram + Exact-Literal + ASCII Token BM25 Ranking
            let weightedQuery = Self.tokenizeWeighted(cleanQuery)
            let queryTokens = weightedQuery.map(\.token)
            guard !queryTokens.isEmpty else {
                if let ref = normPageRef, let page = pagesByRef[ref] {
                    pinPageLocked(page.pageRef)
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

            var queryWeightByToken: [String: Double] = [:]
            queryWeightByToken.reserveCapacity(weightedQuery.count)
            for item in weightedQuery {
                if let prev = queryWeightByToken[item.token] {
                    if item.weight > prev { queryWeightByToken[item.token] = item.weight }
                } else {
                    queryWeightByToken[item.token] = item.weight
                }
            }

            let avgDocLen = max(1.0, Double(totalDocLength) / Double(docCount))
            let k1 = 1.2
            let b = 0.75
            var scores: [Int: Double] = [:]
            var sectionMatches: [Int: Bool] = [:]

            for (token, qWeight) in queryWeightByToken {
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
                    let termScore = idf * ((tf * (k1 + 1.0)) / max(0.0001, denom)) * qWeight
                    scores[docID, default: 0.0] += termScore
                }
            }

            // 5. HyMEM 1-Hop Symbolic Entity Graph Boost (`0.45 * seedScore * idf_e`, strictly clamped < topBM25Score)
            var hopLinks: [SymbolicEntityIndex.HopLink] = []
            var linkedEntityTokensByPage: [String: [String]] = [:]
            if (normPageRef == nil || normPageRef!.isEmpty), !scores.isEmpty, pagesByRef.count >= 2 {
                var topBM25Score = 0.0
                var topBM25DocID = -1
                var bestBM25ByPage: [String: Double] = [:]
                for (docID, score) in scores {
                    if score > topBM25Score || (score == topBM25Score && docID > topBM25DocID) {
                        topBM25Score = score
                        topBM25DocID = docID
                    }
                    if let doc = docsByID[docID], pagesByRef[doc.ownerRef] != nil {
                        if score > (bestBM25ByPage[doc.ownerRef] ?? 0.0) {
                            bestBM25ByPage[doc.ownerRef] = score
                        }
                    }
                }
                let seeds = bestBM25ByPage
                    .sorted { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }
                    .prefix(6)
                    .map { (pageRef: $0.key, score: $0.value) }

                let validPages = Set(pagesByRef.keys)
                let (boostByPage, computedLinks) = entityIndex.computeOneHopBoosts(
                    seedScoresByPage: seeds,
                    totalPageCount: pagesByRef.count,
                    validPageRefs: validPages
                )
                hopLinks = computedLinks

                // Strictly clamp graph-boosted scores below `topBM25Score` so exact literal BM25 #1 is NEVER displaced.
                let graphCeiling = topBM25Score > 0 ? min(topBM25Score * 0.999, topBM25Score.nextDown) : 0.0
                if graphCeiling > 0 {
                    var bestLinkEntityByTarget: [String: (entityKey: String, display: String, boost: Double)] = [:]
                    for link in computedLinks {
                        if let prev = bestLinkEntityByTarget[link.toPageRef] {
                            if link.boost > prev.boost {
                                bestLinkEntityByTarget[link.toPageRef] = (link.entityKey, link.entityDisplay, link.boost)
                            }
                        } else {
                            bestLinkEntityByTarget[link.toPageRef] = (link.entityKey, link.entityDisplay, link.boost)
                        }
                    }

                    for (targetPageRef, rawBoost) in boostByPage where rawBoost > 0 {
                        guard let ownerDocIDs = docIDsByOwner[targetPageRef], !ownerDocIDs.isEmpty else { continue }
                        let bridgeInfo = bestLinkEntityByTarget[targetPageRef]
                        let bridgeTokens = bridgeInfo.map { Self.tokenize($0.display) } ?? []
                        if !bridgeTokens.isEmpty {
                            linkedEntityTokensByPage[targetPageRef] = bridgeTokens
                        }

                        // Select best representative doc on `targetPageRef` (preferring existing BM25 hit or bridging entity chunk).
                        var chosenDocID: Int?
                        var bestFitScore = -1.0
                        for candidateID in ownerDocIDs {
                            guard let doc = docsByID[candidateID] else { continue }
                            if let sec = normSection, !sec.isEmpty {
                                let matched: Bool
                                if let cached = sectionMatches[candidateID] {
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
                                    sectionMatches[candidateID] = matched
                                }
                                if !matched { continue }
                            }
                            var fit = scores[candidateID] ?? 0.0
                            if let key = bridgeInfo?.entityKey, doc.termFreqs[key] != nil {
                                fit += 2.0
                            }
                            for bt in bridgeTokens where doc.termFreqs[bt] != nil {
                                fit += 0.5
                            }
                            if fit > bestFitScore {
                                bestFitScore = fit
                                chosenDocID = candidateID
                            }
                        }

                        guard let docID = chosenDocID, docID != topBM25DocID else { continue }
                        let baseScore = scores[docID] ?? 0.0
                        if baseScore < graphCeiling {
                            scores[docID] = min(baseScore + rawBoost, graphCeiling)
                        }
                    }
                }
            }

            // 6. Two-Pass Round-Robin Per-Page Diversity Floor:
            // Pass 1 picks the #1 doc per distinct page/owner in descending score order (never displacing BM25 #1);
            // Pass 2 fills remaining slots round-robin across owners so one long page cannot monopolize all slots.
            let ranked = Self.selectDiverseRankedDocs(
                scores: scores,
                docsByID: docsByID,
                limit: clampedLimit
            )

            let surfacedPages = Set(ranked.compactMap { docsByID[$0.docID]?.ownerRef })
            let linkedLine = SymbolicEntityIndex.formatLinkedSummary(
                links: hopLinks,
                surfacedPageRefs: surfacedPages,
                maxChars: SymbolicEntityIndex.maxLinkedSummaryChars
            )

            var hits: [KBRecallHit] = []
            var anchors: [EvidenceAnchor] = []
            var blocks: [String] = []
            let linkedReserve = linkedLine.map { $0.count + 2 } ?? 0
            var remaining = max(120, Self.maxRecallOutputChars - linkedReserve)

            for (docID, score) in ranked {
                guard let doc = docsByID[docID], remaining > 40 else { continue }
                let extraTokens = linkedEntityTokensByPage[doc.ownerRef] ?? []
                let windowTokens = extraTokens.isEmpty ? queryTokens : (queryTokens + extraTokens)
                let hit = buildRecallHitLocked(doc: doc, score: score, queryTokens: windowTokens, maxChars: min(remaining, 1_100))
                hits.append(hit)
                if !hit.pageRef.isEmpty {
                    pinPageLocked(hit.pageRef)
                }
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

            if let linkedLine, !blocks.isEmpty {
                blocks.append(linkedLine)
            }

            return KBRecallResult(
                query: cleanQuery,
                hits: hits,
                formattedText: blocks.joined(separator: "\n\n"),
                anchors: anchors,
                totalPages: totalPages,
                totalTables: totalTables,
                totalDrafts: totalDrafts,
                linkedSummary: linkedLine
            )
        }
    }

    private static func selectDiverseRankedDocs(
        scores: [Int: Double],
        docsByID: [Int: IndexDoc],
        limit: Int
    ) -> [(docID: Int, score: Double)] {
        guard !scores.isEmpty, limit > 0 else { return [] }
        var buckets: [String: [(docID: Int, score: Double)]] = [:]
        for (docID, score) in scores {
            guard let doc = docsByID[docID] else { continue }
            buckets[doc.ownerRef, default: []].append((docID, score))
        }
        var orderedOwners: [(owner: String, docs: [(docID: Int, score: Double)])] = buckets.map { owner, docs in
            let sortedDocs = docs.sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.docID > rhs.docID
            }
            return (owner, sortedDocs)
        }
        orderedOwners.sort { lhs, rhs in
            let a = lhs.docs[0]
            let b = rhs.docs[0]
            if a.score != b.score { return a.score > b.score }
            return a.docID > b.docID
        }

        var selected: [(docID: Int, score: Double)] = []
        selected.reserveCapacity(min(limit, scores.count))

        // Pass 1: 1 top doc per distinct owner (diversity floor).
        for entry in orderedOwners {
            if selected.count >= limit { return selected }
            selected.append(entry.docs[0])
        }

        // Pass 2: Round-robin remaining slots across owners in descending owner-rank order.
        var round = 1
        while selected.count < limit {
            var addedThisRound = false
            for entry in orderedOwners where round < entry.docs.count {
                selected.append(entry.docs[round])
                addedThisRound = true
                if selected.count >= limit { break }
            }
            if !addedThisRound { break }
            round += 1
        }
        return selected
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
                    sectionLines.append(table.toMarkdown(maxRows: Self.maxRowsPerTable))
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
    func compactIndexLine(maxChars: Int = 280) -> String {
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
                let slug = Self.compactURLSlug(page.urlSanitized)
                let tableSchema: String? = {
                    guard let firstTable = page.tables.first else { return nil }
                    let schema = Self.compactTableSchema(firstTable)
                    if page.tables.count == 1 { return schema }
                    if let lastTable = page.tables.last {
                        return "\(schema)~\(lastTable.id)"
                    }
                    return schema
                }()
                let tableSimple: String? = {
                    guard let firstTable = page.tables.first else { return nil }
                    if page.tables.count == 1 { return firstTable.id }
                    if let lastTable = page.tables.last { return "\(firstTable.id)-\(lastTable.id)" }
                    return firstTable.id
                }()

                func buildEntry(includeSlug: Bool, includeSchema: Bool) -> String {
                    var tags: [String] = []
                    if includeSlug, let slug { tags.append(slug) }
                    if page.scrollScreens > 1 { tags.append("\(page.scrollScreens)屏") }
                    if includeSchema, let tableSchema {
                        tags.append(tableSchema)
                    } else if let tableSimple {
                        tags.append(tableSimple)
                    }
                    let tagText = tags.isEmpty ? "" : "(\(tags.joined(separator: ",")))"
                    return "\(page.pageRef)「\(String(page.displayTitle.prefix(12)))」\(tagText)"
                }

                let candidates = [
                    buildEntry(includeSlug: true, includeSchema: true),
                    buildEntry(includeSlug: false, includeSchema: true),
                    buildEntry(includeSlug: false, includeSchema: false)
                ]
                var chosen: String?
                for entry in candidates {
                    let lineCandidate = result + " | " + (pageItems + [entry]).joined(separator: " ")
                    if lineCandidate.count <= maxChars {
                        chosen = entry
                        break
                    }
                }
                guard let entry = chosen else { break }
                pageItems.append(entry)
            }
            if !pageItems.isEmpty {
                result += " | " + pageItems.joined(separator: " ")
            }
            return result.count <= maxChars ? result : String(result.prefix(maxChars - 1)) + "…"
        }
    }

    // MARK: - Sanitization & Overlap Deduplication (Zero Regex)

    static func sanitizeText(_ raw: String) -> String {
        sanitizeText(raw, maxChars: nil)
    }

    static func sanitizeText(_ raw: String, maxChars: Int?) -> String {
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

    // MARK: - Zero-Regex Tokenizer (Exact Compound Literals + CJK Bigrams + ASCII Sub-Tokens)

    static let exactLiteralWeight = 1.8

    static func tokenize(_ raw: String) -> [String] {
        tokenizeWeighted(raw).map(\.token)
    }

    static func tokenizeWeighted(_ raw: String) -> [(token: String, weight: Double)] {
        guard !raw.isEmpty else { return [] }
        let scalars = Array(raw.unicodeScalars)
        let n = scalars.count
        var out: [(token: String, weight: Double)] = []
        out.reserveCapacity(max(8, n / 3))
        var i = 0

        @inline(__always)
        func toLowerASCII(_ s: UnicodeScalar) -> UnicodeScalar {
            let v = s.value
            return (v >= 65 && v <= 90) ? (UnicodeScalar(v + 32) ?? s) : s
        }

        @inline(__always)
        func isCompoundConnector(_ s: UnicodeScalar) -> Bool {
            s == "-" || s == "/" || s == ":" || s == "."
        }

        while i < n {
            let s = scalars[i]

            // 1. Currency-prefixed numbers ($199.50, ¥399)
            if (s == "$" || s == "¥"), i + 1 < n, scalars[i + 1].value >= 48 && scalars[i + 1].value <= 57 {
                var j = i + 1
                var numBody = ""
                var hasDot = false
                while j < n {
                    let cur = scalars[j]
                    if cur.value >= 48 && cur.value <= 57 {
                        numBody.unicodeScalars.append(cur)
                        j += 1
                    } else if cur == ".", j + 1 < n, scalars[j + 1].value >= 48 && scalars[j + 1].value <= 57 {
                        numBody.append(".")
                        hasDot = true
                        j += 1
                    } else {
                        break
                    }
                }
                if !numBody.isEmpty {
                    let full = String(s) + numBody
                    out.append((full, exactLiteralWeight))
                    if hasDot {
                        out.append((numBody, exactLiteralWeight))
                        for part in numBody.split(separator: ".") where !part.isEmpty {
                            out.append((String(part), 1.0))
                        }
                    } else {
                        out.append((numBody, 1.0))
                    }
                }
                i = j
                continue
            }

            // 2. ASCII alphanumeric / compound literals (2026-12-31, v0.7.1, github.com/org/repo, ORD-9821, 45.2%)
            if isASCIITokenChar(s) {
                var j = i
                var word = ""
                var hasCompoundMarker = s == "_"
                var endedWithPercent = false

                while j < n {
                    let cur = scalars[j]
                    if isASCIITokenChar(cur) {
                        if cur == "_" { hasCompoundMarker = true }
                        word.unicodeScalars.append(toLowerASCII(cur))
                        j += 1
                    } else if cur == "%", j > i, scalars[j - 1].value >= 48 && scalars[j - 1].value <= 57 {
                        word.append("%")
                        hasCompoundMarker = true
                        endedWithPercent = true
                        j += 1
                        break
                    } else if cur == ":",
                              j + 3 < n,
                              scalars[j + 1] == "/",
                              scalars[j + 2] == "/",
                              isASCIITokenChar(scalars[j + 3]) {
                        word.append("://")
                        hasCompoundMarker = true
                        j += 3
                    } else if isCompoundConnector(cur),
                              j + 1 < n,
                              isASCIITokenChar(scalars[j + 1]) {
                        word.unicodeScalars.append(cur)
                        hasCompoundMarker = true
                        j += 1
                    } else {
                        break
                    }
                }

                if !word.isEmpty {
                    if hasCompoundMarker {
                        out.append((word, exactLiteralWeight))
                        if word.hasPrefix("https://") {
                            let stripped = String(word.dropFirst(8))
                            if !stripped.isEmpty { out.append((stripped, exactLiteralWeight)) }
                        } else if word.hasPrefix("http://") {
                            let stripped = String(word.dropFirst(7))
                            if !stripped.isEmpty { out.append((stripped, exactLiteralWeight)) }
                        }
                        if endedWithPercent {
                            let withoutPct = String(word.dropLast())
                            if !withoutPct.isEmpty && withoutPct.contains(".") {
                                out.append((withoutPct, exactLiteralWeight))
                            }
                        }
                        // Emit alphanumeric sub-tokens split by compound separators
                        var sub = ""
                        for scalar in word.unicodeScalars {
                            if isASCIITokenChar(scalar) && scalar != "_" {
                                sub.unicodeScalars.append(scalar)
                            } else if !sub.isEmpty {
                                if sub != word { out.append((sub, 1.0)) }
                                sub.removeAll(keepingCapacity: true)
                            }
                        }
                        if !sub.isEmpty && sub != word {
                            out.append((sub, 1.0))
                        }
                    } else {
                        out.append((word, 1.0))
                    }
                }
                i = j
            } else if isCJKIdeograph(s) {
                var run: [UnicodeScalar] = []
                var j = i
                while j < n && isCJKIdeograph(scalars[j]) {
                    run.append(scalars[j])
                    j += 1
                }
                if run.count == 1 {
                    out.append((String(run[0]), 1.0))
                } else {
                    for k in 0..<(run.count - 1) {
                        var bg = ""
                        bg.unicodeScalars.append(run[k])
                        bg.unicodeScalars.append(run[k + 1])
                        out.append((bg, 1.0))
                    }
                }
                i = j
            } else if s.properties.isAlphabetic {
                var word = ""
                var j = i
                while j < n && scalars[j].properties.isAlphabetic && !isCJKIdeograph(scalars[j]) && !scalars[j].isASCII {
                    word.unicodeScalars.append(scalars[j])
                    j += 1
                }
                let lower = word.lowercased()
                if lower.count >= 2 {
                    out.append((lower, 1.0))
                }
                i = j
            } else {
                i += 1
            }
        }
        return out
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
            if let url = urlSanitized, !url.isEmpty,
               let existingURL = page.urlSanitized, !existingURL.isEmpty {
                if existingURL == url { return page }
                continue
            }
            if !windowTitle.isEmpty && page.windowTitle == windowTitle {
                return page
            }
            if (urlSanitized ?? "").isEmpty && (page.urlSanitized ?? "").isEmpty && page.windowTitle == windowTitle {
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
            guard localIdx <= Self.maxTablesPerPage else { break }
            let tid = "T\(nextTableSequence)"
            nextTableSequence += 1
            let cleanTitle = Self.sanitizeText(tbl.title, maxChars: 160)
            let cleanHeaders = tbl.headers.map { Self.sanitizeText($0, maxChars: 240) }
            let cleanRows = tbl.rows.prefix(Self.maxRowsPerTable).map { row in
                row.map { Self.sanitizeText($0, maxChars: 480) }
            }
            let cleanScrollIndices = tbl.rowScrollIndices.isEmpty
                ? []
                : Array(tbl.rowScrollIndices.prefix(cleanRows.count))
            let cleanConflicts = tbl.conflicts.map { Self.sanitizeText($0, maxChars: 240) }.filter { !$0.isEmpty }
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
                anchor: anchor,
                rowScrollIndices: cleanScrollIndices,
                conflicts: cleanConflicts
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

    private func pinPageLocked(_ pageRef: String) {
        guard !pageRef.isEmpty, pagesByRef[pageRef] != nil else { return }
        pinnedRefs.insert(pageRef)
        pinOrder.removeAll { $0 == pageRef }
        pinOrder.append(pageRef)
        let pinCap = min(Self.defaultMaxPinnedRefs, max(1, maxPages / 2))
        while pinnedRefs.count > pinCap, let oldest = pinOrder.first {
            pinOrder.removeFirst()
            pinnedRefs.remove(oldest)
        }
    }

    private func enforcePageBudgetsLocked(protecting protectedRef: String) {
        // 1. Evict cold unpinned pages first (oldest -> newest).
        while pagesByRef.count > maxPages || currentPageTotalCharsLocked() > maxTotalChars {
            guard let victim = pageOrder.first(where: { $0 != protectedRef && !pinnedRefs.contains($0) }) else {
                break
            }
            removePageLocked(victim)
        }

        // 2. If still over maxPages, evict oldest non-protected pages (even if pinned).
        while pagesByRef.count > maxPages {
            guard let victim = pageOrder.first(where: { $0 != protectedRef }) else { break }
            removePageLocked(victim)
        }

        // 3. If still over maxTotalChars, truncate oldest chunks of older pinned pages first; evict only if empty/tables dominate.
        while currentPageTotalCharsLocked() > maxTotalChars {
            let excess = currentPageTotalCharsLocked() - maxTotalChars
            if let olderVictim = pageOrder.first(where: { $0 != protectedRef }) {
                let shed = truncateOldestChunksLocked(ref: olderVictim, reduceByAtLeast: excess)
                if shed <= 0 || (pagesByRef[olderVictim]?.totalCharCount ?? 0) == 0 {
                    removePageLocked(olderVictim)
                }
                continue
            }
            // 4. Last resort: `protectedRef` itself exceeds `maxTotalChars`. Truncate oldest chunks/tables
            //    of `protectedRef` in-place — NEVER evict `protectedRef` mid-`read_page` and NEVER blow past `maxTotalChars`.
            if pagesByRef[protectedRef] != nil {
                truncatePageToMaxCharsLocked(ref: protectedRef, maxAllowedChars: maxTotalChars)
            }
            break
        }
    }

    @discardableResult
    private func truncateOldestChunksLocked(ref: String, reduceByAtLeast neededReduction: Int) -> Int {
        guard let page = pagesByRef[ref], neededReduction > 0 else { return 0 }
        let beforeTotal = page.totalCharCount
        let targetTotal = max(0, beforeTotal - neededReduction)
        truncatePageToMaxCharsLocked(ref: ref, maxAllowedChars: targetTotal)
        let afterTotal = pagesByRef[ref]?.totalCharCount ?? 0
        return max(0, beforeTotal - afterTotal)
    }

    private func truncatePageToMaxCharsLocked(ref: String, maxAllowedChars: Int) {
        guard let page = pagesByRef[ref] else { return }
        let budget = max(0, maxAllowedChars)
        if page.totalCharCount <= budget { return }

        var remainingTables = page.tables
        let tableChars = remainingTables.reduce(0) { sum, tbl in
            sum + tbl.title.count + tbl.headers.reduce(0) { $0 + $1.count } + tbl.rows.reduce(0) { rSum, row in
                rSum + row.reduce(0) { $0 + $1.count }
            }
        }
        let allowedTextChars = max(0, budget - tableChars)

        var newChunks = page.scrollChunks
        while newChunks.count > 1 {
            let chunkChars = newChunks.reduce(0) { $0 + $1.text.count }
            if chunkChars <= allowedTextChars { break }
            newChunks.removeFirst()
        }
        if newChunks.count == 1 && newChunks[0].text.count > allowedTextChars {
            let tail = allowedTextChars > 0 ? String(newChunks[0].text.suffix(allowedTextChars)) : ""
            if tail.isEmpty {
                newChunks.removeAll()
            } else {
                let c = newChunks[0]
                newChunks[0] = ScrollChunk(scrollIdx: c.scrollIdx, heading: c.heading, unitBBox: c.unitBBox, text: tail, capturedAt: c.capturedAt)
            }
        }

        let newText: String
        if allowedTextChars == 0 {
            newText = ""
            newChunks.removeAll()
        } else if !newChunks.isEmpty {
            let joined = newChunks.map(\.text).joined(separator: "\n")
            newText = Self.sanitizeText(joined.count > allowedTextChars ? String(joined.suffix(allowedTextChars)) : joined, maxChars: allowedTextChars)
        } else if page.verbatimText.count > allowedTextChars {
            newText = Self.sanitizeText(String(page.verbatimText.suffix(allowedTextChars)), maxChars: allowedTextChars)
        } else {
            newText = page.verbatimText
        }

        // If tables alone blow past budget, trim rows from oldest/last tables or drop excess tables.
        if tableChars + newText.count > budget {
            removeTablesLocked(forPageRef: ref)
            var keptTables: [KBTable] = []
            var running = newText.count
            for tbl in remainingTables {
                let tblHeaderChars = tbl.title.count + tbl.headers.reduce(0) { $0 + $1.count }
                if running + tblHeaderChars > budget { continue }
                var keptRows: [[String]] = []
                var keptIndices: [Int] = []
                var candRunning = running + tblHeaderChars
                for (rIdx, row) in tbl.rows.enumerated() {
                    let rowChars = row.reduce(0) { $0 + $1.count }
                    if candRunning + rowChars > budget { break }
                    keptRows.append(row)
                    if rIdx < tbl.rowScrollIndices.count {
                        keptIndices.append(tbl.rowScrollIndices[rIdx])
                    }
                    candRunning += rowChars
                }
                if !keptRows.isEmpty {
                    running = candRunning
                    let trimmed = KBTable(
                        id: tbl.id,
                        pageRef: ref,
                        title: tbl.title,
                        headers: tbl.headers,
                        rows: keptRows,
                        anchor: tbl.anchor,
                        rowScrollIndices: keptIndices,
                        conflicts: tbl.conflicts
                    )
                    keptTables.append(trimmed)
                    tablesByID[trimmed.id] = trimmed
                    scopedTablesByKey["\(ref).T\(keptTables.count)"] = trimmed.id
                }
            }
            remainingTables = keptTables
        }

        let updated = KBPage(
            id: page.id,
            pageRef: page.pageRef,
            appBundle: page.appBundle,
            appName: page.appName,
            windowID: page.windowID,
            windowTitle: page.windowTitle,
            urlSanitized: page.urlSanitized,
            tier: page.tier,
            capturedAt: page.capturedAt,
            scrollScreens: page.scrollScreens,
            headings: page.headings,
            verbatimText: newText,
            tables: remainingTables,
            scrollChunks: Self.sanitizeChunkSeams(newChunks),
            anchors: page.anchors,
            summary: page.summary
        )
        pagesByRef[ref] = updated
        reindexPageLocked(updated)
    }

    private func removePageLocked(_ pageRef: String) {
        pagesByRef.removeValue(forKey: pageRef)
        pageOrder.removeAll { $0 == pageRef }
        pinnedRefs.remove(pageRef)
        pinOrder.removeAll { $0 == pageRef }
        removeTablesLocked(forPageRef: pageRef)
        removeDocsLocked(ownerRef: pageRef)
        entityIndex.removePage(pageRef)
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
        let bodyTokens = Self.tokenizeWeighted(bodyText)
        for (tok, weight) in bodyTokens {
            freqs[tok, default: 0.0] += weight
        }
        let titleTokens = Self.tokenizeWeighted(boostedTitleText)
        for (tok, weight) in titleTokens {
            freqs[tok, default: 0.0] += 1.4 * weight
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

        // Update HyMEM pure-RAM symbolic entity graph strictly AFTER `sanitizeText` / `sanitizeChunkSeams` / `sanitizeURL`.
        entityIndex.upsertPage(page)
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

    private static func boundedExcerpt(_ text: String, maxChars: Int) -> String {
        guard maxChars > 1 else { return "" }
        if text.count <= maxChars { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    private static func extractBestWindow(from text: String, queryTokens: [String], maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var queryWeights: [String: Double] = [:]
        for tok in queryTokens {
            let isCompound = tok.contains(where: { "-/:._%$¥".contains($0) })
            queryWeights[tok] = max(queryWeights[tok] ?? 0.0, isCompound ? exactLiteralWeight : 1.0)
        }
        var bestIdx = 0
        var bestScore = -1.0
        for (idx, line) in lines.enumerated() {
            let lineTokens = Set(tokenize(line))
            var score = 0.0
            for tok in lineTokens {
                if let w = queryWeights[tok] {
                    score += w
                }
            }
            if score > bestScore {
                bestScore = score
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

    private static func compactURLSlug(_ rawURL: String?) -> String? {
        guard let raw = rawURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let comps = URLComponents(string: raw),
              let rawHost = comps.host, !rawHost.isEmpty else {
            return nil
        }
        let host = rawHost.lowercased().hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
        let pathParts = comps.path.split(separator: "/").prefix(2).map(String.init)
        let combined = pathParts.isEmpty ? host : "\(host)/\(pathParts.joined(separator: "/"))"
        if combined.count <= 24 { return combined }
        return String(combined.prefix(23)) + "…"
    }

    private static func compactTableSchema(_ table: KBTable) -> String {
        let cols = table.headers.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cols.isEmpty else { return table.id }
        let shown = cols.prefix(3).map { col -> String in
            col.count <= 6 ? col : String(col.prefix(5)) + "…"
        }
        let suffix = cols.count > 3 ? "|…" : ""
        return "\(table.id)[\(shown.joined(separator: "|"))\(suffix)]"
    }

    static func shardScrollChunks(
        _ incoming: [ScrollChunk],
        fallbackText: String,
        fallbackHeading: String = "",
        targetChunkChars: Int = defaultChunkTargetChars,
        maxTotalChars: Int = defaultMaxCharsPerPage
    ) -> [ScrollChunk] {
        let target = max(256, targetChunkChars)
        let splitThreshold = max(target + 400, 2_400)
        var sanitizedInputs: [ScrollChunk] = []

        if !incoming.isEmpty {
            for chunk in incoming {
                let cleanText = Self.sanitizeText(chunk.text, maxChars: maxTotalChars)
                guard !cleanText.isEmpty else { continue }
                let cleanHeading = Self.sanitizeText(chunk.heading, maxChars: 160)
                sanitizedInputs.append(ScrollChunk(
                    scrollIdx: chunk.scrollIdx,
                    heading: cleanHeading,
                    unitBBox: chunk.unitBBox,
                    text: cleanText,
                    capturedAt: chunk.capturedAt
                ))
            }
        } else if !fallbackText.isEmpty {
            let cleanFallback = Self.sanitizeText(fallbackText, maxChars: maxTotalChars)
            if !cleanFallback.isEmpty {
                sanitizedInputs.append(ScrollChunk(
                    scrollIdx: 0,
                    heading: Self.sanitizeText(fallbackHeading, maxChars: 160),
                    unitBBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                    text: cleanFallback,
                    capturedAt: Date()
                ))
            }
        }

        var sharded: [ScrollChunk] = []
        for chunk in sanitizedInputs {
            if chunk.text.count <= splitThreshold {
                sharded.append(chunk)
                continue
            }
            let pieces = splitTextIntoSlices(chunk.text, targetChars: target)
            for piece in pieces where !piece.isEmpty {
                sharded.append(ScrollChunk(
                    scrollIdx: chunk.scrollIdx,
                    heading: chunk.heading,
                    unitBBox: chunk.unitBBox,
                    text: piece,
                    capturedAt: chunk.capturedAt
                ))
            }
        }
        return boundChunksToCharBudget(sharded, maxTotalChars: maxTotalChars)
    }

    private static func splitTextIntoSlices(_ text: String, targetChars: Int) -> [String] {
        guard text.count > targetChars else { return text.isEmpty ? [] : [text] }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var slices: [String] = []
        var current = ""

        func flushCurrent() {
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { slices.append(trimmed) }
            current.removeAll(keepingCapacity: true)
        }

        for line in lines {
            if line.count > targetChars {
                if !current.isEmpty { flushCurrent() }
                var start = line.startIndex
                while start < line.endIndex {
                    let end = line.index(start, offsetBy: targetChars, limitedBy: line.endIndex) ?? line.endIndex
                    let seg = String(line[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !seg.isEmpty { slices.append(seg) }
                    start = end
                }
                continue
            }
            let addedCost = current.isEmpty ? line.count : (1 + line.count)
            if !current.isEmpty && current.count + addedCost > targetChars {
                flushCurrent()
            }
            if current.isEmpty {
                current = line
            } else {
                current += "\n" + line
            }
        }
        flushCurrent()
        return slices
    }

    private static func boundChunksToCharBudget(_ chunks: [ScrollChunk], maxTotalChars: Int) -> [ScrollChunk] {
        var result = chunks
        var total = result.reduce(0) { $0 + $1.text.count }
        while total > maxTotalChars, result.count > 1 {
            total -= result[0].text.count
            result.removeFirst()
        }
        if result.count == 1 && result[0].text.count > maxTotalChars {
            let c = result[0]
            result[0] = ScrollChunk(
                scrollIdx: c.scrollIdx,
                heading: c.heading,
                unitBBox: c.unitBBox,
                text: String(c.text.suffix(maxTotalChars)),
                capturedAt: c.capturedAt
            )
        }
        return result
    }

    private static func sanitizeBoundary(_ raw: String) -> String {
        neutralizeDelimiterTags(SensitivePayloadFilter.redact(raw).redacted)
    }

    private static func sanitizeChunkSeams(_ chunks: [ScrollChunk]) -> [ScrollChunk] {
        guard !chunks.isEmpty else { return [] }
        var out = chunks.map { chunk in
            ScrollChunk(
                scrollIdx: chunk.scrollIdx,
                heading: Self.sanitizeText(chunk.heading, maxChars: 160),
                unitBBox: chunk.unitBBox,
                text: Self.sanitizeText(chunk.text, maxChars: nil),
                capturedAt: chunk.capturedAt
            )
        }
        guard out.count >= 2 else { return out }
        for idx in 1..<out.count {
            let prev = out[idx - 1].text
            let curr = out[idx].text
            guard !prev.isEmpty, !curr.isEmpty else { continue }
            let tail = String(prev.suffix(80))
            let head = String(curr.prefix(80))
            let combined = tail + head
            let redactedCombined = Self.sanitizeBoundary(combined)
            if redactedCombined != combined {
                let prefixKeep = String(prev.dropLast(tail.count))
                let suffixKeep = String(curr.dropFirst(head.count))
                let splitOffset = min(tail.count, redactedCombined.count)
                let splitIdx = redactedCombined.index(redactedCombined.startIndex, offsetBy: splitOffset)
                let newPrev = prefixKeep + String(redactedCombined[..<splitIdx])
                let newCurr = String(redactedCombined[splitIdx...]) + suffixKeep
                let p = out[idx - 1]
                let c = out[idx]
                out[idx - 1] = ScrollChunk(scrollIdx: p.scrollIdx, heading: p.heading, unitBBox: p.unitBBox, text: newPrev, capturedAt: p.capturedAt)
                out[idx] = ScrollChunk(scrollIdx: c.scrollIdx, heading: c.heading, unitBBox: c.unitBBox, text: newCurr, capturedAt: c.capturedAt)
            }
        }
        return out.filter { !$0.text.isEmpty }
    }
}
