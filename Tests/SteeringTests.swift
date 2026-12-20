import Foundation

enum SteeringTests {
    static func run() throws {
        let browser=AppTarget(id:"test.web",name:"书签",path:URL(fileURLWithPath:"/Web.app"),defaultBrowser:true)
        let other=AppTarget(id:"test.other",name:"相片",path:URL(fileURLWithPath:"/Photos.app"))
        let all=[browser,other]
        let start=Date(timeIntervalSince1970:100)
        var scheduler=SpeechSteering()
        func route(_ phrase:String,_ current:String?=nil,queued:String?=nil,t:Double=0) -> SpeechDecision {
            scheduler.classify(phrase,active:current,queued:queued,target:browser,apps:all,now:start.addingTimeInterval(t))
        }
        try check(route("搜索春天","打开浏览器") == .queue,"finish activating the requested browser")
        try check(route("打开相片","打开浏览器") == .steer("打开相片"),"change destination while launching")
        try check(route("然后点击第一个","搜索春天") == .queue,"spoken continuation")
        try check(route("然后，改为夏天","搜索春天") != .queue,"correction overrides connector")
        try check(route("不对，改搜夏天","搜索春天",queued:"搜索冬天") == .steer("搜索夏天"),"steer instead of retaining stale queue")
        try check(route("加口字旁的嗯","输入恩") == .steer("加口字旁的嗯"),"pass a correction to the planner unmodified")
        try check(route("输入“停一下”","搜索春天") != .stop,"quoted text is content")
        try check(route("停止操作","搜索春天") == .stop,"stop only the action")
        try check(route("帮我搜索春天。","搜索春天") == .duplicate,"deduplicate in flight")
        try check(route("搜索冬天","搜索春天",queued:"搜索冬天") == .duplicate,"deduplicate the queue tail")
        try check(route("向下滑","向下滑") != .duplicate && route("暂停","暂停") != .duplicate,"repeat gestures")
        scheduler.begin()
        scheduler.record(stage:"input.click.failed",summary:"漏掉",route:nil)
        scheduler.record(stage:"input.skipped",summary:"略过",route:nil)
        scheduler.record(stage:"review",summary:"待做",route:nil)
        scheduler.record(stage:"input.text",summary:"已输入恩",route:"system")
        scheduler.interrupt()
        scheduler.remember(goal:"输入恩",app:browser.id,state:.stopped,now:start)
        try check(scheduler.revision==1 && scheduler.turns.last?.delivered==["已输入恩"],"context only contains dispatched input")
        try check(scheduler.context(for:other.id,now:start).isEmpty && !scheduler.context(for:browser.id,now:start).isEmpty,"scope ephemeral context to the app")
        scheduler.remember(goal:"搜索标题",app:browser.id,state:.completed,now:start)
        try check(route("搜索标题",t:3) == .duplicate && route("搜索标题",t:5) == .queue,"recent command TTL")
        scheduler.remember(goal:"打开相片",app:other.id,state:.failed,now:start)
        try check(route("打开相片",t:1) == .queue,"allow explicit retry after failure")
        scheduler.remember(goal:"帮我在星图书库页面中搜索春天",app:browser.id,state:.failed,now:start)
        func skip(_ next:String,_ after:Double=0)->Bool {
            scheduler.missingResults(for:next,in:browser,queuedAt:start.addingTimeInterval(after),now:start.addingTimeInterval(max(0,after)))
        }
        try check(skip("然后点击第四个页面") && skip("点击第四个视频") && skip("然后播放第1200集",1),"failed search cannot click a stale page")
        try check(!skip("打开相片") && !skip("搜索夏天") && !skip("点击第四个视频",2),"independent and newly issued requests remain available")
        scheduler.remember(goal:"搜索春天",app:browser.id,state:.completed,now:start)
        try check(!skip("然后点击第四个页面"),"confirmed results allow queued rank")
        for n in 0...7 {scheduler.remember(goal:"搜索\(n)",app:browser.id,state:.completed,now:start)}
        try check(scheduler.turns.count==5 && scheduler.context(for:browser.id,now:start.addingTimeInterval(46)).isEmpty,"context is bounded and expires")
        print("PASS live steering, pending gestures, stop, dedup, scoped receipts and expiry")
    }
    @MainActor static func cancellation(_ s:Session) async throws {
        // Exercise a real Session task with a mock planner. No microphone,
        // registration, accessibility or system input is needed.
        s.start(simulation:true)
        s.listening=true
        s.voice.onResult?("然后点击第一个")
        try check(s.busy && s.backlog.count==1,"an explicit continuation is queued")
        s.voice.onUncommittedPartial?("停一下")
        try check(!s.busy && s.listening && s.backlog.isEmpty,"discard queued work without shutting off voice")
        let result=s.result
        await Task.yield()
        try check(s.result==result && s.phase == .finished(.stopped),"late cancelled task cannot finalize twice")
        s.stop(show:false)
        print("PASS real Session cancellation keeps listening and discards stale callbacks")
    }

