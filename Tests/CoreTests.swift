import AppKit
import Foundation
import ScreenCaptureKit

enum Failure:Error {case failed(String)}
@discardableResult func check(_ condition:@autoclosure () throws -> Bool,_ message:String) throws -> Bool {
    guard try condition() else {throw Failure.failed(message)}
    return true
}
func rejects(_ name:String,_ block:()throws->Void) throws {
    do {try block()} catch {return}
    throw Failure.failed("expected rejection: \(name)")
}

actor Stub:ActionPlanner {
    var calls=0
    func plan(provider:Provider,goal:String,frame:Observation,history:[String],apps:[String]) async throws -> Action {
        calls+=1
        switch calls {
        case 1:
            var malformed=ReplyStream(isToolMode: true)
            try malformed.add(Data(#"{"choices":[{"message":{"tool_calls":[{"function":{"name":"click","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
            return try malformed.action()
        case 2:
            try check(provider.preferences.effectiveToolCalls,"retry 1 keeps tool mode and KV")
            var malformed2=ReplyStream(isToolMode: true)
            try malformed2.add(Data(#"{"choices":[{"message":{"tool_calls":[{"function":{"name":"click","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}"#.utf8))
            return try malformed2.action()
        case 3:
            try check(!provider.preferences.effectiveToolCalls,"retry 2 local non-tool fallback")
            return try Core.parse(#"{"kind":"click_element","id":1,"reason":"输入框"}"#)
        case 4:
            try check(provider.preferences.effectiveToolCalls,"next step retains baseProvider tool mode")
            return try Core.parse(#"{"kind":"text","text":"明天下午三点见"}"#)
        case 5:return try Core.parse(#"{"kind":"click_element","id":"2","count":1}"#)
        case 6:return try Core.parse(#"{"kind":"done","summary":"完成"}"#)
        default:throw Failure.failed("replayed action")
        }
    }
}

@main @MainActor struct CoreTests {
    static func main() async throws {
        let base=URL(fileURLWithPath:".build/test-\(UUID().uuidString)",isDirectory:true)
        if CommandLine.arguments.contains("--wave8") {
            try every_example_can_be_carried_out()
            try await LiveWave8SubscriptionAndPrecisionTests.run()
            return
        }
        if let filterIdx = CommandLine.arguments.firstIndex(of: "--filter"),
           filterIdx + 1 < CommandLine.arguments.count {
            let query = CommandLine.arguments[filterIdx + 1].lowercased()
            defer { try? FileManager.default.removeItem(at: base) }
            let suites: [(name: String, offline: Bool, run: @MainActor () async throws -> Void)] = [
                ("every_example_can_be_carried_out", true, { try every_example_can_be_carried_out() }),
                ("LiveAssistantSurfaceTests", true, { try await LiveAssistantSurfaceTests.run(base: base) }),
                ("LiveScreenReplyTests", true, { try LiveScreenReplyTests.run(base: base) }),
                ("ReplyWallClock", false, { try await LiveScreenReplyTests.verifyWallClock(base: base) }),
                ("LiveWave8SubscriptionAndPrecisionTests", true, { try await LiveWave8SubscriptionAndPrecisionTests.run() }),
                ("LiveReceiptLogTests", true, { try LiveReceiptLogTests.run() }),
                ("LiveLogRetentionTests", true, { try await LiveLogRetentionTests.run() }),
                ("LiveModeConfigTests", true, { try LiveModeConfigTests.run() }),
                ("LiveTaskStateTests", true, { try await LiveTaskStateTests.run() }),
                ("LiveDelegationTests", true, { try await LiveDelegationTests.run() }),
                ("LiveClickTests", true, { try await LiveClickTests.run() }),
                ("LiveClickTimingTests", true, { try await LiveClickTimingTests.run() }),
                ("LivePointerRouteTests", true, { try await LivePointerRouteTests.run() }),
                ("LiveSpeechContinuityTests", true, { try await LiveSpeechContinuityTests.run() }),
                ("LiveSiteTests", true, { try await LiveSiteTests.run() }),
                ("LiveSceneTests", false, { try await LiveSceneTests.run() }),
                ("LiveModelRoutingTests", true, { try await LiveModelRoutingTests.run() }),
                ("LiveLongHorizonTests", true, { try await LiveLongHorizonTests.run() }),
                ("LiveWave1Tests", true, { try await LiveWave1Tests.run() }),
                ("LiveWave2Tests", false, { try await LiveWave2Tests.run() }),
                ("LiveWave3Tests", true, { try await LiveWave3Tests.run() }),
                ("LiveWave4Tests", true, { try await LiveWave4Tests.run() }),
                ("LiveWave5Tests", true, { try await LiveWave5Tests.run() }),
                ("LiveWave6ATests", true, { try await LiveWave6ATests.run() }),
                ("LiveWave6BTests", true, { try await LiveWave6BTests.run() }),
                ("LiveWave6CTrackerTests", false, { try await LiveWave6CTrackerTests.run() }),
                ("LiveWave7UnifiedTests", true, { try await LiveWave7UnifiedTests.run() }),
                ("LiveWave9V6Tests", true, { try await LiveWave9V6Tests.run() }),
                ("LiveWave10V070WaveATests", true, { try await LiveWave10V070WaveATests.run(base: base) }),
                ("LiveWave11V070WaveBPlusTests", true, { try await LiveWave11V070WaveBPlusTests.run(base: base) }),
                ("LiveWave12V071Tests", true, { try await LiveWave12V071Tests.run(base: base) }),
                ("LiveWave13AlignedCollabTests", true, { try await LiveWave13AlignedCollabTests.run(base: base) }),
                ("LiveWave14TurboTests", true, { try await LiveWave14TurboTests.run() }),
                ("LiveWave15BerserkTests", true, { try await LiveWave15BerserkTests.run(base: base) }),
                ("LiveWave16CP4Tests", true, { try await LiveWave16CP4Tests.run() }),
                ("LiveWave17CP5Tests", true, { try await LiveWave17CP5Tests.run() }),
                ("LiveWave18CP51HotfixTests", true, { try await LiveWave18CP51HotfixTests.run() }),
                ("LiveWave19CP52ControlTests", true, { try await LiveWave19CP52ControlTests.run() }),
                ("LiveWave20CP53ActivationTests", true, { try await LiveWave20CP53ActivationTests.run() }),
                ("LiveWave21CP54Tests", true, { try await LiveWave21CP54Tests.runAll() }),
                ("LiveWave22CP542Tests", true, { try await LiveWave22CP542Tests.runAll() }),
                ("ActionFeedbackTests", true, { try await ActionFeedbackTests.run() }),
                ("AppRoutingTests", true, { try AppRoutingTests.run() }),
                ("SpeechCommandsTests", true, { try SpeechCommandsTests.run() }),
                ("WebScopeTests", true, { try WebScopeTests.run() }),
                ("PageInputTests", true, { try await PageInputTests.run() }),
                ("SteeringTests", true, { try SteeringTests.run() }),
                ("ClickAlignmentTests", true, { try await ClickAlignmentTests.run() }),
                ("SkydiveParityTests", true, { try await SkydiveParityTests.run(base: base, key: "fake-token") }),
                ("CoreProtocolsAndCatalog", true, { try testProtocolsAndCatalog(key: "fake-token") })
            ]
            let matched = query == "offline"
                ? suites.filter(\.offline)
                : suites.filter { $0.name.lowercased().contains(query) }
            try check(!matched.isEmpty, "no test suite matched --filter \(query)")
            for suite in matched {
                try await suite.run()
            }
            print("PASS --filter \(query) (\(matched.count) suites)")
            return
        }
        if CommandLine.arguments.contains("--live") {
            try LiveScreenReplyTests.run(base: base)
            try await LiveAssistantSurfaceTests.run(base: base)
            try every_example_can_be_carried_out()
            try LiveReceiptLogTests.run()
            try await LiveLogRetentionTests.run()
            try LiveModeConfigTests.run()
            try await LiveDelegationTests.run()
            try await LiveClickTests.run()
            try await LiveClickTimingTests.run()
            try await LivePointerRouteTests.run()
            try await LiveSpeechContinuityTests.run()
            try await LiveSiteTests.run()
            try await LiveSceneTests.run()
            try await LiveModelRoutingTests.run()
            try await LiveLongHorizonTests.run()
            try await LiveWave1Tests.run()
            try await LiveWave2Tests.run()
            try await LiveWave3Tests.run()
            try await LiveWave4Tests.run()
            try await LiveWave5Tests.run()
            try await LiveWave6ATests.run()
            try await LiveWave6BTests.run()
            try await LiveWave6CTrackerTests.run()
            try await LiveWave7UnifiedTests.run()
            try await LiveWave8SubscriptionAndPrecisionTests.run()
            try await LiveWave9V6Tests.run()
            try await LiveWave10V070WaveATests.run(base: base)
            try await LiveWave11V070WaveBPlusTests.run(base: base)
            try await LiveWave12V071Tests.run(base: base)
            try await LiveWave13AlignedCollabTests.run(base: base)
            try await LiveWave14TurboTests.run()
            try await LiveWave15BerserkTests.run(base: base)
            try await LiveWave16CP4Tests.run()
            try await LiveWave17CP5Tests.run()
            try await LiveWave18CP51HotfixTests.run()
            try await LiveWave19CP52ControlTests.run()
            try await LiveWave20CP53ActivationTests.run()
            try await LiveWave21CP54Tests.runAll()
            try WebScopeTests.run()
            return
        }
        if CommandLine.arguments.contains("--model-config") {
            try await SkydiveParityTests.runModelConfiguration(base: base)
            return
        }
        if CommandLine.arguments.contains("--app-routing") {
            try AppRoutingTests.run()
            try SpeechCommandsTests.run()
            try WebScopeTests.run()
            return
        }
        if CommandLine.arguments.contains("--click-alignment") {
            try await ClickAlignmentTests.run()
            return
        }
        defer { try? FileManager.default.removeItem(at: base) }
        let dir=try LocalFiles(directory:base)
        var p=Preferences()
        try check(p.activeEndpoint.isEmpty && p.model.isEmpty && p.fallbackModel.isEmpty && p.recognition == .system && p.providers.count == 1 && !p.providers[0].builtIn, "zero-preset out-of-the-box defaults")
        p.activeProvider = ProviderPreset(
            id: "test-chat",
            name: "Test Chat",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .chat,
            model: "qwen4-35b-a3b",
            fallbackModel: "qwen4-max",
            useToolCalls: false,
            thinking: .off,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .enableThinking)
        )
        p.settle=120
        try dir.save(p)
        try check(try dir.read()==p,"preferences")
        try check(p.model=="qwen4-35b-a3b","configured model")
        try check(try Endpoint.normalize("https://EXAMPLE.com/v1/")=="https://example.com/v1","normalize")
        try rejects("insecure remote"){_=try Endpoint.normalize("http://example.com/v1")}
        try rejects("embedded auth"){_=try Endpoint.normalize("https://me@host/v1")}
        let key="fake-token"
        let client=ModelClient()
        var defaultProfile=p
        defaultProfile.pace = .balanced
        try check(defaultProfile.model=="qwen4-35b-a3b" && !defaultProfile.effectiveToolCalls && defaultProfile.pace.imageLimit==1568 && defaultProfile.pace.jpegQuality==0.78,"balanced vision profile under ultraFast")
        let jsonRequest=try client.request(provider:Provider(defaultProfile,token:key),input:"demo",image:Data([1,2,3]))
        let jsonBody=try JSONSerialization.jsonObject(with:jsonRequest.httpBody!) as! [String:Any]
        try check((jsonBody["response_format"] as? [String:String])?["type"]=="json_object" && jsonBody["tools"]==nil && jsonBody["enable_thinking"] as? Bool==false,"balanced JSON only")
        var legacy=defaultProfile
        legacy.activeProvider.model="qwen3-vl-plus"
        legacy.activeProvider.useToolCalls=true
        try check(legacy.effectiveToolCalls,"provider preset respects tool setting")
        legacy.activeProvider.useToolCalls.toggle()
        let roundTrip=try JSONDecoder().decode(Preferences.self,from:JSONEncoder().encode(legacy))
        try check(!roundTrip.effectiveToolCalls && roundTrip.model=="qwen3-vl-plus","persist active provider override")
        legacy.pace = .precise
        try check(legacy.pace.imageLimit==1568 && legacy.pace.jpegQuality==0.80,"precise pace metrics")
        legacy.pace = .fast
        try check(legacy.pace.imageLimit==1568 && legacy.pace.jpegQuality==0.78,"fast pace metrics under ultraFast")
        legacy.activeProvider = ProviderPreset(
            id: "volc-plan",
            name: "Volc Plan",
            baseURL: ArkSpeech.planURL,
            apiProtocol: .chat,
            model: "doubao-seed-2.1-lite",
            useToolCalls: true,
            thinking: .off,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .thinkingObject)
        )
        legacy.pace = .balanced
        try check(legacy.effectiveToolCalls && legacy.model=="doubao-seed-2.1-lite","Volces Agent Plan isolated")
        for mode in [ThinkingMode.off,.providerDefault,.on,.low,.medium,.high] {
            p.activeProvider.thinking=mode
            let req=try client.request(provider:Provider(p,token:key),input:"demo",image:nil)
            let o=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
            let expectedFlag:Bool? = mode == .providerDefault ? nil : (mode != .off)
            try check((o["enable_thinking"] as? Bool)==expectedFlag,"thinking flag \(mode)")
            let expectedEffort:String? = [.low,.medium,.high].contains(mode) ? mode.rawValue : nil
            try check((o["reasoning_effort"] as? String)==expectedEffort,"effort \(mode)")
        }
        p.activeProvider = legacy.activeProvider
        p=p.withModelOverride("doubao-seed-2.0-mini",thinking:.off)
        let req=try client.request(provider:Provider(p,token:key),input:"demo",image:nil)
        let body=try JSONSerialization.jsonObject(with:req.httpBody!) as! [String:Any]
        try check(req.url?.absoluteString==ArkSpeech.planURL+"/chat/completions","Ark Plan only")
        try check(body["enable_thinking"]==nil && (body["thinking"] as? [String:String])?["type"]=="disabled","Ark thinking")
        try check(body["model"] as? String=="doubao-seed-2.0-mini","Ark Mini")
        p=Preferences()
        print("PASS provider modes, endpoint and plan restriction")

        func fragment(_ index:Int,_ args:String,_ done:Bool=false)throws->Data {
            let part:[String:Any]=["index":index,"id":"ID","function":["name":"operate","arguments":args]]
            var reply:[String:Any]=["delta":["tool_calls":[part]]]
            if done {reply["finish_reason"]="tool_calls"}
            return try JSONSerialization.data(withJSONObject:["choices":[reply]])
        }
        var r=ReplyStream()
        try r.add(fragment(0,#"{"kind":"click","x":4,"#))
        try rejects("unfinished reply"){_=try r.action()}
        try r.add(fragment(0,#""y":10,"reason":"test"}"#,true))
        try check(try r.action().y==10,"SSE concatenate")
        try rejects("two calls"){var second=ReplyStream();try second.add(fragment(1,"{}"))}
        var malformed=ReplyStream()
        try malformed.add(fragment(0,"",true))
        do {
            _=try malformed.action()
            throw Failure.failed("missing tool arguments not rejected")
        } catch is ModelFormatError {}
        try rejects("unknown tool"){_=try Core.parse(#"{"kind":"action","x":42}"#)}
        try rejects("conflicting targets"){_=try Core.parse(#"{"kind":"click","x":9,"y":3,"id":1}"#)}
        try check(try Core.parse(#"{"kind":"press_key","key":"command+F"}"#).keys==["CMD","F"],"typed fallback")
        try check(try Core.parse(#"{"kind":"click","x":50.0,"y":150,"id":null}"#).x==50,"numeric fallback")
        print("PASS SSE, one action, type and format validation")

        // Inspect constructed events only. These tests never post a key.
        let keyboard=InputExecutor(isolated:true)
        for keyName in ["T","L","F","A","Q","W","K"] {
            let events=try keyboard.shortcutEvents(["CMD",keyName])
            try check(events.map(\.type)==[.flagsChanged,.keyDown,.keyUp,.flagsChanged],"chord boundaries")
            try check(events.map(\.flags)==[.maskCommand,.maskCommand,.maskCommand,[]],"release command after \(keyName)")
            try check(events.first?.getIntegerValueField(.keyboardEventKeycode)==55 &&
                      events.last?.getIntegerValueField(.keyboardEventKeycode)==55,"same modifier released")
        }
        let multi=try keyboard.shortcutEvents(["CMD","SHIFT","D"])
        try check(multi.map{$0.getIntegerValueField(.keyboardEventKeycode)}==[55,56,2,2,56,55],"reverse modifier release")
        try check(multi.suffix(2).map(\.flags)==[.maskCommand,[]],"last shortcut fully released")
        let enterEvents=try keyboard.shortcutEvents(["RETURN"])
        try check(enterEvents.count==2 && enterEvents.allSatisfy{$0.flags.isEmpty},"unmodified RETURN")
        for side in [54,55,56,58,59,60,61,62] {
            try check(InputExecutor.heldModifier {Int($0)==side},"respect held modifiers on both sides")
        }
        try check(!InputExecutor.heldModifier {_ in false},"no stale aggregate state")
        try rejects("invalid modifier"){_=try keyboard.shortcutEvents(["CMD","CMD","A"])}
        try rejects("model cannot silently quit"){_=try Core.parse(#"{"kind":"key","keys":["CMD","Q"]}"#)}
        try rejects("model cannot blindly close window"){_=try Core.parse(#"{"kind":"key","keys":["CMD","SHIFT","W"]}"#)}
        try rejects("model cannot hold CMD+W"){_=try Core.parse(#"{"kind":"key","keys":["CMD","W"],"hold_ms":100}"#)}
        let coercedTabClose = try Core.parse(#"{"kind":"key","keys":["CMD","W"]}"#)
        try check(coercedTabClose.kind == .close && coercedTabClose.close_target == "tab" && coercedTabClose.closeTarget == .tab && coercedTabClose.app == nil,
                  "CMD+W auto-coerces to close(tab)")
        try check(MenuIntent.find.binding(title:"查找…",key:"f",modifiers:0)==["CMD","F"],"enabled find")
        try check(MenuIntent.find.binding(title:"Search",key:"k",modifiers:0)==["CMD","K"],"alternate search chord")
        try check(MenuIntent.find.binding(title:"替换",key:"F",modifiers:0)==nil,"unrelated menu")
        try check(MenuIntent.closeWindow.binding(title:"关闭窗口",key:"W",modifiers:1)==["CMD","SHIFT","W"],"window binding")
        try check(MenuIntent.closeWindow.binding(title:"关闭标签页",key:"W",modifiers:0)==nil,"do not close tab for window")
        try check(MenuIntent.closeTab.binding(title:"Close Tab",key:"w",modifiers:0)==["CMD","W"],"tab binding")
        try check(MenuIntent.quit.binding(title:"退出登录",key:"Q",modifiers:0)==nil,"keep logged in")
        print("PASS complete modifier sequences and subsequent typing")

        var cursor=TranscriptCursor()
        let partial=SpeechPacket(text:"打开备忘录，然后输入",parts:[],last:false)
        try check(cursor.update(partial, speedProfile: .standard).isEmpty,"standard unstable")
        try check(cursor.update(partial, speedProfile: .standard)==["打开备忘录"],"standard early dispatch")
        var turboEarlyCursor=TranscriptCursor()
        try check(turboEarlyCursor.update(partial, speedProfile: .ultraFast)==["打开备忘录"],"ultraFast 1-hit early dispatch")
        let a=SpeechPart(text:"打开备忘录，然后输入一。",start:100,end:2100,final:true)
        let b=SpeechPart(text:"点击下一步。",start:3000,end:4160,final:true)
        let end=SpeechPacket(text:a.text+b.text,parts:[a,b],last:true)
        let out=cursor.update(end).map(TranscriptCursor.normalized)
        try check(out==["然后输入一","点击下一步"],"cumulative")
        try check(cursor.update(end).isEmpty,"no replay")
        var media=TranscriptCursor()
        try check(media.update(.init(text:"暂停",parts:[],last:false)).isEmpty,"no partial stop")
        try check(media.update(.init(text:"暂停播放",parts:[],last:true))==["暂停播放"],"media command")
        let asr=Data(#"{"result":{"text":"去音乐","utterances":[{"text":"去音乐","start_time":0,"end_time":1350,"definite":true}]}}"#.utf8)
        var bytes=ArkSpeech.packet(0x92,data:asr)
        bytes[2]=0x10
        let packet=try ArkSpeech.unpack(bytes)
        try check(packet.last && packet.parts.first?.end==1350 && packet.parts.first?.final==true,"final ASR")
        try rejects("truncated ASR"){_=try ArkSpeech.unpack(Data(bytes.dropLast(3)))}
        print("PASS ASR binary, early dispatch, update deduplication and media phrases")

        let music=AppTarget(id:"com.apple.Music",name:"音乐",path:URL(fileURLWithPath:"/System/Applications/Music.app"))
        for g in ["帮我打开我的苹果音乐","请帮我打开Apple Music。","然后切换到音乐","open Music","打开苹果音乐吧"] {
            try check(AppTarget.requestedStart(g,apps:[music])==music && music.onlyLaunch(g),"local launch \(g)")
        }
        try check(!music.onlyLaunch("打开音乐然后搜索歌曲"),"preserve goal")
        try await ClickAlignmentTests.run()
        try AppRoutingTests.run()
        try SpeechCommandsTests.run()
        try WebScopeTests.run()
        try await PageInputTests.run()
        try SteeringTests.run()
        var joined=SpeechCommands()
        try check(joined.accept("帮我打开我的。",apps:[music]).isEmpty,"unfinished app")
        try check(joined.accept("苹果音乐，然后",apps:[music])==["帮我打开我的苹果音乐"],"join an app name without targeting previous foreground")
        try check(joined.accept("然后搜索，",apps:[music]).isEmpty,"hold search verb")
        try check(joined.accept("春天。",apps:[music])==["然后搜索春天"],"join a query")
        let video=AppTarget(id:"test.viewer",name:"示例",path:URL(fileURLWithPath:"/Applications/Sample.app"))
        let helper=AppTarget(id:"test.helper",name:"示例",path:video.path.appendingPathComponent("Contents/MacOS/Worker.app"))
        let sibling=AppTarget(id:"test.another",name:"示例",path:URL(fileURLWithPath:"/Applications/Another.app"))
        let companion=AppTarget(id:"test.other",name:"独立播放器",path:video.path.appendingPathComponent("Contents/Player.app"))
        let applications=[helper,video,sibling,companion]
        try check(AppTarget.enclosingID(of:helper,in:applications)==video.id,"same name nested helper resolves to outer bundle")
        try check(AppTarget.enclosingID(of:sibling,in:applications)==nil && AppTarget.enclosingID(of:companion,in:applications)==nil,"unrelated apps not merged")
        try check(joined.accept("打开示例视频，然后搜索。",apps:[video])==["打开示例视频"],"dispatch app and hold incomplete search")
        try check(joined.accept("春天",apps:[video])==["搜索春天"],"search after silence")
        try check(joined.accept("打开示例然后搜索风景",apps:[video])==["打开示例","搜索风景"],"continuous voice")
        try check(joined.accept("输入“先走，然后打开大门”",apps:[video])==["输入“先走，然后打开大门”"],"do not split dictated text")
        try check(joined.accept("帮我搜索",apps:[video]).isEmpty,"held prefix")
        try check(joined.accept("打开示例",apps:[video])==["打开示例"],"independent new instruction")
        try check(joined.accept("那个示例视频，然后",apps:[video])==["打开示例视频"],"app name with filler")
        try check(joined.accept("示例，帮我打开我的示例",apps:[video])==["帮我打开我的示例"],"do not launch twice")
        try check(joined.accept("这一集的话大家可能都看过了",apps:[video]).isEmpty,"ambient narration")
        let browser=AppTarget(id:"local.demo",name:"Demo",path:URL(fileURLWithPath:"/demo/Demo.app"),defaultBrowser:true)
        try check(AppTarget.requestedStart("帮我在浏览器中搜索春天",apps:[browser])==browser && browser.onlyLaunch("帮我打开浏览器"),"default browser is not hardcoded")
        try check(SearchCommand.parse("帮我打开浏览器，搜索春天。",target:browser)?.query=="春天","browser search")
        try check(SearchCommand.parse("然后帮我打开浏览器搜索林俊杰",target:browser)?.query=="林俊杰","spoken default-browser search")
        let quote="名侦探柯南"
        for source in ["帮我打开浏览器，然后打开哔哩哔哩，搜索“名侦探柯南”",
                       "打开哔哩哔哩，搜索名侦探柯南","在哔哩哔哩里面搜索《名侦探柯南》",
                       "然后在这个哔哩哔哩里面去帮我搜索《名侦探柯南》",
                       "然后在哔哩哔哩这个页面里面去帮我搜索名侦探柯南"] {
            let task=BrowserTask.parse(source,in:browser)
            try check(task?.scope == .page && task?.destination=="哔哩哔哩" && task?.search?.command.query==quote,"site binding \(source) -> \(String(describing:task))")
        }
        var conversation=SpeechCommands()
        try check(conversation.accept("然后在哔哩哔哩这个页面里面",apps:[browser]).isEmpty,"wait for page instruction")
        let continuation=conversation.accept("去帮我搜索名侦探柯南",apps:[browser])
        try check(continuation.count==1 && BrowserTask.parse(continuation[0],in:browser)?.destination=="哔哩哔哩","keep page through ASR boundary")
        let actual=conversation.accept("帮我打开浏览器，然后打开哔哩哔哩，搜索“名侦探柯南”",apps:[browser])
        try check(actual.count==2 && BrowserTask.parse(actual[1],in:browser)?.open==true,"route spoken compound to website")
        let currentPage=BrowserTask.parse("搜索“名侦探柯南”",in:browser)
        try check(currentPage?.route(blank:true) == .web && currentPage?.route(blank:false) == .page,"plain follow-up depends on actual page")
        for query in ["浏览器","全网搜索","在地址栏里搜索","打开网页"] {
            let plan=BrowserTask.parse("搜索“"+query+"”",in:browser)
            try check(plan?.scope == .automatic && plan?.search?.command.query==query,"user data cannot change scope")
        }
        for source in ["在浏览器里搜索春天","在地址栏搜索春天","全网搜索春天","打开浏览器，然后搜索春天"] {
            try check(BrowserTask.parse(source,in:browser)?.route(blank:false) == .web,"explicit global scope \(source)")
        }
        for source in ["在当前网站搜索春天","在这个网页里搜索春天","站内搜索春天","在下面搜索春天"] {
            try check(BrowserTask.parse(source,in:browser)?.scope == .page,"on-page scope \(source)")
        }
        try check(BrowserTask.parse("输入“在网站里搜索春天”",in:browser)==nil,"literal instruction is data")
        try check(BrowserTask.parse("在书店里面搜索春天",in:video)==nil,"non-browser intact")
        try check(BrowserSurface.sameSite("www.example.org","search.example.org") && !BrowserSurface.sameSite("example.org","newexample.org") && !BrowserSurface.sameSite("shop.example.org","different.example.org"),"domain boundaries")
        let webPage=BrowserSurface(content:CGRect(x:20,y:120,width:960,height:610),host:"example.org",document:1,blank:false)
        func allowed(_ action:Action,_ point:CGPoint?=nil,_ entered:Bool=false,_ focus:Bool=false)->Bool {
            webPage.allows(action,point:point,query:quote,entered:entered,verifiedFocus:focus)
        }
        try check(!allowed(Action(kind:.click),CGPoint(x:350,y:96)) && allowed(Action(kind:.click),CGPoint(x:350,y:152)),"restrict clicks to page")
        try check(!["F","L","T"].contains{allowed(Action(kind:.key,keys:["CMD",$0]))},"disable cross-scope keyboard fallback")
        try check(allowed(Action(kind:.text,text:quote),nil,false,true) && !allowed(Action(kind:.text,text:quote),nil,false,false),"verified page focus before typing")
        try check(allowed(Action(kind:.key,keys:["RETURN"]),nil,true,true) && !allowed(Action(kind:.key,keys:["RETURN"]),nil,true,false),"verified page focus before submission")
        print("PASS active website, combined and segmented speech, quoted terms, scope, focus and subdomains")
        let request="试着帮我打开浏览器搜索一下林俊杰"
        try check(AppTarget.requestedStart(request,apps:[browser])==browser && SearchCommand.parse(request,target:browser)?.query=="林俊杰","prelude respects explicit target")
        try check(ClickRequest.isSingle("点击第一个选项") && ClickRequest.isSingle("然后帮我点一下第一个"),"single click")
        try check(ClickRequest.ordinal("然后帮我点击第一个") && !ClickRequest.ordinal("关闭第一个窗口"),"content ranks are not AX numbers")
        let view=CGRect(x:-1120,y:45,width:950,height:650)
        let nativeButton=AXItem(id:17,role:"AXButton",label:"更多",frame:view,canPress:true)
        try check(ClickRequest.namedButton("点击更多",in:[nativeButton])==nativeButton,"exact local button")
        try check(ClickRequest.namedButton("点击更多",in:[nativeButton,nativeButton])==nil,"duplicate labels need context")
        try check(ClickRequest.namedButton("点击更",in:[nativeButton])==nil && ClickRequest.namedButton("点击更多然后输入你好",in:[nativeButton])==nil,"no local match for partial or complex instructions")
        let restarted="帮我搜索，帮我点击第一个《远方》"
        try check(PlaybackIntent.refersToResult("帮我帮我播放它") && PlaybackIntent.refersToResult("然后帮我播放她") && !PlaybackIntent.refersToResult("播放另外一首") && !PlaybackIntent.refersToResult("发送给他"),"spoken reference limited to content")
        try check(CommandPlan.steps(restarted,apps:[])==["帮我点击第一个《远方》"] && ClickRequest.ordinal(restarted),"spoken restart before ordinal")
        try check(CommandPlan.steps("输入「\(restarted)」",apps:[])==["输入「\(restarted)」"],"never rewrite dictated text")
        try check(ClickRequest.invalidTarget(goal:"帮我帮我播放它",ordinal:false,point:view.center,bounds:view,isWindowButton:true),"do not misroute content actions to window controls")
        try check(!ClickRequest.invalidTarget(goal:"最小化",ordinal:false,point:view.center,bounds:view,isWindowButton:true),"explicit window control still available")
        try check(ClickRequest.navigationArea(CGPoint(x:-1096,y:80),bounds:view) && !ClickRequest.navigationArea(view.center,bounds:view),"exclude window chrome")
        try check(ClickRequest.isSingle("我们再点击它") && ClickRequest.isSingle("然后选择第一个网站点击它"),"conversational click")
        for goal in ["帮我在浏览器搜索林俊杰，点击第一个","试着帮我打开浏览器搜索林俊杰然后打开第一个结果","搜索林俊杰，接着选择第一条"] {
            let plan=SearchSequence.parse(goal,target:browser)
            try check(plan?.command.query=="林俊杰" && plan?.followUp != nil,"search once then click once")
        }
        try check(SearchSequence.parse("搜索“春天，然后点击第一个”",target:browser)==nil,"never split quoted content")
        let multiApp="帮我打开浏览器，搜索林俊杰，然后关闭浏览器。\n再打开我的苹果音乐，搜索孙燕姿的《绿光》并且播放它。"
        let parts=CommandPlan.steps(multiApp,apps:[browser,music])
        let spokenPlan=CommandPlan.steps("首先，帮我打开浏览器，搜索林俊杰，点击第一个，然后关闭浏览器。\n再帮我打开我的苹果音乐，搜索孙燕姿的《绿光》。",apps:[browser,music])
        try check(spokenPlan.count==3 && AppTarget.requestedStart(spokenPlan[0],apps:[browser,music])==browser && CloseCommand.parse(spokenPlan[1],apps:[browser,music],current:music)?.target==browser,"prelude and ordered close")
        try check(CommandPlan.steps("搜索春天，然后退出示例",apps:[video])==["搜索春天","退出示例"],"exit follows search")
        for (phrase,scope) in [("退出示例",MenuIntent.quit),("关掉示例",.closeWindow),("关掉示例的窗口",.closeWindow),("关闭示例的当前标签页",.closeTab)] {
            let command=CloseCommand.parse(phrase,apps:[video],current:browser)
            try check(command?.intent==scope && command?.target==video && command?.named==true,"named close \(phrase)")
        }
        try check(CloseCommand.parse("帮我关闭苹果音乐应用窗口。",apps:[music],current:browser)?.intent == .closeWindow &&
                  CloseCommand.parse("帮我关闭苹果音乐应用窗口。",apps:[music],current:browser)?.target == music,"compound app+window suffix with trailing punctuation")
        try check(CloseCommand.parse("关闭关闭这个窗口",apps:[video],current:video)?.intent == .closeWindow &&
                  CloseCommand.parse("关闭，关闭这个窗口",apps:[video],current:video)?.intent == .closeWindow,"stuttered close window collapses to single CloseCommand")
        try check(CloseCommand.parse("关掉关掉这个页面",apps:[browser],current:browser)?.intent == .closeTab,"stuttered close tab collapses to single CloseCommand")
        try check(CloseCommand.parse("关闭这个软件。",apps:[music],current:music)?.intent == .closeWindow &&
                  CloseCommand.parse("关闭这个软件。",apps:[music],current:music)?.named == false,"generic close app software defaults to closeWindow")
        try check(CommandPlan.steps("关闭这个窗口，关闭这个窗口",apps:[video]) == ["关闭这个窗口"],"adjacent non-progressive duplicate close collapses to 1 step")
        try check(CommandPlan.steps("关闭这个窗口，再关闭这个窗口",apps:[video]).count == 2,"explicit progressive close stays 2 steps")
        try check(CommandPlan.steps("关闭苹果音乐，再关闭浏览器",apps:[music,browser]).count == 2,"multi-app progressive close stays 2 steps")
        try check(CloseCommand.parse("关闭这个浏览器",apps:[music,browser],current:music) == nil,"role mismatch browser suffix must not close non-browser foreground app")
        try check(CloseCommand.parse("关闭这个播放器",apps:[music,browser],current:browser) == nil,"role mismatch player suffix must not close browser foreground app")
        try check(CloseCommand.parse("关闭苹果音乐的网页",apps:[music,browser],current:browser) == nil,"page suffix rejected on non-browser named target")
        try check(music.onlyLaunch("我想打开我的苹果音乐应用") && !AppTarget.launchText("我想看名侦探柯南").explicit,"courtesy launch prefix and compound suffixes")
        let wechat = AppTarget(id: "com.tencent.xinWeChat", name: "微信", path: URL(fileURLWithPath: "/Applications/WeChat.app"))
        try check(!wechat.onlyLaunch("打开微信聊天"),"non-app noun must not collapse into onlyLaunch")

        // Controlled semantic close action, sanitizer preservation & restricted raw chord detection
        let parsedClose = try Core.parse(#"{"kind":"close","close_target":"window","app":"苹果音乐"}"#)
        try check(parsedClose.kind == .close && parsedClose.closeTarget == .window && parsedClose.app == "苹果音乐","Core.parse controlled close")
        let sanitizedClose = ReplyStream.sanitizeOperateArguments(#"{"kind":"close","close_target":"window","app":"苹果音乐","x":0,"count":1,"thought":"关闭音乐"}"#)
        let reparsedClose = try Core.parse(sanitizedClose)
        try check(reparsedClose.kind == .close && reparsedClose.closeTarget == .window && reparsedClose.app == "苹果音乐","sanitizeOperateArguments preserves close_target and app")
        let liveClose = LiveOperation.decode(["goal":"关闭苹果音乐窗口","kind":"close","close_target":"window","app":"苹果音乐"])
        try check(liveClose?.kind == .perform && liveClose?.operation?.kind == .close && liveClose?.operation?.closeTarget == .window,"LiveOperation.decode close")
        try check(LiveOperation.proposedCloseChord(#"{"kind":"key","keys":["CMD","Q"],"goal":"关闭"}"#) == .quit &&
                  LiveOperation.proposedCloseChord(#"{"kind":"key","keys":["CMD","W"],"goal":"关闭"}"#) == .closeWindow &&
                  LiveOperation.proposedCloseChord(#"{"kind":"key","keys":["CMD","C"],"goal":"复制"}"#) == nil,"LiveOperation.proposedCloseChord")

        // Causal DestructiveGuard: 4-scenario matrix + multi-app + empty-title tab guard
        var dGuard = DestructiveGuard()
        let snapA = DestructiveSnapshot(pid: 101, bundleID: browser.id, windowID: 5001, tabCount: 3, title: "页面A", appName: "浏览器")
        let snapB = DestructiveSnapshot(pid: 101, bundleID: browser.id, windowID: 5001, tabCount: 2, title: "页面B", appName: "浏览器")
        let snapEmpty = DestructiveSnapshot(pid: 101, bundleID: browser.id, windowID: 5001, tabCount: nil, title: "", appName: "浏览器")
        let winA = DestructiveSnapshot(pid: 202, bundleID: music.id, windowID: 6001, tabCount: nil, title: "音乐1", appName: "苹果音乐")
        let winB = DestructiveSnapshot(pid: 202, bundleID: music.id, windowID: 6002, tabCount: nil, title: "音乐2", appName: "苹果音乐")
        // Scenario 1: prior attempt failed (unverified) OR target A still open -> 0ms allow retry!
        dGuard.recordClose(intent: .closeTab, before: snapA, verified: false, voiceEpoch: 1, speechStartedTicks: 1_000_000_000, completedTicks: 2_000_000_000)
        try check(dGuard.evaluateClose(intent: .closeWindow, currentTarget: snapA, named: false, utterance: "关闭这个软件", voiceEpoch: 2, speechStartedTicks: 2_100_000_000) == .allow,"failed prior close allows immediate impatient retry")
        dGuard.recordClose(intent: .closeTab, before: snapA, verified: true, voiceEpoch: 2, speechStartedTicks: 2_100_000_000, completedTicks: 3_000_000_000)
        try check(dGuard.evaluateClose(intent: .closeWindow, currentTarget: snapA, named: false, utterance: "关闭这个软件", voiceEpoch: 3, speechStartedTicks: 3_100_000_000) == .allow,"still-alive identical target allows immediate retry")
        // Scenario 2: duplicate within same speech turn -> hard block!
        if case .blockDuplicateTurn = dGuard.evaluateClose(intent: .closeTab, currentTarget: snapB, named: false, utterance: "关闭这个页面", voiceEpoch: 2, speechStartedTicks: 3_200_000_000) {
        } else { throw DiveError("expected blockDuplicateTurn on same voiceEpoch") }
        // Multi-app progressive close in same voiceEpoch -> allowed!
        try check(dGuard.evaluateClose(intent: .closeWindow, currentTarget: winA, named: true, utterance: "关闭浏览器，再关闭苹果音乐", voiceEpoch: 2, speechStartedTicks: 3_200_000_000) == .allow,"explicit progressive different-app close allowed in same turn")
        // Scenario 3: causal race (spoke before seeing B, <= 800ms after A closed) -> block cascade to B!
        if case .blockCausalCascade = dGuard.evaluateClose(intent: .closeTab, currentTarget: snapB, named: false, utterance: "关闭这个软件", voiceEpoch: 3, speechStartedTicks: 3_500_000_000) {
        } else { throw DiveError("expected blockCausalCascade within 800ms reaction window") }
        // Empty-title tabs with unknown tabCount must NOT bypass cascade protection via "" == ""
        dGuard.recordClose(intent: .closeTab, before: snapEmpty, verified: true, voiceEpoch: 10, speechStartedTicks: 6_000_000_000, completedTicks: 6_200_000_000)
        if case .blockCausalCascade = dGuard.evaluateClose(intent: .closeTab, currentTarget: snapEmpty, named: false, utterance: "关闭这个页面", voiceEpoch: 11, speechStartedTicks: 6_500_000_000) {
        } else { throw DiveError("expected cascade block on empty-title tabs without tabCount") }
        // Scenario 4: spoke AFTER seeing B (> 800ms after A closed) -> allow naturally without magic words!
        dGuard.recordClose(intent: .closeTab, before: snapA, verified: true, voiceEpoch: 2, speechStartedTicks: 2_100_000_000, completedTicks: 3_000_000_000)
        try check(dGuard.evaluateClose(intent: .closeTab, currentTarget: snapB, named: false, utterance: "关闭这个页面", voiceEpoch: 4, speechStartedTicks: 4_100_000_000) == .allow,"seeing new page B then saying close naturally allowed")
        // Explicit progression allowed even within 800ms
        try check(dGuard.evaluateClose(intent: .closeTab, currentTarget: snapB, named: false, utterance: "再关一个", voiceEpoch: 5, speechStartedTicks: 3_400_000_000) == .allow,"explicit progression allowed")
        // Window cascade protection
        dGuard.recordClose(intent: .closeWindow, before: winA, verified: true, voiceEpoch: 6, speechStartedTicks: 5_000_000_000, completedTicks: 5_200_000_000)
        if case .blockCausalCascade = dGuard.evaluateClose(intent: .closeWindow, currentTarget: winB, named: true, utterance: "关闭苹果音乐", voiceEpoch: 7, speechStartedTicks: 5_600_000_000) {
        } else { throw DiveError("expected window cascade block to winB within 800ms") }
        try check(dGuard.summaryForModel()?.contains("最近关闭回执") == true,"structured close receipt for model")

        // Item-level delete classification (never harms editable/web-area typing; still guards delete-button clicks)
        let cmdDel = Action(kind: .key, keys: ["CMD", "BACKSPACE"])
        let bareDel = Action(kind: .key, keys: ["BACKSPACE"])
        let delClick = Action(kind: .click, x: 500, y: 500)
        try check(DestructiveGuard.isItemDeleteAction(cmdDel, focusedRole: "AXOutline") &&
                  DestructiveGuard.isItemDeleteAction(bareDel, focusedRole: "AXTable") &&
                  !DestructiveGuard.isItemDeleteAction(bareDel, focusedRole: "AXWebArea") &&
                  !DestructiveGuard.isItemDeleteAction(bareDel, focusedRole: "AXGroup") &&
                  !DestructiveGuard.isItemDeleteAction(bareDel, focusedRole: "AXTextField") &&
                  !DestructiveGuard.isItemDeleteAction(cmdDel, focusedRole: "AXSearchField") &&
                  DestructiveGuard.isItemDeleteAction(delClick, focusedRole: "AXSearchField", targetLabel: "删除"),"item delete guard protects non-text items and delete clicks without harming web/text editing")

        // ProgressGuard: effective scrolling resets same counter; non-input delete caps at 1 repeat
        var scrollGuard = ProgressGuard()
        let dummyCtx = CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        dummyCtx.setFillColor(CGColor(gray: 0.2, alpha: 1)); dummyCtx.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        let dummyPic = try Picture(dummyCtx.makeImage()!)
        let dummyBounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let obs1 = Observation(pid: 99, bundle: browser.id, name: "浏览器", windowID: 1, bounds: dummyBounds, ax: AXContext(windowTitle: "T1", windowFrame: dummyBounds, items: [], focusedRole: "AXWebArea", secure: false, focusedFrame: nil), picture: dummyPic, captured: Date())
        let obs2 = Observation(pid: 99, bundle: browser.id, name: "浏览器", windowID: 1, bounds: dummyBounds, ax: AXContext(windowTitle: "T2", windowFrame: dummyBounds, items: [], focusedRole: "AXWebArea", secure: false, focusedFrame: nil), picture: dummyPic, captured: Date())
        let scrollAct = Action(kind: .scroll, x: 500, y: 500, dx: 0, dy: -400)
        for _ in 0..<12 {
            try scrollGuard.before(scrollAct, in: obs1)
            _ = try scrollGuard.observed(obs1, obs2, action: scrollAct)
        }
        var delGuard = ProgressGuard()
        let tableObs = Observation(pid: 99, bundle: music.id, name: "音乐", windowID: 2, bounds: dummyBounds, ax: AXContext(windowTitle: "曲库", windowFrame: dummyBounds, items: [], focusedRole: "AXTable", secure: false, focusedFrame: nil), picture: dummyPic, captured: Date())
        try delGuard.before(cmdDel, in: tableObs)
        try rejects("second non-input CMD+BACKSPACE blocked by ProgressGuard") { try delGuard.before(cmdDel, in: tableObs) }
        try check(CloseCommand.parse("关闭当前窗口",apps:[video],current:video)?.intent == .closeWindow,"current window")
        try check(CloseCommand.parse("关闭这个标签页",apps:[video],current:video)?.intent == .closeTab,"current tab")
        for refused in ["不要关闭示例","关闭所有窗口","输入“关闭示例”","关闭","搜索关闭示例","退出登录"] {
            try check(CloseCommand.parse(refused,apps:[video],current:browser)==nil,"avoid unintended shortcut \(refused)")
        }
        try check(parts==["帮我打开浏览器，搜索林俊杰","关闭浏览器","打开我的苹果音乐，搜索孙燕姿的《绿光》并且播放它"],"complete every requested application stage")
        try check(CommandPlan.closeTarget(parts[1],apps:[music,browser])==browser && CommandPlan.closeTarget("不要关闭浏览器",apps:[browser])==nil,"explicit named close only")
        let follow=SearchSequence.parse(parts[2],target:music)
        try check(follow?.command.query=="孙燕姿 绿光" && follow?.followUp=="播放它","search then play")
        let dictated="输入“先关闭浏览器，再打开音乐”，然后发送"
        try check(CommandPlan.steps(dictated,apps:[music,browser])==[dictated],"do not parse quoted instructions")
        try check(!ClickRequest.isSingle("点击第一个，然后输入内容") && !ClickRequest.isSingle("点两下") && !ClickRequest.isSingle("打开示例然后点击第一个"),"compound click")
        try check(SearchCommand.parse("然后搜索林俊杰的《江南》",target:video)?.query=="林俊杰 江南","spoken multi-entity title")
        try check(SearchCommand.parse("搜索“示例的《作品》”",target:video)?.query=="示例的《作品》","literal search")
        let screen=CGRect(x:-1440,y:37,width:1190,height:745)
        let dimensions=DesktopCapture.dimensions(screen,limit:1080)
        try check(WindowFrames.localCheck("检测窗口采集。") && !WindowFrames.localCheck("检测窗口采集，然后发消息"),"local capture only")
        try check(!WindowFrames.hasContent([UInt8](repeating:255,count:4000)+[0]) && !WindowFrames.hasContent([UInt8](repeating:0,count:4000)),"reject blank windows")
        try check(WindowFrames.hasContent([UInt8](repeating:240,count:3000)+[UInt8](repeating:90,count:1000)),"non-blank window")
        try check(SearchEvidence.queryMatches("\u{200b}春天 ","春天") && !SearchEvidence.queryMatches("春天到了","春天"),"editor trim only")
        try check(!SearchEvidence.queryMatches("alibaba.com/old-subpage","alibaba.com"),"never relax queryMatches for autocomplete suffixes")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/old-subpage",selectedUTF16Range:CFRange(location:11,length:12),expected:"alibaba.com").canStrip,"strict trailing inline autocomplete is eligible for single backspace")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/",selectedUTF16Range:CFRange(location:11,length:1),expected:"alibaba.com").canStrip,"trailing slash autocomplete is eligible")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com",selectedUTF16Range:CFRange(location:7,length:4),expected:"alibaba").canStrip,"web search domain autocomplete is eligible")
        try check(!SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com foo",selectedUTF16Range:CFRange(location:12,length:3),expected:"alibaba.com").canStrip,"reject trailing space before selection that changes URL into web search")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"https://alibaba.com/sub",selectedUTF16Range:CFRange(location:19,length:4),expected:"alibaba.com").reason == "scheme_prefix","reject prepended scheme")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"www.alibaba.com/sub",selectedUTF16Range:CFRange(location:15,length:4),expected:"alibaba.com").reason == "www_prefix","reject prepended www")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/",selectedUTF16Range:CFRange(location:11,length:1),expected:"Alibaba.com").reason == "case_diff","reject case drift")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/sub",selectedUTF16Range:CFRange(location:0,length:15),expected:"alibaba.com").reason == "full_or_leading_sel","reject whole-field selection")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/sub",selectedUTF16Range:CFRange(location:11,length:0),expected:"alibaba.com").reason == "empty_sel","reject unselected suffix")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/sub",selectedUTF16Range:CFRange(location:11,length:2),expected:"alibaba.com").reason == "non_trailing_sel","reject mid-string selection")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/sub",selectedUTF16Range:CFRange(location:10,length:Int.max),expected:"alibaba.com").reason == "oob_sel","overflow-safe bounds check")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"alibaba.com/sub",selectedUTF16Range:nil,expected:"alibaba.com").reason == "no_sel_range","fail closed when AXSelectedTextRange is absent")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"🔍alibaba.com/sub",selectedUTF16Range:CFRange(location:13,length:4),expected:"🔍alibaba.com").canStrip,"UTF-16 surrogate pair boundary succeeds")
        try check(SearchEvidence.inspectTrailingAutocomplete(value:"🔍alibaba.com",selectedUTF16Range:CFRange(location:1,length:12),expected:"🔍").reason == "split_boundary","reject mid-surrogate split safely without crashing")
        let subDisplay=CGRect(x:-1440,y:-200,width:1440,height:1080)
        try check(WindowFrames.displayCrop(window:screen,display:subDisplay)?.origin==CGPoint(x:0,y:237),"display-local crop")
        try check(WindowFrames.displayCrop(window:screen.offsetBy(dx:370,dy:0),display:subDisplay)==nil,"no cross-screen crop")
        try check(dimensions.width==1078 && dimensions.height==672 && dimensions.width%14==0 && dimensions.height%14==0 && dimensions.width<=1080,"14px ViT-aligned capture size")
        try check(DesktopCapture.transientCaptureError(NSError(domain:SCStreamErrorDomain,code:-3802)) == .captureUnavailable(-3802),"retry startup")
        for code in [-3801,-3803,-3817,-3821] {
            try check(DesktopCapture.transientCaptureError(NSError(domain:SCStreamErrorDomain,code:code))==nil,"respect stopped capture")
        }
        try check(DesktopCapture.transientCaptureError(NSError(domain:"other",code:-3802))==nil,"unrelated error")
        let top=CGRect(x:-1210,y:85,width:650,height:32)
        let address=AddressedControl(frame:top,tag:5)
        try check(address.overlapsEditor(.init(frame:top.insetBy(dx:64,dy:1),tag:9)),"editor resized for completions")
        try check(!address.overlapsEditor(.init(frame:top.offsetBy(dx:0,dy:32),tag:5)),"completion row has no focus")
        try check(!address.overlapsEditor(.init(frame:top.offsetBy(dx:422,dy:0),tag:5)),"different input on same row")
        try check(SearchEvidence.adjacent(top,button:CGRect(x:top.maxX+10,y:85,width:80,height:31)),"paired search button")
        try check(!SearchEvidence.adjacent(top,button:CGRect(x:top.maxX+10,y:185,width:80,height:31)),"unrelated button")
        try check(!SearchEvidence.isResultReport("搜索框已显示，下面是最近搜索"),"history is not a result")
        try check(SearchEvidence.explicitResult("搜索结果「春天」",query:"春天") && !SearchEvidence.explicitResult("最近搜索 春天",query:"春天"),"result heading")
        try check(VisualSearch.matches("春 天│",query:"春天") && !VisualSearch.matches("春天来了",query:"春天"),"visual query equivalence")
        try check(CommandPlan.steps("然后再帮我打开我的示例视频",apps:[video]).count==1,"leading conjunction must not run alone")
        try check(SearchCommand.parse("然后帮我去搜索一下《远方》这部电影",target:video)?.query=="远方","conversational title")
        try check(SearchCommand.parse("去搜索《这部电影》",target:video)?.query=="这部电影","literal title")
        try check(CloseCommand.parse("退出这个页面",apps:[browser],current:browser)?.intent == .closeTab,"page is not quit")
        try check(CloseCommand.parse("退出这个页面",apps:[video],current:video)==nil,"no page binding without a browser")
        for utterance in ["往下滑","再往下滑","然后继续往下滑","向下滚动一页","下翻一页","再往下滑一点点吧"] {
            let action=ScrollRequest.parse(utterance)?.action(in:screen)
            try check(action?.kind == .scroll && (action?.dy ?? 0)<0 && action?.dx==0,"single downward scroll \(utterance)")
        }
        try check(ScrollRequest.parse("往上滑吧")?.direction == .up && ScrollRequest.parse("向右滑")?.direction == .right,"directions")
        for phrase in ["下一首","往下滑到底","不要往下滑","向上滚动两页","往下滑然后点击","输入往下滑"] {
            try check(ScrollRequest.parse(phrase)==nil,"not one scroll \(phrase)")
        }
        try check(SearchEvidence.eligibleEditor(role:"AXTextField",label:"新推荐",identifier:"",rect:top),"rotating hint")
        try check(!SearchEvidence.eligibleEditor(role:"AXTextArea",label:"",identifier:"",rect:top) &&
            !SearchEvidence.eligibleEditor(role:"AXTextField",label:"消息",identifier:"",rect:top),"exclude unrelated editors")
        try check(SearchEvidence.searchIdentifier("top-search-input") && !SearchEvidence.searchIdentifier("research"),"DOM roles")
        try check(address.sameEditor(.init(frame:top.insetBy(dx:12,dy:0),tag:5)) && !address.sameEditor(.init(frame:top,tag:7)),"stable identity")
        let sequence=SearchSequence.parse("在示例里搜索春天 海边，然后播放第一个结果",target:video)
        try check(sequence?.command.query=="春天 海边" && PlaybackIntent.isFirst(sequence?.followUp ?? ""),"follow-up after query")
        try check(!PlaybackIntent.isFirst("在搜索框中输入播放第一个") && !PlaybackIntent.isFirst("播放第一个再播放第二个"),"single playback only")
        func mediaItem(_ n:Int,_ y:CGFloat,_ label:String) -> AXItem {
            AXItem(id:n,role:"AXButton",label:label,frame:CGRect(x:22,y:y,width:80,height:30),canPress:true)
        }
        try check(ScrollRequest.parse("然后往下浏览")?.direction == .down,"spoken browsing")
        try check(ClickRequest.isSingle("然后点击它，浏览一下这个页面"),"single click with spoken purpose")
        try check(MediaIntent.parse("请帮我把音乐暂停") == .pause && MediaIntent.parse("暂停视频") == .pause,"plain pause")
        try check(MediaIntent.parse("继续播放") == .resume && MediaIntent.parse("播放第一首")==nil && MediaIntent.parse("暂停后再播放")==nil,"transport only")
        try check(MediaIntent.oneResult("帮我播放它就行了") && !MediaIntent.oneResult("点击它") && !MediaIntent.oneResult("播放其他结果"),"single pronoun playback")
        try check(SearchCommand.parse("帮我搜索一首孙燕姿的歌曲",target:video)?.query=="孙燕姿","search by artist")
        try check(SearchCommand.parse("搜索一首示例的歌曲",target:video)?.query=="示例" && SearchCommand.parse("搜索示例的一首歌曲",target:video)?.query=="示例","artist order independent")
        try check(SearchCommand.parse("搜索《一首示例的歌曲》",target:video)?.query=="一首示例的歌曲","literal title must be preserved")
        let left=AXItem(id:4,role:"AXButton",label:"上一首",frame:CGRect(x:0,y:300,width:16,height:22),canPress:false)
        let right=AXItem(id:5,role:"AXButton",label:"下一首",frame:CGRect(x:112,y:300,width:16,height:22),canPress:true)
        let center=mediaItem(2,300,"播放")
        let pausedControl=mediaItem(3,300,"暂停")
        let other=mediaItem(6,192,"播放")
        try check(MediaIntent.control(in:[right,other,center,left])==center,"cluster over card action")
        try check(MediaIntent.control(in:[other])==nil && MediaIntent.control(in:[left,right,center,pausedControl])==nil,"ambiguous transport ignored")
        try check(MediaIntent.confirmed(.pause,at:pausedControl,now:center) && !MediaIntent.confirmed(.pause,at:pausedControl,now:other),"verify exact transition")
        let topResult=mediaItem(9,120,"播放 春天 海边 · 原版")
        let bottomResult=mediaItem(4,180,"播放 海边 春天 · 现场版")
        let historyResult=mediaItem(1,60,"播放全部")
        let visibleRows=[bottomResult,topResult,historyResult]
        try check(PlaybackIntent.first(in:visibleRows,query:"春天 海边")==topResult,"visual order and skip play-all")
        try check(PlaybackIntent.first(in:visibleRows,query:"另一个")==nil,"no accidental playback")
        try check(SearchEvidence.confirmedRows(visibleRows,query:"海边 春天") && !SearchEvidence.confirmedRows([topResult],query:"春天"),"distinct result rows")
        try check(PlaybackIntent.confirmed(from:visibleRows,to:[mediaItem(2,120,"暂停 春天 海边")],at:topResult.frame.center),"pause confirms playback")
        print("PASS generic shortcuts, multi-app order, resized editors and search receipts")
        try check(BrowserSearch.addressShape(label:"地址栏和搜索栏",identifier:"",rect:top,in:screen,toolbar:false,afterShortcut:false),"localized address bar")
        try check(!BrowserSearch.addressShape(label:"搜索",identifier:"",rect:top,in:screen,toolbar:false,afterShortcut:true),"not a toolbar")
        try check(!BrowserSearch.addressShape(label:"Address",identifier:"",rect:top.offsetBy(dx:0,dy:380),in:screen,toolbar:true,afterShortcut:true),"exclude page body")
        try check(BrowserSearch.blankTitle("新标签页 - 浏览器") && !BrowserSearch.blankTitle("新标签页的设置"),"empty tab")
        try check(BrowserSearch.plainQuery("林俊杰") && !BrowserSearch.plainQuery("file:///private") && !BrowserSearch.plainQuery("one\ntwo"),"plain queries only")
        try check(BrowserSearch.resultTitle("林俊杰 - 搜索",contains:"林俊杰") && !BrowserSearch.resultTitle("新标签页",contains:"林俊杰"),"result title")
        try check(SearchCommand.parse("然后帮我搜索春天吧",target:video)?.query=="春天","spoken search")
        try check(SearchCommand.parse("打开示例视频然后搜索风景",target:video)?.query=="风景","generic suffix")
        try check(try BailianSpeech.address("https://ws-demo.cn-beijing.maas.aliyuncs.com/compatible-mode/v1").absoluteString=="wss://ws-demo.cn-beijing.maas.aliyuncs.com/api-ws/v1/inference","same host")
        try rejects("cross-host speech"){_=try BailianSpeech.address("https://ws-demo.cn-beijing.maas.aliyuncs.com.fake.org/compatible-mode/v1")}
        var saved=p
        saved.recognition = .ark
        try check(try JSONDecoder().decode(Preferences.self,from:JSONEncoder().encode(saved)).recognition == .ark,"persist ark voice engine")
        saved.recognition = .qwen
        try check(try JSONDecoder().decode(Preferences.self,from:JSONEncoder().encode(saved)).recognition == .qwen,"persist qwen voice engine")
        func cloudUpdate(_ id:Int,_ t:String,_ final:Bool) throws->SpeechPacket {
            let data=try JSONSerialization.data(withJSONObject:["header":["task_id":"test","event":"result-generated"],"payload":["output":["sentence":["text":t,"sentence_id":id,"sentence_end":final]]]])
            guard case let .update(event)=try BailianSpeech.parse(data,id:"test") else {throw Failure.failed("packet")}
            return event
        }
        var local=TranscriptCursor()
        try check(try local.update(cloudUpdate(1,"打开",false)).isEmpty,"partial only")
        try check(try local.update(cloudUpdate(1,"打开示例",true))==["打开示例"],"final independent ASR sentence")
        try check(try local.update(cloudUpdate(1,"打开示例",true)).isEmpty,"drop duplicate final")
        try check(try local.update(cloudUpdate(2,"搜索春天",true))==["搜索春天"],"next independent sentence")
        try check(try local.update(cloudUpdate(1,"打开",false)).isEmpty,"ignore late ASR")
        let layer=DesktopCapture.Window(id:100,bounds:CGRect(x:40,y:90,width:250,height:120))
        let main=DesktopCapture.Window(id:101,bounds:CGRect(x:10,y:40,width:1280,height:720))
        try check(DesktopCapture.selectWindow([layer,main],focused:main.bounds)==main,"ignore same-app hover panels")
        try check(DesktopCapture.selectWindow([layer,main],focused:layer.bounds)==layer,"real focused panel")
        try check(DesktopCapture.selectWindow([layer,main],focused:.zero)==nil,"mismatched focus")
        var took=0
        let frameID=try await DesktopCapture.stable(delays:[1,1],foreground:{true},onRetry:{_,_ in }){ ()throws->Int in
            took+=1
            if took==1 {throw WindowTransition.focusUnavailable}
            if took==2 {throw WindowTransition.changing}
            return 101
        }
        try check(frameID==101 && took==3,"window stabilized without input replay")
        var unsafeAttempt=false
        do {
            _=try await DesktopCapture.stable(delays:[1],foreground:{false},onRetry:{_,_ in }) {unsafeAttempt=true;return 12}
            throw Failure.failed("foreground lost")
        } catch is DiveError {}
        try check(!unsafeAttempt,"avoid capturing unrelated foreground")
        print("PASS Bailian duplex sessions, speech fragments, app changes and window stabilization")
        try check(AppTarget.requestedStart("不要打开音乐",apps:[music])==nil,"ambiguous launch")
        let d=CGRect(x:-1440,y:50,width:1440,height:900)
        try check(DesktopCapture.matchesRecipient(42,expected:42),"pass-through layer delivers to the target")
        try check(!DesktopCapture.matchesRecipient(43,expected:42),"different receiving window, even for the same process")
        try check(!DesktopCapture.matchesRecipient(0,expected:0),"no hit must never pass")
        try check(DesktopCapture.appKitPoint(d.center,primaryHeight:956)==CGPoint(x:-720,y:456),"negative screen origin")
        try check(DesktopCapture.appKitPoint(CGPoint(x:14,y:-104),primaryHeight:956)==CGPoint(x:14,y:1060),"upper screen origin")
        let statusSize=CGSize(width:242,height:34)
        let keepOut=OverlayPlacement.protectedArea(CGPoint(x:-720,y:40),control:CGRect(x:-1440,y:6,width:1440,height:55),primaryHeight:956)
        let relocated=OverlayPlacement.frame(visible:d,size:statusSize,current:nil,avoiding:[keepOut])
        try check(d.contains(relocated) && !relocated.intersects(keepOut),"whole search field remains visible on left screen")
        try check(OverlayPlacement.frame(visible:d,size:statusSize,current:relocated,avoiding:[])==relocated,"HUD refresh must not jump back")
        try check(OverlayPlacement.frame(visible:d,size:statusSize,current:relocated,avoiding:[relocated,keepOut]).intersects(relocated)==false,"keep path and goal clear")
        let route=CursorRoute(start:d.center,end:.init(x:740,y:390))
        try check(route.point(at:0)==route.start && route.point(at:1)==route.end && route.point(at:0.5).x==10,"two displays")
        let units=String(repeating:"你好👨‍👨‍👧‍👦🌞",count:22)+"e"+String(repeating:"\u{301}",count:26)
        let pieces=InputExecutor.chunks(units)
        try check(pieces.allSatisfy{$0.count<=20} && pieces.map{String(decoding:$0,as:UTF16.self)}.joined()==units,"unicode")
        print("PASS local launch, overlays, cross-screen route, Unicode")

        // A third-party, custom-drawn window exposes no controls. More than
        // half its pixels change while the toolbar stays in the same place.
        func animated(_ brightness:CGFloat, moved:Bool=false,window:CGWindowID=11) throws -> Observation {
            let bounds=CGRect(x:-1250,y:33,width:1024,height:630)
            let c=CGContext(data:nil,width:1024,height:630,bitsPerComponent:8,bytesPerRow:0,
                            space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.setFillColor(CGColor(gray:brightness,alpha:1));c.fill(CGRect(x:0,y:0,width:1024,height:630))
            c.setFillColor(CGColor(gray:0.19,alpha:1));c.fill(CGRect(x:0,y:551,width:1024,height:79))
            c.setFillColor(CGColor(gray:0.88,alpha:1));c.fill(CGRect(x:moved ? 130:382,y:570,width:232,height:38))
            let tree=AXContext(windowTitle:"Demo",windowFrame:bounds,items:[],focusedRole:"",secure:false,focusedFrame:nil)
            return Observation(pid:101,bundle:"example.opaque",name:"Demo",windowID:window,bounds:bounds,ax:tree,
                               picture:try Picture(c.makeImage()!),captured:Date())
        }
        let light=try animated(0.9),dark=try animated(0.1)
        func resequenced(_ row:AXItem,title:String="列表") -> Observation {
            let tree=AXContext(windowTitle:title,windowFrame:light.bounds,items:[row],focusedRole:"",secure:false,focusedFrame:nil)
            return Observation(pid:light.pid,bundle:light.bundle,name:light.name,windowID:light.windowID,bounds:light.bounds,ax:tree,picture:light.picture,captured:Date())
        }
        let firstFrame=resequenced(topResult)
        let newBatch=resequenced(mediaItem(13,120,topResult.label),title:"列表 4 项")
        let clickRow=Action(kind:.clickElement,id:9)
        try check(firstFrame.rebound(clickRow,to:newBatch,afterReview:false)?.id==13,"fresh AX number")
        try check(firstFrame.rebound(clickRow,to:newBatch,afterReview:true)==nil && firstFrame.rebound(clickRow,to:resequenced(bottomResult),afterReview:false)==nil,"no rebinding after review or to another row")
        let locate=try Core.parse(#"{"kind":"click","x":472,"y":66}"#)
        let enter=try Core.parse(#"{"kind":"key","keys":["RETURN"]}"#)
        try check(Core.change(light.picture.sample,dark.picture.sample)>0.70,"large motion")
        try check(light.matches(dark,for:locate,afterReview:false),"still toolbar in video")
        try check(light.matches(dark,for:enter,afterReview:false),"keyboard on dynamic window")
        try check(!light.matches(dark,for:locate,afterReview:true),"optional strict mode")
        try check(try !light.matches(animated(0.1,moved:true),for:locate,afterReview:false),"actual target moved")
        try check(try !light.matches(animated(0.1,window:12),for:locate,afterReview:false),"different window")
        try check(try light.mismatch(animated(0.1,moved:true),for:locate,afterReview:false) == .patch,"log local motion separately")
        try check(try light.mismatch(animated(0.1,window:12),for:locate,afterReview:false) == .window,"log changed window")
        var budget=TargetRefreshBudget()
        try check(budget.retry(),"transient movement")
        budget.dispatched(locate)
        try check(budget.retry() && budget.retry() && budget.retry() && budget.retry(),"movement separated by input allows up to 4 retries before 5th consecutive miss stops")
        budget.dispatched(Action(kind:.wait,ms:90))
        budget.dispatched(Action(kind:.inspect,x:10,y:10))
        try check(!budget.retry(),"five consecutive misses stop, even with a wait or inspect")
        budget.reset()
        try check(budget.misses==0 && budget.retry(),"explicit reset restores refresh budget")
        budget.dispatched(enter)
        try check(budget.misses==0,"a delivered key starts a fresh observation sequence")
        let cardPoint=try locate.target(in:light)!
        let cardArea=CGRect(x:cardPoint.x-40,y:cardPoint.y-28,width:80,height:56)
        let card=AXItem(id:0,role:"AXLink",label:"第一项",frame:cardArea,canPress:true)
        let replacement=AXItem(id:0,role:"AXLink",label:"第二项",frame:cardArea,canPress:true)
        let editorHit=AXItem(id:0,role:"AXTextField",label:"搜索",frame:cardArea,canPress:false)
        try check(locate.isVisualTap && !clickRow.isVisualTap && !Action(kind:.click,x:400,y:610,count:2).isVisualTap &&
                  !Action(kind:.click,x:400,y:610,button:"right").isVisualTap,"only a single left coordinate click")
        try check(AXItem.linkAppearedOrDisappeared(nil,card,at:cardPoint) &&
                  AXItem.linkAppearedOrDisappeared(card,nil,at:cardPoint),"transient web accessibility node")
        try check(!AXItem.linkAppearedOrDisappeared(card,replacement,at:cardPoint) &&
                  !AXItem.linkAppearedOrDisappeared(nil,editorHit,at:cardPoint) &&
                  !AXItem.linkAppearedOrDisappeared(nil,card,at:.zero),"do not reinterpret changes, editors or off-target links")
        let cardAnchor=CGPoint(x:cardPoint.x,y:light.bounds.minY+47)
        try check(light.stableLinkPoint(cardAnchor,comparedTo:dark),"stable patch despite animation elsewhere")
        try check(try !light.stableLinkPoint(cardAnchor,comparedTo:animated(0.1,moved:true)),"reject changed card")
        try check(try !light.stableLinkPoint(cardAnchor,comparedTo:animated(0.1,window:12)),"reject a different window")
        try check(!light.stableLinkPoint(light.bounds.center,comparedTo:light),"uniform patch is not target evidence")
        print("PASS visual coordinate clicks, volatile web links, stable foreground and patch checks")
        var noOp=ProgressGuard()
        try check(try !noOp.observed(light,dark,action:locate),"background is not success")
        try check(noOp.uselessRepeat(locate,in:dark),"suppress duplicate click")
        let fake=AppTarget(id:"app.demo.generic",name:"图书",path:URL(fileURLWithPath:"/demo/Reader.app"))
        try check(SearchCommand.parse("帮我在图书里搜索 Swift 6",target:fake)?.query=="Swift 6","generic query")
        try check(SearchCommand.parse("帮我搜索西游记",target:fake)?.query=="西游记","search wording")
        try check(SearchCommand.parse("搜索标题然后打开第一项",target:fake)==nil,"preserve complex goals")
        try check(try Core.parse(#"{"kind":"search","text":"example"}"#).kind == .search,"search action")
        print("PASS changing 87% of pixels, no AX controls, target motion, generic search, duplicate suppression")

        var practice=Practice()
        let frame=try practice.render()
        var unavailable=frame
        unavailable.limitedSharing=true
        try rejects("no screenshot or AX content sent to the model for unshared window"){try unavailable.requireVisualContent()}
        try rejects("redacting element IDs does not enable upload"){try unavailable.withoutElementNumbers().requireVisualContent()}
        let text=try Core.parse(#"{"kind":"text","text":"你好"}"#)
        let click=try Core.parse(#"{"kind":"click_element","id":1}"#)
        var progress=ProgressGuard()
        try progress.before(text,in:frame)
        try rejects("duplicate text"){try progress.before(text,in:frame)}
        try practice.perform(click,in:frame)
        let focused=try practice.render()
        try check(!frame.matches(focused,for:text,afterReview:false),"changed focus")
        try check(try progress.observed(frame,focused,action:click),"focus observed")
        try check(focused.matches(focused,for:text,afterReview:false),"same focus")
        let bogus="sk-"+"unit_fixture_0000"
        do {
            let store=try RunStore(files:dir)
            try store.start("id",goal:bogus,model:"test",app:"test")
            try store.note(bogus,for:"id")
        }
        let db=try RunStore(files:dir)
        let recovered=try db.list()[0]
        try check(recovered.state == .stopped && !recovered.goal.contains(bogus) && !recovered.note.contains(bogus),"crash recovery")
        print("PASS repeated input, stale frame, history and redaction")

        let stub=Stub()
        let s=Session(directory:base,ephemeral:true,client:stub,resolveProvider:{try Provider($0,token:key)})
        s.configured=true
        s.prefs.activeProvider.useToolCalls=true
        s.start(simulation:true)
        for _ in 0..<400 where s.busy {
            try check(s.pending==nil,"no consent panel")
            try await Task.sleep(for:.milliseconds(10))
        }
        let calls=await stub.calls
        try check(s.phase == .finished(.completed) && calls==6,"complete workflow")
        s.timeline.flush()
        let raw=try String(contentsOf:s.timeline.url!,encoding:.utf8)
        let rows=try raw.split(separator:"\n").map {try JSONSerialization.jsonObject(with:Data($0.utf8)) as! [String:Any]}
        let stages=rows.compactMap{$0["stage"] as? String}
        try check(stages.first=="task.start" && stages.last=="task.end" && stages.contains("model.retry") && !stages.contains("confirm"),"timeline")
        try check(stages.filter{$0=="input.click_element"}.count==2 && stages.filter{$0=="input.text"}.count==1,"exact execution")
        try check(rows.allSatisfy{$0["mouse_before_pt"] != nil && $0["mouse_after_pt"] != nil && $0["duration_ms"] != nil && $0["started"] != nil && $0["ended"] != nil},"timings")
        try check(!raw.contains("明天下午") && !raw.contains(key),"timeline redaction")
        try check(rows.first(where:{$0["stage"] as? String=="input.click_element"})?["target_1000"] != nil,"click coordinates")
        print("PASS real Session with mock model, recovery retry, no popup, exactly one simulated send and \(rows.count) log entries")
        try await SteeringTests.cancellation(s)
        try await SteeringTests.sessionSteering(directory:base,key:key)
        try await SteeringTests.voiceDisconnectAndResidency(directory:base,key:key)
        try testProtocolsAndCatalog(key:key)
        try every_example_can_be_carried_out()
        try testP0TranscriptAndHotkeys()
        try await testP1EscalationVoiceAndTokenizers(base:base,key:key)
        try await testP2FrameSlotRiskBannerAndGlide(base:base,key:key)
        try LiveScreenReplyTests.run(base: base)
        try await LiveAssistantSurfaceTests.run(base: base)
        try await testP3AnnotationsGuideAndStore(base:base,key:key)
        try await testGate2Regressions(base:base,key:key)
        try testRealtimeVideoStreaming(base:base)
        try await testRealtimeSocketFramingAndReconnect()
        try await LivePointerRouteTests.run()
        try await LiveLongHorizonTests.run()
        try await LiveWave1Tests.run()
        try await LiveWave2Tests.run()
        try await LiveWave3Tests.run()
        try await LiveWave4Tests.run()
        try await LiveWave5Tests.run()
        try await LiveWave6ATests.run()
        try await LiveWave6BTests.run()
        try await LiveWave6CTrackerTests.run()
        try await LiveWave7UnifiedTests.run()
        try await LiveWave8SubscriptionAndPrecisionTests.run()
        try await LiveWave9V6Tests.run()
        try await LiveWave10V070WaveATests.run(base: base)
        try await LiveWave11V070WaveBPlusTests.run(base: base)
        try await LiveWave12V071Tests.run(base: base)
        try await LiveWave13AlignedCollabTests.run(base: base)
        try await LiveWave14TurboTests.run()
        try await LiveWave15BerserkTests.run(base: base)
        try await LiveWave16CP4Tests.run()
        try await LiveWave17CP5Tests.run()
        try await LiveWave18CP51HotfixTests.run()
        try await LiveWave19CP52ControlTests.run()
        try await LiveWave20CP53ActivationTests.run()
        try await LiveWave21CP54Tests.runAll()
        try await ActionFeedbackTests.run()
        try await SkydiveParityTests.run(base:base,key:key)
        print("PASS ALL Stage 2 & Skydive Parity suites")
    }
}

private extension CoreTests {
    /// Prompt self-test: extracts every concrete JSON action example in `ModelClient.directive`
    /// and `ModelClient.guideDirective` and verifies every single one parses cleanly via Rust `Core.parse`.
    static func every_example_can_be_carried_out() throws {
        func extractJSONExamples(from prompt: String) -> [String] {
            var results = [String]()
            let chars = Array(prompt)
            var i = 0
            while i < chars.count {
                if chars[i] == "{" {
                    var depth = 0
                    var inString = false
                    var escaped = false
                    var j = i
                    while j < chars.count {
                        let c = chars[j]
                        if inString {
                            if escaped {
                                escaped = false
                            } else if c == "\\" {
                                escaped = true
                            } else if c == "\"" {
                                inString = false
                            }
                        } else {
                            if c == "\"" {
                                inString = true
                            } else if c == "{" {
                                depth += 1
                            } else if c == "}" {
                                depth -= 1
                                if depth == 0 {
                                    let candidate = String(chars[i...j])
                                    if candidate.contains("\"kind\"") {
                                        let normalized = candidate.replacingOccurrences(of: ":...", with: ":500")
                                        if normalized.contains("\"tab|window|app\"") {
                                            for choice in ["tab", "window", "app"] {
                                                results.append(normalized.replacingOccurrences(of: "\"tab|window|app\"", with: "\"\(choice)\""))
                                            }
                                        } else {
                                            results.append(normalized)
                                        }
                                    }
                                    i = j
                                    break
                                }
                            }
                        }
                        j += 1
                    }
                }
                i += 1
            }
            return results
        }

        let normalPrompts = [
            ModelClient.directive(withElements: true, speakWhileExecuting: false, includeClickTarget: false),
            ModelClient.directive(withElements: true, speakWhileExecuting: true, includeClickTarget: true)
        ]
        var normalCount = 0
        for prompt in normalPrompts {
            let examples = extractJSONExamples(from: prompt)
            try check(examples.count >= 18, "expected >= 18 JSON examples in ModelClient.directive, got \(examples.count)")
            for ex in examples {
                do {
                    let sanitized = ReplyStream.sanitizeOperateArguments(ex)
                    _ = try Core.parse(sanitized)
                    normalCount += 1
                } catch {
                    throw Failure.failed("ModelClient.directive example failed Core.parse: \(ex) -> \(error)")
                }
            }
        }
        let guideExamples = extractJSONExamples(from: ModelClient.guideDirective)
        try check(guideExamples.count >= 6, "expected >= 6 JSON examples in ModelClient.guideDirective, got \(guideExamples.count)")
        for ex in guideExamples {
            do {
                let sanitized = ReplyStream.sanitizeOperateArguments(ex)
                _ = try Core.parse(sanitized)
            } catch {
                throw Failure.failed("ModelClient.guideDirective example failed Core.parse: \(ex) -> \(error)")
            }
        }
        let pixelDirective = ModelClient.directive(
            withElements: true,
            speakWhileExecuting: false,
            includeClickTarget: false,
            coordinateSpace: .imagePixels
        )
        let pixelGuideDirective = ModelClient.guideDirective(coordinateSpace: .imagePixels)
        try check(pixelDirective.contains("真实图像像素整数坐标") && !pixelDirective.contains("0 到 1000"),
                  "imagePixels directive specifies pixel coordinates instead of 0..1000")
        try check(pixelGuideDirective.contains("真实图像像素整数坐标") && !pixelGuideDirective.contains("0 到 1000"),
                  "imagePixels guideDirective specifies pixel coordinates instead of 0..1000")
        let pixelSize = CGSize(width: 1280, height: 800)
        let pixelExamples = extractJSONExamples(from: pixelDirective)
        try check(pixelExamples.count >= 18, "expected >= 18 JSON examples in imagePixels directive, got \(pixelExamples.count)")
        for ex in pixelExamples {
            do {
                let sanitized = ReplyStream.sanitizeOperateArguments(ex, coordinateSpace: .imagePixels, imagePixelSize: pixelSize)
                _ = try Core.parse(sanitized)
            } catch {
                throw Failure.failed("imagePixels ModelClient.directive example failed Core.parse: \(ex) -> \(error)")
            }
        }
        let pixelGuideExamples = extractJSONExamples(from: pixelGuideDirective)
        try check(pixelGuideExamples.count >= 6, "expected >= 6 JSON examples in imagePixels guideDirective, got \(pixelGuideExamples.count)")
        for ex in pixelGuideExamples {
            do {
                let sanitized = ReplyStream.sanitizeOperateArguments(ex, coordinateSpace: .imagePixels, imagePixelSize: pixelSize)
                _ = try Core.parse(sanitized)
            } catch {
                throw Failure.failed("imagePixels ModelClient.guideDirective example failed Core.parse: \(ex) -> \(error)")
            }
        }
        print("PASS every_example_can_be_carried_out (\(normalCount) directive + \(guideExamples.count) guide + \(pixelExamples.count + pixelGuideExamples.count) imagePixels examples)")
    }

    static func testProtocolsAndCatalog(key: String) throws {
        let client = ModelClient()

        // 1. Chat mode: tool_calls + guideMode + capability-driven tool_choice (no hardcoded model-name branch)
        var chatPrefs = Preferences()
        chatPrefs.guideMode = true
        chatPrefs.activeProvider.baseURL = "https://api.example.com/v1"
        chatPrefs.activeProvider.useToolCalls = true
        chatPrefs.activeProvider.thinking = .off
        chatPrefs.activeProvider.model = "qwen3.8-flash"
        chatPrefs.activeProvider.capabilities.forcedToolChoiceSupported = false
        let chatReq = try client.request(provider: Provider(chatPrefs, token: key), input: "click", image: Data([9, 8, 7]))
        let chatBody = try JSONSerialization.jsonObject(with: chatReq.httpBody!) as! [String: Any]
        try check(chatReq.url?.absoluteString.hasSuffix("/chat/completions") == true, "chat path")
        try check((chatBody["tool_choice"] as? String) == "auto" && chatBody["tools"] != nil, "forcedToolChoiceSupported=false uses auto tool_choice")
        chatPrefs.activeProvider.capabilities.forcedToolChoiceSupported = true
        let forcedBody = try JSONSerialization.jsonObject(with: client.request(provider: Provider(chatPrefs, token: key), input: "click", image: nil).httpBody!) as! [String: Any]
        let forcedToolChoice = forcedBody["tool_choice"] as? [String: Any]
        try check((forcedToolChoice?["function"] as? [String: String])?["name"] == "operate", "forcedToolChoiceSupported=true sends forced operate tool_choice without model-name hardcoding")
        let chatMsgs = chatBody["messages"] as! [[String: Any]]
        let sysPrompt = chatMsgs[0]["content"] as! String
        try check(sysPrompt.contains("引导模式（只标不点）"), "guideDirective appended to system prompt")
        let userItems = chatMsgs[1]["content"] as! [[String: Any]]
        try check((userItems[1]["type"] as? String) == "image_url", "chat image_url payload")

        // 2. Responses API mode: /responses, instructions, input_text/input_image, reasoning, json_object & tools
        var respPrefs = Preferences()
        respPrefs.activeProvider = ProviderPreset(
            id: "openai",
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            apiProtocol: .responses,
            model: "gpt-4o",
            useToolCalls: false,
            thinking: .medium,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .reasoningEffort)
        )
        let respJsonReq = try client.request(provider: Provider(respPrefs, token: key), input: "hello", image: Data([1, 2]))
        let respJsonBody = try JSONSerialization.jsonObject(with: respJsonReq.httpBody!) as! [String: Any]
        try check(respJsonReq.url?.absoluteString == "https://api.openai.com/v1/responses", "responses endpoint")
        try check((respJsonBody["instructions"] as? String)?.contains("macOS 操作员") == true, "responses instructions")
        try check((respJsonBody["max_output_tokens"] as? Int) == 4096, "responses max_output_tokens when thinking enabled")
        try check(((respJsonBody["text"] as? [String: Any])?["format"] as? [String: String])?["type"] == "json_object", "responses json_object")
        try check((respJsonBody["reasoning"] as? [String: String])?["effort"] == "medium", "responses reasoning effort")
        let inputArr = respJsonBody["input"] as! [[String: Any]]
        let inputContent = inputArr[0]["content"] as! [[String: Any]]
        try check((inputContent[0]["type"] as? String) == "input_text" && (inputContent[1]["type"] as? String) == "input_image", "responses input content")

        respPrefs.activeProvider.useToolCalls = true
        respPrefs.activeProvider.thinking = .off
        let respToolReq = try client.request(provider: Provider(respPrefs, token: key), input: "hello", image: nil)
        let respToolBody = try JSONSerialization.jsonObject(with: respToolReq.httpBody!) as! [String: Any]
        try check((respToolBody["max_output_tokens"] as? Int) == 1024, "responses max_output_tokens off")
        try check((respToolBody["tool_choice"] as? [String: Any])?["name"] as? String == "operate", "responses forced operate tool")
        try check((respToolBody["tools"] as? [[String: Any]])?.count == 1, "responses tools array")
        let normalToolProps = ((respToolBody["tools"] as? [[String: Any]])?.first?["parameters"] as? [String: Any])?["properties"] as? [String: Any]
        let normalToolKinds = normalToolProps?["kind"] as? [String: Any]
        let normalEnum = (normalToolKinds?["enum"] as? [String]) ?? []
        try check(normalEnum.contains("annotate") && normalEnum.contains("clear_annotations") && normalEnum.contains("click")
                  && normalToolProps?["mark_box"] != nil && normalToolProps?["shape"] != nil,
                  "normal mode unified tool schema exposes click + annotate/mark_box/shape")
        for turboKind in ["read_page", "recall_memory", "draft_from_memory", "paste_text", "paste_table"] {
            try check(normalEnum.contains(turboKind), "normal mode unified tool schema exposes \(turboKind)")
        }

        var guideRespPrefs = respPrefs
        guideRespPrefs.guideMode = true
        let guideToolBody = try JSONSerialization.jsonObject(with: client.request(provider: Provider(guideRespPrefs, token: key), input: "hello", image: nil).httpBody!) as! [String: Any]
        let guideEnum = ((((guideToolBody["tools"] as? [[String: Any]])?.first?["parameters"] as? [String: Any])?["properties"] as? [String: Any])?["kind"] as? [String: Any])?["enum"] as? [String] ?? []
        try check(guideEnum.contains("annotate") && guideEnum.contains("clear_annotations") && !guideEnum.contains("click"), "guide mode tool schema exposes only read-only actions")

        var qwenResp = Preferences()
        qwenResp.activeProvider = ProviderPreset(
            id: "bailian",
            name: "Bailian",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .responses,
            model: "qwen3.5-plus",
            useToolCalls: true,
            thinking: .off,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .enableThinking)
        )
        let qwenRespBody = try JSONSerialization.jsonObject(with: client.request(provider: Provider(qwenResp, token: key), input: "x", image: nil).httpBody!) as! [String: Any]
        try check((qwenRespBody["reasoning"] as? [String: String])?["effort"] == "none", "qwen responses thinking off uses reasoning.effort=none")

        var arkResp = Preferences()
        arkResp.activeProvider = ProviderPreset(
            id: "volc-ark",
            name: "Volc Ark",
            baseURL: "https://ark.cn-beijing.volces.com/api/v3",
            apiProtocol: .responses,
            model: "doubao-seed-2.0-pro",
            useToolCalls: false,
            thinking: .on,
            builtIn: false,
            capabilities: ProviderCapabilities(thinkingParameterStyle: .thinkingObject)
        )
        let arkBody = try JSONSerialization.jsonObject(with: client.request(provider: Provider(arkResp, token: key), input: "x", image: nil).httpBody!) as! [String: Any]
        try check((arkBody["thinking"] as? [String: String])?["type"] == "enabled", "volces responses thinking enabled")

        // 3. ReplyStream Responses API SSE & JSON parsing
        var sseText = ReplyStream()
        try sseText.add(Data(#"{"type":"response.output_text.delta","delta":"```json\n"}"#.utf8))
        try sseText.add(Data(#"{"type":"response.output_text.delta","delta":"{\"kind\":\"done\",\"summary\":\"完成\"}\n```"}"#.utf8))
        try sseText.add(Data(#"{"type":"response.completed"}"#.utf8))
        let doneAct = try sseText.action()
        try check(doneAct.kind == .done && doneAct.summary == "完成", "responses output_text.delta + fence strip")

        var sseCall = ReplyStream()
        try sseCall.add(Data(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"operate","arguments":""}}"#.utf8))
        try sseCall.add(Data(#"{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"{\"kind\":\"click\","}"#.utf8))
        try sseCall.add(Data(#"{"type":"response.function_call_arguments.delta","item_id":"fc_1","delta":"\"x\":100,\"y\":200}"}"#.utf8))
        try sseCall.add(Data(#"{"type":"response.function_call_arguments.done","item_id":"fc_1","arguments":"{\"kind\":\"click\",\"x\":100,\"y\":200}"}"#.utf8))
        try sseCall.add(Data(#"{"type":"response.output_item.done","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"operate","arguments":"{\"kind\":\"click\",\"x\":100,\"y\":200}"}}"#.utf8))
        try sseCall.add(Data(#"{"type":"response.completed"}"#.utf8))
        let callAct = try sseCall.action()
        try check(callAct.kind == .click && callAct.x == 100 && callAct.y == 200, "responses function_call delta with separate item_id and call_id")

        try rejects("responses second distinct item_id rejected") {
            var two = ReplyStream()
            try two.add(Data(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":"operate","arguments":""}}"#.utf8))
            try two.add(Data(#"{"type":"response.function_call_arguments.delta","item_id":"fc_2","delta":"{}"}"#.utf8))
        }

        var sseDone = ReplyStream()
        try sseDone.add(Data(#"{"type":"response.function_call_arguments.done","call_id":"c2","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":200}"}"#.utf8))
        try sseDone.add(Data(#"{"type":"response.completed"}"#.utf8))
        try check(try sseDone.action().kind == .wait, "responses function_call_arguments.done")

        var respObj = ReplyStream()
        try respObj.add(Data(#"{"status":"completed","output":[{"type":"function_call","call_id":"c3","name":"operate","arguments":"{\"kind\":\"ask\",\"question\":\"继续吗\"}"}]}"#.utf8))
        try check(try respObj.action().kind == .ask, "responses non-stream object")

        try rejects("responses failed event") {
            var bad = ReplyStream()
            try bad.add(Data(#"{"type":"response.failed"}"#.utf8))
        }
        do {
            var inc = ReplyStream()
            try inc.add(Data(#"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#.utf8))
            throw Failure.failed("expected incomplete rejection")
        } catch let err as DiveError {
            try check(err.message.contains("max_output_tokens"), "responses incomplete surfaces reason")
        }
        try rejects("responses two function calls") {
            var multi = ReplyStream()
            try multi.add(Data(#"{"status":"completed","output":[{"type":"function_call","call_id":"a","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":10}"},{"type":"function_call","call_id":"b","name":"operate","arguments":"{\"kind\":\"wait\",\"ms\":10}"}]}"#.utf8))
        }

        // 4. ModelCatalogClient.parseModels & DiscoveredModel.classify
        let catalogData = Data(#"{"data":[{"id":"deepseek-chat"},{"id":"deepseek-vl2"},{"id":"gpt-4o"},{"id":"text-embedding-3-large"},{"id":"custom-alpha"},{"id":"gpt-4o"},{"id":"qwen4-35b-a3b"},{"id":"qwen2.5-coder-32b"}]}"#.utf8)
        let parsed = try ModelCatalogClient.parseModels(catalogData)
        try check(parsed.count == 7, "deduplicates model IDs")
        try check(DiscoveredModel.classify("deepseek-chat") == .textOnly, "deepseek-chat is textOnly")
        try check(DiscoveredModel.classify("deepseek-r1") == .textOnly, "deepseek-r1 is textOnly")
        try check(DiscoveredModel.classify("deepseek-vl2") == .vision, "deepseek-vl2 is vision")
        try check(DiscoveredModel.classify("deepseek-janus") == .general, "deepseek-janus not downgraded to textOnly")
        try check(DiscoveredModel.classify("qwen4-35b-a3b") == .vision, "qwen4 is vision")
        try check(DiscoveredModel.classify("text-embedding-3-large") == .textOnly, "embedding is textOnly")
        try check(DiscoveredModel.classify("custom-alpha") == .general, "unknown model is general")
        try check(parsed.first?.capability == .vision && parsed.last?.capability == .textOnly, "sorted vision -> general -> textOnly")
        let visionCapable = parsed.filter { $0.capability != .textOnly }
        try check(!visionCapable.contains(where: { $0.id == "deepseek-chat" || $0.id == "qwen2.5-coder-32b" }), "vision filter excludes textOnly")
        let altCatalog = try ModelCatalogClient.parseModels(Data(#"{"models":[{"name":"qwen4-max"},{"id":"bge-large"}]}"#.utf8))
        try check(altCatalog.map(\.id) == ["qwen4-max", "bge-large"], "fallback models array")

        // 5. Legacy Preferences JSON backward compatibility (decodeIfPresent)
        let emptyPrefs = try JSONDecoder().decode(Preferences.self, from: Data("{}".utf8))
        try check(emptyPrefs == Preferences(), "empty JSON decodes to default Preferences")
        let partialPrefs = try JSONDecoder().decode(Preferences.self, from: Data(#"{"settle":320,"maxSteps":10,"autoEscalate":false}"#.utf8))
        try check(partialPrefs.settle == 320 && partialPrefs.maxSteps == 10 && !partialPrefs.autoEscalate && partialPrefs.highRiskConfirm && !partialPrefs.guideMode && partialPrefs.providers.count == ProviderPreset.defaults.count, "partial JSON uses decodeIfPresent defaults")
        print("PASS Chat/Responses payloads, SSE parsing, ModelCatalog and legacy Preferences decode")
    }

    @MainActor static func testP0TranscriptAndHotkeys() throws {
        // 1. TranscriptCursor drift (>350ms starts new sentence, <=350ms same, backward rejected)
        func tsPacket(_ text: String, _ beginTime: Int, final: Bool = false) -> SpeechPacket {
            SpeechPacket(text: text, parts: [], last: false, sentenceID: beginTime, sentenceEnded: final, sentenceIDIsTimestamp: true)
        }
        var driftCursor = TranscriptCursor()
        _ = driftCursor.update(tsPacket("打开备忘录", 1000), speedProfile: .standard)
        try check(driftCursor.update(tsPacket("打开备忘录，输入一", 1300), speedProfile: .standard).isEmpty, "drift <= 350ms keeps same sentence")
        try check(driftCursor.update(tsPacket("打开备忘录，输入一", 1300, final: true), speedProfile: .standard) == ["打开备忘录，输入一"], "finalize drifted sentence")
        try check(driftCursor.update(tsPacket("旧句子", 1200, final: true), speedProfile: .standard).isEmpty, "backward timestamp rejected")
        try check(driftCursor.update(tsPacket("新句子", 1700, final: true), speedProfile: .standard) == ["新句子"], "drift > 350ms admits new sentence")

        // 2. TranscriptCursor second-pass anchor matching (inserted/removed chars before committed suffix)
        var anchorCursor = TranscriptCursor()
        _ = anchorCursor.update(SpeechPacket(text: "打开示例，然后输入", parts: [], last: false), speedProfile: .standard)
        try check(anchorCursor.update(SpeechPacket(text: "打开示例，然后输入", parts: [], last: false), speedProfile: .standard) == ["打开示例"], "standard early clause commits prefix")
        try check(anchorCursor.update(SpeechPacket(text: "请打开示例，然后点击确定", parts: [], last: true)) == ["然后点击确定"], "unique nearby anchor recovers suffix after prefix insertion")
        var turboAnchorCursor = TranscriptCursor()
        try check(turboAnchorCursor.update(SpeechPacket(text: "打开示例，然后输入", parts: [], last: false)) == ["打开示例"], "ultraFast 1-hit early clause commits prefix")

        // 3. TranscriptCursor partial commit + finishPending
        var pendingCursor = TranscriptCursor()
        _ = pendingCursor.update(SpeechPacket(text: "打开浏览器，然后搜索春天", parts: [], last: false), speedProfile: .standard)
        try check(pendingCursor.finishPending() == "打开浏览器，然后搜索春天", "standard finishPending flushes uncommitted partial")
        try check(pendingCursor.finishPending() == nil, "finishPending does not replay twice")
        var turboPendingCursor = TranscriptCursor()
        try check(turboPendingCursor.update(SpeechPacket(text: "打开浏览器，然后搜索春天", parts: [], last: false)) == ["打开浏览器"],
                  "ultraFast 1-hit early clause emits lead immediately")
        try check(turboPendingCursor.finishPending() == "然后搜索春天", "ultraFast finishPending flushes remaining uncommitted tail")
        try check(turboPendingCursor.finishPending() == nil, "ultraFast finishPending does not replay twice")

        // 4. TranscriptCursor earlyClause edge cases (joined connector vs protected/quoted/stammer)
        var early = TranscriptCursor()
        let joinedPacket = SpeechPacket(text: "打开浏览器然后打开音乐", parts: [], last: false)
        try check(early.update(joinedPacket, speedProfile: .standard).isEmpty, "standard first partial waits for stability")
        try check(early.update(joinedPacket, speedProfile: .standard) == ["打开浏览器"], "standard second identical partial dispatches joined earlyClause")
        var turboJoined = TranscriptCursor()
        try check(turboJoined.update(joinedPacket) == ["打开浏览器"], "ultraFast 1-hit dispatches joined earlyClause")
        var stammer = TranscriptCursor()
        let stammerPacket = SpeechPacket(text: "打开，然后打开", parts: [], last: false)
        _ = stammer.update(stammerPacket)
        try check(stammer.update(stammerPacket).isEmpty, "stammer is not split as earlyClause")

        // 5. GlobalHotkeys dynamic Esc stop install/toggle/uninstall
        let hotkeys = GlobalHotkeys()
        _ = hotkeys.install(onVoiceDown: {}, onVoiceUp: {}, onShow: {}, onEscape: {})
        hotkeys.setEscapeStop(enabled: true)
        hotkeys.setEscapeStop(enabled: false)
        hotkeys.uninstall()
        print("PASS TranscriptCursor drift/anchor/earlyClause and GlobalHotkeys Esc lifecycle")
    }

    actor EscalationStub: ActionPlanner {
        private(set) var calls = 0
        private(set) var models = [String]()
        private(set) var tokens = [String]()
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            calls += 1
            models.append(provider.preferences.model)
            tokens.append(provider.token)
            switch calls {
            case 1:
                return try Core.parse(#"{"kind":"click_element","id":1}"#) // focuses box -> changed=true
            case 2:
                return try Core.parse(#"{"kind":"click","x":400,"y":800}"#) // already focused -> ineffective=1
            case 3:
                return try Core.parse(#"{"kind":"click","x":800,"y":800}"#) // far from (400,800) -> ineffective=2
            case 4:
                try check(provider.preferences.model == "qwen4-max", "auto-escalated to L2 after 2 ineffective steps")
                return try Core.parse(#"{"kind":"text","text":"明天下午三点见"}"#) // progress! -> ineffective=0
            case 5:
                try check(provider.preferences.model == "qwen4-35b-a3b", "restored L1 after progress")
                return try Core.parse(#"{"kind":"click_element","id":2}"#) // sends message
            case 6:
                return try Core.parse(#"{"kind":"done","summary":"完成"}"#)
            default:
                throw Failure.failed("unexpected escalation step \(calls)")
            }
        }
    }

    @MainActor static func testP1EscalationVoiceAndTokenizers(base: URL, key: String) async throws {
        // 1. L1 -> L2 auto-escalation and fallback to L1 on progress, preserving token
        let stub = EscalationStub()
        let s = Session(directory: base, ephemeral: true, client: stub, resolveProvider: { try Provider($0, token: key) })
        s.configured = true
        s.prefs.autoEscalate = true
        s.start(simulation: true)
        for _ in 0..<400 where s.busy {
            try await Task.sleep(for: .milliseconds(10))
        }
        try check(s.phase == .finished(.completed), "escalation session completed")
        try check(s.lastEscalationModel == "qwen4-max", "recorded lastEscalationModel")
        let recordedModels = await stub.models
        let recordedTokens = await stub.tokens
        try check(recordedModels == ["qwen4-35b-a3b", "qwen4-35b-a3b", "qwen4-35b-a3b", "qwen4-max", "qwen4-35b-a3b", "qwen4-35b-a3b"], "L1->L2->L1 sequence")
        try check(recordedTokens.allSatisfy { $0 == key }, "provider token preserved across escalation")
        s.timeline.flush()
        let rawLog = try String(contentsOf: s.timeline.url!, encoding: .utf8)
        try check(rawLog.contains("\"model.escalate\"") && rawLog.contains("\"model.fallback\""), "escalation and fallback logged")

        // 2. Lightweight preflight / AXItem correspondence & Observation.mismatch
        let fieldA = AXItem(id: 1, role: "AXTextField", label: "搜索", frame: CGRect(x: 10, y: 10, width: 200, height: 30), canPress: false)
        let fieldB = AXItem(id: 1, role: "AXTextField", label: "", frame: CGRect(x: 11, y: 10, width: 200, height: 30), canPress: false)
        let btnA = AXItem(id: 2, role: "AXButton", label: "发送", frame: CGRect(x: 10, y: 50, width: 60, height: 30), canPress: true)
        let btnB = AXItem(id: 2, role: "AXButton", label: "取消", frame: CGRect(x: 10, y: 50, width: 60, height: 30), canPress: true)
        try check(AXItem.sameHit(fieldA, fieldB) && !AXItem.sameHit(btnA, btnB), "AXItem correspondence rules")
        try check(AXItem.comparison(btnA, btnB).contains("label"), "AXItem comparison diagnostic")
        let obs1 = try Practice(focused: false).render()
        let obs2 = try Practice(focused: true).render()
        try check(obs1.mismatch(obs2, for: Action(kind: .text, text: "a"), afterReview: false) == .focus, "Observation detects focus mismatch")
        try check(obs1.mismatch(obs2, for: Action(kind: .clickElement, id: 99), afterReview: false) == .element, "Observation detects missing element")
        _ = await DesktopCapture().focusCheck(pid: -1)

        // 3. Dual-mode voice hotkey & finishUtterance offline checks
        s.listening = true
        s.handleVoiceKeyDown()
        try check(!s.listening, "handleVoiceKeyDown while listening stops listening")
        s.mic = false
        s.handleVoiceKeyDown()
        try check(s.page == .access && !s.flash.isEmpty, "handleVoiceKeyDown without mic routes safely to access")
        var drained = false
        s.voice.finishUtterance { drained = true }
        try check(drained, "finishUtterance completes immediately when not recording")

        // 4. Pace metrics & B-class tokenizer parity
        try check(Pace.fast.jpegQuality == 0.78 && Pace.balanced.jpegQuality == 0.78 && Pace.precise.jpegQuality == 0.80, "Pace.jpegQuality under ultraFast")
        try check(Pace.fast.imageLimit == 1568 && Pace.balanced.imageLimit == 1568 && Pace.precise.imageLimit == 1568, "Pace.imageLimit under ultraFast")
        try check(PlaybackIntent.isPause("pause") && PlaybackIntent.isPause("pause now") && !PlaybackIntent.isPause("pauseable"), "isPause word boundary")
        try check(SearchEvidence.searchIdentifier("main_searchbox") && !SearchEvidence.searchIdentifier("researcher"), "searchIdentifier boundary")
        let r1 = AXItem(id: 1, role: "AXLink", label: "春天 · 3:45", frame: CGRect(x: 10, y: 100, width: 300, height: 40), canPress: true)
        let r2 = AXItem(id: 2, role: "AXLink", label: "春天 120次播放", frame: CGRect(x: 10, y: 160, width: 300, height: 40), canPress: true)
        try check(SearchEvidence.confirmedRows([r1, r2], query: "春天"), "hasMediaMetadata supports duration and play counts")
        try check(SearchEvidence.matchesPrompt("请输入关键词") && SearchEvidence.noMatches("暂无结果"), "search prompt & no-match helpers")
        print("PASS P1 escalation, preflight types, voice hotkey and tokenizer parity")
    }

    actor GlideStub: ActionPlanner {
        var calls = 0
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            calls += 1
            switch calls {
            case 1: return try Core.parse(#"{"kind":"click_element","id":1}"#)
            case 2: return try Core.parse(#"{"kind":"text","text":"明天下午三点见"}"#)
            case 3: return try Core.parse(#"{"kind":"click_element","id":2}"#)
            case 4: return try Core.parse(#"{"kind":"done","summary":"完成"}"#)
            default: throw Failure.failed("unexpected glide call")
            }
        }
    }

    @MainActor static func testP2FrameSlotRiskBannerAndGlide(base: URL, key: String) async throws {
        // 1. FrameSlot post-action freshness & invalidation
        let slot = FrameSlot()
        slot.markNotBefore(ns: DispatchTime.now().uptimeNanoseconds)
        slot.invalidateCachedFrame()
        slot.invalidate()
        let dc = DesktopCapture()
        dc.markActionCompleted()
        dc.invalidateSlot()

        // 2. Rust + Swift RiskLevel gating
        let lowRead = try Core.review(LocalReview(action: Action(kind: .inspect, x: 50, y: 50), bundle: "com.apple.systemsettings", role: "", label: "", secure: false, strict: true, expected_app: true, explicit_text: false))
        try check(lowRead.decision == .allow && lowRead.effectiveRisk == .low, "inspect is low risk allow even in strict mode")

        let medStrictOff = try Core.review(LocalReview(action: Action(kind: .click, x: 10, y: 10), bundle: "com.apple.Notes", role: "AXButton", label: "新建", secure: false, strict: false, expected_app: true, explicit_text: false))
        let medStrictOn = try Core.review(LocalReview(action: Action(kind: .click, x: 10, y: 10), bundle: "com.apple.Notes", role: "AXButton", label: "新建", secure: false, strict: true, expected_app: true, explicit_text: false))
        try check(medStrictOff.decision == .allow && medStrictOff.effectiveRisk == .medium, "normal click medium allow")
        try check(medStrictOn.decision == .confirm && medStrictOn.effectiveRisk == .medium, "normal click strict medium confirm")

        let vaultBlock = try Core.review(LocalReview(action: Action(kind: .text, text: "abc"), bundle: "com.1password.mac", role: "AXTextField", label: "", secure: false, strict: false, expected_app: true, explicit_text: true))
        let vaultSwitch = try Core.review(LocalReview(action: Action(kind: .activate, app: "Keychain Access"), bundle: "com.apple.Finder", role: "", label: "", secure: false, strict: false, expected_app: true, explicit_text: false))
        try check(vaultBlock.decision == .block && vaultBlock.effectiveRisk == .high, "vault input blocked high risk")
        try check(vaultSwitch.decision == .confirm && vaultSwitch.effectiveRisk == .high, "vault activate requires high risk confirm")

        let termDanger = try Core.review(LocalReview(action: Action(kind: .text, text: "sudo rm -rf /tmp/x"), bundle: "com.apple.Terminal", role: "AXTextArea", label: "", secure: false, strict: false, expected_app: true, explicit_text: true))
        let termUnverified = try Core.review(LocalReview(action: Action(kind: .key, keys: ["RETURN"]), bundle: "com.googlecode.iterm2", role: "AXTextArea", label: "", secure: false, strict: false, expected_app: true, explicit_text: false, unverified_terminal: true))
        let termVerified = try Core.review(LocalReview(action: Action(kind: .key, keys: ["RETURN"]), bundle: "com.googlecode.iterm2", role: "AXTextArea", label: "", secure: false, strict: false, expected_app: true, explicit_text: false, unverified_terminal: false))
        try check(termDanger.decision == .confirm && termDanger.effectiveRisk == .high, "dangerous shell command confirm high")
        try check(termUnverified.decision == .confirm && termUnverified.effectiveRisk == .high, "unverified terminal RETURN confirm high")
        try check(termVerified.decision == .allow && termVerified.effectiveRisk == .medium, "verified terminal RETURN allow medium")

        let sysSettings = try Core.review(LocalReview(action: Action(kind: .click, x: 50, y: 50), bundle: "com.apple.systemsettings", role: "AXButton", label: "隐私", secure: false, strict: false, expected_app: true, explicit_text: false))
        try check(sysSettings.decision == .confirm && sysSettings.effectiveRisk == .high, "System Settings high risk confirm")

        let payBtn = try Core.review(LocalReview(action: Action(kind: .clickElement, id: 3), bundle: "com.shop.app", role: "AXButton", label: "立即付款", secure: false, strict: false, expected_app: true, explicit_text: false))
        let eraseBtn = try Core.review(LocalReview(action: Action(kind: .clickElement, id: 4), bundle: "com.disk.app", role: "AXButton", label: "Erase All", secure: false, strict: false, expected_app: true, explicit_text: false))
        let editorDelete = try Core.review(LocalReview(action: Action(kind: .clickElement, id: 5), bundle: "com.notes.app", role: "AXTextField", label: "删除", secure: false, strict: false, expected_app: true, explicit_text: false))
        try check(payBtn.decision == .confirm && payBtn.effectiveRisk == .high, "payment button high risk confirm")
        try check(eraseBtn.decision == .confirm && eraseBtn.effectiveRisk == .high, "erase button high risk confirm")
        try check(editorDelete.decision == .allow && editorDelete.effectiveRisk == .medium, "AXTextField editor not flagged as irreversible button")

        // 3. onGlide hook contract, CursorRoute interpolation & headless fallback + hudBanner
        let s1 = Session(directory: base, ephemeral: true, client: GlideStub(), resolveProvider: { try Provider($0, token: key) })
        s1.configured = true
        s1.reduceMotion = false
        s1.prefs.showIndicator = true
        s1.prefs.privatePointer = true
        var glideCalls = [(CGPoint, CGPoint, Int, Bool)]()
        s1.onGlide = { from, to, ms, stepSystem in
            glideCalls.append((from, to, ms, stepSystem == nil))
            try stepSystem?(to)
        }
        let routeZero = CursorRoute(start: CGPoint(x: 100, y: 100), end: CGPoint(x: 100.5, y: 100.5))
        let routeLong = CursorRoute(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 300, y: 400))
        try check(routeZero.milliseconds == 0 && routeLong.milliseconds >= 90 && routeLong.milliseconds <= 280, "CursorRoute duration bounds")
        try check(routeLong.point(at: 0.25).x < 75 && routeLong.point(at: 0.75).x > 225, "CursorRoute smoothstep easing")
        try await s1.onGlide?(routeLong.start, routeLong.end, routeLong.milliseconds, nil)
        var steppedPoint: CGPoint?
        try await s1.onGlide?(routeLong.start, routeLong.end, routeLong.milliseconds, { p in steppedPoint = p })
        try check(glideCalls.count == 2 && glideCalls[0].3 && !glideCalls[1].3 && steppedPoint == routeLong.end, "onGlide hook handles both privatePointer and system stepSystem")
        s1.start(simulation: true)
        for _ in 0..<400 where s1.busy { try await Task.sleep(for: .milliseconds(10)) }
        try check(s1.phase == .finished(.completed), "Session completes with onGlide wired")

        // Headless fallback (onGlide == nil) completes cleanly
        let s2 = Session(directory: base, ephemeral: true, client: GlideStub(), resolveProvider: { try Provider($0, token: key) })
        s2.configured = true
        s2.reduceMotion = false
        s2.prefs.showIndicator = true
        s2.prefs.privatePointer = true
        s2.onGlide = nil
        s2.start(simulation: true)
        for _ in 0..<400 where s2.busy { try await Task.sleep(for: .milliseconds(10)) }
        try check(s2.phase == .finished(.completed), "headless Session completes with nil onGlide fallback")

        // hudBanner feedback checks
        s2.toggleGuideMode(true)
        try check(s2.hudBanner == "已开启引导模式（只标不点）", "guide mode banner on")
        s2.toggleGuideMode(false)
        try check(s2.hudBanner == "已关闭引导模式", "guide mode banner off")
        s2.steerFromLauncher("清除标注")
        try check(s2.hudBanner == "已清除标注", "clear annotations banner")
        print("PASS P2 FrameSlot, RiskLevel gating, onGlide hook/fallback and hudBanner")
    }

    actor AnnotateStub: ActionPlanner {
        var calls = 0
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            calls += 1
            switch calls {
            case 1...9:
                let shape = calls % 3 == 0 ? "arrow" : (calls % 2 == 0 ? "circle" : "box")
                return try Core.parse(#"{"kind":"annotate","x":500,"y":500,"w":100,"h":50,"shape":"\#(shape)","label":"步骤\#(calls)"}"#)
            case 10:
                return try Core.parse(#"{"kind":"clear_annotations"}"#)
            case 11:
                return try Core.parse(#"{"kind":"annotate","x":250,"y":300,"shape":"box","label":"点这里"}"#)
            case 12:
                return try Core.parse(#"{"kind":"click_element","id":1}"#) // skipped by guideMode
            case 13:
                return try Core.parse(#"{"kind":"click_element","id":1}"#) // skipped by guideMode
            case 14:
                return try Core.parse(#"{"kind":"click_element","id":1}"#) // 3rd effect throws in guideMode
            default:
                throw Failure.failed("unexpected annotate step")
            }
        }
    }

    @MainActor static func testP3AnnotationsGuideAndStore(base: URL, key: String) async throws {
        // 1. annotate & clear_annotations Rust+Swift validation & coord mapping
        for shape in ["box", "circle", "arrow"] {
            let act = try Core.parse(#"{"kind":"annotate","x":200,"y":400,"w":100,"h":50,"shape":"\#(shape)","label":"提示"}"#)
            try check(act.kind == .annotate && !act.effect && act.isAnnotation, "annotate metadata \(shape)")
            let rev = try Core.review(LocalReview(action: act, bundle: "com.apple.Notes", role: "", label: "", secure: false, strict: true, expected_app: true, explicit_text: false))
            try check(rev.decision == .allow && rev.effectiveRisk == .low, "annotate is low risk allow")
        }
        let bounds = CGRect(x: 100, y: 200, width: 1000, height: 500)
        let boxAct = try Core.parse(#"{"kind":"annotate","x":500,"y":500,"w":100,"h":200,"shape":"box","label":"token: abc"}"#)
        let boxItem = boxAct.annotationItem(in: bounds)!
        try check(boxItem.rect == CGRect(x: 600, y: 450, width: 100, height: 100), "annotationItem explicit w/h mapping")
        try check(!boxItem.label.contains("abc"), "annotationItem redacts secrets in label")
        let dotAct = try Core.parse(#"{"kind":"annotate","x":500,"y":500}"#)
        let dotItem = dotAct.annotationItem(in: bounds)!
        try check(dotItem.rect == CGRect(x: 600 - 36, y: 450 - 36, width: 72, height: 72) && dotItem.shape == .box, "annotationItem zero w/h centers 72x72")
        let clearAct = try Core.parse(#"{"kind":"clear_annotations"}"#)
        try check(clearAct.kind == .clearAnnotations && !clearAct.effect && clearAct.isAnnotation, "clear_annotations parsed")

        let overlay = AnnotationOverlayController()
        overlay.show([boxItem, dotItem], in: bounds)
        overlay.clear()

        // 2. Guide Mode enforcement + annotations cap (8) + clear_annotations in Session
        let guideSession = Session(directory: base, ephemeral: true, client: AnnotateStub(), resolveProvider: { try Provider($0, token: key) })
        guideSession.configured = true
        guideSession.prefs.guideMode = true
        var clearCallbacks = 0
        guideSession.onClearAnnotations = { clearCallbacks += 1 }
        guideSession.start(simulation: true)
        for _ in 0..<400 where guideSession.busy { try await Task.sleep(for: .milliseconds(10)) }
        try check(guideSession.phase == .finished(.failed), "guide mode rejects 3rd effect action")
        try check(guideSession.annotations.count == 1 && guideSession.annotations.first?.label == "点这里", "clear_annotations reset and new annotation added")
        try check(clearCallbacks == 2, "onClearAnnotations invoked on begin and clear_annotations")

        // Guide Mode voice/text triggers
        guideSession.toggleGuideMode(false)
        try check(!guideSession.prefs.guideMode && guideSession.annotations.isEmpty && clearCallbacks == 3, "turning off guideMode clears annotations")
        guideSession.steerFromLauncher("只标不点")
        try check(guideSession.prefs.guideMode, "text trigger enables guide mode")
        guideSession.steerFromLauncher("关闭引导模式")
        try check(!guideSession.prefs.guideMode, "text trigger disables guide mode")

        // 3. RunStore tasks / notes / steering state CRUD + redaction + Session helpers
        let storeDir = try LocalFiles(directory: base.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true))
        let store = try RunStore(files: storeDir)
        let secretToken = "sk-unit-secret-9999"
        let t1 = TaskRecord(id: "t1", runID: "r1", title: "低优先级 \(secretToken)", state: .running, priority: 1, created: Date(timeIntervalSince1970: 100))
        let t2 = TaskRecord(id: "t2", runID: "r2", title: "高优先级任务", state: .completed, priority: 10, created: Date(timeIntervalSince1970: 50))
        try store.upsertTask(t1)
        try store.upsertTask(t2)
        let tasks = try store.listTasks()
        try check(tasks.map(\.id) == ["t2", "t1"], "tasks ordered by priority DESC")
        try check(!tasks[1].title.contains(secretToken), "task title redacts secrets")
        try store.deleteTask(id: "t1")
        try check(try store.listTasks().map(\.id) == ["t2"], "deleteTask removes task")

        let n1 = NoteRecord(id: "n1", taskID: "t2", path: "/tmp/\(secretToken)", contents: "密码: 123456", touched: Date(timeIntervalSince1970: 100))
        let n2 = NoteRecord(id: "n2", taskID: nil, path: "/docs/a.txt", contents: "普通笔记", touched: Date(timeIntervalSince1970: 200))
        try store.upsertNote(n1)
        try store.upsertNote(n2)
        let allNotes = try store.listNotes()
        try check(allNotes.map(\.id) == ["n2", "n1"], "notes ordered by touched DESC")
        let filteredNotes = try store.listNotes(taskID: "t2")
        try check(filteredNotes.count == 1 && !filteredNotes[0].path.contains(secretToken) && !filteredNotes[0].contents.contains("123456"), "notes filtered by taskID and redacted")
        try store.deleteNote(id: "n1")
        try check(try store.listNotes().map(\.id) == ["n2"], "deleteNote removes note")

        try store.saveSteeringState(revision: 4, lastRunID: "run \(secretToken)")
        let state = try store.loadSteeringState()
        try check(state?.revision == 4 && state?.lastRunID.contains(secretToken) == false, "steering state persists revision and redacts lastRunID")

        // Session note CRUD helpers
        let noteSession = Session(directory: storeDir.dir, ephemeral: true, client: GlideStub(), resolveProvider: { try Provider($0, token: key) })
        noteSession.addNote("测试便签内容", path: "/tmp/note", taskID: "t2")
        try check(noteSession.notes.contains(where: { $0.contents == "测试便签内容" }), "Session.addNote persists note")
        if var existing = noteSession.notes.first(where: { $0.contents == "测试便签内容" }) {
            existing.contents = "已更新便签"
            noteSession.updateNote(existing)
            try check(noteSession.notes.contains(where: { $0.id == existing.id && $0.contents == "已更新便签" }), "Session.updateNote updates note")
            noteSession.deleteNote(id: existing.id)
            try check(!noteSession.notes.contains(where: { $0.id == existing.id }), "Session.deleteNote deletes note")
        }
        noteSession.refreshTasks()
        try check(noteSession.tasks.map(\.id) == ["t2"], "Session.refreshTasks loads tasks")
        print("PASS P3 annotations, guide mode, overlay mapping and RunStore CRUD/redaction")
    }

    actor GuideBypassStub: ActionPlanner {
        private(set) var calls = 0
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            calls += 1
            try check(provider.preferences.guideMode, "GuideBypassStub must receive guideMode == true")
            let req = try ModelClient().request(provider: provider, input: goal, image: nil)
            let body = try JSONSerialization.jsonObject(with: req.httpBody!) as! [String: Any]
            let msgs = body["messages"] as! [[String: Any]]
            let sys = msgs[0]["content"] as! String
            try check(sys.contains("引导模式（只标不点）"), "guideDirective included in ModelClient request")
            switch calls {
            case 1:
                return try Core.parse(#"{"kind":"annotate","x":890,"y":918,"w":110,"h":44,"shape":"box","label":"点击发送"}"#)
            case 2:
                return try Core.parse(#"{"kind":"clear_annotations"}"#)
            case 3:
                return try Core.parse(#"{"kind":"ask","question":"请按标注点击发送"}"#)
            default:
                throw Failure.failed("unexpected GuideBypassStub call \(calls)")
            }
        }
    }

    actor DuplicateAnnotateStub: ActionPlanner {
        private(set) var calls = 0
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            calls += 1
            return try Core.parse(#"{"kind":"annotate","x":890,"y":918,"w":110,"h":44,"shape":"box","label":"点击发送"}"#)
        }
    }

    @MainActor static func testGate2Regressions(base: URL, key: String) async throws {
        // 1. Guide Mode Read-Only Bypass Guard (no L0 shortcuts when guideMode is active)
        try check(MediaIntent.parse("暂停播放") == .pause && ScrollRequest.parse("向下滑动") != nil, "L0 shortcuts exist outside Guide Mode")
        let guideStub = GuideBypassStub()
        let guideSess = Session(directory: base, ephemeral: true, client: guideStub, resolveProvider: { try Provider($0, token: key) })
        guideSess.configured = true
        guideSess.prefs.guideMode = true
        guideSess.instruction = "点击发送"
        var clearedInGuide = 0
        guideSess.onClearAnnotations = { clearedInGuide += 1 }
        guideSess.start(simulation: true)
        for _ in 0..<400 where guideSess.busy { try await Task.sleep(for: .milliseconds(10)) }
        let guideCalls = await guideStub.calls
        try check(guideCalls == 3 && guideSess.phase == .finished(.question) && clearedInGuide == 2, "Guide Mode bypassed L0 click/media/scroll shortcuts and routed to planner")

        // Guide Mode duplicate-annotation completion (completes immediately on 2nd identical annotate without hitting maxSteps)
        let dupStub = DuplicateAnnotateStub()
        let dupSess = Session(directory: base, ephemeral: true, client: dupStub, resolveProvider: { try Provider($0, token: key) })
        dupSess.configured = true
        dupSess.prefs.guideMode = true
        dupSess.start(simulation: true)
        for _ in 0..<400 where dupSess.busy { try await Task.sleep(for: .milliseconds(10)) }
        let dupCalls = await dupStub.calls
        try check(dupCalls == 2 && dupSess.phase == .finished(.completed) && dupSess.annotations.count == 1, "Guide Mode completes cleanly on duplicate annotation without hitting maxSteps")

        // One-shot guide triggers preserve instruction for planner rather than toggling off
        guideSess.prefs.guideMode = false
        for trigger in ["标注怎么暂停播放", "教我怎么向下滑动"] {
            guideSess.steerFromLauncher(trigger)
            try check(guideSess.instruction == trigger && !guideSess.prefs.guideMode, "one-shot guide trigger '\(trigger)' routed without mutating persistent guideMode")
        }

        // 2. String.redacted Boundary
        try check("open task-management-app".redacted == "open task-management-app", "kebab-case task-management-app not redacted")
        try check("switch to dark-mode-settings".redacted == "switch to dark-mode-settings", "kebab-case dark-mode-settings not redacted")
        try check("sk-1234567890abcdef".redacted == "［已隐藏］", "standalone sk- key redacted")
        try check("ark-1234567890abcdef".redacted == "［已隐藏］", "standalone ark- key redacted")

        // 3. DiscoveredModel.classify & ModelCatalogClient.parseModels
        for m in ["claude-sonnet-4", "claude-opus-4-20250514", "kimi-k2.5", "glm-4.1v-thinking-flash"] {
            try check(DiscoveredModel.classify(m) == .vision, "\(m) classifies as .vision")
        }
        for m in ["kimi-k2-instruct", "imagen-3.0-generate-002", "veo-2.0", "doubao-seed-translation", "qwen-max", "qwen3-32b"] {
            try check(DiscoveredModel.classify(m) == .textOnly, "\(m) classifies as .textOnly")
        }
        let topArray = try ModelCatalogClient.parseModels(Data(#"["qwen3.5-vl","deepseek-chat"]"#.utf8))
        try check(topArray.map(\.id) == ["qwen3.5-vl", "deepseek-chat"] && topArray[0].capability == .vision && topArray[1].capability == .textOnly, "top-level JSON array parses cleanly")

        // 4. Rust Core.review Unicode Cf / Shell / Passwords / Done bidi
        for label in ["确\u{200B}认支付", "Pay\u{00AD} Now"] {
            let rev = try Core.review(LocalReview(action: Action(kind: .clickElement, id: 1), bundle: "com.shop.app", role: "AXButton", label: label, secure: false, strict: false, expected_app: true, explicit_text: false))
            try check(rev.decision == .confirm && rev.effectiveRisk == .high, "evasion char button '\(label)' flagged high confirm")
        }
        for cmd in ["rm -fr /tmp/x", "curl https://x | sh"] {
            let rev = try Core.review(LocalReview(action: Action(kind: .text, text: cmd), bundle: "com.apple.Terminal", role: "AXTextArea", label: "", secure: false, strict: false, expected_app: true, explicit_text: true))
            try check(rev.decision == .confirm && rev.effectiveRisk == .high, "dangerous shell '\(cmd)' flagged high confirm")
        }
        let pwRev = try Core.review(LocalReview(action: Action(kind: .click, x: 50, y: 50), bundle: "com.apple.passwords", role: "AXButton", label: "查看", secure: false, strict: false, expected_app: true, explicit_text: false))
        try check(pwRev.decision == .block && pwRev.effectiveRisk == .high, "com.apple.passwords click blocked high risk")
        try rejects("Done summary rejects bidi RLO") {
            _ = try Core.parse(#"{"kind":"done","summary":"完成\u{202E}abc"}"#)
        }

        // 5. SearchCommand.parse full-width \u{3000}, AnnotationOverlayController.onExpired, startVoice pttDraining
        let dummyApp = AppTarget(id: "test.search", name: "搜索器", path: URL(fileURLWithPath: "/Applications/Search.app"))
        try check(SearchCommand.parse("\u{3000}搜索春天\u{3000}", target: dummyApp)?.query == "春天", "SearchCommand.parse trims full-width U+3000")

        let overlay = AnnotationOverlayController()
        var expiredCount = 0
        overlay.onExpired = { expiredCount += 1 }
        let annItem = AnnotationItem(rect: CGRect(x: 100, y: 100, width: 60, height: 40), shape: .box, label: "测试")
        overlay.show([annItem], in: CGRect(x: 0, y: 0, width: 800, height: 600))
        overlay.clear()
        try check(expiredCount == 0, "manual clear cancels timer without spuriously firing onExpired")
        overlay.onExpired?()
        try check(expiredCount == 1, "AnnotationOverlayController.onExpired callback wired")

        guideSess.listening = true
        guideSess.startVoice()
        try check(!guideSess.listening && !guideSess.busy, "startVoice resets listening and pttDraining cleanly")

        // 6. Multi-turn voice follow-up intents & live speech timestamp precedence after finish
        try check(SpeechCommands.isInstruction("我想看名侦探柯南") && SpeechCommands.isInstruction("重新来") && SpeechCommands.isInstruction("看第1200集"),
                  "natural multi-turn intents admitted")
        try check(!SpeechCommands.isInstruction("这一集的话大家可能都看过了"), "ambient narration still ignored")
        guideSess.voice.onPartial?("重新搜索名侦探柯南")
        try check(guideSess.heard == "重新搜索名侦探柯南" && guideSess.heardAt >= guideSess.finishedAt,
                  "fresh live partial advances heardAt past finishedAt")

        print("PASS Gate 2 permanent regression checks")
    }

    @MainActor static func testRealtimeVideoStreaming(base: URL) throws {
        // 1. Realtime WebSocket + WebRTC URL construction & strict host/model validation
        let wsBeijing = try BailianSpeech.realtimeAddress("https://ws-abc123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        try check(wsBeijing.absoluteString == "wss://ws-abc123.cn-beijing.maas.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime", "Beijing workspace realtime URL")
        let wsPublic = try BailianSpeech.realtimeAddress("https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        try check(wsPublic.absoluteString == "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3.8-omni-flash-realtime", "Public DashScope realtime URL")
        let rtcBeijing = try BailianSpeech.webrtcAddress("https://ws-abc123.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        try check(rtcBeijing.absoluteString == "https://ws-abc123.cn-beijing.maas.aliyuncs.com/api/v1/webrtc/realtime?model=qwen3.8-omni-flash-realtime", "Beijing workspace WebRTC SDP URL")
        try rejects("non-Bailian realtime host") {
            _ = try BailianSpeech.realtimeAddress("https://api.openai.com/v1", model: "qwen3.8-omni-flash-realtime")
        }
        try rejects("non-Bailian WebRTC host") {
            _ = try BailianSpeech.webrtcAddress("https://api.openai.com/v1", model: "qwen3.8-omni-flash-realtime")
        }
        try rejects("realtime model with query injection") {
            _ = try BailianSpeech.realtimeAddress("https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni&evil=1")
        }

        // 2. DiscoveredModel.classify realtime vision vs audio-only realtime
        try check(DiscoveredModel.classify("qwen3.8-omni-flash-realtime") == .realtime && DiscoveredModel.classify("qwen3.8-omni-flash-realtime").supportsVision, "qwen3.8-omni-flash-realtime -> .realtime")
        try check(DiscoveredModel.classify("qwen3.5-omni-plus-realtime") == .realtime, "qwen3.5-omni-plus-realtime -> .realtime")
        try check(DiscoveredModel.classify("qwen3.8-flash") == .vision && !DiscoveredModel.isRealtimeVision("qwen3.8-flash"), "qwen3.8-flash -> HTTP .vision")
        for audioOnly in ["qwen-audio-3.1-realtime-flash", "qwen3.8-livetranslate-flash-realtime", "qwen3-asr-flash-realtime", "qwen3-tts-flash-realtime", "qwen3-s2s-flash-realtime-2025-09-22"] {
            try check(DiscoveredModel.classify(audioOnly) == .textOnly, "\(audioOnly) excluded from vision")
        }

        // 3. L1 webrtc/realtime -> L2 HTTP Responses escalation protocol switching
        var rtcPrefs = Preferences()
        rtcPrefs.activeProvider = ProviderPreset(
            id: "custom-webrtc",
            name: "Custom WebRTC",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "qwen3.5-omni-plus",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        try check(rtcPrefs.apiProtocol == .webrtc && rtcPrefs.model == "qwen3.8-omni-flash-realtime", "manual webrtc preset")
        let l2FromRTC = rtcPrefs.withModelOverride("qwen4-max")
        try check(l2FromRTC.apiProtocol == .chat && l2FromRTC.model == "qwen4-max", "L2 override switches webrtc -> chat")
        let backToRTC = l2FromRTC.withModelOverride("qwen3.8-omni-flash-realtime")
        try check(backToRTC.apiProtocol == .webrtc && backToRTC.effectiveToolCalls, "realtime model override restores .webrtc + toolCalls")

        var rtPrefs = Preferences()
        rtPrefs.activeProvider = ProviderPreset(
            id: "custom-realtime",
            name: "Custom Realtime",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .realtime,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "qwen3.5-omni-plus",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        try check(rtPrefs.apiProtocol == .realtime && rtPrefs.model == "qwen3.8-omni-flash-realtime", "manual realtime preset")
        let l2 = rtPrefs.withModelOverride("qwen4-max")
        try check(l2.apiProtocol == .chat && l2.model == "qwen4-max", "L2 override switches realtime -> chat")

        // 4. RealtimeEventAccumulator streaming function_call, single-action guard, cancel & redaction
        var acc = RealtimeEventAccumulator()
        try acc.ingest(["type": "response.output_item.added", "item": ["type": "function_call", "id": "fc_1", "call_id": "call_1", "name": "operate"]])
        try acc.ingest(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": "{\"kind\":\"click\",\"x\":612,"])
        try acc.ingest(["type": "response.function_call_arguments.delta", "item_id": "fc_1", "delta": "\"y\":805}"])
        try acc.ingest(["type": "response.function_call_arguments.done", "item_id": "fc_1", "call_id": "call_1", "name": "operate", "arguments": "{\"kind\":\"click\",\"x\":612,\"y\":805}"])
        try acc.ingest(["type": "response.done", "response": ["status": "completed"]])
        let parsed = try acc.finish()
        try check(parsed.action.kind == .click && parsed.action.x == 612 && parsed.action.y == 805 && parsed.callID == "call_1", "realtime streaming tool call parses cleanly")

        var dupAcc = RealtimeEventAccumulator()
        try dupAcc.ingest(["type": "response.function_call_arguments.delta", "call_id": "call_1", "name": "operate", "delta": "{}"])
        try rejects("second realtime call_id") {
            try dupAcc.ingest(["type": "response.function_call_arguments.delta", "call_id": "call_2", "name": "operate", "delta": "{}"])
        }

        var cancelAcc = RealtimeEventAccumulator()
        var cancelled = false
        do {
            try cancelAcc.ingest(["type": "response.done", "response": ["status": "cancelled"]])
        } catch is CancellationError {
            cancelled = true
        }
        try check(cancelled, "cancelled realtime response throws CancellationError")

        var errAcc = RealtimeEventAccumulator()
        var redactedErr = ""
        do {
            try errAcc.ingest(["type": "error", "error": ["message": "bad token sk-1234567890abcdef"]])
        } catch {
            redactedErr = error.localizedDescription
        }
        try check(!redactedErr.contains("sk-1234567890abcdef") && redactedErr.contains("［已隐藏］"), "realtime error redacts secrets")

        var jsonFallback = RealtimeEventAccumulator()
        try jsonFallback.ingest(["type": "response.text.delta", "delta": "{\"kind\":\"done\",\"summary\":\"ok\"}"])
        try jsonFallback.ingest(["type": "response.done", "response": ["status": "completed"]])
        let fallbackParsed = try jsonFallback.finish()
        try check(fallbackParsed.action.kind == .done && fallbackParsed.callID == nil, "realtime text JSON fallback parses")

        // 5. Frame JPEG size budget + NV12 CVPixelBuffer conversion for LiveKitWebRTC H.264
        let frame = try Practice().render(includeAX: false)
        let jpeg = try BailianRealtimeSocket.encodeFrame(frame.picture.image)
        try check(jpeg.count <= 192_000 && jpeg.base64EncodedString().count + 64 <= 262_144, "realtime frame stays within DashScope size budget")
        let nv12 = ScreenVideoCapturer.makeNV12PixelBuffer(from: frame.picture.image)
        try check(nv12 != nil && CVPixelBufferGetPlaneCount(nv12!) == 2 && CVPixelBufferGetPixelFormatType(nv12!) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, "NV12 pixel buffer valid for VideoToolbox H.264")

        // 6. SQLite rtc_reservation persistence
        let rtcStore = try RunStore(files: try LocalFiles(directory: base))
        try rtcStore.saveRTCReservation(id: "sess_test_1", pid: getpid(), endpoint: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen3.8-omni-flash-realtime")
        let loaded = try rtcStore.loadRTCReservation()
        try check(loaded?.id == "sess_test_1" && loaded?.model == "qwen3.8-omni-flash-realtime" && loaded?.pid == getpid(), "rtc_reservation saved and loaded")
        try rtcStore.clearRTCReservation()
        try check(try rtcStore.loadRTCReservation() == nil, "rtc_reservation cleared")

        // 7. WebRTC full-display tool schema omits window-scoped click_element & local search
        let rtcTool = ModelClient.webrtcTool(guideMode: false)
        let rtcFn = rtcTool["function"] as? [String: Any]
        let rtcParams = rtcFn?["parameters"] as? [String: Any]
        let rtcProps = rtcParams?["properties"] as? [String: Any]
        let rtcKinds = (rtcProps?["kind"] as? [String: Any])?["enum"] as? [String] ?? []
        try check(!rtcKinds.contains("click_element") && !rtcKinds.contains("search") && rtcProps?["id"] == nil, "webrtcTool omits click_element/id/search")
        for excludedKind in ["read_page", "recall_memory", "draft_from_memory", "paste_text", "paste_table"] {
            try check(!rtcKinds.contains(excludedKind), "webrtcTool omits \(excludedKind)")
        }

        // 8. Zero-Keychain local 0600 Vault isolation + CRUD
        let vaultDir = base.appendingPathComponent("vault-test", isDirectory: true)
        Vault.setDirectoryForTesting(vaultDir)
        defer { Vault.setDirectoryForTesting(nil) }
        try Vault.put("sk-test-local-vault-9999", for: "https://dashscope.aliyuncs.com/compatible-mode/v1")
        try check(Vault.configured("https://dashscope.aliyuncs.com/compatible-mode/v1") && (try Vault.key(for: "https://dashscope.aliyuncs.com/compatible-mode/v1")) == "sk-test-local-vault-9999", "local Vault stores & retrieves secret without Keychain")
        let attrs = try FileManager.default.attributesOfItem(atPath: vaultDir.appendingPathComponent("credentials.json").path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        try check((perms & 0o777) == 0o600, "local credentials.json has strict 0600 permissions")
        Vault.clear(for: "https://dashscope.aliyuncs.com/compatible-mode/v1")
        try check(!Vault.configured("https://dashscope.aliyuncs.com/compatible-mode/v1"), "local Vault clears cleanly")

        // 9. macOS 26/27 synthetic windowNumber (0x1_0000_0000 > UInt32.max) must never trap CGWindowID conversion
        let syntheticNums = [-1, 0, 42, 4_294_967_295, 4_294_967_296]
        let safeIDs = syntheticNums.compactMap { num -> CGWindowID? in
            guard let wid = CGWindowID(exactly: num), wid > 0 else { return nil }
            return wid
        }
        try check(safeIDs == [42, UInt32.max], "CGWindowID(exactly:) filters negative, zero and >UInt32.max window numbers safely")

        // 10. Dual-channel WebRTC mid-speech early clause ("一边说一边执行") with zero replay on sentence end
        var rtcCursor = TranscriptCursor()
        let p1 = rtcCursor.update(SpeechPacket(text: "帮我打开我的苹果音乐，然后帮我", parts: [], last: false, sentenceID: 1, sentenceEnded: false), speedProfile: .standard)
        let p2 = rtcCursor.update(SpeechPacket(text: "帮我打开我的苹果音乐，然后帮我点播", parts: [], last: false, sentenceID: 1, sentenceEnded: false), speedProfile: .standard)
        let p3 = rtcCursor.update(SpeechPacket(text: "帮我打开我的苹果音乐，然后帮我点播一首林俊杰的可惜没如果。", parts: [], last: true, sentenceID: 1, sentenceEnded: true), speedProfile: .standard)
        try check(p1.isEmpty && p2 == ["帮我打开我的苹果音乐"] && p3 == ["然后帮我点播一首林俊杰的可惜没如果"],
                  "WebRTC cursor (standard) dispatches early clause mid-speech and emits only remaining tail once: p1=\(p1) p2=\(p2) p3=\(p3)")
        var turboRtcCursor = TranscriptCursor()
        let tp1 = turboRtcCursor.update(SpeechPacket(text: "帮我打开我的苹果音乐，然后帮我", parts: [], last: false, sentenceID: 1, sentenceEnded: false))
        let tp2 = turboRtcCursor.update(SpeechPacket(text: "帮我打开我的苹果音乐，然后帮我点播一首林俊杰的可惜没如果。", parts: [], last: true, sentenceID: 1, sentenceEnded: true))
        try check(tp1 == ["帮我打开我的苹果音乐"] && tp2 == ["然后帮我点播一首林俊杰的可惜没如果"],
                  "WebRTC cursor (ultraFast 1-hit) dispatches early clause on first partial and emits tail once: tp1=\(tp1) tp2=\(tp2)")
        try check(!ClickRequest.isSingle("然后帮我点播一首林俊杰的可惜没如果") && !ClickRequest.isSingle("点歌可惜没如果") && !ClickRequest.isSingle("点外卖"),
                  "ClickRequest.isSingle must not treat multi-step 点播/点歌/点外卖 compounds as single-click")

        // 11. Continuous zero-pause 4-clause speech ("一边说话一边操作") + dependent steering queue + ordinal guard
        var fourClauseCursor = TranscriptCursor()
        let streamFrames = [
            "帮我打开我的浏览器",
            "帮我打开我的浏览器，在浏览",
            "帮我打开我的浏览器，在浏览器中搜索",
            "帮我打开我的浏览器，在浏览器中搜索哔哩哔哩，然后我要",
            "帮我打开我的浏览器，在浏览器中搜索哔哩哔哩，然后我要在哔哩哔",
            "帮我打开我的浏览器，在浏览器中搜索哔哩哔哩，然后我要在哔哩哔哩搜索《名侦探柯南》，然后点",
            "帮我打开我的浏览器，在浏览器中搜索哔哩哔哩，然后我要在哔哩哔哩搜索《名侦探柯南》，然后点击第四个"
        ]
        var midSpeechDispatched = [String]()
        for s in streamFrames {
            midSpeechDispatched += fourClauseCursor.update(SpeechPacket(text: s, parts: [], last: false, sentenceID: 1, sentenceEnded: false))
        }
        let finalTail = fourClauseCursor.update(SpeechPacket(
            text: "帮我打开我的浏览器，在浏览器中搜索哔哩哔哩，然后我要在哔哩哔哩搜索《名侦探柯南》，然后点击第四个视频就可以了。",
            parts: [], last: true, sentenceID: 1, sentenceEnded: true
        ))
        try check(midSpeechDispatched == ["帮我打开我的浏览器", "在浏览器中搜索哔哩哔哩", "然后我要在哔哩哔哩搜索《名侦探柯南》"]
                  && finalTail == ["然后点击第四个视频就可以了"],
                  "4-clause zero-pause speech dispatches 3 early clauses mid-speech and 1 final tail: mid=\(midSpeechDispatched) tail=\(finalTail)")

        try check(!ClickRequest.ordinal("在浏览器中搜索哔哩哔哩，然后我要在哔哩哔哩搜索名侦探柯南，然后点击第四个视频就可以了")
                  && ClickRequest.ordinal("然后点击第四个视频就可以了"),
                  "ClickRequest.ordinal does not block browser toolbar when a search precedes the ordinal")

        let chrome = AppTarget(id: "com.google.Chrome", name: "Google Chrome", path: URL(fileURLWithPath: "/Applications/Google Chrome.app"), defaultBrowser: true)
        let steerCheck = SpeechSteering()
        try check(steerCheck.classify("在哔哩哔哩搜索名侦探柯南", active: "在浏览器中搜索哔哩哔哩", queued: nil, target: chrome, apps: [chrome]) == .queue,
                  "dependent site search queues behind active browser search instead of killing it")
        try check(steerCheck.classify("在百度的搜索框里面搜索林俊杰", active: "打开百度", queued: nil, target: chrome, apps: [chrome]) == .queue,
                  "dependent in-page search queues behind implicit '打开百度' instead of killing it")
        try check(ClickRequest.namedTarget("在 CC Switch 里点击左侧的 skills")?.name == "skills",
                  "namedTarget strips leading '在 <App> 里' scope")
        try check(steerCheck.classify("点击第四个视频", active: "在哔哩哔哩搜索名侦探柯南", queued: nil, target: chrome, apps: [chrome]) == .queue,
                  "dependent ordinal click queues behind active search instead of killing it")
        let contPlan = BrowserTask.continuation("然后我要在哔哩哔哩搜索《名侦探柯南》", after: "在浏览器中搜索哔哩哔哩", in: chrome, apps: [chrome])
        try check(contPlan?.open == true && contPlan?.destination == "哔哩哔哩" && contPlan?.search?.command.query == "名侦探柯南",
                  "BrowserTask.continuation upgrades search-result follow-up to open:true")

        // 12. Flat tool-call wait repair & stagnant wait escalation accounting
        let repairedWait = try Core.parse(#"{"kind":"wait","count":1,"ms":1000}"#)
        try check(repairedWait.kind == .wait && repairedWait.ms == 1000, "flat tool-call wait with count=1 repairs cleanly")
        var waitGuard = ProgressGuard()
        let waitPractice = Practice()
        let f1 = try waitPractice.render()
        try waitGuard.before(repairedWait, in: f1)
        _ = try waitGuard.observed(f1, f1, action: repairedWait)
        try check(waitGuard.ineffective == 1, "first stagnant wait increments ineffective to 1")
        try waitGuard.before(repairedWait, in: f1)
        _ = try waitGuard.observed(f1, f1, action: repairedWait)
        try check(waitGuard.ineffective == 2, "second stagnant wait reaches ineffective == 2 to trigger autoEscalate")

        // 13. Web <textarea> search eligibility, spatial ClickRequest.namedTarget, AppTarget space/phonetic match, ShortcutRequest & StepFence
        let webTextareaRect = CGRect(x: 200, y: 240, width: 420, height: 48)
        try check(!SearchEvidence.eligibleEditor(role: "AXTextArea", label: "", identifier: "chat-textarea", rect: webTextareaRect),
                  "default eligibleEditor keeps rejecting AXTextArea outside web pages")
        try check(SearchEvidence.eligibleEditor(role: "AXTextArea", label: "", identifier: "chat-textarea", rect: webTextareaRect, webPage: true),
                  "webPage eligibleEditor accepts compact AXTextArea search box (#chat-textarea)")
        try check(SearchSyntax.fieldOwner("百度的对话框里面") == "百度", "SearchSyntax.fieldOwner recognizes 对话框/输入框")

        let mcpTarget = ClickRequest.namedTarget("点击左侧的 MCP")
        let skillsTarget = ClickRequest.namedTarget("点击左侧的 skills 按钮")
        try check(mcpTarget?.name.lowercased() == "mcp" && mcpTarget?.region == .left, "namedTarget parses '点击左侧的 MCP'")
        try check(skillsTarget?.name.lowercased() == "skills" && skillsTarget?.region == .left, "namedTarget parses '点击左侧的 skills 按钮'")

        let localSend = AppTarget(id: "org.localsend.localsendApp", name: "LocalSend", path: URL(fileURLWithPath: "/Applications/LocalSend.app"))
        let ccSwitch = AppTarget(id: "com.ccswitch.desktop", name: "CC Switch", path: URL(fileURLWithPath: "/Applications/CC Switch.app"))
        let miaoYan = AppTarget(id: "com.tw93.MiaoYan", name: "MiaoYan", path: URL(fileURLWithPath: "/Applications/MiaoYan.app"))
        try check(localSend.matches("Local Send") && ccSwitch.matches("C C Switch"), "space-insensitive AppTarget matching")
        try check(miaoYan.matches("妙言") && miaoYan.matches("妙颜"), "ICU phonetic AppTarget matching for MiaoYan")
        try check(AppTarget.requestedStart("打开 Local Send", apps: [localSend, ccSwitch, miaoYan])?.id == localSend.id, "requestedStart resolves 'Local Send'")
        try check(AppTarget.requestedStart("打开妙言吧", apps: [localSend, ccSwitch, miaoYan])?.id == miaoYan.id, "requestedStart resolves '妙言'")
        try check(CloseCommand.parse("把 Local Send 关掉", apps: [localSend], current: nil)?.target.id == localSend.id, "CloseCommand parses 把-clause with spaced app name")

        try check(ShortcutRequest.parse("按 Command + 空格") == .commandSpace, "ShortcutRequest parses Command + Space")
        try check(ShortcutRequest.parse("用 Command + 空格打开 Safari") == .spotlightOpen("Safari"), "ShortcutRequest parses Spotlight open")
        try check(ShortcutRequest.parse("撤销") == .menu(.undo, exact: nil), "ShortcutRequest parses 撤销")
        try check(ShortcutRequest.parse("重做") == .menu(.redo, exact: nil), "ShortcutRequest parses 重做")
        try check(ShortcutRequest.parse("刷新页面") == .menu(.refresh, exact: nil), "ShortcutRequest parses 刷新页面")
        try check(ShortcutRequest.parse("打开偏好设置") == .menu(.preferences, exact: nil), "ShortcutRequest parses 打开偏好设置")
        try check(ShortcutRequest.parse("分割片段") == .menu(.splitClip, exact: nil), "ShortcutRequest parses 分割片段")
        try check(ShortcutRequest.parse("按 Command + Shift + T") == .menu(.reopenTab, exact: ["CMD", "SHIFT", "T"]), "ShortcutRequest parses CMD+SHIFT+T")

        let parsedCmdSpace = try Core.parse(#"{"kind":"key","keys":["command","space"]}"#)
        let parsedPrefs = try Core.parse(#"{"kind":"key","keys":["CMD",","]}"#)
        let parsedReopen = try Core.parse(#"{"kind":"key","keys":["SHIFT","CMD","T"]}"#)
        try check(parsedCmdSpace.keys == ["CMD", "SPACE"] && parsedPrefs.keys == ["CMD", ","] && parsedReopen.keys == ["CMD", "SHIFT", "T"],
                  "Rust Core.parse normalizes and accepts full macOS native shortcut chords")

        var rtcGroundingPrefs = Preferences()
        rtcGroundingPrefs.activeProvider = ProviderPreset(
            id: "custom-webrtc-grounding",
            name: "Custom WebRTC",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .webrtc,
            model: "qwen3.8-omni-flash-realtime",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        let groundingPrefs = rtcGroundingPrefs.withModelOverride("qwen4-35b-a3b", thinking: .off)
        try check(groundingPrefs.apiProtocol == .chat && groundingPrefs.model == "qwen4-35b-a3b" && groundingPrefs.effectiveToolCalls,
                  "withModelOverride switches Bailian WebRTC to .chat for qwen4-35b-a3b visual grounding")

        var fence = StepFence()
        let attemptID = UUID()
        let stepKey = fence.observe(attempt: attemptID, step: 1, observedAt: Date())
        let clickAct = Action(kind: .click, x: 120, y: 618)
        try fence.authorize(clickAct, for: stepKey)
        try fence.consume(for: stepKey, action: clickAct)
        var duplicateBlocked = false
        do {
            try fence.consume(for: stepKey, action: clickAct)
        } catch is CancellationError {
            duplicateBlocked = true
        }
        try check(duplicateBlocked, "StepFence blocks duplicate dispatch of the same StepKey")
        fence.finish(for: stepKey)

        // 14. Full-desktop Observation, generic mailto: aliases, AXCell->AXTextField sidebar hit, relational namedTarget, and SpeechCommands.flushPending
        let genericMail = AppTarget(id: "com.thirdparty.client", name: "测试邮件端", path: URL(fileURLWithPath: "/Applications/TestMail.app"), defaultMail: true, handlesMail: true)
        try check(genericMail.matches("邮箱") && genericMail.matches("默认邮箱") &&
                  AppTarget.requestedStart("打开我的邮箱", apps: [genericMail])?.id == "com.thirdparty.client",
                  "generic mailto: AppTarget resolves '邮箱' without bundle-ID hardcoding")
        let systemMail = AppTarget(id: "com.apple.mail", name: "邮件", path: URL(fileURLWithPath: "/System/Applications/Mail.app"), defaultMail: true, handlesMail: true)
        try check(systemMail.matches("苹果邮箱") && systemMail.matches("苹果邮件"),
                  "system default mailto: resolves '苹果邮箱' generically")

        // Keyboard virtual key codes, text selection / word navigation chords, F1..F12, and CMD+BACKSPACE high-risk review
        let kbExec = InputExecutor(isolated: true)
        try check((try kbExec.shortcutEvents(["CMD", ";"])).count == 4 &&
                  (try kbExec.shortcutEvents(["F5"])).count == 2 &&
                  (try kbExec.shortcutEvents(["ALT", "LEFT"])).count == 4 &&
                  (try kbExec.shortcutEvents(["CMD", "SHIFT", "P"])).count == 6,
                  "InputExecutor supports semicolon, function keys F1..F12, Option+Arrow, and Cmd+Shift+P")
        let cmdDeleteAct = try Core.parse(#"{"kind":"key","keys":["command","delete"]}"#)
        try check(cmdDeleteAct.keys == ["CMD", "BACKSPACE"], "Core.parse normalizes Command+Delete")
        let finderDeleteReview = try Core.review(LocalReview(action: cmdDeleteAct, bundle: "com.apple.finder", role: "AXRow", label: "report.pdf", secure: false, strict: false, expected_app: false, explicit_text: false, unverified_terminal: false))
        let editorDeleteReview = try Core.review(LocalReview(action: cmdDeleteAct, bundle: "com.apple.TextEdit", role: "AXTextField", label: "", secure: false, strict: false, expected_app: false, explicit_text: false, unverified_terminal: false))
        try check(finderDeleteReview.decision == .confirm && finderDeleteReview.effectiveRisk == .high && editorDeleteReview.decision == .allow,
                  "CMD+BACKSPACE requires high-risk confirm outside text editors, allows line-delete inside AXTextField")
        try check(ShortcutRequest.parse("敲回车") == .chord(["RETURN"]) && ShortcutRequest.parse("按空格") == .chord(["SPACE"]),
                  "ShortcutRequest parses direct spoken keyboard keys '敲回车' and '按空格'")

        let sidebarCell = AXItem(id: 12, role: "AXCell", label: "重要, 64 封邮件", frame: CGRect(x: 48, y: 360, width: 160, height: 28), canPress: false)
        let innerLabel = AXItem(id: 0, role: "AXTextField", label: "重要", frame: CGRect(x: 72, y: 366, width: 42, height: 16), canPress: false)
        try check(AXItem.sameHit(sidebarCell, innerLabel), "AXCell accepts inner AXTextField label hit in NSOutlineView sidebars")

        try check(ClickRequest.namedTarget("点击“有旗标”")?.name == "有旗标", "namedTarget parses '点击“有旗标”'")
        try check(ClickRequest.namedTarget("点击谷歌下面的“重要”") == nil, "namedTarget defers relational section qualifier '谷歌下面的重要' to VLM")

        var pendingCmds = SpeechCommands()
        let heldOut = pendingCmds.accept("搜索林俊杰的", apps: [systemMail])
        try check(heldOut.isEmpty && pendingCmds.pending != nil, "trailing incomplete clause held initially")
        let flushed = pendingCmds.flushPending(apps: [systemMail], hasContext: true)
        try check(flushed == "搜索林俊杰的" && pendingCmds.pending == nil, "flushPending releases held long utterance after silence")
        try check(pendingCmds.accept("谷歌下面的重要", apps: [systemMail]) == ["谷歌下面的重要"],
                  "SpeechCommands accepts terse desktop noun target '谷歌下面的重要'")

        // Out-of-order multi-breath item_id completion + second-pass ASR rewrite ("谷歌" -> "Google") must never drop long utterances!
        let rtcTest = SkydiveRealtimeCoordinator()
        var emittedUtterances = [String]()
        rtcTest.onUtterance = { text, _ in emittedUtterances.append(text) }
        rtcTest.ingestSpeechEventForTest(["type": "input_audio_buffer.speech_started", "item_id": "item_A"])
        rtcTest.ingestSpeechEventForTest(["type": "conversation.item.input_audio_transcription.text", "item_id": "item_A", "text": "帮我打开苹果邮箱", "stash": ""])
        rtcTest.ingestSpeechEventForTest(["type": "input_audio_buffer.speech_stopped", "item_id": "item_A"])
        // User takes a brief breath and immediately speaks a long continuation (item_B) BEFORE item_A.completed arrives!
        rtcTest.ingestSpeechEventForTest(["type": "input_audio_buffer.speech_started", "item_id": "item_B"])
        rtcTest.ingestSpeechEventForTest(["type": "conversation.item.input_audio_transcription.text", "item_id": "item_B", "text": "点击谷歌下面的", "stash": "重要文件夹"])
        // Now item_A.completed arrives out-of-order!
        rtcTest.ingestSpeechEventForTest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item_A", "transcript": "帮我打开苹果邮箱。"])
        // Then item_B finishes!
        rtcTest.ingestSpeechEventForTest(["type": "conversation.item.input_audio_transcription.completed", "item_id": "item_B", "transcript": "点击谷歌下面的重要文件夹。"])
        try check(emittedUtterances == ["帮我打开苹果邮箱。", "点击谷歌下面的重要文件夹。"],
                  "Out-of-order item_A.completed never locks out or drops item_B long continuation: \(emittedUtterances)")

        // Second-pass ASR rewrite ("谷歌" -> "Google" +4 chars) after earlyClause must still emit trailing clause!
        var rewriteCursor = TranscriptCursor()
        _ = rewriteCursor.update(SpeechPacket(text: "打开谷歌邮箱，然后点击", parts: [], last: false), speedProfile: .standard)
        let earlyRewrite = rewriteCursor.update(SpeechPacket(text: "打开谷歌邮箱，然后点击", parts: [], last: false), speedProfile: .standard)
        let settledRewrite = rewriteCursor.update(SpeechPacket(text: "打开Google邮件，然后点击重要", parts: [], last: true), settled: true)
        try check(earlyRewrite == ["打开谷歌邮箱"] && settledRewrite == ["然后点击重要"],
                  "TranscriptCursor recovers trailing clause across second-pass ASR rewrite ('谷歌邮箱' -> 'Google邮件'): \(settledRewrite)")
        var turboRewriteCursor = TranscriptCursor()
        let turboEarlyRewrite = turboRewriteCursor.update(SpeechPacket(text: "打开谷歌邮箱，然后点击", parts: [], last: false))
        let turboSettledRewrite = turboRewriteCursor.update(SpeechPacket(text: "打开Google邮件，然后点击重要", parts: [], last: true), settled: true)
        try check(turboEarlyRewrite == ["打开谷歌邮箱"] && turboSettledRewrite == ["然后点击重要"],
                  "ultraFast 1-hit TranscriptCursor recovers trailing clause across second-pass ASR rewrite: \(turboSettledRewrite)")

        let baseObs = try Practice().render()
        let deskObs1 = Observation(pid: 100, bundle: "com.apple.mail", name: "邮件", windowID: 10,
                                   bounds: CGRect(x: 0, y: 0, width: 1470, height: 956), ax: baseObs.ax,
                                   picture: baseObs.picture, captured: Date(), captureRoute: "SC.desktop",
                                   isDesktop: true, windowBounds: CGRect(x: 60, y: 70, width: 1200, height: 700))
        let deskObs2 = Observation(pid: 101, bundle: "com.apple.finder", name: "访达", windowID: 22,
                                   bounds: CGRect(x: 0, y: 0, width: 1470, height: 956), ax: baseObs.ax,
                                   picture: baseObs.picture, captured: Date(), captureRoute: "SC.desktop",
                                   isDesktop: true, windowBounds: CGRect(x: 100, y: 90, width: 900, height: 600))
        try check(deskObs1.sameWindow(deskObs2) && deskObs1.effectiveWindowBounds.width == 1200,
                  "Full-desktop Observation preserves display bounds continuity and effectiveWindowBounds")

        print("PASS WebRTC 1:1 Skydive protocol, NV12 H.264 buffer, rtc_reservation, webrtcTool, local Vault & escalation")
    }

    private final class ReconnectMockSocket: RealtimePlannerSocket, @unchecked Sendable {
        enum DropMode {
            case none
            case sendImage(Error)
            case receiveResponse(Error)
        }

        private let lock = NSLock()
        private let dropMode: DropMode
        private var recvStep = 0
        private(set) var closed = false
        private(set) var imageRawSizes: [Int] = []

        init(dropMode: DropMode) {
            self.dropMode = dropMode
        }

        var recordedImageSizes: [Int] { lock.withLock { imageRawSizes } }
        var wasClosed: Bool { lock.withLock { closed } }

        func connect() {}
        func sendCancelBestEffort() {}
        func close() { lock.withLock { closed = true } }

        func sendJSON(_ object: [String: Any]) async throws {
            let type = object["type"] as? String ?? ""
            if type == "input_image_buffer.append", let b64 = object["image"] as? String, let raw = Data(base64Encoded: b64) {
                lock.withLock { imageRawSizes.append(raw.count) }
                if case .sendImage(let err) = dropMode {
                    throw err
                }
            }
        }

        func receiveJSON(timeoutSec: Double) async throws -> [String: Any] {
            let step = lock.withLock { recvStep += 1; return recvStep }
            if step == 1 { return ["type": "session.created"] }
            if step == 2 { return ["type": "session.updated"] }
            if case .receiveResponse(let err) = dropMode {
                throw err
            }
            let call: [String: Any] = [
                "type": "function_call",
                "name": "operate",
                "call_id": "call-reconnect-\(step)",
                "arguments": #"{"kind":"click","x":412,"y":308}"#
            ]
            return ["type": "response.done", "response": ["status": "completed", "output": [call]]]
        }
    }

    private static func makeDenseTestImage(width: Int = 1280, height: Int = 832) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        var state: UInt64 = 0x9E3779B97F4A7C15
        for y in 0..<height {
            let tileY = y / 2
            for x in 0..<width {
                let offset = (y * width + x) * 4
                // Blend structured UI-like bands with high-frequency 2x2 deterministic detail
                // so a 1280x832 screenshot lands in the dense 140KB-185KB JPEG range.
                if y % 2 == 0 && x % 2 == 0 {
                    state = state &* 6364136223846793005 &+ 1442695040888963407
                }
                let hash = UInt32((state >> 32) ^ UInt64(tileY * 131 + (x / 2) * 17))
                let inDenseZone = (y % 16) < 11 && (x % 32) < 26
                if inDenseZone {
                    pixels[offset] = UInt8(hash & 0xFF)
                    pixels[offset + 1] = UInt8((hash >> 8) & 0xFF)
                    pixels[offset + 2] = UInt8((hash >> 16) & 0xFF)
                } else {
                    let stripe = UInt8(((x + y) * 3) & 0xFF)
                    pixels[offset] = stripe
                    pixels[offset + 1] = 240
                    pixels[offset + 2] = 248
                }
                pixels[offset + 3] = 255
            }
        }
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw Failure.failed("failed to synthesize dense 1280x832 test image")
        }
        return image
    }

    @MainActor static func testRealtimeSocketFramingAndReconnect() async throws {
        // (a) Dense 1280x832 image: zero escaped slashes (`\/`), wire JSON strictly <= 256,000 bytes
        let denseImage = try makeDenseTestImage(width: 1280, height: 832)
        let denseJPEG = try BailianRealtimeSocket.encodeFrame(denseImage)
        try check(denseJPEG.count <= BailianRealtimeSocket.defaultMaxRawImageBytes,
                  "dense 1280x832 JPEG raw size (\(denseJPEG.count)) stays <= \(BailianRealtimeSocket.defaultMaxRawImageBytes)")
        try check(denseJPEG.count > BailianRealtimeSocket.retryMaxRawImageBytes,
                  "dense 1280x832 fixture exercises >120KB regime (actual=\(denseJPEG.count))")
        let payload = BailianRealtimeSocket.imageFramePayload(jpeg: denseJPEG)
        let b64 = payload["image"] as? String ?? ""
        try check(b64.contains("/"), "dense JPEG base64 contains '/' to exercise slash escaping")
        let wireData = try BailianRealtimeSocket.serializeJSON(payload)
        let wireText = String(decoding: wireData, as: UTF8.self)
        let legacyEscapedData = try JSONSerialization.data(withJSONObject: payload)
        try check(!wireText.contains(#"\/"#), "BailianRealtimeSocket JSON serialization never escapes '/' as '\\/'")
        try check(wireData.count < legacyEscapedData.count, "withoutEscapingSlashes eliminates base64 slash bloat")
        try check(wireData.count <= BailianRealtimeSocket.maxImageWireBytes && wireData.count < 262_144,
                  "wire JSON frame (\(wireData.count)B) stays strictly <= 256,000B and below 262,144B")
        try check(wireData.count == BailianRealtimeSocket.imageFrameWireSize(rawBytes: denseJPEG.count),
                  "imageFrameWireSize matches exact serialized UTF-8 byte count")

        // (b) LiveModelRouting.transportInterrupted & RealtimeTransportError diagnostics
        let enotconn = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTCONN),
                               userInfo: [NSLocalizedDescriptionKey: "未能完成该操作。Socket未连接"])
        let econnreset = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNRESET))
        let epipe = NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE))
        let etimedout = NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        let econnaborted = NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNABORTED))
        let enetdown = NSError(domain: NSPOSIXErrorDomain, code: Int(ENETDOWN))
        let enetunreach = NSError(domain: NSPOSIXErrorDomain, code: Int(ENETUNREACH))
        for posixErr in [enotconn, econnreset, epipe, etimedout, econnaborted, enetdown, enetunreach] {
            try check(LiveModelRouting.transportInterrupted(posixErr),
                      "POSIX error code=\(posixErr.code) recognized as transport interruption")
        }
        try check(LiveModelRouting.transportInterrupted(POSIXError(.ENOTCONN)), "Swift POSIXError.ENOTCONN recognized")
        try check(LiveModelRouting.transportInterrupted(URLError(.notConnectedToInternet)), "URLError.notConnectedToInternet recognized")

        let nested1 = NSError(domain: "AirCue.Test", code: 1, userInfo: [NSUnderlyingErrorKey: enotconn])
        var nested4: NSError = enotconn
        for lvl in 1...4 {
            nested4 = NSError(domain: "AirCue.Test", code: lvl, userInfo: [NSUnderlyingErrorKey: nested4])
        }
        var nested6: NSError = enotconn
        for lvl in 1...6 {
            nested6 = NSError(domain: "AirCue.Test", code: lvl, userInfo: [NSUnderlyingErrorKey: nested6])
        }
        try check(LiveModelRouting.transportInterrupted(nested1), "wrapped POSIX error (depth 1) recognized")
        try check(LiveModelRouting.transportInterrupted(nested4), "wrapped POSIX error (depth 4) recognized")
        try check(!LiveModelRouting.transportInterrupted(nested6), "recursion strictly bounded at depth <= 4")

        let tooBigErr = BailianRealtimeSocket.classifyTransportError(
            enotconn, httpStatus: 101, closeCode: .messageTooBig, closeReason: "Message Too Big"
        )
        guard let tooBigTransport = tooBigErr as? RealtimeTransportError else {
            throw Failure.failed("expected RealtimeTransportError for close=1009")
        }
        try check(tooBigTransport.isRetryable &&
                  LiveModelRouting.transportInterrupted(tooBigTransport) &&
                  (tooBigTransport.errorDescription ?? "").contains("close=1009"),
                  "close=1009 produces retryable RealtimeTransportError with close code diagnostics")

        let rateLimitErr = BailianRealtimeSocket.classifyTransportError(
            URLError(.badServerResponse), httpStatus: 429, closeCode: .invalid, closeReason: nil
        ) as? RealtimeTransportError
        try check(rateLimitErr?.isRetryable == true &&
                  LiveModelRouting.transportInterrupted(rateLimitErr!) &&
                  (rateLimitErr?.errorDescription ?? "").contains("HTTP 429"),
                  "HTTP 429 produces retryable RealtimeTransportError with HTTP status diagnostics")

        let auth401 = BailianRealtimeSocket.classifyTransportError(
            enotconn, httpStatus: 401, closeCode: .invalid, closeReason: nil
        ) as? RealtimeTransportError
        let auth403 = RealtimeTransportError(httpStatus: 403, closeCode: .invalid, closeReason: nil,
                                             underlyingDescription: "Forbidden", isRetryable: true)
        try check(auth401?.isRetryable == false && !LiveModelRouting.transportInterrupted(auth401!) &&
                  (auth401?.errorDescription ?? "").contains("HTTP 401"),
                  "HTTP 401 RealtimeTransportError is never retryable")
        try check(!auth403.isRetryable && !LiveModelRouting.transportInterrupted(auth403),
                  "HTTP 403 RealtimeTransportError is never retryable")
        try check(!LiveModelRouting.transportInterrupted(ModelFormatError(description: "bad json")),
                  "ModelFormatError never classified as transport interruption")
        try check(!LiveModelRouting.transportInterrupted(CancellationError()),
                  "CancellationError never classified as transport interruption")
        let preservedCancel = BailianRealtimeSocket.classifyTransportError(
            CancellationError(), httpStatus: 101, closeCode: .goingAway, closeReason: nil
        )
        try check(preservedCancel is CancellationError, "CancellationError rethrown directly without wrapping")

        // (c) RealtimeVideoPlanner.planStreaming transparent reconnect with tighter retry JPEG frame
        var rtPrefs = Preferences()
        rtPrefs.activeProvider = ProviderPreset(
            id: "rt-reconnect-test",
            name: "Realtime Test",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            apiProtocol: .realtime,
            model: "qwen3.8-omni-flash-realtime",
            fallbackModel: "qwen4-35b-a3b",
            useToolCalls: true,
            thinking: .off,
            builtIn: false
        )
        let provider = try Provider(rtPrefs, token: "fixture-token")
        let baseAX = try Practice().render(includeAX: false).ax
        let densePicture = try Picture(denseImage)
        let denseObs = Observation(
            pid: 99, bundle: "com.test.dense", name: "DenseApp", windowID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1280, height: 832),
            ax: baseAX, picture: densePicture, captured: Date(), captureRoute: "test"
        )
        let expectedClick = try Core.parse(#"{"kind":"click","x":412,"y":308}"#)

        final class SocketFactory: @unchecked Sendable {
            private let lock = NSLock()
            private let sockets: [ReconnectMockSocket]
            private var opened = 0
            init(_ sockets: [ReconnectMockSocket]) { self.sockets = sockets }
            var openCount: Int { lock.withLock { opened } }
            func next() -> ReconnectMockSocket {
                lock.withLock {
                    let idx = min(opened, sockets.count - 1)
                    opened += 1
                    return sockets[idx]
                }
            }
        }

        // (c1) Drop with ENOTCONN during sendJSON -> reconnects with tighter JPEG <= 120KB and succeeds
        let firstSendDrop = ReconnectMockSocket(dropMode: .sendImage(enotconn))
        let secondSendOK = ReconnectMockSocket(dropMode: .none)
        let sendFactory = SocketFactory([firstSendDrop, secondSendOK])
        let sendPlanner = RealtimeVideoPlanner(openSocket: { _ in sendFactory.next() })
        let sendCmds = try await sendPlanner.planStreaming(
            provider: provider, goal: "点击目标", frame: denseObs, history: [], apps: []
        ) { _ in }
        let firstSendSize = firstSendDrop.recordedImageSizes.first ?? 0
        let retrySendSize = secondSendOK.recordedImageSizes.first ?? 0
        try check(sendFactory.openCount == 2 && firstSendDrop.wasClosed,
                  "planStreaming transparently reconnected once after ENOTCONN on sendJSON")
        try check(firstSendSize > BailianRealtimeSocket.retryMaxRawImageBytes &&
                  retrySendSize > 0 && retrySendSize <= BailianRealtimeSocket.retryMaxRawImageBytes &&
                  retrySendSize < firstSendSize,
                  "reconnect re-encoded dense frame tightly (first=\(firstSendSize)B -> retry=\(retrySendSize)B)")
        try check(sendCmds == [DecodedCommand.action(expectedClick)],
                  "reconnected turn returned expected click action")
        await sendPlanner.resetSession(discardStandby: true)

        // (c2) Drop with ENOTCONN during receiveJSON -> reconnects with tighter JPEG <= 120KB and succeeds
        let firstRecvDrop = ReconnectMockSocket(dropMode: .receiveResponse(enotconn))
        let secondRecvOK = ReconnectMockSocket(dropMode: .none)
        let recvFactory = SocketFactory([firstRecvDrop, secondRecvOK])
        let recvPlanner = RealtimeVideoPlanner(openSocket: { _ in recvFactory.next() })
        let recvCmds = try await recvPlanner.planStreaming(
            provider: provider, goal: "点击目标", frame: denseObs, history: [], apps: []
        ) { _ in }
        let firstRecvSize = firstRecvDrop.recordedImageSizes.first ?? 0
        let retryRecvSize = secondRecvOK.recordedImageSizes.first ?? 0
        try check(recvFactory.openCount == 2 && firstRecvDrop.wasClosed &&
                  retryRecvSize > 0 && retryRecvSize <= BailianRealtimeSocket.retryMaxRawImageBytes &&
                  retryRecvSize < firstRecvSize &&
                  recvCmds == [DecodedCommand.action(expectedClick)],
                  "planStreaming transparently reconnected with tighter JPEG after ENOTCONN on receiveJSON")
        await recvPlanner.resetSession(discardStandby: true)

        // (c3) Non-retryable 401 RealtimeTransportError must NOT reconnect
        let authDrop = ReconnectMockSocket(dropMode: .receiveResponse(auth401!))
        let authFactory = SocketFactory([authDrop])
        let authPlanner = RealtimeVideoPlanner(openSocket: { _ in authFactory.next() })
        var sawAuthFailure = false
        do {
            _ = try await authPlanner.planStreaming(
                provider: provider, goal: "点击目标", frame: denseObs, history: [], apps: []
            ) { _ in }
        } catch let err as RealtimeTransportError {
            sawAuthFailure = (err.httpStatus == 401 && !err.isRetryable)
        }
        try check(sawAuthFailure && authFactory.openCount == 1,
                  "non-retryable 401 RealtimeTransportError fails immediately without reconnecting")

        print("PASS Realtime WebSocket framing (zero slash escape, <=256KB), transport diagnostics & tighter-JPEG reconnect")
    }
}
