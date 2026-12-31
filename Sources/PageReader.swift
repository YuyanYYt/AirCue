import ApplicationServices
import Carbon
import CoreGraphics
import Foundation
import Vision

// MARK: - Shared 2D Layout, TableCandidate & Cross-Scroll Table Stitcher

struct TableCandidate: Sendable {
    let rawRows: [[String]]
    let colBins: [(minX: CGFloat, maxX: CGFloat)]
    let unitBBox: CGRect
    let scrollIdx: Int
    let title: String
    let stickyHeaders: [String]?
    let stickyTopOffset: CGFloat
    let pageRef: String
    let pid: pid_t
    let windowID: CGWindowID

    init(
        rawRows: [[String]],
        colBins: [(minX: CGFloat, maxX: CGFloat)],
        unitBBox: CGRect,
        scrollIdx: Int,
        title: String = "",
        stickyHeaders: [String]? = nil,
        stickyTopOffset: CGFloat = 0,
        pageRef: String = "P0",
        pid: pid_t = 0,
        windowID: CGWindowID = 0
    ) {
        self.rawRows = rawRows
        self.colBins = colBins
        self.unitBBox = CGRect(
            x: max(0.0, min(1.0, unitBBox.minX)),
            y: max(0.0, min(1.0, unitBBox.minY)),
            width: max(0.0, min(1.0, unitBBox.width)),
            height: max(0.0, min(1.0, unitBBox.height))
        )
        self.scrollIdx = scrollIdx
        self.title = title
        self.stickyHeaders = stickyHeaders
        self.stickyTopOffset = max(0.0, min(0.5, stickyTopOffset))
        self.pageRef = pageRef
        self.pid = pid
        self.windowID = windowID
    }
}

struct CrossScrollTableStitcher: Sendable {
    private struct Workboard {
        var lastScrollIdx: Int
        var lastUnitBBox: CGRect
        var colBins: [(minX: CGFloat, maxX: CGFloat)]
        var title: String
        var headers: [String]
        var rows: [[String]]
        var rowScrollIndices: [Int]
        var conflicts: [String]
        var anchor: EvidenceAnchor
    }

    static func stitch(
        _ candidates: [TableCandidate],
        pageRef: String = "P0",
        tableIDStart: Int = 1,
        maxTables: Int = SessionKnowledgeBase.maxTablesPerPage,
        maxRowsPerTable: Int = SessionKnowledgeBase.maxRowsPerTable
    ) -> [KBTable] {
        guard !candidates.isEmpty, maxTables > 0, maxRowsPerTable > 0 else { return [] }
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.scrollIdx != rhs.scrollIdx { return lhs.scrollIdx < rhs.scrollIdx }
            if abs(lhs.unitBBox.minY - rhs.unitBBox.minY) > 0.01 { return lhs.unitBBox.minY < rhs.unitBBox.minY }
            return lhs.unitBBox.minX < rhs.unitBBox.minX
        }

        var boards: [Workboard] = []
        for cand in ordered {
            guard !cand.rawRows.isEmpty else { continue }
            let effPageRef = cand.pageRef == "P0" && pageRef != "P0" ? pageRef : cand.pageRef

            if let match = findMatchingWorkboard(for: cand, in: boards) {
                var board = boards[match.boardIdx]
                let targetCols = max(board.headers.count, board.colBins.count)
                let alignedRows = cand.rawRows.map { rawRow in
                    alignRow(rawRow, mapping: match.mapping, targetCols: targetCols)
                }
                guard !alignedRows.isEmpty else { continue }

                let alignedSticky = cand.stickyHeaders.map { normalizeRow($0, to: targetCols) }
                let firstMatchesHeader = rowsMatchAsHeader(alignedRows[0], board.headers)
                    || (alignedSticky.map { !$0.isEmpty && rowsMatchAsHeader(alignedRows[0], $0) } ?? false)
                let bodyRows: [[String]] = firstMatchesHeader ? Array(alignedRows.dropFirst()) : alignedRows

                if !bodyRows.isEmpty {
                    let overlap = findSuffixOverlap(existing: board.rows, incoming: bodyRows)
                    let remaining = Array(bodyRows.dropFirst(overlap))

                    if !remaining.isEmpty {
                        let newConflicts = detectNumericConflicts(
                            existingRows: board.rows,
                            incomingRows: remaining,
                            fromScroll: board.lastScrollIdx,
                            toScroll: cand.scrollIdx
                        )
                        for c in newConflicts where !board.conflicts.contains(c) {
                            board.conflicts.append(c)
                        }

                        let room = max(0, maxRowsPerTable - board.rows.count)
                        if room > 0 {
                            let accepted = Array(remaining.prefix(room))
                            board.rows.append(contentsOf: accepted)
                            board.rowScrollIndices.append(contentsOf: Array(repeating: cand.scrollIdx, count: accepted.count))
                        }
                    }
                }

                board.lastScrollIdx = cand.scrollIdx
                board.lastUnitBBox = cand.unitBBox
                for (j, mappedI) in match.mapping.enumerated() {
                    if let i = mappedI, j < cand.colBins.count, i < board.colBins.count {
                        board.colBins[i] = cand.colBins[j]
                    }
                }
                if board.title.isEmpty && !cand.title.isEmpty {
                    board.title = cand.title
                }
                boards[match.boardIdx] = board
                continue
            }

            // Do not materialize an unmerged <3-row continuation fragment unless sticky headers supply a header row.
            let hasSticky = !(cand.stickyHeaders?.isEmpty ?? true)
            if cand.rawRows.count < 3 && !hasSticky {
                continue
            }
            guard boards.count < maxTables else { continue }

            let headers: [String]
            let bodyRows: [[String]]
            if let sticky = cand.stickyHeaders, !sticky.isEmpty {
                let colW = max(sticky.count, cand.rawRows.map(\.count).max() ?? 0)
                let normSticky = normalizeRow(sticky, to: colW)
                let normFirst = normalizeRow(cand.rawRows[0], to: colW)
                if rowsMatchAsHeader(normFirst, normSticky) {
                    headers = normSticky
                    bodyRows = cand.rawRows.dropFirst().map { normalizeRow($0, to: colW) }
                } else if cand.scrollIdx > 0 || cand.unitBBox.minY <= cand.stickyTopOffset + 0.08 {
                    // On scroll 0, never replace rawRows[0] with stickyHeaders unless directly adjacent to stickyBand.
                    headers = normSticky
                    bodyRows = cand.rawRows.map { normalizeRow($0, to: colW) }
                } else {
                    let rowW = max(cand.colBins.count, cand.rawRows.map(\.count).max() ?? 0)
                    headers = normalizeRow(cand.rawRows[0], to: rowW)
                    bodyRows = cand.rawRows.dropFirst().map { normalizeRow($0, to: rowW) }
                }
            } else {
                let colW = max(cand.colBins.count, cand.rawRows.map(\.count).max() ?? 0)
                headers = normalizeRow(cand.rawRows[0], to: colW)
                bodyRows = cand.rawRows.dropFirst().map { normalizeRow($0, to: colW) }
            }
            guard !bodyRows.isEmpty else { continue }

            let cappedBody = Array(bodyRows.prefix(maxRowsPerTable))
            let colW = max(headers.count, cappedBody.map(\.count).max() ?? 0)
            let normHeaders = normalizeRow(headers, to: colW)
            let normBody = cappedBody.map { normalizeRow($0, to: colW) }
            let anchor = EvidenceAnchor(
                pageRef: effPageRef,
                pid: cand.pid,
                windowID: cand.windowID,
                scrollIdx: cand.scrollIdx,
                heading: cand.title,
                unitBBox: cand.unitBBox
            )
            boards.append(Workboard(
                lastScrollIdx: cand.scrollIdx,
                lastUnitBBox: cand.unitBBox,
                colBins: cand.colBins,
                title: cand.title,
                headers: normHeaders,
                rows: normBody,
                rowScrollIndices: Array(repeating: cand.scrollIdx, count: normBody.count),
                conflicts: [],
                anchor: anchor
            ))
        }

