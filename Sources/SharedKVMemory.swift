import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Strict Append-Only Multi-Turn Shared KV-Cache Memory

/// Faithfully adapts MiniSkydive's `SharedKVCacheMemory` to AirCue's multi-protocol
/// HTTP vision stack (`/chat/completions` & `/responses`):
/// 1. Immutable Message 0 (`system` / `instructions`) locked for the active signature -> 100% prefix stability.
/// 2. Strict append-only `user -> assistant -> user -> assistant` turns across Fast (`thinking: .off`)
///    and Same-Model Low-Thinking Reflection (`thinking: .low`), maximizing server KV-cache prefix hits.
/// 3. Block hysteresis compaction (only when inline images > `maxInlineFrames` or token estimate > 85%),
///    preserving a compact archived summary instead of sliding-window mutating every turn.
/// 4. Ephemeral probe (`messagesWithEphemeralUser`) so `ambient_ignored` / silent checks never mutate
///    rolling turns or invalidate the KV prefix unless a real action commits.
/// 5. Lossless interrupt commit so mid-task barge-in preserves exact executed history and strict alternation.
final class SharedVisionKVSession: @unchecked Sendable {
    struct Signature: Equatable, Sendable {
        let endpoint: String
        let model: String
        let apiProtocol: APIProtocol
        let guideMode: Bool
        let useToolCalls: Bool
        let speakWhileExecuting: Bool
        let withElements: Bool
        let siteEvidence: Bool
        let coordinateSpace: ProviderCapabilities.CoordinateSpace
        let authMode: ProviderAuthMode

        init(
            endpoint: String,
            model: String,
            apiProtocol: APIProtocol,
            guideMode: Bool,
            useToolCalls: Bool,
            speakWhileExecuting: Bool,
            withElements: Bool,
            siteEvidence: Bool = false,
            coordinateSpace: ProviderCapabilities.CoordinateSpace = .norm1000,
            authMode: ProviderAuthMode = .apiKey
        ) {
            self.endpoint = endpoint
            self.model = model
            self.apiProtocol = apiProtocol
            self.guideMode = guideMode
            self.useToolCalls = useToolCalls
            self.speakWhileExecuting = speakWhileExecuting
            self.withElements = withElements
            self.siteEvidence = siteEvidence
            self.coordinateSpace = coordinateSpace
            self.authMode = authMode
        }
    }

    struct Turn: Sendable {
        enum Role: String, Sendable { case user, assistant }
        let role: Role
        var text: String
        var imageDataURL: String?
        var previousImageDataURL: String?
        var extraImageDataURLs: [String] = []
        var extraImageLabels: [String] = []
        let stepTag: String
        let timestamp: Date
    }

    static let maxInlineFrames = 8
    static let keepRecentFramesAfterPrune = 4
    static let maxTurnsBeforeCompaction = 36
    static let keepTailTurnsAfterCompaction = 18
    static let maxArchivedSnippets = 60
    static let maxSnippetChars = 180

    private let lock = NSLock()
    private var signature: Signature?
    private var systemPrompt: String = ""
    private var turns: [Turn] = []
    private var archivedSnippets: [String] = []
    private var generation: UInt64 = 0
    private(set) var prefixEpoch: Int = 0
    private var syncedMemoryEpochStorage: UInt64 = 0
    private var compactionAnchorProviderStorage: (() -> String)?

    var currentGeneration: UInt64 { lock.withLock { generation } }
    var lastSyncedMemoryEpoch: UInt64 { lock.withLock { syncedMemoryEpochStorage } }
    var compactionAnchorProvider: (() -> String)? {
        get { lock.withLock { compactionAnchorProviderStorage } }
        set { lock.withLock { compactionAnchorProviderStorage = newValue } }
    }
    var turnCount: Int { lock.withLock { turns.count } }
    var archivedSnippetCount: Int { lock.withLock { archivedSnippets.count } }
    var archivedSnippetEntries: [String] { lock.withLock { archivedSnippets } }
    var attachedImageCount: Int {
        lock.withLock {
            turns.reduce(0) {
                $0 + ($1.imageDataURL != nil ? 1 : 0) + ($1.previousImageDataURL != nil ? 1 : 0) + $1.extraImageDataURLs.count
            }
        }
    }

    func markSyncedMemoryEpoch(_ epoch: UInt64) {
        lock.withLock {
            if epoch > syncedMemoryEpochStorage {
                syncedMemoryEpochStorage = epoch
            }
        }
    }

    func reset() {
        lock.withLock {
            signature = nil
            systemPrompt = ""
            turns.removeAll()
            archivedSnippets.removeAll()
            syncedMemoryEpochStorage = 0
            generation &+= 1
            prefixEpoch += 1
        }
    }

    /// Strips ephemeral per-frame screen-OCR / homophone observation hints before committing
    /// a user turn into the rolling KV prefix so stale screen text never accumulates.
    nonisolated static func stripEphemeralObservations(from text: String) -> String {
        guard text.contains("[OBSERVATION_ONLY") ||
              text.contains("[/OBSERVATION_ONLY]") ||
              text.contains("【当前画面同音候选") ||
              text.contains("【当前屏幕可见词条") else {
            return text
        }
        var result = text
        while let start = result.range(of: "[OBSERVATION_ONLY") {
            let removeEnd: String.Index
            if let close = result.range(of: "[/OBSERVATION_ONLY]", range: start.upperBound..<result.endIndex) {
                removeEnd = close.upperBound
            } else {
                removeEnd = result.endIndex
            }
            var removeStart = start.lowerBound
            if removeStart > result.startIndex {
                let before = result.index(before: removeStart)
                if result[before] == "\n" {
                    removeStart = before
                }
            }
            result.removeSubrange(removeStart..<removeEnd)
        }
        let lines = result.split(separator: "\n", omittingEmptySubsequences: false)
        var kept: [Substring] = []
        kept.reserveCapacity(lines.count)
        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            if trimmedLine.hasPrefix("[OBSERVATION_ONLY") ||
               trimmedLine.hasPrefix("[/OBSERVATION_ONLY]") ||
               trimmedLine.hasPrefix("【当前画面同音候选") ||
               trimmedLine.hasPrefix("【当前屏幕可见词条") {
                continue
            }
            kept.append(line)
        }
        var cleaned = kept.joined(separator: "\n")
        while cleaned.contains("\n\n\n") {
            cleaned = cleaned.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return cleaned.trimmed
    }

    static func stripThinkingBlocks(_ raw: String) -> String {
        var text = raw
        while let start = text.range(of: "<think>", options: .caseInsensitive) {
            if let end = text.range(of: "</think>", options: .caseInsensitive, range: start.upperBound..<text.endIndex) {
                text.removeSubrange(start.lowerBound..<end.upperBound)
            } else {
                text.removeSubrange(start.lowerBound..<text.endIndex)
                break
            }
        }
        return text.trimmed
    }

