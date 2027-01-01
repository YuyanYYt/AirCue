import Foundation
import SQLite3

enum RunState: String, CaseIterable, Sendable {
    case running, completed, stopped, failed, question
    var label: String {
        switch self {case .running:return "进行中";case .completed:return "已完成";case .stopped:return "已停止";case .failed:return "未完成";case .question:return "待补充"}
    }
}

struct RunRecord: Identifiable, Equatable {
    let id: String
    let goal: String
    let model: String
    let app: String
    let time: Date
    let state: RunState
    let result: String
    let note: String
}

struct TaskRecord: Identifiable, Equatable, Sendable {
    let id: String
    let runID: String
    let title: String
    let state: RunState
    let priority: Int
    let created: Date

    init(id: String = UUID().uuidString, runID: String = "", title: String, state: RunState = .running, priority: Int = 0, created: Date = Date()) {
        self.id = id
        self.runID = runID
        self.title = title
        self.state = state
        self.priority = priority
        self.created = created
    }
}

struct NoteRecord: Identifiable, Equatable, Sendable {
    let id: String
    var taskID: String?
    var path: String
    var contents: String
    var touched: Date

    init(id: String = UUID().uuidString, taskID: String? = nil, path: String = "", contents: String, touched: Date = Date()) {
        self.id = id
        self.taskID = taskID
        self.path = path
        self.contents = contents
        self.touched = touched
    }
}

struct RTCReservationRecord: Equatable, Sendable {
    let id: String
    let pid: Int32
    let endpoint: String
    let model: String
    let created: Date
}

struct Trace: Identifiable, Equatable {
    var id = UUID()
    let text: String
    let detail: String
    let symbol: String
    let elapsed: Int
}

struct LocalFiles {
    static var defaultDirectory: URL {
        #if AIRCUE_ISOLATED
        let profile = "AirCue Dev"
        #else
        let profile = "AirCue"
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
            .appendingPathComponent(profile, isDirectory: true)
    }

    let dir: URL
    private let usesDefaultDirectory: Bool
    init(directory: URL?=nil) throws {
        let fm=FileManager.default
        usesDefaultDirectory = (directory == nil)
        dir = directory ?? Self.defaultDirectory
        try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        try fm.setAttributes([.posixPermissions:0o700],ofItemAtPath:dir.path)
    }
    var settingsURL: URL { dir.appendingPathComponent("preferences.json") }
    private static func isSymlink(_ url: URL) -> Bool {
        var st = stat()
        return lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
    }
    func read() throws -> Preferences {
        if usesDefaultDirectory,
           !FileManager.default.fileExists(atPath:settingsURL.path),
           !Self.isSymlink(settingsURL),
           let seed = Bundle.main.url(forResource: "SeedPreferences", withExtension: "json"),
           !Self.isSymlink(seed),
           let data = try? Data(contentsOf: seed),
           let seeded = try? JSONDecoder().decode(Preferences.self, from: data).validated() {
            try? save(seeded)
            return seeded
        }
        guard !Self.isSymlink(settingsURL), FileManager.default.fileExists(atPath:settingsURL.path) else { return Preferences() }
        return try JSONDecoder().decode(Preferences.self,from:Data(contentsOf:settingsURL)).validated()
    }
    func save(_ prefs:Preferences) throws {
        let data=try JSONEncoder().encode(prefs.validated())
        try data.write(to:settingsURL,options:.atomic)
        try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:settingsURL.path)
    }
}

