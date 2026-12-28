import CoreGraphics
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

/// Wave 3 (v0.6.2) offline & loopback acceptance suite:
/// 1. 14px ViT-aligned capture dimensions (limit >= 640) & <640 even fallback
/// 2. Universal CoordinateSpace preservation, zero self-contradiction in pixel-mode prompts/history/deadZones/drawings
/// 3. Shared-KV on-demand low-think reflection (.off -> .low, annotatedImage, KV Message 0 byte parity, HTTP 400/422 fallback, HTTP 404 non-retry, incrementalKVContext retention)
/// 4. ActionBatch single-click invariant & anti-blind-confirmation prompt rule
/// 5. 15-second Repeat-Scroll parser (`ScrollRequest.parseRepeat`, edge cases, `RecentScrollMemory.clear()`)
/// 6. `AudioInputGuard` & `AudioInputGuardPolicy` (screen-lock auto-mute, 1.25s typing gate, active-speech exemption, synthetic keystroke handling)
enum LiveWave3Tests {
    private static func check(_ ok: Bool, _ msg: String) throws {
        if !ok { throw DiveError("LiveWave3Tests failed: \(msg)") }
    }

    private static func makeImage(width: Int, height: Int, seed: UInt8 = 100) -> CGImage {
        var px = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                px[i] = UInt8((Int(seed) + x * 3 + y) % 256)
                px[i + 1] = UInt8((Int(seed) + y * 5) % 256)
                px[i + 2] = UInt8((x + y) % 256)
                px[i + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(px) as CFData)!
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )!
    }

    private static func makeObs(width: Int = 1280, height: Int = 800, items: [AXItem] = []) throws -> Observation {
        let img = makeImage(width: width, height: height)
        return Observation(
            pid: 99,
            bundle: "com.test.app",
            name: "TestApp",
            windowID: 101,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            ax: AXContext(windowTitle: "Main", windowFrame: CGRect(x: 0, y: 0, width: width, height: height),
                          items: items, focusedRole: "AXTextField", secure: false,
                          focusedFrame: CGRect(x: 100, y: 100, width: 200, height: 32)),
            picture: try Picture(img),
            captured: Date(),
            isDesktop: true
        )
    }

    private final class LoopbackServer: @unchecked Sendable {
        struct Captured {
            let bodyJSON: [String: Any]
            let rawBody: Data
        }
        struct Response {
            let status: Int
            let contentType: String
            let body: Data
        }
        private let listener: NWListener
        private let queue = DispatchQueue(label: "test.wave3.loopback")
        private let lock = NSLock()
        private let handler: @Sendable (Int, Captured) -> Response
        private var _requests = [Captured]()
        private(set) var port: UInt16 = 0
        var baseURL: String { "http://127.0.0.1:\(port)/v1" }
        var requests: [Captured] { lock.withLock { _requests } }

        init(_ handler: @escaping @Sendable (Int, Captured) -> Response) throws {
            self.handler = handler
            let l = try NWListener(using: .tcp, on: .any)
            self.listener = l
            let ready = DispatchSemaphore(value: 0)
            l.stateUpdateHandler = { st in
                if case .ready = st { ready.signal() }
                if case .failed = st { ready.signal() }
            }
            l.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
            l.start(queue: queue)
            guard ready.wait(timeout: .now() + .seconds(5)) == .success, let p = l.port?.rawValue else {
                l.cancel()
                throw DiveError("LoopbackServer failed to start")
            }
            self.port = p
        }

        func close() { listener.cancel() }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            var buf = Data()
            func pump() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, _ in
                    guard let self else { conn.cancel(); return }
                    if let data { buf.append(data) }
                    if let sep = buf.range(of: Data("\r\n\r\n".utf8)) {
                        let head = String(data: buf[..<sep.lowerBound], encoding: .utf8) ?? ""
                        let cl = head.split(separator: "\r\n").first(where: { $0.lowercased().hasPrefix("content-length:") })
                            .flatMap { Int($0.split(separator: ":").dropFirst().joined().trimmingCharacters(in: .whitespaces)) } ?? 0
                        let bodyStart = sep.upperBound
                        if buf.count >= bodyStart + cl || isDone {
                            let body = Data(buf[bodyStart..<min(buf.count, bodyStart + cl)])
                            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                            let cap = Captured(bodyJSON: json, rawBody: body)
                            let idx = self.lock.withLock { () -> Int in
                                let i = self._requests.count
                                self._requests.append(cap)
                                return i
                            }
                            let res = self.handler(idx, cap)
                            let statusText: String
                            switch res.status {
                            case 200: statusText = "OK"
                            case 400: statusText = "Bad Request"
                            case 404: statusText = "Not Found"
                            default: statusText = "Unprocessable Entity"
                            }
                            let header = "HTTP/1.1 \(res.status) \(statusText)\r\nContent-Type: \(res.contentType)\r\nContent-Length: \(res.body.count)\r\nConnection: close\r\n\r\n"
                            var wire = Data(header.utf8)
                            wire.append(res.body)
                            conn.send(content: wire, completion: .contentProcessed { _ in conn.cancel() })
                            return
                        }
                    }
                    if isDone { conn.cancel(); return }
                    pump()
                }
            }
            pump()
        }
    }

    static func run() async throws {
        try testCapture14pxAlignment()
        try testUniversalCoordinateSpaceAndPixelConsistency()
        try await testSharedKVLowThinkReflectAndFallback()
        try testActionBatchSingleClickInvariant()
        try testRepeatScrollAndTTL()
        try testAudioInputGuardAndPolicy()
        print("PASS Wave 3 (v0.6.2) 14px capture, universal CoordinateSpace, shared-KV low-think reflect, ActionBatch, repeat-scroll & AudioInputGuard suite")
    }

    private static func testCapture14pxAlignment() throws {
        let cases: [(CGSize, Int, Int, Int)] = [
            (CGSize(width: 1920, height: 1080), 1568, 1568, 882),
            (CGSize(width: 1440, height: 900), 1568, 1568, 980),
            (CGSize(width: 1440, height: 900), 1280, 1274, 798),
            (CGSize(width: 1280, height: 800), 1280, 1274, 798),
            (CGSize(width: 1190, height: 745), 1080, 1078, 672),
            (CGSize(width: 1536, height: 768), 1280, 1260, 630),
        ]
        for (sz, limit, expW, expH) in cases {
            let d = DesktopCapture.dimensions(CGRect(origin: .zero, size: sz), limit: limit)
            try check(d.width == expW && d.height == expH,
                      "14px align \(Int(sz.width))x\(Int(sz.height))@\(limit) expected \(expW)x\(expH), got \(d.width)x\(d.height)")
            try check(d.width % 14 == 0 && d.height % 14 == 0 && d.width <= limit && d.height <= limit,
                      "dimensions stay 14px-aligned and <= limit")
            let origAspect = Double(sz.width) / Double(sz.height)
            let outAspect = Double(d.width) / Double(d.height)
            try check(abs(outAspect - origAspect) / origAspect < 0.015, "aspect error < 1.5%")
        }
        let small = DesktopCapture.dimensions(CGRect(x: 0, y: 0, width: 1280, height: 800), limit: 320)
        try check(small.width == 320 && small.height == 200, "limit < 640 keeps even rounding")
    }

    private static func testUniversalCoordinateSpaceAndPixelConsistency() throws {
        for m in ["deepseek-v4.1-flash", "deepseek-v4-pro", "ep/deepseek-v4.1-flash"] {
            try check(ProviderCapabilities.inferredCoordinateSpace(model: m) == .imagePixels,
                      "\(m) should default to .imagePixels")
            try check(ProviderCapabilities.defaults(for: .chat, model: m).coordinateSpace == .imagePixels,
                      "ProviderCapabilities.defaults for \(m) initializes .imagePixels")
        }
        for m in ["glm-5.4", "doubao-seed-2.1-lite", "gpt-5", "custom-vlm"] {
            try check(ProviderCapabilities.inferredCoordinateSpace(model: m) == .norm1000,
                      "\(m) must default to .norm1000")
        }

        // Switching from a norm1000 model to deepseek-v4.1-flash follows inferred default,
        // while an explicit user override is preserved across model switches.
        var autoSwitch = ProviderPreset(
            id: "auto-sw", name: "Auto", baseURL: "https://example.com/v1",
            apiProtocol: .chat, model: "doubao-seed-2.1-lite", fallbackModel: "",
            useToolCalls: true, thinking: .off, builtIn: false
        )
        let prevM = autoSwitch.model
        autoSwitch.model = "deepseek-v4.1-flash"
        ModelConfigViewModel.refreshInferredCapabilities(of: &autoSwitch, previousModel: prevM)
        try check(autoSwitch.capabilities.coordinateSpace == .imagePixels,
                  "Switching unoverridden model to deepseek-v4.1-flash switches coordinateSpace to .imagePixels")

        autoSwitch.capabilities.coordinateSpace = .norm1000 // explicit user override on deepseek-v4.1-flash
        autoSwitch.capabilities.coordinateSpaceOverridden = true
        ModelConfigViewModel.refreshInferredCapabilities(of: &autoSwitch, previousModel: "deepseek-v4.1-flash")
        try check(autoSwitch.capabilities.coordinateSpace == .norm1000 && autoSwitch.capabilities.coordinateSpaceOverridden,
                  "Explicit user override (.norm1000 on deepseek-v4.1-flash) is preserved")
        // Multi-hop model switch through a model whose inferred space matches the override still preserves override!
        autoSwitch.model = "doubao-seed-2.1-lite"
        ModelConfigViewModel.refreshInferredCapabilities(of: &autoSwitch, previousModel: "deepseek-v4.1-flash")
        autoSwitch.model = "deepseek-v4.1-flash"
        ModelConfigViewModel.refreshInferredCapabilities(of: &autoSwitch, previousModel: "doubao-seed-2.1-lite")
        try check(autoSwitch.capabilities.coordinateSpace == .norm1000 && autoSwitch.capabilities.coordinateSpaceOverridden,
                  "Explicit user override (.norm1000) survives multi-hop model switches when coordinateSpaceOverridden == true")

        // Unoverridden switch from deepseek-v4.1-flash to doubao-seed-2.1-lite infers .norm1000
        var unoverriddenDS = ProviderPreset(
            id: "ds-auto", name: "DS Auto", baseURL: "https://ark.cn-beijing.volces.com/api/plan/v3",
            apiProtocol: .chat, model: "deepseek-v4.1-flash", fallbackModel: "doubao-seed-2.1-lite",
            useToolCalls: true, thinking: .off, builtIn: false
        )
        try check(unoverriddenDS.capabilities.coordinateSpace == .imagePixels && !unoverriddenDS.capabilities.coordinateSpaceOverridden,
                  "New deepseek-v4.1-flash preset infers .imagePixels with coordinateSpaceOverridden == false")
        unoverriddenDS.model = "doubao-seed-2.1-lite"
        ModelConfigViewModel.refreshInferredCapabilities(of: &unoverriddenDS, previousModel: "deepseek-v4.1-flash")
        try check(unoverriddenDS.capabilities.coordinateSpace == .norm1000 && !unoverriddenDS.capabilities.coordinateSpaceOverridden,
                  "Switching unoverridden deepseek-v4.1-flash to doubao-seed-2.1-lite infers .norm1000")

        // Legacy pre-v0.6.6 profile auto-migration (missing `coordinateSpaceOverridden` key):
        // (a) deepseek-v4* saved with legacy default "norm1000" auto-migrates to .imagePixels
        let legacyDeepSeekJSON = """
        {
          "id": "legacy-ds",
          "name": "Legacy DS",
          "baseURL": "https://ark.cn-beijing.volces.com/api/v3",
          "apiProtocol": "chat_completions",
          "model": "deepseek-v4.1-flash",
          "fallbackModel": "doubao-seed-2.1-lite",
          "useToolCalls": true,
          "thinking": "off",
          "builtIn": false,
          "capabilities": {
            "supportsToolCalls": true,
            "forcedToolChoiceSupported": true,
            "supportsThinking": true,
            "thinkingParameterStyle": "thinkingObject",
            "supportsVision": true,
            "supportsTextActionDSL": true,
            "audioOutputSupported": true,
            "supportsThinkingDisable": true,
            "coordinateSpace": "norm1000"
          }
        }
        """.data(using: .utf8)!
        let migratedDS = try JSONDecoder().decode(ProviderPreset.self, from: legacyDeepSeekJSON)
        try check(migratedDS.capabilities.coordinateSpace == .imagePixels && !migratedDS.capabilities.coordinateSpaceOverridden,
                  "Legacy pre-v0.6.6 deepseek-v4* profile auto-migrates from norm1000 to .imagePixels")

        // (b) non-pixel model saved with legacy explicit "imagePixels" preserves override flag
        let legacyExplicitPixelJSON = """
        {
          "id": "legacy-gpt-px",
          "name": "Legacy GPT Pixel",
          "baseURL": "https://api.example.com/v1",
          "apiProtocol": "chat_completions",
          "model": "gpt-5",
          "fallbackModel": "",
          "useToolCalls": true,
          "thinking": "off",
          "builtIn": false,
          "capabilities": {
            "coordinateSpace": "imagePixels"
          }
        }
        """.data(using: .utf8)!
        let migratedExplicit = try JSONDecoder().decode(ProviderPreset.self, from: legacyExplicitPixelJSON)
        try check(migratedExplicit.capabilities.coordinateSpace == .imagePixels && migratedExplicit.capabilities.coordinateSpaceOverridden,
                  "Legacy explicit .imagePixels on norm1000 model sets coordinateSpaceOverridden == true")

        // (c) v0.6.6 explicit user override on deepseek-v4* (coordinateSpaceOverridden == true) stays .norm1000
        let explicitNormOnDSJSON = """
        {
          "id": "explicit-ds-norm",
          "name": "Explicit DS Norm",
          "baseURL": "https://ark.cn-beijing.volces.com/api/v3",
          "apiProtocol": "chat_completions",
          "model": "deepseek-v4.1-flash",
          "fallbackModel": "",
          "useToolCalls": true,
          "thinking": "off",
          "builtIn": false,
          "capabilities": {
            "coordinateSpace": "norm1000",
            "coordinateSpaceOverridden": true
          }
        }
        """.data(using: .utf8)!
        let decodedExplicitNorm = try JSONDecoder().decode(ProviderPreset.self, from: explicitNormOnDSJSON)
        try check(decodedExplicitNorm.capabilities.coordinateSpace == .norm1000 && decodedExplicitNorm.capabilities.coordinateSpaceOverridden,
                  "Explicit coordinateSpaceOverridden == true (.norm1000 on deepseek-v4*) is respected on decode")

        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "px-main", name: "Main", baseURL: "https://ark.cn-beijing.volces.com/api/plan/v3",
            apiProtocol: .chat, model: "deepseek-v4.1-flash", fallbackModel: "doubao-seed-2.1-lite",
            useToolCalls: true, thinking: .off, builtIn: false,
            capabilities: ProviderCapabilities(
                thinkingParameterStyle: .thinkingObject,
                coordinateSpace: .imagePixels,
                coordinateSpaceOverridden: true
            )
        )
        var copy = prefs.activeProvider
        copy.capabilities.applyInferredDefaults(baseURL: copy.baseURL, model: "other-model", id: copy.id)
        try check(copy.capabilities.coordinateSpace == .imagePixels && copy.capabilities.coordinateSpaceOverridden,
                  "applyInferredDefaults preserves explicit coordinateSpaceOverridden == true")

        // Switching to a different model via withModelOverride / groundingPreferences infers target model's coordinateSpace
        let overriddenDiff = prefs.withModelOverride("doubao-seed-2.1-lite")
        try check(overriddenDiff.activeProvider.capabilities.coordinateSpace == .norm1000 && !overriddenDiff.activeProvider.capabilities.coordinateSpaceOverridden,
                  "withModelOverride to different model (doubao-seed-2.1-lite) infers .norm1000")
        let overriddenSame = prefs.withModelOverride("deepseek-v4.1-flash")
        try check(overriddenSame.activeProvider.capabilities.coordinateSpace == .imagePixels && overriddenSame.activeProvider.capabilities.coordinateSpaceOverridden,
                  "withModelOverride keeping same model preserves explicit coordinateSpaceOverridden")
        let groundedDiff = prefs.groundingPreferences(overrideModel: "doubao-seed-2.1-lite")
        try check(groundedDiff.activeProvider.capabilities.coordinateSpace == .norm1000,
                  "groundingPreferences to different model (doubao-seed-2.1-lite) infers .norm1000")

        let profile = ModelProfile(prefs)
        let data = try JSONEncoder().encode(profile)
        let restored = try JSONDecoder().decode(ModelProfile.self, from: data)
        var applied = Preferences()
        restored.apply(to: &applied)
        try check(applied.activeProvider.capabilities.coordinateSpace == .imagePixels && applied.activeProvider.capabilities.coordinateSpaceOverridden,
                  "ModelProfile round-trip preserves explicit .imagePixels + coordinateSpaceOverridden == true")

        // Realtime primary + same-provider HTTP grounding fallbackModel (`deepseek-v4*`) round-trip
        let realtimeFallbackPreset = ProviderPreset(
            id: "rt-fallback-deepseek",
            name: "Realtime + DeepSeek Grounding",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .realtime,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "deepseek-v4.1-flash"
        )
        try check(realtimeFallbackPreset.capabilities.coordinateSpace == .imagePixels && !realtimeFallbackPreset.capabilities.coordinateSpaceOverridden,
                  "Realtime preset with same-provider deepseek-v4* fallbackModel infers .imagePixels on init")
        let rtEncoded = try JSONEncoder().encode(realtimeFallbackPreset)
        let rtDecoded = try JSONDecoder().decode(ProviderPreset.self, from: rtEncoded)
        try check(rtDecoded.capabilities.coordinateSpace == .imagePixels && !rtDecoded.capabilities.coordinateSpaceOverridden,
                  "Realtime preset with same-provider deepseek-v4* fallbackModel preserves .imagePixels on JSON round-trip")

        // Connection.swift -> Session.swift `.imagePixels` follow(w, h) round-trip produces exact unshrunk targetBoxGlobal
        var followPxStream = ReplyStream(coordinateSpace: .imagePixels, imagePixelSize: CGSize(width: 1280, height: 800))
        let followPxPayload = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "content": #"{"kind":"follow","x":640,"y":400,"w":256,"h":160,"hold":true,"label":"移动滑块"}"#
                ],
                "finish_reason": "stop"
            ]]
        ])
        try followPxStream.add(followPxPayload)
        let followAct = try followPxStream.action()
        try check(followAct.kind == .follow && followAct.x == 500 && followAct.y == 500 && followAct.w == 200 && followAct.h == 200,
                  "Connection.swift normalizes .imagePixels follow(x=640,y=400,w=256,h=160 on 1280x800) -> norm1000 (500,500,200,200): got (\(String(describing: followAct.x)),\(String(describing: followAct.y)),\(String(describing: followAct.w)),\(String(describing: followAct.h)))")
        let logicalBounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let targetBoxGlobal = CGSize(
            width: CGFloat(followAct.w!) / 1000.0 * logicalBounds.width,
            height: CGFloat(followAct.h!) / 1000.0 * logicalBounds.height
        )
        try check(abs(targetBoxGlobal.width - 288.0) <= 1.0 && abs(targetBoxGlobal.height - 180.0) <= 1.0,
                  "Session.swift targetBoxGlobal (/1000.0 * frame.bounds) yields exact unshrunk 20% box (288x180), got \(targetBoxGlobal)")

        // Prompt coordinate consistency: .imagePixels must NEVER state 0..1000 / 0 到 1000
        let pxSys = ModelClient.directive(coordinateSpace: .imagePixels)
        let pxGuide = ModelClient.guideDirective(coordinateSpace: .imagePixels)
        try check(!pxSys.contains("0..1000") && !pxSys.contains("0 到 1000") && pxSys.contains("TAB") && pxSys.contains("严禁"),
                  "imagePixels directive contains zero 0..1000 contradiction and retains anti-blind-submit + TAB rules")
        try check(!pxGuide.contains("0..1000") && !pxGuide.contains("0 到 1000"),
                  "imagePixels guideDirective contains zero 0..1000 contradiction")
        try check(ModelClient.directive == ModelClient.directive(coordinateSpace: .norm1000),
                  "norm1000 directive remains byte-identical")

        // Pixel-mode Action.desc, Action.evidence, ProgressGuard.deadZoneSummary & direct modelContext
        let obs = try makeObs(width: 1568, height: 882, items: [
            AXItem(id: 1, role: "AXButton", label: "确定", frame: CGRect(x: 780, y: 430, width: 8, height: 22), canPress: true)
        ])
        let centerClick = Action(kind: .click, x: 500, y: 500, count: 1, button: "left")
        let pxDesc = centerClick.desc(coordinateSpace: .imagePixels, imageSize: CGSize(width: 1568, height: 882))
        let pxEvidence = centerClick.evidence(in: obs, coordinateSpace: .imagePixels)
        try check(pxDesc.contains("784") && pxDesc.contains("441") && !pxDesc.contains("500"),
                  "pixel-mode Action.desc formats exact 1568x882 pixels, got \(pxDesc)")
        try check(pxEvidence.contains("784") && pxEvidence.contains("441"),
                  "pixel-mode Action.evidence formats exact 1568x882 pixels, got \(pxEvidence)")

        var guardState = ProgressGuard()
        _ = try guardState.observed(obs, obs, action: centerClick)
        let dz = guardState.deadZoneSummary(for: obs, coordinateSpace: .imagePixels) ?? ""
        try check(dz.contains("784,441") && !dz.contains("500,500"),
                  "pixel-mode deadZoneSummary reports image pixel coordinates (784,441), got \(dz)")

        let ctx = obs.modelContext(coordinateSpace: .imagePixels)
        try check(ctx.contains("@784,441"), "direct modelContext(.imagePixels) avoids UnitPoint double quantization: \(ctx)")

        // Standalone & envelope drawing JSON primitives end-to-end through CommandTokenizer.parse in .imagePixels mode
        let imgPx = CGSize(width: 1568, height: 882)
        let rawRect = #"{"kind":"rectangle","x":784,"y":441,"w":157,"h":88,"label":"框"}"#
        let normRect = ReplyStream.sanitizeOperateArguments(rawRect, coordinateSpace: .imagePixels, imagePixelSize: imgPx)
        let rectCmds = try CommandTokenizer.parse(normRect)
        if case let .drawing(.rectangle(rect, _, _, _)) = rectCmds.first {
            try check(Int(rect.minX) == 500 && Int(rect.minY) == 500 && Int(rect.width) == 100 && Int(rect.height) == 100,
                      "standalone rectangle decodes end-to-end via CommandTokenizer.parse: \(rect)")
        } else {
            throw DiveError("standalone rectangle failed CommandTokenizer.parse: \(rectCmds)")
        }

        // Circle radius normalizes against min(pixelW, pixelH) matching AnnotationOverlay.apply
        let rawCircle = #"{"kind":"circle","center":{"x":784,"y":441},"radius":441,"color":"red"}"#
        let circleCmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(rawCircle, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
        if case let .drawing(.circle(center, radius, _, _, _)) = circleCmds.first {
            try check(center.x == 500 && center.y == 500 && Int(radius.rounded()) == 500,
                      "circle radius scales against min(W,H) to 500: center=\(center) r=\(radius)")
        } else {
            throw DiveError("standalone circle failed CommandTokenizer.parse: \(circleCmds)")
        }

        // Standalone arrow, drawing polyline vs stroke polyline, text1, erase, bg move, selection paste
        let arrowCmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(#"{"kind":"arrow","from":[157,88],"to":[784,441],"color":"blue"}"#, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
        if case let .drawing(.arrow(from, to, _, _, _)) = arrowCmds.first {
            try check(from.x == 100 && from.y == 100 && to.x == 500 && to.y == 500, "standalone arrow decodes: \(from)->\(to)")
        } else { throw DiveError("standalone arrow failed: \(arrowCmds)") }

        let drawPolyCmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(#"{"kind":"polyline","points":[[157,88],[784,441]],"color":"green"}"#, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
        if case let .drawing(.polyline(pts, _, _, _)) = drawPolyCmds.first {
            try check(pts.count == 2 && pts[0].x == 100 && pts[1].x == 500, "standalone drawing polyline decodes as .drawing: \(pts)")
        } else { throw DiveError("standalone drawing polyline misrouted: \(drawPolyCmds)") }

        let strokePolyCmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(#"{"kind":"polyline","points":[[157,88],[784,441]],"duration_ms":400}"#, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
        if case let .action(strokeAct) = strokePolyCmds.first {
            try check(strokeAct.kind == .stroke && strokeAct.points?.count == 2, "stroke-field polyline still routes to Action.stroke")
        } else { throw DiveError("stroke polyline failed: \(strokePolyCmds)") }

        let textCmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(#"{"kind":"text1","point":{"x":784,"y":441},"text":"这里"}"#, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
        if case let .drawing(.text1(pt, txt, _, _)) = textCmds.first {
            try check(pt.x == 500 && pt.y == 500 && txt == "这里", "standalone text1 keeps scaled point: \(pt) \(txt)")
        } else { throw DiveError("standalone text1 failed: \(textCmds)") }

        for eraseRaw in [
            #"{"kind":"erase","point":{"x":784,"y":441}}"#,
            #"{"type":"drawing","primitive":"erase","point":{"x":784,"y":441}}"#
        ] {
            let cmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(eraseRaw, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
            if case let .drawing(.erase(pt)) = cmds.first {
                try check(pt.x == 500 && pt.y == 500, "erase keeps scaled point in pixelMode: \(pt)")
            } else { throw DiveError("erase failed for \(eraseRaw): \(cmds)") }
        }

        for bgRaw in [
            #"{"kind":"bg","mode":"move","point":{"x":784,"y":441}}"#,
            #"{"type":"drawing","primitive":"background","mode":"move","point":{"x":784,"y":441}}"#
        ] {
            let cmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(bgRaw, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
            if case let .drawing(.background(.move(point: pt))) = cmds.first {
                try check(pt.x == 500 && pt.y == 500, "bg move keeps mode & scaled point in pixelMode: \(pt)")
            } else { throw DiveError("bg move failed for \(bgRaw): \(cmds)") }
        }

        for selRaw in [
            #"{"kind":"selection","op":"paste","point":{"x":784,"y":441}}"#,
            #"{"type":"drawing","primitive":"selection","op":"paste","point":{"x":784,"y":441}}"#
        ] {
            let cmds = try CommandTokenizer.parse(ReplyStream.sanitizeOperateArguments(selRaw, coordinateSpace: .imagePixels, imagePixelSize: imgPx))
            if case let .drawing(.selection(.paste(point: pt))) = cmds.first {
                try check(pt?.x == 500 && pt?.y == 500, "selection paste keeps op & scaled point in pixelMode: \(String(describing: pt))")
            } else { throw DiveError("selection paste failed for \(selRaw): \(cmds)") }
        }
    }

    private static func testSharedKVLowThinkReflectAndFallback() async throws {
        let reflectJSON = #"{"task_completed":false,"should_continue":true,"progress_made":false,"goal_progress_pct":40,"verified_evidence":"red crosshair landed on header","missing_or_defect":"clicked B1 instead of B2","next_action_plan":"click (570, 495) for B2","prefer_shortcuts":false,"need_more_steps":false}"#
        let okReflectSSE = Data("data: ".utf8) +
            (try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": reflectJSON], "finish_reason": "stop"]]])) +
            Data("\n\ndata: [DONE]\n\n".utf8)
        let okActionSSE = Data("data: ".utf8) +
            (try JSONSerialization.data(withJSONObject: ["choices": [["delta": ["tool_calls": [["index": 0, "id": "c1", "type": "function", "function": ["name": "operate", "arguments": #"{"kind":"wait","ms":200}"#]]]], "finish_reason": "tool_calls"]]])) +
            Data("\n\ndata: [DONE]\n\n".utf8)

        // 1. Fast S1 (turn 0 + follow-up turn 1 on KV) + reflectPostBurst share byte-identical Message 0 & tools over the same KV session
        let s1 = try LoopbackServer { idx, _ in
            .init(status: 200, contentType: "text/event-stream", body: idx < 2 ? okActionSSE : okReflectSSE)
        }
        defer { s1.close() }

        let obs = try makeObs(width: 640, height: 400)
        let marked = PointerMarkerAnnotation.annotate(image: obs.picture.image, point: CGPoint(x: 320, y: 200), in: obs.bounds)!
        let markedB64 = marked.base64EncodedString()
        let kv = SharedVisionKVSession()

        var volcPrefs = Preferences()
        volcPrefs.activeProvider = ProviderPreset(
            id: "volc-reflect", name: "Volc", baseURL: s1.baseURL, apiProtocol: .chat,
            model: "deepseek-v4.1-flash", useToolCalls: true, thinking: .off, builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .thinkingObject, coordinateSpace: .imagePixels)
        )
        let client = ModelClient()
        let provider = try Provider(volcPrefs, token: "k")
        // Turn 0 establishes KV session signature; committing it ensures Turn 1 runs the isFollowUpKV incrementalKVContext branch
        _ = try await client.planStreamingWithReply(
            provider: provider,
            goal: "填写表格",
            frame: obs,
            previousImage: nil,
            annotatedImage: nil,
            kvSession: kv,
            allowMicroBatch: false,
            history: [],
            apps: ["TestApp"],
            onEvent: { _ in }
        )
        kv.commitTurn(
            userText: "第1步初始画面",
            image: nil,
            previousImage: nil,
            assistantReply: #"{"kind":"click","x":570,"y":462}"#,
            stepTag: "step-1"
        )
        let s1History = [
            "【阶段质检校准】请改点 (570, 495) 选中 B2",
            "第2步：点击 (570, 462)",
            "点击后未确认目标生效。请核对新画面并调整落点。",
            "【无效落点禁区】本窗口以下坐标已验证点击无效，严禁再次点击：(570,462)",
            "【点击后视觉自检与自我修正】请根据最新画面校正坐标。"
        ]
        _ = try await client.planStreamingWithReply(
            provider: provider,
            goal: "填写表格",
            frame: obs,
            previousImage: nil,
            annotatedImage: nil,
            kvSession: kv,
            allowMicroBatch: false,
            history: s1History,
            apps: ["TestApp"],
            onEvent: { _ in }
        )
        let res = try await client.reflectPostBurst(
            provider: provider,
            prompt: "verify click",
            frame: obs,
            extraImages: [],
            kvSession: kv,
            annotatedImage: marked
        )
        try check(res.reflection?.nextActionPlan.contains("570") == true, "reflectPostBurst parses structured corrective plan")
        try check(s1.requests.count == 3, "S1 turn0 + S1 follow-up + reflect sent 3 requests")

        // Verify byte-identical Message 0 across S1 turns & Reflect + incrementalKVContext retained reflection plan & deadZone before 【点击后视觉自检
        let msgsS1 = s1.requests[1].bodyJSON["messages"] as? [[String: Any]] ?? []
        let msgsRef = s1.requests[2].bodyJSON["messages"] as? [[String: Any]] ?? []
        let sysS1 = msgsS1.first?["content"] as? String ?? ""
        let sysRef = msgsRef.first?["content"] as? String ?? ""
        try check(!sysS1.isEmpty && sysS1 == sysRef, "Message 0 is byte-identical between fast S1 and low-think reflectPostBurst")
        let rawS1 = String(data: s1.requests[1].rawBody, encoding: .utf8) ?? ""
        try check(rawS1.contains("【阶段质检校准】") && rawS1.contains("点击后未确认目标生效") && rawS1.contains("【无效落点禁区】"),
                  "isFollowUpKV incrementalKVContext retains reflection plan, plannerHint and deadZone ahead of 【点击后视觉自检")

        let reqRef = s1.requests[2].bodyJSON
        let thinkingObj = reqRef["thinking"] as? [String: Any]
        try check((thinkingObj?["type"] as? String) == "enabled" && (reqRef["reasoning_effort"] as? String) == "low",
                  "reflectPostBurst upgrades thinkingObject .off -> thinking.type=enabled + reasoning_effort=low")
        let rawRef = String(data: s1.requests[2].rawBody, encoding: .utf8) ?? ""
        try check(rawRef.contains(markedB64.prefix(64)), "reflectPostBurst forwards red-crosshair annotatedImage")
        try check(rawRef.contains("【当前画面实际像素尺寸】640x400"),
                  "pixel-mode reflectPostBurst includes actual image pixel dimensions")

        // 2. HTTP 400 and HTTP 422 on .low -> retry ONCE with thinking = .off
        for status in [400, 422] {
            let srv = try LoopbackServer { idx, _ in
                if idx == 0 {
                    return .init(status: status, contentType: "application/json", body: Data(#"{"error":{"message":"unsupported reasoning_effort"}}"#.utf8))
                }
                return .init(status: 200, contentType: "text/event-stream", body: okReflectSSE)
            }
            defer { srv.close() }
            var p = volcPrefs
            p.activeProvider.baseURL = srv.baseURL
            let fb = try await client.reflectPostBurst(provider: Provider(p, token: "k"), prompt: "verify", frame: obs)
            try check(fb.reflection?.shouldContinue == true && srv.requests.count == 2,
                      "HTTP \(status) on low-think reflection retries once with thinking = .off (got \(srv.requests.count))")
            let retryThinking = (srv.requests[1].bodyJSON["thinking"] as? [String: Any])?["type"] as? String
            try check(retryThinking == "disabled" && srv.requests[1].bodyJSON["reasoning_effort"] == nil,
                      "HTTP \(status) retry disables thinking and omits reasoning_effort")
        }

        // 3. HTTP 404 must NOT retry
        let s404 = try LoopbackServer { _, _ in
            .init(status: 404, contentType: "application/json", body: Data(#"{"error":{"message":"model not found"}}"#.utf8))
        }
        defer { s404.close() }
        var p404 = volcPrefs
        p404.activeProvider.baseURL = s404.baseURL
        var threw404 = false
        do {
            _ = try await client.reflectPostBurst(provider: Provider(p404, token: "k"), prompt: "verify", frame: obs)
        } catch {
            threw404 = true
        }
        try check(threw404 && s404.requests.count == 1, "HTTP 404 does NOT trigger fallback retry (got \(s404.requests.count))")
    }

    private static func testActionBatchSingleClickInvariant() throws {
        let obs = try makeObs(width: 1280, height: 800)
        let clickTool = Action(kind: .click, x: 105, y: 255, count: 1, button: "left")
        let clickDone = Action(kind: .click, x: 805, y: 675, count: 1, button: "left")
        let typeA = Action(kind: .text, text: "1371")
        let tab = Action(kind: .key, keys: ["TAB"])
        let typeB = Action(kind: .text, text: "1402")

        // Blind 2-click chain MUST be rejected
        try check(!ActionBatch.isBatchAllowed(first: clickTool, tail: [clickDone], in: obs),
                  "ActionBatch rejects blind 2-click confirmation chain [click(tool), click(done)]")
        try check(ActionBatch(actions: [clickTool, clickDone], in: obs, gateGeneration: nil) == nil,
                  "ActionBatch init returns nil for 2-click chain")

        // Single-click + form TAB batch remains allowed
        try check(ActionBatch.isBatchAllowed(first: clickTool, tail: [typeA, tab, typeB], in: obs),
                  "ActionBatch preserves single-click + form TAB micro-batch")
    }

    private static func testRepeatScrollAndTTL() throws {
        let downLong = ScrollRequest(direction: .down, short: false)
        let upShort = ScrollRequest(direction: .up, short: true)

        try check(ScrollRequest.parseRepeat("再滚一点", last: downLong) == ScrollRequest(direction: .down, short: true), "再滚一点 inherits down, short=true")
        try check(ScrollRequest.parseRepeat("再滚一下", last: downLong) == ScrollRequest(direction: .down, short: true), "再滚一下 works after fixing '下' filter")
        try check(ScrollRequest.parseRepeat("继续滚一下", last: upShort) == ScrollRequest(direction: .up, short: true), "继续滚一下 works")
        try check(ScrollRequest.parseRepeat("再滑一下", last: downLong) == ScrollRequest(direction: .down, short: true), "再滑一下 works")
        try check(ScrollRequest.parseRepeat("再翻一下", last: downLong) == ScrollRequest(direction: .down, short: true), "再翻一下 works")
        try check(ScrollRequest.parseRepeat("接下来，再滚一点", last: downLong) == ScrollRequest(direction: .down, short: true), "接下来，再滚一点 works")
        try check(ScrollRequest.parseRepeat("再翻一页", last: upShort) == ScrollRequest(direction: .up, short: false), "再翻一页 inherits up, short=false")
        try check(ScrollRequest.parseRepeat("继续滚", last: upShort) == upShort, "继续滚 inherits both direction & short")
        try check(ScrollRequest.parseRepeat("scroll more", last: downLong) == downLong, "English scroll more works")

        // Strict rejections
        for bad in ["再滚一点？", "继续浏览", "接着浏览", "继续滚动条", "继续滚蛋", "再翻一页然后截图", "再滚一下就停", "再滚一点然后点击第一个", "在浏览器里再滚一点", "往下滚一点"] {
            try check(ScrollRequest.parseRepeat(bad, last: downLong) == nil, "must reject non-repeat/ambiguous/compound phrase: \(bad)")
        }

        var mem = RecentScrollMemory()
        let t0 = Date(timeIntervalSince1970: 1_000)
        mem.remember(downLong, at: t0)
        try check(mem.resolve("再滚一点", now: t0.addingTimeInterval(14.9)) == ScrollRequest(direction: .down, short: true), "valid within 15s TTL")
        try check(mem.resolve("再滚一点", now: t0.addingTimeInterval(15.1)) == nil, "expired after 15s TTL")
        mem.remember(downLong, at: t0)
        mem.clear()
        try check(mem.resolve("再滚一点", now: t0.addingTimeInterval(1.0)) == nil, "RecentScrollMemory.clear() immediately invalidates memory")
    }

    private static func testAudioInputGuardAndPolicy() throws {
        final class Box: @unchecked Sendable {
            var locked = false
            var physSecs: Double = 10.0
            var synthSecs: Double? = nil
        }
        let box = Box()

        let policy = AudioInputGuardPolicy(
            typingHoldoffSeconds: 1.25,
            isScreenLocked: { box.locked },
            secondsSinceLastPhysicalKeyDown: { box.physSecs },
            secondsSinceLastSyntheticKeystroke: { box.synthSecs }
        )

        try check(policy.evaluate(speechActive: false) == .none, "idle quiet allows audio")
        box.physSecs = 0.4
        try check(policy.evaluate(speechActive: false) == .physicalTyping, "idle typing < 1.25s suppresses ambient clacks")
        try check(policy.evaluate(speechActive: true) == .none, "active speech is NEVER chopped by typing gate")
        box.synthSecs = 0.4
        try check(policy.evaluate(speechActive: false) == .none, "synthetic keystroke does not falsely mute user")
        box.synthSecs = nil
        box.physSecs = 1.30
        try check(policy.evaluate(speechActive: false) == .none, "after 1.25s typing gate lifts")
        box.locked = true
        try check(policy.evaluate(speechActive: false) == .screenLocked, "screen lock suppresses idle mic")
        try check(policy.evaluate(speechActive: true) == .screenLocked, "screen lock suppresses active mic")

        // Direct AudioInputGuard instance with injected policy & recordSyntheticKeystroke smoke check
        box.locked = false
        box.physSecs = 0.2
        let guardObj = AudioInputGuard(policy: policy)
        guardObj.recordSyntheticKeystroke()
        try check(guardObj.evaluate(speechActive: false) == .physicalTyping, "AudioInputGuard(policy:) delegates cleanly")
        try check(guardObj.evaluate(speechActive: true) == .none, "AudioInputGuard preserves active speech")
        box.locked = true
        try check(guardObj.shouldSuppress(speechActive: true) == true, "AudioInputGuard.shouldSuppress honors screen lock")
    }
}