    /// Ensures the session's immutable Message 0 matches the active provider/protocol signature.
    /// If the model, endpoint, or protocol changed (e.g., escalation to another model), starts a clean prefix.
    func ensureSystemPrompt(_ prompt: String, signature sig: Signature) -> String {
        lock.withLock {
            if self.signature == sig && !self.systemPrompt.isEmpty {
                return self.systemPrompt
            }
            let wasInitialized = (self.signature != nil)
            self.signature = sig
            self.systemPrompt = prompt
            self.turns.removeAll()
            self.archivedSnippets.removeAll()
            if wasInitialized {
                self.syncedMemoryEpochStorage = 0
                self.generation &+= 1
            }
            self.prefixEpoch += 1
            return self.systemPrompt
        }
    }

    /// Builds OpenAI `/chat/completions` messages with a trailing user turn WITHOUT mutating committed turns.
    /// Call `commitTurn(...)` after the model responds with a real action/answer (skipping commit on `ambient_ignored`
    /// keeps the committed KV-cache prefix 100% untouched!).
    func buildChatMessages(
        systemPrompt sys: String,
        signature sig: Signature,
        userText: String,
        image: Data?,
        previousImage: Data?,
        extraImages: [Data] = [],
        extraImageLabels: [String] = []
    ) -> [[String: Any]] {
        let lockedSys = ensureSystemPrompt(sys, signature: sig)
        let snapshot = lock.withLock { turns }
        var messages: [[String: Any]] = [["role": "system", "content": lockedSys]]
        for t in snapshot {
            messages.append(Self.formatChatTurn(t))
        }
        if snapshot.last?.role == .user {
            messages.append(["role": "assistant", "content": "(interrupted before reply)"])
        }
        let probe = Turn(
            role: .user,
            text: userText,
            imageDataURL: image.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            previousImageDataURL: previousImage.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            extraImageDataURLs: extraImages.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            extraImageLabels: extraImageLabels,
            stepTag: "probe",
            timestamp: Date()
        )
        messages.append(Self.formatChatTurn(probe))
        return messages
    }

    /// Builds ephemeral reflection `/chat/completions` messages sharing Message 0 and committed turns,
    /// optionally injecting recalled historical frames without mutating committed turns.
    func buildEphemeralReflectionChatMessages(
        systemPrompt sys: String,
        signature sig: Signature,
        reflectionPrompt: String,
        latestFrame: Data?,
        extraImages: [Data] = [],
        extraImageLabels: [String] = []
    ) -> [[String: Any]] {
        buildChatMessages(
            systemPrompt: sys,
            signature: sig,
            userText: reflectionPrompt,
            image: latestFrame,
            previousImage: nil,
            extraImages: extraImages,
            extraImageLabels: extraImageLabels
        )
    }

    /// Builds OpenAI `/responses` input array with a trailing user turn WITHOUT mutating committed turns.
    func buildResponsesInput(
        systemPrompt sys: String,
        signature sig: Signature,
        userText: String,
        image: Data?,
        previousImage: Data?,
        extraImages: [Data] = [],
        extraImageLabels: [String] = []
    ) -> (instructions: String, input: [[String: Any]]) {
        let lockedSys = ensureSystemPrompt(sys, signature: sig)
        let snapshot = lock.withLock { turns }
        var input: [[String: Any]] = []
        for t in snapshot {
            input.append(Self.formatResponsesTurn(t))
        }
        if snapshot.last?.role == .user {
            input.append(["role": "assistant", "content": "(interrupted before reply)"])
        }
        let probe = Turn(
            role: .user,
            text: userText,
            imageDataURL: image.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            previousImageDataURL: previousImage.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            extraImageDataURLs: extraImages.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
            extraImageLabels: extraImageLabels,
            stepTag: "probe",
            timestamp: Date()
        )
        input.append(Self.formatResponsesTurn(probe))
        return (lockedSys, input)
    }

    /// Builds ephemeral reflection `/responses` input sharing instructions and committed turns,
    /// optionally injecting recalled historical frames without mutating committed turns.
    func buildEphemeralReflectionResponsesInput(
        systemPrompt sys: String,
        signature sig: Signature,
        reflectionPrompt: String,
        latestFrame: Data?,
        extraImages: [Data] = [],
        extraImageLabels: [String] = []
    ) -> (instructions: String, input: [[String: Any]]) {
        buildResponsesInput(
            systemPrompt: sys,
            signature: sig,
            userText: reflectionPrompt,
            image: latestFrame,
            previousImage: nil,
            extraImages: extraImages,
            extraImageLabels: extraImageLabels
        )
    }

    /// Commits a completed `(user, assistant)` exchange onto the append-only tail, applying block
    /// hysteresis compaction only when turn thresholds are exceeded.
    /// Defaults to Option A (`commitImages == false`): committed past turns stay pure immutable text
    /// deltas so server-side KV-cache prefixes stay 100% intact across 18 turns while live images are
    /// sent strictly on the ephemeral tail probe.
    /// Atomically drops stale commits when `expectedGeneration != nil && expectedGeneration != generation`.
    @discardableResult
    func commitTurn(
        userText: String,
        image: Data?,
        previousImage: Data?,
        assistantReply: String,
        stepTag: String = "",
        expectedGeneration: UInt64? = nil,
        commitImages: Bool = false,
        syncedMemoryEpoch: UInt64? = nil
    ) -> Bool {
        lock.withLock {
            if let expectedGeneration, expectedGeneration != generation {
                return false
            }
            if turns.last?.role == .user {
                turns.append(Turn(role: .assistant, text: "(interrupted before reply)", imageDataURL: nil, previousImageDataURL: nil, stepTag: "interrupted", timestamp: Date()))
            }
            let now = Date()
            let cleanUserText = Self.stripEphemeralObservations(from: userText)
            let cleanReply = Self.stripThinkingBlocks(assistantReply)
            let committedImageURL = commitImages
                ? image.map { "data:image/jpeg;base64," + $0.base64EncodedString() }
                : nil
            turns.append(Turn(
                role: .user,
                text: cleanUserText,
                imageDataURL: committedImageURL,
                previousImageDataURL: nil,
                stepTag: stepTag,
                timestamp: now
            ))
            turns.append(Turn(
                role: .assistant,
                text: cleanReply.isEmpty ? "(no reply)" : cleanReply,
                imageDataURL: nil,
                previousImageDataURL: nil,
                stepTag: stepTag,
                timestamp: now
            ))
            if let syncedMemoryEpoch, syncedMemoryEpoch > syncedMemoryEpochStorage {
                syncedMemoryEpochStorage = syncedMemoryEpoch
            }
            compactIfNeededLocked()
            return true
        }
    }

