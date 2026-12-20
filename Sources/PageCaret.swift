import Foundation
import CoreGraphics

/// Local, read-only fallback for web fields with no app-level AX focus.
/// A click alone or a large change elsewhere on the page is never a caret.
enum PageCaret {
    static func eligible(_ frame:Observation,at point:CGPoint,page:BrowserSurface)->Bool {
        guard !frame.ax.secure,!frame.limitedSharing,page.content.contains(point),
              page.window==frame.windowID,!page.blank else {return false}
        let role=frame.ax.focusedRole
        if ["","AXWebArea","AXGroup","AXScrollArea","AXWindow"].contains(role) {return true}
        guard let r=frame.ax.focusedFrame,page.content.contains(r.center),
              (["AXTextField","AXSearchField","AXComboBox"].contains(role) || (role=="AXTextArea" && r.height<=120)),
              SearchEvidence.editorContains(point,rect:r) else {return false}
        return true
    }

    /// Look only in a single line inside page content. Find one thin vertical
    /// stroke that switched on or off between two otherwise still observations.
    static func locate(in a:Observation,and b:Observation,near point:CGPoint,page:BrowserSurface)->CGPoint? {
        guard a.sameWindow(b),a.ax.windowTitle==b.ax.windowTitle,
              a.ax.focusedRole==b.ax.focusedRole,eligible(a,at:point,page:page),eligible(b,at:point,page:page)
        else {return nil}
        let region=CGRect(x:point.x-348,y:point.y-21,width:440,height:42)
            .intersection(a.bounds).intersection(page.content)
        guard !region.isEmpty,region.width>=60,region.height>=18 else {return nil}
        let sx=CGFloat(a.picture.image.width)/a.bounds.width
        let sy=CGFloat(a.picture.image.height)/a.bounds.height
        let box=CGRect(x:(region.minX-a.bounds.minX)*sx,y:(region.minY-a.bounds.minY)*sy,
                       width:region.width*sx,height:region.height*sy).integral
        let w=Int(box.width),h=Int(box.height)
        guard w>6,h>8,w<4096,h<512 else {return nil}
        func samples(_ image:CGImage)->[UInt8]? {
            guard let slice=image.cropping(to:box) else {return nil}
            return try? Picture.luma(slice,width:w,height:h)
        }
        guard let first=samples(a.picture.image),let second=samples(b.picture.image) else {return nil}
        var strokes=[CGRect]()
        let lower=max(6,Int(8*sy)),upper=max(lower+1,Int(30*sy))
        for x in 2..<(w-2) {
            var start=0
            for y in 0...h {
                let i=y*w+x
                if y<h,abs(Int(first[i])-Int(second[i]))>47 {continue}
                defer {start=y+1}
                let height=y-start
                guard (lower...upper).contains(height) else {continue}
                let stroke=CGRect(x:x,y:start,width:1,height:height)
                let center=a.bounds.minY+(box.minY+stroke.midY)/sy
                guard abs(center-point.y)<=12 else {continue}
                if let last=strokes.last,last.maxX==stroke.minX,abs(last.midY-stroke.midY)<2.1 {
                    strokes[strokes.count-1]=last.union(stroke)
                } else {strokes.append(stroke)}
                if strokes.count>1 {return nil}
            }
        }
        guard let r=strokes.first,r.width<=max(2,ceil(2*sx)) else {return nil}
        // A changing label, focus border or moving poster is not a blinking
        // insertion point. Compare surrounding pixels on both sides.
        let left=max(0,Int(r.minX)-Int(24*sx)),right=min(w,Int(r.maxX)+Int(100*sx))
        var changed=0
        for y in max(0,Int(r.minY)-2)..<min(h,Int(r.maxY)+2) {
            for x in left..<right where x<Int(r.minX)-1 || x>Int(r.maxX) {
                let i=y*w+x
                if abs(Int(first[i])-Int(second[i]))>32 {changed+=1}
            }
        }
        guard changed<=max(3,Int(sx*sy*5)) else {return nil}
        let found=CGPoint(x:a.bounds.minX+(box.minX+r.midX)/sx,y:a.bounds.minY+(box.minY+r.midY)/sy)
        return page.includes(found) ? found:nil
    }
}
