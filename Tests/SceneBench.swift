import AppKit
import Foundation

// No event executor is linked to the harness entry point. Only the offscreen
// fixtures are sent. Report timings and coordinates, never raw model content.
@main struct SceneBench {
    struct TaskCase:Sendable {
        let name:String
        let frame:Observation
        let goal:String
        let target:CGRect
    }
    static func fixtures(balanced:Bool) throws -> [TaskCase] {
        var cases=[TaskCase]()
        for variant in 0...1 {
            for fixture in try VisionScenes.make(variant:variant) {
                let box=CGRect(x:0,y:0,width:fixture.image.width,height:fixture.image.height)
                let ax=AXContext(windowTitle:"",windowFrame:box,items:[],focusedRole:"",secure:false,focusedFrame:nil)
                let frame=Observation(pid:0,bundle:"local.fixture",name:"模拟界面",windowID:0,bounds:box,ax:ax,
                    picture:try Picture(fixture.image),captured:Date())
                func add(_ name:String,_ goal:String,_ target:CGRect) {
                    cases.append(.init(name:"\(name)-\(variant)",frame:frame,goal:goal,target:target))
                }
                if !CommandLine.arguments.contains("--challenge") {
                    add(fixture.name,fixture.goal,fixture.target)
                } else if fixture.name == "play" {
                    add("studio","只单击棉花乐团的《南岛来信》伴奏版所对应的播放图标。",fixture.target.offsetBy(dx:0,dy:136))
                    add("live","帮我点季小秋《南岛来信》现场版那一行的播放按钮，不是原版。",fixture.target.offsetBy(dx:0,dy:68))
                    add("transport","单击窗口最底部的播放器播放图标，继续上次收听的歌曲。",CGRect(x:494,y:590,width:40,height:40))
                } else if fixture.name == "contact" {
                    let index=variant==0 ? 4:1
                    add("group","点开小林的项目群，不要点他的私聊。",CGRect(x:0,y:CGFloat(111+index*73),width:fixture.target.width,height:73))
                    add("homophone","请单击小琳的会话，王字旁的琳。",CGRect(x:0,y:257,width:fixture.target.width,height:73))
                } else if fixture.name == "search" {
                    let index=variant==0 ? 2:3
                    let title=variant==0 ? "十二场雨":"星河旅店"
                    add("cover","点一下正在热播中《\(title)》的封面。",CGRect(x:32+244*index,y:454,width:228,height:125))
                }
            }
        }
        let frame=try Practice(focused:true,draft:"明天下午三点见").render(includeAX:false)
        if !CommandLine.arguments.contains("--challenge") {
            cases.append(.init(name:"send",frame:frame,goal:"确认消息已经写好，只单击一次发送按钮。",target:Practice.send))
        }
        guard balanced else {return cases}
        return try cases.map { source in
            let old=source.frame
            let size=DesktopCapture.dimensions(old.bounds,limit:Pace.balanced.imageLimit)
            guard let c=CGContext(data:nil,width:size.width,height:size.height,bitsPerComponent:8,bytesPerRow:0,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)
            else {throw DiveError("invalid synthetic frame")}
            c.interpolationQuality = .high
            c.draw(old.picture.image,in:CGRect(x:0,y:0,width:size.width,height:size.height))
            guard let image=c.makeImage() else {throw DiveError("render error")}
            let next=Observation(pid:0,bundle:old.bundle,name:old.name,windowID:0,bounds:old.bounds,ax:old.ax,
                                 picture:try Picture(image),captured:Date())
            return TaskCase(name:source.name,frame:next,goal:source.goal,target:source.target)
        }
    }

