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

        init(
            endpoint: String,
            model: String,
            apiProtocol: APIProtocol,
            guideMode: Bool,
            useToolCalls: Bool,
            speakWhileExecuting: Bool,
            withElements: Bool,
            siteEvidence: Bool = false
        ) {
            self.endpoint = endpoint
            self.model = model
            self.apiProtocol = apiProtocol
            self.guideMode = guideMode
            self.useToolCalls = useToolCalls
            self.speakWhileExecuting = speakWhileExecuting
            self.withElements = withElements
            self.siteEvidence = siteEvidence
        }
    }

    struct Turn: Sendable {
        enum Role: String, Sendable { case user, assistant }
        let role: Role
        var text: String
        var imageDataURL: String?
        var previousImageDataURL: String?
        var extraImageDataURLs: [String] = []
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

    var currentGeneration: UInt64 { lock.withLock { generation } }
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

    func reset() {
        lock.withLock {
            signature = nil
            systemPrompt = ""
            turns.removeAll()
            archivedSnippets.removeAll()
            generation &+= 1
            prefixEpoch += 1
        }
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
        extraImages: [Data] = []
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
        extraImages: [Data] = []
    ) -> [[String: Any]] {
        buildChatMessages(
            systemPrompt: sys,
            signature: sig,
            userText: reflectionPrompt,
            image: latestFrame,
            previousImage: nil,
            extraImages: extraImages
        )
    }

    /// Builds OpenAI `/responses` input array with a trailing user turn WITHOUT mutating committed turns.
    func buildResponsesInput(
        systemPrompt sys: String,
        signature sig: Signature,
        userText: String,
        image: Data?,
        previousImage: Data?,
        extraImages: [Data] = []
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
        extraImages: [Data] = []
    ) -> (instructions: String, input: [[String: Any]]) {
        buildResponsesInput(
            systemPrompt: sys,
            signature: sig,
            userText: reflectionPrompt,
            image: latestFrame,
            previousImage: nil,
            extraImages: extraImages
        )
    }

    /// Commits a completed `(user, assistant)` exchange onto the append-only tail, applying block
    /// hysteresis compaction only when image/turn thresholds are exceeded.
    /// Atomically drops stale commits when `expectedGeneration != nil && expectedGeneration != generation`.
    @discardableResult
    func commitTurn(
        userText: String,
        image: Data?,
        previousImage: Data?,
        assistantReply: String,
        stepTag: String = "",
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        lock.withLock {
            if let expectedGeneration, expectedGeneration != generation {
                return false
            }
            if turns.last?.role == .user {
                turns.append(Turn(role: .assistant, text: "(interrupted before reply)", imageDataURL: nil, previousImageDataURL: nil, stepTag: "interrupted", timestamp: Date()))
            }
            let now = Date()
            let cleanReply = Self.stripThinkingBlocks(assistantReply)
            turns.append(Turn(
                role: .user,
                text: userText,
                imageDataURL: image.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
                previousImageDataURL: previousImage.map { "data:image/jpeg;base64," + $0.base64EncodedString() },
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
        let summaryText = "[较早步骤压缩摘要]\n" + archivedSnippets.joined(separator: "\n")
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
            parts.append(["type": "text", "text": "【回顾历史参考帧 #\(idx + 1)】"])
            parts.append(["type": "image_url", "image_url": ["url": extraURL]])
        }
        if let prev = turn.previousImageDataURL {
            parts.append(["type": "text", "text": "【上一帧画面（动作前对比）】"])
            parts.append(["type": "image_url", "image_url": ["url": prev]])
            parts.append(["type": "text", "text": "【当前最新画面（请以此帧坐标为准）】"])
        } else if !turn.extraImageDataURLs.isEmpty && turn.imageDataURL != nil {
            parts.append(["type": "text", "text": "【当前最新画面】"])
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
            parts.append(["type": "input_text", "text": "【回顾历史参考帧 #\(idx + 1)】"])
            parts.append(["type": "input_image", "image_url": extraURL])
        }
        if let prev = turn.previousImageDataURL {
            parts.append(["type": "input_text", "text": "【上一帧画面（动作前对比）】"])
            parts.append(["type": "input_image", "image_url": prev])
            parts.append(["type": "input_text", "text": "【当前最新画面】"])
        } else if !turn.extraImageDataURLs.isEmpty && turn.imageDataURL != nil {
            parts.append(["type": "input_text", "text": "【当前最新画面】"])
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

// MARK: - Fast-Burst Repeating Cycle Detector (MiniSkydive `_detect_cycle`)

/// Detects 1-step, 2-step, or 3-step repeating action loops during fast bursts so the session
/// can immediately inject a cycle-breaking reflection hint or trigger same-model low-thinking review.
struct FastBurstCycleDetector: Sendable {
    private var signatures: [String] = []
    private let maxHistory = 8

    mutating func reset() {
        signatures.removeAll()
    }

    /// Records a dispatched action signature and returns the detected repeating cycle length (`1`, `2`, or `3`), or `0`.
    mutating func record(_ action: Action) -> Int {
        guard action.effect else { return 0 }
        let sig = Self.signature(of: action)
        signatures.append(sig)
        if signatures.count > maxHistory {
            signatures.removeFirst(signatures.count - maxHistory)
        }
        return detectCycleLength()
    }

    func detectCycleLength() -> Int {
        let n = signatures.count
        for period in 1...3 {
            guard n >= period * 2 else { continue }
            let recent = signatures[(n - period)..<n]
            let prior = signatures[(n - period * 2)..<(n - period)]
            if recent.elementsEqual(prior) {
                return period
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
            let dy = action.kind == .scroll ? ":\((action.dy ?? 0) >= 0 ? "up" : "dn")" : ""
            return "\(action.kind.rawValue)@\(bx),\(by)\(dy)"
        case .clickElement:
            return "click_element#\(action.id ?? -1)"
        case .key:
            return "key:\((action.keys ?? []).map { $0.uppercased() }.joined(separator: "+"))"
        case .text:
            return "text:\((action.text ?? "").trimmed.prefix(24))"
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
