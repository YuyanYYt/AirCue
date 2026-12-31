import Foundation
import CoreGraphics

/// Bounded visual display lifetime for screen annotations.
/// Infinite `keep` is strictly prohibited; any unknown or legacy stay value caps at `.awaiting` (60s).
enum AnnotationStayPolicy: String, Codable, CaseIterable, Equatable, Sendable {
    case short
    case long
    case awaiting

    static let maxVisualTTL: TimeInterval = 60.0

    var duration: TimeInterval {
        switch self {
        case .short: return 6.0
        case .long: return 20.0
        case .awaiting: return Self.maxVisualTTL
        }
    }

    static func parse(_ raw: String?) -> AnnotationStayPolicy {
        guard let clean = raw?.trimmed.lowercased(), !clean.isEmpty else {
            return .long
        }
        switch clean {
        case "short", "brief":
            return .short
        case "long", "normal", "default":
            return .long
        case "awaiting", "confirm", "confirming", "keep":
            return .awaiting
        default:
            return .long
        }
    }
}

/// Separated visual & dialog reference record for a screen annotation mark:
/// visual display state (`state`, `expiresAt`) vs dialog reference state (`markID`, `itemID`, geometry).
/// Zero raw label text is stored or emitted into model manifests (prevents secondary prompt injection).
struct HighlightedTargetSnapshot: Equatable, Sendable {
    enum VisualState: String, Codable, Equatable, Sendable {
        case visible
        case faded
        case interacted
    }

    let markID: String
    let itemID: UUID
    var shape: AnnotationShape
    var color: String
    var rect: CGRect
    var displayBounds: CGRect
    var pid: pid_t
    var windowID: CGWindowID
    var windowBounds: CGRect
    var topologySeq: UInt64
    var frameDigest: String
    var state: VisualState
    let createdAt: Date
    var expiresAt: Date
    var referenceExpiresAt: Date
    var updatedAt: Date

    init(
        markID: String,
        itemID: UUID,
        shape: AnnotationShape,
        color: String,
        rect: CGRect,
        displayBounds: CGRect,
        pid: pid_t = 0,
        windowID: CGWindowID = 0,
        windowBounds: CGRect = .zero,
        topologySeq: UInt64 = 0,
        frameDigest: String = "",
        state: VisualState = .visible,
        createdAt: Date = Date(),
        expiresAt: Date,
        referenceExpiresAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.markID = markID
        self.itemID = itemID
        self.shape = shape
        self.color = color
        self.rect = rect
        self.displayBounds = displayBounds
        self.pid = pid
        self.windowID = windowID
        self.windowBounds = windowBounds
        self.topologySeq = topologySeq
        self.frameDigest = frameDigest
        self.state = state
        self.createdAt = createdAt
        let cappedVisual = min(expiresAt, createdAt.addingTimeInterval(AnnotationStayPolicy.maxVisualTTL))
        self.expiresAt = cappedVisual
        let defaultRef = max(cappedVisual, createdAt.addingTimeInterval(AnnotationStore.defaultReferenceTTL))
        self.referenceExpiresAt = referenceExpiresAt.map { max(cappedVisual, $0) } ?? defaultRef
        self.updatedAt = updatedAt ?? createdAt
    }

    func normalizedRect(in bounds: CGRect? = nil) -> CGRect {
        let targetBounds = bounds ?? displayBounds
        guard targetBounds.width >= 1, targetBounds.height >= 1 else { return .zero }
        let nx1 = min(1.0, max(0.0, (rect.minX - targetBounds.minX) / targetBounds.width))
        let ny1 = min(1.0, max(0.0, (rect.minY - targetBounds.minY) / targetBounds.height))
        let nx2 = min(1.0, max(nx1, (rect.maxX - targetBounds.minX) / targetBounds.width))
        let ny2 = min(1.0, max(ny1, (rect.maxY - targetBounds.minY) / targetBounds.height))
        return CGRect(x: nx1, y: ny1, width: max(0, nx2 - nx1), height: max(0, ny2 - ny1))
    }
}

