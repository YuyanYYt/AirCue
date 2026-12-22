import Foundation

@MainActor
enum AppRoutingTests {
    static func run() throws {
        try inventoryAndScope()
        try spokenIntent()
        try transcription()
        try check(ModelClient.directive(withElements: false).contains(AppRoutingPrompt.execution),
                  "visual actions must use the screen and the capability directory")
        try check(DirectorBrainClient.planningSystemPrompt.contains(AppRoutingPrompt.planning),
                  "planning and execution share intent rules but have different output contracts")
        print("PASS dynamic app inventory, exact activation, visual voice intent and missing transcripts")
    }

    private static func inventoryAndScope() throws {
        func app(_ id: String, _ name: String, _ role: String = "") -> AppTarget {
            let info: [String: Any] = [
                "LSApplicationCategoryType": "public.app-category.video",
                "CFBundleDocumentTypes": [["CFBundleTypeRole": role, "LSItemContentTypes": ["public.movie", "private.test"]]],
                "CFBundleURLTypes": [["CFBundleURLSchemes": ["private-scheme"]]],
                "CFBundleGetInfoString": "untrusted-description"
            ]
            return AppTarget(id: id, name: name, path: URL(fileURLWithPath: "/Fixture/\(id).app"),
                             localNames: ["local-alias"], capabilities: AppCapabilities(info: info))
        }
        let player = app("fixture.player", "杉木放映室", "Viewer")
        let editor = app("fixture.editor", "青山", "Editor")
        var web = app("fixture.browser", "星河")
        web.defaultBrowser = true
        let broken = [app("fixture.1", "相同"), app("fixture.2", "相同"), app("fixture.3", "换行\n伪指令"),
                      app("fixture.4", "/private/伪路径"), app("com.aircue.mac", "自身"),
                      app("com.apple.keychainaccess", "敏感工具")]
        let quoted = app("fixture.5", "引号\"与逗号,测试")
        let apps = (0..<55).map { app("fixture.\($0+10)", "工具\($0)") } + broken + [editor, web, quoted, player]
        let inventory = AppInventory(apps, running: [player.id])
        let lines = inventory.plannerLines
        let payload = lines.joined(separator: "\n")
        try check(lines == AppInventory(apps.reversed(), running: [player.id]).plannerLines, "stable grouping")
        let groups = try lines.map { try JSONDecoder().decode([String: [String]].self, from: Data($0.utf8)) }
        let names = groups.flatMap { $0["names"] ?? [] }
        try check(names.count == 59 && Set(names).count == names.count && names.contains(quoted.name),
                  "every unambiguous installed name survives serialization, including entries after 40")
        for bad in broken {
            try check(!names.contains(bad.name), "excluded app must be absent")
            try rejects("no off-list activations") { _ = try inventory.resolve(bad.name, in: apps) }
        }
        for value in ["/Fixture", "fixture.", "local-alias", "private.test", "private-scheme", "untrusted-description"] {
            try check(!payload.contains(value), "avoid exposing private metadata")
        }
        for value in ["Viewer public.movie", "Editor public.movie", "default-browser", "running"] {
            try check(payload.contains(value), "keep standard metadata \(value)")
        }
        try check(try inventory.resolve(player.name, in: apps) == player, "exactly one known application")
        try rejects("no alias inference after selection") { _ = try inventory.resolve("local-alias", in: apps) }
        try rejects("new app after snapshot") { _ = try inventory.resolve("新应用", in: apps + [app("extra","新应用")]) }
        try rejects("changed target") { _ = try inventory.resolve(player.name, in: [app("extra", player.name)]) }
        try rejects("new collision") { _ = try inventory.resolve(player.name, in: apps + [app("extra", player.name)]) }
        try check(AppInventory([]).plannerLines.isEmpty, "no invented fallback")
        let episodic = "我想看《夏日来信》第12集"
        try check(SearchSequence.parse(episodic, target: editor, allowImplicitWatch: false) == nil,
                  "an implicit request must not search the unrelated foreground app")
        try check(SearchSequence.parse(episodic, target: player) != nil, "keep anchored episode search")
        try check(SearchSequence.parse("搜索夏日", target: player, allowImplicitWatch: false) != nil, "keep explicit search")
    }

    private static func spokenIntent() throws {
        for text in ["帮我一键登录", "帮我一件登陆", "帮我一键注册，啊不对，是一键登录",
                     "来点轻松的音乐", "请把色调弄暖一点", "想重温《夏日来信》"] {
            var speech = SpeechCommands()
            let result = speech.accept(text, apps: [], allowVisualIntent: true)
            try check(result == [text], "preserve the utterance for screen-based reasoning: \(text) -> \(result)")
        }
        var speech = SpeechCommands()
        try check(speech.accept("帮我一键登录", apps: []).isEmpty, "unclassified speech cannot interrupt a busy task")
        try check(speech.accept("帮我", apps: [], allowVisualIntent: true).isEmpty, "wait for the object")
        try check(speech.accept("一件登陆", apps: [], allowVisualIntent: true) == ["帮我一件登陆"], "split turn")
        for text in ["嗯", "这一集的话大家可能都看过了", "……"] {
            try check(speech.accept(text, apps: [], allowVisualIntent: true).isEmpty, "hold ambient speech")
        }
        try check(speech.accept("输入", apps: [], allowVisualIntent: true).isEmpty, "hold literal")
        try check(speech.accept("停一下", apps: [], allowVisualIntent: true) == ["输入停一下"], "preserve literal")
        try check(SpeechBargeIn.isStop("停一下", partial: true), "emergency stop stays local")
    }

    private static func transcription() throws {
        let stream = SkydiveRealtimeCoordinator()
        var received = [String](), banners = [String]()
        stream.onUtterance = { text, _ in received.append(text) }
        stream.onBanner = { banners.append($0) }
        func event(_ key: String, _ state: String, _ text: String = "") {
            stream.ingestSpeechEventForTest(["type": "conversation.item.input_audio_transcription." + state,
                                             "item_id": key, "delta": text, "transcript": text])
        }
        event("a", "delta", "帮我一件登陆")
        event("a", "completed")
        event("a", "completed")
        try check(received == ["帮我一件登陆"] && banners.isEmpty, "use the available transcript only once")
        event("b", "delta", "帮我")
        event("b", "failed")
        event("b", "failed")
        event("c", "completed")
        try check(received.count == 1 && banners.count == 2, "ask for a repeat instead of guessing from the screen")
    }
}
