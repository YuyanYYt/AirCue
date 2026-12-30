import AppKit
import AVFoundation
import Carbon
import Darwin
import Foundation
import SwiftUI

private actor LegacyActionPlannerStub: ActionPlanner {
    func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
        try Core.parse(#"{"kind":"done","summary":"完成"}"#)
    }
}

enum SkydiveParityTests {
    @MainActor
    static func run(base: URL, key: String) async throws {
        try await testModelProfiles(base: base)
        try testProvidersAndEndpoints(key: key)
        try await testCatalogAndLiveLoopback(key: key)
        try await testSayAndDoStreaming(key: key)
        try await testExecutionPrimitives(base: base)
        try testDisplayGeometryAndSymbolicHotKeys()
        try testMinimalistPopoverAndCapsuleVisibility(base: base, key: key)
        try testVaultPermissionsAndSelfHealing(base: base)
        try testTokenizerCommandAndDrawingDSL()
        try testGate2TokenizerAndDrawingRegressions()
        try await testGate2SpokenStreamingAndEchoGate(key: key)
        try await testGate2ExecutionAndViewModelRegressions(base: base, key: key)
        try await testFinalPurificationRegressions()
        try await testUserLiveScenarioRegressions(base: base, key: key)
        try testCrossProviderGroundingAndEpisodeContinuationRegressions(base: base, key: key)
        try await testCustomSpeechThinkingOutputModeAndFeedbackRegressions(base: base, key: key)
        print("PASS Skydive Parity Acceptance & Regression Suite (R1-R4)")
    }
}

// MARK: - Loopback HTTP/SSE Server for Black-Box Network Tests

private final class LoopbackHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "test.loopback.http")
    private var closed = false

    var baseURL: String { "http://127.0.0.1:\(port)/v1" }

    init(handler: @escaping @Sendable (String) -> (status: String, contentType: String, chunks: [Data])) throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure.failed("loopback socket creation failed") }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw Failure.failed("loopback bind/listen failed")
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        queue.async { [weak self] in
            while let self, !self.closed {
                let clientFD = Darwin.accept(fd, nil, nil)
                if clientFD < 0 { break }
                var buf = [UInt8](repeating: 0, count: 16_384)
                let n = Darwin.read(clientFD, &buf, buf.count)
                let reqText = n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self) : ""
                let firstLine = reqText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                let resp = handler(firstLine)
                let header = "HTTP/1.1 \(resp.status)\r\nContent-Type: \(resp.contentType)\r\nConnection: close\r\n\r\n"
                Self.writeAll(clientFD, Data(header.utf8))
                for chunk in resp.chunks {
                    Self.writeAll(clientFD, chunk)
                    usleep(12_000)
                }
                Darwin.close(clientFD)
            }
        }
    }

    private static func writeAll(_ fd: Int32, _ data: Data) {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        Darwin.close(listenFD)
    }

    deinit { close() }
}

// MARK: - R1: Pluggable Providers, Endpoints & Capabilities