    /// Lossless interrupt commit: records already-dispatched actions cleanly so the next turn knows
    /// exact state and preserves strict user/assistant alternation.
    @discardableResult
    func recordLosslessInterrupt(note: String, expectedGeneration: UInt64? = nil) -> Bool {
        let clean = note.trimmed
        guard !clean.isEmpty else { return false }
        return lock.withLock {
            if let expectedGeneration, expectedGeneration != generation {
                return false
            }
            let now = Date()
            if turns.last?.role == .user {
                turns.append(Turn(role: .assistant, text: "# interrupted: \(clean)", imageDataURL: nil, previousImageDataURL: nil, stepTag: "interrupted", timestamp: now))
            } else {
                turns.append(Turn(role: .user, text: "[实时打断] \(clean)", imageDataURL: nil, previousImageDataURL: nil, stepTag: "interrupted", timestamp: now))
                turns.append(Turn(role: .assistant, text: "已收到打断，停止未派发动作，不重复已生效操作。", imageDataURL: nil, previousImageDataURL: nil, stepTag: "interrupted_ack", timestamp: now))
            }
            return true
        }
    }

    /// Strips older inline JPEG data URLs after task completion while keeping compact text history.
    @discardableResult
    func pruneOldImages(keepRecentFrames: Int = keepRecentFramesAfterPrune) -> Int {
        lock.withLock {
            pruneOldImagesLocked(keepRecentFrames: keepRecentFrames)
        }
    }

    private func pruneOldImagesLocked(keepRecentFrames: Int) -> Int {
        var kept = 0
        var pruned = 0
        for idx in turns.indices.reversed() {
            let hasImg = turns[idx].imageDataURL != nil
            let hasPrev = turns[idx].previousImageDataURL != nil
            let hasExtra = !turns[idx].extraImageDataURLs.isEmpty
            guard hasImg || hasPrev || hasExtra else { continue }
            if hasExtra {
                pruned += turns[idx].extraImageDataURLs.count
                turns[idx].extraImageDataURLs.removeAll()
                turns[idx].extraImageLabels.removeAll()
            }
            if hasPrev {
                turns[idx].previousImageDataURL = nil
                pruned += 1
            }
            if hasImg {
                if kept < keepRecentFrames {
                    kept += 1
                } else {
                    turns[idx].imageDataURL = nil
                    if !turns[idx].text.contains("[历史帧已归档]") {
                        turns[idx].text += "\n[历史帧已归档]"
                    }
                    pruned += 1
                }
            }
        }
        if pruned > 0 { prefixEpoch += 1 }
        return pruned
    }

    private func compactIfNeededLocked() {
        let totalImages = turns.reduce(0) {
            $0 + ($1.imageDataURL != nil ? 1 : 0) + ($1.previousImageDataURL != nil ? 1 : 0) + $1.extraImageDataURLs.count
        }
        if totalImages > Self.maxInlineFrames {
            _ = pruneOldImagesLocked(keepRecentFrames: Self.keepRecentFramesAfterPrune)
        }
        guard turns.count > Self.maxTurnsBeforeCompaction else { return }

        let hasExistingSummary = turns.count >= 2 &&
            turns[0].stepTag == "compaction_summary_user" &&
            turns[1].stepTag == "compaction_summary_assistant"
        let effectiveCount = turns.count - (hasExistingSummary ? 2 : 0)
        let actualDrop = ((effectiveCount - Self.keepTailTurnsAfterCompaction) / 2) * 2
        guard actualDrop >= 2, actualDrop < effectiveCount else { return }

        if hasExistingSummary {
            turns.removeFirst(2)
        }
        let evicted = Array(turns.prefix(actualDrop))
        turns.removeFirst(actualDrop)
        for t in evicted {
            let rolePrefix = "(\(t.role.rawValue)): "
            let compactLine = Self.stripThinkingBlocks(t.text).replacingOccurrences(of: "\n", with: " ").trimmed
            let maxBody = max(16, Self.maxSnippetChars - rolePrefix.count)
            let clipped = compactLine.count > maxBody ? String(compactLine.prefix(maxBody - 3)) + "..." : compactLine
            archivedSnippets.append(rolePrefix + clipped)
        }
        if archivedSnippets.count > Self.maxArchivedSnippets {
            archivedSnippets = Array(archivedSnippets.suffix(Self.maxArchivedSnippets))
        }
        let anchor = (compactionAnchorProviderStorage?() ?? "").trimmed
        let header = anchor.isEmpty
            ? "[较早步骤压缩摘要]\n"
            : "[核心任务锚点]\n\(anchor)\n[较早步骤压缩摘要]\n"
        let summaryText = header + archivedSnippets.joined(separator: "\n")
        let now = Date()
        turns.insert(contentsOf: [
            Turn(role: .user, text: summaryText, imageDataURL: nil, previousImageDataURL: nil, stepTag: "compaction_summary_user", timestamp: now),
            Turn(role: .assistant, text: "已了解较早步骤摘要，继续基于最新画面推进。", imageDataURL: nil, previousImageDataURL: nil, stepTag: "compaction_summary_assistant", timestamp: now)
        ], at: 0)
        prefixEpoch += 1
    }

    private static func formatChatTurn(_ turn: Turn) -> [String: Any] {
        if turn.role == .assistant {
            return ["role": "assistant", "content": turn.text]
        }
        guard turn.imageDataURL != nil || turn.previousImageDataURL != nil || !turn.extraImageDataURLs.isEmpty else {
            return ["role": "user", "content": turn.text]
        }
        var parts: [[String: Any]] = [["type": "text", "text": turn.text]]
        for (idx, extraURL) in turn.extraImageDataURLs.enumerated() {
            let customLabel = idx < turn.extraImageLabels.count ? turn.extraImageLabels[idx].trimmed : ""
            let label = customLabel.isEmpty ? "【回顾历史参考帧 #\(idx + 1)】" : customLabel
            parts.append(["type": "text", "text": label])
            parts.append(["type": "image_url", "image_url": ["url": extraURL]])
        }
        if let prev = turn.previousImageDataURL {
            parts.append(["type": "text", "text": "【上一帧画面（动作前对比）】"])
            parts.append(["type": "image_url", "image_url": ["url": prev]])
            if turn.imageDataURL != nil {
                parts.append(["type": "text", "text": "【当前最新画面（请以此帧坐标为准）】"])
            }
        } else if !turn.extraImageDataURLs.isEmpty && turn.imageDataURL != nil {
            parts.append(["type": "text", "text": "【当前最新画面（请以此帧坐标为准）】"])
        }
        if let img = turn.imageDataURL {
            parts.append(["type": "image_url", "image_url": ["url": img]])
        }
        return ["role": "user", "content": parts]
    }

