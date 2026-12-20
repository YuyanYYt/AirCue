// Read only technical metadata for windows at a recorded point. No capture or events.
import CoreGraphics
import Foundation
import AppKit
@main struct Layers {
    static func main() {
        let values=CommandLine.arguments.dropFirst().compactMap(Double.init)
        guard values.count==2 else {print("usage: WindowLayers x y");return}
        let p=CGPoint(x:values[0],y:values[1])
        let entries=CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID) as? [[String:Any]] ?? []
        for info in entries {
            guard let r=info[kCGWindowBounds as String] as? [String:Any],let rect=CGRect(dictionaryRepresentation:r as CFDictionary),
                  rect.contains(p),let pid=info[kCGWindowOwnerPID as String] as? Int32,let win=info[kCGWindowNumber as String] as? CGWindowID else {continue}
            let bundle=NSRunningApplication(processIdentifier:pid)?.bundleIdentifier ?? (info[kCGWindowOwnerName as String] as? String ?? "system")
            print(bundle,win,"level",info[kCGWindowLayer as String] as? Int ?? 0,"alpha",info[kCGWindowAlpha as String] as? Double ?? 1, "size",Int(rect.width),Int(rect.height),"sharing",info[kCGWindowSharingState as String] as? Int ?? -1)
        }
    }
}