/// Confined to RunStore's serial queue after initialization.
private final class HistoryDatabase: @unchecked Sendable {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1,to:sqlite3_destructor_type.self)
    let isReadOnly: Bool

    init(files: LocalFiles, readOnly:Bool) throws {
        let path=files.dir.appendingPathComponent("history.sqlite3").path
        let mode=readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        var handle:OpaquePointer?
        guard sqlite3_open_v2(path,&handle,mode | SQLITE_OPEN_FULLMUTEX,nil)==SQLITE_OK,let handle else {
            sqlite3_close_v2(handle)
            throw DiveError("无法打开任务记录。")
        }
        db=handle
        // SQLite may also fall back to a read-only handle for an existing file.
        isReadOnly=readOnly || sqlite3_db_readonly(db,"main")==1
        guard sqlite3_busy_timeout(db,800)==SQLITE_OK else { throw DiveError("无法设置任务数据库等待时间。") }
        try run("PRAGMA foreign_keys=ON")
        guard !isReadOnly else {return}

        // SQLite inherits the database permissions when creating WAL and SHM.
        // Also protect sidecars left by an earlier process.
        let fm=FileManager.default
        for file in [path,path+"-wal",path+"-shm"] where file==path || fm.fileExists(atPath:file) {
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file)
        }
        // journal_mode returns a row with the actual mode, even when unchanged.
        guard try rows("PRAGMA journal_mode=WAL").first?.first?.lowercased()=="wal" else {
            throw DiveError("无法启用任务记录的 WAL 日志。")
        }
        try run("PRAGMA synchronous=NORMAL")
        try run("CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, goal TEXT NOT NULL, model TEXT, app TEXT, started REAL, state TEXT, result TEXT, note TEXT DEFAULT '')")
        try run("CREATE TABLE IF NOT EXISTS events (seq INTEGER PRIMARY KEY, run TEXT REFERENCES sessions(id) ON DELETE CASCADE, text TEXT, detail TEXT, icon TEXT, ms INTEGER)")
        try run("CREATE INDEX IF NOT EXISTS event_lookup ON events(run,seq)")
        try run("CREATE TABLE IF NOT EXISTS tasks (id TEXT PRIMARY KEY, run_id TEXT, title TEXT NOT NULL, state TEXT NOT NULL, priority INTEGER DEFAULT 0, created REAL)")
        try run("CREATE TABLE IF NOT EXISTS notes (id TEXT PRIMARY KEY, task_id TEXT, path TEXT DEFAULT '', contents TEXT NOT NULL, touched REAL)")
        try run("CREATE TABLE IF NOT EXISTS state (singleton INTEGER PRIMARY KEY CHECK (singleton = 1), steering_rev INTEGER DEFAULT 0, last_run_id TEXT DEFAULT '', updated REAL)")
        try run("CREATE TABLE IF NOT EXISTS rtc_reservation (singleton INTEGER PRIMARY KEY CHECK (singleton = 1), id TEXT NOT NULL, pid INTEGER NOT NULL, endpoint TEXT NOT NULL, model TEXT NOT NULL, created REAL NOT NULL)")
        try run("CREATE TABLE IF NOT EXISTS memories (id TEXT PRIMARY KEY, category TEXT NOT NULL, content TEXT NOT NULL, hits INTEGER DEFAULT 1, updated REAL NOT NULL)")
        try run("UPDATE sessions SET state='stopped', result='上次退出时任务尚未结束，未自动重放。' WHERE state='running'")
    }
    deinit { sqlite3_close_v2(db) }
    private func databaseError(_ message:String) -> DiveError {
        switch sqlite3_errcode(db) {
        case SQLITE_BUSY,SQLITE_LOCKED: return DiveError("本机任务数据库正忙，请稍后重试。")
        case SQLITE_READONLY: return DiveError("本机历史记录为只读，无法写入。")
        default: return DiveError(message)
        }
    }
    private func statement(_ sql:String,_ args:[String]) throws -> OpaquePointer {
        var stmt:OpaquePointer?
        guard sqlite3_prepare_v2(db,sql,-1,&stmt,nil)==SQLITE_OK,let stmt else {throw databaseError("本机任务数据库不可用。")}
        for (i,s) in args.enumerated() {
            guard sqlite3_bind_text(stmt,Int32(i+1),s,-1,transient)==SQLITE_OK else {
                sqlite3_finalize(stmt)
                throw DiveError("无法记录任务内容。")
            }
        }
        return stmt
    }
    func run(_ sql:String,_ args:[String]=[]) throws {
        let s=try statement(sql,args)
        defer {sqlite3_finalize(s)}
        guard sqlite3_step(s)==SQLITE_DONE else { throw databaseError("无法写入本机历史记录。") }
    }
    func rows(_ sql:String,_ args:[String]=[]) throws -> [[String]] {
        let s=try statement(sql,args)
        defer {sqlite3_finalize(s)}
        var data=[[String]]()
        while true {
            let status=sqlite3_step(s)
            if status==SQLITE_DONE { return data }
            guard status==SQLITE_ROW else {throw databaseError("无法读取任务记录。")}
            data.append((0..<sqlite3_column_count(s)).map { i in
                sqlite3_column_text(s,i).map { String(cString:$0) } ?? ""
            })
        }
    }
    func event(_ trace:Trace,run id:String) throws {
        try run("INSERT INTO events(run,text,detail,icon,ms) VALUES(?,?,?,?,?)",
                [id,trace.text.redactedForLog,trace.detail.redactedForLog,trace.symbol,String(trace.elapsed)])
    }
    func checkpointWAL() {
        guard !isReadOnly else { return }
        var logFrames: Int32 = 0
        var checkpointedFrames: Int32 = 0
        _ = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames)
    }
}