        var nextTID = max(1, tableIDStart)
        var out: [KBTable] = []
        for board in boards.prefix(maxTables) {
            let tid = "T\(nextTID)"
            nextTID += 1
            let cleanTitle = SessionKnowledgeBase.sanitizeText(board.title, maxChars: 160)
            let cleanHeaders = board.headers.map { SessionKnowledgeBase.sanitizeText($0, maxChars: 240) }
            let colCount = max(cleanHeaders.count, board.rows.map(\.count).max() ?? 0)
            let normHeaders = normalizeRow(cleanHeaders, to: colCount)
            let cleanRows = board.rows.prefix(maxRowsPerTable).map { row in
                normalizeRow(row.map { SessionKnowledgeBase.sanitizeText($0, maxChars: 480) }, to: colCount)
            }
            let cleanIndices = Array(board.rowScrollIndices.prefix(cleanRows.count))
            let cleanConflicts = board.conflicts.map { SessionKnowledgeBase.sanitizeText($0, maxChars: 240) }.filter { !$0.isEmpty }
            let cleanAnchor = EvidenceAnchor(
                pageRef: pageRef == "P0" ? board.anchor.pageRef : pageRef,
                pid: board.anchor.pid,
                windowID: board.anchor.windowID,
                scrollIdx: board.anchor.scrollIdx,
                heading: cleanTitle,
                unitBBox: board.anchor.unitBBox
            )
            out.append(KBTable(
                id: tid,
                pageRef: cleanAnchor.pageRef,
                title: cleanTitle,
                headers: normHeaders,
                rows: cleanRows,
                anchor: cleanAnchor,
                rowScrollIndices: cleanIndices,
                conflicts: cleanConflicts
            ))
        }
        return out
    }

    static func columnsAlignMonotonically(
        from binsB: [(minX: CGFloat, maxX: CGFloat)],
        to binsA: [(minX: CGFloat, maxX: CGFloat)]
    ) -> Bool {
        guard abs(binsB.count - binsA.count) <= 1 else { return false }
        let totalCols = max(binsB.count, binsA.count)
        guard totalCols >= 2 else { return false }
        let (_, matchedCount) = alignColumnsMonotonically(from: binsB, to: binsA)
        return Double(matchedCount) / Double(totalCols) >= 0.75
    }

    private static func findMatchingWorkboard(
        for cand: TableCandidate,
        in boards: [Workboard]
    ) -> (boardIdx: Int, mapping: [Int?])? {
        for idx in boards.indices.reversed() {
            let board = boards[idx]
            guard cand.scrollIdx == board.lastScrollIdx + 1 else { continue }
            let geometryAdjacent = board.lastUnitBBox.maxY >= 0.78 && cand.unitBBox.minY <= max(0.25, cand.stickyTopOffset + 0.10)
            let titleA = normalizedTitle(board.title)
            let titleB = normalizedTitle(cand.title)
            let titleMatched = !titleA.isEmpty && titleA == titleB
            guard geometryAdjacent || titleMatched else { continue }
            guard abs(cand.colBins.count - board.colBins.count) <= 1 else { continue }
            let totalCols = max(cand.colBins.count, board.colBins.count)
            guard totalCols >= 2 else { continue }
            let (mapping, matchedCount) = alignColumnsMonotonically(from: cand.colBins, to: board.colBins)
            if Double(matchedCount) / Double(totalCols) >= 0.75 {
                return (idx, mapping)
            }
        }
        return nil
    }

    private static func alignColumnsMonotonically(
        from binsB: [(minX: CGFloat, maxX: CGFloat)],
        to binsA: [(minX: CGFloat, maxX: CGFloat)]
    ) -> (mapping: [Int?], matchedCount: Int) {
        let m = binsB.count
        let n = binsA.count
        guard m > 0, n > 0 else { return (Array(repeating: nil, count: m), 0) }

        func compatible(_ j: Int, _ i: Int) -> CGFloat? {
            let centerA = (binsA[i].minX + binsA[i].maxX) * 0.5
            let centerB = (binsB[j].minX + binsB[j].maxX) * 0.5
            let widthA = max(0.0, binsA[i].maxX - binsA[i].minX)
            let tol = max(0.035, 0.5 * widthA)
            let dist = abs(centerB - centerA)
            return dist <= tol ? dist : nil
        }

        // DP over (j, i) maximizing matchedCount, breaking ties by minimal total center distance.
        var dpCount = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        var dpDist = Array(repeating: Array(repeating: CGFloat(0), count: n + 1), count: m + 1)
        var choice = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1) // 1: match, 2: skip j, 3: skip i

        for j in stride(from: m - 1, through: 0, by: -1) {
            for i in stride(from: n - 1, through: 0, by: -1) {
                var bestCount = dpCount[j + 1][i]
                var bestDist = dpDist[j + 1][i]
                var bestAct = 2

                if dpCount[j][i + 1] > bestCount || (dpCount[j][i + 1] == bestCount && dpDist[j][i + 1] < bestDist) {
                    bestCount = dpCount[j][i + 1]
                    bestDist = dpDist[j][i + 1]
                    bestAct = 3
                }
                if let d = compatible(j, i) {
                    let cCount = 1 + dpCount[j + 1][i + 1]
                    let cDist = d + dpDist[j + 1][i + 1]
                    if cCount > bestCount || (cCount == bestCount && cDist < bestDist) {
                        bestCount = cCount
                        bestDist = cDist
                        bestAct = 1
                    }
                }
                dpCount[j][i] = bestCount
                dpDist[j][i] = bestDist
                choice[j][i] = bestAct
            }
        }

        var mapping = Array<Int?>(repeating: nil, count: m)
        var j = 0
        var i = 0
        while j < m && i < n {
            switch choice[j][i] {
            case 1:
                mapping[j] = i
                j += 1
                i += 1
            case 2:
                j += 1
            default:
                i += 1
            }
        }
        return (mapping, dpCount[0][0])
    }

    private static func alignRow(_ row: [String], mapping: [Int?], targetCols: Int) -> [String] {
        var out = Array(repeating: "", count: targetCols)
        for (j, cell) in row.enumerated() {
            let trimmed = cell.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let targetIdx: Int?
            if j < mapping.count {
                targetIdx = mapping[j]
            } else if j < targetCols {
                targetIdx = j
            } else {
                targetIdx = nil
            }
            if let idx = targetIdx, idx >= 0, idx < targetCols {
                out[idx] = out[idx].isEmpty ? trimmed : (out[idx] + " " + trimmed)
            }
        }
        return out
    }

    private static func normalizeRow(_ row: [String], to count: Int) -> [String] {
        guard count > 0 else { return [] }
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }

    private static func normalizedTitle(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        for suffix in ["(续)", "（续）", "(cont.)", "(continued)"] {
            if s.hasSuffix(suffix) {
                s = String(s.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return s
    }

    private static func rowsMatchAsHeader(_ r1: [String], _ r2: [String]) -> Bool {
        let cols = max(r1.count, r2.count)
        guard cols > 0 else { return false }
        var compared = 0
        var matched = 0
        for c in 0..<cols {
            let a = c < r1.count ? normalizeCell(r1[c]) : ""
            let b = c < r2.count ? normalizeCell(r2[c]) : ""
            if a.isEmpty && b.isEmpty { continue }
            compared += 1
            if a == b {
                matched += 1
                continue
            }
            if a.isEmpty || b.isEmpty { continue }
            let da = extractDigits(a)
            let db = extractDigits(b)
            if (!da.isEmpty || !db.isEmpty) && da != db { continue }
            if cellSimilarity(a, b) >= 0.85 {
                matched += 1
            }
        }
        return compared > 0 && Double(matched) / Double(compared) >= 0.75
    }

    private static func findSuffixOverlap(existing: [[String]], incoming: [[String]]) -> Int {
        let n = existing.count
        let m = incoming.count
        let maxW = min(12, n, m)
        guard maxW >= 1 else { return 0 }
        for w in stride(from: maxW, through: 1, by: -1) {
            if w == 1 {
                if rowsExactMatch(existing[n - 1], incoming[0]) {
                    return 1
                }
                continue
            }
            var allMatched = true
            for offset in 0..<w {
                if !rowsMatchForOverlap(existing[n - w + offset], incoming[offset]) {
                    allMatched = false
                    break
                }
            }
            if allMatched { return w }
        }
        return 0
    }

    private static func rowsExactMatch(_ a: [String], _ b: [String]) -> Bool {
        let cols = max(a.count, b.count)
        guard cols > 0 else { return false }
        for c in 0..<cols {
            let ca = normalizeCell(c < a.count ? a[c] : "")
            let cb = normalizeCell(c < b.count ? b[c] : "")
            if ca != cb { return false }
        }
        return true
    }

    private static func rowsMatchForOverlap(_ a: [String], _ b: [String]) -> Bool {
        let cols = max(a.count, b.count)
        guard cols > 0 else { return false }

        // Key column 0 check
        let a0 = normalizeCell(a.first ?? "")
        let b0 = normalizeCell(b.first ?? "")
        if hasStructuredLiteralOrDigits(a0) || hasStructuredLiteralOrDigits(b0) {
            if !structuredCellsEqual(a0, b0) { return false }
        }
        if cellSimilarity(a0, b0) < 0.90 { return false }

        var simSum = 0.0
        var activeCols = 0
        for c in 0..<cols {
            let ca = normalizeCell(c < a.count ? a[c] : "")
            let cb = normalizeCell(c < b.count ? b[c] : "")
            if ca.isEmpty && cb.isEmpty { continue }
            activeCols += 1
            if hasStructuredLiteralOrDigits(ca) || hasStructuredLiteralOrDigits(cb) {
                guard structuredCellsEqual(ca, cb) else { return false }
            }
            simSum += cellSimilarity(ca, cb)
        }
        guard activeCols > 0 else { return false }
        return (simSum / Double(activeCols)) >= 0.90
    }

    private static func detectNumericConflicts(
        existingRows: [[String]],
        incomingRows: [[String]],
        fromScroll: Int,
        toScroll: Int
    ) -> [String] {
        var conflicts: [String] = []
        let recentExisting = existingRows.suffix(min(existingRows.count, 48))
        for bRow in incomingRows {
            let keyB = normalizeCell(bRow.first ?? "")
            guard !keyB.isEmpty else { continue }
            for aRow in recentExisting {
                let keyA = normalizeCell(aRow.first ?? "")
                guard keyA == keyB else { continue }

                // Check non-numeric descriptor columns (1..<cols) match so multi-key grouped tables don't false-trigger.
                let cols = max(aRow.count, bRow.count)
                var descriptorMismatch = false
                var firstConflictPair: (String, String)?
                for c in 1..<cols {
                    let ca = c < aRow.count ? aRow[c] : ""
                    let cb = c < bRow.count ? bRow[c] : ""
                    let na = normalizeCell(ca)
                    let nb = normalizeCell(cb)
                    let da = extractDigits(na)
                    let db = extractDigits(nb)
                    if !da.isEmpty || !db.isEmpty {
                        // Numeric/structured column: if it also carries distinct alphabetic sub-key text (like Q1 vs Q2), check letters.
                        let la = extractLettersAndCJK(na)
                        let lb = extractLettersAndCJK(nb)
                        if !la.isEmpty && !lb.isEmpty && la != lb {
                            descriptorMismatch = true
                            break
                        }
                        if numericSignature(na) != numericSignature(nb) {
                            if firstConflictPair == nil {
                                firstConflictPair = (ca, cb)
                            }
                        }
                    } else if na != nb {
                        descriptorMismatch = true
                        break
                    }
                }
                if !descriptorMismatch, let (valA, valB) = firstConflictPair {
                    let keyRaw = (bRow.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let msg = "[CONFLICT scroll#\(fromScroll)->\(toScroll)] \(keyRaw): \(valA) vs \(valB)"
                    if !conflicts.contains(msg) {
                        conflicts.append(msg)
                    }
                }
            }
        }
        return conflicts
    }

    private static func normalizeCell(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func extractDigits(_ s: String) -> String {
        var out = ""
        for u in s.unicodeScalars where u.value >= 48 && u.value <= 57 {
            out.unicodeScalars.append(u)
        }
        return out
    }

    private static func extractLettersAndCJK(_ s: String) -> String {
        var out = ""
        for u in s.unicodeScalars where (u.value >= 97 && u.value <= 122) || u.value >= 0x4E00 {
            out.unicodeScalars.append(u)
        }
        return out
    }

    private static func numericSignature(_ s: String) -> String {
        let scalars = Array(s.unicodeScalars)
        var out = ""
        for i in scalars.indices {
            let u = scalars[i]
            if (u.value >= 48 && u.value <= 57) || u == "$" || u == "¥" || u == "€" || u == "£" || u == "%" {
                out.unicodeScalars.append(u)
            } else if u == "." || u == "-" {
                let prevDigit = i > 0 && scalars[i - 1].value >= 48 && scalars[i - 1].value <= 57
                let nextDigit = i + 1 < scalars.count && scalars[i + 1].value >= 48 && scalars[i + 1].value <= 57
                if (u == "." && prevDigit && nextDigit) || (u == "-" && nextDigit) {
                    out.unicodeScalars.append(u)
                }
            }
        }
        return out
    }

    private static func hasStructuredLiteralOrDigits(_ s: String) -> Bool {
        if s.unicodeScalars.contains(where: { $0.value >= 48 && $0.value <= 57 }) {
            return true
        }
        if s.contains("http://") || s.contains("https://") || s.contains("www.") {
            return true
        }
        return false
    }

    private static func structuredCellsEqual(_ a: String, _ b: String) -> Bool {
        let compactA = a.filter { !$0.isWhitespace }
        let compactB = b.filter { !$0.isWhitespace }
        if compactA == compactB { return true }
        return extractDigits(compactA) == extractDigits(compactB) && compactA == compactB
    }

    private static func cellSimilarity(_ a: String, _ b: String) -> Double {
        if a == b { return 1.0 }
        if a.isEmpty || b.isEmpty { return 0.0 }
        let bgA = bigrams(a)
        let bgB = bigrams(b)
        if bgA.isEmpty || bgB.isEmpty { return 0.0 }
        let inter = bgA.intersection(bgB).count
        let union = bgA.count + bgB.count - inter
        return union > 0 ? Double(inter) / Double(union) : 0.0
    }

    private static func bigrams(_ s: String) -> Set<String> {
        let chars = Array(s)
        guard chars.count >= 2 else { return s.isEmpty ? [] : [s] }
        var out = Set<String>()
        out.reserveCapacity(chars.count)
        for i in 0..<(chars.count - 1) {
            out.insert(String([chars[i], chars[i + 1]]))
        }
        return out
    }
}

enum PageLayoutExtractor {
    struct Result: Sendable {
        let verbatimText: String
        let headings: [String]
        let tables: [KBTable]
        let anchors: [EvidenceAnchor]
    }

    struct CandidateResult: Sendable {
        let verbatimText: String
        let headings: [String]
        let candidates: [TableCandidate]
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
        let extracted = extractWithCandidates(
            from: lines,
            pageRef: pageRef,
            pid: pid,
            windowID: windowID,
            bounds: bounds,
            scrollIdx: scrollIdx,
            tableIDStart: tableIDStart,
            stickyHeaders: nil,
            allowTwoRowContinuation: false
        )
        return Result(
            verbatimText: extracted.verbatimText,
            headings: extracted.headings,
            tables: extracted.tables,
            anchors: extracted.anchors
        )
    }

    static func extractWithCandidates(
        from lines: [VisualSearch.Line],
        pageRef: String,
        pid: pid_t,
        windowID: CGWindowID,
        bounds: CGRect,
        scrollIdx: Int = 0,
        tableIDStart: Int = 1,
        stickyHeaders: [String]? = nil,
        stickyHeaderColBins: [(minX: CGFloat, maxX: CGFloat)]? = nil,
        stickyTopOffset: CGFloat = 0,
        allowTwoRowContinuation: Bool = false
    ) -> CandidateResult {
        let usable = lines.filter {
            $0.confidence >= 0.3 && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard !usable.isEmpty else {
            return CandidateResult(verbatimText: "", headings: [], candidates: [], tables: [], anchors: [])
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

        // 3. Detect 2D table candidates from contiguous runs of multi-token rows with consistent X column bins.
        let binTolerance = max(18.0, safeW * 0.035)
        var candidates: [TableCandidate] = []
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
            let minRowsNeeded = (allowTwoRowContinuation && rowStartIsNearTop(run, bounds: bounds, safeH: safeH, stickyTopOffset: stickyTopOffset)) ? 2 : 3
            guard run.count >= minRowsNeeded else { continue }

            if let candidate = extractCandidateFromRun(
                run: run,
                binTolerance: binTolerance,
                pageRef: pageRef,
                title: headingBeforeTable,
                pid: pid,
                windowID: windowID,
                bounds: bounds,
                safeW: safeW,
                safeH: safeH,
                scrollIdx: scrollIdx,
                stickyHeaders: stickyHeaders,
                stickyHeaderColBins: stickyHeaderColBins,
                stickyTopOffset: stickyTopOffset,
                minMultiColRows: minRowsNeeded
            ) {
                candidates.append(candidate)
                if candidate.rawRows.count >= 3 {
                    let headers = candidate.rawRows[0]
                    let bodyRows = Array(candidate.rawRows.dropFirst())
                    let anchor = EvidenceAnchor(
                        pageRef: pageRef,
                        pid: pid,
                        windowID: windowID,
                        scrollIdx: scrollIdx,
                        heading: candidate.title,
                        unitBBox: candidate.unitBBox
                    )
                    let tbl = KBTable(
                        id: "T\(nextTID)",
                        pageRef: pageRef,
                        title: candidate.title,
                        headers: headers,
                        rows: bodyRows,
                        anchor: anchor
                    )
                    tables.append(tbl)
                    anchors.append(anchor)
                    nextTID += 1
                }
            }
        }

        return CandidateResult(
            verbatimText: textLines.joined(separator: "\n"),
            headings: headings,
            candidates: candidates,
            tables: tables,
            anchors: anchors
        )
    }

    private static func rowStartIsNearTop(_ run: [[VisualSearch.Line]], bounds: CGRect, safeH: CGFloat, stickyTopOffset: CGFloat = 0) -> Bool {
        guard let first = run.first?.first else { return false }
        let unitMinY = (first.rect.minY - bounds.minY) / safeH
        return unitMinY <= stickyTopOffset + 0.28
    }

    static func isHeadingLike(text: String, height: CGFloat, medianHeight: CGFloat) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 96 else { return false }
        guard height >= max(12.0, medianHeight * 1.28) else { return false }
        if trimmed.hasSuffix("。") || trimmed.hasSuffix(";") || trimmed.hasSuffix("；") { return false }
        return true
    }

    private static func extractCandidateFromRun(
        run: [[VisualSearch.Line]],
        binTolerance: CGFloat,
        pageRef: String,
        title: String,
        pid: pid_t,
        windowID: CGWindowID,
        bounds: CGRect,
        safeW: CGFloat,
        safeH: CGFloat,
        scrollIdx: Int,
        stickyHeaders: [String]?,
        stickyHeaderColBins: [(minX: CGFloat, maxX: CGFloat)]?,
        stickyTopOffset: CGFloat,
        minMultiColRows: Int
    ) -> TableCandidate? {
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

        // Assign cells to nearest bin; verify >= minMultiColRows occupy >= 2 distinct columns.
        var matrix: [[String]] = []
        var binMinX = Array(repeating: CGFloat.greatestFiniteMagnitude, count: bins.count)
        var binMaxX = Array(repeating: -CGFloat.greatestFiniteMagnitude, count: bins.count)
        var multiColRows = 0
        var occupiedBins = Set<Int>()
        for row in run {
            var cells = Array(repeating: "", count: bins.count)
            for item in row {
                let nearest = bins.indices.min(by: { abs(bins[$0] - item.rect.minX) < abs(bins[$1] - item.rect.minX) }) ?? 0
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                binMinX[nearest] = min(binMinX[nearest], item.rect.minX)
                binMaxX[nearest] = max(binMaxX[nearest], item.rect.maxX)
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
        guard multiColRows >= minMultiColRows, occupiedBins.count >= 2 else { return nil }

        // Compact unused bins and compute normalized `[0...1]` column bounds BEFORE splitting header row.
        let keptCols = occupiedBins.sorted()
        let compacted = matrix.map { row in keptCols.map { row[$0] } }
        guard compacted.count >= minMultiColRows else { return nil }

        let colBins: [(minX: CGFloat, maxX: CGFloat)] = keptCols.map { colIdx in
            let loRaw = binMinX[colIdx].isFinite ? binMinX[colIdx] : bins[colIdx]
            let hiRaw = binMaxX[colIdx].isFinite ? max(loRaw, binMaxX[colIdx]) : loRaw
            let lo = max(0.0, min(1.0, (loRaw - bounds.minX) / safeW))
            let hi = max(lo, min(1.0, (hiRaw - bounds.minX) / safeW))
            return (minX: lo, maxX: hi)
        }

        let allItems = run.flatMap { $0 }
        let bbox = allItems.dropFirst().reduce(allItems[0].rect) { $0.union($1.rect) }
        let unitBBox = unitRect(bbox, in: bounds, safeW: safeW, safeH: safeH)
        let alignedSticky: [String]?
        if let stickyHeaders, !stickyHeaders.isEmpty {
            if let stickyBins = stickyHeaderColBins, !stickyBins.isEmpty {
                alignedSticky = CrossScrollTableStitcher.columnsAlignMonotonically(from: stickyBins, to: colBins)
                    ? stickyHeaders
                    : nil
            } else {
                alignedSticky = stickyHeaders
            }
        } else {
            alignedSticky = nil
        }
        return TableCandidate(
            rawRows: compacted,
            colBins: colBins,
            unitBBox: unitBBox,
            scrollIdx: scrollIdx,
            title: title,
            stickyHeaders: alignedSticky,
            stickyTopOffset: stickyTopOffset,
            pageRef: pageRef,
            pid: pid,
            windowID: windowID
        )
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
              (TurboPrivacyPolicy.isRuntimeUnrestricted || (!frame.ax.secure && !frame.limitedSharing)),
              !PrivacySurfacePolicy.isEphemeralOnly(frame: frame, checkLiveSecureInput: checkLiveSecureInput) else {
            return
        }
        let bounds = frame.bounds
        guard bounds.width > 10, bounds.height > 10 else { return }

        let detectedURL = Self.extractSanitizedURLFromAX(frame.ax)
        let pageRefHint = knowledgeBase.reservePageRefForSurface(
            appBundle: frame.bundle,
            windowID: frame.windowID,
            windowTitle: frame.ax.windowTitle,
            urlSanitized: detectedURL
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
            urlSanitized: detectedURL,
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

    private static func extractSanitizedURLFromAX(_ ax: AXContext) -> String? {
        for item in ax.items where !item.windowControl && item.role != "AXSecureTextField" {
            let candidate = item.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if candidate.hasPrefix("http://") || candidate.hasPrefix("https://"),
               let clean = SessionKnowledgeBase.sanitizeURL(candidate) {
                return clean
            }
        }
        return nil
    }

    /// Coalesces background ANE Vision OCR + light AX heading/URL grab (`<= 30ms`) on `.utility` queue.
    func harvestFrameInBackground(frame: Observation, cgImage: CGImage?, scrollIdx: Int = 0) {
        guard (TurboPrivacyPolicy.isRuntimeUnrestricted || (!frame.ax.secure && !frame.limitedSharing)),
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
/// - Tier 1 (`~20–50ms`): Bounded AX document & table walker (`kAXRowsAttribute` `0..<128`, `<= 1,024` total cell IPC calls).
/// - Tier 2 (`~150–300ms`): Ephemeral unauthenticated public `http`/`https` HTML + `<table>` extractor.
/// - Tier 3 (`<= 3.2s` up to 20 screens): High-speed local burst scroll (`-78%`, `60ms` VSync) + pipelined ANE OCR (`maxConcurrent = 3`).
struct PageReader: @unchecked Sendable {
    static let maxSupportedScreens = 20
    static let defaultCaptureDeadlineMs = 3_200
    static let axMaxTableRows = 128
    static let axMaxTableCellIPCCalls = 1_024
    static let pinnedScrollZeroMaxChars = 1_600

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
        let truncated: Bool

        init(
            page: KBPage,
            tierUsed: PageReadTier,
            screensCaptured: Int,
            stoppedReason: String,
            usedFallback: Bool,
            truncated: Bool = false
        ) {
            self.page = page
            self.tierUsed = tierUsed
            self.screensCaptured = screensCaptured
            self.stoppedReason = stoppedReason
            self.usedFallback = usedFallback
            self.truncated = truncated
        }
    }

    struct ParsedHTML: Sendable {
        let title: String
        let headings: [String]
        let tables: [KBTable]
        let text: String
        let truncated: Bool

        init(
            title: String,
            headings: [String],
            tables: [KBTable],
            text: String,
            truncated: Bool = false
        ) {
            self.title = title
            self.headings = headings
            self.tables = tables
            self.text = text
            self.truncated = truncated
        }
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
        if TurboPrivacyPolicy.isRuntimeUnrestricted { return false }
        return PrivacySurfacePolicy.isEphemeralOnly(frame: frame)
            || frame.ax.secure
            || frame.limitedSharing
            || TurboPrivacyPolicy.isLiveSecureInputBlocked()
    }

    /// Determines whether Tier-1 AX content is sufficient to stop without Tier-2 HTTP or Tier-3 scroll OCR.
    /// Tightens the gate when an `http`/`https` web URL is present so browser/SPA shells returning only navigation chrome
    /// do not false-positive as complete documents, while keeping native `file://` apps on the standard threshold.
    static func isAXSnapshotSufficient(_ snapshot: AXDocumentSnapshot, mode: Mode) -> Bool {
        guard !snapshot.text.isEmpty || !snapshot.tables.isEmpty else { return false }
        let scheme = snapshot.url?.scheme?.lowercased()
        let hasWebURL = (scheme == "http" || scheme == "https")
        if mode == .viewport {
            if !hasWebURL { return true }
            return !snapshot.tables.isEmpty || snapshot.text.count >= 120
        }
        guard !snapshot.incomplete else { return false }
        if !hasWebURL {
            return snapshot.text.count >= 120 || !snapshot.tables.isEmpty
        }
        // Web/SPA page with `http`/`https` URL: require a substantive table (>= 3 rows) OR genuine document prose
        // (>= 600 chars with headings or >= 3 substantive body lines) to avoid chrome-only false-positives.
        if snapshot.tables.contains(where: { $0.rows.count >= 3 }) {
            return true
        }
        guard snapshot.text.count >= 600 else { return false }
        if !snapshot.headings.isEmpty {
            return true
        }
        var substantiveLines = 0
        for line in snapshot.text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { continue }
            if trimmed.count >= 24 {
                substantiveLines += 1
                if substantiveLines >= 3 { return true }
            }
        }
        return false
    }

    /// Pins `scroll#0` title/header metadata inside `PageReader` BEFORE chunked ingestion so long
    /// 20-screen reads (> 48k chars) retain both `scroll#0`'s opening title/header and newest tail chunks
    /// without altering `SessionKnowledgeBase.boundChunksToCharBudget`.
    static func packChunksPreservingScrollZeroHeader(
        chunks: [ScrollChunk],
        stitchedText: String,
        titleHint: String,
        headings: [String],
        maxChars: Int = SessionKnowledgeBase.defaultMaxCharsPerPage
    ) -> (chunks: [ScrollChunk], text: String, truncated: Bool) {
        let cap = max(512, maxChars)
        let chunksTotal = chunks.reduce(0) { $0 + $1.text.count }
        if chunksTotal <= cap && stitchedText.count <= cap {
            return (chunks, stitchedText, false)
        }
        guard !chunks.isEmpty else {
            let clipped = SessionKnowledgeBase.sanitizeText(stitchedText, maxChars: cap)
            return ([], clipped, stitchedText.count > cap)
        }

        // 1. Build a compact pinned `scroll#0` header chunk (`<= pinnedScrollZeroMaxChars`).
        let firstChunk = chunks[0]
        var headerParts: [String] = []
        let cleanTitle = SessionKnowledgeBase.sanitizeText(titleHint, maxChars: 240)
        if !cleanTitle.isEmpty && !firstChunk.text.contains(cleanTitle) {
            headerParts.append(cleanTitle)
        }
        let topHeadings = headings.prefix(4).filter { !$0.isEmpty && !firstChunk.text.contains($0) }
        if !topHeadings.isEmpty {
            headerParts.append(topHeadings.joined(separator: " / "))
        }
        headerParts.append(firstChunk.text)
        let pinLimit = min(Self.pinnedScrollZeroMaxChars, max(256, cap / 4))
        let pinnedText = SessionKnowledgeBase.sanitizeText(
            headerParts.joined(separator: "\n"),
            maxChars: pinLimit
        )
        let pinnedChunk = ScrollChunk(
            scrollIdx: firstChunk.scrollIdx,
            heading: firstChunk.heading.isEmpty ? (headings.first ?? cleanTitle) : firstChunk.heading,
            unitBBox: firstChunk.unitBBox,
            text: pinnedText,
            capturedAt: firstChunk.capturedAt
        )

        // 2. Pack remaining budget with the newest chunks (from tail backwards) so both `scroll#0` header
        //    and recent tail screens stay within `cap`, preventing `boundChunksToCharBudget` from dropping `scroll#0`.
        var remainingBudget = max(0, cap - pinnedChunk.text.count)
        var keptTailReversed: [ScrollChunk] = []
        for chunk in chunks.dropFirst().reversed() {
            guard remainingBudget > 0 else { break }
            if chunk.text.count <= remainingBudget {
                keptTailReversed.append(chunk)
                remainingBudget -= chunk.text.count
            } else if keptTailReversed.isEmpty && remainingBudget >= 128 {
                let clipped = ScrollChunk(
                    scrollIdx: chunk.scrollIdx,
                    heading: chunk.heading,
                    unitBBox: chunk.unitBBox,
                    text: String(chunk.text.suffix(remainingBudget)),
                    capturedAt: chunk.capturedAt
                )
                keptTailReversed.append(clipped)
                remainingBudget = 0
                break
            } else {
                break
            }
        }

        let packedChunks = [pinnedChunk] + keptTailReversed.reversed()
        let marker = "\n…[中间屏幕已按预算折叠，保留首屏标题与尾屏内容]…\n"
        let tailBody = keptTailReversed.reversed().map(\.text).joined(separator: "\n")
        let assembledText: String
        if tailBody.isEmpty {
            assembledText = pinnedChunk.text
        } else {
            let tailAllowed = max(0, cap - pinnedChunk.text.count - marker.count)
            let boundedTail = tailBody.count <= tailAllowed ? tailBody : String(tailBody.suffix(tailAllowed))
            assembledText = SessionKnowledgeBase.sanitizeText(pinnedChunk.text + marker + boundedTail, maxChars: cap)
        }
        return (packedChunks, assembledText, true)
    }

    // MARK: - Unified 3-Tier Orchestrator

    func readPage(
        frame: Observation,
        mode: Mode = .fullPage,
        maxScreens: Int = 8,
        captureDeadlineMs: Int = PageReader.defaultCaptureDeadlineMs,
        scrollProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil,
        captureScreen: (@Sendable () async throws -> (CGImage, [UInt8], CGRect))? = nil,
        scrollDown: (@Sendable (Int32) async throws -> Void)? = nil,
        nudgeFallback: (@Sendable (_ allowPageDown: Bool) async throws -> Void)? = nil,
        onScrollDispatched: (@Sendable (UInt64) -> Void)? = nil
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
        let axSufficient = Self.isAXSnapshotSufficient(axSnap, mode: mode)
        if axSufficient {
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
            return ReadResult(
                page: page,
                tierUsed: .ax,
                screensCaptured: 1,
                stoppedReason: "ax_sufficient",
                usedFallback: false,
                truncated: axSnap.incomplete
            )
        }

        let resolvedPageRefHint = knowledgeBase.reservePageRefForSurface(
            appBundle: frame.bundle,
            windowID: frame.windowID,
            windowTitle: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
            urlSanitized: axURLSanitized
        )

        // Tier 2: Public unauthenticated HTML + <table> extractor (~150-300ms)
        if let rawURL = axSnap.url, Self.isAllowedPublicURL(rawURL) {
            try Task.checkCancellation()
            if let parsed = await fetchAndExtractHTML(
                url: rawURL,
                tier1Title: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
                tier1Headings: axSnap.headings,
                pageRef: resolvedPageRefHint,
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
                    pageRef: resolvedPageRefHint,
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
                return ReadResult(
                    page: page,
                    tierUsed: .http,
                    screensCaptured: 1,
                    stoppedReason: "http_extracted",
                    usedFallback: true,
                    truncated: parsed.truncated
                )
            }
        }

        // Tier 3: Burst Scroll + Pipelined ANE Vision OCR (up to 20 screens, <= 3.2s wall-clock deadline)
        let cappedScreens = min(max(1, maxScreens), Self.maxSupportedScreens)
        if let captureScreen, let scrollDown, mode == .fullPage {
            return try await readByScrollOCR(
                frame: frame,
                titleHint: axSnap.title.isEmpty ? frame.ax.windowTitle : axSnap.title,
                urlSanitized: axURLSanitized,
                pageRefHint: resolvedPageRefHint,
                maxScreens: cappedScreens,
                captureDeadlineMs: captureDeadlineMs,
                scrollProgress: scrollProgress,
                captureScreen: captureScreen,
                scrollDown: scrollDown,
                nudgeFallback: nudgeFallback,
                onScrollDispatched: onScrollDispatched
            )
        }

        // Viewport-only fallback when AX was empty/insufficient: OCR current frame without scrolling.
        let recognized = Self.recognizeCGImage(frame.picture.image, bounds: frame.bounds)
        let layout = PageLayoutExtractor.reconstruct(
            from: recognized,
            pageRef: resolvedPageRefHint,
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
        let singleTruncated = (mode == .fullPage) || (mergedText.count >= SessionKnowledgeBase.defaultMaxCharsPerPage)
        return ReadResult(
            page: page,
            tierUsed: .scrollOCR,
            screensCaptured: 1,
            stoppedReason: mode == .viewport ? "viewport_ocr" : "single_frame_ocr",
            usedFallback: true,
            truncated: singleTruncated
        )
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
        var cellIPCBudget = Self.axMaxTableCellIPCCalls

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
                    bounds: bounds,
                    cellIPCBudget: &cellIPCBudget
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
        let joinedLines = cleanedLines.joined(separator: "\n")
        let finalText = SessionKnowledgeBase.sanitizeText(
            joinedLines,
            maxChars: SessionKnowledgeBase.defaultMaxCharsPerPage
        )
        return ParsedHTML(
            title: SessionKnowledgeBase.sanitizeText(pageTitle, maxChars: 240),
            headings: headings.map { SessionKnowledgeBase.sanitizeText($0, maxChars: 160) }.filter { !$0.isEmpty },
            tables: tables,
            text: finalText,
            truncated: joinedLines.count > SessionKnowledgeBase.defaultMaxCharsPerPage
        )
    }

    // MARK: - Tier 3: Burst Scroll + Pipelined ANE Vision OCR

    func readByScrollOCR(
        frame: Observation,
        titleHint: String,
        urlSanitized: String?,
        pageRefHint: String,
        maxScreens: Int = 8,
        captureDeadlineMs: Int = PageReader.defaultCaptureDeadlineMs,
        scrollProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil,
        captureScreen: @Sendable () async throws -> (CGImage, [UInt8], CGRect),
        scrollDown: @Sendable (Int32) async throws -> Void,
        nudgeFallback: (@Sendable (_ allowPageDown: Bool) async throws -> Void)? = nil,
        onScrollDispatched: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> ReadResult {
        guard !Self.isBlocked(frame: frame) else {
            throw DiveError("当前窗口处于隐私或受保护输入状态，已阻止滚动读取。")
        }
        let cappedScreens = min(max(1, maxScreens), Self.maxSupportedScreens)
        let effectiveDeadlineMs = max(50, min(captureDeadlineMs, Self.defaultCaptureDeadlineMs))
        let captureDeadlineNs = DispatchTime.now().uptimeNanoseconds &+ UInt64(effectiveDeadlineMs) * 1_000_000
        let pid = frame.pid
        let windowID = frame.windowID

        struct ScreenOCRResult: Sendable {
            let scrollIdx: Int
            let bounds: CGRect
            let lines: [VisualSearch.Line]
            let layout: PageLayoutExtractor.CandidateResult
        }

        struct OCRJob: @unchecked Sendable {
            let scrollIdx: Int
            let image: CGImage
            let bounds: CGRect
            let tableHint: Int
        }

        /// Explicit non-dropping bounded OCR slot gate (`inFlight + queued <= 6`, `maxConcurrent = 3` workers on `tier3OCRQueue`).
        final class NonDroppingOCRPool: @unchecked Sendable {
            private let maxConcurrent = 3
            private let maxTotalSlots = 6
            private let lock = NSLock()
            private var inFlight = 0
            private var queued: [OCRJob] = []
            private var completed: [ScreenOCRResult] = []
            private var slotWaiters: [(id: UUID, cont: CheckedContinuation<Void, Error>)] = []
            private var drainWaiters: [(id: UUID, cont: CheckedContinuation<[ScreenOCRResult], Error>)] = []
            private var cancelled = false
            private var firstError: Error?

            private let pageRef: String
            private let pid: pid_t
            private let windowID: CGWindowID
            private let totalScreens: Int
            private let frame: Observation
            private let onProgress: (@Sendable (Int, Int, Int, Int) -> Void)?
            private var runningTableCount = 0
            private var runningRowCount = 0

            init(
                pageRef: String,
                pid: pid_t,
                windowID: CGWindowID,
                totalScreens: Int,
                frame: Observation,
                onProgress: (@Sendable (Int, Int, Int, Int) -> Void)?
            ) {
                self.pageRef = pageRef
                self.pid = pid
                self.windowID = windowID
                self.totalScreens = totalScreens
                self.frame = frame
                self.onProgress = onProgress
            }

            func submit(_ job: OCRJob) async throws {
                try await waitForAdmissionSlot()
                let shouldDispatch: Bool = try lock.withLock {
                    if cancelled { throw firstError ?? CancellationError() }
                    if inFlight < maxConcurrent {
                        inFlight += 1
                        return true
                    }
                    queued.append(job)
                    return false
                }
                if shouldDispatch {
                    PageReader.tier3OCRQueue.async { [weak self] in
                        self?.runWorker(initialJob: job)
                    }
                }
            }

            private func waitForAdmissionSlot() async throws {
                while true {
                    try Task.checkCancellation()
                    let canEnter = try lock.withLock { () -> Bool in
                        if cancelled || Task.isCancelled { throw firstError ?? CancellationError() }
                        return (inFlight + queued.count) < maxTotalSlots
                    }
                    if canEnter { return }
                    let waiterID = UUID()
                    try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                            let immediate: Result<Void, Error>? = lock.withLock {
                                if cancelled || Task.isCancelled {
                                    return .failure(firstError ?? CancellationError())
                                }
                                if (inFlight + queued.count) < maxTotalSlots {
                                    return .success(())
                                }
                                slotWaiters.append((waiterID, cont))
                                return nil
                            }
                            if let immediate {
                                cont.resume(with: immediate)
                            }
                        }
                    } onCancel: { [weak self] in
                        self?.cancelSlotWaiter(id: waiterID)
                    }
                }
            }

            private func cancelSlotWaiter(id: UUID) {
                let cont = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                    guard let idx = slotWaiters.firstIndex(where: { $0.id == id }) else { return nil }
                    return slotWaiters.remove(at: idx).cont
                }
                cont?.resume(throwing: CancellationError())
            }

            private func abortFromWorker(error: Error?) {
                let (slots, drains, errToThrow): (
                    [(id: UUID, cont: CheckedContinuation<Void, Error>)],
                    [(id: UUID, cont: CheckedContinuation<[ScreenOCRResult], Error>)],
                    Error
                ) = lock.withLock {
                    inFlight = max(0, inFlight - 1)
                    if !cancelled {
                        cancelled = true
                        if firstError == nil { firstError = error }
                    }
                    queued.removeAll()
                    completed.removeAll()
                    let s = slotWaiters
                    slotWaiters.removeAll()
                    let d = drainWaiters
                    drainWaiters.removeAll()
                    return (s, d, firstError ?? CancellationError())
                }
                for item in slots { item.cont.resume(throwing: errToThrow) }
                for item in drains { item.cont.resume(throwing: errToThrow) }
            }

            private func runWorker(initialJob: OCRJob) {
                var currentJob: OCRJob? = initialJob
                while let job = currentJob {
                    let aborted = lock.withLock { cancelled }
                    if aborted || PageReader.isBlocked(frame: frame) || AudioInputGuard.shared.isScreenLocked {
                        abortFromWorker(error: aborted ? nil : DiveError("扫描过程中检测到隐私或安全输入状态，已立即清空并中止。"))
                        break
                    }
                    let lines = PageReader.recognizeCGImage(job.image, bounds: job.bounds)
                    let abortedAfter = lock.withLock { cancelled }
                    if abortedAfter || PageReader.isBlocked(frame: frame) || AudioInputGuard.shared.isScreenLocked {
                        abortFromWorker(error: abortedAfter ? nil : DiveError("扫描过程中检测到隐私或安全输入状态，已立即清空并中止。"))
                        break
                    }
                    let layout = PageLayoutExtractor.extractWithCandidates(
                        from: lines,
                        pageRef: pageRef,
                        pid: pid,
                        windowID: windowID,
                        bounds: job.bounds,
                        scrollIdx: job.scrollIdx,
                        tableIDStart: job.tableHint,
                        stickyHeaders: nil,
                        allowTwoRowContinuation: job.scrollIdx >= 1
                    )
                    let result = ScreenOCRResult(
                        scrollIdx: job.scrollIdx,
                        bounds: job.bounds,
                        lines: lines,
                        layout: layout
                    )

                    let (nextJob, waiterToWake, progressValues, drainsToComplete, sortedCompleted): (
                        OCRJob?,
                        CheckedContinuation<Void, Error>?,
                        (Int, Int, Int, Int)?,
                        [(id: UUID, cont: CheckedContinuation<[ScreenOCRResult], Error>)],
                        [ScreenOCRResult]
                    ) = lock.withLock {
                        if cancelled {
                            inFlight = max(0, inFlight - 1)
                            let drains = (inFlight == 0 && queued.isEmpty) ? drainWaiters : []
                            if !drains.isEmpty { drainWaiters.removeAll() }
                            return (nil, nil, nil, drains, [])
                        }
                        completed.append(result)
                        runningTableCount += layout.tables.count
                        runningRowCount += layout.tables.reduce(0) { $0 + $1.rows.count }
                        let prog = (job.scrollIdx + 1, totalScreens, runningTableCount, runningRowCount)
                        if !queued.isEmpty {
                            let next = queued.removeFirst()
                            let wake = slotWaiters.isEmpty ? nil : slotWaiters.removeFirst().cont
                            return (next, wake, prog, [], [])
                        }
                        inFlight = max(0, inFlight - 1)
                        let wake = slotWaiters.isEmpty ? nil : slotWaiters.removeFirst().cont
                        let drains = (inFlight == 0) ? drainWaiters : []
                        var sortedResults: [ScreenOCRResult] = []
                        if !drains.isEmpty {
                            drainWaiters.removeAll()
                            sortedResults = completed.sorted { $0.scrollIdx < $1.scrollIdx }
                        }
                        return (nil, wake, prog, drains, sortedResults)
                    }

                    if let prog = progressValues {
                        onProgress?(prog.0, prog.1, prog.2, prog.3)
                    }
                    waiterToWake?.resume(returning: ())
                    if !drainsToComplete.isEmpty {
                        for d in drainsToComplete { d.cont.resume(returning: sortedCompleted) }
                    }
                    currentJob = nextJob
                }
            }

            func hasIdenticalChunkStreak() -> Bool {
                lock.withLock {
                    guard completed.count >= 2 else { return false }
                    let sorted = completed.sorted { $0.scrollIdx < $1.scrollIdx }
                    var streak = 0
                    var prevText = ""
                    for item in sorted {
                        let text = item.layout.verbatimText
                        if !text.isEmpty && text == prevText {
                            streak += 1
                            if streak >= 2 { return true }
                        } else {
                            streak = 0
                            prevText = text
                        }
                    }
                    return false
                }
            }

            func drainAll() async throws -> [ScreenOCRResult] {
                try Task.checkCancellation()
                let drainID = UUID()
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[ScreenOCRResult], Error>) in
                        enum Immediate {
                            case done([ScreenOCRResult])
                            case fail(Error)
                        }
                        let immediate: Immediate? = lock.withLock {
                            if cancelled {
                                return .fail(firstError ?? CancellationError())
                            }
                            if inFlight == 0 && queued.isEmpty {
                                return .done(completed.sorted { $0.scrollIdx < $1.scrollIdx })
                            }
                            drainWaiters.append((drainID, cont))
                            return nil
                        }
                        switch immediate {
                        case .done(let results):
                            cont.resume(returning: results)
                        case .fail(let err):
                            cont.resume(throwing: err)
                        case nil:
                            break
                        }
                    }
                } onCancel: { [weak self] in
                    self?.cancelAll(error: CancellationError())
                }
            }

            func cancelQueuedAndSnapshotCompleted() throws -> [ScreenOCRResult] {
                let (slots, drains, wasAlreadyCancelled, errToThrow, snapshot): (
                    [(id: UUID, cont: CheckedContinuation<Void, Error>)],
                    [(id: UUID, cont: CheckedContinuation<[ScreenOCRResult], Error>)],
                    Bool,
                    Error,
                    [ScreenOCRResult]
                ) = lock.withLock {
                    let alreadyCancelled = cancelled
                    if !cancelled {
                        cancelled = true
                        if firstError == nil { firstError = CancellationError() }
                    }
                    queued.removeAll()
                    let snap = completed.sorted { $0.scrollIdx < $1.scrollIdx }
                    completed.removeAll()
                    let s = slotWaiters
                    slotWaiters.removeAll()
                    let d = drainWaiters
                    drainWaiters.removeAll()
                    return (s, d, alreadyCancelled, firstError ?? CancellationError(), snap)
                }
                for item in slots { item.cont.resume(throwing: errToThrow) }
                for item in drains { item.cont.resume(throwing: errToThrow) }
                if wasAlreadyCancelled {
                    throw errToThrow
                }
                return snapshot
            }

            func cancelAll(error: Error? = nil) {
                let (slots, drains, errToThrow): (
                    [(id: UUID, cont: CheckedContinuation<Void, Error>)],
                    [(id: UUID, cont: CheckedContinuation<[ScreenOCRResult], Error>)],
                    Error
                ) = lock.withLock {
                    if !cancelled {
                        cancelled = true
                        if firstError == nil { firstError = error }
                    }
                    queued.removeAll()
                    completed.removeAll()
                    let s = slotWaiters
                    slotWaiters.removeAll()
                    let d = drainWaiters
                    drainWaiters.removeAll()
                    return (s, d, firstError ?? CancellationError())
                }
                for item in slots { item.cont.resume(throwing: errToThrow) }
                for item in drains { item.cont.resume(throwing: errToThrow) }
            }
        }

        let pool = NonDroppingOCRPool(
            pageRef: pageRefHint,
            pid: pid,
            windowID: windowID,
            totalScreens: cappedScreens,
            frame: frame,
            onProgress: scrollProgress
        )
        defer { pool.cancelAll() }

        var recentLumas: [(scrollIdx: Int, luma: [UInt8])] = []
        var screensCaptured = 0
        var stoppedReason = "max_screens"
        var lastScrollNs: UInt64 = 0
        var stickyRatio: CGFloat = 0
        var didTryScreen1Nudge = false
        let baseTableID = knowledgeBase.nextTableIDHint()

        var effectiveDeadlineNs = captureDeadlineNs
        var deadlineCreditUsedNs: UInt64 = 0
        let maxDeadlineCreditNs: UInt64 = 2_500_000_000

        func ensurePrivacyOrAbort() throws {
            if Task.isCancelled
                || LiveDispatchGate.current?.isCancelled == true
                || RealtimeInterruptBus.shared.pendingTakeoverEpoch != 0 {
                let err = CancellationError()
                pool.cancelAll(error: err)
                throw err
            }
            if Self.isBlocked(frame: frame) || TurboPrivacyPolicy.isLiveSecureInputBlocked() || AudioInputGuard.shared.isScreenLocked {
                let err = DiveError("当前窗口处于隐私或受保护输入状态，已立即中止滚动读取。")
                pool.cancelAll(error: err)
                throw err
            }
        }

        /// Zero-overhead fast path when `LiveDispatchGate.current?.isPaused != true`.
        /// Returns `false` when a hard pause or generation invalidation requires stopping with `stoppedReason = "interrupted"`.
        func awaitSoftPauseIfNeeded() async throws -> Bool {
            try ensurePrivacyOrAbort()
            guard let gate = LiveDispatchGate.current else { return true }
            guard gate.isPaused else { return true }
            if gate.isHardPaused {
                return false
            }
            let waitStartNs = DispatchTime.now().uptimeNanoseconds
            let resumed: Bool
            do {
                resumed = try await gate.waitWhileSoftPaused()
            } catch {
                pool.cancelAll(error: error)
                throw error
            }
            guard resumed else {
                return false
            }
            let waitEndNs = DispatchTime.now().uptimeNanoseconds
            if waitEndNs > waitStartNs && deadlineCreditUsedNs < maxDeadlineCreditNs {
                let waitedNs = waitEndNs - waitStartNs
                let credit = min(waitedNs, maxDeadlineCreditNs - deadlineCreditUsedNs)
                deadlineCreditUsedNs &+= credit
                let (sum, overflow) = effectiveDeadlineNs.addingReportingOverflow(credit)
                effectiveDeadlineNs = overflow ? .max : sum
            }
            try ensurePrivacyOrAbort()
            if gate.isHardPaused {
                return false
            }
            return true
        }

        /// Sleeps in <=12ms slices so hard aborts and hard pauses stop scrolling promptly.
        /// Returns `false` when a hard pause requires stopping with `stoppedReason = "interrupted"`.
        func interruptibleSleep(milliseconds totalMs: Int) async throws -> Bool {
            let until = ContinuousClock.now + .milliseconds(totalMs)
            while ContinuousClock.now < until {
                try ensurePrivacyOrAbort()
                if LiveDispatchGate.current?.isHardPaused == true {
                    return false
                }
                let sliceEnd = min(until, ContinuousClock.now + .milliseconds(12))
                do {
                    try await Task.sleep(until: sliceEnd, clock: .continuous)
                } catch {
                    pool.cancelAll(error: error)
                    throw error
                }
            }
            try ensurePrivacyOrAbort()
            if LiveDispatchGate.current?.isHardPaused == true {
                return false
            }
            return true
        }

        for idx in 0..<cappedScreens {
            try ensurePrivacyOrAbort()
            if lastScrollNs > 0 {
                while DispatchTime.now().uptimeNanoseconds < lastScrollNs {
                    do {
                        try await Task.sleep(for: .milliseconds(2))
                    } catch {
                        pool.cancelAll(error: error)
                        throw error
                    }
                    try ensurePrivacyOrAbort()
                    if LiveDispatchGate.current?.isHardPaused == true {
                        stoppedReason = "interrupted"
                        break
                    }
                }
                if stoppedReason == "interrupted" { break }
            }
            if idx > 0 {
                if !(try await awaitSoftPauseIfNeeded()) {
                    stoppedReason = "interrupted"
                    break
                }
                if DispatchTime.now().uptimeNanoseconds >= effectiveDeadlineNs {
                    stoppedReason = "deadline"
                    break
                }
            }

            var (cgImage, luma, bounds) = try await captureScreen()
            var capturedNs = DispatchTime.now().uptimeNanoseconds
            try ensurePrivacyOrAbort()

            if idx > 0, let prev = recentLumas.last {
                var delta = (prev.luma.count == luma.count && !luma.isEmpty) ? Core.change(prev.luma, luma) : 1.0
                if idx == 1 && delta < 0.008 && !didTryScreen1Nudge {
                    didTryScreen1Nudge = true
                    if !(try await awaitSoftPauseIfNeeded()) {
                        stoppedReason = "interrupted"
                        break
                    }
                    let allowPageDown = !TextInputGate.isEditableFocus(in: frame) && !Self.isBlocked(frame: frame)
                    var nudgedByAX = false
                    if pid > 0 && LiveDispatchGate.mayCommit {
                        nudgedByAX = AXInspector().scrollPage(pid: pid, at: bounds.center, dx: 0, dy: -1)
                    }
                    if !nudgedByAX {
                        if let nudgeFallback {
                            try await nudgeFallback(allowPageDown)
                        } else {
                            let nudgePixels = Int32(-max(240, Int((bounds.height * 0.85).rounded())))
                            try await scrollDown(nudgePixels)
                        }
                    }
                    let nudgeDoneNs = DispatchTime.now().uptimeNanoseconds
                    lastScrollNs = nudgeDoneNs
                    onScrollDispatched?(nudgeDoneNs)
                    if !(try await interruptibleSleep(milliseconds: 60)) {
                        stoppedReason = "interrupted"
                        break
                    }
                    if !(try await awaitSoftPauseIfNeeded()) {
                        stoppedReason = "interrupted"
                        break
                    }
                    (cgImage, luma, bounds) = try await captureScreen()
                    capturedNs = DispatchTime.now().uptimeNanoseconds
                    try ensurePrivacyOrAbort()
                    delta = (prev.luma.count == luma.count && !luma.isEmpty) ? Core.change(prev.luma, luma) : 1.0
                }
                if delta < 0.008 {
                    stoppedReason = "bottom"
                    break
                }
                // Guard against bottom rubber-band bounce (screen k matching screen k-2 or earlier).
                if idx >= 2, !luma.isEmpty {
                    let bounced = recentLumas.dropLast().contains { earlier in
                        earlier.luma.count == luma.count && Core.change(earlier.luma, luma) < 0.008
                    }
                    if bounced {
                        stoppedReason = "bottom"
                        break
                    }
                }
                // Detect persistent top stickyBand across scroll 0 -> 1 (<= 0.28 * height, disabled < 360pt).
                if idx == 1, let first = recentLumas.first {
                    stickyRatio = Self.detectStickyBandRatio(luma0: first.luma, luma1: luma, bounds: bounds)
                }
            }

            if !luma.isEmpty {
                recentLumas.append((idx, luma))
                if recentLumas.count > 4 { recentLumas.removeFirst() }
            }
            screensCaptured += 1

            let job = OCRJob(
                scrollIdx: idx,
                image: cgImage,
                bounds: bounds,
                tableHint: baseTableID + idx * 4
            )
            try await pool.submit(job)

            if pool.hasIdenticalChunkStreak() {
                stoppedReason = "duplicate_end"
                break
            }

            if idx + 1 < cappedScreens {
                while DispatchTime.now().uptimeNanoseconds < max(lastScrollNs, capturedNs) {
                    do {
                        try await Task.sleep(for: .milliseconds(2))
                    } catch {
                        pool.cancelAll(error: error)
                        throw error
                    }
                    try ensurePrivacyOrAbort()
                    if LiveDispatchGate.current?.isHardPaused == true {
                        stoppedReason = "interrupted"
                        break
                    }
                }
                if stoppedReason == "interrupted" { break }
                if !(try await awaitSoftPauseIfNeeded()) {
                    stoppedReason = "interrupted"
                    break
                }
                if DispatchTime.now().uptimeNanoseconds >= effectiveDeadlineNs {
                    stoppedReason = "deadline"
                    break
                }
                let stickyH = stickyRatio > 0 ? bounds.height * stickyRatio : 0
                let rawStep = stickyH > 0
                    ? 0.72 * max(120.0, bounds.height - stickyH)
                    : 0.78 * bounds.height
                let scrollPixels = Int32(-max(120, Int(rawStep.rounded())))
                try await scrollDown(scrollPixels)
                let scrollDoneNs = DispatchTime.now().uptimeNanoseconds
                lastScrollNs = scrollDoneNs
                onScrollDispatched?(scrollDoneNs)
                if !(try await interruptibleSleep(milliseconds: 60)) {
                    stoppedReason = "interrupted"
                    break
                }
            }
        }

        let completed: [ScreenOCRResult]
        if stoppedReason == "interrupted" {
            completed = try pool.cancelQueuedAndSnapshotCompleted()
        } else {
            completed = try await pool.drainAll()
        }
        try ensurePrivacyOrAbort()
        if stoppedReason == "max_screens" && pool.hasIdenticalChunkStreak() {
            stoppedReason = "duplicate_end"
        }

        // Extract sticky table header (with normalized X-bins) from stickyBand (scroll 0 or 1) and strip stickyBand from continuation screens.
        let detectedSticky = stickyRatio > 0
            ? Self.extractStickyHeaders(from: completed.prefix(2).map { ($0.lines, $0.bounds) }, stickyRatio: stickyRatio)
            : nil

        var stitchedText = ""
        var headings: [String] = []
        var allCandidates: [TableCandidate] = []
        var chunks: [ScrollChunk] = []
        var anchors: [EvidenceAnchor] = []
        var previousChunksText: [String] = []
        let now = Date()

        for res in completed {
            let effectiveLayout: PageLayoutExtractor.CandidateResult
            if stickyRatio > 0 && res.scrollIdx >= 1 {
                let safeH = max(1.0, res.bounds.height)
                let nonStickyLines = res.lines.filter { line in
                    let unitMidY = (line.rect.midY - res.bounds.minY) / safeH
                    return unitMidY > stickyRatio + 0.005
                }
                effectiveLayout = PageLayoutExtractor.extractWithCandidates(
                    from: nonStickyLines,
                    pageRef: pageRefHint,
                    pid: pid,
                    windowID: windowID,
                    bounds: res.bounds,
                    scrollIdx: res.scrollIdx,
                    tableIDStart: baseTableID + res.scrollIdx * 4,
                    stickyHeaders: detectedSticky?.headers,
                    stickyHeaderColBins: detectedSticky?.colBins,
                    stickyTopOffset: stickyRatio,
                    allowTwoRowContinuation: true
                )
            } else if stickyRatio > 0 && res.scrollIdx == 0, let detectedSticky {
                let updatedCandidates = res.layout.candidates.map { cand in
                    let aligned = CrossScrollTableStitcher.columnsAlignMonotonically(
                        from: detectedSticky.colBins,
                        to: cand.colBins
                    )
                    return TableCandidate(
                        rawRows: cand.rawRows,
                        colBins: cand.colBins,
                        unitBBox: cand.unitBBox,
                        scrollIdx: cand.scrollIdx,
                        title: cand.title,
                        stickyHeaders: aligned ? (cand.stickyHeaders ?? detectedSticky.headers) : cand.stickyHeaders,
                        stickyTopOffset: cand.stickyTopOffset,
                        pageRef: cand.pageRef,
                        pid: cand.pid,
                        windowID: cand.windowID
                    )
                }
                effectiveLayout = PageLayoutExtractor.CandidateResult(
                    verbatimText: res.layout.verbatimText,
                    headings: res.layout.headings,
                    candidates: updatedCandidates,
                    tables: res.layout.tables,
                    anchors: res.layout.anchors
                )
            } else {
                effectiveLayout = res.layout
            }

            let chunkText = effectiveLayout.verbatimText
            // Post-OCR rubber-band bounce duplicate check against k-2 / earlier screens
            if res.scrollIdx >= 2, !chunkText.isEmpty,
               previousChunksText.dropLast().contains(chunkText) {
                if stoppedReason == "max_screens" {
                    stoppedReason = "bottom"
                }
                continue
            }
            if !chunkText.isEmpty {
                previousChunksText.append(chunkText)
            }

            stitchedText = SessionKnowledgeBase.deduplicateOverlap(existing: stitchedText, incoming: chunkText)
            for h in effectiveLayout.headings where !headings.contains(h) {
                headings.append(h)
            }
            allCandidates.append(contentsOf: effectiveLayout.candidates)
            anchors.append(contentsOf: effectiveLayout.anchors)
            let cleanChunkText = SessionKnowledgeBase.sanitizeText(chunkText)
            if !cleanChunkText.isEmpty {
                chunks.append(ScrollChunk(
                    scrollIdx: res.scrollIdx,
                    heading: effectiveLayout.headings.first ?? headings.last ?? "",
                    unitBBox: effectiveLayout.anchors.first?.unitBBox ?? CGRect(x: 0, y: 0, width: 1, height: 1),
                    text: cleanChunkText,
                    capturedAt: now
                ))
            }
        }

        // Stitch cross-scroll tables geometrically (0ms), pin `scroll#0` title/header inside `PageReader`
        // before chunked ingestion (keeping `SessionKnowledgeBase.boundChunksToCharBudget` untouched),
        // and re-run security sanitization across stitched page text.
        let stitchedTables = CrossScrollTableStitcher.stitch(
            allCandidates,
            pageRef: pageRefHint,
            tableIDStart: baseTableID
        )
        let packed = Self.packChunksPreservingScrollZeroHeader(
            chunks: chunks,
            stitchedText: stitchedText,
            titleHint: titleHint,
            headings: headings,
            maxChars: SessionKnowledgeBase.defaultMaxCharsPerPage
        )
        let sanitizedStitchedText = SessionKnowledgeBase.sanitizeText(
            packed.text,
            maxChars: SessionKnowledgeBase.defaultMaxCharsPerPage
        )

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
            verbatimText: sanitizedStitchedText,
            tables: stitchedTables,
            scrollChunks: packed.chunks,
            anchors: anchors,
            replaceExistingForActiveRead: !(stoppedReason == "interrupted" && completed.isEmpty),
            capturedAt: now
        )
        let isTruncated = packed.truncated
            || stoppedReason == "max_screens"
            || stoppedReason == "deadline"
            || stoppedReason == "interrupted"
        return ReadResult(
            page: page,
            tierUsed: .scrollOCR,
            screensCaptured: max(1, screensCaptured),
            stoppedReason: stoppedReason,
            usedFallback: true,
            truncated: isTruncated
        )
    }

    private static func detectStickyBandRatio(
        luma0: [UInt8],
        luma1: [UInt8],
        bounds: CGRect
    ) -> CGFloat {
        guard bounds.height >= 360 else { return 0 }
        let w = Picture.sampleWidth
        let h = Picture.sampleHeight
        guard luma0.count == w * h, luma1.count == w * h else { return 0 }
        let maxRows = Int((0.28 * Double(h)).rounded(.down))
        let xStart = min(4, w / 4)
        let xEnd = max(xStart + 1, w - 8)
        let sampleCols = xEnd - xStart
        var invariantRows = 0
        var minLuma: UInt8 = 255
        var maxLuma: UInt8 = 0

        for y in 0..<maxRows {
            let rowBase = y * w
            var sameCount = 0
            var rowMin: UInt8 = 255
            var rowMax: UInt8 = 0
            for x in xStart..<xEnd {
                let a = luma0[rowBase + x]
                let b = luma1[rowBase + x]
                if a < rowMin { rowMin = a }
                if a > rowMax { rowMax = a }
                if abs(Int(a) - Int(b)) <= 12 { sameCount += 1 }
            }
            if Double(sameCount) / Double(sampleCols) >= 0.96 {
                invariantRows += 1
                if rowMin < minLuma { minLuma = rowMin }
                if rowMax > maxLuma { maxLuma = rowMax }
            } else {
                break
            }
        }
        // Ignore pure uniform solid top padding with no text/chrome contrast.
        guard Int(maxLuma) - Int(minLuma) > 15 else { return 0 }
        let ratio = CGFloat(invariantRows) / CGFloat(h)
        guard ratio >= 0.03 else { return 0 }
        return min(0.28, ratio)
    }

    private static func extractStickyHeaders(
        from screens: [(lines: [VisualSearch.Line], bounds: CGRect)],
        stickyRatio: CGFloat
    ) -> (headers: [String], colBins: [(minX: CGFloat, maxX: CGFloat)])? {
        for screen in screens {
            let safeW = max(1.0, screen.bounds.width)
            let safeH = max(1.0, screen.bounds.height)
            let binTolerance = max(18.0, safeW * 0.035)
            let stickyLines = screen.lines.filter { line in
                line.confidence >= 0.3
                    && !line.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && ((line.rect.midY - screen.bounds.minY) / safeH) <= stickyRatio + 0.015
            }
            guard stickyLines.count >= 2 else { continue }
            let heights = stickyLines.map { max(1.0, $0.rect.height) }.sorted()
            let rowTol = max(3.0, heights[heights.count / 2] * 0.45)
            let sorted = stickyLines.sorted {
                if abs($0.rect.midY - $1.rect.midY) > rowTol { return $0.rect.midY < $1.rect.midY }
                return $0.rect.minX < $1.rect.minX
            }
            var rows: [[VisualSearch.Line]] = []
            var mids: [CGFloat] = []
            for item in sorted {
                if let last = mids.last, abs(item.rect.midY - last) <= rowTol {
                    rows[rows.count - 1].append(item)
                    let c = CGFloat(rows[rows.count - 1].count)
                    mids[mids.count - 1] = (last * (c - 1) + item.rect.midY) / c
                } else {
                    rows.append([item])
                    mids.append(item.rect.midY)
                }
            }
            for row in rows.reversed() {
                let items = row.sorted { $0.rect.minX < $1.rect.minX }
                var headers: [String] = []
                var colBins: [(minX: CGFloat, maxX: CGFloat)] = []
                var binAnchorX: [CGFloat] = []
                for item in items {
                    let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { continue }
                    let lo = max(0.0, min(1.0, (item.rect.minX - screen.bounds.minX) / safeW))
                    let hi = max(lo, min(1.0, (item.rect.maxX - screen.bounds.minX) / safeW))
                    if let lastAnchor = binAnchorX.last, abs(item.rect.minX - lastAnchor) <= binTolerance {
                        let lastIdx = headers.count - 1
                        headers[lastIdx] += " " + text
                        colBins[lastIdx] = (minX: min(colBins[lastIdx].minX, lo), maxX: max(colBins[lastIdx].maxX, hi))
                        binAnchorX[lastIdx] = (lastAnchor + item.rect.minX) * 0.5
                    } else {
                        headers.append(text)
                        colBins.append((minX: lo, maxX: hi))
                        binAnchorX.append(item.rect.minX)
                    }
                }
                if headers.count >= 2 {
                    return (headers: headers, colBins: colBins)
                }
            }
        }
        return nil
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

    private static func extractBoundedCellText(
        _ element: AXUIElement,
        allowShallowChild: Bool,
        deadline: DispatchTime,
        cellIPCBudget: inout Int
    ) -> (text: String, hitBudget: Bool) {
        func readBoundedString(_ el: AXUIElement, _ attr: String) -> (String?, Bool) {
            guard cellIPCBudget > 0, DispatchTime.now() < deadline else { return (nil, true) }
            cellIPCBudget -= 1
            return (stringAttribute(el, attr), false)
        }

        let (val, hit1) = readBoundedString(element, kAXValueAttribute as String)
        if hit1 { return ("", true) }
        if let v = val?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return (v, false) }

        let (title, hit2) = readBoundedString(element, kAXTitleAttribute as String)
        if hit2 { return ("", true) }
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { return (t, false) }

        let (desc, hit3) = readBoundedString(element, kAXDescriptionAttribute as String)
        if hit3 { return ("", true) }
        if let d = desc?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty { return (d, false) }

        guard allowShallowChild else { return ("", false) }
        guard cellIPCBudget > 0, DispatchTime.now() < deadline else { return ("", true) }
        cellIPCBudget -= 1
        let (children, _) = cappedChildren(element, limit: 8)
        var parts: [String] = []
        for child in children {
            let (role, hitRole) = readBoundedString(child, kAXRoleAttribute as String)
            if hitRole { return (parts.joined(separator: " "), true) }
            if role == "AXSecureTextField" { continue }
            let (childText, hitChild) = extractBoundedCellText(
                child,
                allowShallowChild: false,
                deadline: deadline,
                cellIPCBudget: &cellIPCBudget
            )
            if !childText.isEmpty { parts.append(childText) }
            if hitChild { return (parts.joined(separator: " "), true) }
        }
        return (parts.joined(separator: " "), false)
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
        bounds: CGRect,
        cellIPCBudget: inout Int
    ) -> (table: KBTable?, listLines: [String], incomplete: Bool) {
        var incomplete = false
        var headers: [String] = []

        if cellIPCBudget <= 0 || DispatchTime.now() >= deadline {
            return (nil, [], true)
        }

        cellIPCBudget -= 1
        var headerRaw: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, "AXColumnHeaderUIElements" as CFString, &headerRaw) == .success,
           let headerElems = headerRaw as? [AXUIElement] {
            for elem in headerElems.prefix(24) {
                if DispatchTime.now() >= deadline || cellIPCBudget <= 0 {
                    incomplete = true
                    break
                }
                let (hText, hitBudget) = extractBoundedCellText(
                    elem,
                    allowShallowChild: true,
                    deadline: deadline,
                    cellIPCBudget: &cellIPCBudget
                )
                headers.append(hText)
                if hitBudget {
                    incomplete = true
                    break
                }
            }
        }

        // Strict `kAXRowsAttribute` bounded slice `0..<128` + hard `<= 1,024` total cell IPC cap
        // (never falls through to unbounded `kAXChildrenAttribute`).
        guard cellIPCBudget > 0, DispatchTime.now() < deadline else {
            return (nil, [], true)
        }
        cellIPCBudget -= 1
        var rowsRaw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRowsAttribute as CFString, &rowsRaw) == .success,
              let rowElems = rowsRaw as? [AXUIElement] else {
            return (nil, [], role != "AXList")
        }
        if rowElems.count > Self.axMaxTableRows { incomplete = true }

        var matrix: [[String]] = []
        var listLines: [String] = []
        rowLoop: for rowElem in rowElems.prefix(Self.axMaxTableRows) {
            if DispatchTime.now() >= deadline || cellIPCBudget <= 0 {
                incomplete = true
                break
            }
            cellIPCBudget -= 1
            let (cells, trunc) = cappedChildren(rowElem, limit: 24)
            if trunc { incomplete = true }
            var cellTexts: [String] = []
            cellTexts.reserveCapacity(cells.count)
            for cell in cells {
                if DispatchTime.now() >= deadline || cellIPCBudget <= 0 {
                    incomplete = true
                    break rowLoop
                }
                cellIPCBudget -= 1
                let cellRole = stringAttribute(cell, kAXRoleAttribute as String) ?? ""
                if cellRole == "AXSecureTextField" {
                    cellTexts.append("")
                    continue
                }
                let (text, hitBudget) = extractBoundedCellText(
                    cell,
                    allowShallowChild: true,
                    deadline: deadline,
                    cellIPCBudget: &cellIPCBudget
                )
                cellTexts.append(text)
                if hitBudget {
                    incomplete = true
                    break rowLoop
                }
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
