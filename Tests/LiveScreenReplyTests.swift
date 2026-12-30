import AppKit

@MainActor
enum LiveScreenReplyTests {
    static func run(base: URL) throws {
        try LiveWave8SubscriptionAndPrecisionTests.testHUDPreferredSize()
        let left = CGRect(x: -1440, y: 72, width: 1440, height: 830)
        let button = CGRect(x: -990, y: 620, width: 150, height: 40)
        let regular = CGSize(width: ReplyLayout.Size.regular.width, height: 115)
        let firstFrame = ReplyLayout.frame(size: regular, screen: left, anchor: nil, avoiding: [button])
        try check(left.contains(firstFrame) && !firstFrame.intersects(button), "Auto placement must avoid the target on a negative-origin screen")
        let corner = CGPoint(x: -1200, y: 760)
        for scale in ReplyLayout.Size.allCases {
            let size = CGSize(width: scale.width, height: 200)
            let dragged = ReplyLayout.frame(size: size, screen: left, anchor: corner, avoiding: [button])
            try check(dragged.minX == corner.x && dragged.maxY == corner.y, "Keep the user's upper left during stream + zoom")
            let edge = ReplyLayout.frame(size: size, screen: left, anchor: .zero, avoiding: [])
            try check(left.contains(edge), "Keep drag handle and close button reachable")
        }
        try check(ReplyLayout.Size.compact.stepped(-1) == .compact &&
                  ReplyLayout.Size.extraLarge.stepped(1) == .extraLarge, "Clamp size buttons")
        let screen = CGRect(x: -1280, y: 860, width: 1280, height: 800)
        let bounds = CGRect(origin: .zero, size: screen.size)
        let start = CGPoint(x: 340, y: 225), end = CGPoint(x: 205, y: 165)
        let selected = ScreenCircle.selection(from: start, to: end, in: bounds)
        try check(selected == CGRect(x: 205, y: 165, width: 135, height: 60), "Reverse drag")
        try check(ScreenCircle.selection(from: end, to: start, in: bounds) == selected, "Forward drag")
        try check(ScreenCircle.selection(from: start, to: start, in: bounds) == nil, "Clicks cancel selection")
        try check(ScreenCircle.selection(from: .zero, to: CGPoint(x: 3000, y: 3000), in: bounds) == bounds, "Clip drag to origin display")
        let rect = ScreenCircle.desktop(selected!, screen: screen, primaryHeight: 900)
        try check(rect == CGRect(x: -1075, y: -595, width: 135, height: 60), "Quartz and AppKit coordinate conversion")
        let stroke = ScreenCircle.stroke(selected!, in: bounds, id: "sample")
        let outline = stroke.path
        for point in [start, end, CGPoint(x: start.x, y: end.y), CGPoint(x: end.x, y: start.y)] {
            try check(outline.contains(point), "Circle must contain all four corners")
        }
        let edge = ScreenCircle.stroke(bounds, in: bounds, id: "edge")
        try check(bounds.contains(edge.path.boundingBoxOfPath), "Edge stroke remains visible")
        let tiny = ScreenCircle.stroke(CGRect(x: 202, y: 175, width: 4, height: 4), in: bounds, id: "tiny")
        try check(tiny.duration == 0.26 && edge.duration == 0.52 &&
                  (0.26..<0.52).contains(stroke.duration) && stroke.duration > tiny.duration, "Motion follows path length within bounds")
        try check(ScreenCircle.power(bounds) == 4 && ScreenCircle.power(CGRect(x:0, y:0, width: 20, height: 20)) == 2,
                  "Manual pen adapts to small and wide targets")
        try check(ScreenCircle.stroke(bounds.offsetBy(dx: -1500, dy: 0), in: bounds, id: "other").path.isEmpty,
                  "Do not clamp marks from another screen to the nearest edge")
        try check(ScreenCircle.color.redComponent == ScreenCircle.color.greenComponent &&
                  ScreenCircle.color.greenComponent == ScreenCircle.color.blueComponent, "Gray pen")
        try check(ReplyLayout.Size.allCases.map(\.scale) == [0.8, 1, 1.45, 2.1], "Source size multipliers")

        let exampleReply = "你好，我是 AirCue，你的电脑助手。\n我可以帮你操作应用、查找资料和整理内容。"
        try check(ReplyLifetime.seconds(for: "听得到", minimum: 3.5) == 24 &&
                  ReplyLifetime.seconds(for: exampleReply) == 24.1 &&
                  ReplyLifetime.seconds(for: String(repeating: "字", count: 70)) == 27 &&
                  ReplyLifetime.seconds(for: "要继续吗？", minimum: 8) == 24 &&
                  ReplyLifetime.seconds(for: String(repeating: "较长回复", count: 100)) == 30,
                  "Readable post-stream duration with no fixed listening penalty")
        let letters = ReplyReveal()
        letters.accept("好👨‍👩‍👧‍👦e\u{301}", restart: true, instant: false)
        try check(letters.visible == "好", "First character is visible synchronously")
        letters.advance()
        try check(letters.visible == "好👨‍👩‍👧‍👦", "Do not split joined emoji")
        letters.accept("好👨‍👩‍👧‍👦e\u{301}。", restart: false, instant: false)
        letters.advance()
        try check(letters.visible == "好👨‍👩‍👧‍👦é", "More chunks extend the visible prefix")
        letters.accept("另一个回答", restart: true, instant: false)
        try check(letters.visible == "另", "Replacement cannot replay old letters")
        letters.accept("完整", restart: false, instant: true)
        try check(letters.visible == "完整" && !letters.animating, "Reduced motion")
        letters.reset()
        let native = LiveDecision.decode(#"{"text":"调整中","topic":"independent","reply_move":"down_right"}"#, function: "answer_user")
        let json = LiveDecision.decode(#"{"kind":"answer_user","text":"调整中","reply_move":"further"}"#)
        try check(native?.replyMove == .downRight && json?.replyMove == .further, "Live tool and JSON movement")
        try check(LiveDecision.decode(#"{"text":"调整","reply_move":"delete"}"#, function: "answer_user") == nil &&
                  LiveDecision.decode(#"{"text":"调整","reply_move":"up","topic":"status"}"#, function: "answer_user") == nil &&
                  LiveDecision.decode(#"{"goal":"任务","reply_move":"up"}"#, function: "delegate_task") == nil,
                  "Do not mix reply movement with task control")
        for phrase in ["把输入框往右挪一点", "把窗口往右下移", "把鼠标向右移", "把视频字幕往左挪一点",
                       "不要把这个气泡向右移", "输入“把字幕往右移”", "再往右挪一点，然后点击", "气泡向右移动了吗？"] {
            try check(ReplyAdjustment.local(phrase, continuing: true) == nil, "Not a reply movement: \(phrase)")
        }
        try check(ReplyAdjustment.local("再多挪一点", continuing: false) == nil &&
                  ReplyAdjustment.local("字幕向左上角移动", continuing: false) == .upLeft, "Explicit focus precedes a continuation")

        let example = #"{"kind":"annotate","x":360,"y":220,"w":144,"h":48,"shape":"circle","label":"先点这里"}"#
        try check(ModelClient.guideDirective.contains(example), "Exercise the live guide example")
        let parsed = try Core.parse(ReplyStream.sanitizeOperateArguments(example))
        let commands = try Core.parseCommands(example)
        guard case .action(let action) = commands.first, let mark = action.annotationItem(in: screen) else {
            throw Failure.failed("A plain annotation must reach the overlay through the Rust tokenizer")
        }
        try check(!parsed.effect && action.kind == .annotate && mark.shape == .circle && mark.label == "先点这里", "Read-only guide action")
        try check(mark.rect == parsed.annotationItem(in: screen)?.rect, "Single and stream coordinate paths agree")
        let directory = base.appendingPathComponent("screen-reply", isDirectory: true)
        let session = Session(directory: directory, ephemeral: true)
        defer { session.tearDown() }
        session.listening = true
        session.phase = .listening
        session.presentConversationalBubble("能听到。")
        let original = session.replyRevision
        var moved: [ReplyAdjustment.Step] = []
        session.onMoveReply = { _, step in moved.append(step); return true }
        session.voice.onResult?("把这个字幕往左边挪一点")
        session.voice.onResult?("往右下角挪一点。")
        session.voice.onResult?("再多挪一点")
        try check(moved == [.init(dx: -1, dy: 0), .init(dx: 1, dy: -1), .init(dx: 1, dy: -1, amount: 2)],
                  "Final ASR → move, change direction, then move further")
        try check(session.replyRevision == original && session.bubbleReply == "能听到。" && session.listening &&
                  session.phase == .listening, "No new desktop task or replacement answer")
        try check(session.adjustReplyFromSpeech("多挪一点吧，别那么小气嘛", decision: json) == true &&
                  moved.last?.amount == 4, "Live semantic continuation")
        session.noteReplyAtSpeechStart()
        session.presentConversationalBubble("新回答")
        session.noteReplyAtSpeechStart()
        session.dismissScreenReply(manual: true, ifShowing: original)
        try check(session.adjustReplyFromSpeech("把这个字幕往左挪一点") == false && moved.count == 4 &&
                  session.bubbleReply == "新回答", "No stale voice adjustment or stale close")
        try check(session.adjustReplyFromSpeech("再多挪一点") == nil &&
                  session.adjustReplyFromSpeech("把字幕向右挪一点", decision: .init(kind: .ignore, text: "")) == nil,
                  "New reply needs its own direction; ignored speech stays ignored")
        for other in [LiveDecision.Kind.ask, .delegate, .steer, .perform, .click, .pause, .cancel, .status] {
            try check(session.adjustReplyFromSpeech("把这个字幕往左边挪一点",
                      decision: .init(kind: other, text: "其他目标")) == nil,
                      "Local shortcut cannot swallow an explicit live decision")
        }
        let stale = Timeline.Anchor()
        session.presentConversationalBubble("再下一条")
        try check(session.adjustReplyFromSpeech("把字幕向左挪一点", anchor: stale) == false, "Reject superseded RTC slot")
        session.replyWasVisible = { _, _ in false }
        try check(session.adjustReplyFromSpeech("把字幕向左挪一点") == false, "Throttle window cannot retarget movement")
        session.replyWasVisible = nil
        session.onMoveReply = { _, _ in false }
        try check(session.adjustReplyFromSpeech("把字幕向左挪一点") == false &&
                  session.adjustReplyFromSpeech("再多挪一点") == nil, "A clamped move cannot create a direction")
        session.onMoveReply = { _, step in moved.append(step); return true }

        let router = LiveTurnRouter()
        defer { router.reset() }
        var deliveries = 0
        router.onSpeech = { session.noteReplyAtSpeechStart() }
        router.onRequest = { request in
            if session.adjustReplyFromSpeech(request.utterance, decision: request.decision, anchor: request.anchor) == true {
                deliveries += 1
            }
        }
        router.ingest(["type":"input_audio_buffer.speech_started", "item_id":"voice"])
        router.ingest(["type":"input_audio_buffer.speech_stopped", "item_id":"voice"])
        router.ingest(["type":"response.created", "response":["id":"r-voice"]])
        let call: [String: Any] = ["type":"function_call", "name":"answer_user", "call_id":"move",
            "arguments":#"{"text":"调整中","topic":"independent","reply_move":"down_right"}"#, "status":"completed"]
        let result: [String: Any] = ["type":"response.done", "response":["id":"r-voice", "status":"completed", "output":[call]]]
        router.ingest(result)
        try check(deliveries == 0, "No movement from a tool alone")
        router.ingest(["type":"conversation.item.input_audio_transcription.completed",
                       "item_id":"voice", "transcript":"让你的答复往右下方让一让"])
        router.ingest(result)
        try check(deliveries == 1 && moved.count == 5 && moved.last?.dy == -1, "One delivery across live event ordering")
        try check(session.adjustReplyFromSpeech("无关外放", decision: .init(kind: .ignore, text: "")) == nil &&
                  session.adjustReplyFromSpeech("再多挪一点") == true && moved.last?.amount == 2,
                  "Ambient audio cannot clear the last accepted direction")
        session.voice.onResult?("哈哈")
        session.voice.onResult?("再多挪一点")
        try check(moved.last?.amount == 4 && moved.count == 7, "Ignored local speech keeps the accepted direction")
        session.practiceMode = true
        try check(session.adjustReplyFromSpeech("移动字幕", decision: native) == false &&
                  session.bubbleReply == "再下一条", "Explicit blocked adjustment never replaces the actual reply")
        session.practiceMode = false
        session.dismissScreenReply()
        session.listening = false
        session.phase = .thinking
        let first = session.currentReplyOwner
        session.appendScreenReply("我看一下，", first: true, owner: first)
        session.appendScreenReply("在右边。", first: false, owner: first)
        try check(session.bubbleReply == "我看一下，在右边。", "A streamed answer is appended in place")
        session.presentConversationalBubble("还在处理。")
        session.appendScreenReply("迟到的分片", first: false, owner: first)
        try check(session.bubbleReply == "还在处理。", "Status interjection is independent")
        session.dismissScreenReply(manual: true)
        session.presentConversationalBubble("筛选在右侧。", owner: first)
        try check(session.bubbleReply == "筛选在右侧。", "Closing an aside must not suppress the plan result")
        session.dismissScreenReply(manual: true)
        session.appendScreenReply("旧文字", first: false, owner: first)
        session.presentConversationalBubble("旧总结", owner: first)
        try check(session.bubbleReply.isEmpty && session.busy, "Closing hides late deltas and keeps the task alive")

        var cancellations = 0
        session.onCancelCircle = { cancellations += 1 }
        session.hasManualCircles = true
        session.expireModelAnnotations()
        try check(cancellations == 0 && session.hasManualCircles, "Old model ink must not interrupt a new gesture")
        session.stop(show: false)
        try check(cancellations > 0, "Stop always releases the screen")
        let second = session.currentReplyOwner
        try check(second != first, "Old writer is revoked")
        session.appendScreenReply("下一条", first: true, owner: second)
        session.appendScreenReply("第一条", first: true, owner: first)
        try check(session.bubbleReply == "下一条", "Stale writer cannot restart")
        session.listening = true
        session.phase = .thinking
        session.voice.onUncommittedPartial?("停止")
        try check(session.bubbleReply.isEmpty && session.listening && session.currentReplyOwner != second,
                  "Voice barge-in clears the stream without ending listening")
        session.listening = false
        session.phase = .executing
        try check(!session.canCircle, "Selection panel must not intercept AI input")
        session.phase = .idle
        try check(session.canCircle, "Circle selection available without a provider")
        session.hasManualCircles = true
        var cleared = false
        session.onClearAnnotations = { cleared = true }
        session.clearAnnotations()
        try check(!session.hasManualCircles && cleared && session.annotations.isEmpty, "Erase user ink and mapped model marks")
        session.stop(show: false)
        try check(session.bubbleReply.isEmpty, "Stop clears the answer")
        let dictation = Session(directory: base.appendingPathComponent("reply-dictation"), ephemeral: true, client: Stub(),
                                resolveProvider: { _ in throw Failure.failed("offline dictation") })
        defer { dictation.tearDown() }
        dictation.listening = true
        dictation.phase = .idle
        var canceled = false
        dictation.onCancelCircle = { canceled = true }
        dictation.voice.onResult?("停止")
        try check(canceled, "Idle voice stop must release a circle gesture")
        dictation.phase = .thinking
        dictation.activeGoal = "查看文档"
        dictation.presentConversationalBubble("完成了第一步。")
        var stolen = false
        dictation.onMoveReply = { _, _ in stolen = true; return true }
        dictation.voice.onResult?("然后在对话框里面说")
        dictation.voice.onResult?("把这个字幕往左边挪一点")
        try check(!stolen && dictation.backlog.last?.hasSuffix("把这个字幕往左边挪一点") == true,
                  "A dialog lead-in owns the next phrase, even if it sounds like a movement")
        try verifySpeechOwnership(base: base)
        try verifyContrastAndTargets(base: base)
        try verifyConcurrentTurns(base: base)
        try verifyAdaptiveBackdropTextRangeAndTrafficLights()
        print("PASS reply layout, zoom, stream, close, movement, live ownership, dictation, HUD isolation, region mapping, guide protocol, clear, adaptive backdrop, textRange, traffic-light guards")
    }

    /// Explicit-only real time check. Both replies are ready at almost the
    /// same instant and have separate deadlines even though they share a session.
    static func verifyWallClock(base: URL) async throws {
        async let boundary: Void = verifyTimedUtterances(base: base)
        let session = Session(directory: base.appendingPathComponent("reply-time"), ephemeral: true, client: Stub())
        defer { session.tearDown() }
        let start = ContinuousClock.now
        var ended: [UInt64: Double] = [:]
        session.onRemoveReply = { id in
            let t = start.duration(to: .now).components
            ended[id] = Double(t.seconds) + Double(t.attoseconds) / 1e18
        }
        session.onKeepReply = { _ in true }
        session.presentConversationalBubble(String(repeating: "长回复的独立计时。", count: 15), autoFadeAfter: 4)
        let long = session.replyRevision
        session.presentConversationalBubble("听得到", autoFadeAfter: 4)
        let short = session.replyRevision
        try await Task.sleep(for: .seconds(24.75))
        try check(ended[short].map { (23.98...24.70).contains($0) } == true && session.bubbleReply.isEmpty &&
                  session.retainedReply == long && ended[long] == nil, "The short answer expires independently at 24 seconds")
        try await Task.sleep(for: .seconds(6))
        try check(ended[long].map { (29.98...30.70).contains($0) } == true && session.retainedReply == nil,
                  "The moved long answer retains its 30-second deadline")
        try await boundary
        print("PASS Session expiry seconds", "short", ended[short]!, "long", ended[long]!)
    }

    private static func verifyTimedUtterances(base: URL) async throws {
        let make = { (label:String) -> (Session, LiveDispatchGate) in
            let s = Session(directory:base.appendingPathComponent("tester-"+label), ephemeral:true,client:Stub())
            s.listening = true
            s.phase = .confirming
            s.presentConversationalBubble("测试回复")
            s.pending = ReviewCard(title:"确认",detail:"",reason:"",app:"",action:Action(kind:.click),point:nil,picture:nil,localOnly:true)
            return (s,s.beginDispatchGate(enabled:true)!)
        }
        let (a,ag)=make("expired")
        let (b,bg)=make("missing")
        let (c,cg)=make("talk")
        defer {a.tearDown();b.tearDown();c.tearDown()}
        let id=UUID()
        let i=VoiceInput.AudioSegment(stream:id,sentence:1)
        let j=VoiceInput.AudioSegment(stream:id,sentence:2)
        func vad(_ s: Session,_ state:Bool) { s.voice.onSpeechActivity?(state, DispatchTime.now().uptimeNanoseconds,.device) }
        vad(a,true)
        a.voice.onPartial?("把这个字幕")
        a.voice.onResult?("把这个字幕")
        vad(a,false)
        for s in [b,c] {
            vad(s,true)
            s.voice.onHTTPStart?(i,DispatchTime.now().uptimeNanoseconds)
            vad(s,false)
            s.voice.onHTTPEnd?(i,true)
            s.voice.onHTTPStart?(j,DispatchTime.now().uptimeNanoseconds)
            vad(s,true)
            let cmd=s===b ? "把这个字幕":"关闭这个气泡"
            s.voice.onPartial?(cmd)
            s.voice.onHTTPResult?(i,cmd)
        }
        vad(b,false)
        b.voice.onHTTPEnd?(j, false)
        try check(ag.isPaused && bg.isPaused && cg.isPaused, "All active controls initially hold their input gates")
        try await Task.sleep(for:.seconds(4.55), tolerance:.milliseconds(10))
        try check(cg.isPaused, "Late earlier transcript cannot unfreeze a later ongoing utterance")
        vad(c,false)
        c.voice.onHTTPEnd?(j,true)
        c.voice.onHTTPEnd?(j,false)
        try await Task.sleep(for:.seconds(6.4), tolerance:.milliseconds(10))
        vad(a,true)
        a.voice.onPartial?("关闭这个气泡")
        try await Task.sleep(for:.seconds(2), tolerance:.milliseconds(10))
        a.voice.onResult?("关闭这个气泡")
        vad(a,false)
        try check(!ag.isPaused && !bg.isPaused && !cg.isPaused && a.pending != nil && b.pending != nil && c.pending != nil,
                  "Expired, abandoned or failed utterances release only their pauses and preserve approval")
        print("PASS late final, overlapping continuous speech, discarded noise, resumption and approval")
    }

    private static func verifyContrastAndTargets(base: URL) throws {
        let backdrop = ReplyBackdrop()
        backdrop.observe {}
        let display = CGRect(x: -1440, y: -800, width: 1440, height: 800)
        let upper = CGRect(x: -1240, y: -730, width: 330, height: 105)
        let lower = upper.offsetBy(dx: 0, dy: 495)
        var sample = [UInt8](repeating: 26, count: 320 * 200)
        for i in 0..<(320 * 100) { sample[i] = 234 }
        backdrop.offer(sample, width: 320, height: 200, display: display, ticks: 10)
        try check(backdrop.tone(under: upper, previous: nil, now: 10) == .black &&
                  backdrop.tone(under: lower, previous: nil, now: 10) == .white,
                  "Only the local background under the panel controls automatic contrast")
        try check(backdrop.tone(under: lower.offsetBy(dx: 1800, dy: 0), previous: nil, now: 10) == nil &&
                  backdrop.tone(under: upper, previous: nil, now: 14_999_999_999) == .black &&
                  backdrop.tone(under: upper, previous: nil, now: 15_000_000_010) == nil,
                  "Do not guess from another screen or pixels older than 15s validFor")
        let other = display.offsetBy(dx: 1440, dy: 0)
        backdrop.offer([UInt8](repeating: 8, count: sample.count), width: 320, height: 200, display: other, ticks: 25)
        try check(backdrop.tone(under: upper.offsetBy(dx: 1440, dy: 0), previous: nil, now: 26) == .white &&
                  backdrop.tone(under: upper, previous: nil, now: 26) == .black &&
                  backdrop.tone(under: display, previous: .blue, now: 26) != .blue,
                  "Independent screens and no stale blue when returning to automatic")
        backdrop.clear()
        backdrop.offer(sample, width: 320, height: 200, display: display, ticks: 10)
        try check(backdrop.tone(under: upper, previous: nil, now: 10) == nil, "No late sample after clear")
        let moveUpper = LiveDecision.decode(#"{"text":"调整","reply_target":"upper","reply_move":"left"}"#, function: "answer_user")
        let closeTop = LiveDecision.decode(#"{"kind":"answer_user","text":"收起","reply_target":"upper","reply_action":"dismiss","reply_match":"black"}"#)
        let newColor = LiveDecision.decode(#"{"text":"回答","answer_color":"blue"}"#, function:"answer_user")
        try check(moveUpper?.replyControl?.position == .upper && closeTop?.replyControl?.action == .dismiss &&
                  closeTop?.replyControl?.match == .black && newColor?.answerColor == .blue &&
                  newColor?.controlsReply == false, "Control and new answer tint are separate")
        for raw in [#"{"text":"好","topic":"status","reply_action":"dismiss"}"#,
                    #"{"text":"好","reply_action":"dismiss","reply_move":"up"}"#,
                    #"{"text":"好","reply_target":"upper"}"#,
                    #"{"text":"好","reply_match":"automatic","reply_action":"blue"}"#,
                    #"{"text":"好","reply_action":"delete"}"#,
                    #"{"text":"好","reply_action":"black","answer_color":"white"}"#] {
            try check(LiveDecision.decode(raw, function:"answer_user") == nil, "Reject conflicting reply controls")
        }
        try check(ReplyControl.local("你能关掉上面那个气泡吗？", continuing: true) == ReplyControl(action: .dismiss, position: .upper),
                  "Polite explicit bubble dismiss request resolves locally")
        for text in ["关掉聊天窗口里的气泡", "关闭视频字幕", "不要关掉气泡", "输入“关闭气泡”",
                     "关闭气泡并点击按钮", "你可以给气泡换色吗", "把这个移到左边去", "让文本框变成蓝色"] {
            try check(ReplyControl.local(text, continuing: true) == nil, "No interception of other tasks or mentions: \(text)")
        }
        let session = Session(directory: base.appendingPathComponent("reply-pair"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline pair") })
        defer { session.tearDown() }
        session.listening = true
        session.phase = .listening
        session.presentConversationalBubble("一条较早的回复", autoFadeAfter: 4)
        let first = session.replyRevision
        var positions = [ReplyTarget(id: first, centerY: 550, tone: .black)]
        session.replyTargets = { _ in positions }
        var moved = [UInt64]()
        session.onMoveReply = { id, _ in moved.append(id); return true }
        session.voice.onResult?("把这个字幕")
        session.voice.onResult?("往左边挪一点")
        try check(moved == [first] && session.backlog.isEmpty && session.instruction.isEmpty,
                  "Split reference and movement use the same visible reply")
        session.voice.onResult?("把这个回复气泡。")
        session.voice.onResult?("往左挪一点。")
        try check(moved == [first, first] && session.instruction.isEmpty && session.backlog.isEmpty,
                  "A split reply noun cannot start a desktop task")
        moved.removeLast()
        session.onKeepReply = { $0 == first }
        session.presentConversationalBubble("新的回复", autoFadeAfter: 4)
        let second = session.replyRevision
        positions.insert(ReplyTarget(id: second, centerY: 320, tone: .blue), at: 0)
        try check(session.retainedReply == first, "One independently timed moved reply persists")
        var tinted: [UInt64] = []
        session.onTintReply = { id, tone in tinted.append(id); return tone == .white }
        try check(session.adjustReplyFromSpeech("把下面那个蓝色气泡换成白色") == true && tinted == [second],
                  "Recolor exactly the lower answer")
        try check(session.adjustReplyFromSpeech("让上方的那条靠左", decision: moveUpper) == true &&
                  session.adjustReplyFromSpeech("再多挪一点") == true &&
                  moved == [first, first, first], "Continue moving the earlier reply")
        try check(session.adjustReplyFromSpeech("关闭上面的白色气泡") == false &&
                  session.retainedReply == first, "Color and position must agree")
        var closed = [UInt64]()
        session.onRemoveReply = { closed.append($0) }
        session.noteReplyAtSpeechStart()
        positions[0] = ReplyTarget(id: second, centerY: 610, tone: .black)
        session.voice.onResult?("你把上面那个黑色气泡消失吧")
        try check(closed == [first] && session.retainedReply == nil && session.bubbleReply == "新的回复",
                  "ASR follows the onset snapshot even if positions reverse")
        session.noteReplyAtSpeechStart()
        session.presentConversationalBubble("替换后的回复", autoFadeAfter: 4)
        positions = [ReplyTarget(id: session.replyRevision, centerY: 550, tone: .black)]
        try check(session.adjustReplyFromSpeech("上方黑色的那条收起来", decision: closeTop) == false &&
                  closed == [first] && session.bubbleReply == "替换后的回复", "Never close a replacement")
        var cleared = 0
        session.onClearReplies = { cleared += 1 }
        session.clearScreenReplies()
        try check(session.bubbleReply.isEmpty && session.retainedReply == nil && cleared == 1, "Immediate task transition")
        print("PASS automatic contrast, distinct held reply, split ASR, voice color, close and movement targeting")
    }

    private static func verifyConcurrentTurns(base: URL) throws {
        let session = Session(directory: base.appendingPathComponent("reply-concurrent"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline") })
        defer { session.tearDown() }
        session.listening = true
        var visible = [ReplyTarget]()
        var moved = [UInt64]()
        var pinned: UInt64?
        session.replyTargets = { _ in visible }
        session.onKeepReply = { $0 == pinned }
        session.onMoveReply = { id, _ in moved.append(id); return true }
        session.onRemoveReply = { id in visible.removeAll { $0.id == id } }
        session.onClearReplies = { visible.removeAll() }
        func publish(_ text: String, y: CGFloat, moved: Bool) -> UInt64 {
            session.presentConversationalBubble(text, autoFadeAfter: 4)
            let id = session.replyRevision
            if moved { pinned = id }
            visible.insert(ReplyTarget(id: id, centerY: y, tone: moved ? .black : .blue), at: 0)
            return id
        }
        let a = publish("上一条", y: 520, moved: true)
        session.prepareScreenReplies(for: "二加二等于多少？", sameSurfaceQuestion: true)
        try check(session.retainedReply == a && visible.map(\.id) == [a], "Local question can retain a placed answer")
        for goal in ["告诉我二加二等于多少", "你刚才的回复是什么意思", "你上面那条回复是什么意思"] {
            session.prepareScreenReplies(for: goal, sameSurfaceQuestion: true)
            try check(session.retainedReply == a, "Conversation retains a placed answer when asking about a reply")
        }
        let b = publish("第二条", y: 290, moved: false)
        session.voice.onResult?("把上面的气泡往左挪一点")
        session.noteReplyAtSpeechStart()
        session.dismissScreenReply(manual: true, ifShowing: a)
        session.voice.onResult?("往右下角挪一点")
        try check(moved == [a] && visible.map(\.id) == [b], "A directional continuation cannot fall back to the other reply")

        let stream = UUID()
        let first = VoiceInput.AudioSegment(stream: stream, sentence: 1)
        let second = VoiceInput.AudioSegment(stream: stream, sentence: 2)
        session.voice.onHTTPStart?(first, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(first, true)
        session.dismissScreenReply(manual: true, ifShowing: b)
        let c = publish("第三条", y: 500, moved: true)
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onHTTPStart?(second, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPResult?(first, "关闭这个气泡")
        try check(visible.map(\.id) == [c] && session.bubbleReply == "第三条", "Slow first HTTP transcript cannot close the second target")
        session.voice.onSpeechActivity?(false, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onHTTPEnd?(second, true)
        session.voice.onHTTPResult?(second, "把字幕挪到右边")
        try check(moved == [a, c], "The second HTTP utterance can still adjust its original target")
        session.prepareScreenReplies(for: "这里是什么？", sameSurfaceQuestion: true)
        try check(session.retainedReply == c, "Retain pending pure question")
        session.phase = .executing
        try check(visible.isEmpty && session.retainedReply == nil, "If the planner chooses input, remove the earlier answer first")
        session.phase = .idle
        _ = publish("移位回复", y: 550, moved: true)
        session.prepareScreenReplies(for: "帮我打开应用好吗？", sameSurfaceQuestion: true)
        try check(visible.isEmpty, "An action phrased as a question clears replies at the start")
        _ = publish("正常输入", y: 230, moved: true)
        session.prepareScreenReplies(for: "二加二等于多少？", sameSurfaceQuestion: false)
        try check(visible.isEmpty, "Explicit desktop route takes precedence over question wording")
        let earlier = publish("拿来调位置", y: 600, moved: true)
        let latest = publish("保留的第二条", y: 220, moved: false)
        let lead = VoiceInput.AudioSegment(stream: stream, sentence: 3)
        let full = VoiceInput.AudioSegment(stream: stream, sentence: 4)
        session.voice.onHTTPStart?(lead, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(lead, true)
        session.voice.onHTTPResult?(lead, "把上面的气泡。")
        visible[0] = ReplyTarget(id: latest, centerY: 800, tone: .blue)
        session.voice.onHTTPStart?(full, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(full, true)
        session.voice.onHTTPResult?(full, "把上面的气泡关闭。")
        try check(visible.map(\.id) == [earlier], "A complete restatement uses the new utterance's visible positions")
        session.noteReplyAtSpeechStart()
        session.voice.onResult?("把这个字幕！")
        session.noteReplyAtSpeechStart()
        session.voice.onResult?("关闭上面的气泡")
        try check(visible.isEmpty && session.instruction.isEmpty, "A complete command with its verb first overrides the held noun")

        // Verify pendingHTTPPause cleanup: reply control followed by non-reply HTTP clause or discarded segment resumes immediately (0ms).
        let httpGate = session.beginDispatchGate(enabled: true)!
        session.phase = .thinking
        session.activeGoal = "浏览文档"
        _ = publish("测试气泡", y: 400, moved: false)
        let s1 = VoiceInput.AudioSegment(stream: stream, sentence: 10)
        let s2 = VoiceInput.AudioSegment(stream: stream, sentence: 11)
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onHTTPStart?(s1, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(s1, true)
        session.voice.onHTTPStart?(s2, DispatchTime.now().uptimeNanoseconds)
        try check(httpGate.isPaused, "HTTP overlap holds gate paused")
        session.voice.onHTTPResult?(s1, "关闭这个气泡")
        try check(httpGate.isPaused, "Gate stays paused while second HTTP segment is still recording")
        session.voice.onHTTPEnd?(s2, false)
        try check(!httpGate.isPaused, "Discarded second HTTP segment immediately clears pendingHTTPPause without 3.5s stall")

        _ = publish("测试气泡二", y: 400, moved: false)
        let s3 = VoiceInput.AudioSegment(stream: stream, sentence: 12)
        let s4 = VoiceInput.AudioSegment(stream: stream, sentence: 13)
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onHTTPStart?(s3, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(s3, true)
        session.voice.onHTTPStart?(s4, DispatchTime.now().uptimeNanoseconds)
        session.voice.onHTTPEnd?(s4, true)
        session.voice.onHTTPResult?(s3, "关闭这个气泡")
        try check(httpGate.isPaused, "Gate stays paused while second HTTP segment is uploading")
        session.voice.onHTTPResult?(s4, "哈哈")
        try check(!httpGate.isPaused, "Non-reply second HTTP result clears pendingHTTPPause and never deadlocks gate")
        session.phase = .idle
        print("PASS overlapping HTTP segments, onset target identity and desktop transition")
    }

    private static func verifySpeechOwnership(base: URL) throws {
        let command = "把这个字幕往左边挪一点"
        let session = Session(directory: base.appendingPathComponent("reply-approval"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline approval") })
        defer { session.tearDown() }
        session.listening = true
        session.phase = .confirming
        session.presentConversationalBubble("检查中。")
        let pending = ReviewCard(title: "确认", detail: "", reason: "", app: "", action: Action(kind: .click),
                                 point: nil, picture: nil, localOnly: true)
        session.pending = pending
        let gate = session.beginDispatchGate(enabled: true)!
        var count = 0
        session.onMoveReply = { _, _ in count += 1; return true }
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onPartial?(command)
        try check(gate.isHardPaused, "Real local acoustic callback pauses input during review")
        session.voice.onResult?(command)
        session.voice.onSpeechActivity?(false, DispatchTime.now().uptimeNanoseconds, .device)
        try check(!gate.isPaused && session.pending?.id == pending.id && count == 0,
                  "Reject movement during review without accepting the card or stranding the input gate")
        gate.pause()
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        session.voice.onPartial?(command)
        session.voice.onResult?(command)
        try check(gate.isHardPaused, "A bubble command cannot resume another owner's hard pause")
        gate.resume()
        try check(session.pauseForLocalSpeech(), "Deferred local gesture acquired the gate")
        session.voice.onPartial?(command)
        session.voice.onResult?(command)
        try check(!gate.isPaused && count == 0 && session.pending?.id == pending.id,
                  "A partial after mouse-up cannot strand a deferred pause when the reply is unavailable")
        try check(session.pauseForLocalSpeech(soft: true), "Soft local interruption")
        session.voice.onUncommittedPartial?("改成")
        try check(gate.isHardPaused, "Revised partial upgraded the local pause")
        session.voice.onResult?(command)
        try check(!gate.isPaused && count == 0 && session.pending?.id == pending.id,
                  "A revised final caption command settles only its own upgraded pause")
        for fragment in ["把这个字幕", "往左边挪一点"] {
            session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
            session.voice.onPartial?(fragment)
            session.voice.onResult?(fragment)
            session.voice.onSpeechActivity?(false, DispatchTime.now().uptimeNanoseconds, .device)
        }
        try check(!gate.isPaused && count == 0 && session.pending?.id == pending.id,
                  "A split caption control during approval releases only its own acoustic pause")
        let oldPause = gate.acquirePause(soft: true)!
        gate.resume()
        gate.softPause()
        gate.resume(ifMatching: oldPause)
        try check(gate.isSoftPaused, "Never release a later soft pause in the same generation")
        gate.resume()
        session.pending = nil
        session.phase = .thinking
        try check(session.pauseForLocalSpeech(soft: true), "Acquire a soft local pause for tint")
        let version = gate.generation
        session.voice.onUncommittedPartial?("把这个气泡换成")
        session.voice.onUncommittedPartial?("把这个气泡换成蓝色")
        try check(gate.isSoftPaused && version == gate.generation, "A local tint does not invalidate low-risk planning")
        session.voice.onResult?("把这个气泡换成蓝色")
        try check(!gate.isPaused, "Finish the color command before unfreezing")
        try check(session.pauseForLocalSpeech(soft: true), "Soft interruption for split color change")
        session.voice.onResult?("把这个气泡。")
        session.voice.onUncommittedPartial?("换成蓝色")
        try check(gate.isSoftPaused && version == gate.generation, "A split tint keeps the low-risk plan")
        session.voice.onResult?("换成蓝色")
        try check(!gate.isPaused, "Complete split color change")
        session.phase = .listening
        let onset = DispatchTime.now().uptimeNanoseconds
        session.voice.onSpeechActivity?(true, onset, .device)
        session.presentConversationalBubble("另一条。")
        session.voice.onSpeechActivity?(true, onset + 2_000_000_000, .provider)
        session.voice.onResult?(command)
        try check(count == 0 && !gate.isPaused, "A provider echo even two seconds later cannot retarget an utterance")
        var shown = true
        session.replyWasVisible = { _, _ in shown }
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        shown = false
        session.voice.onResult?(command)
        try check(count == 1, "Use visibility at onset across temporary input protection")
        session.voice.onSpeechActivity?(true, DispatchTime.now().uptimeNanoseconds, .device)
        shown = true
        session.voice.onResult?(command)
        try check(count == 1, "Do not move a reply that appeared mid-utterance")

        session.prefs.useWebRTCSpeechChannel = true
        let a = Timeline.Anchor()
        session.webrtc.onUtteranceStart?(a)
        let b = Timeline.Anchor()
        session.webrtc.onUtteranceStart?(b)
        session.webrtc.onUtterance?(command, b)
        try check(count == 2, "Audio-only route moves the original visible reply")
        session.dismissScreenReply()
        let oldBacklog = session.backlog
        session.webrtc.onUtterance?(command, a)
        try check(count == 2 && session.backlog == oldBacklog && session.bubbleReply.isEmpty,
                  "Old audio-only caption command cannot turn into a desktop request after dismissal")
        session.phase = .thinking
        session.activeGoal = "查看文档"
        session.presentConversationalBubble("正在检查。")
        for fragment in ["然后在对话框里面说", command] {
            let anchor = Timeline.Anchor()
            session.webrtc.onUtteranceStart?(anchor)
            session.webrtc.onUtterance?(fragment, anchor)
        }
        try check(count == 2 && session.backlog.last?.hasSuffix(command) == true,
                  "RTC dialog lead retains dictated words, including a complete bubble command")
        try verifyTurnBoundaries(base: base, command: command)
        print("PASS approval & gesture pause ownership, VAD, visibility, RTC ordering, missing speech and dictation")
    }

    private static func verifyTurnBoundaries(base: URL, command: String) throws {
        var pendingText = SpeechCommands()
        let now = Date()
        _ = pendingText.accept("输入", apps: [], now: now)
        try check(pendingText.hasActivePrefix(at: now.addingTimeInterval(11.99)) &&
                  !pendingText.hasActivePrefix(at: now.addingTimeInterval(12)),
                  "Caption control observes the same expiry as dictation")
        let session = Session(directory: base.appendingPathComponent("reply-epochs"), ephemeral: true, client: Stub(),
                              resolveProvider: { _ in throw Failure.failed("offline RTC") })
        defer { session.tearDown() }
        session.listening = true
        session.phase = .listening
        session.prefs.useWebRTCSpeechChannel = true
        session.presentConversationalBubble("上一轮。")
        var moves = 0
        session.onMoveReply = { _, _ in moves += 1; return true }
        let move = LiveDecision(kind: .answer, text: "调整", replyMove: .left)
        session.webrtc.onLiveSpeech?()
        session.webrtc.onModelSubtitle?("没有听清。")
        session.webrtc.onLiveSettled?()
        session.webrtc.onLiveSpeech?()
        try check(session.adjustReplyFromSpeech(command, decision: move) == true && moves == 1,
                  "An empty RTC turn cannot poison the next visible answer")
        session.webrtc.onLocalAcousticOnset?(DispatchTime.now().uptimeNanoseconds)
        session.presentConversationalBubble("刚出现的另一条。")
        session.webrtc.onLiveSpeech?()
        try check(session.adjustReplyFromSpeech(command, decision: move) == false && moves == 1,
                  "A late RTC speech-start binds the device onset only once")
        let older = Timeline.Anchor()
        session.webrtc.onUtteranceStart?(older)
        let newer = Timeline.Anchor()
        session.webrtc.onUtteranceStart?(newer)
        session.webrtc.onUtterance?("输入", newer)
        let priorQueue = session.backlog
        session.webrtc.onUtterance?(command, older)
        try check(moves == 1 && session.backlog == priorQueue, "An older control cannot become the new dictated payload")
        let payload = Timeline.Anchor()
        session.webrtc.onUtteranceStart?(payload)
        session.webrtc.onUtterance?(command, payload)
        // The idle session immediately dequeues the new goal, even if the offline provider fails.
        try check(moves == 1 && session.instruction == "输入" + command && session.lastUserUtterance == session.instruction,
                  "The actual later caption-like payload is still dictation")
    }

    private static func verifyAdaptiveBackdropTextRangeAndTrafficLights() throws {
        // 1. ReplyBackdrop adaptive contrast, median5 text resistance, hysteresis, TTL, force bypass, 1pt bleed, multi-display
        let backdrop = ReplyBackdrop()
        backdrop.observe {}
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 800)
        let secondary = CGRect(x: 1440, y: 0, width: 1440, height: 800)
        let probe = CGRect(x: 200, y: 200, width: 320, height: 96)
        let w = 320, h = 200

        // White page with dense black text strokes (dark strokes at y%4 == 0 and sparse vertical stems)
        var whitePageWithText = [UInt8](repeating: 245, count: w * h)
        for y in 0..<h {
            for x in 0..<w where y % 4 == 0 || (x % 8 == 0 && y % 2 == 0) {
                whitePageWithText[y * w + x] = 16
            }
        }
        backdrop.offer(whitePageWithText, width: w, height: h, display: primary, ticks: 1_000_000_000)
        try check(backdrop.tone(under: probe, previous: nil, now: 1_000_000_000) == .black,
                  "White page with dense black text must resolve to .black bubble")

        // Dark terminal with bright text strokes
        var darkTerminalWithText = [UInt8](repeating: 18, count: w * h)
        for y in 0..<h {
            for x in 0..<w where y % 4 == 0 || (x % 8 == 0 && y % 2 == 0) {
                darkTerminalWithText[y * w + x] = 240
            }
        }
        backdrop.offer(darkTerminalWithText, width: w, height: h, display: primary, ticks: 1_200_000_000)
        try check(backdrop.tone(under: probe, previous: nil, now: 1_200_000_000) == .white,
                  "Dark terminal with bright text must resolve to .white bubble")

        // Mid-gray 130...144 initial .automatic resolution (previous: nil -> .black, no .white pre-seed lock) & 116...144 hysteresis
        let midLightGray = [UInt8](repeating: 136, count: w * h)
        backdrop.offer(midLightGray, width: w, height: h, display: primary, ticks: 1_500_000_000)
        try check(backdrop.tone(under: probe, previous: nil, now: 1_500_000_000) == .black,
                  "Initial automatic resolution on mid-gray 136 must pick .black without .white pre-seed lock")
        try check(backdrop.tone(under: probe, previous: .white, now: 1_500_000_000) == .white,
                  "Mid-gray 116...144 hysteresis must keep prior .white")
        let midDarkGray = [UInt8](repeating: 122, count: w * h)
        backdrop.offer(midDarkGray, width: w, height: h, display: primary, ticks: 1_700_000_000)
        try check(backdrop.tone(under: probe, previous: nil, now: 1_700_000_000) == .white,
                  "Initial automatic resolution on mid-gray 122 must pick .white")
        try check(backdrop.tone(under: probe, previous: .black, now: 1_700_000_000) == .black,
                  "Mid-gray 116...144 hysteresis must keep prior .black")

        // needsRefresh(maxAge: 1.5s) and validFor (15s)
        try check(!backdrop.needsRefresh(for: probe, now: 3_199_999_999) &&
                  backdrop.needsRefresh(for: probe, now: 3_200_000_000),
                  "needsRefresh switches from false to true at 1.5s maxAge")
        try check(backdrop.tone(under: probe, previous: nil, now: 16_699_999_999) == .white &&
                  backdrop.tone(under: probe, previous: nil, now: 16_700_000_000) == nil,
                  "validFor expires strictly at 15s")

        // force: true bypasses 150ms minOfferInterval throttle
        let allDark = [UInt8](repeating: 12, count: w * h)
        let allBright = [UInt8](repeating: 245, count: w * h)
        backdrop.offer(allDark, width: w, height: h, display: primary, ticks: 20_000_000_000)
        try check(backdrop.tone(under: probe, previous: nil, now: 20_000_000_000) == .white, "Baseline dark")
        backdrop.offer(allBright, width: w, height: h, display: primary, ticks: 20_050_000_000, force: false)
        try check(backdrop.tone(under: probe, previous: nil, now: 20_050_000_000) == .white,
                  "Non-forced offer within 150ms must be throttled")
        backdrop.offer(allBright, width: w, height: h, display: primary, ticks: 20_050_000_001, force: true)
        try check(backdrop.tone(under: probe, previous: nil, now: 20_050_000_001) == .black,
                  "Forced offer within 150ms must bypass throttle immediately")

        // 1pt border-bleed weighted median (40x25 tiles on 1440x800 => tileW=36, tileH=32; cols 11..12, row 4 bright, surrounding dark)
        var bleedLuma = [UInt8](repeating: 12, count: w * h)
        for y in 32..<40 {
            for x in 88..<104 {
                bleedLuma[y * w + x] = 244
            }
        }
        backdrop.offer(bleedLuma, width: w, height: h, display: primary, ticks: 21_000_000_000, force: true)
        let bleedBubble = CGRect(x: 395, y: 127, width: 74, height: 34)
        try check(backdrop.tone(under: bleedBubble, previous: nil, now: 21_000_000_000) == .black,
                  "1pt border bleed into adjacent dark tiles must not override bright interior weighted median")

        // Multi-display isolation
        backdrop.offer(allDark, width: w, height: h, display: secondary, ticks: 21_000_000_010, force: true)
        try check(backdrop.tone(under: bleedBubble, previous: nil, now: 21_000_000_020) == .black &&
                  backdrop.tone(under: probe.offsetBy(dx: 1440, dy: 0), previous: nil, now: 21_000_000_020) == .white &&
                  backdrop.needsRefresh(for: CGRect(x: -500, y: 100, width: 200, height: 80), now: 21_000_000_020),
                  "Primary and secondary displays remain strictly isolated")

        // 2. ScreenCircle textRange: true corner containment across standard OCR text box sizes
        let canvas = CGRect(x: 0, y: 0, width: 1440, height: 900)
        for size in [CGSize(width: 48, height: 18), CGSize(width: 64, height: 14),
                     CGSize(width: 200, height: 40), CGSize(width: 500, height: 28)] {
            let box = CGRect(x: 300, y: 260, width: size.width, height: size.height)
            let textStroke = ScreenCircle.stroke(box, in: canvas, id: "ocr-\(Int(size.width))x\(Int(size.height))", textRange: true)
            let corners = [
                CGPoint(x: box.minX, y: box.minY),
                CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.minX, y: box.maxY),
                CGPoint(x: box.maxX, y: box.maxY)
            ]
            for corner in corners {
                try check(textStroke.path.contains(corner),
                          "ScreenCircle textRange stroke must contain corner \(corner) for box \(size)")
            }
        }

        // 3. ClickRequest explicit window traffic-light command vs protected content buttons
        let winBounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let trafficLightPt = CGPoint(x: 42, y: 20)
        for allowed in ["不，我的意思是让你点击那个红绿灯的那个黄色按钮",
                        "点左上角红绿灯第二个黄色按钮",
                        "click the yellow button in the top left"] {
            let ord = ClickRequest.ordinal(allowed)
            try check(!ord && !ClickRequest.invalidTarget(goal: allowed, ordinal: ord, point: trafficLightPt, bounds: winBounds, isWindowButton: true),
                      "Explicit traffic-light click must be allowed: \(allowed)")
        }
        for protected in ["点击左上角的返回按钮",
                          "点击左上角的黄色购买按钮",
                          "点击左上角的小红书按钮",
                          "点第一个黄色按钮",
                          "点红绿灯下面的第一个结果"] {
            let ord = ClickRequest.ordinal(protected)
            try check(ClickRequest.invalidTarget(goal: protected, ordinal: ord, point: trafficLightPt, bounds: winBounds, isWindowButton: true),
                      "Non-chrome / content button must stay protected from traffic-light clicks: \(protected)")
        }
        try check(ClickRequest.ordinal("点第一个黄色按钮") && ClickRequest.ordinal("点红绿灯下面的第一个结果"),
                  "Ordinal content selections stay ordinal-guarded")
    }
}