    private static func formatResponsesTurn(_ turn: Turn) -> [String: Any] {
        if turn.role == .assistant {
            return ["role": "assistant", "content": turn.text]
        }
        guard turn.imageDataURL != nil || turn.previousImageDataURL != nil || !turn.extraImageDataURLs.isEmpty else {
            return ["role": "user", "content": [["type": "input_text", "text": turn.text]]]
        }
        var parts: [[String: Any]] = [["type": "input_text", "text": turn.text]]
        for (idx, extraURL) in turn.extraImageDataURLs.enumerated() {
            let customLabel = idx < turn.extraImageLabels.count ? turn.extraImageLabels[idx].trimmed : ""
            let label = customLabel.isEmpty ? "【回顾历史参考帧 #\(idx + 1)】" : customLabel
            parts.append(["type": "input_text", "text": label])
            parts.append(["type": "input_image", "image_url": extraURL])
        }
        if let prev = turn.previousImageDataURL {
            parts.append(["type": "input_text", "text": "【上一帧画面（动作前对比）】"])
            parts.append(["type": "input_image", "image_url": prev])
            if turn.imageDataURL != nil {
                parts.append(["type": "input_text", "text": "【当前最新画面（请以此帧坐标为准）】"])
            }
        } else if !turn.extraImageDataURLs.isEmpty && turn.imageDataURL != nil {
            parts.append(["type": "input_text", "text": "【当前最新画面（请以此帧坐标为准）】"])
        }
        if let img = turn.imageDataURL {
            parts.append(["type": "input_image", "image_url": img])
        }
        return ["role": "user", "content": parts]
    }
}

// MARK: - Offscreen Red Crosshair Pointer Marker (Zero-Token Visual Self-Correction)

/// Faithfully adapts MiniSkydive's `_annotate_pointer_marker` using CoreGraphics.
/// Draws a crisp 14px red crosshair with white outer halo onto an OFFSCREEN JPEG copy sent
/// only to the vision model after a pointer action had no observed effect (`!changed`),
/// without ever mutating `Observation.picture.image` or touching the user's display.
enum PointerMarkerAnnotation {
    /// Renders an offscreen JPEG with a red crosshair at `point` (Quartz top-left screen coordinates in `bounds`).
    static func annotate(image: CGImage, point: CGPoint, in bounds: CGRect, quality: Double = 0.72) -> Data? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let w = image.width
        let h = image.height
        guard w > 0, h > 0 else { return nil }

        let normX = max(0.0, min(1.0, (point.x - bounds.minX) / bounds.width))
        let normY = max(0.0, min(1.0, (point.y - bounds.minY) / bounds.height))
        let cx = CGFloat(normX) * CGFloat(w)
        // CoreGraphics bitmap context has bottom-left origin; Quartz display bounds have top-left origin.
        let cy = CGFloat(h) - CGFloat(normY) * CGFloat(h)

        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        let radius: CGFloat = 14
        let arm: CGFloat = 21

        // High-contrast white outer halo
        ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95)
        ctx.setLineWidth(2.0)
        ctx.strokeEllipse(in: CGRect(x: cx - (radius + 1.5), y: cy - (radius + 1.5), width: (radius + 1.5) * 2, height: (radius + 1.5) * 2))

        // Crisp red ring + crosshair arms + center dot
        ctx.setStrokeColor(red: 1.0, green: 32.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        ctx.setLineWidth(3.0)
        ctx.strokeEllipse(in: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))

        ctx.setLineWidth(2.0)
        ctx.move(to: CGPoint(x: cx - arm, y: cy))
        ctx.addLine(to: CGPoint(x: cx + arm, y: cy))
        ctx.move(to: CGPoint(x: cx, y: cy - arm))
        ctx.addLine(to: CGPoint(x: cx, y: cy + arm))
        ctx.strokePath()

        ctx.setFillColor(red: 1.0, green: 32.0 / 255.0, blue: 32.0 / 255.0, alpha: 1.0)
        ctx.fillEllipse(in: CGRect(x: cx - 3, y: cy - 3, width: 6, height: 6))

        guard let annotated = ctx.makeImage() else { return nil }
        let out = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(writer, annotated, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(writer) else { return nil }
        return out as Data
    }
}

// MARK: - Fast-Burst Repeating Cycle Detector (Progress- & Reversion-Aware)

/// Carryover snapshot preserving prep-oscillation and cycle history across `voice.steer`
/// continuations (`.confirmContinue` / `.refineConstraint` / `.correctionFeedback`) without
/// retaining raw pixel samples.
struct CycleDetectorCarryover: Equatable, Sendable {
    struct PrepCluster: Equatable, Sendable {
        let windowIdentity: String
        let point: CGPoint
        let isGlobal: Bool
    }

    struct EntrySnapshot: Equatable, Sendable {
        let sig: String
        let progressed: Bool
        let windowKey: String
        let axDigest: Int
        let isHighRisk: Bool
        let point: CGPoint?
        let pointNorm: CGPoint?
        let workAXSet: Set<String>
        let hasNonTrivialAX: Bool
        let contentTextDigest: Int?
        let progressTier: ProgressTier
        let isEditorLocalMutation: Bool
        let isCanvasStrokeOrDrag: Bool
        let hasWindowTitleEffect: Bool
        let hasOutputEffect: Bool
        let hasExplicitV2Signals: Bool
        var textPayload: String? = nil
    }

    var entries: [EntrySnapshot] = []
    var prepOscillationCount: Int = 0
    var distinctPrepStreak: Int = 0
    var visitedPrepClusters: [PrepCluster] = []
    var lastPrepClusterPoint: CGPoint? = nil

    var isEmpty: Bool {
        entries.isEmpty && prepOscillationCount == 0 && distinctPrepStreak == 0 &&
        visitedPrepClusters.isEmpty && lastPrepClusterPoint == nil
    }
}

/// Detects 1-step through 4-step stuck repeating action loops during fast bursts while
/// exempting legitimate productive repeats (e.g. Calculator digit clicks `"1" -> "11"`, steppers,
/// canvas strokes, or scrolling where `ActionFeedback` confirms real state progress).
struct FastBurstCycleDetector: Sendable {
    struct VisitedPrepCluster: Sendable {
        let windowKey: String
        let point: CGPoint
        var visualSample: [UInt8]
    }

