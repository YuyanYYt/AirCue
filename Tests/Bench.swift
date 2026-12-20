import Foundation
@main struct Bench {
    static func main() async throws {
        let ark = CommandLine.arguments.contains("--ark")
        guard let endpoint = ark ? Optional(ArkSpeech.planURL) : readLine(),
              let key=readLine() else { throw DiveError("Missing connection") }
        let modelNames=CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--") }
        let modelClient=ModelClient()
        for name in modelNames {
            var prefs=Preferences()
            prefs.endpoint=endpoint
            if ark {
                prefs.arkVision = true
                prefs.mini = name.hasSuffix("-mini")
                guard prefs.model == name else {throw DiveError("Unexpected Ark model")}
            } else { prefs.pace = .balanced; prefs.balanced=name }
            prefs.toolCalls = !CommandLine.arguments.contains("--json")
            let provider=try Provider(prefs,token:key)
            var practice=Practice()
            var trace=[String]()
            let start=Date()
            do {
                var verified = false
                for turn in 1...5 {
                    let frame=try practice.render()
                    let t=Date()
                    let a=try await modelClient.plan(provider:provider,goal:Practice.goal,frame:frame,history:trace,apps:["练习会话"])
                    let ms=Int(-t.timeIntervalSinceNow*1000)
                    print(name,turn,ms,a.kind.rawValue,a.id ?? 0)
                    if a.kind == .done {
                        guard practice.count==1,practice.sent=="明天下午三点见" else {throw DiveError("premature done")}
                        verified = true
                        print("SUCCESS",name,Int(-start.timeIntervalSinceNow*1000));break
                    }
                    guard a.kind != .ask else { throw DiveError("unexpected ask") }
                    let item=try a.target(in:frame).flatMap { practice.hit($0,in:frame) }
                    let policy=try Core.review(LocalReview(action:a,bundle:frame.bundle,role:item?.role ?? frame.ax.focusedRole,
                                                          label:item?.label ?? "",secure:false,strict:false,expected_app:false,
                                                          explicit_text:a.text.map { Practice.goal.contains($0) } ?? false))
                    guard policy.decision != .block else { throw DiveError("blocked") }
                    let sent=practice.count
                    try practice.perform(a,in:frame)
                    if practice.count > sent && policy.decision != .allow { throw DiveError("direct mode interrupted") }
                    trace.append("\(a.evidence(in:frame)) · 已执行，检查新画面")
                }
                if !verified {throw DiveError("step limit")}
            } catch { print(name,"FAIL",error.localizedDescription.redacted) }
        }
    }
}