/// Manages screen annotation marks with visual display state and dialog reference state:
/// 1. Visual Display State: bounded TTL (`short = 6.0s`, `long = 20.0s`, `awaiting = 60.0s` cap — zero infinite `keep`).
/// 2. Dialog Reference State: monotonic stable `markID` (`"m1"`, `"m2"`, ...) mapped to `AnnotationItem.id` (`UUID`);
///    removing `"m1"` never renumbers `"m2"`. New user speech does NOT clear references.
@MainActor
final class AnnotationStore {

    nonisolated static let maxActiveMarks = 8
    nonisolated static let maxVisualTTL: TimeInterval = AnnotationStayPolicy.maxVisualTTL
    nonisolated static let defaultReferenceTTL: TimeInterval = 180.0

    private nonisolated static let canonicalColorAliases: [String: String] = [
        "red": "red", "红": "red", "红色": "red", "红圈": "red", "红框": "red",
        "blue": "blue", "蓝": "blue", "蓝色": "blue", "蓝圈": "blue", "蓝框": "blue",
        "green": "green", "绿": "green", "绿色": "green", "绿圈": "green", "绿框": "green",
        "yellow": "yellow", "黄": "yellow", "黄色": "yellow", "黄圈": "yellow", "黄框": "yellow",
        "orange": "orange", "amber": "orange", "橙": "orange", "橙色": "orange", "橘": "orange", "橘色": "orange",
        "purple": "purple", "violet": "purple", "紫": "purple", "紫色": "purple", "紫圈": "purple",
        "white": "white", "白": "white", "白色": "white",
        "black": "black", "黑": "black", "黑色": "black",
        "cyan": "cyan", "teal": "cyan", "青": "cyan", "青色": "cyan",
        "gray": "gray", "grey": "gray", "灰": "gray", "灰色": "gray"
    ]