    actor PausingStub: ActionPlanner {
        private var gate: CheckedContinuation<Void, Never>?
        private(set) var entered = false
        func waitUntilEntered() async {
            while !entered { try? await Task.sleep(for: .milliseconds(5)) }
        }
        func release() {
            gate?.resume()
            gate = nil
        }
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            entered = true
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                gate = c
            }
            return try Core.parse(#"{"kind":"done","summary":"完成"}"#)
        }
    }

    @MainActor static func sessionSteering(directory: URL, key: String) async throws {
        let stub = PausingStub()
        let s = Session(directory: directory, ephemeral: true, client: stub, resolveProvider: { try Provider($0, token: key) })
        s.configured = true
        s.start(simulation: true)
        await stub.waitUntilEntered()
        try check(s.busy, "session active during paused planner")

        // Launcher Esc yield lifecycle while busy
        s.setLauncherActive(true)
        s.setLauncherActive(false)

        // Multi-clause backlog queuing while busy & listening
        s.listening = true
        s.voice.onResult?("然后点击第一个")
        s.voice.onResult?("然后输入你好")
        try check(s.backlog == ["然后点击第一个", "然后输入你好"], "multi-clause backlog queued while busy")

        // Blank & secret steering inputs are ignored/rejected without interrupting
        s.steerFromLauncher("   ")
        try check(s.busy && s.backlog.count == 2, "blank steer is no-op")
        s.flash = ""
        s.steerFromLauncher("输入 sk-secret1234567890")
        try check(!s.flash.isEmpty && s.busy, "redacted secret rejected in launcher steer")

        // Valid steerFromLauncher while busy & listening
        s.steerFromLauncher("教我怎么点击发送")
        await stub.release()
        try check(s.hudBanner == "已切换方向", "steer banner shown")
        try check(s.backlog.isEmpty && !s.listening, "launcher steer clears stale backlog and ends mic")
        try check(s.instruction == "教我怎么点击发送", "launcher steer updates instruction")
        s.stop(show: false)
        s.timeline.flush()
        let raw = try String(contentsOf: s.timeline.url!, encoding: .utf8)
        try check(raw.contains("\"launcher.steer\""), "launcher.steer timeline event recorded")

        // Short-term steering context preserved across interrupt + remember
        var steering = SpeechSteering()
        let browser = AppTarget(id: "test.web", name: "浏览器", path: URL(fileURLWithPath: "/Web.app"), defaultBrowser: true)
        steering.begin()
        steering.record(stage: "input.click", summary: "点击搜索框", route: "system")
        steering.interrupt()
        steering.remember(goal: "搜索旧词", app: browser.id, state: .stopped, now: Date())
        let ctx = steering.context(for: browser.id, now: Date())
        try check(steering.revision == 1 && ctx.count == 2 && ctx[1].contains("点击搜索框"), "steering short-term context preserved across interrupt")
        print("PASS launcher steering, Esc lifecycle, backlog queuing and steering context")
    }

    @MainActor static func voiceDisconnectAndResidency(directory: URL, key: String) async throws {
        // 1. Voice pointer remains resident while listening == true regardless of prefs.showIndicator
        let stub = PausingStub()
        let s = Session(directory: directory, ephemeral: true, client: stub, resolveProvider: { try Provider($0, token: key) })
        s.configured = true
        s.prefs.showIndicator = false

        var highlights = [CGPoint]()
        var unhighlights = 0
        s.onHighlight = { highlights.append($0) }
        s.onUnhighlight = { unhighlights += 1 }

        try check(!s.isVoiceResident, "isVoiceResident false initially")
        s.listening = true
        try check(s.isVoiceResident, "isVoiceResident true while listening even when showIndicator=false")
        s.showResidentPointerIfNeeded()
        try check(highlights.count == 1, "showResidentPointerIfNeeded highlights pointer even when showIndicator=false")
        s.listening = false

        // Task completes while voice remains listening -> onUnhighlight must NOT hide the resident pointer
        s.start(simulation: true)
        await stub.waitUntilEntered()
        s.listening = true
        await stub.release()
        for _ in 0..<200 where s.busy {
            try await Task.sleep(for: .milliseconds(5))
        }
        try check(s.isVoiceResident && unhighlights == 0, "task completion preserves resident voice pointer (no onUnhighlight while listening)")

        // 2. voice.onFailure cleans up listening and fires onUnhighlight
        s.voice.onFailure?("麦克风设备已断开")
        try check(!s.listening && !s.isVoiceResident && unhighlights >= 1 && s.flash == "麦克风设备已断开",
                  "voice.onFailure stops listening and invokes onUnhighlight")

        // 3. webrtc.onDisconnected resets listening, video transmission hide reason, and invokes onUnhighlight
        CapsuleVisibilityController.shared.reset()
        var capsuleHints = [(CapsuleHideReason, Bool)]()
        s.onCapsuleVisibilityHint = { reason, active in capsuleHints.append((reason, active)) }
        let beforeDisconnectUnhighlights = unhighlights
        s.listening = true
        s.webrtc.onVideoTransmissionChanged?(true)
        try check(CapsuleVisibilityController.shared.hideReasons.contains(.webrtcVideoTransmission),
                  "webrtc video transmission marks capsule hidden")
        s.webrtc.onDisconnected?("WebRTC 连接超时")
        try check(!s.listening && !s.isVoiceResident && unhighlights > beforeDisconnectUnhighlights,
                  "webrtc.onDisconnected clears listening and invokes onUnhighlight")
        try check(!CapsuleVisibilityController.shared.hideReasons.contains(.webrtcVideoTransmission) &&
                  capsuleHints.last?.0 == .webrtcVideoTransmission && capsuleHints.last?.1 == false,
                  "webrtc.onDisconnected clears webrtcVideoTransmission capsule hide reason")
        CapsuleVisibilityController.shared.reset()

        // 4. Non-voice Session.finish(.completed) & .finish(.failed) set !busy before onUnhighlight,
        //    and webrtc.onPhase(.idle) / webrtc.onDisconnected while busy never clobber active phase.
        actor PracticePausingStub: ActionPlanner {
            private var gate: CheckedContinuation<Void, Never>?
            private(set) var entered = false
            private var calls = 0
            func waitUntilEntered() async {
                while !entered { try? await Task.sleep(for: .milliseconds(5)) }
            }
            func release() {
                gate?.resume()
                gate = nil
            }
            func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
                calls += 1
                if calls == 1 {
                    entered = true
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        gate = c
                    }
                    return try Core.parse(#"{"kind":"click_element","id":1}"#)
                }
                switch calls {
                case 2: return try Core.parse(#"{"kind":"text","text":"明天下午三点见"}"#)
                case 3: return try Core.parse(#"{"kind":"click_element","id":2}"#)
                default: return try Core.parse(#"{"kind":"done","summary":"完成"}"#)
                }
            }
        }
        let busyStub = PracticePausingStub()
        let busySession = Session(directory: directory, ephemeral: true, client: busyStub, resolveProvider: { try Provider($0, token: key) })
        busySession.configured = true
        busySession.listening = false
        var sawBusyOnUnhighlight: [Bool] = []
        busySession.onUnhighlight = { [weak busySession] in
            if let busySession {
                sawBusyOnUnhighlight.append(busySession.busy)
            }
        }
        busySession.start(simulation: true)
        await busyStub.waitUntilEntered()
        try check(busySession.busy, "busySession active")
        let phaseBeforeWebRTC = busySession.phase
        busySession.webrtc.onPhase?(.idle)
        try check(busySession.phase == phaseBeforeWebRTC && busySession.phase != .idle,
                  "webrtc.onPhase(.idle) while Session.busy does not clobber active phase")
        busySession.webrtc.onDisconnected?("网络抖动")
        try check(busySession.busy && busySession.phase != .idle,
                  "webrtc.onDisconnected while Session.busy does not clobber phase to .idle")
        await busyStub.release()
        for _ in 0..<200 where busySession.busy {
            try await Task.sleep(for: .milliseconds(5))
        }
        try check(busySession.phase == .finished(.completed) && sawBusyOnUnhighlight == [false],
                  "finish(.completed) clears busy before onUnhighlight when !isVoiceResident")

        actor FailingPlannerStub: ActionPlanner {
            func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
                throw DiveError("模拟执行失败")
            }
        }
        let failSession = Session(directory: directory, ephemeral: true, client: FailingPlannerStub(), resolveProvider: { try Provider($0, token: key) })
        failSession.configured = true
        failSession.listening = false
        var failUnhighlightSawBusy: [Bool] = []
        failSession.onUnhighlight = { [weak failSession] in
            if let failSession {
                failUnhighlightSawBusy.append(failSession.busy)
            }
        }
        failSession.start(simulation: true)
        for _ in 0..<200 where failSession.busy {
            try await Task.sleep(for: .milliseconds(5))
        }
        try check(failSession.phase == .finished(.failed) && failUnhighlightSawBusy == [false],
                  "finish(.failed) clears busy before onUnhighlight when !isVoiceResident")
        print("PASS voice residency across tasks and disconnect/failure pointer cleanup")
    }
}