/// Only task text, local notes, and short descriptions are stored. Neither
/// screenshots, raw AX trees, credentials nor audio enter this database.
final class RunStore {
    private let database:HistoryDatabase
    private let queue=DispatchQueue(label:"com.aircue.mac.history")
    var isReadOnly:Bool {database.isReadOnly}

    init(files:LocalFiles,readOnly:Bool=false) throws {
        database=try HistoryDatabase(files:files,readOnly:readOnly)
    }
    deinit { flush() }
    // Synchronous operations also drain earlier events before reading or finishing.
    func flush() { queue.sync {} }
    /// Synchronously drains queued writes and truncates the SQLite WAL file
    /// before an out-of-process app update swap.
    func checkpointWAL() { queue.sync { database.checkpointWAL() } }
    private func run(_ sql:String,_ args:[String]) throws {
        try queue.sync { try database.run(sql,args) }
    }
    private func rows(_ sql:String,_ args:[String]=[]) throws -> [[String]] {
        try queue.sync { try database.rows(sql,args) }
    }
    func start(_ id:String,goal:String,model:String,app:String) throws {
        try run("INSERT INTO sessions(id,goal,model,app,started,state,result) VALUES(?,?,?,?,?,'running','')",
                [id,goal.redactedForLog,model,app,String(Date().timeIntervalSince1970)])
    }
    func event(_ trace:Trace,run id:String) throws {
        try queue.sync { try database.event(trace,run:id) }
    }
    func enqueueEvent(_ trace:Trace,run id:String,onFailure:@escaping @MainActor @Sendable ()->Void) {
        queue.async { [database] in
            do { try database.event(trace,run:id) }
            catch { DispatchQueue.main.async { onFailure() } }
        }
    }
    func finish(_ id:String,state:RunState,result:String) throws {
        try run("UPDATE sessions SET state=?, result=? WHERE id=?",[state.rawValue,result.redactedForLog,id])
    }
    func note(_ note:String, for id:String) throws {
        try run("UPDATE sessions SET note=? WHERE id=?",[String(note.redactedForLog.prefix(5000)),id])
    }
    func list() throws -> [RunRecord] {
        try rows("SELECT id,goal,model,app,started,state,result,note FROM sessions ORDER BY started DESC LIMIT 300").map {
            RunRecord(id:$0[0],goal:$0[1],model:$0[2],app:$0[3],time:Date(timeIntervalSince1970:Double($0[4]) ?? 0),
                      state:RunState(rawValue:$0[5]) ?? .stopped,result:$0[6],note:$0[7])
        }
    }
    func events(_ id:String) throws -> [Trace] {
        try rows("SELECT text,detail,icon,ms FROM events WHERE run=? ORDER BY seq",[id]).map {
            Trace(text:$0[0],detail:$0[1],symbol:$0[2],elapsed:Int($0[3]) ?? 0)
        }
    }

    func upsertTask(_ task: TaskRecord) throws {
        try run(
            """
            INSERT INTO tasks(id,run_id,title,state,priority,created) VALUES(?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET run_id=excluded.run_id, title=excluded.title, state=excluded.state, priority=excluded.priority
            """,
            [task.id, task.runID, String(task.title.redactedForLog.prefix(500)), task.state.rawValue,
             String(task.priority), String(task.created.timeIntervalSince1970)]
        )
    }

    func listTasks(limit: Int = 100) throws -> [TaskRecord] {
        let capped = max(1, min(limit, 500))
        return try rows("SELECT id,run_id,title,state,priority,created FROM tasks ORDER BY priority DESC, created DESC LIMIT ?", [String(capped)]).map {
            TaskRecord(
                id: $0[0],
                runID: $0[1],
                title: $0[2],
                state: RunState(rawValue: $0[3]) ?? .stopped,
                priority: Int($0[4]) ?? 0,
                created: Date(timeIntervalSince1970: Double($0[5]) ?? 0)
            )
        }
    }

    func deleteTask(id: String) throws {
        try run("DELETE FROM tasks WHERE id=?", [id])
    }

