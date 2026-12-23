import Foundation

@MainActor enum LiveLogRetentionTests {
    static func run() async throws {
        let root = URL(fileURLWithPath: ".build/live-logs-\(UUID().uuidString)", isDirectory: true)
        let logs = root.appendingPathComponent("Logs", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: logs, withIntermediateDirectories: true)
        func path(_ stamp: Int) -> URL { logs.appendingPathComponent("AirCue-\(stamp).jsonl") }
        func exists(_ file: URL) -> Bool { fm.fileExists(atPath: file.path) }
        let limit: Int64 = 4200
        func start() throws -> Timeline {
            let log = Timeline(maxBytes: limit, clock: { 5000 })
            try log.setDirectory(root)
            log.flush()
            return log
        }
        func log(_ n: Int, to writer: Timeline) {
            writer.record("live.fixture", since: .init(), run: "test", step: n, app: "", effect: "ok",
                          details: ["call":"c\(n)"])
        }

        let unrelated = logs.appendingPathComponent("AirCue-backup.jsonl")
        let external = root.appendingPathComponent("external")
        let saved = Data(repeating: 65, count: 6000)
        try saved.write(to: unrelated)
        try saved.write(to: external)
        try fm.createSymbolicLink(at: path(1), withDestinationURL: external)
        try fm.linkItem(at: external, to: path(2))
        try fm.createDirectory(at: path(3), withIntermediateDirectories: false)
        for time in [100, 90, 110] { try Data(repeating: 10, count: 2100).write(to: path(time)) }
        var first: Timeline? = try start()
        try check(!exists(path(90)) && exists(path(100)) && exists(path(110)),
                  "prune by numeric filename time on startup, preserving logs at the exact limit")
        log(1, to: first!)
        first!.flush()
        try check(!exists(path(100)) && exists(path(110)), "writing a row evicts the oldest segment first")
        let original = try Data(contentsOf: path(5000))
        let second = try start()
        try check(second.url == path(5001) && (try Data(contentsOf: path(5000))) == original,
                  "exclusive creation never truncates an earlier file from the same millisecond")
        for n in 2...40 { log(n, to: second) }
        second.flush()
        try check(!exists(path(110)) && !exists(path(5001)) && exists(path(5000)),
                  "long sessions roll over and another writer's current file remains locked")
        let survivors = try fm.contentsOfDirectory(at: logs, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("AirCue-5") }.sorted { $0.path < $1.path }
        var total = 0
        var last: [String: Any] = [:]
        for url in survivors {
            let bytes = try Data(contentsOf: url)
            total += bytes.count
            for line in bytes.split(separator: 10) {
                last = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] ?? [:]
            }
        }
        try check(total <= limit && last["step"] as? Int == 40 &&
                  (last["live_meta"] as? [String:String])?["call"] == "c40",
                  "retain complete rows, live diagnostics and latest write within total quota")
        first = nil
        try Data(repeating: 10, count: Int(limit)).write(to: path(9000))
        let restarted = try start()
        try check(!exists(path(5000)) && exists(second.url!) && exists(restarted.url!),
                  "restarting accounts for existing files but respects active segments")
        try check(try Data(contentsOf: external) == saved && Data(contentsOf: unrelated) == saved &&
                  exists(path(1)) && exists(path(2)) && exists(path(3)), "only remove regular owned log files")
        let redirected = root.appendingPathComponent("redirected", isDirectory: true)
        try fm.createDirectory(at: redirected, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: redirected.appendingPathComponent("Logs"), withDestinationURL: logs)
        var refused = false
        do { try Timeline().setDirectory(redirected) } catch { refused = true }
        try check(refused, "a symlinked log directory cannot redirect retention")
        print("PASS diagnostic log quota, rollover, restart, active files and link protection")
    }
}
