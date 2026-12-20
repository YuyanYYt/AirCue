import Foundation
// Only synthetic content enters the selected model. A real Session supplies
// observation, parser, fallback, execution, history and the verification loop.
@main @MainActor struct LivePractice {
    static func main() async throws {
        let ark=CommandLine.arguments.contains("--ark")
        let names=CommandLine.arguments.dropFirst().filter{!$0.hasPrefix("--")}
        guard let endpoint=ark ? Optional(ArkSpeech.planURL):readLine(),let key=readLine() else {throw DiveError("No connection")}
        let client=ModelClient()
        for name in names {
            let root=URL(fileURLWithPath:".build/fixture-\(UUID().uuidString)",isDirectory:true)
            let state=Session(directory:root,ephemeral:true,client:client,
                              resolveProvider:{try Provider($0,token:key)})
            state.prefs.endpoint=endpoint
            state.prefs.arkVision=ark
            state.prefs.mini=name.hasSuffix("-mini")
            state.prefs.fast=name
            state.prefs.pace = .fast
            if CommandLine.arguments.contains("--balanced") {state.prefs.balanced=name;state.prefs.pace = .balanced}
            state.prefs.thinking = .off
            state.prefs.effectiveToolCalls = !CommandLine.arguments.contains("--json")
            state.prefs.maxSteps=7
            guard state.prefs.model==name else {throw DiveError("Model mismatch")}
            state.configured=true
            state.start(simulation:true)
            let started=Date()
            while state.busy {
                if state.pending != nil || -started.timeIntervalSinceNow>80 {
                    state.stop()
                    break
                }
                try await Task.sleep(for:.milliseconds(20))
            }
            state.timeline.flush()
            let raw=try String(contentsOf:state.timeline.url!,encoding:.utf8)
            let entries=try raw.split(separator:"\n").map {try JSONSerialization.jsonObject(with:Data($0.utf8)) as! [String:Any]}
            let actions=entries.filter{$0["stage"] as? String=="model"}
            let end=entries.last ?? [:]
            let out:[String:Any]=["model":name,"format":state.prefs.effectiveToolCalls ? "tools":"json","modes":actions.compactMap{$0["outcome"] as? String},
              "plan_ms":actions.compactMap{$0["duration_ms"] as? Double},"total_ms":end["duration_ms"] ?? -1,
              "retry":entries.filter{$0["stage"] as? String=="model.retry"}.count,
              "confirmed":entries.contains{$0["stage"] as? String=="confirm"},
              "verified":state.phase == .finished(.completed) && state.records.first?.state == .completed,
              "events":entries.count]
            let result=try JSONSerialization.data(withJSONObject:out,options:[.sortedKeys])
            FileHandle.standardOutput.write(result+Data([10]))
        }
    }
}
