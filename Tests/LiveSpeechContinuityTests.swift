import Foundation

enum LiveSpeechContinuityTests {
    @MainActor static func run() async throws {
        let catalog = [
            AppTarget(id: "test.catalog", name: "星册", path: URL(fileURLWithPath: "/Catalog.app")),
            AppTarget(id: "test.paint", name: "云画", path: URL(fileURLWithPath: "/Paint.app"))
        ]
        // Verify visual/screen questions route to `.normal` (ULB visual arbiter),
        // while pure progress asides route to `.aside` and contextual instructions to `.enqueue`.
        try check(LiveSpeechContinuity.route("到哪一步了？", apps: catalog) == .aside,
                  "pure progress question routes to .aside")
        try check(LiveSpeechContinuity.route("画面上报错写的什么？", apps: catalog) == .normal,
                  "screen-inspection question reaches visual arbiter instead of blind status banner")
        try check(LiveSpeechContinuity.route("左边那个对吗？", apps: catalog) == .normal,
                  "visual clarification question reaches visual arbiter")
        try check(LiveSpeechContinuity.route("导出到多少了？", apps: catalog) == .normal &&
                  LiveSpeechContinuity.route("现在是第几集？", apps: catalog) == .normal &&
                  LiveSpeechContinuity.route("导出好了吗？", apps: catalog) == .normal,
                  "screen-state / progress-value questions reach visual arbiter")
        try check(LiveSpeechContinuity.route("刚才点到了吗？", apps: catalog) == .normal,
                  "click verification question reaches visual arbiter")
        try check(LiveSpeechContinuity.route("你能帮我打开云画吗？", apps: catalog) == .enqueue,
                  "actionable question routes to .enqueue")

        let folder = URL(fileURLWithPath: ".build/test-speech-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let planner = Stub()
        let s = Session(directory: folder, ephemeral: true, client: planner,
                        resolveProvider: { _ in throw Failure.failed("offline speech test") })
        s.apps = catalog
        s.listening = true
        s.phase = .thinking
        s.step = 4
        s.activeGoal = "在星册里搜索春天"
        // Inspect replacements synchronously before advanceSpeech dispatches to the desktop.
        s.onHUD = { [weak s] in s?.listening = false }
        func say(_ text: String) { s.voice.onResult?(text) }

        var cursor = TranscriptCursor()
        let fragment = SpeechPacket(text: "然后点击第一个，然后输入", parts: [], last: false)
        try check(cursor.update(fragment, speedProfile: .standard).isEmpty, "wait for a stable ASR boundary (standard)")
        for clause in cursor.update(fragment, speedProfile: .standard) { say(clause) }
        var turboProbe = TranscriptCursor()
        try check(turboProbe.update(fragment) == ["然后点击第一个"], "ultraFast 1-hit admits stable clause on first partial")
        try check(s.busy && s.backlog == ["然后点击第一个"], "admit the first stable clause before the final")
        say("不对，点击第二个")
        try check(s.busy && s.backlog == ["然后点击第二个"], "edit a queued ordinal in place immediately")
        say("然后输入你好")
        let queued = s.backlog
        for chat in ["你怎么还没动", "到哪一步了？", "今天天气怎么样", "你好"] {
            say(chat)
            try check(s.phase == .thinking && s.step == 4 && s.activeGoal == "在星册里搜索春天",
                      "an aside cannot end or replace the active task")
            try check(s.backlog == queued && s.listening, "an aside cannot consume or extend the action queue")
        }
        try check(s.hudBanner.contains(s.phase.title) && s.hudBanner.contains("第 4 步"),
                  "status is derived from the current run")
        say("你能帮我打开云画吗？")
        try check(s.busy && s.backlog == queued + ["你能帮我打开云画吗"], "keep an actionable question")
        say("输入“")
        s.voice.onUncommittedPartial?("停一下")
        say("停一下”")
        say("输入“停止操作”")
        try check(s.busy && s.backlog.suffix(2) == ["输入“停一下”", "输入“停止操作”"],
                  "stop words inside split and single-packet dictation remain content")
        say("然后在对话框里面说")
        say("你好，怎么回事？")
        try check(s.busy && s.backlog.last == "在当前对话框中输入并提交：你好，怎么回事？",
                  "a dialog lead owns the next conversational payload")
        say("然后在对话框里面说")
        say("打开云画，然后搜索颜色")
        try check(s.busy && s.backlog.last == "在当前对话框中输入并提交：打开云画，然后搜索颜色",
                  "an app launch inside dictated content cannot split off a second task")

        for n in 1...5 { say("然后搜索候选\(n)") }
        let full = s.backlog
        try check(full.count == 12 && s.busy, "fill the pending queue")
        say("然后搜索更多")
        try check(s.busy && s.backlog == full && s.hudBanner.contains("队列已满"),
                  "overflow does not tear down the run or discard accepted work")
        s.onHUD = nil
        s.voice.onUncommittedPartial?("停一下")
        try check(!s.busy && s.listening && s.backlog.isEmpty, "a real partial stop still clears work immediately")

        s.phase = .thinking
        s.onHUD = { [weak s] in s?.listening = false }
        say("然后点击第一个")
        say("然后输入旧结果")
        say("然后打开云画")
        say("然后输入颜色")
        say("不对，打开星册")
        try check(s.phase == .finished(.stopped) && s.backlog == ["打开星册", "然后打开云画", "然后输入颜色"],
                  "cancel immediately and keep independent work with its own continuations")
        let sample = [QueuedSpeech("然后点击第一个"), QueuedSpeech("然后搜索秋天"), QueuedSpeech("然后点击第二个")]
        let kept = LiveSpeechContinuity.independentTail(sample, after: "往下滑", target: catalog[0], apps: catalog)
        try check(kept.map(\.anchor.ticks) == sample.dropFirst().map(\.anchor.ticks),
                  "filtering dependencies preserves the original timing of later searches and clicks")
        try check(LiveSpeechContinuity.independentTail(sample, after: "打开云画", target: catalog[0], apps: catalog).isEmpty,
                  "do not send an unscoped search to a different app")
        let calls = await planner.calls
        try check(calls == 0, "steering must not wait for an extra planner call")
        print("PASS ASR continuity, visual question routing, partial stop, dictation, queue capacity and independent tail")
    }
}
