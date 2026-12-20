import AppKit
import Foundation

enum PageInputTests {
    static let bounds=CGRect(x:-1200,y:30,width:1200,height:720)
    static let point=CGPoint(x:-583,y:152)
    static let page=BrowserSurface(content:CGRect(x:-1200,y:125,width:1200,height:625),host:"books.example",document:9,blank:false,window:7)
    static func frame(_ xs:[Int],width:Int=2,window:CGWindowID=7,role:String="",title:String="书库",
                      text:String="",suggestion:Bool=false,animated:Bool=false,scale:Int=1) throws -> Observation {
        let ctx=CGContext(data:nil,width:1200*scale,height:720*scale,bitsPerComponent:8,bytesPerRow:0,
                          space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.scaleBy(x:CGFloat(scale),y:CGFloat(scale))
        ctx.setFillColor(CGColor(gray:0.93,alpha:1));ctx.fill(CGRect(x:0,y:0,width:1200,height:720))
        ctx.setFillColor(CGColor(gray:animated ? 0.83:0.19,alpha:1));ctx.fill(CGRect(x:0,y:0,width:1200,height:462))
        ctx.setFillColor(CGColor(gray:1,alpha:1));ctx.fill(CGRect(x:391,y:578,width:442,height:40))
        ctx.setFillColor(CGColor(gray:0.15,alpha:1))
        for x in xs {ctx.fill(CGRect(x:x,y:589,width:width,height:18))}
        if !text.isEmpty {
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:[
                .font:NSFont.systemFont(ofSize:18,weight:.medium),.foregroundColor:NSColor.black]))
            ctx.textPosition=CGPoint(x:408,y:suggestion ? 552:591)
            CTLineDraw(line,ctx)
        }
        let ax=AXContext(windowTitle:title,windowFrame:bounds,items:[],focusedRole:role,secure:false,focusedFrame:nil)
        return Observation(pid:8,bundle:"test.library",name:"书库",windowID:window,bounds:bounds,
                           ax:ax,picture:try Picture(ctx.makeImage()!),captured:Date())
    }

    static func run() async throws {
        let base=try frame([]),visible=try frame([408],animated:true)
        func find(_ frame:Observation)->CGPoint? {PageCaret.locate(in:base,and:frame,near:point,page:page)}
        let anchor=try checkAnchor(find(visible))
        try check(abs(anchor.x+791)<1.1 && abs(anchor.y-152)<1.1,"negative desktop coordinates")
        try check(find(base)==nil,"no blink")
        try check(try find(frame([408,435]))==nil && find(frame([408],width:6))==nil,"reject multiple or thick changes")
        try check(try find(frame([408],window:8))==nil && find(frame([408],title:"另一个标签"))==nil,"changed page")
        try check(try find(frame([408],role:"AXTextArea"))==nil,"foreign focus")
        try check(try PageCaret.locate(in:frame([],scale:2),and:frame([408],scale:2),near:point,page:page) != nil,"retina caret")
        try check(PageCaret.locate(in:base,and:visible,near:CGPoint(x:-580,y:89),page:page)==nil,"toolbar cannot be keyboard focus")
        print("PASS focused page row, caret without AX, animation, Retina, tab/role/toolbar changes")
        if ProcessInfo.processInfo.environment["CPT_LOCAL_VISION"]=="1" {
            let term="名侦探柯南"
            let typed=try frame([],text:term,scale:2)
            let lines=await VisualSearch.lines(in:typed,region:VisualSearch.region(around:anchor,in:bounds),timeout:4000)
            try check(!lines.isEmpty,"local Vision is available")
            let ok=await VisualSearch.contains(term,near:anchor,in:typed,inside:page.content)
            let wrong=await VisualSearch.contains("名侦探",near:anchor,in:typed,inside:page.content)
            let suggested=await VisualSearch.contains(term,near:anchor,in:try frame([],text:term,suggestion:true,scale:2),inside:page.content)
            try check(ok && !wrong && !suggested,"only the visible exact in-field query is a receipt")
            print("PASS local Vision exact Chinese query, reject partial value and suggestion")
        }
    }
    private static func checkAnchor(_ candidate:CGPoint?) throws -> CGPoint {
        guard let candidate else {throw Failure.failed("missing caret")}
        return candidate
    }
}
