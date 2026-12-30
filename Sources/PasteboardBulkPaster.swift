import AppKit
import Foundation

struct PasteboardEntry: Equatable, Sendable {
    let typeIdentifier: String
    let data: Data

    init(typeIdentifier: String, data: Data) {
        self.typeIdentifier = typeIdentifier
        self.data = data
    }

    init(type: NSPasteboard.PasteboardType, data: Data) {
        self.typeIdentifier = type.rawValue
        self.data = data
    }

    init(type: NSPasteboard.PasteboardType, string: String) {
        self.typeIdentifier = type.rawValue
        self.data = Data(string.utf8)
    }

    var pasteboardType: NSPasteboard.PasteboardType {
        NSPasteboard.PasteboardType(typeIdentifier)
    }
}

struct PasteboardSnapshot: Equatable, Sendable {
    static let maxTotalBytes = 4 * 1024 * 1024
    static let lightweightTextAndURLTypes: Set<String> = [
        NSPasteboard.PasteboardType.string.rawValue,
        NSPasteboard.PasteboardType.URL.rawValue,
        "public.utf8-plain-text",
        "public.plain-text",
        "public.url"
    ]

    let items: [[PasteboardEntry]]
    let totalBytes: Int
    let truncatedToTextAndURLOnly: Bool

    var isEmpty: Bool { items.isEmpty }
}

protocol PasteboardClient: Sendable {
    var changeCount: Int { get }
    func captureSnapshot(maxBytes: Int) -> PasteboardSnapshot
    @discardableResult
    func writeEntries(_ items: [[PasteboardEntry]]) -> Int
    func restoreSnapshot(_ snapshot: PasteboardSnapshot)
}

final class SystemPasteboardClient: PasteboardClient, @unchecked Sendable {
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    var changeCount: Int {
        pasteboard.changeCount
    }

    func captureSnapshot(maxBytes: Int = PasteboardSnapshot.maxTotalBytes) -> PasteboardSnapshot {
        guard let pbItems = pasteboard.pasteboardItems, !pbItems.isEmpty else {
            return PasteboardSnapshot(items: [], totalBytes: 0, truncatedToTextAndURLOnly: false)
        }

        // First collect lightweight .string / .URL UTIs so even when a 200MB image
        // sits on the clipboard, text and URL entries are preserved within budget.
        var lightItems = [[PasteboardEntry]]()
        var lightBytes = 0
        for item in pbItems {
            var itemEntries = [PasteboardEntry]()
            for pbType in item.types where PasteboardSnapshot.lightweightTextAndURLTypes.contains(pbType.rawValue) {
                guard let data = item.data(forType: pbType) else { continue }
                if lightBytes + data.count > maxBytes {
                    return PasteboardSnapshot(items: lightItems, totalBytes: lightBytes, truncatedToTextAndURLOnly: true)
                }
                lightBytes += data.count
                itemEntries.append(PasteboardEntry(type: pbType, data: data))
            }
            if !itemEntries.isEmpty {
                lightItems.append(itemEntries)
            }
        }

        // Attempt full-representation capture strictly bounded by `maxBytes` (`4 MB`).
        var fullItems = [[PasteboardEntry]]()
        var fullBytes = 0
        for item in pbItems {
            var itemEntries = [PasteboardEntry]()
            for pbType in item.types {
                guard let data = item.data(forType: pbType) else { continue }
                if fullBytes + data.count > maxBytes {
                    return PasteboardSnapshot(items: lightItems, totalBytes: lightBytes, truncatedToTextAndURLOnly: true)
                }
                fullBytes += data.count
                itemEntries.append(PasteboardEntry(type: pbType, data: data))
            }
            if !itemEntries.isEmpty {
                fullItems.append(itemEntries)
            }
        }
        return PasteboardSnapshot(items: fullItems, totalBytes: fullBytes, truncatedToTextAndURLOnly: false)
    }

    @discardableResult
    func writeEntries(_ items: [[PasteboardEntry]]) -> Int {
        pasteboard.clearContents()
        let pbItems: [NSPasteboardItem] = items.map { entries in
            let item = NSPasteboardItem()
            for entry in entries {
                item.setData(entry.data, forType: entry.pasteboardType)
            }
            return item
        }
        pasteboard.writeObjects(pbItems)
        return pasteboard.changeCount
    }

    func restoreSnapshot(_ snapshot: PasteboardSnapshot) {
        pasteboard.clearContents()
        guard !snapshot.items.isEmpty else { return }
        let pbItems: [NSPasteboardItem] = snapshot.items.map { entries in
            let item = NSPasteboardItem()
            for entry in entries {
                item.setData(entry.data, forType: entry.pasteboardType)
            }
            return item
        }
        pasteboard.writeObjects(pbItems)
    }
}

/// High-speed atomic pasteboard injector + changeCount-fenced async restore
/// for bulk multiline text and structured multi-representation tables.
final class PasteboardBulkPaster: @unchecked Sendable {
    static let shared = PasteboardBulkPaster()
    static let transientType = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let autoGeneratedType = NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType")
    static let defaultRestoreDelayMs = 120