    static func nativeGUI(_ test:TaskCase,provider:Provider) async throws -> Action {
        let session=URLSession(configuration:.ephemeral,delegate:StopRedirects(),delegateQueue:nil)
        defer {session.invalidateAndCancel()}
        let image="data:image/jpeg;base64,"+test.frame.picture.jpeg.base64EncodedString()
        let normalized=provider.preferences.model.hasSuffix("-2026-02-26")
        let dimensions=normalized ? "1000×1000，两个方向均为 0 到 1000 的归一化坐标":"\(test.frame.picture.image.width)×\(test.frame.picture.image.height)，使用实际图像像素坐标"
        let instructions="""
        你是桌面操作助手。根据最新界面和用户目标选择一个操作。坐标原点在左上，向右和向下递增。屏幕尺寸为 \(dimensions)。
        <tools>
        {"type":"function","function":{"name":"computer_use","description":"单击指定坐标","parameters":{"type":"object","properties":{"action":{"type":"string","enum":["left_click"]},"coordinate":{"type":"array","items":{"type":"integer"},"minItems":2,"maxItems":2}},"required":["action","coordinate"]}}}
        </tools>
        先用 Action 简述操作，再输出一个 <tool_call> 标签，内容为 JSON 对象，包含 name 和 arguments，最后以 </tool_call> 结束。
        """
        let parts:[[String:Any]]=[["type":"text","text":test.goal],["type":"image_url","image_url":["url":image]]]
        var request=try ModelClient().request(provider:provider,input:test.goal,image:nil)
        var body:[String:Any]=["messages":[["role":"system","content":instructions],["role":"user","content":parts]],"model":provider.preferences.model,"max_tokens":256,"temperature":0,"stream":false]
        if normalized {body["enable_thinking"]=false}
        request.httpBody=try JSONSerialization.data(withJSONObject:body)
        request.timeoutInterval=16
        let (data,res)=try await session.data(for:request)
        let status=(res as? HTTPURLResponse)?.statusCode ?? 0
        guard status==200 else {throw DiveError("HTTP \(status)")}
        guard let o=try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let choice=(o["choices"] as? [[String:Any]])?.first,
              let msg=choice["message"] as? [String:Any],let text=msg["content"] as? String,
              text.components(separatedBy:"<tool_call>").count==2,
              let start=text.range(of:"<tool_call>"),let end=text.range(of:"</tool_call>"),start.upperBound<end.lowerBound,
              let tool=try JSONSerialization.jsonObject(with:Data(text[start.upperBound..<end.lowerBound].utf8)) as? [String:Any],
              tool["name"] as? String=="computer_use",let args=tool["arguments"] as? [String:Any],
              args["action"] as? String=="left_click",let xy=args["coordinate"] as? [Int],xy.count==2 else {throw DiveError("invalid-action")}
        let size=normalized ? CGSize(width:1000,height:1000):CGSize(width:test.frame.picture.image.width,height:test.frame.picture.image.height)
        let point=CGPoint(x:xy[0],y:xy[1])
        guard point.x>=0,point.y>=0,point.x<=size.width,point.y<=size.height else {throw DiveError("invalid-coordinates")}
        let p=UnitPoint(point,in:CGRect(origin:.zero,size:size))
        return Action(kind:.click,x:p.x,y:p.y)
    }
    static func evaluate(_ test:TaskCase,name:String,url:String,key:String,client:ModelClient,mode:String) async -> Bool {
        var prefs=Preferences()
        prefs.endpoint=url
        prefs.fast=name
        prefs.pace = .fast
        if CommandLine.arguments.contains("--balanced") {prefs.balanced=name;prefs.pace = .balanced}
        prefs.thinking=mode=="low" ? .low:.off
        prefs.effectiveToolCalls=mode != "json"
        var row:[String:Any]=["model":name,"scene":test.name,"mode":name.hasPrefix("gui-plus") ? "native":mode,"hit":false]
        row["width"]=test.frame.picture.image.width
        let start=DispatchTime.now().uptimeNanoseconds
        var eligible=true
        do {
            let provider=try Provider(prefs,token:key)
            let action:Action
            if name.hasPrefix("gui-plus") {action=try await nativeGUI(test,provider:provider)}
            else {action=try await client.plan(provider:provider,goal:test.goal,frame:test.frame,history:[],apps:[test.frame.name])}
            row["kind"]=action.kind.rawValue
            if action.kind == .click,(action.count ?? 1)==1,action.button != "right",let point=try action.target(in:test.frame) {
                row["hit"]=test.target.contains(point)
                row["pixel"]=[Int(point.x.rounded()),Int(point.y.rounded())]
                row["distance"]=Int(hypot(point.x-test.target.midX,point.y-test.target.midY).rounded())
            }
        } catch {
            let e=error.localizedDescription
            if let r=e.range(of:#"(?:400|401|403|404|422|429|500|502|503)"#,options:.regularExpression) {
                row["error"]=String(e[r])
                eligible=false
            } else if e.contains("限流") {row["error"]="rate";eligible=false}
            else if error is URLError {row["error"]="network"}
            else {
                row["error"]="format";row["error_type"]=String(describing:type(of:error))
                if let reason=["模型未提供动作工具名。":"missing_name","模型返回了未声明的工具名。":"wrong_name","模型未提供动作参数。":"missing_args"][e] {
                    row["format_reason"]=reason
                }
            }
        }
        row["ms"]=Int((DispatchTime.now().uptimeNanoseconds-start)/1000000)
        if let json=try? JSONSerialization.data(withJSONObject:row,options:[.sortedKeys]) {
            FileHandle.standardOutput.write(json+Data([10]))
        }
        return eligible
    }
    static func main() async throws {
        guard let url=readLine(),let key=readLine() else {throw DiveError("Missing workspace")}
        let args=CommandLine.arguments.dropFirst()
        var models=args.filter{!$0.hasPrefix("--")}
        let mode=args.contains("--json") ? "json":args.contains("--low") ? "low":"off"
        let cases=try fixtures(balanced:args.contains("--balanced"))
        let client=ModelClient()
        for test in cases {
            let batch=models
            for idx in stride(from:0,to:batch.count,by:2) {
                let pair=batch[idx..<min(idx+2,batch.count)]
                await withTaskGroup(of:(String,Bool).self) { group in
                    for model in pair {
                        group.addTask {
                            (model,await evaluate(test,name:model,url:url,key:key,client:client,mode:mode))
                        }
                    }
                    for await (model,eligible) in group where !eligible {models.removeAll{$0==model}}
                }
            }
            if args.contains("--once") {break}
            if let first=models.first {models=Array(models.dropFirst())+[first]}
        }
    }
}