    func upsertNote(_ note: NoteRecord) throws {
        try run(
            """
            INSERT INTO notes(id,task_id,path,contents,touched) VALUES(?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET task_id=excluded.task_id, path=excluded.path, contents=excluded.contents, touched=excluded.touched
            """,
            [note.id, note.taskID ?? "", String(note.path.redactedForLog.prefix(240)),
             String(note.contents.redactedForLog.prefix(8000)), String(note.touched.timeIntervalSince1970)]
        )
    }

    func listNotes(taskID: String? = nil) throws -> [NoteRecord] {
        let result: [[String]]
        if let taskID, !taskID.isEmpty {
            result = try rows("SELECT id,task_id,path,contents,touched FROM notes WHERE task_id=? ORDER BY touched DESC LIMIT 300", [taskID])
        } else {
            result = try rows("SELECT id,task_id,path,contents,touched FROM notes ORDER BY touched DESC LIMIT 300")
        }
        return result.map {
            NoteRecord(
                id: $0[0],
                taskID: $0[1].isEmpty ? nil : $0[1],
                path: $0[2],
                contents: $0[3],
                touched: Date(timeIntervalSince1970: Double($0[4]) ?? 0)
            )
        }
    }

    func deleteNote(id: String) throws {
        try run("DELETE FROM notes WHERE id=?", [id])
    }

    func saveSteeringState(revision: Int, lastRunID: String) throws {
        try run(
            """
            INSERT INTO state(singleton,steering_rev,last_run_id,updated) VALUES(1,?,?,?)
            ON CONFLICT(singleton) DO UPDATE SET steering_rev=excluded.steering_rev, last_run_id=excluded.last_run_id, updated=excluded.updated
            """,
            [String(revision), lastRunID.redactedForLog, String(Date().timeIntervalSince1970)]
        )
    }

    func loadSteeringState() throws -> (revision: Int, lastRunID: String)? {
        guard let row = try rows("SELECT steering_rev,last_run_id FROM state WHERE singleton=1").first else { return nil }
        return (Int(row[0]) ?? 0, row[1])
    }

    func saveRTCReservation(id: String, pid: Int32, endpoint: String, model: String, created: Date = Date()) throws {
        try run(
            """
            INSERT INTO rtc_reservation(singleton,id,pid,endpoint,model,created) VALUES(1,?,?,?,?,?)
            ON CONFLICT(singleton) DO UPDATE SET id=excluded.id, pid=excluded.pid, endpoint=excluded.endpoint, model=excluded.model, created=excluded.created
            """,
            [id.redactedForLog, String(pid), endpoint.redactedForLog, model.redactedForLog, String(created.timeIntervalSince1970)]
        )
    }

    func loadRTCReservation() throws -> RTCReservationRecord? {
        guard let row = try rows("SELECT id,pid,endpoint,model,created FROM rtc_reservation WHERE singleton=1").first else { return nil }
        return RTCReservationRecord(
            id: row[0],
            pid: Int32(row[1]) ?? 0,
            endpoint: row[2],
            model: row[3],
            created: Date(timeIntervalSince1970: Double(row[4]) ?? 0)
        )
    }

    func clearRTCReservation() throws {
        try run("DELETE FROM rtc_reservation WHERE singleton=1", [])
    }

    func upsertMemory(_ memory: MemoryRecord) throws {
        guard let safe = LongTermMemoryStore.validate(category: memory.category, rawContent: memory.content) else { return }
        try run(
            """
            INSERT INTO memories(id,category,content,hits,updated) VALUES(?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET category=excluded.category, content=excluded.content, hits=excluded.hits, updated=excluded.updated
            """,
            [memory.id, memory.category.rawValue, safe, String(max(1, memory.hits)), String(memory.updated.timeIntervalSince1970)]
        )
    }

    func listMemories(limit: Int = LongTermMemoryStore.maxItems) throws -> [MemoryRecord] {
        let capped = max(1, min(limit, 100))
        return try rows("SELECT id,category,content,hits,updated FROM memories ORDER BY updated DESC LIMIT ?", [String(capped)]).compactMap { row in
            guard let cat = LongTermMemoryCategory(rawValue: row[1]),
                  let safe = LongTermMemoryStore.validate(category: cat, rawContent: row[2]) else { return nil }
            return MemoryRecord(
                id: row[0],
                category: cat,
                content: safe,
                hits: max(1, Int(row[3]) ?? 1),
                updated: Date(timeIntervalSince1970: Double(row[4]) ?? 0)
            )
        }
    }

    func deleteMemory(id: String) throws {
        try run("DELETE FROM memories WHERE id=?", [id])
    }

    func clearMemories() throws {
        try run("DELETE FROM memories", [])
    }
}