    private struct Entry: Sendable {
        let sig: String
        let progressed: Bool
        let windowKey: String
        let axDigest: Int
        var visualSample: [UInt8]?
        let isHighRisk: Bool
        let point: CGPoint?
        let pointNorm: CGPoint?
        let workAXSet: Set<String>
        let hasNonTrivialAX: Bool
        let contentTextDigest: Int?
        let progressTier: ProgressTier
        let isEditorLocalMutation: Bool
        let isCanvasStrokeOrDrag: Bool
        let hasWindowTitleEffect: Bool
        let hasOutputEffect: Bool
        let hasExplicitV2Signals: Bool
        let textPayload: String?
    }

    private var entries: [Entry] = []
    private let maxHistory = 10
    private var consecutiveProductiveSig: String?
    private var consecutiveProductiveWindowKey: String = ""
    private var consecutiveProductiveCount: Int = 0
    private(set) var prepOscillationCount: Int = 0
    private(set) var distinctPrepStreak: Int = 0
    private(set) var didRevisitPrepClusterThisStep: Bool = false
    private(set) var lastRevisitedPoint: CGPoint? = nil
    private var lastPrepClusterPoint: CGPoint? = nil
    private var lastObservedWindowIdentity: String? = nil
    private var visitedPrepClusters: [VisitedPrepCluster] = []

    static let productivePeriod1Ceiling = 5
    static let productiveNonHighRiskCeiling = 12

    var retainedVisualSampleCount: Int {
        entries.reduce(0) { $0 + ($1.visualSample != nil ? 1 : 0) }
            + visitedPrepClusters.reduce(0) { $0 + ($1.visualSample.isEmpty ? 0 : 1) }
    }

    mutating func reset() {
        entries.removeAll()
        consecutiveProductiveSig = nil
        consecutiveProductiveWindowKey = ""
        consecutiveProductiveCount = 0
        prepOscillationCount = 0
        distinctPrepStreak = 0
        didRevisitPrepClusterThisStep = false
        lastRevisitedPoint = nil
        lastPrepClusterPoint = nil
        lastObservedWindowIdentity = nil
        visitedPrepClusters.removeAll()
    }

    /// Resets the repeating action ring after breaking a loop while preserving prep-streak
    /// and visited control cluster memory until a genuine `.substantive` step occurs.
    mutating func resetCycleRingKeepingPrepState() {
        entries.removeAll()
        consecutiveProductiveSig = nil
        consecutiveProductiveWindowKey = ""
        consecutiveProductiveCount = 0
    }

    func exportCarryover() -> CycleDetectorCarryover {
        CycleDetectorCarryover(
            entries: entries.map {
                CycleDetectorCarryover.EntrySnapshot(
                    sig: $0.sig,
                    progressed: $0.progressed,
                    windowKey: $0.windowKey,
                    axDigest: $0.axDigest,
                    isHighRisk: $0.isHighRisk,
                    point: $0.point,
                    pointNorm: $0.pointNorm,
                    workAXSet: $0.workAXSet,
                    hasNonTrivialAX: $0.hasNonTrivialAX,
                    contentTextDigest: $0.contentTextDigest,
                    progressTier: $0.progressTier,
                    isEditorLocalMutation: $0.isEditorLocalMutation,
                    isCanvasStrokeOrDrag: $0.isCanvasStrokeOrDrag,
                    hasWindowTitleEffect: $0.hasWindowTitleEffect,
                    hasOutputEffect: $0.hasOutputEffect,
                    hasExplicitV2Signals: $0.hasExplicitV2Signals,
                    textPayload: $0.textPayload
                )
            },
            prepOscillationCount: prepOscillationCount,
            distinctPrepStreak: distinctPrepStreak,
            visitedPrepClusters: visitedPrepClusters.map {
                CycleDetectorCarryover.PrepCluster(
                    windowIdentity: $0.windowKey,
                    point: $0.point,
                    isGlobal: true
                )
            },
            lastPrepClusterPoint: lastPrepClusterPoint
        )
    }

    mutating func hydrate(from carryover: CycleDetectorCarryover) {
        entries = carryover.entries.suffix(maxHistory).map {
            Entry(
                sig: $0.sig,
                progressed: $0.progressed,
                windowKey: $0.windowKey,
                axDigest: $0.axDigest,
                visualSample: nil,
                isHighRisk: $0.isHighRisk,
                point: $0.point,
                pointNorm: $0.pointNorm,
                workAXSet: $0.workAXSet,
                hasNonTrivialAX: $0.hasNonTrivialAX,
                contentTextDigest: $0.contentTextDigest,
                progressTier: $0.progressTier,
                isEditorLocalMutation: $0.isEditorLocalMutation,
                isCanvasStrokeOrDrag: $0.isCanvasStrokeOrDrag,
                hasWindowTitleEffect: $0.hasWindowTitleEffect,
                hasOutputEffect: $0.hasOutputEffect,
                hasExplicitV2Signals: $0.hasExplicitV2Signals,
                textPayload: $0.textPayload
            )
        }
        prepOscillationCount = carryover.prepOscillationCount
        distinctPrepStreak = carryover.distinctPrepStreak
        didRevisitPrepClusterThisStep = false
        lastRevisitedPoint = nil
        lastPrepClusterPoint = carryover.lastPrepClusterPoint
        visitedPrepClusters = carryover.visitedPrepClusters.map {
            VisitedPrepCluster(windowKey: $0.windowIdentity, point: $0.point, visualSample: [])
        }
        lastObservedWindowIdentity = entries.last.map { Self.windowIdentity(from: $0.windowKey) }
            ?? visitedPrepClusters.last?.windowKey
        consecutiveProductiveSig = nil
        consecutiveProductiveWindowKey = ""
        consecutiveProductiveCount = 0
    }

    /// Returns deduplicated non-empty normalized `.text` payloads from the recent cycle window
    /// so `Session` can record dead-end search queries on `S026` blind search loops.
    func recentTextPayloads(period: Int) -> [String] {
        guard !entries.isEmpty else { return [] }
        let span = min(entries.count, max(period * 2, 4))
        let slice = entries[(entries.count - span)..<entries.count]
        var seen = Set<String>()
        var out: [String] = []
        for entry in slice {
            guard let payload = entry.textPayload?.trimmed, !payload.isEmpty else { continue }
            let key = payload.lowercased()
            if seen.insert(key).inserted {
                out.append(payload)
            }
        }
        return out
    }

