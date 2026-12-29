import Foundation
import ApplicationServices
import Darwin

/// The timeline queue owns the active segment. Count only AirCue's diagnostic
/// files. A directory descriptor keeps pruning confined to the original Logs.
private final class TimelineWriter {
    private let directory: URL
    private let folder: FileHandle
    private let limit: Int64
    private let clock: () -> Int64
    private var stamp: Int64 = 0
    private var size: Int64 = 0
    private var available: Int64 = 0
    private var file: FileHandle?
    private var filename: String { "AirCue-\(stamp).jsonl" }
    var url: URL { directory.appendingPathComponent(filename) }

    init(directory: URL, limit: Int64, clock: @escaping () -> Int64) throws {
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DiveError("无法打开本地诊断日志目录。") }
        folder = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.directory = directory
        self.limit = limit
        self.clock = clock
        try rotate()
    }

    private func rotate() throws {
        var next = max(stamp + 1, clock())
        while true {
            let name = "AirCue-\(next).jsonl"
            let flags = O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK
            let fd = openat(folder.fileDescriptor, name, flags, 0o600)
            if fd >= 0 {
                try? file?.close()
                file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                stamp = next
                size = 0
                return
            }
            guard errno == EEXIST else { throw DiveError("无法创建本地诊断日志。") }
            next += 1
        }
    }

    /// Called on startup, at segment boundaries and when the next line would
    /// exceed the budget. Normal appends need no directory listing or stat.
    func prune(reserving bytes: Int64 = 0) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let fd = folder.fileDescriptor
        var remaining = limit
        var closed = [(time: Int64, name: String, inode: ino_t)]()
        for name in names where name.hasPrefix("AirCue-") && name.hasSuffix(".jsonl") {
            guard let time = Int64(name.dropFirst(7).dropLast(6)), time > 0,
                  name == "AirCue-\(time).jsonl" else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else { continue }
            remaining -= info.st_size
            if name != filename { closed.append((time, name, info.st_ino)) }
        }
        if remaining < bytes {
            for entry in closed.sorted(by: { $0.time < $1.time }) {
                // A different running instance may still be appending to this log.
                let handle = openat(fd, entry.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK)
                guard handle >= 0 else { continue }
                defer { close(handle) }
                var info = stat()
                guard fstat(handle, &info) == 0, info.st_ino == entry.inode, info.st_nlink == 1,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      unlinkat(fd, entry.name, 0) == 0 else { continue }
                remaining += info.st_size
                if remaining >= bytes { break }
            }
        }
        available = remaining
    }

    func append(_ data: Data) {
        let bytes = Int64(data.count)
        guard bytes <= limit else { return }
        // A single long-running session must also age out, always at a line boundary.
        if size > 0 && size + bytes > min(16_000_000, limit / 4) {
            do { try rotate() } catch { return }
            prune(reserving: bytes)
        } else if available < bytes {
            prune(reserving: bytes)
        }
        guard available >= bytes, let file else { return }
        do {
            try file.write(contentsOf: data)
            size += bytes
            available -= bytes
        } catch {
            available = 0
        }
    }

    func flush() { try? file?.synchronize() }
}

/// Structured, append-only local diagnostics (`0600` owner-only in Logs/).
/// Captures redacted dialogue turns, routing metadata and execution timings;
/// raw audio, screenshots, AX trees and credentials are never written.
final class Timeline {
    private let queue=DispatchQueue(label:"com.aircue.mac.timeline",qos:.utility)
    private let limit: Int64
    private let clock: () -> Int64
    private var writer: TimelineWriter?
    var url: URL? { queue.sync { writer?.url } }
    private let formatter=ISO8601DateFormatter()
    private var ordinal=0
    init(maxBytes: Int64 = 2_000_000_000, clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) {
        limit = maxBytes
        self.clock = clock
    }
    struct Anchor {
        let wall:Date
        let ticks:UInt64
        let mouse:CGPoint?
        init() {wall=Date();ticks=DispatchTime.now().uptimeNanoseconds;mouse=CGEvent(source:nil)?.location}
        var ms:Int { Int((DispatchTime.now().uptimeNanoseconds &- ticks) / 1_000_000) }
    }
    func setDirectory(_ dir:URL) throws {
        let logs=dir.appendingPathComponent("Logs",isDirectory:true)
        try FileManager.default.createDirectory(at:logs,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let next = try TimelineWriter(directory: logs, limit: limit, clock: clock)
        writer = next
        queue.async { next.prune() }
        formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
    }
    static func xy(_ p:CGPoint?) -> Any {
        guard let p else {return NSNull()}
        return ["x":round(p.x*100)/100,"y":round(p.y*100)/100]
    }
    func record(_ stage:String, since start:Anchor, run:String, step:Int, app:String, effect:String,
                target:CGPoint?=nil, frame:Observation?=nil, change:Double?=nil, mode:String="live", wallStart:Date?=nil,
                voiceRun:String?=nil, cursorFrom:CGPoint?=nil, cursorTo:CGPoint?=nil, route:String?=nil,
                details:[String:String] = [:], clickMS:[String:Double] = [:]) {
        guard let writer else {return}
        let end=Anchor()
        let ms=wallStart.map{max(0,end.wall.timeIntervalSince($0))*1000} ?? (Double(end.ticks-start.ticks)/1e6)
        ordinal+=1
        var row:[String:Any]=["seq":ordinal,"run":run,"step":step,"stage":stage,"mode":mode,
            "started":formatter.string(from:wallStart ?? start.wall),"ended":formatter.string(from:end.wall),
            "duration_ms":(ms*1000).rounded()/1000,"bundle":app,
            "outcome":effect.redactedForLog,"mouse_before_pt":Self.xy(wallStart==nil ? start.mouse : nil),
            "mouse_after_pt":Self.xy(end.mouse),"target_pt":Self.xy(target)]
        if let voiceRun {row["voice_run"]=voiceRun}
        if let cursorFrom {row["cursor_from_pt"]=Self.xy(cursorFrom)}
        if let cursorTo {row["cursor_to_pt"]=Self.xy(cursorTo)}
        if let route {row["input_route"]=route}
        if !details.isEmpty { row["live_meta"] = details.mapValues { $0.redactedForLog } }
        if !clickMS.isEmpty { row["click_ms"] = clickMS.mapValues { ($0 * 1000).rounded() / 1000 } }
        if let frame {
            row["window_id"]=frame.windowID
            row["window_pt"]=["x":frame.bounds.minX,"y":frame.bounds.minY,"w":frame.bounds.width,"h":frame.bounds.height]
            row["ax_count"]=frame.ax.items.count
            row["frame_px"]=frame.limitedSharing ? [0,0]:[frame.picture.image.width,frame.picture.image.height]
            if stage=="capture" {
                row["capture_route"]=frame.captureRoute
                row["frame_has_contrast"]=frame.hasStructure
            }
            if let target {
                let u=UnitPoint(target,in:frame.bounds)
                row["target_1000"]=[u.x,u.y]
            }
        }
        if let change {row["changed_ratio"]=change}
        let snapshot=row
        queue.async {
            if var data=try? JSONSerialization.data(withJSONObject:snapshot,options:[.sortedKeys,.withoutEscapingSlashes]) {
                data.append(10)
                writer.append(data)
            }
        }
    }
    func flush() {queue.sync {writer?.flush()}}
    deinit {flush()}
}