    struct PasteResult: Equatable, Sendable {
        let injectedChangeCount: Int
        let byteCount: Int
        let snapshotPreserved: Bool
    }

    private let client: PasteboardClient
    private let restoreDelayMs: Int
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var pendingRestoreTask: Task<Void, Never>?
    private var activeUnrestoredChangeCount: Int?
    private var activeOriginalSnapshot: PasteboardSnapshot?

    init(client: PasteboardClient = SystemPasteboardClient(), restoreDelayMs: Int = PasteboardBulkPaster.defaultRestoreDelayMs) {
        self.client = client
        self.restoreDelayMs = max(0, restoreDelayMs)
    }

    // MARK: - Cell Sanitization & Serialization Helpers

    /// True iff `trimmed` is a strict plain negative numeric literal (e.g. `-12.5`, `-1,234.50`, `-15%`)
    /// with no formula operators (`+`, `*`, `/`, `|`, `=`, `@`), letters, quotes, or parens.
    private static func isStrictPlainNegativeNumeric(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("-") else { return false }
        var body = trimmed.dropFirst()
        guard !body.isEmpty else { return false }
        if body.last == "%" {
            body = body.dropLast()
            guard !body.isEmpty else { return false }
        }
        let dotParts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard dotParts.count == 1 || dotParts.count == 2 else { return false }
        let intPart = dotParts[0]
        let fracPart: Substring? = (dotParts.count == 2) ? dotParts[1] : nil
        if let fracPart {
            guard !fracPart.isEmpty, fracPart.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }
        }
        if intPart.isEmpty {
            return fracPart != nil
        }
        if intPart.contains(",") {
            let groups = intPart.split(separator: ",", omittingEmptySubsequences: false)
            guard let first = groups.first, (1...3).contains(first.count),
                  first.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                return false
            }
            for grp in groups.dropFirst() {
                guard grp.count == 3, grp.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                    return false
                }
            }
            return true
        }
        return intPart.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Replaces internal `\r\n`, `\n`, `\r`, `\t`, `\u{2028}`, `\u{2029}` with `" "`
    /// and neutralizes spreadsheet formula injection (`=`, `+`, `@`, or `-` unless the
    /// entire trimmed cell is a strict plain negative numeric literal like `-12.5`, `-1,234.50`, `-15%`).
    static func sanitizeTableCell(_ raw: String) -> String {
        var clean = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\u{2028}", with: " ")
            .replacingOccurrences(of: "\u{2029}", with: " ")

        let trimmedLeading = clean.drop(while: { $0 == " " })
        if let first = trimmedLeading.first {
            if first == "=" || first == "+" || first == "@" {
                clean = "'" + clean
            } else if first == "-" && !isStrictPlainNegativeNumeric(clean) {
                clean = "'" + clean
            }
        }
        return clean
    }

    static func escapeHTML(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.utf8.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }

    static func parseTSV(_ rawTSV: String) -> [[String]] {
        let normalized = rawTSV
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while lines.last == "" {
            lines.removeLast()
        }
        return lines.map { line in
            line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        }
    }

    static func serializeTSV(
        rows: [[String]],
        headers: [String]? = nil,
        includeHeaders: Bool = true
    ) -> String {
        var effectiveRows = [[String]]()
        if includeHeaders, let headers, !headers.isEmpty {
            effectiveRows.append(headers)
        }
        effectiveRows.append(contentsOf: rows)
        return effectiveRows
            .map { row in row.map(sanitizeTableCell).joined(separator: "\t") }
            .joined(separator: "\n")
    }

    static func serializeHTMLTable(
        rows: [[String]],
        headers: [String]? = nil,
        includeHeaders: Bool = true
    ) -> String {
        var html = "<table>"
        let bodyRows: ArraySlice<[String]>
        if let headers, !headers.isEmpty {
            if includeHeaders {
                html += "<thead><tr>"
                for cell in headers {
                    html += "<th>\(escapeHTML(sanitizeTableCell(cell)))</th>"
                }
                html += "</tr></thead>"
            }
            bodyRows = rows[...]
        } else if includeHeaders, rows.count > 1, let firstRow = rows.first {
            html += "<thead><tr>"
            for cell in firstRow {
                html += "<th>\(escapeHTML(sanitizeTableCell(cell)))</th>"
            }
            html += "</tr></thead>"
            bodyRows = rows.dropFirst()
        } else {
            bodyRows = rows[...]
        }
        html += "<tbody>"
        for row in bodyRows {
            html += "<tr>"
            for cell in row {
                html += "<td>\(escapeHTML(sanitizeTableCell(cell)))</td>"
            }
            html += "</tr>"
        }
        html += "</tbody></table>"
        return html
    }

    // MARK: - Paste Operations

    @discardableResult
    func pasteText(
        _ text: String,
        dispatchPaste: () async throws -> Void
    ) async throws -> PasteResult {
        let entries = [
            PasteboardEntry(type: .string, string: text),
            PasteboardEntry(type: Self.transientType, data: Data()),
            PasteboardEntry(type: Self.autoGeneratedType, data: Data())
        ]
        return try await performPaste(entries: entries, dispatchPaste: dispatchPaste)
    }

    @discardableResult
    func pasteTable(
        tsv: String,
        html: String,
        dispatchPaste: () async throws -> Void
    ) async throws -> PasteResult {
        let entries = [
            PasteboardEntry(type: .tabularText, string: tsv),
            PasteboardEntry(type: .string, string: tsv),
            PasteboardEntry(type: .html, string: html),
            PasteboardEntry(type: Self.transientType, data: Data()),
            PasteboardEntry(type: Self.autoGeneratedType, data: Data())
        ]
        return try await performPaste(entries: entries, dispatchPaste: dispatchPaste)
    }

    @discardableResult
    func pasteTable(
        rows: [[String]],
        headers: [String]? = nil,
        includeHeaders: Bool = true,
        dispatchPaste: () async throws -> Void
    ) async throws -> PasteResult {
        let tsv = Self.serializeTSV(rows: rows, headers: headers, includeHeaders: includeHeaders)
        let html = Self.serializeHTMLTable(rows: rows, headers: headers, includeHeaders: includeHeaders)
        return try await pasteTable(tsv: tsv, html: html, dispatchPaste: dispatchPaste)
    }

    func awaitPendingRestore() async {
        let task = lock.withLock { pendingRestoreTask }
        await task?.value
    }

    func cancelPendingRestore() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            generation &+= 1
            let t = pendingRestoreTask
            pendingRestoreTask = nil
            activeUnrestoredChangeCount = nil
            activeOriginalSnapshot = nil
            return t
        }
        task?.cancel()
    }

    static func restoreDelayMs(forPayloadBytes payloadByteCount: Int, baseDelayMs: Int = defaultRestoreDelayMs) -> Int {
        guard baseDelayMs > 0 else { return 0 }
        let bytes = max(0, payloadByteCount)
        if baseDelayMs >= defaultRestoreDelayMs {
            return max(baseDelayMs, min(250, max(defaultRestoreDelayMs, 120 + bytes / 512)))
        }
        return min(250, baseDelayMs + bytes / 512)
    }

    private func performPaste(
        entries: [PasteboardEntry],
        dispatchPaste: () async throws -> Void
    ) async throws -> PasteResult {
        let (gen, snapshot, injectedChangeCount) = lock.withLock { () -> (UInt64, PasteboardSnapshot, Int) in
            generation &+= 1
            let gen = generation
            let prevTask = pendingRestoreTask
            pendingRestoreTask = nil
            prevTask?.cancel()

            let snapshot: PasteboardSnapshot
            if let activeCC = activeUnrestoredChangeCount,
               client.changeCount == activeCC,
               let orig = activeOriginalSnapshot {
                snapshot = orig
            } else {
                snapshot = client.captureSnapshot(maxBytes: PasteboardSnapshot.maxTotalBytes)
            }

            let injectedCC = client.writeEntries([entries])
            activeUnrestoredChangeCount = injectedCC
            activeOriginalSnapshot = snapshot
            return (gen, snapshot, injectedCC)
        }
        let totalBytes = entries.reduce(0) { $0 + $1.data.count }

        do {
            try await dispatchPaste()
        } catch {
            lock.withLock {
                if generation == gen,
                   activeUnrestoredChangeCount == injectedChangeCount,
                   client.changeCount == injectedChangeCount {
                    client.restoreSnapshot(snapshot)
                }
                if generation == gen && activeUnrestoredChangeCount == injectedChangeCount {
                    activeUnrestoredChangeCount = nil
                    activeOriginalSnapshot = nil
                    pendingRestoreTask = nil
                }
            }
            throw error
        }

        let delayMs = Self.restoreDelayMs(forPayloadBytes: totalBytes, baseDelayMs: restoreDelayMs)
        let restoreClient = client
        let task = Task<Void, Never> { [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled else { return }
            self.lock.withLock {
                guard !Task.isCancelled,
                      self.generation == gen,
                      self.activeUnrestoredChangeCount == injectedChangeCount,
                      restoreClient.changeCount == injectedChangeCount else {
                    return
                }
                restoreClient.restoreSnapshot(snapshot)
                self.activeUnrestoredChangeCount = nil
                self.activeOriginalSnapshot = nil
                self.pendingRestoreTask = nil
            }
        }
        lock.withLock {
            if generation == gen && activeUnrestoredChangeCount == injectedChangeCount {
                pendingRestoreTask = task
            } else {
                task.cancel()
            }
        }

        return PasteResult(
            injectedChangeCount: injectedChangeCount,
            byteCount: totalBytes,
            snapshotPreserved: !snapshot.isEmpty
        )
    }
}
