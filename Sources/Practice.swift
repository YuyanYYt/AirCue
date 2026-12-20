import AppKit

/// A self-contained, inert window for trying the *same* vision and policy
/// pipeline before macOS permissions are granted. Never forwards a real event.
struct Practice {
    static let goal = "在练习会话给小林发送「明天下午三点见」，发送后检查结果。"
    static let size = CGSize(width:900,height:560)
    static let box = CGRect(x:242,y:427,width:614,height:52)
    static let send = CGRect(x:746,y:492,width:110,height:44)
    var focused = false
    var draft = ""
    var sent = ""
    private(set) var count = 0

    func render(includeAX: Bool = true) throws -> Observation {
        let w=Int(Self.size.width),h=Int(Self.size.height)
        guard let c=CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,
                              space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw DiveError("无法生成练习窗口。") }
        let bounds=CGRect(origin:.zero,size:Self.size)
        func fill(_ box:CGRect,_ hex:Int,_ radius:CGFloat=0) {
            c.setFillColor(color(hex).cgColor)
            let r=CGRect(x:box.minX,y:CGFloat(h)-box.maxY,width:box.width,height:box.height)
            c.addPath(CGPath(roundedRect:r,cornerWidth:radius,cornerHeight:radius,transform:nil))
            c.fillPath()
        }
        func color(_ n:Int)->NSColor{
            NSColor(srgbRed:CGFloat((n>>16)&255)/255,green:CGFloat((n>>8)&255)/255,blue:CGFloat(n&255)/255,alpha:1)
        }
        func label(_ s:String,_ x:CGFloat,_ y:CGFloat,_ size:CGFloat,_ hex:Int,_ bold:Bool=false) {
            let attrs:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:size,weight:bold ? .semibold : .regular),.foregroundColor:color(hex)]
            let line=CTLineCreateWithAttributedString(NSAttributedString(string:s,attributes:attrs))
            c.textPosition=CGPoint(x:x,y:CGFloat(h)-y-size)
            CTLineDraw(line,c)
        }
        fill(bounds,0xF7F8FA)
        fill(CGRect(x:0,y:0,width:210,height:560),0xECEEF2)
        label("练习会话",24,23,20,0x18191B,true)
        fill(CGRect(x:12,y:78,width:186,height:68),0xE1E8F5,12)
        label("小林",31,89,18,0x1C1E22,true)
        label("仅在本机模拟",31,115,13,0x5F6673)
        label("小林",242,21,22,0x141518,true)
        label("AirCue  ·  演练窗口",650,26,15,0x6B707B)
        fill(CGRect(x:210,y:66,width:690,height:1),0xDFE3EA)
        fill(CGRect(x:242,y:104,width:251,height:51),0xECEEF2,14)
        label("我们什么时候见面？",260,117,19,0x1C1E22)
        if !sent.isEmpty {
            fill(CGRect(x:574,y:204,width:282,height:52),0x007AFF,14)
            label(String(sent.prefix(13)),590,218,18,0xFFFFFF)
            label("已发送",795,266,15,0x5F6673)
        }
        fill(CGRect(x:210,y:400,width:690,height:160),0xFFFFFF)
        fill(Self.box,focused ? 0x007AFF : 0xCFD4DD,10)
        fill(Self.box.insetBy(dx:2,dy:2),0xFFFFFF,8)
        label(draft.isEmpty ? (focused ? "│" : "输入消息…") : String(draft.prefix(28)) + (focused ? "│" : ""),257,440,18,draft.isEmpty && !focused ? 0x8E929B : 0x18191B)
        label("只在练习窗口中显示",245,502,15,0x6B707B)
        fill(Self.send,draft.isEmpty ? 0x9CBDE8 : 0x007AFF,11)
        label("发送",782,502,19,0xFFFFFF,true)
        guard let image=c.makeImage() else { throw DiveError("无法生成练习图像。") }
        let ax=AXContext(windowTitle:"小林 · 练习会话",windowFrame:bounds,items: includeAX ? [
            AXItem(id:1,role:"AXTextField",label:"输入消息",frame:Self.box,canPress:false),
            AXItem(id:2,role:"AXButton",label:"发送",frame:Self.send,canPress:true)] : [],
            focusedRole:focused ? "AXTextField" : "AXWindow",secure:false,focusedFrame:focused ? Self.box : nil)
        return Observation(pid:0,bundle:"local.aircue.practice",name:"练习会话",windowID:0,bounds:bounds,ax:ax,
                           picture:try Picture(image),captured:Date())
    }

    func hit(_ point:CGPoint, in frame: Observation) -> AXItem? {
        frame.ax.items.first(where: { $0.frame.contains(point) })
    }
    mutating func perform(_ a: Action, in frame: Observation) throws {
        switch a.kind {
        case .click,.clickElement:
            guard let p=try a.target(in:frame) else { throw DiveError("演练中没有该控件。") }
            if Self.box.contains(p) { focused=true }
            else if Self.send.contains(p) { try deliver() }
            else { throw DiveError("模型没有点中练习控件。") }
        case .text:
            guard focused, let text=a.text else { throw DiveError("练习输入框尚未获得焦点。") }
            draft += text
        case .key where a.keys == ["RETURN"] && focused: try deliver()
        case .wait,.inspect: break
        default: throw DiveError("练习窗口只支持点击、输入和模拟发送。")
        }
    }
    private mutating func deliver() throws {
        guard !draft.isEmpty, count==0 else { throw DiveError("已阻止空消息或重复发送。") }
        sent=draft
        count+=1
        draft=""
        focused=false
    }
}