    /// Returns unique clicked points from the detected repeating cycle so `Session` can lock
    /// oscillating toolbar/control endpoints via `ProgressGuard.lockOscillatingCycle(points:in:)`.
    func oscillatingPoints(period: Int, in bounds: CGRect? = nil) -> [CGPoint] {
        guard period > 0, !entries.isEmpty else { return [] }
        let span = min(entries.count, period * 2)
        let slice = entries[(entries.count - span)..<entries.count]
        var unique: [(point: CGPoint, isGlobal: Bool)] = []
        for entry in slice {
            let candidate: (CGPoint, Bool)? = {
                if let pt = entry.point, pt.x.isFinite, pt.y.isFinite {
                    return (pt, true)
                }
                if let norm = entry.pointNorm, norm.x.isFinite, norm.y.isFinite {
                    if let bounds, bounds.width > 0, bounds.height > 0 {
                        let mapped = CGPoint(
                            x: bounds.minX + norm.x * bounds.width,
                            y: bounds.minY + norm.y * bounds.height
                        )
                        return (mapped, true)
                    }
                    return (norm, false)
                }
                return nil
            }()
            guard let (pt, isGlobal) = candidate else { continue }
            let threshold: CGFloat = isGlobal ? 15.0 : 0.015
            let exists = unique.contains {
                $0.isGlobal == isGlobal && hypot($0.point.x - pt.x, $0.point.y - pt.y) < threshold
            }
            if !exists {
                unique.append((pt, isGlobal))
            }
        }
        return unique.map(\.point)
    }

    /// Computes a timer-filtered structural digest of an `AXContext` so 1-Hz clocks/playback timers
    /// never mask real state-reversion oscillations (e.g. open dialog -> close dialog).
    static func axDigest(of ax: AXContext) -> Int {
        var hasher = Hasher()
        hasher.combine(ax.windowTitle)
        hasher.combine(ax.focusedRole)
        for item in ax.items.prefix(48) {
            let clean = item.label.trimmed
            guard !clean.isEmpty, !AXReadout.looksLikeTimer(clean) else { continue }
            hasher.combine(item.role)
            hasher.combine(clean)
        }
        return hasher.finalize()
    }

    static func windowKey(of frame: Observation) -> String {
        let fx = frame.ax.focusedFrame.map { "\(Int($0.origin.x.rounded()))x\(Int($0.origin.y.rounded()))" } ?? "-"
        return "\(frame.pid)|\(frame.windowID)|\(frame.ax.windowTitle)|\(frame.ax.focusedRole)|\(fx)"
    }

    private static func windowIdentity(from windowKey: String) -> String {
        let parts = windowKey.split(separator: "|", omittingEmptySubsequences: false)
        if parts.count >= 3 {
            return "\(parts[0])|\(parts[1])|\(parts[2])"
        }
        return windowKey
    }

    private static func isEditorLocalAction(
        _ action: Action,
        evidence: ActionFeedback.Evidence?
    ) -> Bool {
        if action.kind == .stroke || action.kind == .drag { return false }
        if let ev = evidence, [.window, .title, .output].contains(ev) { return false }
        if action.kind == .text { return true }
        if action.kind == .key {
            if evidence == .editor { return true }
            let norm = (action.keys ?? []).map { $0.trimmed.uppercased() }.filter { !$0.isEmpty }.sorted()
            if norm == ["BACKSPACE"] || norm == ["DELETE"] || norm == ["FORWARD_DELETE"] ||
               norm == ["A", "CMD"] || norm == ["CMD", "X"] || norm == ["BACKSPACE", "CMD"] ||
               norm == ["RETURN"] || norm == ["ENTER"] {
                return evidence == nil || evidence == .editor || evidence == .screen || evidence == .target
            }
        }
        return false
    }

