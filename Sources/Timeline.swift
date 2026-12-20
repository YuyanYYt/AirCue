import Foundation
import ApplicationServices

/// Structured, append-only local measurements. No prompts, audio, screenshots,
/// window titles or model arguments are written to this log.
final class Timeline {
    private let queue=DispatchQueue(label:"com.aircue.mac.timeline",qos:.utility)
    private(set) var url:URL?
    private var initialized=false
    private var handle:FileHandle?
    private let formatter=ISO8601DateFormatter()
    private var ordinal=0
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
        let stamp=Int(Date().timeIntervalSince1970*1000)
        let path=logs.appendingPathComponent("AirCue-\(stamp).jsonl")
        guard FileManager.default.createFile(atPath:path.path,contents:Data(),attributes:[.posixPermissions:0o600]) else {throw DiveError("无法创建本地诊断日志。")}
        handle=try FileHandle(forWritingTo:path)
        formatter.formatOptions=[.withInternetDateTime,.withFractionalSeconds]
        url=path
        initialized=true
    }
    static func xy(_ p:CGPoint?) -> Any {
        guard let p else {return NSNull()}
        return ["x":round(p.x*100)/100,"y":round(p.y*100)/100]
    }
    func record(_ stage:String, since start:Anchor, run:String, step:Int, app:String, effect:String,
                target:CGPoint?=nil, frame:Observation?=nil, change:Double?=nil, mode:String="live", wallStart:Date?=nil,
                voiceRun:String?=nil, cursorFrom:CGPoint?=nil, cursorTo:CGPoint?=nil, route:String?=nil) {
        guard initialized, let handle else {return}
        let end=Anchor()
        let ms=wallStart.map{max(0,end.wall.timeIntervalSince($0))*1000} ?? (Double(end.ticks-start.ticks)/1e6)
        ordinal+=1
        var row:[String:Any]=["seq":ordinal,"run":run,"step":step,"stage":stage,"mode":mode,
            "started":formatter.string(from:wallStart ?? start.wall),"ended":formatter.string(from:end.wall),
            "duration_ms":(ms*1000).rounded()/1000,"bundle":app,
            "outcome":effect.redacted,"mouse_before_pt":Self.xy(wallStart==nil ? start.mouse : nil),
            "mouse_after_pt":Self.xy(end.mouse),"target_pt":Self.xy(target)]
        if let voiceRun {row["voice_run"]=voiceRun}
        if let cursorFrom {row["cursor_from_pt"]=Self.xy(cursorFrom)}
        if let cursorTo {row["cursor_to_pt"]=Self.xy(cursorTo)}
        if let route {row["input_route"]=route}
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
                try? handle.write(contentsOf:data)
            }
        }
    }
    func flush() {queue.sync {try? handle?.synchronize()}}
    deinit {flush();try? handle?.close()}
}
