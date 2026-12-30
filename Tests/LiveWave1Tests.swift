import AppKit
import CoreGraphics
import Darwin
import Foundation

@MainActor
enum LiveWave1Tests {
    // MARK: - Deterministic Helpers & Loopback Server

    private static func makeImage(
        width: Int = 200,
        height: Int = 160,
        r: UInt8 = 60,
        g: UInt8 = 120,
        b: UInt8 = 200,
        gradient: Bool = true
    ) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                if gradient {
                    pixels[i] = UInt8((Int(r) + x * 3) % 255)
                    pixels[i + 1] = UInt8((Int(g) + y * 3) % 255)
                    pixels[i + 2] = UInt8((Int(b) + x + y) % 255)
                } else {
                    pixels[i] = r
                    pixels[i + 1] = g
                    pixels[i + 2] = b
                }
                pixels[i + 3] = 255
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let img = ctx.makeImage() else {
            throw Failure.failed("failed to synthesize CGImage")
        }
        return img
    }

    private static func makeObs(
        pid: pid_t = 777,
        bundle: String = "com.test.Wave1",
        windowID: CGWindowID = 77,
        windowTitle: String = "Main",
        focusedRole: String = "",
        focusedFrame: CGRect? = nil,
        items: [AXItem] = [],
        readouts: [AXReadout] = [],
        picture: Picture,
        bounds: CGRect = CGRect(x: 0, y: 0, width: 1000, height: 800)
    ) -> Observation {
        let ax = AXContext(
            windowTitle: windowTitle,
            windowFrame: bounds,
            items: items,
            focusedRole: focusedRole,
            secure: false,
            focusedFrame: focusedFrame,
            readouts: readouts
        )
        return Observation(
            pid: pid,
            bundle: bundle,
            name: "Wave1App",
            windowID: windowID,
            bounds: bounds,
            ax: ax,
            picture: picture,
            captured: Date(),
            windowBounds: bounds
        )
    }

    private final class LoopbackHTTPServer: @unchecked Sendable {
        struct RequestInfo: @unchecked Sendable {
            let method: String
            let path: String
            let headers: [String: String]
            let bodyJSON: [String: Any]
        }

        struct ResponseSpec: @unchecked Sendable {
            let status: String
            let contentType: String
            let extraHeaders: [String: String]
            let body: Data
            let delayMs: Int

            init(
                status: String = "200 OK",
                contentType: String = "application/json",
                extraHeaders: [String: String] = [:],
                body: Data = Data(),
                delayMs: Int = 0
            ) {
                self.status = status
                self.contentType = contentType
                self.extraHeaders = extraHeaders
                self.body = body
                self.delayMs = delayMs
            }
        }

        private let listenFD: Int32
        let port: UInt16
        private let lock = NSLock()
        private var closed = false
        private var _requests: [RequestInfo] = []
        var requests: [RequestInfo] { lock.withLock { _requests } }
        var baseURL: String { "http://127.0.0.1:\(port)/v1" }

        init(handler: @escaping @Sendable (Int, RequestInfo) -> ResponseSpec) throws {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.failed("socket failed") }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, Darwin.listen(fd, 32) == 0 else {
                Darwin.close(fd)
                throw Failure.failed("bind/listen failed")
            }
            var assigned = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            _ = withUnsafeMutablePointer(to: &assigned) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.getsockname(fd, $0, &len)
                }
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: assigned.sin_port)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var idx = 0
                while true {
                    guard let self, !self.isClosed() else { break }
                    var clientAddr = sockaddr_in()
                    var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            Darwin.accept(fd, $0, &clientLen)
                        }
                    }
                    if clientFD < 0 { break }
                    let reqIdx = idx
                    idx += 1
                    DispatchQueue.global(qos: .userInitiated).async {
                        defer { Darwin.close(clientFD) }
                        guard let req = Self.readHTTPRequest(fd: clientFD) else { return }
                        self.lock.withLock { self._requests.append(req) }
                        let resp = handler(reqIdx, req)
                        if resp.delayMs > 0 {
                            usleep(useconds_t(resp.delayMs * 1000))
                        }
                        if self.isClosed() { return }
                        var header = "HTTP/1.1 \(resp.status)\r\nContent-Type: \(resp.contentType)\r\nContent-Length: \(resp.body.count)\r\nConnection: close\r\n"
                        for (k, v) in resp.extraHeaders {
                            header += "\(k): \(v)\r\n"
                        }
                        header += "\r\n"
                        Self.writeAll(fd: clientFD, data: Data(header.utf8))
                        if !resp.body.isEmpty && req.method != "HEAD" {
                            Self.writeAll(fd: clientFD, data: resp.body)
                        }
                    }
                }
            }
        }

        private func isClosed() -> Bool { lock.withLock { closed } }
        func close() {
            lock.withLock { closed = true }
            Darwin.close(listenFD)
        }

        private static func writeAll(fd: Int32, data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < raw.count {
                    let n = Darwin.send(fd, base.advanced(by: sent), raw.count - sent, 0)
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        private static func readHTTPRequest(fd: Int32) -> RequestInfo? {
            var buffer = Data()
            var temp = [UInt8](repeating: 0, count: 8192)
            var headerEnd: Int?
            var contentLength = 0
            while true {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { break }
                buffer.append(temp, count: n)
                if headerEnd == nil, let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    headerEnd = range.upperBound
                    let headerStr = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                    for line in headerStr.split(separator: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            let val = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                            contentLength = Int(val) ?? 0
                        }
                    }
                }
                if let end = headerEnd, buffer.count >= end + contentLength { break }
            }
            guard let end = headerEnd else { return nil }
            let headerStr = String(decoding: buffer[..<end], as: UTF8.self)
            let lines = headerStr.split(separator: "\r\n").map(String.init)
            let parts = (lines.first ?? "").split(separator: " ")
            let method = parts.first.map(String.init) ?? "POST"
            let path = parts.dropFirst().first.map(String.init) ?? "/"
            var headers = [String: String]()
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let k = String(line[..<colon]).trimmed.lowercased()
                    let v = String(line[line.index(after: colon)...]).trimmed
                    headers[k] = v
                }
            }
            let body = buffer.subdata(in: end..<min(buffer.count, end + contentLength))
            let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return RequestInfo(method: method, path: path, headers: headers, bodyJSON: json)
        }
    }

    private final class MockRealtimeSocket: RealtimePlannerSocket, @unchecked Sendable {
        private let lock = NSLock()
        private var recvIndex = 0
        private(set) var closed = false

        var wasClosed: Bool { lock.withLock { closed } }
        func connect() {}
        func sendCancelBestEffort() {}
        func close() { lock.withLock { closed = true } }
        func sendJSON(_ object: [String: Any]) async throws { _ = object }
        func receiveJSON(timeoutSec: Double) async throws -> [String: Any] {
            _ = timeoutSec
            let idx = lock.withLock { recvIndex += 1; return recvIndex }
            return idx == 1 ? ["type": "session.created"] : ["type": "session.updated"]
        }
    }

    private final class SocketRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items = [MockRealtimeSocket]()
        func append(_ s: MockRealtimeSocket) { lock.withLock { items.append(s) } }
        var count: Int { lock.withLock { items.count } }
        func socket(at idx: Int) -> MockRealtimeSocket { lock.withLock { items[idx] } }
    }

    private struct StubPlanner: ActionPlanner {
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            Action(kind: .done, summary: "ok")
        }
    }

    // MARK: - Entrypoint

    static func run() async throws {
        try testSharedKVOptionAAndPrefixStability()
        try testFastBurstCycleDetectorWave1()
        try await testProgressGuardMultiSpotAndCalculator1111()
        try await testPostBurstPolicyAndReflectThinkingOff()
        try await testConnectionBudgetGate429CapabilitiesWarmUpAndVolcesPlan()
        try await testDualChannelRouterOnlyNegationPeerStallIdleDrainAndBusyRouter()
        try await testActionBatchWindowTitleAndSpeechKeyReuse()
        print("PASS Wave 1 (v0.6.0) offline & loopback acceptance suite")
    }

    // MARK: - 1. SharedVisionKVSession Option A

    private static func testSharedKVOptionAAndPrefixStability() throws {
        let kv = SharedVisionKVSession()
        let sig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "qwen4-35b-a3b",
            apiProtocol: .chat,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true
        )
        let img = try makeImage(width: 120, height: 90)
        let jpg = try Picture(img).encodedJPEG()
        let prevJpg = Data([0xFF, 0xD8, 0x01, 0xD9])

        _ = kv.ensureSystemPrompt("sys", signature: sig)
        let stableEpoch = kv.prefixEpoch

        // Default commitImages == false strips images from committed turns while ephemeral tail carries current + previous
        try check(kv.commitTurn(userText: "turn 1", image: jpg, previousImage: prevJpg, assistantReply: #"{"kind":"wait","ms":100}"#, stepTag: "s1"),
                  "commitTurn succeeds")
        try check(kv.attachedImageCount == 0, "Option A stores 0 images in committed turns")
        try check(kv.prefixEpoch == stableEpoch, "normal commitTurn keeps prefixEpoch unchanged")

        let chatMsgs = kv.buildChatMessages(systemPrompt: "sys", signature: sig, userText: "turn 2", image: jpg, previousImage: prevJpg)
        try check(chatMsgs.count == 4, "system + 2 committed + 1 ephemeral probe")
        try check((chatMsgs[1]["content"] as? String) == "turn 1", "committed user turn stays pure text under Option A")
        let tailBlocks = chatMsgs.last?["content"] as? [[String: Any]] ?? []
        let chatImageBlocks = tailBlocks.filter { ($0["type"] as? String) == "image_url" }
        try check(chatImageBlocks.count == 2, "ephemeral tail carries both previousImage and current image")

        let respSig = SharedVisionKVSession.Signature(
            endpoint: "https://api.example.com/v1",
            model: "gpt-5",
            apiProtocol: .responses,
            guideMode: false,
            useToolCalls: true,
            speakWhileExecuting: false,
            withElements: true
        )
        let kvResp = SharedVisionKVSession()
        _ = kvResp.ensureSystemPrompt("sys", signature: respSig)
        kvResp.commitTurn(userText: "u1", image: jpg, previousImage: prevJpg, assistantReply: "a1")
        let respBuilt = kvResp.buildResponsesInput(systemPrompt: "sys", signature: respSig, userText: "u2", image: jpg, previousImage: prevJpg)
        let committedRespContent = respBuilt.input[0]["content"] as? [[String: Any]] ?? []
        let committedRespImages = committedRespContent.filter { ($0["type"] as? String) == "input_image" }
        let tailRespContent = respBuilt.input.last?["content"] as? [[String: Any]] ?? []
        let tailRespImages = tailRespContent.filter { ($0["type"] as? String) == "input_image" }
        try check(committedRespImages.isEmpty && tailRespImages.count == 2,
                  "Responses Option A keeps committed input text-only and ephemeral tail with 2 images")

        // Turns 2..18 (total 36 turn items) must not compact or bump prefixEpoch; 19th turn compacts 36 -> 18 tail + 2 summary = 20
        for s in 2...18 {
            kv.commitTurn(userText: "u\(s)", image: jpg, previousImage: prevJpg, assistantReply: "a\(s)", stepTag: "s\(s)")
        }
        try check(kv.turnCount == 36 && kv.attachedImageCount == 0 && kv.prefixEpoch == stableEpoch,
                  "36 turn items before compaction keep prefixEpoch=\(stableEpoch) (got \(kv.prefixEpoch))")

        kv.commitTurn(userText: "u19", image: jpg, previousImage: prevJpg, assistantReply: "a19", stepTag: "s19")
        try check(kv.turnCount == 20 && kv.archivedSnippetCount == 20 && kv.prefixEpoch == stableEpoch + 1,
                  "36->18 compaction yields turnCount=20 and bumps prefixEpoch once")
    }

    // MARK: - 2. FastBurstCycleDetector

    private static func testFastBurstCycleDetectorWave1() throws {
        let pic = try Picture(try makeImage(width: 120, height: 90))
        func frame(title: String = "Calc", items: [AXItem]) -> Observation {
            makeObs(windowTitle: title, items: items, picture: pic)
        }

        // High-risk productive repeats (`isHighRisk: true`): 4 productive clicks -> 0; 5th -> 1 (productivePeriod1Ceiling)
        var highRiskDetector = FastBurstCycleDetector()
        let sendClick = Action(kind: .click, x: 240, y: 520, count: 1, button: "left")
        for step in 1...4 {
            let f = frame(items: [AXItem(id: 1, role: "AXStaticText", label: String(repeating: "1", count: step), frame: CGRect(x: 50, y: 50, width: 120, height: 30), canPress: false)])
            let res = highRiskDetector.record(sendClick, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: f), axDigest: FastBurstCycleDetector.axDigest(of: f.ax), isHighRisk: true)
            try check(res == 0, "high-risk productive repeat #\(step) allowed (got \(res))")
        }
        let f5HighRisk = frame(items: [AXItem(id: 1, role: "AXStaticText", label: "11111", frame: CGRect(x: 50, y: 50, width: 120, height: 30), canPress: false)])
        try check(highRiskDetector.record(sendClick, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: f5HighRisk), axDigest: FastBurstCycleDetector.axDigest(of: f5HighRisk.ax), isHighRisk: true) == 1,
                  "5th high-risk productive repeat hits productivePeriod1Ceiling")

        // Non-high-risk productive repeats (`isHighRisk: false`, e.g. calculator digits / steppers):
        // allow up to 11 steps and hit 1 at step 12 (`productiveNonHighRiskCeiling`, verifying maxHistory=8 does not break step 12!)
        var calcDetector = FastBurstCycleDetector()
        let digitClick = Action(kind: .click, x: 240, y: 520, count: 1, button: "left")
        for step in 1...11 {
            let f = frame(items: [AXItem(id: 1, role: "AXStaticText", label: String(repeating: "1", count: step), frame: CGRect(x: 50, y: 50, width: 120, height: 30), canPress: false)])
            let res = calcDetector.record(digitClick, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: f), axDigest: FastBurstCycleDetector.axDigest(of: f.ax), isHighRisk: false)
            try check(res == 0, "non-high-risk productive repeat #\(step) allowed (got \(res))")
        }
        let f12 = frame(items: [AXItem(id: 1, role: "AXStaticText", label: String(repeating: "1", count: 12), frame: CGRect(x: 50, y: 50, width: 120, height: 30), canPress: false)])
        try check(calcDetector.record(digitClick, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: f12), axDigest: FastBurstCycleDetector.axDigest(of: f12.ax), isHighRisk: false) == 1,
                  "12th non-high-risk productive repeat hits productiveNonHighRiskCeiling despite maxHistory=8")

        // Static-AX visual progress (`isHighRisk: false`): allows up to productiveScrollCeiling - 1 scrolls (47 under .ultraFast); next hits 1
        var scrollDetector = FastBurstCycleDetector()
        let scrollAct = Action(kind: .scroll, x: 500, y: 400, dx: 0, dy: -320)
        let staticFrame = frame(title: "Canvas", items: [AXItem(id: 1, role: "AXGroup", label: "Viewport", frame: CGRect(x: 0, y: 0, width: 800, height: 600), canPress: false)])
        let staticKey = FastBurstCycleDetector.windowKey(of: staticFrame)
        let staticDigest = FastBurstCycleDetector.axDigest(of: staticFrame.ax)
        let scrollCeiling = FastBurstCycleDetector.productiveScrollCeiling
        for step in 1..<scrollCeiling {
            let res = scrollDetector.record(scrollAct, progressed: true, windowKey: staticKey, axDigest: staticDigest, isHighRisk: false)
            try check(res == 0, "static-AX visual scroll #\(step) must not trigger cycle detection (got \(res))")
        }
        try check(scrollDetector.record(scrollAct, progressed: true, windowKey: staticKey, axDigest: staticDigest, isHighRisk: false) == 1,
                  "\(scrollCeiling)th static-AX visual scroll hits productiveScrollCeiling")
        try check(scrollDetector.record(Action(kind: .wait, ms: 200), progressed: false, windowKey: staticKey, axDigest: staticDigest) == 0,
                  "effect == false actions always return 0")

        // Zero-AX visual frame reversion (t-1 vs t-3): catches Play/Pause toggle loop at step 3 even with constant windowKey & axDigest
        var visualToggleDetector = FastBurstCycleDetector()
        let zeroAXClick = Action(kind: .click, x: 500, y: 700, count: 1, button: "left")
        let playSample = [UInt8](repeating: 40, count: 6400)
        let pauseSample = [UInt8](repeating: 210, count: 6400)
        try check(visualToggleDetector.record(zeroAXClick, progressed: true, windowKey: staticKey, axDigest: staticDigest, visualSample: playSample) == 0, "zero-AX visual step 1 (play)")
        try check(visualToggleDetector.record(zeroAXClick, progressed: true, windowKey: staticKey, axDigest: staticDigest, visualSample: pauseSample) == 0, "zero-AX visual step 2 (pause)")
        try check(visualToggleDetector.record(zeroAXClick, progressed: true, windowKey: staticKey, axDigest: staticDigest, visualSample: playSample) == 1,
                  "zero-AX visual reversion (play -> pause -> play) caught at step 3")
        // Security invariant: changing windowKey scrubs all prior retained visual samples
        let otherWindow = frame(title: "Vault", items: [])
        _ = visualToggleDetector.record(Action(kind: .click, x: 100, y: 100, count: 1, button: "left"), progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: otherWindow), axDigest: 0, visualSample: nil)
        try check(visualToggleDetector.retainedVisualSampleCount == 0, "window switch scrubs retained visual samples to 0")

        // Toggle reversion: S1 -> S2 -> S1 triggers 1 on step 3
        var toggleDetector = FastBurstCycleDetector()
        let toggleAct = Action(kind: .click, x: 500, y: 700, count: 1, button: "left")
        let s1 = frame(title: "Player", items: [AXItem(id: 1, role: "AXButton", label: "Play", frame: CGRect(x: 480, y: 680, width: 40, height: 40), canPress: true)])
        let s2 = frame(title: "Player", items: [AXItem(id: 1, role: "AXButton", label: "Pause", frame: CGRect(x: 480, y: 680, width: 40, height: 40), canPress: true)])
        try check(toggleDetector.record(toggleAct, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s1), axDigest: FastBurstCycleDetector.axDigest(of: s1.ax)) == 0, "S1")
        try check(toggleDetector.record(toggleAct, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s2), axDigest: FastBurstCycleDetector.axDigest(of: s2.ax)) == 0, "S2")
        try check(toggleDetector.record(toggleAct, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s1), axDigest: FastBurstCycleDetector.axDigest(of: s1.ax)) == 1,
                  "S1 -> S2 -> S1 toggle reversion caught on step 3")

        // Period 2 reversion: open -> close -> open -> close triggers 2 even with progressed == true
        var p2Detector = FastBurstCycleDetector()
        let aOpen = Action(kind: .click, x: 120, y: 120, count: 1, button: "left")
        let aClose = Action(kind: .key, keys: ["ESC"])
        try check(p2Detector.record(aOpen, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s1), axDigest: FastBurstCycleDetector.axDigest(of: s1.ax)) == 0, "p2 step 1")
        try check(p2Detector.record(aClose, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s2), axDigest: FastBurstCycleDetector.axDigest(of: s2.ax)) == 0, "p2 step 2")
        try check(p2Detector.record(aOpen, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s1), axDigest: FastBurstCycleDetector.axDigest(of: s1.ax)) == 0, "p2 step 3")
        try check(p2Detector.record(aClose, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: s2), axDigest: FastBurstCycleDetector.axDigest(of: s2.ax)) == 2,
                  "period-2 state reversion caught on step 4")

        // axDigest ignores AXReadout.looksLikeTimer updates ("01:23" -> "01:24")
        let timerA = frame(title: "Player", items: [
            AXItem(id: 1, role: "AXButton", label: "Play", frame: CGRect(x: 10, y: 10, width: 40, height: 24), canPress: true),
            AXItem(id: 2, role: "AXStaticText", label: "01:23", frame: CGRect(x: 60, y: 10, width: 60, height: 20), canPress: false)
        ])
        let timerB = frame(title: "Player", items: [
            AXItem(id: 1, role: "AXButton", label: "Play", frame: CGRect(x: 10, y: 10, width: 40, height: 24), canPress: true),
            AXItem(id: 2, role: "AXStaticText", label: "01:24", frame: CGRect(x: 60, y: 10, width: 60, height: 20), canPress: false)
        ])
        try check(FastBurstCycleDetector.axDigest(of: timerA.ax) == FastBurstCycleDetector.axDigest(of: timerB.ax),
                  "axDigest filters out AXReadout.looksLikeTimer changes")

        // Period-3 oscillation with timer readout noise ("01:23" -> "01:28")
        var p3Detector = FastBurstCycleDetector()
        let p3A1 = Action(kind: .click, x: 100, y: 100, count: 1, button: "left")
        let p3A2 = Action(kind: .click, x: 300, y: 100, count: 1, button: "left")
        let p3A3 = Action(kind: .key, keys: ["TAB"])
        let p3States = ["State1", "State2", "State3"]
        for round in 0..<2 {
            for (idx, act) in [p3A1, p3A2, p3A3].enumerated() {
                let sec = 23 + round * 3 + idx
                let f = frame(title: "Player", items: [
                    AXItem(id: 1, role: "AXButton", label: p3States[idx], frame: CGRect(x: 10, y: 10, width: 40, height: 24), canPress: true),
                    AXItem(id: 2, role: "AXStaticText", label: "01:\(sec)", frame: CGRect(x: 60, y: 10, width: 60, height: 20), canPress: false)
                ])
                let expected = (round == 1 && idx == 2) ? 3 : 0
                let res = p3Detector.record(act, progressed: true, windowKey: FastBurstCycleDetector.windowKey(of: f), axDigest: FastBurstCycleDetector.axDigest(of: f.ax))
                try check(res == expected, "period-3 round=\(round) idx=\(idx) expected \(expected), got \(res)")
            }
        }
    }

    // MARK: - 3. ProgressGuard Multi-Spot Dead-Zone & "1111"

    private static func testProgressGuardMultiSpotAndCalculator1111() async throws {
        let pic = try Picture(try makeImage(width: 200, height: 160))
        let picChanged = try Picture(try makeImage(width: 200, height: 160, r: 220, g: 30, b: 40, gradient: false))

        // (a) "1111": 4 digit clicks with .output feedback reset same=0 without throwing
        var calcGuard = ProgressGuard()
        let click1 = Action(kind: .click, x: 250, y: 500, count: 1, button: "left")
        for step in 1...4 {
            let beforeObs = makeObs(
                windowTitle: "Calculator",
                items: [AXItem(id: 1, role: "AXButton", label: "1", frame: CGRect(x: 200, y: 360, width: 100, height: 80), canPress: true)],
                readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: String(repeating: "1", count: step - 1))],
                picture: pic
            )
            let afterObs = makeObs(
                windowTitle: "Calculator",
                items: [AXItem(id: 1, role: "AXButton", label: "1", frame: CGRect(x: 200, y: 360, width: 100, height: 80), canPress: true)],
                readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: String(repeating: "1", count: step))],
                picture: pic
            )
            try calcGuard.before(click1, in: beforeObs)
            var now = 0
            let fb = try await ActionFeedback.collect(
                before: beforeObs, action: click1, settleMS: 260, practice: false,
                nowMS: { now }, sleep: { now += $0 }, observe: { afterObs }
            )
            try check(fb.evidence == .output && fb.changed, "step \(step) confirmed as .output")
            _ = try calcGuard.accept(fb, before: beforeObs, action: click1)
        }

        // (b) Delete or "发送" click with changed==true MUST NOT reset `same`
        var sendGuard = ProgressGuard()
        let sendObsBefore = makeObs(
            windowTitle: "Chat",
            items: [AXItem(id: 1, role: "AXButton", label: "发送", frame: CGRect(x: 400, y: 400, width: 80, height: 32), canPress: true)],
            readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: "count 0")],
            picture: pic
        )
        let sendObsAfter = makeObs(
            windowTitle: "Chat",
            items: [AXItem(id: 1, role: "AXButton", label: "发送", frame: CGRect(x: 400, y: 400, width: 80, height: 32), canPress: true)],
            readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: "count 1")],
            picture: pic
        )
        let sendClick = Action(kind: .clickElement, id: 1)
        for _ in 1...3 {
            try sendGuard.before(sendClick, in: sendObsBefore)
            var now = 0
            let fb = try await ActionFeedback.collect(
                before: sendObsBefore, action: sendClick, settleMS: 260, practice: false,
                nowMS: { now }, sleep: { now += $0 }, observe: { sendObsAfter }
            )
            _ = try sendGuard.accept(fb, before: sendObsBefore, action: sendClick)
        }
        try rejects("4th repeated 发送 click must still be blocked") {
            try sendGuard.before(sendClick, in: sendObsBefore)
        }

        var delGuard = ProgressGuard()
        let delObs = makeObs(
            windowTitle: "Files",
            items: [AXItem(id: 2, role: "AXButton", label: "删除", frame: CGRect(x: 300, y: 300, width: 80, height: 32), canPress: true)],
            picture: pic
        )
        let delObsNext = makeObs(
            windowTitle: "Files",
            items: [AXItem(id: 2, role: "AXButton", label: "删除", frame: CGRect(x: 300, y: 300, width: 80, height: 32), canPress: true)],
            picture: picChanged
        )
        let delClick = Action(kind: .clickElement, id: 2)
        try delGuard.before(delClick, in: delObs)
        _ = try delGuard.observed(delObs, delObsNext, action: delClick)
        try rejects("2nd repeated 删除 click must still be blocked") {
            try delGuard.before(delClick, in: delObs)
        }

        // (c) 7 dead spots -> FIFO cap 6, uselessRepeat matches 2..7 and misses evicted spot 1, deadZoneSummary formatted
        var deadGuard = ProgressGuard()
        let obsA = makeObs(windowTitle: "Canvas", picture: pic)
        let obsB = makeObs(windowTitle: "Canvas", picture: picChanged)
        let spots = (1...7).map { i in Action(kind: .click, x: UInt16(100 * i), y: 250, count: 1, button: "left") }
        let scroll = Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -200)
        for idx in 0..<7 {
            if idx > 0 && idx % 2 == 0 {
                // An unrelated effectful scroll resets ineffective count without clearing dead spots!
                try deadGuard.before(scroll, in: obsA)
                _ = try deadGuard.observed(obsA, obsB, action: scroll)
            }
            try deadGuard.before(spots[idx], in: obsA)
            let changed = try deadGuard.observed(obsA, obsA, action: spots[idx])
            try check(!changed, "dead click #\(idx + 1) unchanged")
        }
        try check(!deadGuard.uselessRepeat(spots[0], in: obsA), "FIFO cap 6 evicted spot 1")
        for idx in 1..<7 {
            try check(deadGuard.uselessRepeat(spots[idx], in: obsA), "uselessRepeat retains spot \(idx + 1)")
        }
        let summary = deadGuard.deadZoneSummary(for: obsA) ?? ""
        try check(summary.contains("【无效落点禁区】") && summary.contains("(200,250)") && summary.contains("(700,250)") && !summary.contains("(100,250)"),
                  "deadZoneSummary formats active 2..7 dead spots: \(summary)")

        // (d) <15pt vs >=15pt coordinate radius & multi-window deadZoneSummary isolation
        var radiusGuard = ProgressGuard()
        let winA = makeObs(pid: 777, windowID: 101, windowTitle: "WinA", picture: pic)
        let winAChanged = makeObs(pid: 777, windowID: 101, windowTitle: "WinA-Scrolled", picture: pic)
        let winB = makeObs(pid: 777, windowID: 202, windowTitle: "WinB", picture: pic)
        let spotA1 = Action(kind: .click, x: 200, y: 200, count: 1, button: "left")
        let spotA1Near = Action(kind: .click, x: 214, y: 200, count: 1, button: "left") // 14pt < 15pt
        let spotA2Far = Action(kind: .click, x: 215, y: 200, count: 1, button: "left")  // 15pt >= 15pt
        try radiusGuard.before(spotA1, in: winA)
        _ = try radiusGuard.observed(winA, winA, action: spotA1)
        try check(radiusGuard.uselessRepeat(spotA1Near, in: winA) && !radiusGuard.uselessRepeat(spotA2Far, in: winA),
                  "uselessRepeat enforces <15pt vs >=15pt radius")
        try radiusGuard.before(spotA1Near, in: winA)
        _ = try radiusGuard.observed(winA, winA, action: spotA1Near)
        try radiusGuard.before(scroll, in: winA)
        _ = try radiusGuard.observed(winA, winAChanged, action: scroll)
        try radiusGuard.before(spotA2Far, in: winA)
        _ = try radiusGuard.observed(winA, winA, action: spotA2Far)
        let sumWinA = radiusGuard.deadZoneSummary(for: winA) ?? ""
        try check(sumWinA.contains("(200,200)") && sumWinA.contains("(215,200)") && !sumWinA.contains("(214,200)"),
                  "deadZoneSummary deduplicates <15pt and keeps >=15pt")
        try check(radiusGuard.deadZoneSummary(for: winB) == nil, "deadZoneSummary must not bleed WinA into WinB")
        let spotB1 = Action(kind: .click, x: 600, y: 400, count: 1, button: "left")
        try radiusGuard.before(spotB1, in: winB)
        _ = try radiusGuard.observed(winB, winB, action: spotB1)
        let sumWinA2 = radiusGuard.deadZoneSummary(for: winA) ?? ""
        let sumWinB2 = radiusGuard.deadZoneSummary(for: winB) ?? ""
        try check(!sumWinA2.contains("(600,400)") && sumWinB2.contains("(600,400)") && !sumWinB2.contains("(200,200)"),
                  "deadZoneSummary isolates dead zones per window")

        // (e) consecutiveSameRun runaway cap (12 allowed, 13th throws)
        var capGuard = ProgressGuard()
        let capBtn = AXItem(id: 1, role: "AXButton", label: "1", frame: CGRect(x: 200, y: 360, width: 100, height: 80), canPress: true)
        for s in 1...12 {
            let b = makeObs(windowTitle: "Calculator", items: [capBtn], readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: String(repeating: "1", count: s - 1))], picture: pic)
            let a = makeObs(windowTitle: "Calculator", items: [capBtn], readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: String(repeating: "1", count: s))], picture: pic)
            try capGuard.before(click1, in: b)
            var now = 0
            let fb = try await ActionFeedback.collect(before: b, action: click1, settleMS: 100, practice: false, nowMS: { now }, sleep: { now += $0 }, observe: { a })
            _ = try capGuard.accept(fb, before: b, action: click1)
        }
        let b13 = makeObs(windowTitle: "Calculator", items: [capBtn], readouts: [AXReadout(role: "AXStaticText", frame: CGRect(x: 600, y: 80, width: 200, height: 40), text: String(repeating: "1", count: 12))], picture: pic)
        try rejects("13th consecutive identical click hits consecutiveSameRun > 12 cap") {
            try capGuard.before(click1, in: b13)
        }
    }

    // MARK: - 4. PostBurstPolicy & ModelClient.reflectPostBurst

    private static func testPostBurstPolicyAndReflectThinkingOff() async throws {
        // Policy gates
        try check(!PostBurstPolicy.shouldReflectOnDone(isComplexTask: false, step: 5, inAppEffects: 3, disputedContinuation: false, doneAudits: 0),
                  "shouldReflectOnDone false at step 5 when simple & resolved")
        try check(PostBurstPolicy.shouldReflectOnDone(isComplexTask: false, step: 5, inAppEffects: 3, disputedContinuation: false, doneAudits: 0, hasUnresolvedChecklist: true),
                  "shouldReflectOnDone true when hasUnresolvedChecklist == true")
        try check(!PostBurstPolicy.shouldReflectMidTask(cycleLength: 0, ineffective: 1, burstSteps: 10, lastShellExitCode: 1),
                  "shouldReflectMidTask ignores burstSteps==10 and shell exit!=0 when cycle==0 && ineffective==1")
        try check(PostBurstPolicy.shouldReflectMidTask(cycleLength: 1, ineffective: 0, burstSteps: 2, lastShellExitCode: 0) &&
                  PostBurstPolicy.shouldReflectMidTask(cycleLength: 0, ineffective: 2, burstSteps: 2, lastShellExitCode: 0),
                  "shouldReflectMidTask triggers on cycleLength>0 or ineffective>=2")
        try check(PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: true, ineffective: 0, cycleLength: 0, driftNeedsRefocus: false, hasUnresolvedChecklist: false),
                  "shouldExpandBudgetLocally true when healthy")
        try check(PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: true, ineffective: 0, cycleLength: 0, driftNeedsRefocus: true, hasUnresolvedChecklist: false) &&
                  PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: true, ineffective: 0, cycleLength: 0, driftNeedsRefocus: false, hasUnresolvedChecklist: true),
                  "shouldExpandBudgetLocally allows healthy progress even with drift or unresolved checklist")
        try check(!PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: false, ineffective: 0, cycleLength: 0, driftNeedsRefocus: false, hasUnresolvedChecklist: false) &&
                  !PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: true, ineffective: 0, cycleLength: 1, driftNeedsRefocus: false, hasUnresolvedChecklist: false) &&
                  !PostBurstPolicy.shouldExpandBudgetLocally(verifiedProgressInBurst: true, ineffective: 1, cycleLength: 0, driftNeedsRefocus: false, hasUnresolvedChecklist: false),
                  "shouldExpandBudgetLocally false on no-progress/cycle/ineffective")

        let builtPromptDone = PostBurstReflection.buildPrompt(
            goal: "导出视频", step: 5, stepBudget: 20, inAppEffects: 3, appName: "Editor", windowTitle: "Timeline",
            reason: "done_audit", doneClaim: "已导出", checklistContext: "待核对", recentHistory: ["第1步：点击导出"]
        )
        let builtPromptMid = PostBurstReflection.buildPrompt(
            goal: "导出视频", step: 5, stepBudget: 20, inAppEffects: 3, appName: "Editor", windowTitle: "Timeline",
            reason: "cycle_detected", doneClaim: nil, checklistContext: "待核对", recentHistory: ["第1步：点击导出"]
        )
        try check(builtPromptDone.contains("导出视频") && builtPromptDone.contains("已导出") &&
                  builtPromptDone.contains("待核对") && builtPromptDone.contains("第1步：点击导出") &&
                  builtPromptMid.contains("cycle_detected"),
                  "PostBurstReflection.buildPrompt formats doneClaim and mid-task reason context")
        let vetoNote = PostBurstPolicy.vetoHistoryNote(doneAudits: 1, defectText: "缺少片尾", nextActionPlan: "补片尾", shellCommand: "ls")
        try check(vetoNote.contains("1/1") && vetoNote.contains("缺少片尾") && vetoNote.contains("补片尾") && vetoNote.contains("`ls`"),
                  "PostBurstPolicy.vetoHistoryNote formats veto details")

        // Loopback test: reflectPostBurst with thinking == .off vs thinking == .medium
        let server = try LoopbackHTTPServer { reqIdx, _ in
            if reqIdx == 0 {
                // Simulate length-truncated reasoning when thinking == .off -> must NOT send thinkRescue!
                let sse = "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"trunc\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n"
                return .init(contentType: "text/event-stream", body: Data(sse.utf8))
            } else {
                let reflectJSON = #"{"task_completed":true,"should_continue":false,"progress_made":true,"goal_progress_pct":100,"verified_evidence":"ok","missing_or_defect":"","next_action_plan":"","prefer_shortcuts":false,"need_more_steps":false}"#
                let chunk = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": reflectJSON], "finish_reason": "stop"]]])
                let sse = Data("data: ".utf8) + chunk + Data("\n\ndata: [DONE]\n\n".utf8)
                return .init(contentType: "text/event-stream", body: sse)
            }
        }
        defer { server.close() }

        let obs = makeObs(picture: try Picture(try makeImage(width: 120, height: 90)))
        let client = ModelClient()

        var offPrefs = Preferences()
        offPrefs.activeProvider = ProviderPreset(
            id: "reflect-off", name: "Off", baseURL: server.baseURL, apiProtocol: .chat,
            model: "qwen3.5-plus", useToolCalls: true, thinking: .off, builtIn: false,
            capabilities: ProviderCapabilities(supportsThinking: false, thinkingParameterStyle: .enableThinking)
        )
        let offRes = try await client.reflectPostBurst(provider: Provider(offPrefs, token: "k"), prompt: "check", frame: obs)
        try check(offRes.reflection == nil, "truncated reflection without thinking support yields nil")
        try check(server.requests.count == 1, "supportsThinking == false sends NO thinkRescue second request (got \(server.requests.count))")
        let req0 = server.requests[0].bodyJSON
        try check(req0["max_tokens"] as? Int == 1024 && req0["enable_thinking"] == nil && req0["reasoning_effort"] == nil,
                  "reflectPostBurst with supportsThinking == false sends max_tokens=1024 and omits thinking fields")

        var medPrefs = Preferences()
        medPrefs.activeProvider = ProviderPreset(
            id: "reflect-med", name: "Med", baseURL: server.baseURL, apiProtocol: .chat,
            model: "qwen3.5-plus", useToolCalls: true, thinking: .off, builtIn: false
        )
        let medRes = try await client.reflectPostBurst(provider: Provider(medPrefs, token: "k"), prompt: "check", frame: obs)
        try check(medRes.reflection?.taskCompleted == true && server.requests.count == 2, "on-demand reflect upgrades fast thinking == .off to .low when supported")
        try check(server.requests[1].bodyJSON["max_tokens"] as? Int == 4096 && (server.requests[1].bodyJSON["enable_thinking"] as? Bool) == true,
                  "on-demand low-think reflect enables thinking with max_tokens=4096")
    }

    // MARK: - 5. Connection: Defaults, Capabilities, RequestBudgetGate, 429, warmUp & Volces Plan 401

    private static func testConnectionBudgetGate429CapabilitiesWarmUpAndVolcesPlan() async throws {
        // 5a. Factory defaults & dualBrainEnabled == false
        let defaults = Preferences()
        try check(!defaults.dualBrainEnabled && ProviderPreset.defaults.count == 1 && !ProviderPreset.defaults[0].builtIn && ProviderPreset.defaults[0].baseURL.isEmpty,
                  "Preferences().dualBrainEnabled == false and ProviderPreset.defaults keeps 1 blank custom entry")

        // 5b. Capabilities: kimi-k3* fixedTemperature == 0.6 across all paths; minimax-m4 omits thinking under .off; volces.com prefersChatCompletions
        try check(Preferences.prefersChatCompletions("https://ark.cn-beijing.volces.com/api/v3"),
                  "volces.com prefersChatCompletions == true")

        let capServer = try LoopbackHTTPServer { _, req in
            if req.path.hasSuffix("/responses") {
                let obj: [String: Any] = [
                    "id": "resp-1", "status": "completed",
                    "output": [["type": "message", "status": "completed", "content": [["type": "output_text", "text": #"{"ok":true}"#]]]]
                ]
                return .init(body: try! JSONSerialization.data(withJSONObject: obj))
            }
            let chatObj: [String: Any] = [
                "choices": [[
                    "message": ["tool_calls": [["index": 0, "id": "c1", "function": ["name": "operate", "arguments": #"{"kind":"wait","ms":100}"#]]]],
                    "finish_reason": "tool_calls"
                ]]
            ]
            return .init(body: try! JSONSerialization.data(withJSONObject: chatObj))
        }
        defer { capServer.close() }

        let client = ModelClient()
        var kimiChat = Preferences()
        kimiChat.activeProvider = ProviderPreset(id: "k-chat", name: "Kimi", baseURL: capServer.baseURL, apiProtocol: .chat, model: "kimi-k3-vision", useToolCalls: true, thinking: .off)
        let kimiProvider = try Provider(kimiChat, token: "tok")
        _ = try await client.next(provider: kimiProvider, input: "go", image: nil)
        _ = try await client.arbitrateParked(provider: kimiProvider, prompt: "arb", image: Data([0xFF, 0xD8, 0xFF, 0xD9]))

        var kimiResp = kimiChat
        kimiResp.activeProvider.apiProtocol = .responses
        _ = try await client.completeStructuredText(provider: Provider(kimiResp, token: "tok"), systemPrompt: "s", userPrompt: "u", image: nil, priority: .foreground)

        let obs = makeObs(picture: try Picture(try makeImage(width: 100, height: 80)))
        var kimiReflect = kimiChat
        kimiReflect.activeProvider.thinking = .medium
        // For rescue path check, also verify buildThinkRescueRequest via a length-truncated chat turn:
        let rescueServer = try LoopbackHTTPServer { idx, _ in
            if idx == 0 {
                return .init(contentType: "text/event-stream", body: Data("data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"think\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n".utf8))
            }
            return .init(contentType: "text/event-stream", body: Data("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"wait\\\",\\\"ms\\\":100}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n".utf8))
        }
        defer { rescueServer.close() }
        var kimiRescuePrefs = kimiChat
        kimiRescuePrefs.activeProvider.baseURL = rescueServer.baseURL
        kimiRescuePrefs.activeProvider.thinking = .medium
        _ = try await client.planStreaming(provider: Provider(kimiRescuePrefs, token: "tok"), goal: "test", frame: obs, history: [], apps: []) { _ in }

        for (i, req) in capServer.requests.enumerated() {
            try check((req.bodyJSON["temperature"] as? Double) == 0.6, "kimi-k3* request #\(i) enforces temperature == 0.6")
        }
        try check(rescueServer.requests.count == 2 &&
                  (rescueServer.requests[0].bodyJSON["temperature"] as? Double) == 0.6 &&
                  (rescueServer.requests[1].bodyJSON["temperature"] as? Double) == 0.6,
                  "kimi-k3* initial + thinkRescue both enforce temperature == 0.6")

        var minimaxPrefs = Preferences()
        minimaxPrefs.activeProvider = ProviderPreset(id: "mm", name: "MiniMax", baseURL: capServer.baseURL, apiProtocol: .chat, model: "minimax-m4", useToolCalls: true, thinking: .off)
        let mmChatReq = try client.request(provider: Provider(minimaxPrefs, token: "tok"), input: "hi", image: nil)
        let mmChatJSON = try JSONSerialization.jsonObject(with: mmChatReq.httpBody!) as! [String: Any]
        try check(mmChatJSON["thinking"] == nil && mmChatJSON["enable_thinking"] == nil && mmChatJSON["reasoning"] == nil,
                  "minimax-m4 Chat omits thinking fields under .off")
        minimaxPrefs.activeProvider.apiProtocol = .responses
        let mmRespReq = try client.request(provider: Provider(minimaxPrefs, token: "tok"), input: "hi", image: nil)
        let mmRespJSON = try JSONSerialization.jsonObject(with: mmRespReq.httpBody!) as! [String: Any]
        try check(mmRespJSON["thinking"] == nil && mmRespJSON["enable_thinking"] == nil && mmRespJSON["reasoning"] == nil,
                  "minimax-m4 Responses omits thinking fields under .off")

        // 5c. RequestBudgetGate: foreground preemption, quiet-window cancellation, 429 retry counts & 120s cooldown
        let gateServer = try LoopbackHTTPServer { reqIdx, req in
            if req.path.hasSuffix("/chat/completions") {
                if (req.bodyJSON["model"] as? String) == "bg-slow" {
                    // Delay long enough for foreground to cancel it immediately
                    return .init(body: Data("{\"choices\":[{\"message\":{\"content\":\"slow\"},\"finish_reason\":\"stop\"}]}".utf8), delayMs: 600)
                }
                if (req.bodyJSON["model"] as? String) == "rate-limited" {
                    return .init(status: "429 Too Many Requests", extraHeaders: ["Retry-After": "0"], body: Data("{}".utf8))
                }
                let chatObj: [String: Any] = [
                    "choices": [["message": ["content": "{\"ok\":true}", "tool_calls": [["index": 0, "id": "fg-\(reqIdx)", "function": ["name": "operate", "arguments": #"{"kind":"wait","ms":50}"#]]]], "finish_reason": "tool_calls"]]
                ]
                return .init(body: try! JSONSerialization.data(withJSONObject: chatObj))
            }
            return .init(status: "404 Not Found")
        }
        defer { gateServer.close() }

        let gateClient = ModelClient()
        var fgPrefs = Preferences()
        fgPrefs.activeProvider = ProviderPreset(id: "fg", name: "FG", baseURL: gateServer.baseURL, apiProtocol: .chat, model: "fg-fast", useToolCalls: true, thinking: .off)
        let fgProvider = try Provider(fgPrefs, token: "tok")

        var bgPrefs = fgPrefs
        bgPrefs.activeProvider.model = "bg-slow"
        let bgProvider = try Provider(bgPrefs, token: "tok")

        func isCancellationError(_ error: Error) -> Bool {
            if error is CancellationError { return true }
            if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
            let ns = error as NSError
            return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
        }

        // Foreground executes immediately and cancels in-flight background task
        let bgTask = Task {
            try await gateClient.completeStructuredText(provider: bgProvider, systemPrompt: "s", userPrompt: "u", image: nil, priority: .background, globalQuiet: true)
        }
        try await Task.sleep(for: .milliseconds(40))
        let fgStart = ContinuousClock.now
        _ = try await gateClient.next(provider: fgProvider, input: "fg", image: nil)
        let fgElapsed = fgStart.duration(to: .now)
        try check(fgElapsed < .milliseconds(500), "foreground runs at 0ms gate wait without waiting for slow background")
        var bgCancelled = false
        do { _ = try await bgTask.value } catch { bgCancelled = isCancellationError(error) }
        try check(bgCancelled, "foreground immediately cancels in-flight background request")

        // Mixed-case scheme + trailing-slash normalization: "HTTP://127.0.0.1:<port>/v1/" matches "http://127.0.0.1:<port>/v1" even with globalQuiet: false
        var bgNormPrefs = bgPrefs
        bgNormPrefs.activeProvider.baseURL = "HTTP://127.0.0.1:\(gateServer.port)/v1/"
        let bgNormProvider = try Provider(bgNormPrefs, token: "tok")
        let normBgTask = Task {
            try await gateClient.completeStructuredText(provider: bgNormProvider, systemPrompt: "s", userPrompt: "u", image: nil, priority: .background, globalQuiet: false)
        }
        try await Task.sleep(for: .milliseconds(40))
        _ = try await gateClient.next(provider: fgProvider, input: "fg-norm", image: nil)
        var normBgCancelled = false
        do { _ = try await normBgTask.value } catch { normBgCancelled = isCancellationError(error) }
        try check(normBgCancelled, "mixed-case/trailing-slash background endpoint is cancelled by normalized foreground endpoint with globalQuiet:false")

        // Quiet window (1.5s after foreground ends): immediate background call holds in quiet window and is cancelled by next foreground
        let quietCheckCountBefore = gateServer.requests.count
        let quietBgTask = Task {
            try await gateClient.completeStructuredText(provider: bgProvider, systemPrompt: "s", userPrompt: "u", image: nil, priority: .background, globalQuiet: true)
        }
        try await Task.sleep(for: .milliseconds(60))
        try check(gateServer.requests.count == quietCheckCountBefore, "background waits in 1.5s quiet window after foreground end")
        _ = try await gateClient.next(provider: fgProvider, input: "fg2", image: nil)
        var quietBgCancelled = false
        do { _ = try await quietBgTask.value } catch { quietBgCancelled = isCancellationError(error) }
        try check(quietBgCancelled, "new foreground cancels background waiting in quiet window")

        // 429 behavior: foreground retries (1 + 2 = 3 calls); reflectPostBurst & background perform 0 retries (1 call), and cooldown blocks next background with 0 HTTP calls
        let rlClient = ModelClient()
        var rlPrefs = Preferences()
        rlPrefs.activeProvider = ProviderPreset(id: "rl", name: "RL", baseURL: gateServer.baseURL, apiProtocol: .chat, model: "rate-limited", useToolCalls: true, thinking: .off)
        let rlProvider = try Provider(rlPrefs, token: "tok")

        let countBeforeFG429 = gateServer.requests.count
        var fgSaw429 = false
        do {
            _ = try await rlClient.next(provider: rlProvider, input: "429", image: nil)
        } catch is RateLimitError {
            fgSaw429 = true
        }
        let fg429Calls = gateServer.requests.count - countBeforeFG429
        try check(fgSaw429 && fg429Calls == 3, "foreground HTTP 429 retries twice (3 total calls, got \(fg429Calls)) and throws RateLimitError")

        let countBeforeReflect429 = gateServer.requests.count
        var reflectSaw429 = false
        do {
            _ = try await rlClient.reflectPostBurst(provider: rlProvider, prompt: "check", frame: obs)
        } catch is RateLimitError {
            reflectSaw429 = true
        }
        let reflect429Calls = gateServer.requests.count - countBeforeReflect429
        try check(reflectSaw429 && reflect429Calls == 1, "reflectPostBurst performs 0 retries on 429 (1 call, got \(reflect429Calls))")

        // Because rlClient recorded 429 cooldown for gateServer.baseURL, immediate background call is blocked at 0 HTTP calls!
        let countBeforeCooldownBG = gateServer.requests.count
        var cooldownSaw429 = false
        do {
            _ = try await rlClient.completeStructuredText(provider: rlProvider, systemPrompt: "s", userPrompt: "u", image: nil, priority: .background)
        } catch is RateLimitError {
            cooldownSaw429 = true
        }
        try check(cooldownSaw429 && gateServer.requests.count == countBeforeCooldownBG,
                  "post-429 120s cooldown blocks background immediately with 0 HTTP requests")

        var rlNormPrefs = rlPrefs
        rlNormPrefs.activeProvider.baseURL = "HTTP://127.0.0.1:\(gateServer.port)/v1/"
        var normCooldownSaw429 = false
        do {
            _ = try await rlClient.completeStructuredText(provider: try Provider(rlNormPrefs, token: "tok"), systemPrompt: "s", userPrompt: "u", image: nil, priority: .background, globalQuiet: false)
        } catch is RateLimitError {
            normCooldownSaw429 = true
        }
        try check(normCooldownSaw429 && gateServer.requests.count == countBeforeCooldownBG,
                  "post-429 cooldown also blocks mixed-case/trailing-slash normalized endpoint with 0 HTTP calls")

        // Background 429 on a fresh client performs 0 retries (1 HTTP call)
        let bgRLClient = ModelClient()
        let countBeforeBG429 = gateServer.requests.count
        var bgSaw429 = false
        do {
            _ = try await bgRLClient.completeStructuredText(provider: rlProvider, systemPrompt: "s", userPrompt: "u", image: nil, priority: .background)
        } catch is RateLimitError {
            bgSaw429 = true
        }
        try check(bgSaw429 && (gateServer.requests.count - countBeforeBG429) == 1,
                  "background HTTP 429 performs 0 retries (1 call)")

        // 5d. ModelClient.warmUp: skips /plan/ and negative-caches 401 on /models
        let warmServer = try LoopbackHTTPServer { _, _ in
            .init(status: "401 Unauthorized", body: Data("{\"error\":\"unauthorized\"}".utf8))
        }
        defer { warmServer.close() }
        let warmClient = ModelClient()
        var planWarmPrefs = Preferences()
        planWarmPrefs.activeProvider = ProviderPreset(id: "plan", name: "Plan", baseURL: "http://127.0.0.1:\(warmServer.port)/volces.com/api/plan/v3", apiProtocol: .chat, model: "doubao-seed-2.0-pro")
        await warmClient.warmUp(provider: try Provider(planWarmPrefs, token: "k"))
        try check(warmServer.requests.isEmpty, "warmUp skips /plan/ endpoints with 0 HTTP calls")

        var stdWarmPrefs = Preferences()
        stdWarmPrefs.activeProvider = ProviderPreset(id: "std", name: "Std", baseURL: warmServer.baseURL, apiProtocol: .chat, model: "m")
        await warmClient.warmUp(provider: try Provider(stdWarmPrefs, token: "k"))
        await warmClient.warmUp(provider: try Provider(stdWarmPrefs, token: "k"))
        try check(warmServer.requests.count == 1, "warmUp negative-caches 401 on /models across repeated calls (got \(warmServer.requests.count))")

        // 5e. Volces Plan 401 CatalogError + ModelConfigViewModel.quickPickModels
        let volcesPlanURL = "http://127.0.0.1:\(warmServer.port)/volces.com/api/plan/v3"
        try check(ModelCatalogClient.isVolcesPlanURL("https://ark.cn-beijing.volces.com/api/plan/v3") &&
                  !ModelCatalogClient.isVolcesPlanURL("https://ark.cn-beijing.volces.com/api/v3"),
                  "isVolcesPlanURL detects /plan endpoints accurately")
        var caughtVolces401 = false
        do {
            _ = try await ModelCatalogClient.fetch(baseURL: volcesPlanURL, key: "k")
        } catch let err as ModelCatalogClient.CatalogError {
            caughtVolces401 = (err == .authRejected(status: 401, volcesPlan: true))
        }
        try check(caughtVolces401, "Volces Plan 401 throws CatalogError.authRejected(status: 401, volcesPlan: true)")

        let vm = ModelConfigViewModel()
        vm.form.activeProvider.baseURL = volcesPlanURL
        vm.apiKeyInput = "k"
        vm.fetchCatalog(.primary)
        let deadline = ContinuousClock.now + .seconds(2)
        while vm.fetchingModels && .now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(vm.quickPickModels == ModelCatalogClient.volcesPlanQuickPickModels &&
                  vm.catalogStatus.contains("Volces Plan"),
                  "ModelConfigViewModel populates quickPickModels on Volces Plan 401")
        vm.applyQuickPickModel(vm.quickPickModels[0], for: .primary)
        try check(vm.form.model == ModelCatalogClient.volcesPlanQuickPickModels[0].id,
                  "applyQuickPickModel sets selected model")

        // 5f. incrementalKVContext preserves 【无效落点禁区】
        let kvStep2 = SharedVisionKVSession()
        let kvServer = try LoopbackHTTPServer { _, _ in
            .init(contentType: "text/event-stream", body: Data("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"k1\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"wait\\\",\\\"ms\\\":100}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n".utf8))
        }
        defer { kvServer.close() }
        var kvPrefs = Preferences()
        kvPrefs.activeProvider = ProviderPreset(id: "kv", name: "KV", baseURL: kvServer.baseURL, apiProtocol: .chat, model: "qwen4-35b-a3b", useToolCalls: true, thinking: .off)
        let kvSig = SharedVisionKVSession.Signature(endpoint: kvPrefs.activeEndpoint, model: kvPrefs.model, apiProtocol: .chat, guideMode: false, useToolCalls: true, speakWhileExecuting: false, withElements: true)
        _ = kvStep2.ensureSystemPrompt("sys", signature: kvSig)
        kvStep2.commitTurn(userText: "u1", image: nil, previousImage: nil, assistantReply: "a1")
        let kvRes = try await client.planStreamingWithReply(
            provider: Provider(kvPrefs, token: "k"),
            goal: "点击目标",
            frame: obs,
            kvSession: kvStep2,
            history: ["第1步：点击旧位置", "【无效落点禁区】本窗口以下坐标已验证点击无效，严禁再次点击：(250,300)"],
            apps: []
        ) { _ in }
        try check(kvRes.userPrompt.contains("【无效落点禁区】"),
                  "incrementalKVContext preserves 【无效落点禁区】 anchor in follow-up turns")
    }

    // MARK: - 6. Dual-Channel routerOnly, Negation Guard, Peer Stall, Idle Drain & BusyInterruptionRouter

    private static func testDualChannelRouterOnlyNegationPeerStallIdleDrainAndBusyRouter() async throws {
        // 6a. WebRTCReservationPool.sessionConfig allowDirectGUI: false vs true
        let routerOnlyCfg = WebRTCReservationPool.sessionConfig(
            guideMode: false, voiceReply: false, apps: ["Finder"], route: .liveTools, allowDirectGUI: false
        )
        let routerOnlyNames = Set((routerOnlyCfg["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? [])
        for banned in ["locate_click", "perform_action", "finish_task", "observe_again"] {
            try check(!routerOnlyNames.contains(banned), "allowDirectGUI:false omits \(banned)")
        }
        try check(routerOnlyNames.contains("delegate_task") && routerOnlyNames.contains("steer_task") && routerOnlyNames.contains("answer_user"),
                  "allowDirectGUI:false retains delegation and conversational tools")
        let routerOnlyInstructions = routerOnlyCfg["instructions"] as? String ?? ""
        try check(routerOnlyInstructions.contains("routerOnly"), "allowDirectGUI:false includes routerOnly directive")

        let defaultCfg = WebRTCReservationPool.sessionConfig(
            guideMode: false, voiceReply: false, apps: ["Finder"], route: .liveTools
        )
        let defaultNames = Set((defaultCfg["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? [])
        try check(defaultNames == Set(LiveDecision.Kind.allCases.map(\.rawValue)),
                  "default allowDirectGUI:true keeps all LiveDecision tools")

        // 6b. SkydiveRealtimeCoordinator.isExplicitCorrectionPartial
        for rejected in ["不是这个问题", "不要太快", "不用谢", "不对吧？", "不是那个意思", "不是这样", "不对劲"] {
            try check(!SkydiveRealtimeCoordinator.isExplicitCorrectionPartial(rejected),
                      "isExplicitCorrectionPartial rejects negation/question: \(rejected)")
        }
        for accepted in ["说错了改搜", "不对，点右边", "改成第10集", "不是这个", "别点发送"] {
            try check(SkydiveRealtimeCoordinator.isExplicitCorrectionPartial(accepted),
                      "isExplicitCorrectionPartial accepts explicit correction: \(accepted)")
        }

        // 6c. SkydiveWebRTCPeer.lastInboundEventAt & isInboundStalled
        let peer = try SkydiveWebRTCPeer(
            endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            model: "qwen3.8-omni-flash-realtime",
            videoDirection: .sendOnly
        )
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        try check(peer.lastInboundEventAt == nil && !peer.isInboundStalled(maxIdleSeconds: 45, now: t0),
                  "new peer before connect has nil lastInboundEventAt and is not stalled")
        peer.recordInboundEventForTesting(at: t0)
        try check(peer.lastInboundEventAt == t0 &&
                  !peer.isInboundStalled(maxIdleSeconds: 45, now: t0.addingTimeInterval(44)) &&
                  peer.isInboundStalled(maxIdleSeconds: 45, now: t0.addingTimeInterval(46)),
                  "isInboundStalled tracks lastInboundEventAt threshold accurately")
        peer.close()
        try check(!peer.isInboundStalled(maxIdleSeconds: 45, now: t0.addingTimeInterval(100)),
                  "closed peer never reports stalled")

        // 6c-bis. WebRTCReservationPool TTL auto-close reaper (deterministic 50ms TTL)
        let ttlPeer = try SkydiveWebRTCPeer(
            endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            model: "qwen3.8-omni-flash-realtime",
            videoDirection: .sendOnly
        )
        let ttlPool = WebRTCReservationPool(ttlSeconds: 0.05)
        await ttlPool.reservePeerForTesting(ttlPeer)
        let hasReservedInitially = await ttlPool.hasReservedForTesting
        try check(hasReservedInitially, "reservePeerForTesting marks reservation active")
        let ttlDeadline = ContinuousClock.now + .milliseconds(500)
        while await ttlPool.hasReservedForTesting && .now < ttlDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let hasReservedAfterTTL = await ttlPool.hasReservedForTesting
        try check(!hasReservedAfterTTL, "WebRTCReservationPool TTL reaper auto-closes unclaimed reservation")

        // 6d. RealtimeVideoPlanner maxUnusedRenewals == 3 (deterministic 20ms TTL) & setIdleKeepAliveEnabled(false)
        try check(RealtimeVideoPlanner.maxUnusedRenewals == 3, "maxUnusedRenewals == 3")
        let ttlRecorder = SocketRecorder()
        let ttlPlanner = RealtimeVideoPlanner(openSocket: { _ in
            let s = MockRealtimeSocket()
            ttlRecorder.append(s)
            return s
        }, warmTTLSeconds: 0.02)
        var rtPrefs = Preferences()
        rtPrefs.activeProvider = ProviderPreset(
            id: "rt-idle", name: "RT", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .realtime, model: "qwen3.8-omni-flash-realtime", useToolCalls: true, thinking: .off
        )
        let rtProvider = try Provider(rtPrefs, token: "k")
        await ttlPlanner.warmUp(provider: rtProvider)
        let renewalDeadline = ContinuousClock.now + .seconds(1)
        while .now < renewalDeadline {
            let count = await ttlPlanner.unusedRenewalCountForTesting
            let pending = await ttlPlanner.hasPendingRenewalForTesting
            if count == 3 && !pending { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(40))
        let finalUnusedCount = await ttlPlanner.unusedRenewalCountForTesting
        let finalPending = await ttlPlanner.hasPendingRenewalForTesting
        try check(finalUnusedCount == 3 && !finalPending && ttlRecorder.count == 4,
                  "RealtimeVideoPlanner caps unused renewals at 3 (count=\(finalUnusedCount), sockets=\(ttlRecorder.count), pending=\(finalPending))")
        await ttlPlanner.resetSession(discardStandby: true)

        let recorder = SocketRecorder()
        let planner = RealtimeVideoPlanner { _ in
            let s = MockRealtimeSocket()
            recorder.append(s)
            return s
        }
        await planner.warmUp(provider: rtProvider)
        let hasPending1 = await planner.hasPendingRenewalForTesting
        let unused1 = await planner.unusedRenewalCountForTesting
        try check(recorder.count == 1 && hasPending1 && unused1 == 0,
                  "warmUp opens standby socket and schedules renewal")
        await planner.setIdleKeepAliveEnabled(false)
        let hasPendingAfterDisable = await planner.hasPendingRenewalForTesting
        try check(recorder.socket(at: 0).wasClosed && !hasPendingAfterDisable,
                  "setIdleKeepAliveEnabled(false) closes warm socket and cancels pending renewal")
        await planner.warmUp(provider: rtProvider)
        try check(recorder.count == 1,
                  "warmUp is blocked when idleKeepAliveEnabled == false")
        await planner.setIdleKeepAliveEnabled(true)
        await planner.warmUp(provider: rtProvider)
        try check(recorder.count == 2,
                  "setIdleKeepAliveEnabled(true) re-enables warmUp")
        await planner.resetSession(discardStandby: true)

        // 6e. BusyInterruptionRouter 3-tier routing
        try check(BusyInterruptionRouter.route(utterance: "停一下", plannerInFlight: true, activeGoal: "剪辑", executedSteps: 2) == .hardStop,
                  "Tier 1 hardStop")
        if case .optimisticPreemptiveReplan(let merged) = BusyInterruptionRouter.route(utterance: "换第二段素材", plannerInFlight: true, activeGoal: "剪辑", executedSteps: 3) {
            try check(merged.contains("换第二段素材") && merged.contains("3 步"), "Tier 2 urgent steer replan preserves context")
        } else {
            throw Failure.failed("expected optimisticPreemptiveReplan for 换第二段素材")
        }
        for nonUrgent in ["现在第几集了？", "不是那个意思", "它自己知道", "画面真不错"] {
            try check(BusyInterruptionRouter.route(utterance: nonUrgent, plannerInFlight: true, activeGoal: "播剧", executedSteps: 2) == .nonUrgentWhilePlanning,
                      "Tier 2 non-urgent while planning: \(nonUrgent)")
        }
        try check(BusyInterruptionRouter.route(utterance: "现在第几集了？", plannerInFlight: false, activeGoal: "播剧", executedSteps: 2) == .parkedArbitration,
                  "Tier 3 parkedArbitration when planner not in flight")
    }

    // MARK: - 7. ActionBatch CB2 windowTitle & ModelConfigViewModel.reusePrimaryKeyForSpeech

    private static func testActionBatchWindowTitleAndSpeechKeyReuse() async throws {
        // 7a. ActionBatch CB2 windowTitle check
        let pic = try Picture(try makeImage(width: 120, height: 90))
        let f1 = makeObs(
            pid: 555,
            bundle: "com.test.Batch",
            windowID: 88,
            windowTitle: "Doc A",
            focusedRole: "AXTextField",
            items: [AXItem(id: 1, role: "AXTextField", label: "Input", frame: CGRect(x: 100, y: 100, width: 300, height: 32), canPress: true)],
            picture: pic
        )
        let fSameTitle = makeObs(
            pid: 555,
            bundle: "com.test.Batch",
            windowID: 88,
            windowTitle: "Doc A",
            focusedRole: "AXTextField",
            items: [AXItem(id: 1, role: "AXTextField", label: "Input", frame: CGRect(x: 100, y: 100, width: 300, height: 32), canPress: true)],
            picture: pic
        )
        let fChangedTitle = makeObs(
            pid: 555,
            bundle: "com.test.Batch",
            windowID: 88,
            windowTitle: "Doc B",
            focusedRole: "AXTextField",
            items: [AXItem(id: 1, role: "AXTextField", label: "Input", frame: CGRect(x: 100, y: 100, width: 300, height: 32), canPress: true)],
            picture: pic
        )

        let acts = [Action(kind: .text, text: "hello"), Action(kind: .key, keys: ["RETURN"])]
        guard var batchA = ActionBatch(actions: acts, in: f1, gateGeneration: 10),
              var batchB = ActionBatch(actions: acts, in: f1, gateGeneration: 10) else {
            throw Failure.failed("failed to construct ActionBatch")
        }
        let picAfter = try Picture(try makeImage(width: 120, height: 90, r: 90, g: 180, b: 90))
        let f1Edited = makeObs(
            pid: 555,
            bundle: "com.test.Batch",
            windowID: 88,
            windowTitle: "Doc A",
            focusedRole: "AXTextField",
            items: [AXItem(id: 1, role: "AXTextField", label: "Input", frame: CGRect(x: 100, y: 100, width: 300, height: 32), canPress: true)],
            picture: picAfter
        )
        var now = 0
        let fbEditor = try await ActionFeedback.collect(
            before: f1, action: acts[0], settleMS: 100, practice: false,
            nowMS: { now }, sleep: { now += $0 }, observe: { f1Edited }
        )
        batchA.observed(fbEditor, action: acts[0])
        batchB.observed(fbEditor, action: acts[0])

        try check(batchA.next(in: fSameTitle, currentGateGeneration: 10, secureEventInput: false) == acts[1],
                  "ActionBatch advances when windowTitle matches")
        try check(batchB.next(in: fChangedTitle, currentGateGeneration: 10, secureEventInput: false) == nil && batchB.isEmpty,
                  "ActionBatch CB2 invalidates when windowTitle changes despite identical pid/windowID/bundle/windowBounds")

        // 7b. ModelConfigViewModel.reusePrimaryKeyForSpeech & Vault.speechKey precedence
        let tmpRoot = URL(fileURLWithPath: ".build/wave1-vault-\(UUID().uuidString)", isDirectory: true)
        defer {
            Vault.setDirectoryForTesting(nil)
            try? FileManager.default.removeItem(at: tmpRoot)
        }
        let vaultDir = tmpRoot.appendingPathComponent("vault", isDirectory: true)
        Vault.setDirectoryForTesting(vaultDir)

        let ep = "https://api.example.com/v1"
        try Vault.put("sk-primary-111111", for: ep)
        try Vault.putSpeechKey("sk-speech-222222", for: ep)
        try check(Vault.hasDedicatedSpeechKey(ep) && (try Vault.speechKey(for: ep)) == "sk-speech-222222",
                  "Vault.speechKey keeps speech| precedence over primary key")

        let state = Session(directory: tmpRoot, ephemeral: true, client: StubPlanner(), resolveProvider: { try Provider($0, token: "k") })
        let vm = ModelConfigViewModel()
        vm.speechKeyInput = "unsaved-speech"
        let prevToken = vm.keyRefreshToken
        vm.reusePrimaryKeyForSpeech(endpoint: ep, in: state)
        try check(!Vault.hasDedicatedSpeechKey(ep) &&
                  (try Vault.key(for: ep)) == "sk-primary-111111" &&
                  (try Vault.speechKey(for: ep)) == "sk-primary-111111" &&
                  vm.speechKeyInput.isEmpty &&
                  vm.keyRefreshToken == prevToken + 1 &&
                  vm.feedback?.isPositive == true,
                  "reusePrimaryKeyForSpeech clears only speech| and falls back to primary key")
    }
}