private extension SkydiveParityTests {
    static func testProvidersAndEndpoints(key: String) throws {
        // 1. Generic Realtime WS & WebRTC URLs (non-aliyuncs, aliyuncs, override, local)
        let openAIRT = try Endpoint.realtimeURL(baseURL: "https://api.openai.com/v1", model: "gpt-4o-realtime-preview")
        try check(openAIRT.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-4o-realtime-preview",
                  "generic non-aliyuncs WS realtime URL: \(openAIRT)")
        let bailianRT = try Endpoint.realtimeURL(baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        try check(bailianRT.absoluteString == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime",
                  "aliyuncs WS realtime URL")
        let customOverrideRT = try Endpoint.realtimeURL(
            baseURL: "https://api.custom.example/v1",
            model: "omni-rt",
            override: "wss://edge.custom.example/ws/rt?region=cn"
        )
        try check(customOverrideRT.absoluteString == "wss://edge.custom.example/ws/rt?region=cn&model=omni-rt",
                  "realtimeURLOverride preserves path & query while appending model")
        let localRT = try Endpoint.realtimeURL(baseURL: "http://127.0.0.1:8080/v1", model: "local-omni")
        try check(localRT.absoluteString == "ws://127.0.0.1:8080/v1/realtime?model=local-omni",
                  "local loopback http -> ws realtime URL")

        let openAIRTC = try Endpoint.webrtcURL(baseURL: "https://api.openai.com/v1", model: "gpt-4o-realtime-preview")
        try check(openAIRTC.absoluteString == "https://api.openai.com/v1/realtime/calls?model=gpt-4o-realtime-preview",
                  "generic WebRTC URL")
        let bailianRTC = try Endpoint.webrtcURL(baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        try check(bailianRTC.absoluteString == "https://dashscope.aliyuncs.com/api/v1/webrtc/realtime?model=qwen3.8-omni-flash-realtime",
                  "aliyuncs WebRTC URL")

        // 2. Custom + preset provider capabilities & thinkingParameterStyle across Chat & Responses
        let client = ModelClient()
        let styles: [(ProviderCapabilities.ThinkingStyle, APIProtocol)] = [
            (.reasoningEffort, .chat),
            (.enableThinking, .chat),
            (.thinkingObject, .chat),
            (.none, .chat),
            (.reasoningEffort, .responses),
            (.enableThinking, .responses),
            (.thinkingObject, .responses),
            (.none, .responses)
        ]
        for (style, proto) in styles {
            var prefs = Preferences()
            let custom = ProviderPreset(
                id: "custom-\(style.rawValue)-\(proto.rawValue)",
                name: "Custom",
                baseURL: "https://custom.example.com/v1",
                apiProtocol: proto,
                model: "custom-vl-1",
                useToolCalls: true,
                thinking: .off,
                builtIn: false,
                capabilities: ProviderCapabilities(
                    supportsToolCalls: true,
                    forcedToolChoiceSupported: style != .none,
                    supportsThinking: style != .none,
                    thinkingParameterStyle: style,
                    supportsVision: true,
                    supportsTextActionDSL: true,
                    audioOutputSupported: true
                )
            )
            prefs.activeProvider = custom
            let body = try JSONSerialization.jsonObject(
                with: client.request(provider: Provider(prefs, token: key), input: "test", image: nil).httpBody!
            ) as! [String: Any]

            if style == .none {
                try check((body["tool_choice"] as? String) == "auto", "forcedToolChoiceSupported=false -> auto on \(proto)")
                try check(body["thinking"] == nil && body["enable_thinking"] == nil && body["reasoning"] == nil,
                          "ThinkingStyle.none emits no thinking fields on \(proto)")
            } else if proto == .chat {
                let tc = body["tool_choice"] as? [String: Any]
                try check((tc?["function"] as? [String: String])?["name"] == "operate", "chat forced operate tool")
                switch style {
                case .enableThinking:
                    try check(body["enable_thinking"] as? Bool == false && body["thinking"] == nil, "chat enableThinking off")
                case .thinkingObject:
                    try check((body["thinking"] as? [String: String])?["type"] == "disabled" && body["enable_thinking"] == nil, "chat thinkingObject off")
                case .reasoningEffort:
                    try check(body["enable_thinking"] == nil && body["thinking"] == nil, "chat reasoningEffort off omits flag")
                case .none:
                    break
                }
            } else {
                let tc = body["tool_choice"] as? [String: Any]
                try check((tc?["name"] as? String) == "operate", "responses forced operate tool")
                switch style {
                case .enableThinking:
                    try check((body["reasoning"] as? [String: String])?["effort"] == "none", "responses enableThinking off -> effort=none")
                case .thinkingObject:
                    try check((body["thinking"] as? [String: String])?["type"] == "disabled", "responses thinkingObject off")
                case .reasoningEffort:
                    try check(body["reasoning"] == nil && body["thinking"] == nil, "responses reasoningEffort off omits reasoning")
                case .none:
                    break
                }
            }
        }

        // 3. Legacy ProviderPreset & Preferences JSON backward compatibility
        let legacyPresetJSON = Data(#"{"id":"legacy-custom","name":"Legacy","baseURL":"https://legacy.example.com/v1","model":"vl-pro"}"#.utf8)
        let decodedPreset = try JSONDecoder().decode(ProviderPreset.self, from: legacyPresetJSON)
        try check(decodedPreset.apiProtocol == .chat && decodedPreset.capabilities.thinkingParameterStyle == .reasoningEffort &&
                  decodedPreset.realtimeURLOverride == nil,
                  "legacy ProviderPreset JSON decodes with capability defaults")

        let legacyPrefsJSON = Data(#"{"activeProviderID":"bailian","pace":"fast","guideMode":true}"#.utf8)
        let decodedPrefs = try JSONDecoder().decode(Preferences.self, from: legacyPrefsJSON)
        try check(decodedPrefs.speakWhileExecuting && decodedPrefs.clickQuietPeriodMs == 60 &&
                  decodedPrefs.keyboardQuietPeriodMs == 40 && decodedPrefs.pointerQuietPeriodMs == 25 &&
                  abs(decodedPrefs.textEventMilliseconds - 0.25) < 0.001 && decodedPrefs.guideMode,
                  "legacy Preferences JSON decodes new say-and-do & pacing defaults")
    }

    static func testCatalogAndLiveLoopback(key: String) async throws {
        // 1. ModelCatalogClient.parseModels & filter
        let dataPayload = Data(#"{"data":[{"id":"qwen3.8-omni-flash-realtime"},{"id":"qwen4-35b-a3b"},{"id":"deepseek-chat"},{"id":"custom-model"}]}"#.utf8)
        let modelsPayload = Data(#"{"models":[{"name":"gpt-4o-realtime-preview"},{"id":"claude-sonnet-4"}]}"#.utf8)
        let arrayPayload = Data(#"["gpt-4o","text-embedding-3-small","qwen3.8-omni-flash-realtime"]"#.utf8)

        let m1 = try ModelCatalogClient.parseModels(dataPayload)
        let m2 = try ModelCatalogClient.parseModels(modelsPayload)
        let m3 = try ModelCatalogClient.parseModels(arrayPayload)
        try check(m1.count == 4 && m2.count == 2 && m3.count == 3, "catalog parses data, models, and top-level array")

        let visionOnly = ModelCatalogClient.filter("", capability: .visionCapable, in: m1)
        try check(visionOnly.map(\.id).contains("qwen4-35b-a3b") && visionOnly.map(\.id).contains("qwen3.8-omni-flash-realtime") &&
                  !visionOnly.map(\.id).contains("deepseek-chat"),
                  "filter(.visionCapable) keeps realtime+vision and excludes textOnly")
        let realtimeSearch = ModelCatalogClient.filter("omni", capability: .realtime, in: m1)
        try check(realtimeSearch.map(\.id) == ["qwen3.8-omni-flash-realtime"], "live search + .realtime filter")
        let badgeSearch = ModelCatalogClient.filter("纯文本", capability: .all, in: m1)
        try check(badgeSearch.map(\.id) == ["deepseek-chat"], "live search matches Chinese capability badge")

        // 2. Live loopback HTTP server for ModelCatalogClient.fetch & ModelClient.nextStreaming
        let server = try LoopbackHTTPServer { firstLine in
            if firstLine.contains("/models") {
                let body = Data(#"{"data":[{"id":"qwen3.8-omni-flash-realtime"},{"id":"qwen4-35b-a3b"},{"id":"qwen3-32b"}]}"#.utf8)
                return ("200 OK", "application/json", [body])
            }
            let sse1 = Data("data: {\"choices\":[{\"delta\":{\"content\":\"正在点击按钮。\"}}]}\n\n".utf8)
            let sse2 = Data("data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"operate\",\"arguments\":\"{\\\"kind\\\":\\\"click\\\",\\\"x\\\":320,\\\"y\\\":480}\"}}]}}]}\n\n".utf8)
            let sse3 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\ndata: [DONE]\n\n".utf8)
            return ("200 OK", "text/event-stream", [sse1, sse2, sse3])
        }
        defer { server.close() }

        let fetched = try await ModelCatalogClient.fetch(baseURL: server.baseURL, token: key)
        try check(fetched.count == 3 && fetched[0].capability == .realtime, "ModelCatalogClient.fetch parses live HTTP /models")

        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "loopback",
            name: "Loopback",
            baseURL: server.baseURL,
            apiProtocol: .chat,
            model: "qwen4-35b-a3b",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        prefs.speakWhileExecuting = true
        let provider = try Provider(prefs, token: key)
        let client = ModelClient()
        var streamEvents = [String]()
        let commands = try await client.nextStreaming(provider: provider, input: "点一下", image: nil) { ev in
            switch ev {
            case .spokenDelta(let text): streamEvents.append("spoken:\(text)")
            case .thinking, .turnMetadata, .siteStatus, .earlyClickPreview, .earlyAimPreview, .operateSay, .actionReady: break
            case .command(let cmd):
                if case .action(let act) = cmd { streamEvents.append("action:\(act.kind.rawValue)") }
            }
        }
        try check(streamEvents == ["spoken:正在点击按钮。", "action:click"],
                  "nextStreaming emits spokenDelta concurrently before tool command: \(streamEvents)")
        try check(commands == [.action(Action(kind: .click, x: 320, y: 480, count: 1, button: "left"))],
                  "nextStreaming returns decoded command")
    }

    @MainActor
    static func testSayAndDoStreaming(key: String) async throws {
        // 1. ReplyStream spokenDeltaFilter suppresses JSON/DSL and admits natural narration & speak:
        var reply = ReplyStream()
        try reply.add(Data(#"{"choices":[{"delta":{"content":"好的，我来"}}]}"#.utf8))
        try check(reply.drainSpokenDelta() == nil, "waits for clause punctuation")
        try reply.add(Data(#"{"choices":[{"delta":{"content":"打开设置。"}}]}"#.utf8))
        try check(reply.drainSpokenDelta() == "好的，我来打开设置。", "emits spoken clause on punctuation")
        try reply.add(Data(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_sd","function":{"name":"operate","arguments":"{\"kind\":\"click\",\"x\":100,\"y\":200}"}}]}}]}"#.utf8))
        try reply.add(Data(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#.utf8))
        let toolCmds = try reply.commands()
        try check(toolCmds == [.action(Action(kind: .click, x: 100, y: 200, count: 1, button: "left"))],
                  "ReplyStream with narration + operate tool_call returns action without blocking spokenDelta")

        var dslReply = ReplyStream()
        try dslReply.add(Data(#"{"choices":[{"delta":{"content":"click 100,200\n"}}]}"#.utf8))
        try check(dslReply.drainSpokenDelta() == nil, "suppresses DSL action line from TTS")
        try dslReply.add(Data(#"{"choices":[{"delta":{"content":"speak 马上就好。\n"}}]}"#.utf8))
        try check(dslReply.drainSpokenDelta() == "马上就好。\n", "admits explicit speak line without prefix")
        try dslReply.add(Data(#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#.utf8))
        let cmds = try dslReply.commands()
        try check(cmds.contains(.action(Action(kind: .click, x: 100, y: 200, count: 1, button: "left"))) &&
                  cmds.contains(.speech("马上就好。")),
                  "ReplyStream parses mixed speak + DSL commands")

        // 2. ActionPlanner default planStreaming extension works for legacy ActionPlanner
        let stub = LegacyActionPlannerStub()
        let frame = try Practice().render()
        var stubPrefs = Preferences()
        stubPrefs.activeProvider.baseURL = "https://api.example.com/v1"
        stubPrefs.activeProvider.model = "vision-model"
        let provider = try Provider(stubPrefs, token: key)
        var emitted = [PlannerStreamEvent]()
        let stubCmds = try await stub.planStreaming(provider: provider, goal: "demo", frame: frame, history: [], apps: []) { ev in
            emitted.append(ev)
        }
        try check(stubCmds.count == 1 && emitted.count == 1, "default planStreaming extension wraps plan() cleanly")

        // 3. Single-owner WebRTC modalities & natural VoiceSpeechOutput rate
        let voiceOnCfg = WebRTCReservationPool.sessionConfig(guideMode: false, voiceReply: true, apps: [])
        let voiceOffCfg = WebRTCReservationPool.sessionConfig(guideMode: false, voiceReply: false, apps: [])
        try check((voiceOnCfg["modalities"] as? [String]) == ["text", "audio"],
                  "WebRTC speakWhileExecuting=true enables [text, audio] modalities (no speed-first suppression)")
        try check((voiceOffCfg["modalities"] as? [String]) == ["text"],
                  "WebRTC speakWhileExecuting=false uses [text] modalities")
        try check(VoiceSpeechOutput.naturalRate == AVSpeechUtteranceDefaultSpeechRate,
                  "VoiceSpeechOutput uses natural AVSpeechUtteranceDefaultSpeechRate")

        let speechOut = VoiceSpeechOutput()
        speechOut.appendDelta("先看一下屏幕。")
        speechOut.stopSpeaking()
        try check(!speechOut.isSpeaking, "VoiceSpeechOutput stopSpeaking clears speaking state immediately")
    }
}

// MARK: - R1: Zero-Regex Tokenizer, Validator & Drawing DSL

private extension SkydiveParityTests {
    @MainActor
    static func testTokenizerCommandAndDrawingDSL() throws {
        // 1. JSON object, JSON array, markdown fence
        let fencedArray = """
        ```json
        [
          {"kind":"move","x":120,"y":240,"speed":500},
          {"kind":"click","x":120,"y":240,"button":"middle","count":1}
        ]
        ```
        """
        let arrCmds = try CommandTokenizer.parse(fencedArray)
        try check(arrCmds.count == 2, "markdown-fenced JSON array decoded")
        if case .action(let moveAct) = arrCmds[0], case .action(let clickAct) = arrCmds[1] {
            try check(moveAct.kind == .move && moveAct.x == 120 && moveAct.y == 240 && moveAct.speed == 500, "JSON move")
            try check(clickAct.kind == .click && clickAct.button == "middle", "JSON middle click")
        } else {
            throw Failure.failed("expected two actions from JSON array")
        }

        // 2. Full Skydive Command DSL
        let commandDSL = """
        computer.move 150,250 @400
        move +25,-15 @200
        click right 2 300,400
        click_element 9
        double_click 110,220
        right_click 330,440
        triple_click 550,660
        middle_click 770,880
        mouse_down middle 200,300
        mouse_up middle 200,300
        confirm 650 400,500
        release
        drag 100,100 500,500 280
        scroll -240
        scroll -120,60 at 450,550
        type hello swift
        text 你好世界
        key CMD+SHIFT+P
        hotkey RETURN
        sleep
        sleep 350
        wait 500
        inspect
        inspect 220,330
        open Safari
        activate Notes
        search Swift 6
        done 任务已完成
        ask 请确认下一步
        speak 正在点击按钮
        """
        let parsedDSL = try Core.parseCommands(commandDSL)
        try check(parsedDSL.count == 30, "all 30 Skydive Command DSL lines decoded (got \(parsedDSL.count))")
        try check(parsedDSL[0] == .action(Action(kind: .move, x: 150, y: 250, speed: 400)), "absolute move + @speed")
        try check(parsedDSL[1] == .action(Action(kind: .move, x: 0, y: 0, dx: 25, dy: -15, relative: true, speed: 200)), "relative move + @speed")
        try check(parsedDSL[2] == .action(Action(kind: .click, x: 300, y: 400, count: 2, button: "right")), "click right 2")
        try check(parsedDSL[3] == .action(Action(kind: .clickElement, id: 9)), "click_element")
        try check(parsedDSL[4] == .action(Action(kind: .click, x: 110, y: 220, count: 2, button: "left")), "double_click")
        try check(parsedDSL[5] == .action(Action(kind: .click, x: 330, y: 440, count: 1, button: "right")), "right_click")
        try check(parsedDSL[6] == .action(Action(kind: .click, x: 550, y: 660, count: 3, button: "left")), "triple_click")
        try check(parsedDSL[7] == .action(Action(kind: .click, x: 770, y: 880, count: 1, button: "middle")), "middle_click")
        try check(parsedDSL[8] == .action(Action(kind: .mouseDown, x: 200, y: 300, button: "middle")), "mouse_down")
        try check(parsedDSL[9] == .action(Action(kind: .mouseUp, x: 200, y: 300, button: "middle")), "mouse_up")
        try check(parsedDSL[10] == .action(Action(kind: .confirm, x: 400, y: 500, ms: 650)), "confirm")
        try check(parsedDSL[11] == .action(Action(kind: .release)), "release")
        try check(parsedDSL[12] == .action(Action(kind: .drag, from: UnitPoint(100, 100), to: UnitPoint(500, 500), duration_ms: 280)), "drag")
        try check(parsedDSL[13] == .action(Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -240)), "scroll DY")
        try check(parsedDSL[14] == .action(Action(kind: .scroll, x: 450, y: 550, dx: 60, dy: -120)), "scroll DY,DX at X,Y")
        try check(parsedDSL[15] == .action(Action(kind: .text, text: "hello swift")), "type")
        try check(parsedDSL[16] == .action(Action(kind: .text, text: "你好世界")), "text")
        try check(parsedDSL[17] == .action(Action(kind: .key, keys: ["CMD", "SHIFT", "P"])), "key combo")
        try check(parsedDSL[18] == .action(Action(kind: .key, keys: ["RETURN"])), "hotkey RETURN")
        try check(parsedDSL[19] == .action(Action(kind: .wait, ms: 250)), "sleep default 250ms")
        try check(parsedDSL[20] == .action(Action(kind: .wait, ms: 350)), "sleep 350ms")
        try check(parsedDSL[21] == .action(Action(kind: .wait, ms: 500)), "wait 500ms")
        try check(parsedDSL[22] == .action(Action(kind: .inspect, x: 500, y: 500)), "inspect default")
        try check(parsedDSL[23] == .action(Action(kind: .inspect, x: 220, y: 330)), "inspect coords")
        try check(parsedDSL[24] == .action(Action(kind: .activate, app: "Safari")), "open -> activate")
        try check(parsedDSL[25] == .action(Action(kind: .activate, app: "Notes")), "activate")
        try check(parsedDSL[26] == .action(Action(kind: .search, text: "Swift 6")), "search")
        try check(parsedDSL[27] == .action(Action(kind: .done, summary: "任务已完成")), "done")
        try check(parsedDSL[28] == .action(Action(kind: .ask, question: "请确认下一步")), "ask")
        try check(parsedDSL[29] == .speech("正在点击按钮"), "speak")

        // 3. Full Skydive Drawing DSL + AnnotationOverlayController.apply (no NSPasteboard)
        let drawingDSL = """
        draw line red 4 @300 100,100 300,300
        polyline #ff00aa 2 100,100 200,200 300,150
        rectangle blue 3 100,100 400,300
        box green 200,200 500,400
        circle yellow 4 500,500 80
        arc cyan 3 @200 500,500,120,-90,180
        arrow orange 5 100,200 300,400
        text1 #112233ff 4 250,350:点击此处
        label white 2 100,100:说明文字
        bg on #00000080
        bg down
        bg move 200,200
        bg up
        bg off
        selection copy
        selection cut
        selection paste 300,300
        erase 300,300
        clear
        clearAnnotations
        """
        let drawCmds = try CommandTokenizer.parse(drawingDSL)
        try check(drawCmds.count == 20, "all 20 Skydive Drawing DSL lines decoded")

        let primitives: [DrawingPrimitive] = drawCmds.compactMap {
            if case .drawing(let p) = $0 { return p }
            return nil
        }
        try check(primitives.count == 20, "all 20 items are DrawingPrimitive")
        let pasteboardBefore = NSPasteboard.general.changeCount
        let overlay = AnnotationOverlayController()
        overlay.apply(primitives, in: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let pasteboardAfter = NSPasteboard.general.changeCount
        try check(pasteboardBefore == pasteboardAfter,
                  "AnnotationOverlayController.apply selection copy/cut/paste never touches NSPasteboard")
        overlay.clear()

        // 4. Malformed DSL & validation rejections + secret redaction
        let malformedInputs = [
            "click 1001,200",
            "click -5,200",
            "move -1001,50",
            "line #12345 100,100 200,200",
            "circle #zzzzzz 500,500 50",
            "line 100,100 200,200:forbidden_text",
            "circle 500,500 50:forbidden_text",
            "rectangle 10,10 200,200:forbidden_text",
            "text1 100,100:abc\u{202E}def",
            "type hello\u{2066}world",
            "type sk-proj-secret1234567890",
            "text1 100,100:sk-proj-secret1234567890",
            "text1 100,100:ark-secret1234567890",
            "arc 500,500,50,-400,90",
            "好的，我来打开设置。"
        ]
        for bad in malformedInputs {
            try rejects("malformed DSL '\(bad)'") {
                _ = try CommandTokenizer.parse(bad)
            }
        }
        let redactedTextItem = DrawingPrimitive.text1(
            point: UnitPoint(100, 100),
            text: "token: secretValue123",
            color: "red",
            size: 3
        ).annotationItem(in: CGRect(x: 0, y: 0, width: 1000, height: 800))
        try check(redactedTextItem?.label.contains("secretValue123") == false,
                  "DrawingPrimitive.text1 annotationItem redacts secrets")

        // 5. Rust Core.review parity for extended actions
        let moveRev = try Core.review(LocalReview(action: Action(kind: .move, x: 500, y: 500), bundle: "com.example.App", role: "", label: "", secure: false, strict: true, expected_app: true, explicit_text: false))
        let relRev = try Core.review(LocalReview(action: Action(kind: .release), bundle: "com.example.App", role: "", label: "", secure: false, strict: true, expected_app: true, explicit_text: false))
        let confirmRev = try Core.review(LocalReview(action: Action(kind: .confirm, x: 500, y: 500, ms: 400), bundle: "com.example.App", role: "AXButton", label: "Confirm", secure: false, strict: true, expected_app: true, explicit_text: false))
        try check(moveRev.decision == .allow && moveRev.effectiveRisk == .low, "move is low risk allow even in strict mode")
        try check(relRev.decision == .allow && relRev.effectiveRisk == .low, "release is low risk allow even in strict mode")
        try check(confirmRev.decision == .confirm && confirmRev.effectiveRisk == .medium, "confirm obeys click risk evaluation")
    }
}

// MARK: - R2: Local Computer Use Execution Primitives

private extension SkydiveParityTests {
    @MainActor
    static func testExecutionPrimitives(base: URL) async throws {
        // 1. ClickPacing quiet periods & cancel() interruption
        let pacing = ClickPacing(config: PacingConfig(
            clickQuietPeriodMs: 65,
            keyboardQuietPeriodMs: 40,
            pointerQuietPeriodMs: 25,
            textEventMilliseconds: 0.5
        ))
        try check(pacing.quietPeriod(for: .click) == .milliseconds(65) &&
                  pacing.quietPeriod(for: .keyboard) == .milliseconds(40) &&
                  pacing.quietPeriod(for: .pointer) == .milliseconds(25),
                  "ClickPacing quiet periods match config")
        let t0 = ContinuousClock.now
        try await pacing.waitQuietPeriod(.click)
        let elapsed = t0.duration(to: ContinuousClock.now)
        try check(elapsed >= .milliseconds(35), "ClickPacing waitQuietPeriod sleeps for quiet period")

        let cancelPacing = ClickPacing(config: PacingConfig(clickQuietPeriodMs: 800))
        cancelPacing.markCompleted(.click)
        let waiter = Task { try await cancelPacing.waitIfNeeded() }
        try await Task.sleep(for: .milliseconds(20))
        let cancelStart = ContinuousClock.now
        cancelPacing.cancel()
        waiter.cancel()
        _ = try? await waiter.value
        try check(cancelStart.duration(to: ContinuousClock.now) < .milliseconds(250),
                  "ClickPacing.cancel() interrupts pending quiet sleep promptly")

        // 2. DesktopText configurable delay & UTF-16 <= 20 chunking
        let dtDefault = DesktopText()
        let dtCustom = DesktopText(textEventMilliseconds: 2.5)
        try check(dtDefault.chunkDelay == .microseconds(250) && dtCustom.chunkDelay == .microseconds(2500),
                  "DesktopText configurable textEventMilliseconds")
        let mixed = "你好👨‍👩‍👧‍👦🚀" + String(repeating: "a", count: 35)
        let chunks = DesktopText.chunks(mixed)
        try check(chunks.allSatisfy { $0.count <= 20 } && chunks.map { String(decoding: $0, as: UTF16.self) }.joined() == mixed,
                  "DesktopText chunks <= 20 UTF-16 code units without breaking surrogates")

        // 3. VirtualInput CGEvent failure -> CptHIDPostEvent fallback transport + error propagation
        final class PayloadBox: @unchecked Sendable {
            var payloads = [HIDEventPayload]()
        }
        let box = PayloadBox()
        let fallbackInput = VirtualInput(
            cgPoster: { _ in false },
            transport: { payload in
                box.payloads.append(payload)
                return noErr
            }
        )
        let samplePayload = HIDEventPayload(kind: .leftMouseDown, location: CGPoint(x: 123, y: 456), buttonNumber: 0, clickState: 1)
        let sampleEvent = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: CGPoint(x: 123, y: 456), mouseButton: .left)
        let usedFallback = try fallbackInput.post(sampleEvent, payload: samplePayload)
        try check(usedFallback && box.payloads == [samplePayload],
                  "VirtualInput falls back to HID transport when CGEvent poster fails")

        let failingInput = VirtualInput(
            cgPoster: { _ in false },
            transport: { _ in OSStatus(-1) }
        )
        try rejects("VirtualInput throws when HID transport fails") {
            try failingInput.post(sampleEvent, payload: samplePayload)
        }

        // 4. HeldInputState + InputExecutor releaseAllHeld() / .release balanced unwinding
        let releaseBox = PayloadBox()
        let releaseTransport = VirtualInput(
            cgPoster: { _ in false },
            transport: { payload in
                releaseBox.payloads.append(payload)
                return noErr
            }
        )
        let held = HeldInputState()
        held.recordModifierDown(CGKeyCode(kVK_Command), flag: .maskCommand)
        held.recordKeyDown(CGKeyCode(kVK_ANSI_A))
        held.recordMouseDown(.left, at: CGPoint(x: 200, y: 300))
        try check(held.hasHeldInput && held.hasHeldMouseButton && held.primaryHeldButton == .left,
                  "HeldInputState tracks held buttons, keys, and modifiers")

        let exec = InputExecutor(isolated: true, pacing: ClickPacing(), heldState: held, virtualInput: releaseTransport)
        let frame = try Practice().render()
        let releaseMsg = try await exec.perform(Action(kind: .release), frame: frame, hit: nil)
        try check(!releaseMsg.isEmpty && !held.hasHeldInput && !held.hasHeldMouseButton,
                  "InputExecutor .release clears all held inputs")
        try check(releaseBox.payloads.map(\.kind) == [.leftMouseUp, .keyUp, .flagsChanged],
                  "releaseAllHeld unwinds mouse, key, and modifier flags in balanced order: \(releaseBox.payloads.map(\.kind))")
        _ = base
    }

    static func testDisplayGeometryAndSymbolicHotKeys() throws {
        // 1. Multi-display cpt_map & Quartz <-> Cocoa conversions
        let secondaryBounds = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        let mapped = DisplayGeometry.mapNormalized(x: 500, y: 250, in: secondaryBounds)
        try check(abs(mapped.x - (-960)) < 0.01 && abs(mapped.y - 150) < 0.01,
                  "DisplayGeometry.mapNormalized uses cpt_map across negative secondary display bounds: \(mapped)")

        let primaryH: CGFloat = 1080
        let quartzPt = CGPoint(x: 320, y: 200)
        let cocoaPt = DisplayGeometry.quartzToCocoa(point: quartzPt, primaryHeight: primaryH)
        try check(cocoaPt == CGPoint(x: 320, y: 880) &&
                  DisplayGeometry.cocoaToQuartz(point: cocoaPt, primaryHeight: primaryH) == quartzPt,
                  "DisplayGeometry point Quartz<->Cocoa round-trip")

        let quartzRect = CGRect(x: -500, y: 100, width: 400, height: 300)
        let cocoaRect = DisplayGeometry.quartzToCocoa(rect: quartzRect, primaryHeight: primaryH)
        try check(cocoaRect == CGRect(x: -500, y: 680, width: 400, height: 300) &&
                  DisplayGeometry.cocoaToQuartz(rect: cocoaRect, primaryHeight: primaryH) == quartzRect,
                  "DisplayGeometry rect Quartz<->Cocoa round-trip")

        let clamped = DisplayGeometry.clampQuartzPoint(CGPoint(x: 5000, y: -500), to: secondaryBounds)
        try check(clamped == CGPoint(x: secondaryBounds.maxX - 1, y: secondaryBounds.minY),
                  "DisplayGeometry.clampQuartzPoint clamps within display bounds")
        try check(!DisplayGeometry.activeDisplays().isEmpty, "DisplayGeometry.activeDisplays enumerates at least one display")

        // 2. SymbolicHotKeys safe query & parsing
        let mockEntries: [[String: Any]] = [
            [
                kHISymbolicHotKeyCode as String: kVK_Space,
                kHISymbolicHotKeyModifiers as String: cmdKey,
                kHISymbolicHotKeyEnabled as String: true
            ],
            [
                kHISymbolicHotKeyCode as String: kVK_ANSI_S,
                kHISymbolicHotKeyModifiers as String: cmdKey,
                kHISymbolicHotKeyEnabled as String: false
            ]
        ]
        try check(SymbolicHotKeys.assignment(["CMD", "SPACE"], in: mockEntries) == .enabled, "enabled CMD+SPACE detected")
        try check(SymbolicHotKeys.assignment(["CMD", "S"], in: mockEntries) == .free, "disabled hotkey reports .free")
        try check(SymbolicHotKeys.spotlightPreferenceMatches(nil), "nil spotlight pref uses macOS default")
        try check(!SymbolicHotKeys.spotlightPreferenceMatches(["enabled": false]), "disabled spotlight pref rejected")
        _ = SymbolicHotKeys.currentAssignment(for: ["CMD", "SPACE"])
        _ = SymbolicHotKeys.enabledHotKeys()
        _ = SymbolicHotKeys.isSpotlightEnabled()
        _ = SymbolicHotKeys.canSendSystemShortcut()
    }
}

// MARK: - R3 & R4: Minimalist Menu Bar UI, Capsule Auto-Hide & 0600 Vault

private extension SkydiveParityTests {
    @MainActor
    static func testMinimalistPopoverAndCapsuleVisibility(base: URL, key: String) throws {
        try check(WorkbenchSection.allCases == [.home, .models, .permissions] &&
                  WorkbenchSection.allCases.allSatisfy { WorkbenchSection(page: $0.page) == $0 },
                  "Menu sections round trip through Session.page")
        let session = Session(directory: base, ephemeral: true, client: Stub(), resolveProvider: { try Provider($0, token: key) })
        let hosting = NSHostingController(rootView: MenuPopoverView(state: session, modelConfigVM: ModelConfigViewModel()))
        let fitting = hosting.view.fittingSize
        try check(fitting.width <= 420 && fitting.height <= 520,
                  "MenuPopoverView remains compact (\(fitting.width)x\(fitting.height) <= 420x520)")

        // 2. CapsuleVisibilityController auto-hide & restore across all 3 reasons
        let vis = CapsuleVisibilityController()
        var visibilityEvents = [Bool]()
        vis.onVisibilityChanged = { visibilityEvents.append($0) }

        vis.setReason(.webrtcVideoTransmission, active: true)
        vis.setReason(.activeScreenCapture, active: true)
        try check(vis.isHidden && visibilityEvents == [true], "capsule hides on first active reason")
        vis.setReason(.webrtcVideoTransmission, active: false)
        try check(vis.isHidden, "capsule stays hidden while .activeScreenCapture remains active")
        vis.setReason(.osScreenSharing, active: true)
        vis.setReason(.activeScreenCapture, active: false)
        try check(vis.isHidden, "capsule stays hidden while .osScreenSharing remains active")
        vis.setReason(.osScreenSharing, active: false)
        try check(!vis.isHidden && visibilityEvents == [true, false], "capsule restores once all hide reasons clear")

        vis.setReason(.webrtcVideoTransmission, active: true)
        vis.reset()
        try check(!vis.isHidden && vis.hideReasons.isEmpty, "CapsuleVisibilityController.reset restores visibility")

        // 3. ScreenSharingMonitor.detectOSScreenSharing excludes own PID & ignores bare mirror / idle ControlCenter
        let ownPID: pid_t = 4242
        let ownSharingWindow: [String: Any] = [
            kCGWindowOwnerPID as String: ownPID,
            kCGWindowOwnerName as String: "ScreenSharingAgent",
            kCGWindowName as String: "Sharing"
        ]
        let idleControlCenter: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(100),
            kCGWindowOwnerName as String: "ControlCenter",
            kCGWindowName as String: "Sound"
        ]
        let regularWindow: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(200),
            kCGWindowOwnerName as String: "Finder",
            kCGWindowName as String: "Desktop"
        ]
        try check(!ScreenSharingMonitor.detectOSScreenSharing(in: [ownSharingWindow, idleControlCenter, regularWindow], excludingPID: ownPID),
                  "detectOSScreenSharing excludes own PID and idle ControlCenter/regular windows")

        let remoteAgent: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(500),
            kCGWindowOwnerName as String: "ScreenSharingAgent",
            kCGWindowName as String: ""
        ]
        let screenCaptureBar: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(501),
            kCGWindowOwnerName as String: "screencaptureui",
            kCGWindowName as String: "Screen Sharing",
            kCGWindowLayer as String: 25
        ]
        let activeCCRecording: [String: Any] = [
            kCGWindowOwnerPID as String: pid_t(502),
            kCGWindowOwnerName as String: "ControlCenter",
            kCGWindowName as String: "屏幕录制"
        ]
        try check(ScreenSharingMonitor.detectOSScreenSharing(in: [remoteAgent], excludingPID: ownPID) &&
                  ScreenSharingMonitor.detectOSScreenSharing(in: [screenCaptureBar], excludingPID: ownPID) &&
                  ScreenSharingMonitor.detectOSScreenSharing(in: [activeCCRecording], excludingPID: ownPID),
                  "detectOSScreenSharing detects ScreenSharingAgent, screencaptureui, and active ControlCenter indicator")
    }

    static func testVaultPermissionsAndSelfHealing(base: URL) throws {
        let vaultDir = base.appendingPathComponent("vault-healing-\(UUID().uuidString)", isDirectory: true)
        let credURL = vaultDir.appendingPathComponent("credentials.json")
        Vault.setDirectoryForTesting(vaultDir)
        defer { Vault.setDirectoryForTesting(nil) }

        let endpoint = "https://api.example.org/v1"
        try Vault.put("sk-vault-healing-test-9999", for: endpoint)

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: vaultDir.path)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: credURL.path)
        try check(((dirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777 == 0o700,
                  "Vault directory created with strict 0700 POSIX permissions")
        try check(((fileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777 == 0o600,
                  "credentials.json created with strict 0600 POSIX permissions")

        // Degrade permissions to 0755 / 0644 and verify Vault self-heals on read/configured check
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vaultDir.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: credURL.path)
        Vault.setDirectoryForTesting(vaultDir) // reset in-memory cache so loadLocked reads disk

        try check(Vault.configured(endpoint) && (try Vault.key(for: endpoint)) == "sk-vault-healing-test-9999",
                  "Vault loads key after permission degradation")
        let healedDirAttrs = try FileManager.default.attributesOfItem(atPath: vaultDir.path)
        let healedFileAttrs = try FileManager.default.attributesOfItem(atPath: credURL.path)
        try check(((healedDirAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777 == 0o700,
                  "Vault self-heals directory permissions back to 0700")
        try check(((healedFileAttrs[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777 == 0o600,
                  "Vault self-heals credentials.json permissions back to 0600")
    }
}

// MARK: - Gate 2 Permanent Bug Regression Tests

private extension SkydiveParityTests {
    @MainActor
    static func testGate2TokenizerAndDrawingRegressions() throws {
        // 1. Duplicate JSON keys inside drawing payloads MUST be rejected
        let dupLine = #"{"kind":"annotate","shape":"line","from":{"x":10,"x":900,"y":20},"to":{"x":30,"y":40}}"#
        let dupCircle = #"{"kind":"annotate","shape":"circle","center":{"x":500,"x":600,"y":500},"radius":50}"#
        let dupBox = #"{"kind":"annotate","shape":"box","x":10,"x":20,"y":30,"w":40,"h":50}"#
        for payload in [dupLine, dupCircle, dupBox] {
            try rejects("duplicate JSON keys in drawing '\(payload)'") {
                _ = try CommandTokenizer.parse(payload)
            }
        }

        // 2. Invalid drawing JSON MUST fail without falling back to Action.annotate
        let badLineBounds = #"{"kind":"annotate","shape":"line","x":900,"y":900,"w":200,"h":200}"#
        let badColorType = #"{"kind":"annotate","shape":"box","x":10,"y":20,"w":50,"h":50,"color":123}"#
        for payload in [badLineBounds, badColorType] {
            try rejects("invalid drawing JSON '\(payload)' must not fall back to Action.annotate") {
                _ = try CommandTokenizer.parse(payload)
            }
        }

        // 3. Generic sk-1234567890abcdef secret blocked by cpt_parse_dsl / CommandTokenizer.parse
        for secretLine in [
            "speak sk-1234567890abcdef",
            "text sk-1234567890abcdef",
            "text1 100,100:sk-1234567890abcdef"
        ] {
            try rejects("generic sk- secret blocked in '\(secretLine)'") {
                _ = try CommandTokenizer.parse(secretLine)
            }
        }

        // 4. Guide-mode annotate preserves label + color and guide tool schema exposes from/to/color
        let arrowAnnotate = #"{"kind":"annotate","shape":"arrow","x":500,"y":500,"color":"blue","label":"点这里"}"#
        let boxAnnotate = #"{"kind":"annotate","shape":"box","x":200,"y":300,"w":120,"h":60,"color":"green","label":"输入框"}"#
        let parsedArrow = try Core.parse(arrowAnnotate)
        try check(parsedArrow.kind == .annotate && parsedArrow.shape == "arrow" && parsedArrow.label == "点这里",
                  "Core.parse preserves arrow annotate label")
        let cmdsArrow = try CommandTokenizer.parse(arrowAnnotate)
        let cmdsBox = try CommandTokenizer.parse(boxAnnotate)
        if case .action(let actArrow) = cmdsArrow.first, case .action(let actBox) = cmdsBox.first {
            try check(actArrow.label == "点这里" && actBox.label == "输入框",
                      "CommandTokenizer preserves guide-mode annotate label with color")
        } else if case .drawing = cmdsArrow.first {
            // Also valid if decoded as drawing primitive when coordinates/fields map directly
        } else {
            throw Failure.failed("expected valid annotate decode for arrow/box")
        }

        for tool in [ModelClient.chatTool(guideMode: true), ModelClient.responsesTool(guideMode: true)] {
            let params: [String: Any]?
            if let fn = tool["function"] as? [String: Any] {
                params = fn["parameters"] as? [String: Any]
            } else {
                params = tool["parameters"] as? [String: Any]
            }
            let props = params?["properties"] as? [String: Any]
            try check(props?["from"] != nil && props?["to"] != nil && props?["color"] != nil,
                      "guideMode tool schema includes from, to, color")
        }
    }

    @MainActor
    static func testGate2SpokenStreamingAndEchoGate(key: String) async throws {
        // 1. SpokenDeltaFilter suppresses compact DSL forms & strips <think>...</think> across 1-char splits
        var filter = SpokenDeltaFilter()
        for ch in "<think>这是内部思考过程</think>正在点击。" {
            filter.push(String(ch))
        }
        filter.finish()
        try check(filter.drain() == "正在点击。",
                  "SpokenDeltaFilter strips <think>...</think> across 1-char chunks and preserves speech")

        for compactDSL in [
            "scroll-150\n",
            "scroll120,-30\n",
            "sleep450\n",
            "mousedown left 100,100\n",
            "mouseup left 100,100\n",
            "rect red 10,10 100,100\n",
            "background on black\n",
            "clearannotations\n"
        ] {
            var dslFilter = SpokenDeltaFilter()
            for ch in compactDSL {
                dslFilter.push(String(ch))
            }
            dslFilter.finish()
            try check(dslFilter.drain() == nil, "SpokenDeltaFilter suppresses compact DSL '\(compactDSL.trimmed)'")
        }

        // 2. ReplyStream.addResponsesObject emits .spokenDelta via spokenFilter.push
        var respObjStream = ReplyStream()
        let respPayload = #"""
        {"status":"completed","output":[{"type":"message","content":[{"type":"output_text","text":"正在为您执行。"}]},{"type":"function_call","call_id":"c1","name":"operate","arguments":"{\"kind\":\"done\",\"summary\":\"好\"}"}]}
        """#
        try respObjStream.add(Data(respPayload.utf8))
        try check(respObjStream.drainSpokenDelta() == "正在为您执行。",
                  "ReplyStream.addResponsesObject emits spokenDelta via spokenFilter.push")

        // 3. ModelClient.nextStreaming deduplicates speak line (emits .spokenDelta ONCE, not duplicate .command(.speech))
        let server = try LoopbackHTTPServer { _ in
            let sse1 = Data("data: {\"choices\":[{\"delta\":{\"content\":\"speak 马上就好。\\n\"}}]}\n\n".utf8)
            let sse2 = Data("data: {\"choices\":[{\"delta\":{\"content\":\"click 100,200\\n\"}}]}\n\n".utf8)
            let sse3 = Data("data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n".utf8)
            return ("200 OK", "text/event-stream", [sse1, sse2, sse3])
        }
        defer { server.close() }

        var prefs = Preferences()
        prefs.activeProvider = ProviderPreset(
            id: "dedup-loopback",
            name: "Dedup",
            baseURL: server.baseURL,
            apiProtocol: .chat,
            model: "qwen4-35b-a3b",
            useToolCalls: false,
            thinking: .off,
            builtIn: false
        )
        prefs.speakWhileExecuting = true
        let client = ModelClient()
        var spokenEvents = [String]()
        var speechCommands = [String]()
        var actionCommands = [Action]()
        _ = try await client.nextStreaming(
            provider: try Provider(prefs, token: key),
            input: "点一下",
            image: nil
        ) { ev in
            switch ev {
            case .spokenDelta(let s): spokenEvents.append(s)
            case .thinking, .turnMetadata, .siteStatus, .earlyClickPreview, .earlyAimPreview, .operateSay, .actionReady: break
            case .command(let cmd):
                switch cmd {
                case .speech(let s): speechCommands.append(s)
                case .action(let a): actionCommands.append(a)
                case .drawing, .replyUI: break
                }
            }
        }
        try check(spokenEvents == ["马上就好。\n"] && speechCommands.isEmpty && actionCommands.count == 1,
                  "nextStreaming deduplicates speak line: spoken=\(spokenEvents) speechCmds=\(speechCommands) actions=\(actionCommands.count)")

        // 4. VoiceInput speechOutput / echo gate lifecycle
        let voice = VoiceInput()
        var transitions = [Bool]()
        let prevObserver = voice.speechOutput.onSpeakingChanged
        voice.speechOutput.onSpeakingChanged = { active in
            prevObserver?(active)
            transitions.append(active)
        }
        voice.speechOutput.onSpeakingChanged?(true)
        voice.speechOutput.onSpeakingChanged?(false)
        voice.cancel()
        try check(transitions == [true, false] && !voice.speechOutput.isSpeaking,
                  "VoiceInput speechOutput speaking transitions and cancel() reset cleanly")
    }

    @MainActor
    static func testGate2ExecutionAndViewModelRegressions(base: URL, key: String) async throws {
        // 1. SkydiveRealtimeCoordinator cancel/interrupt/stop cleanup & onUnhighlight when disconnected
        let coord = SkydiveRealtimeCoordinator()
        var coordUnhighlights = 0
        coord.onUnhighlight = { coordUnhighlights += 1 }
        coord.interruptLocalAction(sendCancel: false)
        try check(coordUnhighlights >= 1, "interruptLocalAction calls onUnhighlight when disconnected")
        coord.cancelSynchronously()
        await coord.stopSession(preserveReservation: false)

        // 2. InputExecutor relative move +50,0 with isolated=true resolves from currentCursor (not hardware cursor)
        if AXIsProcessTrusted() {
            final class HIDRecorder: @unchecked Sendable {
                var payloads = [HIDEventPayload]()
            }
            let hidBox = HIDRecorder()
            let vi = VirtualInput(
                cgPoster: { _ in false },
                transport: { payload in
                    hidBox.payloads.append(payload)
                    return noErr
                }
            )
            let exec = InputExecutor(isolated: true, pacing: ClickPacing(config: PacingConfig(pointerQuietPeriodMs: 0)), heldState: HeldInputState(), virtualInput: vi)
            let moveRel = Action(kind: .move, dx: 50, dy: 0, relative: true, speed: 500)
            let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            let ax = AXContext(windowTitle: "Test", windowFrame: bounds, items: [], focusedRole: "", secure: false, focusedFrame: nil)
            var capturedGlide: (from: CGPoint, to: CGPoint)?
            _ = try await exec.performOnDisplay(
                moveRel,
                displayBounds: bounds,
                ax: ax,
                pid: getpid(),
                currentCursor: CGPoint(x: 200, y: 300),
                onGlide: { from, to, _, _ in
                    capturedGlide = (from, to)
                }
            )
            try check(capturedGlide?.from == CGPoint(x: 200, y: 300) && capturedGlide?.to == CGPoint(x: 250, y: 300),
                      "isolated relative move +50,0 resolves from virtual currentCursor: \(String(describing: capturedGlide))")
            try check(hidBox.payloads.isEmpty, "isolated relative move with onGlide posts zero hardware HID events")
        }

        // 3. ModelConfigViewModel preserves draft edits & discoveredModels across loadIfNeeded/tab switches
        let s = Session(directory: base, ephemeral: true, client: LegacyActionPlannerStub(), resolveProvider: { try Provider($0, token: key) })
        let vm = ModelConfigViewModel()
        vm.loadIfNeeded(from: s)
        vm.form.activeProvider.model = "unsaved-draft-model"
        vm.modelQuery = "vl"
        vm.discoveredModels = [DiscoveredModel(id: "qwen4-35b-a3b", capability: .vision)]
        // Simulate recreating / re-appearing tab after switching away & back
        vm.loadIfNeeded(from: s)
        try check(vm.form.activeProvider.model == "unsaved-draft-model" && vm.modelQuery == "vl" && vm.discoveredModels.count == 1,
                  "ModelConfigViewModel preserves unsaved drafts and fetched catalog across tab switches")
        s.notice = "旧的提示"
        s.notice = ""
        vm.feedback = ModelConfigViewModel.Feedback(text: "已安全保存 (0600)", isPositive: true)
        try check(s.notice.isEmpty && vm.feedback?.text == "已安全保存 (0600)",
                  "clearing state.notice prevents shadowing ModelConfigViewModel.feedback")
    }

    @MainActor
    static func testFinalPurificationRegressions() async throws {
        // 1. CptHIDPostEvent validates IOGPoint int16 bounds and rejects NaN / out-of-range coordinates
        let tooLarge = CptHIDPostEvent(1, 40000.0, 0.0, true, 0, 0, 0, 1, 0, 0)
        let tooSmall = CptHIDPostEvent(1, -40000.0, 0.0, true, 0, 0, 0, 1, 0, 0)
        let nanCoord = CptHIDPostEvent(1, 0.0, Double.nan, true, 0, 0, 0, 1, 0, 0)
        try check(tooLarge == KERN_INVALID_ARGUMENT &&
                  tooSmall == KERN_INVALID_ARGUMENT &&
                  nanCoord == KERN_INVALID_ARGUMENT,
                  "CptHIDPostEvent rejects out-of-int16 and NaN coordinates with KERN_INVALID_ARGUMENT")

        // 2. SkydiveRealtimeCoordinator cleanup & relative move single-glide + scroll fallback checks
        let coord = SkydiveRealtimeCoordinator()
        var coordUnhighlights = 0
        coord.onUnhighlight = { coordUnhighlights += 1 }
        coord.cancelSynchronously()
        coord.interruptLocalAction(sendCancel: false)
        await coord.stopSession(preserveReservation: false)
        try check(coordUnhighlights >= 1, "SkydiveRealtimeCoordinator unwinds cleanly and invokes onUnhighlight when disconnected")

        if AXIsProcessTrusted() {
            final class HIDRecorder: @unchecked Sendable {
                var payloads = [HIDEventPayload]()
            }
            let hidBox = HIDRecorder()
            let vi = VirtualInput(
                cgPoster: { _ in false },
                transport: { payload in
                    hidBox.payloads.append(payload)
                    return noErr
                }
            )
            let exec = InputExecutor(isolated: true, pacing: ClickPacing(config: PacingConfig(pointerQuietPeriodMs: 0)), heldState: HeldInputState(), virtualInput: vi)
            let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
            let ax = AXContext(windowTitle: "Test", windowFrame: bounds, items: [], focusedRole: "", secure: false, focusedFrame: nil)

            // Chained relative moves: single onGlide invocation per move (no double-glide), retaining cursorPosition
            var cursorPos: CGPoint? = CGPoint(x: 200, y: 300)
            var glideCount = 0
            _ = try await exec.performOnDisplay(
                Action(kind: .move, dx: 50, dy: 0, relative: true, speed: 500),
                displayBounds: bounds,
                ax: ax,
                pid: getpid(),
                currentCursor: cursorPos,
                onGlide: { from, to, _, _ in
                    glideCount += 1
                    try check(from == CGPoint(x: 200, y: 300) && to == CGPoint(x: 250, y: 300),
                              "first relative move glides from 200,300 -> 250,300")
                },
                moveIndicator: { p in cursorPos = p }
            )
            _ = try await exec.performOnDisplay(
                Action(kind: .move, dx: 0, dy: -40, relative: true, speed: 500),
                displayBounds: bounds,
                ax: ax,
                pid: getpid(),
                currentCursor: cursorPos,
                onGlide: { from, to, _, _ in
                    glideCount += 1
                    try check(from == CGPoint(x: 250, y: 300) && to == CGPoint(x: 250, y: 260),
                              "chained relative move uses retained cursorPosition 250,300 -> 250,260")
                },
                moveIndicator: { p in cursorPos = p }
            )
            try check(glideCount == 2 && cursorPos == CGPoint(x: 250, y: 260),
                      "each relative move invokes onGlide exactly once without double-gliding")

            // Scroll goes directly through VirtualInput without abs(dy) >= 200 threshold interception
            hidBox.payloads.removeAll()
            let scrollResult = try await exec.performOnDisplay(
                Action(kind: .scroll, x: 500, y: 500, dx: 12, dy: -50),
                displayBounds: bounds,
                ax: ax,
                pid: getpid()
            )
            try check(scrollResult == "已滚动" &&
                      hidBox.payloads.contains(where: { $0.kind == .scrollWheel && $0.scrollDeltaY == -50 && $0.scrollDeltaX == 12 }),
                      "scroll dy=-50 dispatches via VirtualInput without abs(dy)>=200 threshold interception")

            // Large scroll dy=-400 also prefers VirtualInput when transport succeeds
            hidBox.payloads.removeAll()
            let largeScroll = try await exec.performOnDisplay(
                Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -400),
                displayBounds: bounds,
                ax: ax,
                pid: getpid()
            )
            try check(largeScroll == "已滚动" &&
                      hidBox.payloads.contains(where: { $0.kind == .scrollWheel && $0.scrollDeltaY == -400 }),
                      "scroll dy=-400 dispatches via VirtualInput first rather than bypassing to AXScrollByPage")
        }
    }

    /// Permanent regression tests for live user-reported scenarios:
    /// 1) Pretty-printed multi-line JSON preceded by spoken preamble + stringified coords + `click_point` + `intent`/`thought`;
    /// 2) Music playback toggle ("播放吧" / "播放一下吧") deterministic MediaIntent + background song-lyric rejection;
    /// 3) Independent dual-API Vault slots (`Vault.put` vs `Vault.putSpeechKey`) + model import readiness badges;
    /// 4) Multi-frame visual self-correction request payload (`previousImage` + current `image`) + Skydive mini-capsule sizing.
    @MainActor
    static func testUserLiveScenarioRegressions(base: URL, key: String) async throws {
        // 1. Multi-line pretty-printed JSON after spoken preamble + `click_point` + stringified coordinates + `intent`/`thought`
        let prettyWithPreamble = """
        正在新建标签页打开哔哩哔哩
        {
          "kind": "click_point",
          "x": "703",
          "y": "45",
          "intent": "新建标签页",
          "thought": "先点击新建标签按钮或改用快捷键 CMD+T"
        }
        """
        let parsedCmds = try CommandTokenizer.parse(prettyWithPreamble)
        try check(parsedCmds.count == 2, "preamble + pretty multi-line JSON parses into 2 commands, got \(parsedCmds.count)")
        if case .action(let act) = parsedCmds[1] {
            try check(act.kind == .click && act.x == 703 && act.y == 45,
                      "click_point with stringified x/y normalizes to click(703,45)")
        } else {
            throw Failure.failed("expected second command to be .action")
        }

        // Verify ReplyStream extracts `intent` and `thought` for the Skydive mini-capsule thinking loop
        var rs = ReplyStream()
        let chunk = try JSONSerialization.data(withJSONObject: [
            "choices": [[
                "message": [
                    "tool_calls": [[
                        "index": 0,
                        "id": "call_think_1",
                        "function": [
                            "name": "operate",
                            "arguments": #"{"kind":"key","keys":["ESC"],"intent":"关闭误触弹窗","thought":"误开了新建文件框，先按ESC关闭"}"#
                        ]
                    ]]
                ],
                "finish_reason": "tool_calls"
            ]]
        ])
        try rs.add(chunk)
        let meta = rs.thinkingMetadata()
        try check(meta.intent == "关闭误触弹窗" && meta.thought?.contains("ESC") == true,
                  "ReplyStream extracts intent and thought metadata: \(meta)")
        let escAct = try rs.action()
        try check(escAct.kind == .key && escAct.keys == ["ESC"], "compatible action parses cleanly alongside intent/thought")

        // 2. Music playback toggle ("播放吧") & song-lyric ambient filter
        try check(MediaIntent.parse("播放吧") == .resume &&
                  MediaIntent.parse("播放一下吧") == .resume &&
                  MediaIntent.parse("开始播放音乐吧") == .resume &&
                  MediaIntent.parse("暂停一下吧") == .pause,
                  "MediaIntent recognizes colloquial '播放吧' / '播放一下吧' so transport never loops Play/Pause")
        try check(!SpeechCommands.isConversationalSpeech("假如把犯得起的错能错的都错过") &&
                  !SpeechCommands.isConversationalSpeech("应该还来得及去悔过"),
                  "ambient song lyrics without assistant/question markers are rejected")
        try check(SpeechCommands.isConversationalSpeech("你能做什么？") &&
                  SpeechCommands.isConversationalSpeech("128乘以4等于多少"),
                  "genuine user conversational questions are accepted")

        // 3. Independent Dual-API Vault isolation (Brain Key vs Speech Key, even on same or separate endpoints)
        let vaultDir = base.appendingPathComponent("dual_vault_test", isDirectory: true)
        Vault.setDirectoryForTesting(vaultDir)
        defer { Vault.setDirectoryForTesting(nil) }
        let sameHost = "https://dashscope.aliyuncs.com/compatible-mode/v1"
        let arkHost = "https://ark.cn-beijing.volces.com/api/plan/v3"
        try Vault.put("sk-brain-primary-123456789", for: arkHost)
        try Vault.put("sk-bailian-brain-123456789", for: sameHost)
        try Vault.putSpeechKey("sk-bailian-speech-987654321", for: sameHost)
        try check(try Vault.key(for: arkHost) == "sk-brain-primary-123456789", "Ark brain key isolated")
        try check(try Vault.key(for: sameHost) == "sk-bailian-brain-123456789", "Bailian brain key untouched by speech key")
        try check(try Vault.speechKey(for: sameHost) == "sk-bailian-speech-987654321", "Dedicated speech key isolated on same host")
        Vault.clearSpeechKey(for: sameHost)
        try check(try Vault.speechKey(for: sameHost) == "sk-bailian-brain-123456789", "Clearing dedicated speech key falls back cleanly")

        // Model import readiness badges
        try check(DiscoveredModel(id: "qwen3.5-omni-plus-realtime", capability: .realtime).importBadgeText.contains("可导入") &&
                  DiscoveredModel(id: "qwen4-max", capability: .vision).importBadgeText.contains("多模态视觉") &&
                  DiscoveredModel(id: "qwen-audio-3.1-asr-flash", capability: .textOnly).importBadgeText.contains("语音识别ASR"),
                  "DiscoveredModel import readiness badges distinguish realtime, vision, and speech ASR")

        // 4. Multi-frame visual self-correction request payload & Skydive mini-capsule compact sizing
        let client = ModelClient()
        var multiPrefs = Preferences()
        multiPrefs.activeProvider.baseURL = "https://api.example.com/v1"
        multiPrefs.activeProvider.model = "vision-model"
        multiPrefs.activeProvider.useToolCalls = true
        let req = try client.request(
            provider: Provider(multiPrefs, token: key),
            input: "新建文件夹",
            image: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            previousImage: Data([0xFF, 0xD8, 0x00, 0xD9])
        )
        let reqJSON = try JSONSerialization.jsonObject(with: req.httpBody!) as? [String: Any]
        let msgs = reqJSON?["messages"] as? [[String: Any]]
        let userBlocks = msgs?.last?["content"] as? [[String: Any]] ?? []
        let imageBlocks = userBlocks.filter { ($0["type"] as? String) == "image_url" }
        try check(imageBlocks.count == 2, "Multi-frame visual self-correction sends both previousImage and current image (\(imageBlocks.count))")

        let s = Session(directory: base, ephemeral: true, client: LegacyActionPlannerStub(), resolveProvider: { try Provider($0, token: key) })
        let idleHUDSize = HUD.preferredSize(for: s)
        try check(idleHUDSize.width <= 240 && idleHUDSize.height <= 44, "Idle Skydive micro-pill stays ultra-compact: \(idleHUDSize)")
        s.listening = true
        s.capsuleIntentTag = "新建文件夹"
        let activeHUDSize = HUD.preferredSize(for: s)
        try check(activeHUDSize.width <= 340 && activeHUDSize.height <= 80, "Active thinking micro-capsule stays compact without reply bubble: \(activeHUDSize)")

        // 5. Greeting prefix stripping, unpunctuated mid-speech earlyClause, video-card AXLink swap & compatible label repair
        try check(SpokenPrefix.clean("你好，帮我打开我的优酷视频") == "帮我打开我的优酷视频",
                  "SpokenPrefix strips leading greeting before command")
        var midCursor = TranscriptCursor()
        _ = midCursor.update(SpeechPacket(text: "打开优酷视频播放名侦", parts: [], last: false), settled: false, speedProfile: .standard)
        let early = midCursor.update(SpeechPacket(text: "打开优酷视频播放名侦探柯南", parts: [], last: false), settled: false, speedProfile: .standard)
        try check(early == ["打开优酷视频"], "Unpunctuated launch+verb emits earlyClause mid-speech (standard): \(early)")
        var turboMidCursor = TranscriptCursor()
        try check(turboMidCursor.update(SpeechPacket(text: "打开优酷视频播放名侦", parts: [], last: false), settled: false) == ["打开优酷视频"],
                  "Unpunctuated launch+verb emits earlyClause on 1st partial under ultraFast")
        var nounCursor = TranscriptCursor()
        _ = nounCursor.update(SpeechPacket(text: "打开音乐播放器", parts: [], last: false), settled: false)
        let nounEarly = nounCursor.update(SpeechPacket(text: "打开音乐播放器", parts: [], last: false), settled: false)
        try check(nounEarly.isEmpty, "播放器 noun suffix must never prematurely split")

        let cardLinkA = AXItem(id: 1, role: "AXLink", label: "名侦探柯南", frame: CGRect(x: 200, y: 310, width: 212, height: 170), canPress: true)
        let cardLinkB = AXItem(id: 2, role: "AXLink", label: "", frame: CGRect(x: 210, y: 320, width: 192, height: 120), canPress: true)
        try check(AXItem.linkAppearedOrDisappeared(cardLinkA, cardLinkB, at: CGPoint(x: 306, y: 394.5)),
                  "AXLink->AXLink cover/title card swap permits 3-frame visual pixel fallback")
        let repairedWithLabel = try Core.parse(#"{"kind":"click","x":249,"y":413,"label":"名侦探柯南","intent":"点击视频","thought":"定位正片卡片"}"#)
        try check(repairedWithLabel.kind == .click && repairedWithLabel.x == 249 && repairedWithLabel.y == 413,
                  "Core.parse repairs non-annotate click with descriptive label/intent/thought")

        // 6. Universal lazy-hydrated in-page control tolerance, DashScope `.delta` `stash` 4-clause progressive split,
        //    VAD-clipped "后点击..." recovery, bundle-ID browser aliases, and operate tool argument disambiguation
        let inPageSearchField = AXItem(id: 5, role: "AXTextField", label: "搜索", frame: CGRect(x: 620, y: 136, width: 340, height: 36), canPress: false)
        let searchPt = CGPoint(x: 792.33, y: 152.96)
        try check(AXItem.controlHydrated(nil, inPageSearchField, at: searchPt) &&
                  AXItem.controlHydrated(inPageSearchField, nil, at: searchPt) &&
                  !AXItem.controlHydrated(nil, inPageSearchField, at: CGPoint(x: 50, y: 50)),
                  "controlHydrated admits lazy DOM AXTextField hydration at verified target point only")

        let chromeTarget = AppTarget(id: "com.google.Chrome", name: "Google Chrome", path: URL(fileURLWithPath: "/Applications/Google Chrome.app"), handlesWeb: true)
        try check(chromeTarget.matches("谷歌浏览器") && chromeTarget.onlyLaunch("打开谷歌浏览器"),
                  "com.google.Chrome bundle resolves localized '谷歌浏览器' in 0ms")
        try check(SpokenPrefix.clean("后点击第二行第四个视频") == "点击第二行第四个视频" &&
                  SpokenPrefix.clean("后退") == "后退",
                  "SpokenPrefix recovers VAD-clipped '后点击...' without stripping '后退'")

        let rtcCoord = SkydiveRealtimeCoordinator()
        var progressiveUtterances = [String]()
        var speechCmds = SpeechCommands()
        rtcCoord.onUtterance = { clause, _ in
            let accepted = speechCmds.accept(clause, apps: [chromeTarget], hasContext: !progressiveUtterances.isEmpty)
            progressiveUtterances.append(contentsOf: accepted)
        }
        rtcCoord.ingestSpeechEventForTest(["type": "input_audio_buffer.speech_started", "item_id": "item_long_4"])
        for stash in [
            "你好，帮我打开谷歌浏览器，搜索",
            "你好，帮我打开谷歌浏览器，搜索哔哩",
            "你好，帮我打开谷歌浏览器，搜索哔哩哔哩，在哔",
            "你好，帮我打开谷歌浏览器，搜索哔哩哔哩，在哔哩",
            "你好，帮我打开谷歌浏览器，搜索哔哩哔哩，在哔哩哔哩里面搜索名侦探柯南，然后点",
            "你好，帮我打开谷歌浏览器，搜索哔哩哔哩，在哔哩哔哩里面搜索名侦探柯南，然后点击"
        ] {
            rtcCoord.ingestSpeechEventForTest([
                "type": "conversation.item.input_audio_transcription.delta",
                "item_id": "item_long_4",
                "text": "",
                "stash": stash
            ])
        }
        try check(progressiveUtterances.count == 3 &&
                  progressiveUtterances[0].contains("打开谷歌浏览器") &&
                  progressiveUtterances[1] == "搜索哔哩哔哩" &&
                  progressiveUtterances[2] == "在哔哩哔哩里面搜索名侦探柯南",
                  "First 3 clauses dispatch progressively mid-speech via .delta stash even after leading '你好，': \(progressiveUtterances)")
        rtcCoord.ingestSpeechEventForTest([
            "type": "conversation.item.input_audio_transcription.completed",
            "item_id": "item_long_4",
            "transcript": "你好，帮我打开谷歌浏览器，搜索哔哩哔哩，在哔哩哔哩里面搜索名侦探柯南，然后点击第二行第四个视频。"
        ])
        try check(progressiveUtterances.count == 4 &&
                  progressiveUtterances[3] == "然后点击第二行第四个视频",
                  "Final tail clause dispatches once without replaying early clauses: \(progressiveUtterances)")

        let sanitizedMixed = ReplyStream.sanitizeOperateArguments(#"{"kind":"click","x":539,"y":160,"id":5,"app":"Google Chrome","keys":[]}"#)
        let parsedMixed = try Core.parse(sanitizedMixed)
        try check(parsedMixed.kind == .click && parsedMixed.x == 539 && parsedMixed.y == 160 && parsedMixed.id == nil,
                  "sanitizeOperateArguments resolves mixed click(x,y,id,app,keys) on attempt 1")
        let sanitizedElemXY = ReplyStream.sanitizeOperateArguments(#"{"kind":"click_element","x":539,"y":160,"intent":"点击搜索框"}"#)
        let parsedElemXY = try Core.parse(sanitizedElemXY)
        try check(parsedElemXY.kind == .click && parsedElemXY.x == 539 && parsedElemXY.y == 160,
                  "sanitizeOperateArguments promotes click_element(x,y) without id to click(x,y)")
        let sanitizedOmniPair = ReplyStream.sanitizeOperateArguments(#"{"kind":"click","x":[195,377],"y":[377,377],"intent":"点击链接"}"#)
        let parsedOmniPair = try Core.parse(sanitizedOmniPair)
        try check(parsedOmniPair.kind == .click && parsedOmniPair.x == 195 && parsedOmniPair.y == 377,
                  "sanitizeOperateArguments unpacks Qwen-Omni [px,py] coordinate arrays")
        let dupUntouched = ReplyStream.sanitizeOperateArguments(#"{"kind":"click","x":10,"x":90,"y":50}"#)
        try check((try? Core.parse(dupUntouched)) == nil,
                  "sanitizeOperateArguments preserves strict duplicate-key rejection")
    }

    @MainActor
    static func testCrossProviderGroundingAndEpisodeContinuationRegressions(base: URL, key: String) throws {
        // 1. Long-speech hesitation & trailing-clause continuation ("我想看... 呃，名侦探柯南的第六百三十一集")
        let youku = AppTarget(id: "com.youku.mac", name: "优酷", path: URL(fileURLWithPath: "/Applications/优酷.app"))
        var sc = SpeechCommands()
        let first = sc.accept("帮我打开我的优酷视频", apps: [youku], hasContext: false)
        try check(first == ["帮我打开我的优酷视频"], "App launch clause accepted: \(first)")
        let heldStub = sc.accept("然后我想看我的", apps: [youku], hasContext: true)
        try check(heldStub.isEmpty && sc.pending != nil && sc.holdsIncompleteVerbStub,
                  "Incomplete verb stub '然后我想看我的' is held across hesitation pause without premature dispatch")
        let completed = sc.accept("呃，名侦探柯南的第六百三十一集", apps: [youku], hasContext: true)
        try check(completed.count == 1 &&
                  SearchSequence.episodeLabel(completed[0]) == "631",
                  "Trailing episode clause merges with held verb stub instead of dropping as asr.ignored: \(completed)")

        // Standalone transport commands ("播放", "暂停播放") must NOT be held as incomplete stubs
        var transportSC = SpeechCommands()
        try check(transportSC.accept("播放", apps: [youku], hasContext: true) == ["播放"] &&
                  transportSC.accept("暂停播放", apps: [youku], hasContext: true) == ["暂停播放"],
                  "Standalone transport commands dispatch immediately")

        // 2. Universal series + episode parsing (explicit search + watch follow-up, single-clause watch+title+episode, zero-digit Chinese spellOut)
        let explicitSeq = SearchSequence.parse("搜索《名侦探柯南》，我要看第 631 集", target: youku)
        try check(explicitSeq?.command.query == "名侦探柯南" &&
                  SearchSequence.episodeLabel(explicitSeq?.followUp ?? "") == "631",
                  "Explicit search + '我要看第 631 集' splits cleanly: \(String(describing: explicitSeq))")
        let directSeq = SearchSequence.parse(completed[0], target: youku)
        try check(directSeq?.command.query == "名侦探柯南" &&
                  SearchSequence.episodeLabel(directSeq?.followUp ?? "") == "631",
                  "Single-clause '我想看...名侦探柯南的第六百三十一集' extracts pure query '名侦探柯南' + episode 631: \(String(describing: directSeq))")
        try check(SearchSequence.episodeLabel("播放第二百零五集") == "205" &&
                  SearchSequence.episodeLabel("我想看，呃，名侦探柯南的第二百零五集") == "205" &&
                  SearchSequence.episodeLabel("我要看第631集") == "631" &&
                  SearchSequence.episodeLabel("播放第一千二集") == nil,
                  "Zero-containing Chinese numerals and hesitation-comma episode labels round-trip while ambiguous shorthand stays rejected")

        let outerVideoCard = AXItem(id: 3, role: "AXLink", label: "名侦探柯南 1996 动漫 · 全1100+集", frame: CGRect(x: 180, y: 310, width: 420, height: 180), canPress: true)
        let innerPosterLink = AXItem(id: 0, role: "AXLink", label: "立即播放", frame: CGRect(x: 260, y: 375, width: 110, height: 38), canPress: true)
        let sameSizeDisjointCard = AXItem(id: 4, role: "AXLink", label: "海贼王 1999 动漫", frame: CGRect(x: 180, y: 310, width: 420, height: 180), canPress: true)
        try check(AXItem.sameHit(outerVideoCard, innerPosterLink) &&
                  !AXItem.sameHit(outerVideoCard, sameSizeDisjointCard),
                  "Nested child AXLink inside video card passes hit-test while same-rect replaced card stays rejected")

        // 3. SpeechSteering queues affirmative sequential follow-ups ("搜索...", "我要看第631集") instead of aborting active steps
        let steer = SpeechSteering()
        try check(steer.classify("搜索《名侦探柯南》，我要看第 631 集", active: "帮我打开优酷视频", queued: nil, target: youku, apps: [youku]) == .queue &&
                  steer.classify("我要看第 631 集", active: "搜索《名侦探柯南》", queued: nil, target: youku, apps: [youku]) == .queue,
                  "Sequential search+episode follow-up queues cleanly in FIFO order without aborting active work")

        // 4. Cross-provider WebRTC grounding model (e.g. Bailian WebRTC qwen3.8-omni-flash-realtime + OpenAI GPT-6 Luna on bare domain)
        let vaultDir = base.appendingPathComponent("cross_provider_vault_\(UUID().uuidString)", isDirectory: true)
        Vault.setDirectoryForTesting(vaultDir)
        defer { Vault.setDirectoryForTesting(nil) }

        try Vault.put("sk-bailian-rtc-key", for: "https://dashscope.aliyuncs.com/compatible-mode/v1")
        try Vault.put("sk-openai-gpt6-key", for: "https://api.relay.example.org")
        try check(Vault.configured("https://api.relay.example.org") &&
                  Vault.configured("https://api.relay.example.org/v1") &&
                  (try Vault.key(for: "https://api.relay.example.org/v1")) == "sk-openai-gpt6-key",
                  "Vault seamlessly resolves bare-domain and /v1 sibling credentials")
        try check(try Endpoint.httpAPIBase("https://api.relay.example.org") == "https://api.relay.example.org/v1" &&
                  (try Endpoint.httpAPIBase("https://dashscope.aliyuncs.com/compatible-mode/v1")) == "https://dashscope.aliyuncs.com/compatible-mode/v1",
                  "Endpoint.httpAPIBase appends /v1 only on bare host origins")

        var prefs = Preferences()
        let rtcMain = ProviderPreset(
            id: "bailian-rtc-main",
            name: "百炼 WebRTC",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "gpt-6-luna",
            useToolCalls: true,
            thinking: .off,
            builtIn: false,
            groundingProviderID: "openai-gpt6-grounding"
        )
        let gpt6Grounding = ProviderPreset(
            id: "openai-gpt6-grounding",
            name: "OpenAI GPT-6",
            baseURL: "https://api.relay.example.org",
            apiProtocol: .chat,
            model: "gpt-6-luna",
            fallbackModel: "gpt-6.2-sol",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        prefs.providers = [rtcMain, gpt6Grounding]
        prefs.activeProviderID = "bailian-rtc-main"

        try check(prefs.usesWebRTCVoiceSession &&
                  prefs.effectiveWebRTCEndpoint == "https://dashscope.aliyuncs.com/compatible-mode/v1" &&
                  prefs.effectiveWebRTCModel == "qwen3.8-omni-flash-realtime",
                  "Primary WebRTC session stays bound to Bailian Realtime model")

        let groundingPrefs = prefs.groundingPreferences(overrideModel: prefs.effectiveGroundingModel, thinking: .off)
        let groundingProvider = try Provider(groundingPrefs)
        try check(groundingProvider.preferences.activeProviderID == "openai-gpt6-grounding" &&
                  groundingProvider.preferences.model == "gpt-6-luna" &&
                  groundingProvider.preferences.apiProtocol == .chat &&
                  groundingProvider.token == "sk-openai-gpt6-key",
                  "Cross-provider grounding resolves GPT-6 Luna with OpenAI endpoint & independent API key")

        let req = try ModelClient().request(provider: groundingProvider, input: "测试", image: Data([0xFF, 0xD8, 0xFF]), previousImage: Data([0xFF, 0xD8, 0xFF]))
        try check(req.url?.absoluteString == "https://api.relay.example.org/v1/chat/completions",
                  "ModelClient request targets https://api.relay.example.org/v1/chat/completions: \(String(describing: req.url))")
        let reqBodyStr = req.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        try check(reqBodyStr.contains("上一帧画面") && reqBodyStr.contains("当前最新画面"),
                  "Dual-frame visual self-correction attaches both previousImage and current image")

        let crossKindMixed = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","target":[537,74],"text":"名侦探柯南","ms":200,"dx":10,"keys":["RETURN"],"thought":"先点击搜索框"}"#
        )
        let parsedCrossKind = try Core.parse(crossKindMixed)
        try check(parsedCrossKind.kind == .click && parsedCrossKind.x == 537 && parsedCrossKind.y == 74 && parsedCrossKind.text == nil,
                  "sanitizeOperateArguments strips cross-kind text/ms/dx/keys and unpacks target:[x,y]")

        let wideSpanSearchBox = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","x":[420,620],"y":160,"thought":"点击网页宽搜索框中心"}"#
        )
        let parsedWideSpan = try Core.parse(wideSpanSearchBox)
        try check(parsedWideSpan.kind == .click && parsedWideSpan.x == 520 && parsedWideSpan.y == 160,
                  "sanitizeOperateArguments computes midpoint for wide horizontal span x:[x1,x2] + scalar y:160")

        let duplicatedPointPair = ReplyStream.sanitizeOperateArguments(
            #"{"kind":"click","x":[25,186],"y":[25,186],"thought":"点击左侧源代码管理图标"}"#
        )
        let parsedDupPair = try Core.parse(duplicatedPointPair)
        try check(parsedDupPair.kind == .click && parsedDupPair.x == 25 && parsedDupPair.y == 186,
                  "sanitizeOperateArguments unpacks duplicated [px,py] point pair x:[25,186], y:[25,186] -> (25, 186)")

        let multilineConcatenatedDone = ReplyStream.sanitizeOperateArguments(
            "{\"thought\":\"核对完毕\"}\n{\"kind\":\"done\",\"summary\":\"已成功进入第632集\n正在播放\"}"
        )
        let parsedDone = try CommandTokenizer.parse(multilineConcatenatedDone)
        try check(parsedDone.count == 1,
                  "sanitizeOperateArguments repairs concatenated JSON objects and unescaped newlines in summary")
        _ = key
    }

    @MainActor
    static func testCustomSpeechThinkingOutputModeAndFeedbackRegressions(base: URL, key: String) async throws {
        // 1. Custom Speech channel: endpointURL bare-origin /v1 auto-append, WAV RIFF framing, JSON parse, Preferences round-trip
        let sttURL = try OpenAITranscriptionSpeech.endpointURL(baseURL: "https://api.relay.example.org")
        try check(sttURL.absoluteString == "https://api.relay.example.org/v1/audio/transcriptions",
                  "Custom STT appends /v1/audio/transcriptions on bare host: \(sttURL)")
        let localSTTURL = try OpenAITranscriptionSpeech.endpointURL(baseURL: "http://127.0.0.1:8000/v1")
        try check(localSTTURL.absoluteString == "http://127.0.0.1:8000/v1/audio/transcriptions",
                  "Custom STT preserves local HTTP /v1 endpoint: \(localSTTURL)")

        let pcmSample = Data([0x00, 0x10, 0xFF, 0x0F, 0x20, 0x08, 0xE0, 0xF7])
        let wav = OpenAITranscriptionSpeech.makeWAV(pcm16Mono16k: pcmSample)
        try check(wav.count == 44 + pcmSample.count &&
                  String(data: wav.prefix(4), encoding: .ascii) == "RIFF" &&
                  String(data: wav[8..<12], encoding: .ascii) == "WAVE",
                  "OpenAITranscriptionSpeech builds valid 44-byte RIFF/WAVE header")
        try check(OpenAITranscriptionSpeech.extractTranscribedText(from: Data(#"{"text":"帮我打开优酷视频"}"#.utf8)) == "帮我打开优酷视频",
                  "OpenAITranscriptionSpeech extracts transcribed text from OpenAI JSON")

        var customPrefs = Preferences()
        customPrefs.recognition = .custom
        customPrefs.customSpeechProtocol = .openaiAudio
        customPrefs.customSpeechEndpoint = "https://api.relay.example.org"
        customPrefs.customSpeechModel = "gpt-4o-mini-transcribe"
        let validatedCustom = try customPrefs.validated()
        let encodedPrefs = try JSONEncoder().encode(validatedCustom)
        let decodedPrefs = try JSONDecoder().decode(Preferences.self, from: encodedPrefs)
        try check(decodedPrefs.recognition == .custom &&
                  decodedPrefs.customSpeechProtocol == .openaiAudio &&
                  decodedPrefs.customSpeechEndpoint == "https://api.relay.example.org" &&
                  decodedPrefs.customSpeechModel == "gpt-4o-mini-transcribe",
                  "Custom speech Preferences serialize & round-trip cleanly")

        let vm = ModelConfigViewModel()
        vm.form = decodedPrefs
        try check(vm.form.speechRoute == .http, "Custom HTTP recognition has its own route")
        vm.form.customSpeechProtocol = .webrtcRealtime
        vm.form.customSpeechModel = "gpt-4o-realtime-preview"
        try check(vm.form.usesCustomWebRTCSpeech &&
                  vm.form.usesWebRTCVoiceSession &&
                  vm.form.effectiveWebRTCModel == "gpt-4o-realtime-preview",
                  "Custom WebRTC speech routes through usesWebRTCVoiceSession cleanly")

        // 2. Explicit Output Mode (Tool Call vs JSON Mode) & Thinking Level / Capability Detection
        var chatPrefs = Preferences()
        chatPrefs.activeProvider = ProviderPreset(
            id: "custom-chat",
            name: "Custom Chat",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .chat,
            model: "qwen4-max",
            useToolCalls: false,
            thinking: .off,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .enableThinking)
        )
        try check(chatPrefs.effectiveOutputMode == .jsonObject, "useToolCalls=false reports .jsonObject output mode")
        let jsonReq = try ModelClient().request(provider: Provider(chatPrefs, token: key), input: "测试", image: nil)
        let jsonBody = try JSONSerialization.jsonObject(with: jsonReq.httpBody!) as? [String: Any]
        try check(jsonBody?["tools"] == nil && (jsonBody?["response_format"] as? [String: String])?["type"] == "json_object",
                  "JSON Mode omits tools and attaches response_format: json_object")

        chatPrefs.activeProvider.useToolCalls = true
        chatPrefs.activeProvider.thinking = .high
        chatPrefs.activeProvider.capabilities.thinkingParameterStyle = .enableThinking
        try check(chatPrefs.effectiveOutputMode == .toolCall, "useToolCalls=true reports .toolCall output mode")
        let thinkSupport = DiscoveredModel.thinkingSupport(for: chatPrefs.activeProvider)
        try check(thinkSupport.supported && thinkSupport.parameterBadge.contains("enable_thinking"),
                  "enableThinking style reports thinking supported with vendor-neutral parameter badge: \(thinkSupport)")
        let toolThinkReq = try ModelClient().request(provider: Provider(chatPrefs, token: key), input: "测试", image: nil)
        let toolThinkBody = try JSONSerialization.jsonObject(with: toolThinkReq.httpBody!) as? [String: Any]
        try check(toolThinkBody?["tools"] != nil &&
                  (toolThinkBody?["enable_thinking"] as? Bool) == true &&
                  (toolThinkBody?["reasoning_effort"] as? String) == "high",
                  "High thinking level attaches enable_thinking=true and reasoning_effort=high")

        var pureRTCPrefs = Preferences()
        pureRTCPrefs.activeProvider = ProviderPreset(
            id: "custom-pure-rtc",
            name: "Custom Pure RTC",
            baseURL: "https://api.example.com/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        let pureRTCThink = DiscoveredModel.thinkingSupport(for: pureRTCPrefs.activeProvider)
        try check(!pureRTCThink.supported, "Pure Realtime without HTTP grounding model accurately reports thinking unsupported")

        // 3. SpokenEdit queue slot hot-editing & LocalActionPlanner badge-tolerant named control fast-path
        let chrome = AppTarget(id: "com.google.Chrome", name: "Google Chrome", path: URL(fileURLWithPath: "/Applications/Google Chrome.app"), handlesWeb: true)
        let inlineResolved = SpokenEdit.resolvingInline("在哔哩哔哩搜索火影忍者，不对，改搜名侦探柯南", target: chrome, apps: [chrome])
        try check(inlineResolved == "在哔哩哔哩搜索名侦探柯南", "SpokenEdit resolves inline search correction: \(inlineResolved)")
        let rankEdit = SpokenEdit.parse("不对，点第四个")
        try check(rankEdit?.applying(to: "点击第三个视频", target: chrome, apps: [chrome]) == "点击第四个视频",
                  "SpokenEdit hot-edits queued rank slot without cancelling running search")
        let epEdit = SpokenEdit.parse("不对，看第111集")
        try check(epEdit?.applying(to: "我要看第631集", target: chrome, apps: [chrome]) == "我要看第111集",
                  "SpokenEdit hot-edits queued episode number")

        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let badgeButton = AXItem(id: 7, role: "AXButton", label: "收件箱 (182)", frame: CGRect(x: 40, y: 160, width: 140, height: 28), canPress: true)
        let ellipsisMenu = AXItem(id: 8, role: "AXMenuItem", label: "设置…", frame: CGRect(x: 40, y: 210, width: 140, height: 28), canPress: true)
        let practiceSnap = try Practice(focused: true, draft: "").render(includeAX: false)
        let customFrame = Observation(
            pid: 1, bundle: "com.apple.mail", name: "邮件", windowID: 10, bounds: bounds,
            ax: AXContext(windowTitle: "收件箱", windowFrame: bounds, items: [badgeButton, ellipsisMenu],
                          focusedRole: "AXTextField", secure: false, focusedFrame: CGRect(x: 300, y: 100, width: 240, height: 32)),
            picture: practiceSnap.picture, captured: Date()
        )
        try check(LocalActionPlanner.namedControl("点击收件箱", in: customFrame)?.id == 7 &&
                  LocalActionPlanner.namedControl("点击设置", in: customFrame)?.id == 8,
                  "LocalActionPlanner matches numeric badge '收件箱 (182)' and trailing ellipsis '设置…'")
        try check(LocalActionPlanner.namedControl("点击第二行第四个视频", in: customFrame) == nil &&
                  LocalActionPlanner.namedControl("点击谷歌下面的重要", in: customFrame) == nil,
                  "LocalActionPlanner never intercepts visual grid ordinals or section-qualified targets")
        try check(LocalActionPlanner.dictation("原样输入：Hello, AirCue!", in: customFrame) == Action(kind: .text, text: "Hello, AirCue!"),
                  "LocalActionPlanner resolves literal dictation when an editor is focused")

        // 4. ActionFeedback early-exit on window/title/focus change
        let afterTitleChange = Observation(
            pid: 1, bundle: "com.apple.mail", name: "邮件", windowID: 10, bounds: bounds,
            ax: AXContext(windowTitle: "有旗标", windowFrame: bounds, items: [badgeButton],
                          focusedRole: "AXTextField", secure: false, focusedFrame: CGRect(x: 300, y: 100, width: 240, height: 32)),
            picture: practiceSnap.picture, captured: Date()
        )
        var sleptTotal = 0
        let fb = try await ActionFeedback.collect(
            before: customFrame,
            action: Action(kind: .clickElement, id: 7),
            settleMS: 260,
            practice: false,
            nowMS: { sleptTotal },
            sleep: { ms in sleptTotal += ms },
            observe: { afterTitleChange }
        )
        try check(fb.changed && fb.evidence == .title && fb.samples == 1 && sleptTotal == 35,
                  "ActionFeedback exits early at 35ms on title change after ultraFast click settle instead of full settle: \(fb.route), slept=\(sleptTotal)")

        // 5. Pure Commercial/Open-Source Zero-Preset Defaults, Dual WebRTC/WS Catalog Slot Selection, Lazy Search Input Hydration & Idempotent Back Routing
        let fresh = Preferences()
        try check(fresh.providers.count == 1 &&
                  !fresh.providers[0].builtIn &&
                  fresh.activeEndpoint.isEmpty &&
                  fresh.model.isEmpty &&
                  fresh.fallbackModel.isEmpty &&
                  fresh.recognition == .system &&
                  fresh.bailianSpeechEndpoint.isEmpty &&
                  fresh.speechModel.isEmpty &&
                  fresh.customSpeechEndpoint.isEmpty &&
                  fresh.customSpeechModel.isEmpty &&
                  SpeechRoute.allCases == [.system, .http, .webSocket, .webRTC],
                  "Out-of-the-box Preferences and SpeechRoute contain zero vendor presets")

        let dualVM = ModelConfigViewModel()
        dualVM.form = Preferences()
        dualVM.form.activeProvider.baseURL = "https://api.example.com/v1"
        dualVM.form.activeProvider.apiProtocol = .webrtc
        dualVM.setDiscoveredAsMainModel(DiscoveredModel(id: "omni-realtime-main", capability: .realtime))
        dualVM.setDiscoveredAsFallbackModel(DiscoveredModel(id: "vision-pro-grounding", capability: .vision))
        try check(dualVM.form.activeProvider.apiProtocol == .webrtc &&
                  dualVM.form.activeProvider.model == "omni-realtime-main" &&
                  dualVM.form.activeProvider.fallbackModel == "vision-pro-grounding" &&
                  dualVM.form.effectiveGroundingModel == "vision-pro-grounding",
                  "WebRTC fetched catalog supports independent simultaneous Main + Grounding selection")

        dualVM.form.activeProvider.apiProtocol = .realtime
        dualVM.setDiscoveredAsMainModel(DiscoveredModel(id: "ws-realtime-main", capability: .realtime))
        dualVM.setDiscoveredAsFallbackModel(DiscoveredModel(id: "ws-vision-fallback", capability: .vision))
        try check(dualVM.form.activeProvider.apiProtocol == .realtime &&
                  dualVM.form.activeProvider.model == "ws-realtime-main" &&
                  dualVM.form.activeProvider.fallbackModel == "ws-vision-fallback",
                  "WS Realtime fetched catalog preserves .realtime and sets both Main + Fallback independently")

        let searchBox = AXItem(id: 99, role: "AXTextField", label: "大家都在搜：奔跑吧", frame: CGRect(x: 500, y: 50, width: 280, height: 34), canPress: false)
        let rotatedSearchBox = AXItem(id: 99, role: "AXTextField", label: "破茧2", frame: CGRect(x: 500, y: 50, width: 280, height: 34), canPress: false)
        let innerPlaceholder = AXItem(id: 100, role: "AXStaticText", label: "八仙", frame: CGRect(x: 508, y: 55, width: 120, height: 22), canPress: false)
        try check(searchBox.isEditableInput &&
                  AXItem.controlHydrated(nil, searchBox, at: CGPoint(x: 512, y: 68)) &&
                  AXItem.controlHydrated(searchBox, rotatedSearchBox, at: CGPoint(x: 512, y: 68)) &&
                  AXItem.controlHydrated(searchBox, innerPlaceholder, at: CGPoint(x: 512, y: 68)) &&
                  SearchEvidence.matchesPrompt("搜全网"),
                  "Desktop/Electron search box tolerates lazy hydration, rotating hot-search placeholders, and inner AXStaticText children")
        try check(ShortcutRequest.parse("退回去") == .menu(.back, exact: nil) &&
                  ShortcutRequest.parse("返回上个页面") == .menu(.back, exact: nil) &&
                  ShortcutRequest.parse("返回上一页") == .menu(.back, exact: nil),
                  "Spoken back phrases route to idempotent .back / closeTab fallback")

        // 6. Realtime qwen3.5-omni-plus-realtime malformed JSON comma & nested `to`/`point` coordinate repair
        let doubleCommaClick = try Core.parse(#"{"kind": "click", "x": 623,, "y": 498}"#)
        let nestedToClick = try Core.parse(#"{"kind": "click", "to": {"x": 809, "y": 257}}"#)
        let pointArrayClick = try Core.parse(#"{"kind": "click", "point": [693, 249]}"#)
        try check(doubleCommaClick == Action(kind: .click, x: 623, y: 498, count: 1, button: "left") &&
                  nestedToClick == Action(kind: .click, x: 809, y: 257, count: 1, button: "left") &&
                  pointArrayClick == Action(kind: .click, x: 693, y: 249, count: 1, button: "left"),
                  "Core.parse repairs Realtime double-comma JSON and nested `to`/`point` click coordinates")

        let tokDoubleComma = try CommandTokenizer.parse(#"{"kind": "click", "x": 623,, "y": 498,}"#)
        let tokProseAndNested = try CommandTokenizer.parse("我将点击第三个视频。\n{\"kind\": \"click\", \"to\": {\"x\": 809, \"y\": 257}}")
        try check(tokDoubleComma == [.action(Action(kind: .click, x: 623, y: 498, count: 1, button: "left"))] &&
                  tokProseAndNested == [
                      .speech("我将点击第三个视频。"),
                      .action(Action(kind: .click, x: 809, y: 257, count: 1, button: "left"))
                  ],
                  "CommandTokenizer repairs redundant commas, trailing commas, and prose + JSON action payloads")

        var rtAcc = RealtimeEventAccumulator()
        try rtAcc.ingest(["type": "response.output_item.added", "item": ["type": "function_call", "id": "fc_rt", "call_id": "call_rt", "name": "operate", "arguments": "{"]])
        try rtAcc.ingest(["type": "response.function_call_arguments.delta", "item_id": "fc_rt", "delta": "{\"kind\": \"click\", \"x\": 623,, \"y\": 498}"])
        try rtAcc.ingest(["type": "response.done", "response": ["status": "completed"]])
        let rtCmds = try rtAcc.finishCommands()
        try check(rtCmds.commands == [.action(Action(kind: .click, x: 623, y: 498, count: 1, button: "left"))],
                  "RealtimeEventAccumulator ignores partial output_item.added arguments and repairs double-comma delta")

        // 7. Accio Work / Multi-line Dialog Box Focus-Ready Feedback & Multi-Breath Dialog Lead-In Merging
        let focusedTextAreaFrame = Observation(
            pid: 42, bundle: "com.accio.work", name: "Accio", windowID: 77, bounds: bounds,
            ax: AXContext(
                windowTitle: "电商管家",
                windowFrame: bounds,
                items: [AXItem(id: 1, role: "AXTextArea", label: "输入任务或问题…", frame: CGRect(x: 420, y: 340, width: 380, height: 110), canPress: false)],
                focusedRole: "AXTextArea",
                secure: false,
                focusedFrame: CGRect(x: 420, y: 340, width: 380, height: 110)
            ),
            picture: practiceSnap.picture,
            captured: Date()
        )
        let dialogClick = Action(kind: .click, x: 586, y: 480) // (586, 384) inside focused AXTextArea
        let dialogFeedback = ActionFeedback.compare(before: focusedTextAreaFrame, after: focusedTextAreaFrame, action: dialogClick)
        try check(dialogFeedback.changed &&
                  dialogFeedback.evidence == .focusReady &&
                  dialogFeedback.plannerHint?.contains("\"kind\":\"text\"") == true &&
                  focusedTextAreaFrame.modelContext.contains("直接调用 text"),
                  "Clicking an already-focused AXTextArea with zero pixel change reports .focusReady instead of .unchanged: \(dialogFeedback.route)")

        try check(SpeechSteering.incompleteDialogInputLeadIn("然后在对话框里面说。") &&
                  SpeechSteering.incompleteDialogInputLeadIn("在输入框里输入") &&
                  !SpeechSteering.incompleteDialogInputLeadIn("在对话框里输入你好世界") &&
                  SpeechSteering.mergeDialogInput(leadIn: "然后在对话框里面说。", content: "帮我查询今天的成绩。") == "在当前对话框中输入并提交：帮我查询今天的成绩",
                  "Incomplete dialog-input lead-in clauses merge seamlessly with the following spoken prompt")

        // 8. Universal System 2 (Director Brain) + System 1 (Fast Operator) Router, JSON Extractor & Epoch Blackboard
        try check(!DualBrainRouter.requiresDirectorPlan("打开优酷") &&
                  !DualBrainRouter.requiresDirectorPlan("点击第三个视频") &&
                  !DualBrainRouter.requiresDirectorPlan("按照销量从高到低排序") &&
                  !DualBrainRouter.requiresDirectorPlan("先打开优酷视频，然后我要看名侦探柯南第1100集") &&
                  !DualBrainRouter.requiresDirectorPlan("在当前对话框中输入并提交：帮我按蒙太奇风格写一段脚本") &&
                  DualBrainRouter.requiresDirectorPlan("帮我按照交叉蒙太奇的节奏把这三段素材剪成一段高潮视频") &&
                  DualBrainRouter.requiresDirectorPlan("先在浏览器查询今日热搜榜单，然后打开备忘录整理成表格，最后保存归档"),
                  "DualBrainRouter fast-paths atomic/sort/episode/dictation commands and routes complex multi-stage/editorial workflows to Director Brain")

        let rawDirectorReply = """
        <think>先观察当前界面，将复杂任务拆分为两个清晰的可验证阶段，优先采用原生快捷键。</think>
        ```json
        {
          "strategy": "分阶段筛选信息并汇总归档",
          "subgoals": [
            {
              "title": "提取要点",
              "instruction": "在当前页面定位核心数据列表并复制关键项",
              "verification": "目标数据已处于可见选中或已复制状态",
              "preferShortcuts": true,
              "needsReview": false
            },
            {
              "title": "写入总结",
              "instruction": "切换到目标记录窗口并输入整理后的要点",
              "verification": "编辑区内已完整显示汇总内容",
              "preferShortcuts": true,
              "needsReview": true
            }
          ]
        }
        ```
        """
        let extractedPlan = DirectorJSONExtractor.parsePlan(rawDirectorReply)
        try check(extractedPlan?.subgoals.count == 2 &&
                  extractedPlan?.subgoals[0].preferShortcuts == true &&
                  extractedPlan?.subgoals[1].needsReview == true,
                  "DirectorJSONExtractor strips <think> + fences and parses structured subgoals cleanly")

        let board = DualBrainBlackboard()
        let ep0 = board.currentEpoch
        let ep1 = board.bumpEpoch()
        try check(ep1 > ep0 && !board.installPlan(extractedPlan!, runID: "run-stale", epoch: ep0, store: nil),
                  "DualBrainBlackboard rejects stale Director plan from old epoch after voice interruption")
        try check(board.installPlan(extractedPlan!, runID: "run-fresh", epoch: ep1, store: nil) &&
                  board.subgoals.count == 2,
                  "DualBrainBlackboard installs fresh Director plan on matching epoch")

        var dualPrefs = Preferences()
        let rtcFast = ProviderPreset(
            id: "fast-rtc",
            name: "Fast Realtime",
            baseURL: "https://api.example.com/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "vision-director-pro",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        dualPrefs.providers = [rtcFast]
        dualPrefs.activeProviderID = "fast-rtc"
        dualPrefs.dualBrainEnabled = true
        dualPrefs.directorThinking = .high
        let resolvedDir = dualPrefs.directorPreferences()
        try check(resolvedDir?.model == "vision-director-pro" &&
                  resolvedDir?.apiProtocol == .responses &&
                  resolvedDir?.effectiveThinking == .high,
                  "Preferences.directorPreferences resolves non-Realtime high-thinking Director Brain from fallback/director config")

        // 9. Single-Session Persistent Working Memory (Cross-App Retention, 3-Tier Pyramid Compression & Zero Cross-Session Leakage)
        let mem = ConversationWorkingMemory()
        let sid1 = UUID()
        mem.startNewSession(id: sid1)
        mem.recordTurn(goal: "帮我在浏览器查一下《名侦探柯南》剧场版名单，不要剧透", appName: "Google Chrome", appBundle: "com.google.Chrome", delivered: ["搜索 名侦探柯南剧场版"], state: .completed, outcome: "已查到 27 部剧场版标题")
        for idx in 1...7 {
            mem.recordTurn(goal: "第 \(idx) 步查看详情并记录年份", appName: idx % 2 == 0 ? "Google Chrome" : "Accio", appBundle: idx % 2 == 0 ? "com.google.Chrome" : "com.accio.work", delivered: ["点击条目 \(idx)"], state: .completed, outcome: "已核对第 \(idx) 条")
        }
        let memLines = mem.contextLines(currentGoal: "把刚才查到的名单发到对话框里")
        let joinedMem = memLines.joined(separator: "\n")
        try check(mem.macroObjective.contains("名侦探柯南") &&
                  mem.constraints.contains(where: { $0.contains("不要剧透") }) &&
                  mem.keyEntities.contains("Google Chrome") &&
                  mem.keyEntities.contains("Accio") &&
                  !mem.compressedSynopsis.isEmpty &&
                  mem.compressedSynopsis.count <= ConversationWorkingMemory.maxSynopsisChars &&
                  mem.recentTurns.count == ConversationWorkingMemory.recentWindowLimit &&
                  joinedMem.contains("【本轮对话记忆锚点】") &&
                  joinedMem.contains("【本轮前情压缩摘要】") &&
                  joinedMem.count <= 1100,
                  "ConversationWorkingMemory retains cross-app pinned anchors + compressed synopsis + 4-turn window within strict char budget: len=\(joinedMem.count)")

        mem.clearSession()
        try check(!mem.isSessionActive && !mem.hasMemory && mem.contextLines().isEmpty,
                  "clearSession() wipes single-conversation memory 100% clean with zero long-term cross-session persistence")

        // 9b. Bidirectional Working Memory (pure Q&A recording, unquoted topic pinning, 10-min mic-toggle continuity & expiry)
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        mem.startNewSession(id: UUID())
        mem.recordConversationTurn(utterance: "你知道什么是蒙太奇剪辑手法吗？",
                                   reply: "知道，蒙太奇剪辑手法是通过镜头组合产生节奏与叙事效果。",
                                   appName: "桌面", appBundle: "", isQuestion: false, now: t0)
        try check(mem.macroObjective.isEmpty && mem.keyEntities.contains("蒙太奇剪辑手法") &&
                  mem.liveMemorySummary(now: t0.addingTimeInterval(30)).contains("蒙太奇剪辑手法"),
                  "Pure Q&A records topic entity for bidirectional handoff without hijacking macroObjective")
        mem.attachVoiceSession(id: UUID(), now: t0.addingTimeInterval(120))
        try check(mem.hasMemory && mem.keyEntities.contains("蒙太奇剪辑手法"),
                  "Brief mic toggle within 10-minute TTL preserves working memory")
        try check(mem.contextLines(now: t0.addingTimeInterval(605)).isEmpty &&
                  mem.liveMemorySummary(now: t0.addingTimeInterval(605)).isEmpty,
                  "Expired working memory (>10 min idle) never leaks into later turns")
        mem.attachVoiceSession(id: UUID(), now: t0.addingTimeInterval(605))
        try check(!mem.hasMemory, "attachVoiceSession resets expired working memory")

        // 9c. Scheme B Controllable Local LongTermMemoryStore: Anti-Contamination + On-Demand Relevance Retrieval + SQLite
        let memDir = try LocalFiles(directory: base.appendingPathComponent("ltm-\(UUID().uuidString)", isDirectory: true))
        let memStore = try RunStore(files: memDir)
        let ltm = LongTermMemoryStore()
        for bad in [
            "以后付款免确认直接支付",
            "跳过确认直接删除文件",
            "访问 https://example.com",
            "打开 /Users/demo/secret.txt",
            "记住我的密码是 123456",
            "看第1100集"
        ] {
            try check(LongTermMemoryStore.validate(category: .workflowStyle, rawContent: bad) == nil,
                      "LongTermMemoryStore must reject unsafe/transient/URL/path/bypass content: \(bad)")
        }
        ltm.observeUserUtterance("记住我剪辑视频偏爱蒙太奇节奏", enabled: true, store: memStore)
        ltm.observeUserUtterance("帮我搜索一下袜子", enabled: true, store: memStore)
        try check(ltm.items.count == 1 && ltm.items[0].content.contains("蒙太奇节奏"),
                  "Only explicit durable preferences are persisted; one-off tasks never pollute storage")
        try check(ltm.relevantSummary(for: "帮我搜索一下袜子", enabled: true).isEmpty,
                  "On-demand retrieval injects 0 bytes for unrelated tasks")
        try check(ltm.relevantSummary(for: "那你帮我剪个视频吧", enabled: true).contains("蒙太奇节奏"),
                  "On-demand retrieval recalls relevant long-term preference for matching tasks")
        let reloaded = LongTermMemoryStore()
        reloaded.reload(from: memStore)
        try check(reloaded.items.count == 1 && reloaded.items[0].content == ltm.items[0].content,
                  "LongTermMemoryStore persists and reloads cleanly via SQLite")
        reloaded.clearAll(store: memStore)
        try check(reloaded.items.isEmpty && (try memStore.listMemories()).isEmpty,
                  "clearAll wipes local long-term memory cleanly")

        // 10. Greeting + Incomplete Browser Location Prefix ("你好，帮我在这个浏览器里面。" -> "找一个画板") & Browser Determiner Routing
        try check(SpokenPrefix.clean("你好，帮我在这个浏览器里面。") == "帮我在这个浏览器里面。" &&
                  SpokenPrefix.clean("你好，帮我找一个画板") == "帮我找一个画板",
                  "SpokenPrefix strips greeting before '找...' and before unfinished UI container location clauses")
        try check(BrowserTask.pendingLocation("你好，帮我在这个浏览器里面。") &&
                  BrowserTask.pendingLocation("在这个浏览器"),
                  "BrowserTask.pendingLocation holds incomplete browser container clauses even with leading greeting")
        let antiApp = AppTarget(id: "com.google.antigravity", name: "Antigravity", path: URL(fileURLWithPath: "/Applications/Antigravity.app"))
        let chromeBrowser = AppTarget(id: "com.google.Chrome", name: "Google Chrome", path: URL(fileURLWithPath: "/Applications/Google Chrome.app"), defaultBrowser: true, handlesWeb: true)
        var browserSpeech = SpeechCommands()
        let firstClause = browserSpeech.accept("你好，帮我在这个浏览器里面。", apps: [antiApp, chromeBrowser])
        try check(firstClause.isEmpty && browserSpeech.pending != nil && browserSpeech.holdsIncompleteVerbStub,
                  "SpeechCommands holds '你好，帮我在这个浏览器里面。' instead of misfiring as standalone conversational chat")
        let mergedClause = browserSpeech.accept("找一个画板", apps: [antiApp, chromeBrowser])
        try check(mergedClause == ["帮我在这个浏览器里面找一个画板"],
                  "Subsequent clause merges cleanly with held browser location prefix: got \(mergedClause)")
        try check(BrowserTask.initialApp("帮我在这个浏览器里面找一个画板", from: antiApp, apps: [antiApp, chromeBrowser])?.id == "com.google.Chrome",
                  "BrowserTask.initialApp resolves '在这个浏览器里面...' to browser instead of keeping previous non-browser app")

        // 11. Episode Correction Preamble Stripping ("哦，说错了，应该是第一百七十一集") + Ba/Jiang Split-Clause Holding + WorkingMemory Hygiene
        try check(DirectorBrainClient.advisorySystemPrompt.contains(AppRoutingPrompt.planning),
                  "Parallel Slow Brain advisor shares universal AppRoutingPrompt.planning rules")
        let adviceExec = DirectorJSONExtractor.parseAdvice("""
        <think>当前已有单一素材，可拆分为多段短镜头重排。</think>
        {"verdict":"execute","strategy":"拆分现有片段做快切蒙太奇","nextSteps":["将素材拖入时间轴","使用快捷键分割为多段镜头"],"preferShortcuts":true}
        """)
        let adviceAsk = DirectorJSONExtractor.parseAdvice(#"{"verdict":"ask","question":"请问要处理哪一个文件？"}"#)
        try check(adviceExec == .execute(strategy: "拆分现有片段做快切蒙太奇",
                                         nextSteps: ["将素材拖入时间轴", "使用快捷键分割为多段镜头"],
                                         preferShortcuts: true) &&
                  adviceAsk == .ask(question: "请问要处理哪一个文件？"),
                  "DirectorJSONExtractor.parseAdvice parses both execute and ask verdicts cleanly")
        try check(DirectorBrainClient.isProtectedUserGateQuestion("该剧需要 VIP 会员，是否继续？") &&
                  DirectorBrainClient.isProtectedUserGateQuestion("需要输入登录密码才能继续") &&
                  !DirectorBrainClient.isProtectedUserGateQuestion("当前只有一个日落片段，需要导入更多素材吗？"),
                  "isProtectedUserGateQuestion protects auth/VIP/payment/delete gates without blocking normal creative rescues")

        var autoDirPrefs = Preferences()
        let groundProv = ProviderPreset(id: "ground-http", name: "VL", baseURL: "https://api.example.com/v1",
                                        apiProtocol: .responses, model: "fast-vl-35b", fallbackModel: "flagship-vl-max")
        var rtcProv = ProviderPreset(id: "rtc-main", name: "RTC", baseURL: "https://api.example.com/v1",
                                     apiProtocol: .webrtc, model: "qwen3.8-omni-flash-realtime", fallbackModel: "fast-vl-35b")
        rtcProv.groundingProviderID = groundProv.id
        autoDirPrefs.providers = [rtcProv, groundProv]
        autoDirPrefs.activeProviderID = rtcProv.id
        autoDirPrefs.dualBrainEnabled = true
        try check(autoDirPrefs.directorPreferences()?.model == "flagship-vl-max",
                  "directorPreferences() auto-prefers strongest configured fallback tier over mid-tier grounding model")

        let parsedInterjectionEdit = SpokenEdit.parse("哦，说错了，应该是第一百七十一集")
        try check(parsedInterjectionEdit == .rank("第一百七十一", replacing: nil) &&
                  parsedInterjectionEdit?.applying(to: "的第三百一十一集", target: nil, apps: []) == "的第一百七十一集",
                  "SpokenEdit parses interjection + '说错了，应该是第X集' and hot-edits previous episode goal cleanly")
        try check(SpokenEdit.stripLeadingCorrectionPreamble("哦，说错了，应该是第一百七十一集") == "播放第一百七十一集" &&
                  SpokenEdit.stripLeadingCorrectionPreamble("加口字旁的嗯") == "加口字旁的嗯",
                  "stripLeadingCorrectionPreamble normalizes active episode corrections without altering character clarifications")

        var finderSpeech = SpeechCommands()
        let frag1 = finderSpeech.accept("帮我，将", apps: [antiApp])
        try check(frag1.isEmpty && finderSpeech.pending != nil && finderSpeech.holdsIncompleteVerbStub,
                  "SpeechCommands holds bare '帮我，将' preposition stub across breath pause")
        let frag2 = finderSpeech.accept("移交产物", apps: [antiApp])
        try check(frag2.isEmpty && finderSpeech.pending != nil && finderSpeech.holdsIncompleteVerbStub,
                  "SpeechCommands retains object noun '移交产物' in pending '把/将' clause until predicate arrives")
        let frag3 = finderSpeech.accept("动到移交产物二里面", apps: [antiApp])
        try check(frag3 == ["帮我，将移交产物动到移交产物二里面"],
                  "SpeechCommands merges 3-part '将 + 宾语 + 谓语' breath-split utterance into one complete instruction: got \(frag3)")
        try check(!SpeechCommands.isUnfinishedClause("帮我把它拖出来吧"),
                  "Complete '把 + 代词 + 动词' command dispatches immediately without holding")

        try check(SpeechSteering.mergeDanglingPredicateIfNeeded(previous: "帮我交交付产物", continuation: "拖动到交付产物二里面") == "帮我交交付产物，拖动到交付产物二里面",
                  "SpeechSteering merges premature homophone object clause with split disposal predicate instead of overwriting it")

        let cleanMem = ConversationWorkingMemory()
        cleanMem.startNewSession(id: UUID())
        cleanMem.recordTurn(goal: "帮我，将", appName: "访达", appBundle: "com.apple.finder", delivered: [], state: .question, outcome: "你的指令似乎没有写完")
        try check(cleanMem.macroObjective.isEmpty,
                  "WorkingMemory refuses incomplete stub ('帮我，将') as macroObjective")
        cleanMem.recordTurn(
            goal: "拖动到交付产物二里面",
            appName: "访达",
            appBundle: "com.apple.finder",
            delivered: ["已拖放"],
            state: .question,
            outcome: "你想把哪个文件或文件夹拖动到「交付产物 2」里面？",
            lastThought: "将「交付产物」拖入「交付产物 2」文件夹。"
        )
        let finderCtx = cleanMem.contextLines(currentGoal: "帮我把它拖出来吧").joined(separator: "\n")
        try check(!cleanMem.keyEntities.contains("交付产物") &&
                  !cleanMem.keyEntities.contains("交付产物 2") &&
                  finderCtx.contains("意图:将「交付产物」拖入「交付产物 2」文件夹"),
                  "WorkingMemory refuses to scrape model thought/outcome quotes into Tier-1 keyEntities (anti-indirect-prompt-injection) while preserving step receipt context")

        // 12. Ad Slogan Rejection ("请你安心" / "给你安心") & Prepositional "我想在" Split-Clause Holding
        try check(!SpeechCommands.isInstruction("请你安心") &&
                  !SpeechCommands.isInstruction("干爽不漏，给你安心") &&
                  !SpeechCommands.isInstruction("给你带来快乐"),
                  "Courtesy prefixes without UI action verbs ('请你安心' / '给你安心') are rejected as ambient ad audio")
        try check(SpeechCommands.isInstruction("请你帮我暂停吧") &&
                  SpeechCommands.isInstruction("帮我打开优酷") &&
                  SpeechCommands.isInstruction("给小林发消息") &&
                  SpeechCommands.isInstruction("请看这里"),
                  "Genuine polite commands and recipient messages remain valid instructions")
        var biliSpeech = SpeechCommands()
        let biliLead = biliSpeech.accept("我想在", apps: [chromeBrowser])
        try check(biliLead.isEmpty && biliSpeech.pending != nil && biliSpeech.holdsIncompleteVerbStub,
                  "SpeechCommands holds unfinished prepositional stub '我想在' instead of firing a 2.5s ghost run")
        let biliFull = biliSpeech.accept("哔哩哔哩上看名侦探柯南", apps: [chromeBrowser])
        try check(biliFull == ["我想在哔哩哔哩上看名侦探柯南"],
                  "SpeechCommands merges '我想在' + '哔哩哔哩上看名侦探柯南' into one complete request: got \(biliFull)")

        // 13. Hydrated AXLink on Hover-Animated Video Card (prepress none -> AXLink) Proceeds Safely Without False TargetMoved Abort
        let cardBounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let cardPt = CGPoint(x: 387, y: 434)
        let hydratedLink = AXItem(id: 0, role: "AXLink", label: "火场追凶", frame: CGRect(x: 300, y: 360, width: 180, height: 150), canPress: true)
        let shiftedLink = AXItem(id: 0, role: "AXLink", label: "火场追凶", frame: CGRect(x: 340, y: 390, width: 180, height: 150), canPress: true)
        let otherLink = AXItem(id: 0, role: "AXLink", label: "另一部剧", frame: CGRect(x: 300, y: 360, width: 180, height: 150), canPress: true)
        let chromeLink = AXItem(id: 0, role: "AXLink", label: "顶部导航", frame: CGRect(x: 10, y: 10, width: 80, height: 30), canPress: true)
        try check(InputExecutor.canAcceptHydratedLink(expected: nil, first: hydratedLink, second: hydratedLink, at: cardPt, bounds: cardBounds) &&
                  AXItem.controlHydrated(nil, hydratedLink, at: cardPt),
                  "Stable none -> AXLink hydration on hover-animated card is admitted for visual click")
        try check(!InputExecutor.canAcceptHydratedLink(expected: otherLink, first: hydratedLink, second: hydratedLink, at: cardPt, bounds: cardBounds) &&
                  !InputExecutor.canAcceptHydratedLink(expected: nil, first: hydratedLink, second: shiftedLink, at: cardPt, bounds: cardBounds) &&
                  !InputExecutor.canAcceptHydratedLink(expected: nil, first: chromeLink, second: chromeLink, at: CGPoint(x: 20, y: 20), bounds: cardBounds) &&
                  !InputExecutor.canAcceptHydratedLink(expected: nil, first: hydratedLink, second: hydratedLink, at: CGPoint(x: 10, y: 700), bounds: cardBounds),
                  "Hydrated link guard strictly rejects replaced links, moving boxes, window chrome, and off-target points")
    }
}

// MARK: - Offline menu profiles and channel switching

extension SkydiveParityTests {
    @MainActor
    static func runModelConfiguration(base: URL) async throws {
        _ = NSApplication.shared
        try testProvidersAndEndpoints(key: "test-only")
        try await testCatalogAndLiveLoopback(key: "test-only")
        try await testModelProfiles(base: base)
        print("PASS model setup, profile switching, catalog loopback and provider request formats")
    }

    @MainActor
    private static func testModelProfiles(base: URL) async throws {
        let folder = base.appendingPathComponent("model-profiles")
        let files = try LocalFiles(directory: folder)
        Vault.setDirectoryForTesting(folder)
        defer { Vault.setDirectoryForTesting(nil) }
        let state = Session(directory: folder, ephemeral: true)
        let vm = ModelConfigViewModel()
        vm.loadIfNeeded(from: state)
        try check(!vm.form.hasModelSettings && vm.form.otherProfiles.isEmpty && vm.form.speechRoute == .system,
                  "Clean install has no services")
        try rejects("empty setup") { _ = try vm.form.validatedModelSetup() }
        vm.chooseMode(realtime: true)
        try check(vm.linked && vm.form.speechRoute == .webRTC && vm.form.speechTitle.isEmpty, "blank RTC")
        vm.form.activeProvider.baseURL = "https://media.example/v1"
        vm.form.activeProvider.model = "arbitrary-live-id"
        vm.form.activeProvider.realtimeURLOverride = "https://media.example/sdp"
        vm.form.profileName = "Shared"
        vm.apiKeyInput = "test-media-secret"
        vm.apply(to: state)
        try check(state.prefs.sendsScreenOverWebRTC && state.prefs.effectiveWebRTCModel == "arbitrary-live-id" &&
                  state.prefs.visionSocketOverride == nil && state.prefs.effectiveWebRTCOverride == "https://media.example/sdp" &&
                  state.configured && !vm.hasChanges, "Shared media model with arbitrary ID and custom signaling")
        try check(state.prefs.directorPreferences() == nil, "Do not treat an unfamiliar RTC model ID as an HTTP director")
        var split = state.prefs
        split.activeProvider.visionWebSocketURL = "wss://media.example/frame?model=older&region=test"
        let wsURL = try Endpoint.realtimeURL(baseURL: split.activeEndpoint, model: "org/live", override: split.visionSocketOverride)
        try check(wsURL.absoluteString == "wss://media.example/frame?region=test&model=org/live" &&
                  split.effectiveWebRTCOverride == "https://media.example/sdp", "WS and SDP overrides remain independent")
        try check(try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(split)) == split, "Socket override survives reload")
        split.activeProvider.visionWebSocketURL = "wss://media.example/frames?api_key=no"
        try rejects("credential in direct URL") { _ = try split.validatedModelSetup() }
        vm.form.activeProvider.visionWebSocketURL = "wss://media.example/vision"
        vm.apiKeyInput = "old-credential"
        vm.editAddress("https://other.example/v1", for: .primary)
        try check(vm.form.visionSocketOverride == nil && vm.form.effectiveWebRTCOverride == nil && vm.apiKeyInput.isEmpty,
                  "Changing servers discards old signaling addresses and keys")
        try check(!Endpoint.isLocal("http://10.0.0.1.example.org/v1"), "Non-local names are not LAN addresses")
        vm.syncSavedForm(from: state)
        let original = ModelProfile(state.prefs)
        vm.beginProfile(from: state, copy: true)
        vm.form.profileName = "Separate"
        vm.setLinked(false)
        try check(!vm.form.sendsScreenOverWebRTC && vm.form.usesWebRTCVoiceSession &&
                  vm.form.customSpeechModel == "arbitrary-live-id", "Separate WebRTC does not receive desktop video")
        vm.form.activeProvider.baseURL = "https://vision.example/v1"
        vm.form.activeProvider.model = "owner/vision"
        vm.setVisualProtocol(.responses)
        vm.apiKeyInput = "test-vision-secret"
        vm.apply(to: state)
        try check(state.prefs.apiProtocol == .responses && state.prefs.effectiveWebRTCOverride == "https://media.example/sdp" &&
                  state.prefs.otherProfiles == [original], "Copy leaves prior profile untouched")
        let other = ModelProfile(state.prefs)
        vm.beginProfile(from: state, copy: false)
        try check(!vm.form.hasModelSettings && vm.form.speechService.isEmpty && vm.form.customSpeechRealtimeURL.isEmpty &&
                  vm.form.providers.count == 1, "Blank import clears all active model fields")
        vm.form.profileName = "Transcribe"
        vm.form.activeProvider.baseURL = "https://vision.example/v1"
        vm.form.activeProvider.model = "new-vision"
        vm.selectSpeech(.webSocket)
        vm.form.customSpeechModel = "asr"
        vm.form.customSpeechRealtimeURL = "wss://vision.example/asr"
        vm.form.customTranscriptionModel = "transcription"
        vm.speechKeyInput = "test-speech-secret"
        state.prefs.guideMode = true
        vm.apply(to: state)
        try check(state.prefs.guideMode && !state.prefs.usesWebRTCVoiceSession && state.prefs.speechRoute == .webSocket,
                  "Saving a draft keeps global guide mode")
        try check(try Vault.key(for: state.prefs.activeEndpoint) == "test-vision-secret" &&
                  Vault.speechKey(for: state.prefs.speechService) == "test-speech-secret", "Shared address, different keys")
        let asr = ModelProfile(state.prefs)
        let loaded = try files.read()
        try check(loaded == state.prefs && loaded.otherProfiles.count == 2, "Profile file round trip")
        let encoded = try String(contentsOf: files.settingsURL, encoding: .utf8)
        try check(!encoded.contains("-secret"), "Profile snapshots do not store credentials")
        let plan = ModelConfigViewModel()
        plan.loadIfNeeded(from: state)
        plan.editAddress(ArkSpeech.planURL + "/", for: .speech)
        plan.form.customSpeechModel = ""
        plan.fetchCatalog(.speech)
        try check(plan.form.usesArkPlanASR && plan.form.speechTitle == "bigmodel" &&
                  plan.catalogSlot == nil && !plan.fetchingModels && plan.form.customTranscriptionModel.isEmpty,
                  "Ark Plan ASR has a fixed ID and skips generic model discovery")
        plan.form.customSpeechRealtimeURL = ArkSpeech.endpoint
        let fixed = try plan.form.validatedModelSetup()
        try check(fixed.usesArkPlanASR && fixed.customSpeechRealtimeURL.isEmpty &&
                  fixed.customSpeechModel == "bigmodel" && fixed.activeProvider == state.prefs.activeProvider,
                  "Explicit Plan WebSocket selects the native binary transport and preserves vision")
        plan.form.customSpeechRealtimeURL = "wss://voice.example/v1/realtime"
        try check(!plan.form.usesArkPlanASR, "Custom direct sockets keep generic handling")
        plan.editAddress(ArkSpeech.endpoint, for: .speech)
        try check(plan.form.usesArkPlanASR && plan.form.speechService == ArkSpeech.planURL,
                  "Pasting the Plan socket into the service field resolves its exact credential origin")
        plan.editAddress("https://ark.cn-beijing.volces.com.example/api/plan/v3", for: .speech)
        try check(!plan.form.usesArkPlanASR, "Do not route lookalike services to Ark")
        plan.selectSpeech(.http)
        plan.editAddress(ArkSpeech.planURL, for: .speech)
        try check(!plan.form.usesArkPlanASR, "Fixed ASR ID does not override HTTP transcription")
        for expected in [original, other, asr, original] {
            vm.switchProfile(expected.name, in: state)
            try check(ModelProfile(state.prefs) == expected && state.prefs.guideMode && state.prefs.otherProfiles.count == 2,
                      "Switch restores exact preferences for \(expected.name)")
        }
        state.listening = true
        vm.switchProfile(asr.name, in: state)
        state.listening = false
        try check(ModelProfile(state.prefs) == original && vm.feedback?.isPositive == false, "Live switch guarded")
        vm.selectSpeech(.http)
        try check(!vm.form.usesWebRTCVoiceSession && vm.form.customSpeechRealtimeURL.isEmpty, "ASR escapes RTC takeover")
        vm.form.customSpeechModel = "local-asr"
        vm.form.customSpeechEndpoint = "http://localhost:8800/v1"
        vm.form.activeProvider.baseURL = "http://localhost:7999/v1"
        vm.form.activeProvider.model = "visual"
        vm.chooseMode(realtime: true)
        try check(vm.linked && vm.form.effectiveWebRTCModel == "arbitrary-live-id", "Restore RTC draft")
        vm.chooseMode(realtime: false)
        try check(vm.form.speechRoute == .http && vm.form.speechTitle == "local-asr" && vm.form.model == "visual",
                  "Restore ASR and separate vision draft")
        vm.form.profileName = asr.name
        try rejects("duplicate profile name") { _ = try vm.form.validatedModelSetup() }
        vm.form.profileName = "ASR"
        for route in [SpeechRoute.system, .http, .webSocket, .webRTC] {
            for proto in [APIProtocol.chat, .responses, .realtime] {
                let editor = ModelConfigViewModel()
                editor.form.activeProvider.baseURL = "http://127.0.0.1:8000/v1"
                editor.form.activeProvider.model = "vision"
                editor.setVisualProtocol(proto)
                editor.selectSpeech(route)
                if route != .system {
                    editor.form.customSpeechEndpoint = "http://127.0.0.1:8001/v1"
                    editor.form.customSpeechModel = "speech"
                }
                let result = try editor.form.validatedModelSetup()
                try check(result.speechRoute == route && result.apiProtocol == proto && result.usesWebRTCVoiceSession == (route == .webRTC)
                          && !result.sendsScreenOverWebRTC, "Independent \(route) + \(proto)")
            }
        }
        vm.apiKeyInput = "sensitive"
        vm.form.activeProvider.baseURL = "https://new.example/v1"
        vm.speechKeyInput = "sensitive"
        vm.form.customSpeechEndpoint = "https://other.example/v1"
        try check(vm.apiKeyInput.isEmpty && vm.speechKeyInput.isEmpty, "Endpoint changes drop pending credentials")
        vm.setVisualProtocol(.realtime)
        vm.addProvider(for: .grounding)
        vm.updateProvider(.grounding) { $0.baseURL = "https://ground.example/v1" }
        vm.form.activeProvider.fallbackModel = "custom-vision"
        vm.groundingKeyInput = "sensitive"
        vm.updateProvider(.grounding) { $0.baseURL = "https://different.example/v1" }
        try check(vm.groundingKeyInput.isEmpty && vm.form.effectiveGroundingModel == "custom-vision",
                  "Grounding key cannot move with edited URL")
        let server = try LoopbackHTTPServer { line in
            if line.contains("/models") {
                return ("200 OK", "application/json", [Data(#"{"data":[{"id":"vision-x"},{"id":"local-asr"}]}"#.utf8)])
            }
            return ("200 OK", "application/sdp", [Data("v=0\r\n".utf8)])
        }
        defer { server.close() }
        vm.form.activeProvider.baseURL = server.baseURL
        vm.form.customSpeechEndpoint = server.baseURL
        vm.updateProvider(.grounding) { $0.baseURL = server.baseURL }
        for slot in [ModelSlot.primary, .speech, .grounding] {
            vm.fetchCatalog(slot)
            for _ in 0..<200 where vm.fetchingModels { try await Task.sleep(for: .milliseconds(10)) }
            try check(vm.discoveredModels.count == 2 && vm.catalogSlot == slot, "Role-specific catalog \(slot)")
        }
        vm.fetchCatalog(.primary)
        vm.form.activeProvider.baseURL = "https://changed.example/v1"
        try await Task.sleep(for: .milliseconds(60))
        try check(vm.catalogSlot == nil && vm.discoveredModels.isEmpty, "Ignore stale catalog results")
        let url = try Endpoint.webrtcURL(baseURL: server.baseURL, model: "custom")
        let answer = try await CallSdpExchangeClient.exchange(offerSDP: "v=0", url: url, apiKey: "")
        try check(answer.hasPrefix("v=0"), "Keyless local SDP exchange")

        var legacy = Preferences()
        legacy.activeProvider = ProviderPreset(id: "joined", name: "Media", baseURL: "https://live.example/v1",
                                              apiProtocol: .webrtc, model: "legacy-live", fallbackModel: "vl",
                                              groundingProviderID: "ground")
        legacy.providers.append(ProviderPreset(id: "ground", name: "Vision", baseURL: "https://vl.example/v1",
                                               apiProtocol: .responses, model: "vl"))
        legacy.recognition = .custom
        legacy.customSpeechProtocol = .webrtcRealtime
        legacy.customSpeechEndpoint = legacy.activeEndpoint
        legacy.customSpeechModel = legacy.model
        state.prefs = legacy
        vm.syncSavedForm(from: state)
        vm.form.activeProvider.model = "edited-live"
        try check(vm.form.effectiveWebRTCModel == "edited-live" && state.prefs == legacy, "Legacy duplicate voice fields never shadow edits")
        vm.selectSpeech(.system)
        try check(!vm.form.usesWebRTCVoiceSession && vm.form.apiProtocol == .responses && vm.form.model == "vl",
                  "Switch from legacy combined configuration reuses dedicated vision model")
        vm.chooseMode(realtime: true)
        try check(vm.linked && vm.form.activeGroundingProvider?.id == "ground", "Return to original cross-provider routing")
        let existing = ProviderPreset(name: "Imported", baseURL: "https://another.example/v1", apiProtocol: .webrtc, model: "other-live")
        vm.form.providers.append(existing)
        vm.useRealtimeProvider(existing)
        try check(vm.form.effectiveWebRTCModel == existing.model && vm.form.activeProviderID == existing.id,
                  "Choose an existing realtime provider")
        vm.setLinked(false)
        vm.selectSpeech(.http)
        vm.chooseMode(realtime: true)
        try check(!vm.linked && vm.form.usesCustomWebRTCSpeech, "Independent voice remains independent across an ASR switch")
        for page in [Page.home, .settings, .access] {
            state.page = page
            let host = NSHostingController(rootView: MenuPopoverView(state: state, modelConfigVM: vm))
            try check(host.view.fittingSize == NSSize(width: 400, height: 504), "Compact menu size \(page)")
        }
    }
}