    /// Records a dispatched action signature and returns the detected repeating cycle length (`1...4`), or `0`.
    /// Default `progressed = false` preserves strict 2-repeat detection when callers omit feedback context.
    mutating func record(
        _ action: Action,
        progressed: Bool = false,
        windowKey: String = "",
        axDigest: Int = 0,
        visualSample: [UInt8]? = nil,
        isHighRisk: Bool = false,
        progressTier: ProgressTier? = nil,
        workAXSet: Set<String> = [],
        hasNonTrivialAX: Bool = false,
        contentTextDigest: Int? = nil,
        point: CGPoint? = nil,
        pointNorm: CGPoint? = nil,
        evidence: ActionFeedback.Evidence? = nil
    ) -> Int {
        didRevisitPrepClusterThisStep = false
        lastRevisitedPoint = nil
        guard action.effect else { return 0 }
        let sig = Self.signature(of: action)
        let currentWindowID = Self.windowIdentity(from: windowKey)
        // Carbon Security Invariant: scrub retained visual samples whenever the window or title changes
        // (preserving samples across same-window focus moves between toolbar controls).
        let prevWindowID = entries.last.map { Self.windowIdentity(from: $0.windowKey) } ?? lastObservedWindowIdentity
        if let prevWindowID, prevWindowID != currentWindowID {
            for i in entries.indices {
                entries[i].visualSample = nil
            }
            for i in visitedPrepClusters.indices {
                visitedPrepClusters[i].visualSample.removeAll(keepingCapacity: false)
            }
            lastPrepClusterPoint = nil
        }
        lastObservedWindowIdentity = currentWindowID
        let retainedSample: [UInt8]? = {
            guard let sample = visualSample, !sample.isEmpty else { return nil }
            return sample
        }()
        let resolvedTier: ProgressTier = progressTier ?? (progressed ? .substantive : .dispatchedOnly)
        let effectiveNonTrivialAX = hasNonTrivialAX || workAXSet.count >= 3
        let resolvedPointNorm: CGPoint? = pointNorm ?? action.point.map {
            CGPoint(x: Double($0.x) / 1000.0, y: Double($0.y) / 1000.0)
        }
        let isEditorLocal = Self.isEditorLocalAction(action, evidence: evidence)
        let isCanvasStrokeOrDrag = (action.kind == .stroke || action.kind == .drag) && resolvedTier == .substantive
        let hasWindowTitleEffect = evidence.map { $0 == .window || $0 == .title } ?? false
        let hasOutputEffect = (evidence == .output)
        let hasExplicitV2Signals = progressTier != nil || !workAXSet.isEmpty || effectiveNonTrivialAX ||
            contentTextDigest != nil || evidence != nil
        let normalizedTextPayload: String? = {
            guard action.kind == .text, let raw = action.text else { return nil }
            let clean = String(raw.redacted.singleLine.trimmed.prefix(64))
            return clean.isEmpty ? nil : clean
        }()

        // Dual Prep-Streak Tracking (resets ONLY on genuine `.substantive` progress).
        if resolvedTier == .substantive {
            prepOscillationCount = 0
            distinctPrepStreak = 0
            visitedPrepClusters.removeAll()
            lastPrepClusterPoint = nil
        } else if action.kind == .click || action.kind == .clickElement {
            distinctPrepStreak += 1
            if resolvedTier == .controlOnly, let pt = point, pt.x.isFinite, pt.y.isFinite {
                let isSameClusterConsecutively = lastPrepClusterPoint.map {
                    hypot(pt.x - $0.x, pt.y - $0.y) <= 24.0
                } ?? false
                let matchedIdx = visitedPrepClusters.firstIndex { existing in
                    existing.windowKey == currentWindowID &&
                    hypot(existing.point.x - pt.x, existing.point.y - pt.y) <= 24.0
                }
                if isSameClusterConsecutively {
                    // Period-1 same-cluster repeat belongs exclusively to `productiveNonHighRiskCeiling = 12`:
                    // NEVER increment `prepOscillationCount` here.
                    if let idx = matchedIdx, let sample = retainedSample {
                        visitedPrepClusters[idx].visualSample = sample
                    } else if matchedIdx == nil {
                        visitedPrepClusters.append(VisitedPrepCluster(
                            windowKey: currentWindowID,
                            point: pt,
                            visualSample: retainedSample ?? []
                        ))
                        if visitedPrepClusters.count > 24 {
                            visitedPrepClusters.removeFirst(visitedPrepClusters.count - 24)
                        }
                    }
                } else if let idx = matchedIdx {
                    // Returned to previously visited cluster A after visiting a distinct cluster B.
                    let priorSample = visitedPrepClusters[idx].visualSample
                    let visualDidNotAdvance: Bool = {
                        guard let sample = retainedSample, !sample.isEmpty,
                              !priorSample.isEmpty, sample.count == priorSample.count else {
                            return false
                        }
                        if Core.change(sample, priorSample) < 0.015 {
                            return true
                        }
                        if let norm = resolvedPointNorm, norm.x.isFinite, norm.y.isFinite,
                           PopoverSpatialMask.isCompactPopoverChange(
                               before: priorSample,
                               after: sample,
                               anchorPointsNorm: [norm]
                           ) {
                            return true
                        }
                        return false
                    }()
                    if visualDidNotAdvance {
                        prepOscillationCount += 1
                        didRevisitPrepClusterThisStep = true
                        lastRevisitedPoint = pt
                    } else if let sample = retainedSample {
                        visitedPrepClusters[idx].visualSample = sample
                    }
                } else {
                    visitedPrepClusters.append(VisitedPrepCluster(
                        windowKey: currentWindowID,
                        point: pt,
                        visualSample: retainedSample ?? []
                    ))
                    if visitedPrepClusters.count > 24 {
                        visitedPrepClusters.removeFirst(visitedPrepClusters.count - 24)
                    }
                }
                lastPrepClusterPoint = pt
            }
        }

        if sig == consecutiveProductiveSig && progressed && !isHighRisk && windowKey == consecutiveProductiveWindowKey {
            consecutiveProductiveCount += 1
        } else if progressed && !isHighRisk {
            consecutiveProductiveSig = sig
            consecutiveProductiveWindowKey = windowKey
            consecutiveProductiveCount = 1
        } else {
            consecutiveProductiveSig = nil
            consecutiveProductiveWindowKey = ""
            consecutiveProductiveCount = 0
        }
        entries.append(Entry(
            sig: sig,
            progressed: progressed,
            windowKey: windowKey,
            axDigest: axDigest,
            visualSample: retainedSample,
            isHighRisk: isHighRisk,
            point: point,
            pointNorm: resolvedPointNorm,
            workAXSet: workAXSet,
            hasNonTrivialAX: effectiveNonTrivialAX,
            contentTextDigest: contentTextDigest,
            progressTier: resolvedTier,
            isEditorLocalMutation: isEditorLocal,
            isCanvasStrokeOrDrag: isCanvasStrokeOrDrag,
            hasWindowTitleEffect: hasWindowTitleEffect,
            hasOutputEffect: hasOutputEffect,
            hasExplicitV2Signals: hasExplicitV2Signals,
            textPayload: normalizedTextPayload
        ))
        if entries.count > maxHistory {
            entries.removeFirst(entries.count - maxHistory)
        }
        return detectCycleLength()
    }

