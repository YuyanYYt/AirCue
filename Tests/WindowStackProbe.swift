import AppKit
// Finite, read-only diagnostic. Sample only z-order and geometry at test points.
// No screen, audio, window titles or AX text are read.
@main struct StackProbe {
    static func main(){
        _=NSApplication.shared
        let args=CommandLine.arguments.dropFirst()
        guard let id=args.first,let seconds=Int(args.dropFirst().first ?? ""), (1...90).contains(seconds) else {return}
        let values=args.dropFirst(2).compactMap(Double.init)
        guard !values.isEmpty,values.count%2==0 else {return}
        let points=stride(from:0,to:values.count,by:2).map{CGPoint(x:values[$0],y:values[$0+1])}
        let tracked=Set(NSWorkspace.shared.runningApplications.filter{$0.bundleIdentifier==id}.map(\.processIdentifier))
        guard !tracked.isEmpty else {return}
        let until=Date().addingTimeInterval(TimeInterval(seconds))
        var previous=""
        while Date()<until {
            autoreleasepool {
                let entries=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
                var layers=[String]()
                for (n,p) in points.enumerated() {
                    var parts=[String]()
                    for entry in entries {
                        guard let raw=entry[kCGWindowBounds as String] as? [String:Any],let rect=CGRect(dictionaryRepresentation:raw as CFDictionary),
                              rect.contains(p),let pid=entry[kCGWindowOwnerPID as String] as? Int32,let wid=entry[kCGWindowNumber as String] as? CGWindowID,
                              let layer=entry[kCGWindowLayer as String] as? Int,(entry[kCGWindowAlpha as String] as? Double ?? 1)>0.05 else {continue}
                        let mine=tracked.contains(pid)
                        let name=mine ? "target":NSRunningApplication(processIdentifier:pid)?.bundleIdentifier ?? "system"
                        if name=="com.cptdive.mac" && rect.width<55 {continue}
                        parts.append("\(name)#\(wid)L\(layer) \(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))")
                        if mine && rect.width>400 && rect.height>300 {break}
                    }
                    let here=CGPoint(x:p.x,y:CGDisplayBounds(CGMainDisplayID()).height-p.y)
                    let recipient=NSWindow.windowNumber(at:here,belowWindowWithWindowNumber:0)
                    if parts.last?.hasPrefix("target#")==true {layers.append("\(n) mouse=#\(recipient) "+parts.joined(separator:" > "))}
                }
                let state=layers.joined(separator:" | ")
                if previous != state {
                    previous=state
                    if !state.isEmpty {
                        FileHandle.standardOutput.write(Data("\(String(format:"%.3f",Date().timeIntervalSince1970)) \(state)\n".utf8))
                    }
                }
            }
            Thread.sleep(forTimeInterval:0.017)
        }
    }
}
