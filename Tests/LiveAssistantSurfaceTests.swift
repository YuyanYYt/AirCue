import AppKit

@MainActor enum LiveAssistantSurfaceTests {
    private static func session(_ base: URL) -> Session {
        let s = Session(directory: base.appendingPathComponent(UUID().uuidString), ephemeral: true, client: Stub(),
                        resolveProvider: { _ in throw Failure.failed("offline only") })
        s.prefs.useWebRTCSpeechChannel = false
        s.listening = true
        s.phase = .idle
        return s
    }

    static func run(base: URL) async throws {
        try routing()
        try packetBoundaries()
        try circleContinuation(base)
        try tintContinuation(base)
        try replay(base)
        try ownership(base)
        try alternateInputs(base)
        try await marking()
        print("PASS independent assistant controls, blocked-thread replay, other transports and read-only circles")
    }

    private static func routing() throws {
        let blocked = TaskThread(mainObjective: "查找联系人", appBundle: "app", appName: "app", status: .awaitingBlocker,
                                 pendingIntent: PendingTaskIntent(appChannel: "app", appChannelBundle: "app",
                                     appChannelLocked: true, targetSpoken: nil, payload: nil, blocker: "你要找哪一位？"),
                                 lastTouchedAt: Date())
        func route(_ phrase: String) -> TaskContinuationMode {
            TaskThreadRouter.classify(utterance: phrase, activeThread: blocked, busy: false, apps: [], frontAppBundle: "app")
        }
        for text in ["为什么你是白色的，而不是黑色的", "为什么你的气泡是白色的", "我是叫你变色", "弹幕大一点吧", "你的气泡稍微大一点", "变大一点", "你的气泡能变成另外一个颜色吗",
                     "你的弹幕稍微变个颜色，变成黑色", "我喜欢你", "你能帮我干什么"] {
            try check(route(text) == .conversationalQA, "A new assistant request cannot authorize the old goal: \(text)")
        }
        for text in ["帮我圈一下 Codex", "帮我圈一下左侧那个 Codex"] {
            try check(route(text) != .confirmContinue, "Circle request routes to unified planner without authorizing old goal: \(text)")
        }
        for text in ["继续", "这个", "陈涛"] {
            try check(route(text) == .confirmContinue, "Preserve real answers: \(text)")
        }
        for blocker in ["文件大小是多少？", "文件大小超限，要改发链接吗？", "找到两个大小相同的文件，请问打开哪个？"] {
            blocked.pendingIntent?.blocker = blocker
            try check(route("变大一点") == .conversationalQA, "A file property is not a style choice")
        }
        try check(TaskThread.Style.edit(in: "按文件大小排序") == nil &&
                  TaskThread.Style.edit(in: "搜索蓝色书包") == nil &&
                  TaskThread.Style.edit(in: "在浏览器里搜索放大镜") == nil &&
                  TaskThread.Style.edit(in: "在聊天框里说把文字调大") == nil &&
                  TaskThread.Style.edit(in: "放大页面") == .size &&
                  TaskThread.Style.edit(in: "把文字改成黑色") == .tone, "Distinguish edits from attributes")
        blocked.pendingIntent?.blocker = "字号要大一点还是小一点？"
        try check(route("大一点") == .confirmContinue && route("你的气泡大一点") == .conversationalQA,
                  "A font choice and a named reply cannot take each other's slots")
        for q in ["请确认文字要放大还是缩小。", "字号要大一点，还是小一点？", "你想把字体调到多大？"] {
            blocked.pendingIntent?.blocker = q
            try check(route("大一点") == .confirmContinue, "A style choice survives punctuation \(q)")
        }
        blocked.pendingIntent?.blocker = "文字要放大还是缩小？"
        try check(route("放大一点") == .confirmContinue, "Respect a real zoom question")
        blocked.pendingIntent?.blocker = "图形要改成什么颜色？"
        try check(route("换成蓝色") != .conversationalQA, "Preserve a real style correction")
        blocked.pendingIntent?.blocker = "图形要改成红色还是蓝色？"
        try check(route("换成蓝色") != .conversationalQA, "An external color can be outside the bubble palette")
        for text in ["请问为什么你的气泡是白色的？", "为什么你的气泡是白的", "你的气泡为什么是白色的？",
                     "为什么你现在的气泡是白色的", "为什么你的气泡一直都是白色的"] {
            try check(AssistantSurface.request(text) == .conversation && !ReplyControl.needsClarification(text), "Appearance question \(text)")
        }
        for text in ["你都能帮我干什么", "请问你还有哪些功能", "你能帮我干什么", "你是谁"] {
            try check(AssistantSurface.request(text) == .conversation && Session.isPureSelfOrDefinitionalQA(text),
                      "Capability/self question \(text)")
        }
        for liveQ in ["今天金价多少钱？", "明天天气怎么样？", "左上角这个红绿灯能点吗？"] {
            try check(!Session.isPureSelfOrDefinitionalQA(liveQ),
                      "Live-lookup or screen-inspection question must remain allowed to use tools: \(liveQ)")
        }
        try check(Session.decodeSurfaceConversationReply("```json\n{\"text\":\"默认按背景自动配色。\"}\n```") == "默认按背景自动配色。",
                  "Surface conversation decodes fenced JSON cleanly")
        try check(Session.decodeSurfaceConversationReply(#"{"kind":"answer_user","text":"我可以帮你操作应用和回答问题。"}"#) == "我可以帮你操作应用和回答问题。",
                  "Surface conversation decodes answer_user JSON with kind key cleanly")
        try check(Session.decodeSurfaceConversationReply("自动配色会按气泡下方的背景亮度切换黑白。") == "自动配色会按气泡下方的背景亮度切换黑白。",
                  "Surface conversation accepts plain sanitized prose without throwing")
        try check(Session.decodeSurfaceConversationReply(#"{"kind":"answer_user","text":"改黑","reply_action":"black"}"#) == nil &&
                  Session.decodeSurfaceConversationReply(#"{"kind":"delegate_task","goal":"打开设置"}"#) == nil &&
                  Session.decodeSurfaceConversationReply("验证码是 482910") == nil,
                  "Surface conversation rejects reply-control hijack, task delegation, and sensitive payloads")
        try check(ReplyControl.local("我是叫你变成黑色", continuing: false)?.action == .black &&
                  ReplyControl.needsClarification("我是叫你变色的"), "An explicit color and a missing one stay local")
        try check(AssistantSurface.draft("") == "圈出" && AssistantSurface.draft("退款的期限") == "圈出退款的期限" &&
                  AssistantSurface.draft("圈出产品名") == "圈出产品名", "Reuse the input and retain what was typed")
        try check(AssistantSurface.request("帮我圈一下") == nil, "Circle requests flow to unified planner without .circleLead hijack")
        for text in ["为什么网页是白色的", "为什么你打开的网页是白色的", "输入为什么你的气泡是白色的",
                     "在聊天框里说帮我圈一下 Codex", "在对话框中说帮我圈一下 Codex", "在输入框里写，帮我圈一下 Codex",
                     "在聊天框里说我是叫你变色", "把视频里的弹幕放大", "把网页放大", "调大播放器的字幕", "把这个输入框变大一点", "气泡图放大一点",
                     "把你的气泡调大然后点保存", "你先不要把这段圈出来", "在对话框里面说帮我圈一下Codex",
                     "把这句话发给小王：帮我圈一下 Codex", "点击这个圈选按钮", "点一下圈选按钮", "在备忘录里写下帮我圈一下Codex", "播放视频，之后圈出字幕中提到的城市",
                     "切换到浏览器然后圈出日期", "打开 Codex，然后帮我圈一下", "字幕大小设置在哪里", "把弹幕调大然后点保存",
                     "搜索气泡水", "输入“你的气泡稍微大一点”", "关闭视频字幕", "点圈选按钮", "帮我画朵花吧",
                     "把这张照片圈出来然后点击保存", "先圈一下再点确认", "圈出目标并点击确认", "在画布上画一个圆"] {
            try check(!AssistantSurface.isIndependent(text), "Explicit desktop task must remain available: \(text)")
        }
        for text in ["圈出退款金额那一行", "帮我圈出发票号这一项", "圈出最贵的那个", "帮我圈一下，输入框里的日期", "圈出左侧，搜索框里的 Codex", "圈出，点击率最高的一天",
                     "按钮上的字帮我圈一下", "把窗口中输入框圈出来", "圈出退款之后发送邮件的截止日", "把输入框圈一下", "将复制按钮圈住", "把搜索框圈出来", "把识别码圈出来", "把文中区别那段圈起来",
                     "圈出退款后发送邮件的截止日", "圈出登录后点击确认需要的数字", "帮我圈下最晚交货时间", "圈出“点击这里”按钮", "圈出“再点击下一步”", "请帮我圈一下右侧的链接", "在文中圈出退款的最后期限", "把这段文字圈一下", "把这个标题圈起来", "帮我圈一下左侧那个 Codex"] {
            try check(AssistantSurface.request(text) == nil, "Circle target flows to unified planner: \(text)")
        }
        for text in ["请你帮我把你的气泡调大一点", "把你这个气泡调大一点", "把回复气泡的字号调大", "再调大"] {
            try check(ReplyControl.local(text, continuing: false)?.action == .larger, "Size variations")
        }
        try check(ReplyControl.local("把刚才的气泡变黑", continuing: false)?.action == .black &&
                  ReplyControl.local("你能不能把你的气泡调大一点？", continuing: false)?.action == .larger, "Own reply controls stay local")
        for text in ["不要把你的气泡变黑", "把你的气泡调小了吗？", "输入气泡缩小一点", "气泡大一点然后点保存"] {
            try check(ReplyControl.local(text, continuing: true) == nil, "Mention is not a direct control: \(text)")
        }
        let combinedMoveSize = LiveDecision.decode(#"{"text":"调整","reply_action":"smaller","reply_move":"right"}"#, function: "answer_user")
        try check(LiveDecision.decode(#"{"text":"调整","reply_action":"larger"}"#, function: "answer_user")?.replyAction == .larger &&
                  combinedMoveSize?.replyAction == .smaller && combinedMoveSize?.replyMove == .right &&
                  LiveDecision.decode(#"{"text":"调整","reply_action":"dismiss","reply_move":"right"}"#, function: "answer_user") == nil &&
                  LiveDecision.decode(#"{"text":"调整","reply_anchor":"top_left","reply_move":"right"}"#, function: "answer_user") == nil &&
                  LiveDecision.decode(#"{"text":"调整","reply_action":"smaller","reply_target":1}"#, function: "answer_user") == nil,
                  "Structured reply controls allow non-dismiss move+style while rejecting dismiss combos, move+anchor, and wrong types")
    }

    private static func packetBoundaries() throws {
        var split = TranscriptCursor()
        for text in ["Codex，帮我圈", "Codex，帮我圈一"] {
            try check(split.update(.init(text: text, parts: [], last: false)).isEmpty, "The noun is not a launch request")
        }
        let complete = "Codex，帮我圈一下"
        try check(split.update(.init(text: complete, parts: [], last: true)) == [complete], "Preserve the full circle phrase")
        var parts = TranscriptCursor()
        let event = SpeechPacket(text: complete, parts: [.init(text: "Codex，", start: 0, end: 50, final: true)], last: true)
        try check(parts.update(event) == [complete], "Provider-finalized subparts cannot turn the target into a command")
        var unresolved = TranscriptCursor()
        for text in ["Codex，帮我", "Codex，帮我把"] {
            try check(unresolved.update(.init(text: text, parts: [], last: false)).isEmpty,
                      "A courtesy fragment following a bare noun is not an action")
        }
        let ask = "Codex，帮我把它圈起来"
        try check(unresolved.update(.init(text: ask, parts: [], last: true)) == [ask], "Keep a later predicate with its noun")
        var ark = TranscriptCursor()
        let first = SpeechPart(text: "Codex，", start: 0, end: 30, final: true)
        let second = SpeechPart(text: "帮我圈一下", start: 35, end: 70, final: true)
        let partial = SpeechPacket(text: "Codex，帮我", parts: [first], last: false)
        let joined = SpeechPacket(text: complete, parts: [first,second], last: false)
        try check(ark.update(partial).isEmpty && ark.update(joined) == [complete] && ark.update(joined).isEmpty,
                  "Merge definite parts once during an open Ark stream")
        var one = TranscriptCursor()
        let phrase = "帮我圈一下左侧那个 Codex"
        let ready = SpeechPacket(text: phrase, parts: [.init(text: phrase,start: 0,end: 80,final: true)],last: false)
        try check(one.update(ready) == [phrase] && one.update(ready).isEmpty, "No extra wait for a definite utterance")
        for (prefix, tail) in [("帮我圈一下左侧那个 ", "Codex"), ("圈出左侧的 ", "Codex"),
                               ("为什么你是白色的，", "而不是黑色的")] {
            var split = TranscriptCursor()
            let packet = SpeechPacket(text: prefix + tail,
                parts: [.init(text: prefix, start: 0, end: 20, final: true),
                        .init(text: tail, start: 21, end: 55, final: true)], last: false)
            try check(split.update(packet) == [prefix + tail] && split.update(packet).isEmpty, "Keep related confirmed parts together \(prefix)")
        }
        for (head, rest) in [("我是叫你", "变色"), ("我喜欢", "你"), ("为什么你是白色的，","而不是黑色的")] {
            let a = SpeechPart(text: head, start: 0, end: 18, final: true)
            let b = SpeechPart(text: rest, start: 18, end: 40, final: true)
            let end = SpeechPacket(text: head + rest, parts: [a, b], last: false)
            var same = TranscriptCursor(), next = TranscriptCursor()
            var streamed = TranscriptCursor()
            try check(streamed.update(.init(text: head, parts: [a], last: false)).isEmpty, "Do not dispatch a pending head")
            for i in 1..<rest.count {
                let fragment = String(rest.prefix(i))
                let tentative = SpeechPart(text: fragment, start: 18, end: 38, final: false)
                try check(streamed.update(.init(text: head + fragment, parts: [a, tentative], last: false)).isEmpty,
                          "Intervening unconfirmed tokens cannot release an assistant prefix")
            }
            try check(streamed.update(end) == [head + rest], "Deliver the complete request once")
            try check(same.update(end) == [head + rest] &&
                      next.update(.init(text: head, parts: [a], last: false)).isEmpty && next.update(end) == [head + rest],
                      "A partial assistant phrase cannot confirm a blocked task \(head)")
        }
        var question = TranscriptCursor()
        let why = SpeechPart(text: "为什么你是白色的", start: 0, end: 40, final: true)
        let contrast = SpeechPart(text: "而不是黑色的", start: 40, end: 80, final: true)
        try check(question.update(.init(text: why.text, parts: [why], last: false)) == [why.text] &&
                  question.update(.init(text: why.text + contrast.text, parts: [why, contrast], last: false)).isEmpty &&
                  question.update(.init(text: why.text + contrast.text, parts: [], last: true)).isEmpty,
                  "An immediate answer does not authorize the later comparison")
        var urgent = TranscriptCursor()
        let hanging = SpeechPart(text: "我是叫你", start: 0, end: 40, final: true)
        try check(urgent.update(.init(text: hanging.text + "停下", parts: [hanging], last: false)).isEmpty &&
                  urgent.livePartial == "停下", "A stop does not authorize the dangling head")
        for suffix in ["打开计算器", "清除标注", "往下滑", "点击继续按钮"] {
            var different = TranscriptCursor()
            let full = phrase + "。"
            let event = SpeechPacket(text: full + suffix, parts: [.init(text: full, start: 0, end: 20, final: true),
                .init(text: suffix, start: 20, end: 60, final: true)], last: false)
            try check(different.update(event) == [full, suffix], "Preserve independent confirmed instruction \(suffix)")
        }
        for partials in [["Codex，帮我画", "Codex，帮我画个"], ["Codex，帮我在", "Codex，帮我在左"]] {
            var delayed = TranscriptCursor()
            for t in partials {
                try check(delayed.update(.init(text: t, parts: [], last: false)).isEmpty, "A noun needs a predicate \(t)")
            }
        }
        var stop = TranscriptCursor()
        let stopPacket = SpeechPacket(text: "帮我圈一下左侧那个，停下",
                                      parts: [.init(text: "帮我圈一下左侧那个，", start: 0, end: 20, final: true)], last: false)
        _ = stop.update(stopPacket)
        try check(stop.livePartial == "停下", "Do not hold a stop behind a circle")
        var independent = TranscriptCursor()
        try check(independent.update(.init(text: "Codex",parts: [],last: true)) == ["Codex"],
                  "A standalone app name remains available")
        let app = AppTarget(id: "test.catalog", name: "星册", path: URL(fileURLWithPath: "/Catalog.app"))
        for raw in ["打开星册，然后帮我圈一下左侧那个按钮", "打开星册，帮我圈一下左侧那个按钮"] {
            var parser = SpeechCommands()
            let segments = parser.accept(raw, apps: [app])
            try check(segments == ["打开星册", "帮我圈一下左侧那个按钮"] &&
                      AssistantSurface.isCircle(segments.last ?? ""), "The launch does not own the circle target")
        }
        for tail in ["你的气泡稍微大一点", "为什么你的气泡是白色的", "我喜欢你", "帮我圈出最后的金额"] {
            var parser = SpeechCommands()
            let phrase = "打开星册，然后" + tail
            let typed = parser.splitLaunch(phrase, app: app)
            try check(typed?.0 == "打开星册" && typed?.1 == tail && parser.accept(phrase, apps: [app]) == ["打开星册", tail],
                      "Typed and spoken continuations agree \(tail)")
        }
        var launch = TranscriptCursor()
        _ = launch.update(.init(text: "打开 Codex，然后帮我", parts: [], last: false), speedProfile: .standard)
        let early = launch.update(.init(text: "打开 Codex，然后帮我圈", parts: [], last: false), speedProfile: .standard)
        try check(early == ["打开 Codex"], "Preserve explicit early launch timing (standard) \(early)")
        var turboLaunch = TranscriptCursor()
        try check(turboLaunch.update(.init(text: "打开 Codex，然后帮我", parts: [], last: false)) == ["打开 Codex"],
                  "ultraFast 1-hit early launch timing")
    }

    private static func circleContinuation(_ base: URL) throws {
        let s = session(base)
        defer { s.tearDown() }
        s.configured = false
        for word in ["请继续", "撤销上一步", "返回上一页", "放大页面", "把网页放大", "在浏览器里搜索 Swift", "按回车",
                     "打开 Codex，然后帮我圈一下左侧那个按钮", "恢复刚才的任务", "进度怎么样", "继续", "清除标注", "退出引导模式", "只标不点", "点击保存按钮", "往下滑"] {
            let request = LiveRequest(epoch: 1, utterance: word,
                decision: .init(kind: word == "恢复刚才的任务" ? .resume : (word == "进度怎么样" ? .status : .delegate), text: word), callID: nil, anchor: .init())
            try check(!s.handleLiveSurface(request), "Explicit desktop command never hijacked by surface handler: \(word)")
        }
        // Circle LiveRequests also bypass handleLiveSurface so they flow to the unified planner
        for circlePhrase in ["帮我圈一下", "圈出左侧那个 Codex", "圈出今天天气的温度信息"] {
            let request = LiveRequest(epoch: 2, utterance: circlePhrase,
                decision: .init(kind: .delegate, text: circlePhrase), callID: nil, anchor: .init())
            try check(!s.handleLiveSurface(request), "Circle request bypasses handleLiveSurface: \(circlePhrase)")
        }
    }

    private static func tintContinuation(_ base: URL) throws {
        for prompt in ["我是叫你变色", "你的弹幕稍微变个颜色，"] {
            let s = session(base)
            defer { s.tearDown() }
            let goal = "给图形换颜色"
            _ = s.workingMemory.routeUtterance(goal, busy: false, apps: [], frontAppBundle: "test.app", frontAppName: "test")
            s.workingMemory.recordTurn(goal: goal, appName: "test", appBundle: "test.app", delivered: [],
                state: .question, outcome: "图形要改成红色还是黑色？", inAppEffects: 0, rawUtterance: goal)
            s.presentConversationalBubble("已有回复")
            var tones: [ReplyTone] = []
            s.onTintReply = { _, tone in tones.append(tone); return true }
            try check(s.adjustReplyFromSpeech("变成黑色", typed: true) == nil, "An actual app color selection is still available")
            s.voice.onResult?(prompt)
            s.voice.onResult?("变成黑色")
            try check(tones == [.black] && s.instruction.isEmpty && s.backlog.isEmpty,
                      "The newer bubble question owns the complete color reply")
        }
    }

    private static func replay(_ base: URL) throws {
        let s = session(base)
        defer { s.tearDown() }
        s.presentConversationalBubble("能听到。", autoFadeAfter: 4)
        let original = s.replyRevision
        var scales = [Int]()
        var tints = [ReplyTone]()
        s.onResizeReply = { id, delta in
            guard id == original else { return false }
            scales.append(delta)
            return scales.count != 3
        }
        s.onTintReply = { id, color in tints.append(color); return id == original }
        func hear(_ text: String) throws {
            s.noteReplyAtSpeechStart()
            s.voice.onResult?(text)
            try check(s.instruction.isEmpty && s.backlog.isEmpty && !s.busy && s.listening &&
                      s.activeGoal.isEmpty && s.workingMemory.activeThread == nil,
                      "No desktop task, steer or blocker: \(text) instruction=\(s.instruction) task=\(s.activeGoal) busy=\(s.busy) listening=\(s.listening) queue=\(s.backlog)")
        }
        s.configured = true
        try hear("嗯")
        try hear("这个")
        try hear("弹幕大一点吧")
        try hear("你的气泡稍微大一点")
        try hear("变大一点")
        try check(scales == [1, 1, 1], "Every size request reaches exactly one local resize even at the limit")
        try hear("你的气泡能变成另外一个颜色吗")
        try check(s.bubbleReply == "能听到。" && s.replyRevision == original && tints.isEmpty, "Question keeps target intact")
        try hear("你的弹幕稍微变个颜色，变成黑色")
        try hear("你的气泡")
        try hear("稍微小一点")
        try hear("把气泡换成蓝色")
        try check(scales.last == -1 && tints == [.black, .blue], "Replayed tints and segmented size")
        try hear("为什么你是白色的，而不是黑色的")
        try hear("为什么你的气泡是白色的")
        try hear("你的气泡为什么是白色的？")
        try hear("我是叫你变色")
        try check(tints == [.black, .blue] && s.replyRevision == original, "No forced black for a why-question")
        try hear("黑色")
        try check(tints == [.black, .blue, .black], "An explicit choice applies to the same bubble")
        try hear("我是叫你变色的")
        try hear("自动配色")
        try check(tints == [.black, .blue, .black, .automatic], "Accept the exact suggested wording")
        try hear("我是叫你变色")
        s.dismissScreenReply(manual: true)
        s.presentConversationalBubble("下一条")
        try hear("蓝色")
        try check(tints == [.black, .blue, .black, .automatic], "A new bubble cannot inherit an old choice")
        s.clearScreenReplies()
        try hear("你的气泡稍微大一点")
        try hear("变大一点")
        try check(scales.count == 4, "No target cannot delegate or resize a new bubble")
        s.configured = false
        try hear("我喜欢你")
        s.phase = .executing
        s.submitCircle("执行中不应启动圈选")
        try check(!s.canCircle && s.activeGoal.isEmpty && s.backlog.isEmpty && s.hudBanner == "当前操作尚未结束，无法圈选。",
                  "submitCircle must enforce canCircle guard")
        s.phase = .idle
        try check(AssistantSurface.startsDesktopCommand("帮我打开设置") &&
                  AssistantSurface.startsDesktopCommand("向下滚动") &&
                  !AssistantSurface.startsDesktopCommand("打开设置按钮"), "Distinguish pivot from a label")
        s.phase = .thinking
        s.activeGoal = "阅读文档"
        s.presentConversationalBubble("正在阅读。")
        s.voice.onResult?("你的气泡稍微大一点")
        try check(s.busy && s.activeGoal == "阅读文档" && s.backlog.isEmpty, "A bubble control never cancels an active task")
        s.voice.onResult?("然后在对话框里面说")
        s.voice.onResult?("你的气泡稍微大一点")
        try check(s.backlog.last?.hasSuffix("你的气泡稍微大一点") == true, "The payload belongs to the dialog lead-in")
    }

    private static func ownership(_ base: URL) throws {
        let s = session(base)
        defer { s.tearDown() }
        s.presentConversationalBubble("第一条", autoFadeAfter: 4)
        let a = s.replyRevision
        s.onKeepReply = { $0 == a }
        s.presentConversationalBubble("第二条", autoFadeAfter: 4)
        let b = s.replyRevision
        var visible = [ReplyTarget(id: b, centerY: 100, tone: .white), ReplyTarget(id: a, centerY: 300, tone: .white)]
        s.replyTargets = { _ in visible }
        var ids = [UInt64]()
        s.onResizeReply = { id, _ in ids.append(id); return true }
        s.onTintReply = { id, _ in ids.append(id); return true }
        try check(s.adjustReplyFromSpeech("白色气泡大一点") == false && ids.isEmpty, "Do not guess between two white replies")
        s.voice.onResult?("上面那个气泡稍微大一点")
        s.voice.onResult?("再大一点")
        s.voice.onResult?("变成黑色")
        try check(ids == [a, a, a], "Size and colour keep targeting the earlier panel")
        s.noteReplyAtSpeechStart()
        s.dismissScreenReply(ifShowing: a)
        visible.removeLast()
        s.voice.onResult?("再大一点")
        s.voice.onResult?("再小点")
        try check(ids == [a, a, a] && s.instruction.isEmpty, "Disappeared target cannot redirect to B or the desktop")
        s.voice.onResult?("这个气泡调小一点")
        try check(ids.last == b, "Explicitly naming the current bubble selects B")
    }

    private static func alternateInputs(_ base: URL) throws {
        let s = session(base)
        defer { s.tearDown() }
        s.presentConversationalBubble("回答", autoFadeAfter: 4)
        let id = s.replyRevision
        var events = [Int]()
        s.onResizeReply = { revision, step in
            guard revision == id else { return false }
            events.append(step)
            return true
        }
        let first = VoiceInput.AudioSegment(stream: UUID(), sentence: 1)
        s.voice.onHTTPStart?(first, DispatchTime.now().uptimeNanoseconds)
        s.voice.onHTTPEnd?(first, true)
        s.voice.onHTTPResult?(first, "弹幕大一点吧")
        s.prefs.useWebRTCSpeechChannel = true
        let anchor = Timeline.Anchor()
        s.webrtc.onUtteranceStart?(anchor)
        s.webrtc.onUtterance?("变小一点", anchor)
        try check(events == [1, -1], "HTTP and audio-only RTC do not dispatch desktop tasks")
        for kind in [LiveDecision.Kind.click, .perform, .delegate, .steer] {
            let request = LiveRequest(epoch: 1, utterance: "你的气泡稍微大一点",
                decision: LiveDecision(kind: kind, text: "错误的桌面操作"), callID: nil, anchor: .init())
            s.noteReplyAtSpeechStart()
            try check(s.handleLiveSurface(request), "Misrouted Live decision: \(kind)")
        }
        try check(events == [1, -1, 1, 1, 1, 1], "Exactly one local effect for each misrouted Live command")
        var tintCount = 0
        s.onTintReply = { _, _ in tintCount += 1; return true }
        let question = LiveRequest(epoch: 2, utterance: "你的气泡能变成黑色吗", decision: .init(kind: .answer, text: "改色", replyAction: .black),
                                   callID: nil, anchor: .init())
        try check(s.handleLiveSurface(question) && tintCount == 0, "A capability question does not authorize a tint")
        try check(s.adjustReplyFromSpeech("把视频里的弹幕放大", decision: .init(kind: .answer, text: "放大", replyAction: .larger)) == false &&
                  events.count == 6, "A model field cannot authorize a bubble effect for a video")
        let old = Timeline.Anchor()
        s.webrtc.onUtteranceStart?(old)
        let new = Timeline.Anchor()
        s.webrtc.onUtteranceStart?(new)
        s.webrtc.onUtterance?("为什么你的气泡是白色的", new)
        s.webrtc.onUtterance?("我喜欢你", old)
        s.webrtc.onUtterance?("变成黑色", old)
        try check(s.lastUserUtterance == "为什么你的气泡是白色的", "A stale RTC result cannot supersede a newer assistant surface utterance")
        s.instruction = "气泡小一点"
        s.start()
        s.phase = .thinking
        s.activeGoal = "测试旧任务"
        s.steerFromLauncher("气泡大一点")
        try check(events.suffix(2) == [-1, 1] && s.activeGoal == "测试旧任务" && s.listening && s.busy,
                  "Typed controls precede endListening or replacing a job")
        s.voice.onResult?("你的气泡")
        try check(s.webrtc.isReplyCorrection?("换成黑色") == true &&
                  s.webrtc.isReplyCorrection?("换成第二个文件") == false, "RTC partial protects only an actual bubble correction")
        s.voice.onResult?("换成黑色")
        s.activeGoal = "在对话框里输入"
        for payload in ["我喜欢你", "气泡小一点", "圈出有效期"] {
            let incoming = LiveRequest(epoch: 3, utterance: payload,
                decision: .init(kind: .delegate, text: "在对话框里输入" + payload), callID: nil, anchor: .init())
            try check(!s.handleLiveSurface(incoming), "Honor a real dialog input lead-in")
        }
        // Harmony with V6.2 .conversationalQA: appearance and capability questions never execute desktop clicks/activates
        // and deliver clean adaptive replies via LiveDecision(.answer) without mutating workingMemory.
        s.activeGoal = ""
        s.phase = .idle
        for qaText in ["为什么你的气泡是白色的", "你能帮我干什么"] {
            let liveQA = LiveRequest(
                epoch: 4,
                utterance: qaText,
                decision: LiveDecision(kind: .answer, text: "我会根据背景自动调节配色并协助完成桌面任务。"),
                callID: nil,
                anchor: .init()
            )
            try check(s.handleLiveSurface(liveQA) &&
                      s.activeGoal.isEmpty &&
                      s.workingMemory.activeThread == nil &&
                      s.bubbleReply == "我会根据背景自动调节配色并协助完成桌面任务。",
                      "Appearance/capability QA \(qaText) displays clean reply bubble with zero desktop actions or thread pollution")
        }
    }

    private struct MarkPlanner: ActionPlanner {
        let reply: Action
        func plan(provider: Provider, goal: String, frame: Observation, history: [String], apps: [String]) async throws -> Action {
            try check(provider.preferences.guideMode && history.isEmpty && apps.isEmpty && !goal.contains("用户确认继续"),
                      "Never reuse old task prompts for circle-only intents")
            return reply
        }
    }

    private static func marking() async throws {
        var p = Preferences()
        p.providers = [.init(id: "test", name: "Test", baseURL: "https://test.example/v1", model: "vision-fixture")]
        p.activeProviderID = "test"
        p.guideMode = true
        var textOnly = p
        textOnly.providers[0].model = "deepseek-chat"
        try check(!ScreenLocator.supports(textOnly) && [textOnly, p].first(where: ScreenLocator.supports) == p,
                  "A configured visual alternative can precede an incompatible text model")
        let provider = try Provider(p, token: "offline-test")
        let frame = try Practice().render()
        for bad in [Kind.click, .key, .shell, .done, .ask] {
            let planner = MarkPlanner(reply: Action(kind: bad))
            do {
                _ = try await ScreenLocator.locate("帮我圈一下左侧那个 Codex", in: frame, provider: provider, planner: planner)
                throw Failure.failed("Unexpected accepted action \(bad)")
            } catch is DiveError {}
        }
        let raw = #"{"kind":"object","box":[12,15,40,22]}"#
        if case .object(let normalized) = try ScreenLocator.decode(raw, frame: frame) {
            try check(abs(normalized.width - frame.bounds.width * 40 / CGFloat(frame.picture.image.width)) < 0.01,
                      "Use native image pixel coordinates exactly once")
        } else { throw Failure.failed("Expected an object") }
        let screen = CGRect(x: -1440, y: 80, width: 1440, height: 900)
        let a = VisualSearch.Line(value: "2027年6月15日", rect: CGRect(x: -1220, y: 150, width: 125, height: 18), confidence: 1)
        let b = VisualSearch.Line(value: "2027年6月18日", rect: CGRect(x: -1220, y: 180, width: 125, height: 18), confidence: 1)
        let match = ScreenLocator.Selection.text([.init(text: "2027 年 6 月 15 日")])
        let items = try ScreenLocator.marks(match, lines: [b, a], in: screen)
        try check(items.count == 1 && items[0].rect == a.rect && items[0].shape == .circle &&
                  items[0].textRange && items[0].label.isEmpty, "Preserve actual display coordinates and no label over nearby text")
        try rejects("Ambiguous equal date") { _ = try ScreenLocator.marks(match, lines: [a, a], in: screen) }
        try rejects("No matching date") { _ = try ScreenLocator.marks(match, lines: [b], in: screen) }
        let expectedLine = ScreenLocator.Selection.text([.init(text: "2027年6月15日", line: "退款截止日期为2027年6月15日")])
        try rejects("Even a unique OCR match needs context") { _ = try ScreenLocator.marks(expectedLine, lines: [a], in: screen) }
        let left = VisualSearch.Line(value: "Codex", rect: CGRect(x: -1420, y: 160, width: 65, height: 20), confidence: 1)
        let right = VisualSearch.Line(value: "Codex", rect: CGRect(x: -190, y: 160, width: 65, height: 20), confidence: 1)
        let codex = ScreenLocator.Selection.text([.init(text: "Codex", line: "Codex")])
        let side = try ScreenLocator.marks(codex, lines: [right, left], in: screen, request: "帮我圈一下左侧那个 Codex")
        try check(side.first?.rect == left.rect, "The left occurrence is independent of OCR order")
        try rejects("A missing left label never points at the right duplicate") {
            _ = try ScreenLocator.marks(codex, lines: [right], in: screen, request: "左边的 Codex")
        }
        try rejects("An icon cannot be drawn on the wrong side") {
            _ = try ScreenLocator.marks(.object(right.rect), lines: [], in: screen, request: "圈出左侧那个图标")
        }
        try rejects("The realtime annotation must agree with its OCR label") {
            _ = try ScreenLocator.marks(.text([.init(text: right.value, proposal: left.rect)]), lines: [right], in: screen)
        }
        let word = VisualSearch.Line(value: "左侧", rect: right.rect, confidence: 1)
        let quoted = try ScreenLocator.marks(.text([.init(text: word.value,side: .right)]),
                                             lines: [word], in: screen, request: "圈出“左侧”这两个字")
        let relative = try ScreenLocator.marks(codex, lines: [right], in: screen, request: "圈出标题下方文字")
        try check(quoted.first?.rect == right.rect && relative.first?.rect == right.rect, "Relative or quoted location words")
        let boxed = try ScreenLocator.decode(#"{"kind":"text","quotes":[{"text":"Codex","line":"Codex","side":"right"}]}"#, frame: frame)
        let found = try ScreenLocator.marks(boxed, lines: [left, right], in: screen)
        try check(found.first?.rect == right.rect, "Use a validated model position")
        let two = try ScreenLocator.marks(.text([.init(text: a.value), .init(text: b.value)]), lines: [b,a], in: screen)
        try check(two.count == 2 && two.map(\.contextRect) == [a.rect, b.rect], "Verify both lines separately")
        try rejects("Reject a false icon overlapping just the start of a line") {
            _ = try ScreenLocator.marks(.object(CGRect(x: -1220,y: 150,width: 21,height: 17)),lines: [a],in: screen)
        }
        let icon = try ScreenLocator.marks(.object(left.rect), lines: [], in: screen)
        try check(icon.count == 1 && !icon[0].textRange, "A confirmed icon-only page still works")
        try rejects("No decimal drift") {
            _ = try ScreenLocator.marks(.text([.init(text: "125")]),
                lines: [.init(value: "1.25", rect: b.rect, confidence: 1)], in: screen)
        }
        for raw in [#"{"kind":"click","x":20,"y":30}"#, #"{"kind":"text","quotes":[]}"#,
                    #"{"kind":"object","box":[3,-5,20,10]}"#, #"{"kind":"object","box":[true,5,20,10]}"#,
                    #"{"kind":"text","quotes":[{"text":"A"}],"command":"test"}"#] {
            try rejects("Malformed selections cannot turn into actions") { _ = try ScreenLocator.decode(raw, frame: frame) }
        }
        let mark = AnnotationItem(rect: CGRect(x: frame.bounds.minX + 30, y: frame.bounds.minY + 30, width: 40, height: 20), shape: .circle)
        try check(ScreenLocator.stillVisible([mark], before: frame, after: frame.picture.image), "Same image is stable")
        let ctx = CGContext(data: nil, width: frame.picture.image.width, height: frame.picture.image.height, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
        try check(!ScreenLocator.stillVisible([mark], before: frame, after: ctx.makeImage()!), "Changed text area cannot receive a stale circle")
    }
}