    func detectCycleLength() -> Int {
        let n = entries.count
        guard n >= 2 else { return 0 }

        // Period 1: repeated identical action (strictly untouched ceilings: 5 high-risk, 12 non-high-risk).
        if entries[n - 1].sig == entries[n - 2].sig {
            // Rule 1A: 2 consecutive non-progressing repeats -> immediate cycle.
            if !entries[n - 1].progressed && !entries[n - 2].progressed {
                return 1
            }
            // Rule 1B: 3 consecutive identical actions that strictly revert UI state after an intermediate state change
            // (AX digest reversion OR zero-AX visual sample reversion such as Play/Pause/Play).
            if n >= 3,
               entries[n - 1].sig == entries[n - 3].sig,
               entries[n - 1].windowKey == entries[n - 3].windowKey {
                let axReverted = !entries[n - 1].windowKey.isEmpty &&
                    entries[n - 1].axDigest == entries[n - 3].axDigest &&
                    (entries[n - 1].windowKey != entries[n - 2].windowKey || entries[n - 1].axDigest != entries[n - 2].axDigest)
                let visualReverted: Bool = {
                    guard let s1 = entries[n - 1].visualSample,
                          let s2 = entries[n - 2].visualSample,
                          let s3 = entries[n - 3].visualSample,
                          !s1.isEmpty, s1.count == s2.count, s1.count == s3.count else {
                        return false
                    }
                    return Core.change(s1, s3) < 0.015 && Core.change(s1, s2) >= 0.015
                }()
                if axReverted || visualReverted {
                    return 1
                }
            }
            // Rule 1C: runaway ceiling — 5 for high-risk or any run containing !progressed;
            // 12 for strictly non-high-risk monotonically progressing runs (tracked independently of maxHistory).
            var sameRun = 1
            var anyUnprogressedOrHighRisk = !entries[n - 1].progressed || entries[n - 1].isHighRisk
            for idx in stride(from: n - 2, through: 0, by: -1) {
                if entries[idx].sig == entries[n - 1].sig {
                    sameRun += 1
                    if !entries[idx].progressed || entries[idx].isHighRisk {
                        anyUnprogressedOrHighRisk = true
                    }
                } else {
                    break
                }
            }
            if anyUnprogressedOrHighRisk {
                if sameRun >= Self.productivePeriod1Ceiling {
                    return 1
                }
            } else {
                let effectiveRun = (consecutiveProductiveSig == entries[n - 1].sig)
                    ? max(sameRun, consecutiveProductiveCount)
                    : sameRun
                if effectiveRun >= Self.productiveNonHighRiskCeiling {
                    return 1
                }
            }
        }

        // Period 2...4: alternating / multi-step oscillations (e.g. A<->B toolbar loops, S026 blind search loops).
        for period in 2...4 {
            guard n >= period * 2 else { continue }
            let recentSlice = entries[(n - period)..<n]
            let priorSlice = entries[(n - period * 2)..<(n - period)]
            let recent = recentSlice.map(\.sig)
            let prior = priorSlice.map(\.sig)
            guard recent == prior, Set(recent).count > 1 else { continue }

            let eCur = entries[n - 1]
            let ePrev = entries[n - 1 - period]

            // Exemption: canvas stroke/drag in cycle is genuine substantive output, never falsely flagged.
            if recentSlice.contains(where: \.isCanvasStrokeOrDrag) {
                continue
            }

            // Check whether any non-editor substantive workspace effect occurred in this cycle.
            let hasNonEditorSubstantive = recentSlice.contains {
                $0.progressTier == .substantive && !$0.isEditorLocalMutation
            }

            let bothHaveValidOCR = eCur.contentTextDigest != nil && ePrev.contentTextDigest != nil
            let ocrEqual = bothHaveValidOCR && eCur.contentTextDigest == ePrev.contentTextDigest

            // If window/title genuinely advanced without reverting back to the same window identity, exempt.
            let sameWindowIdentity = !eCur.windowKey.isEmpty &&
                Self.windowIdentity(from: eCur.windowKey) == Self.windowIdentity(from: ePrev.windowKey)
            if recentSlice.contains(where: \.hasWindowTitleEffect) && !sameWindowIdentity {
                continue
            }

            // If monotonic `.output` progressed (e.g. Calculator "23" -> "2323"), exempt unless readout reverted.
            if recentSlice.contains(where: \.hasOutputEffect) {
                let outputAdvancedByAX = !eCur.windowKey.isEmpty && eCur.axDigest != 0 && ePrev.axDigest != 0 && eCur.axDigest != ePrev.axDigest
                let outputAdvancedByWorkAX = eCur.hasNonTrivialAX && ePrev.hasNonTrivialAX &&
                    ActionFeedback.jaccard(eCur.workAXSet, ePrev.workAXSet) < 0.85
                let outputAdvancedByOCR = bothHaveValidOCR && !ocrEqual
                if outputAdvancedByAX || outputAdvancedByWorkAX || outputAdvancedByOCR {
                    continue
                }
            }

            // Condition 1: Full-frame same-phase visual reversion (`Core.change < 0.015`, and equal OCR if both valid).
            let fullFrameReverted: Bool = {
                guard let sCur = eCur.visualSample, let sPrev = ePrev.visualSample,
                      !sCur.isEmpty, sCur.count == sPrev.count else {
                    return false
                }
                guard Core.change(sCur, sPrev) < 0.015 else { return false }
                return !bothHaveValidOCR || ocrEqual
            }()
            if fullFrameReverted {
                return period
            }

            // Condition 2: Asymmetric compact popover reversion (when 0 non-editor substantive effects in cycle).
            if !hasNonEditorSubstantive,
               let sCur = eCur.visualSample, let sPrev = ePrev.visualSample,
               sCur.count == Picture.sampleWidth * Picture.sampleHeight,
               sPrev.count == sCur.count {
                let cyclePointsNorm = entries[(n - period * 2)..<n].compactMap(\.pointNorm)
                if !cyclePointsNorm.isEmpty,
                   PopoverSpatialMask.isCompactPopoverChange(
                       before: sPrev,
                       after: sCur,
                       anchorPointsNorm: cyclePointsNorm
                   ) {
                    return period
                }
            }

            // Condition 3: Non-trivial workspace invariance (endpoints not substantive, or editor-local).
            let endpointsEligibleForInvariance =
                (eCur.progressTier != .substantive || eCur.isEditorLocalMutation) &&
                (ePrev.progressTier != .substantive || ePrev.isEditorLocalMutation)
            if endpointsEligibleForInvariance && !hasNonEditorSubstantive {
                let axInvariant = eCur.hasNonTrivialAX && ePrev.hasNonTrivialAX &&
                    ActionFeedback.jaccard(eCur.workAXSet, ePrev.workAXSet) >= 0.85
                if axInvariant || ocrEqual {
                    return period
                }
            }

            // Backward-compatible state-reversion / no-progress check for callers supplying windowKey+axDigest only.
            let hasStateContext = !eCur.windowKey.isEmpty && !ePrev.windowKey.isEmpty
            let axDigestReverted = hasStateContext &&
                eCur.windowKey == ePrev.windowKey &&
                eCur.axDigest == ePrev.axDigest
            if !eCur.progressed || !ePrev.progressed {
                return period
            }
            if (!eCur.hasExplicitV2Signals && !ePrev.hasExplicitV2Signals) ||
               (eCur.visualSample == nil && !eCur.hasNonTrivialAX && !bothHaveValidOCR) {
                if axDigestReverted || !hasStateContext {
                    return period
                }
            }
        }
        return 0
    }

    static func signature(of action: Action) -> String {
        switch action.kind {
        case .click, .move, .scroll:
            // Bucket coordinates to 20-unit bins (2% of screen) so tiny 5-unit jitter still catches loops.
            let bx = (Int(action.x ?? 0) / 20) * 20
            let by = (Int(action.y ?? 0) / 20) * 20
            if action.kind == .click {
                let btn = (action.button ?? "left").lowercased()
                let cnt = max(1, action.count ?? 1)
                return "click:\(btn):\(cnt)@\(bx),\(by)"
            }
            let dy = action.kind == .scroll ? ":\((action.dy ?? 0) >= 0 ? "up" : "dn")" : ""
            return "\(action.kind.rawValue)@\(bx),\(by)\(dy)"
        case .clickElement:
            return "click_element#\(action.id ?? -1)"
        case .key:
            let sortedKeys = (action.keys ?? [])
                .map { $0.trimmed.uppercased() }
                .filter { !$0.isEmpty }
                .sorted()
            return "key:\(sortedKeys.joined(separator: "+"))"
        case .text:
            let normalized = (action.text ?? "")
                .trimmed
                .lowercased()
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            return "text:\(normalized.prefix(40))"
        case .activate:
            return "activate:\((action.app ?? "").trimmed.lowercased())"
        case .close:
            return "close:\(action.close_target ?? ""):\(action.app ?? "")"
        default:
            let raw = action.kind.rawValue
            if (raw == "shell" || raw == "stroke"),
               let data = try? JSONEncoder().encode(action),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if raw == "shell", let cmd = (obj["command"] as? String)?.trimmed {
                    return "shell:\(cmd.prefix(80))"
                }
                if raw == "stroke", let pts = obj["points"] as? [[String: Any]], let first = pts.first, let last = pts.last {
                    return "stroke:\(pts.count):\(first["x"] ?? 0),\(first["y"] ?? 0)->\(last["x"] ?? 0),\(last["y"] ?? 0)"
                }
            }
            return raw
        }
    }
}
