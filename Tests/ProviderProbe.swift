import Foundation

@main struct ProviderProbe {
    static func main() async throws {
        guard let endpoint=readLine(),let token=readLine() else { throw DiveError("缺少临时连接参数。") }
        var p=Preferences()
        p.endpoint=endpoint
        p.toolCalls = !CommandLine.arguments.contains("--json")
        let test = Practice(focused:true,draft:"明天下午三点见")
        let frame=try test.render(includeAX:false)
        try frame.picture.jpeg.write(to:URL(fileURLWithPath:".build/practice.jpg"))
        let client=ModelClient()
        for model in CommandLine.arguments.dropFirst().filter({ !$0.hasPrefix("--") }) {
            let start=Date()
            do {
                p.pace = .balanced
                p.balanced=model
                let provider=try Provider(p,token:token)
                let a=try await client.plan(provider:provider,goal:"只用坐标单击右下角蓝色的发送按钮，发送已填好的消息「明天下午三点见」给小林。",frame:frame,history:[],apps:["练习会话"])
                let hit=try a.target(in:frame).map { Practice.send.contains($0) } ?? false
                print(model,Int(-start.timeIntervalSinceNow*1000),"ms",a.kind.rawValue,a.x ?? 0,a.y ?? 0,"hit:",hit)
            } catch { print(model,"fail",error.localizedDescription.redacted) }
        }
    }
}