    nonisolated static func parseExplicitColor(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lower = raw.trimmed.lowercased()
        guard !lower.isEmpty else { return nil }
        if let mapped = canonicalColorAliases[lower] {
            return mapped
        }
        if lower.hasPrefix("#") {
            let hex = lower.dropFirst()
            if hex.count == 3, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                var expanded = "#"
                expanded.reserveCapacity(7)
                for ch in hex {
                    expanded.append(ch)
                    expanded.append(ch)
                }
                return expanded
            }
            if (hex.count == 6 || hex.count == 8), hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                return lower
            }
        }
        let stripped = lower
            .replacingOccurrences(of: "的", with: "")
            .replacingOccurrences(of: "那个", with: "")
            .replacingOccurrences(of: "这个", with: "")
            .replacingOccurrences(of: "标记", with: "")
            .replacingOccurrences(of: "标注", with: "")
            .replacingOccurrences(of: "圆圈", with: "")
            .replacingOccurrences(of: "圈", with: "")
            .replacingOccurrences(of: "框", with: "")
            .trimmed
        return canonicalColorAliases[stripped]
    }

    nonisolated static func canonicalColor(_ raw: String?, shape: AnnotationShape = .circle) -> String {
        if let parsed = parseExplicitColor(raw) {
            return parsed
        }
        switch shape {
        case .circle: return "red"
        case .box, .arrow, .underline: return "blue"
        }
    }

    private(set) var snapshots: [HighlightedTargetSnapshot] = []
    private(set) var anchoredAppBundle: String = ""
    private(set) var userInteractedAfterMark: Bool = false
    private let referenceTTL: TimeInterval
    private var nextMarkSeq: Int = 1
    private var displayLabelsByItemID: [UUID: String] = [:]

    init(referenceTTL: TimeInterval = AnnotationStore.defaultReferenceTTL) {
        self.referenceTTL = max(Self.maxVisualTTL, referenceTTL)
    }

    var isEmpty: Bool { snapshots.isEmpty }

    var activeMarks: [HighlightedTargetSnapshot] { snapshots }

    /// Adds or updates a mark in the store.
    /// Automatically assigns monotonic stable `"m1"`, `"m2"`, ... IDs when `explicitMarkID` is nil.
    @discardableResult
    func add(
        itemID: UUID = UUID(),
        explicitMarkID: String? = nil,
        shape: AnnotationShape = .circle,
        color: String? = nil,
        rect: CGRect,
        displayBounds: CGRect,
        pid: pid_t = 0,
        windowID: CGWindowID = 0,
        windowBounds: CGRect = .zero,
        topologySeq: UInt64 = 0,
        frameDigest: String = "",
        stay: AnnotationStayPolicy = .long,
        displayLabel: String = "",
        appBundle: String = "",
        now: Date = Date()
    ) -> HighlightedTargetSnapshot {
        pruneExpired(now: now)

        let cleanBundle = appBundle.trimmed
        if !cleanBundle.isEmpty {
            if !anchoredAppBundle.isEmpty && anchoredAppBundle.caseInsensitiveCompare(cleanBundle) != .orderedSame {
                clearAll()
            }
            anchoredAppBundle = cleanBundle
        }

        let resolvedColor = Self.canonicalColor(color, shape: shape)
        let visualTTL = min(Self.maxVisualTTL, max(0.5, stay.duration))
        let visualExpiry = now.addingTimeInterval(visualTTL)
        let refExpiry = max(visualExpiry, now.addingTimeInterval(referenceTTL))

        let normalizedExplicitID = Self.normalizeMarkID(explicitMarkID)
        if let existingID = normalizedExplicitID,
           let idx = snapshots.firstIndex(where: { $0.markID == existingID }) {
            let existingItemID = snapshots[idx].itemID
            let updated = HighlightedTargetSnapshot(
                markID: existingID,
                itemID: existingItemID,
                shape: shape,
                color: resolvedColor,
                rect: rect,
                displayBounds: displayBounds,
                pid: pid,
                windowID: windowID,
                windowBounds: windowBounds,
                topologySeq: topologySeq,
                frameDigest: frameDigest,
                state: .visible,
                createdAt: now,
                expiresAt: visualExpiry,
                referenceExpiresAt: refExpiry,
                updatedAt: now
            )
            snapshots[idx] = updated
            if !displayLabel.isEmpty {
                displayLabelsByItemID[existingItemID] = SensitivePayloadFilter.redact(displayLabel).redacted
            }
            userInteractedAfterMark = false
            return updated
        }

        let assignedID: String
        if let explicit = normalizedExplicitID {
            assignedID = explicit
            if let num = Self.markSequenceNumber(explicit), num >= nextMarkSeq {
                nextMarkSeq = num + 1
            }
        } else {
            assignedID = "m\(nextMarkSeq)"
            nextMarkSeq += 1
        }

        let snapshot = HighlightedTargetSnapshot(
            markID: assignedID,
            itemID: itemID,
            shape: shape,
            color: resolvedColor,
            rect: rect,
            displayBounds: displayBounds,
            pid: pid,
            windowID: windowID,
            windowBounds: windowBounds,
            topologySeq: topologySeq,
            frameDigest: frameDigest,
            state: .visible,
            createdAt: now,
            expiresAt: visualExpiry,
            referenceExpiresAt: refExpiry,
            updatedAt: now
        )
        snapshots.append(snapshot)
        if !displayLabel.isEmpty {
            displayLabelsByItemID[itemID] = SensitivePayloadFilter.redact(displayLabel).redacted
        }
        while snapshots.count > Self.maxActiveMarks {
            let removed = snapshots.removeFirst()
            displayLabelsByItemID.removeValue(forKey: removed.itemID)
        }
        userInteractedAfterMark = false
        return snapshot
    }

    @discardableResult
    func add(
        item: AnnotationItem,
        explicitMarkID: String? = nil,
        color: String? = nil,
        displayBounds: CGRect,
        pid: pid_t = 0,
        windowID: CGWindowID = 0,
        windowBounds: CGRect = .zero,
        topologySeq: UInt64 = 0,
        frameDigest: String = "",
        stay: AnnotationStayPolicy? = nil,
        appBundle: String = "",
        now: Date = Date()
    ) -> HighlightedTargetSnapshot {
        add(
            itemID: item.id,
            explicitMarkID: explicitMarkID ?? item.markID,
            shape: item.shape,
            color: color ?? item.color,
            rect: item.rect,
            displayBounds: displayBounds,
            pid: pid > 0 ? pid : (item.ownerPID ?? 0),
            windowID: windowID != 0 ? windowID : (item.windowID ?? 0),
            windowBounds: windowBounds,
            topologySeq: topologySeq,
            frameDigest: frameDigest,
            stay: stay ?? AnnotationStayPolicy.parse(item.stay),
            displayLabel: item.label,
            appBundle: appBundle,
            now: now
        )
    }

    func snapshot(forMarkID markID: String) -> HighlightedTargetSnapshot? {
        let key = markID.trimmed.lowercased()
        return snapshots.first(where: { $0.markID == key })
    }

    func snapshot(forItemID itemID: UUID) -> HighlightedTargetSnapshot? {
        snapshots.first(where: { $0.itemID == itemID })
    }

    /// Resolves marks by `markID` (`"m1"`), color (`"红色"` / `"red"`),
    /// ordinal (`"第一个"`, `"第二个"`, `"上一个"`, `"最新"`), or `"all"` / `"marks"` / `"all_marks"`.
    func resolve(
        _ query: String,
        includeFaded: Bool = true,
        now: Date = Date()
    ) -> [HighlightedTargetSnapshot] {
        pruneExpired(now: now)
        let pool = includeFaded ? snapshots : snapshots.filter { $0.state == .visible }
        guard !pool.isEmpty else { return [] }

        let clean = query.trimmed.lowercased()
        guard !clean.isEmpty else { return [] }

        if ["all", "marks", "all_marks", "全部", "所有", "全部标注", "所有标注", "全部圈", "所有圈"].contains(clean) {
            return pool
        }

        if let normalizedID = Self.normalizeMarkID(clean),
           let direct = pool.first(where: { $0.markID == normalizedID }) {
            return [direct]
        }

        if let ord = Self.resolveOrdinal(clean, in: pool) {
            return [ord]
        }

        if let color = Self.extractColorQuery(clean) {
            return pool.filter { $0.color.caseInsensitiveCompare(color) == .orderedSame }
        }

        return []
    }

    func resolveSingle(
        _ query: String,
        includeFaded: Bool = true,
        now: Date = Date()
    ) -> HighlightedTargetSnapshot? {
        let matches = resolve(query, includeFaded: includeFaded, now: now)
        guard !matches.isEmpty else { return nil }
        return matches.max { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt < b.updatedAt }
            return (Self.markSequenceNumber(a.markID) ?? 0) < (Self.markSequenceNumber(b.markID) ?? 0)
        }
    }

    /// Fades visual overlay state to `.faded` WITHOUT clearing dialog references (`HighlightedTargetSnapshot`),
    /// preserving cross-turn references such as `"点你刚才圈的那个"` or `"去掉红色那个"`.
    func fadeVisualOnly(markID: String? = nil) {
        if let markID, !markID.trimmed.isEmpty {
            let targets = Set(resolve(markID, includeFaded: false).map(\.markID))
            for i in snapshots.indices where targets.contains(snapshots[i].markID) {
                if snapshots[i].state == .visible {
                    snapshots[i].state = .faded
                }
            }
            return
        }
        for i in snapshots.indices where snapshots[i].state == .visible {
            snapshots[i].state = .faded
        }
    }

    /// Records a user physical click/interaction at `point`: transitions hit marks to `.interacted`
    /// (fading them visually) while preserving dialog reference snapshots for follow-up coaching (`"然后呢"` / `"下一步"`).
    @discardableResult
    func markInteracted(at point: CGPoint, tolerance: CGFloat = 24, now: Date = Date()) -> [String] {
        pruneExpired(now: now)
        var interactedIDs: [String] = []
        for i in snapshots.indices {
            if snapshots[i].rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) {
                snapshots[i].state = .interacted
                snapshots[i].updatedAt = now
                interactedIDs.append(snapshots[i].markID)
            }
        }
        if !interactedIDs.isEmpty {
            userInteractedAfterMark = true
        }
        return interactedIDs
    }

    @discardableResult
    func markInteracted(markID: String, now: Date = Date()) -> Bool {
        guard let matched = resolveSingle(markID, includeFaded: true, now: now),
              let idx = snapshots.firstIndex(where: { $0.markID == matched.markID }) else {
            return false
        }
        snapshots[idx].state = .interacted
        snapshots[idx].updatedAt = now
        userInteractedAfterMark = true
        return true
    }

    /// Removes matching marks by `markID` (`"m1"`), color (`"红色"`/`"red"`),
    /// ordinal (`"第一个"`/`"上一个"`/`"最新"`), or `"all"`/`"marks"`/`"all_marks"`.
    /// NEVER renumbers surviving marks.
    @discardableResult
    func remove(markID query: String, now: Date = Date()) -> [String] {
        let matched = resolve(query, includeFaded: true, now: now)
        guard !matched.isEmpty else { return [] }
        let removedIDs = matched.map(\.markID)
        let removedSet = Set(removedIDs)
        for snap in matched {
            displayLabelsByItemID.removeValue(forKey: snap.itemID)
        }
        snapshots.removeAll { removedSet.contains($0.markID) }
        return removedIDs
    }

    /// Recolors matching marks by `markID`, color, ordinal, or `"all"`.
    @discardableResult
    func recolor(markID query: String, color: String, now: Date = Date()) -> [String] {
        guard let canonical = Self.parseExplicitColor(color) else { return [] }
        let matched = resolve(query, includeFaded: true, now: now)
        guard !matched.isEmpty else { return [] }
        let targetSet = Set(matched.map(\.markID))
        var updatedIDs: [String] = []
        for i in snapshots.indices where targetSet.contains(snapshots[i].markID) {
            snapshots[i].color = canonical
            snapshots[i].updatedAt = now
            updatedIDs.append(snapshots[i].markID)
        }
        return updatedIDs
    }

    /// Transitions visually expired marks to `.faded` and purges references past `referenceExpiresAt`.
    func pruneExpired(now: Date = Date()) {
        var expiredIDs = Set<String>()
        for i in snapshots.indices {
            if now >= snapshots[i].referenceExpiresAt {
                expiredIDs.insert(snapshots[i].markID)
                displayLabelsByItemID.removeValue(forKey: snapshots[i].itemID)
            } else if snapshots[i].state == .visible && now >= snapshots[i].expiresAt {
                snapshots[i].state = .faded
            }
        }
        if !expiredIDs.isEmpty {
            snapshots.removeAll { expiredIDs.contains($0.markID) }
        }
    }

    func visibleItems(on displayBounds: CGRect? = nil, now: Date = Date()) -> [AnnotationItem] {
        pruneExpired(now: now)
        return snapshots.compactMap { snap in
            guard snap.state == .visible else { return nil }
            if let displayBounds, !displayBounds.intersects(snap.rect) {
                return nil
            }
            let label = displayLabelsByItemID[snap.itemID] ?? ""
            return AnnotationItem(
                id: snap.itemID,
                rect: snap.rect,
                shape: snap.shape,
                label: label,
                createdAt: snap.createdAt,
                color: snap.color,
                markID: snap.markID,
                windowID: snap.windowID != 0 ? snap.windowID : nil,
                ownerPID: snap.pid > 0 ? snap.pid : nil
            )
        }
    }

    func clearAll(resetSequence: Bool = false) {
        snapshots.removeAll()
        displayLabelsByItemID.removeAll()
        userInteractedAfterMark = false
        if resetSequence {
            nextMarkSeq = 1
        }
    }

    /// Clears references on switching to a different foreground application.
    func onAppSwitch(to bundleID: String, pid: pid_t? = nil) {
        let clean = bundleID.trimmed
        if !anchoredAppBundle.isEmpty && !clean.isEmpty &&
           anchoredAppBundle.caseInsensitiveCompare(clean) != .orderedSame {
            clearAll()
            anchoredAppBundle = clean
            return
        }
        if let pid, pid > 0, snapshots.contains(where: { $0.pid > 0 && $0.pid != pid }) {
            clearAll()
        }
        if !clean.isEmpty {
            anchoredAppBundle = clean
        }
    }

    /// Clears references on explicit new topic pivot.
    func onTopicReset() {
        clearAll()
        anchoredAppBundle = ""
    }

    /// Emits zero-text geometric + color manifest:
    /// `【当前屏幕标注(自截屏不可见)】m1(circle·red·latest·右上·[710,40,860,92]) m2(circle·blue·earlier·左下·[80,620,210,668])`
    /// ZERO raw label text is ever emitted; filters off-display items.
    func manifestLine(
        displayBounds: CGRect,
        includeFaded: Bool = true,
        now: Date = Date()
    ) -> String? {
        pruneExpired(now: now)
        let pool = includeFaded ? snapshots : snapshots.filter { $0.state == .visible }
        return AnnotationManifestFormatter.observationLine(from: pool, displayBounds: displayBounds)
    }

    // MARK: - Private Helpers

    private nonisolated static func normalizeMarkID(_ raw: String?) -> String? {
        guard let clean = raw?.trimmed.lowercased(), clean.hasPrefix("m"), clean.count >= 2 else {
            return nil
        }
        let suffix = clean.dropFirst()
        guard let num = Int(suffix), num >= 1 else { return nil }
        return "m\(num)"
    }

    private nonisolated static func markSequenceNumber(_ markID: String) -> Int? {
        guard markID.hasPrefix("m") else { return nil }
        return Int(markID.dropFirst())
    }

    private nonisolated static func extractColorQuery(_ clean: String) -> String? {
        if let exact = parseExplicitColor(clean) {
            return exact
        }
        let sortedKeys = canonicalColorAliases.keys.sorted { $0.count > $1.count }
        for key in sortedKeys where key.count >= 2 && clean.contains(key) {
            return canonicalColorAliases[key]
        }
        return nil
    }

    private static func resolveOrdinal(
        _ clean: String,
        in pool: [HighlightedTargetSnapshot]
    ) -> HighlightedTargetSnapshot? {
        guard !pool.isEmpty else { return nil }
        let recencySorted = pool.sorted { a, b in
            if a.updatedAt != b.updatedAt { return a.updatedAt > b.updatedAt }
            return (Self.markSequenceNumber(a.markID) ?? 0) > (Self.markSequenceNumber(b.markID) ?? 0)
        }
        if ["最新", "最新的", "最新那个", "最后一个", "最后", "刚才", "刚才那个", "刚才的", "当前", "latest", "last"].contains(clean) {
            return recencySorted.first
        }
        if ["上一个", "上个", "前一个", "上一次", "earlier", "previous", "prev"].contains(clean) {
            return recencySorted.count >= 2 ? recencySorted[1] : recencySorted.first
        }
        let creationSorted = pool.sorted { a, b in
            if a.createdAt != b.createdAt { return a.createdAt < b.createdAt }
            return (Self.markSequenceNumber(a.markID) ?? 0) < (Self.markSequenceNumber(b.markID) ?? 0)
        }
        let ordinalMap: [(tokens: [String], index: Int)] = [
            (["第一个", "第1个", "第一", "first", "1st"], 0),
            (["第二个", "第2个", "第二", "second", "2nd"], 1),
            (["第三个", "第3个", "第三", "third", "3rd"], 2),
            (["第四个", "第4个", "第四", "fourth", "4th"], 3),
            (["第五个", "第5个", "第五", "fifth", "5th"], 4),
            (["第六个", "第6个", "第六", "sixth", "6th"], 5),
            (["第七个", "第7个", "第七", "seventh", "7th"], 6),
            (["第八个", "第8个", "第八", "eighth", "8th"], 7)
        ]
        for entry in ordinalMap {
            if entry.tokens.contains(clean) {
                return entry.index < creationSorted.count ? creationSorted[entry.index] : nil
            }
        }
        return nil
    }
}
