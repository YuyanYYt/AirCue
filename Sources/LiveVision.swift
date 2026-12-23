import Foundation
import CoreGraphics
import CoreText
import CryptoKit

/// The output modalities of a realtime session describe its replies. They
/// reveal nothing about the model's *input*. A video m-line alone only tells
/// us that the gateway accepts a video track.
enum WebRTCRoute: Equatable, Sendable {
    case liveTools, liveJSON
    case sharingOff, audioOnly, unknown

    var live: Bool { self == .liveTools || self == .liveJSON }
    var title: String {
        switch self {
        case .liveTools, .liveJSON: return "Live · 实时模型按需看屏"
        case .sharingOff: return "语音 · 已关闭实时画面共享"
        case .audioOnly: return "语音 · 当前通道不接收画面"
        case .unknown: return "语音 · 暂未确认视觉能力"
        }
    }

    static func receivesVideo(_ answer: String) -> Bool {
        var sessionDirection = "a=sendrecv"
        var receiving: Bool?
        var media = false
        for line in answer.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("m=") {
                if receiving == true { return true }
                media = true
                let fields = line.split(separator: " ")
                if fields.first == "m=video", fields.count >= 4, (Int(fields[1]) ?? 0) > 0 {
                    receiving = sessionDirection == "a=recvonly" || sessionDirection == "a=sendrecv"
                } else { receiving = nil }
            } else if ["a=recvonly","a=sendrecv","a=inactive","a=sendonly"].contains(String(line)) {
                if !media { sessionDirection = String(line) }
                else if receiving != nil { receiving = line == "a=recvonly" || line == "a=sendrecv" }
            }
        }
        return receiving == true
    }

    static func declaredVision(_ session: [String: Any]) -> Bool? {
        let capabilities = session["capabilities"] as? [String: Any]
        if let supported = capabilities?["vision_input"] as? Bool { return supported }
        if let types = (session["input_modalities"] ?? capabilities?["input_modalities"]) as? [String], !types.isEmpty {
            let inputs = Set(types.map { $0.lowercased() })
            if !inputs.isDisjoint(with: ["image", "video", "vision", "input_image", "input_video"]) { return true }
            if inputs.isSubset(of: ["audio", "text", "input_audio", "input_text"]) { return false }
        }
        if let video = session["video"] as? [String: Any], let input = video["input"] as? [String: Any] {
            return input["enabled"] as? Bool
        }
        return nil
    }
}

/// A fresh, muted session keeps test messages entirely out of the user's
/// conversation and action queue. Probe only when metadata is inconclusive.
actor LiveVisionCheck {
    static let shared = LiveVisionCheck()
    private var pending = [String: Task<Bool?, Never>]()
    private var cache = [String: (Date, Bool?)]()
    private let directory: URL?

    init(directory: URL? = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?.appendingPathComponent("AirCue/RealtimeVision", isDirectory: true)) {
        self.directory = directory
    }

    static func key(endpoint: String, model: String, override: String?) -> String {
        let source = [endpoint, model, override ?? ""].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func resolve(key: String, now: Date = Date(), probe: @escaping @Sendable () async -> Bool?) async -> Bool? {
        if let hit = cache[key], hit.0 > now { return hit.1 }
        let file = directory?.appendingPathComponent(key)
        if let file, let bytes = try? Data(contentsOf: file),
           let expires = try? JSONDecoder().decode(Date.self, from: bytes), expires > now,
           expires.timeIntervalSince(now) <= 7 * 86400 {
            cache[key] = (expires, true)
            return true
        }
        if let task = pending[key] { return await task.value }
        let task = Task { await probe() }
        pending[key] = task
        let result = await task.value
        pending[key] = nil
        // Do not persist failures: network errors and ambiguous answers are
        // not a capability declaration. Avoid repeated calls on rapid retries.
        let expires = now.addingTimeInterval(result == true ? 7 * 86400 : (result == false ? 3600 : 300))
        cache[key] = (expires, result)
        if result == true, let file, let directory {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try? JSONEncoder().encode(expires).write(to: file, options: .atomic)
        }
        return result
    }

    static func card(_ code: String) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: 768, height: 480, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.setFillColor(CGColor.white)
        ctx.fill(CGRect(x: 0, y: 0, width: 768, height: 480))
        let text = NSAttributedString(string: code, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo-Bold" as CFString, 146, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor.black
        ])
        let line = CTLineCreateWithAttributedString(text)
        let width = CTLineGetTypographicBounds(line, nil, nil, nil)
        ctx.textPosition = CGPoint(x: (768 - width) / 2, y: 185)
        CTLineDraw(line, ctx)
        return ctx.makeImage()
    }

    static func probe(endpoint: String, model: String, override: String?, apiKey: String) async -> Bool? {
        do {
            let peer = try SkydiveWebRTCPeer(endpoint: endpoint, model: model, realtimeURLOverride: override)
            defer { peer.close() }
            peer.setMicEnabled(false)
            peer.setSpeakerEnabled(false)
            try await peer.connect(apiKey: apiKey)
            guard WebRTCRoute.receivesVideo(peer.lastAnswerSDP),
                  await peer.awaitSessionCreated(timeoutMs: 2500) else { return nil }
            let code = String(Int.random(in: 100000...999999))
            guard let image = card(code) else { return nil }
            try await peer.updateSessionAndAwaitAck([
                "modalities": ["text"], "turn_detection": NSNull(), "tools": [],
                "instructions": "只回答画面里实际显示的六位阿拉伯数字。没有图像时回答 unknown。"
            ], timeoutMs: 3000)
            // Keep this card visible through the first video sampling interval.
            for _ in 0..<6 {
                peer.capturer.pushCGImage(image)
                try await Task.sleep(for: .milliseconds(145))
            }
            try peer.sendEvent(["type":"conversation.item.create", "item":[
                "type":"message", "role":"user", "content":[["type":"input_text","text":"画面中央写着哪六个数字？"]]
            ]])
            try peer.sendEvent(["type":"response.create"])
            let timeout = Task {
                try await Task.sleep(for: .seconds(4))
                peer.close()
            }
            defer { timeout.cancel() }
            var reply = ""
            for await event in peer.events {
                switch event["type"] as? String {
                case "response.text.delta", "response.output_text.delta":
                    reply += event["delta"] as? String ?? ""
                case "response.text.done", "response.output_text.done":
                    reply = event["text"] as? String ?? reply
                case "response.done":
                    guard let result = event["response"] as? [String: Any],
                          result["status"] as? String == "completed" else { return nil }
                    if reply.isEmpty, let output = result["output"] as? [[String: Any]],
                       let content = output.first?["content"] as? [[String: Any]] {
                        reply = content.first?["text"] as? String ?? ""
                    }
                    return reply.trimmed == code ? true : (reply.trimmed == "unknown" ? false : nil)
                case "error": return nil
                default: break
                }
                if reply.utf8.count > 128 { return nil }
            }
        } catch { return nil }
        return nil
    }
}
