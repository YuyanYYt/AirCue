import Foundation

enum SpeechCommandsTests {
    private enum Failure:Error {case unexpected(String,[String],[String])}
    private static func spokenPrefixes() throws {
        let tasks="帮我打开浏览器，搜索林俊杰，点击第一个，然后关闭浏览器。\n再帮我打开我的苹果音乐，搜索孙燕姿的《绿光》。"
        let cases=[
            ("首先，"+tasks,tasks),
            ("首先，",""),
            ("嗯，好，首先请帮我打开示例","请帮我打开示例"),
            ("第一步：搜索林俊杰","搜索林俊杰"),
            ("第二步，在示例里搜索春天","在示例里搜索春天"),
            ("（三）点击第一个","点击第一个"),
            ("1. 关闭浏览器","关闭浏览器"),
            ("最后，帮我输入“首先，打开浏览器”","帮我输入“首先，打开浏览器”")
        ]
        for (source,goal) in cases {
            let actual=SpokenPrefix.clean(source)
            guard actual==goal else {throw Failure.unexpected(source,[actual],[goal])}
        }
        for source in ["输入“首先，打开浏览器”","「第一步，点击第一个」","首先，不要打开浏览器",
                       "先别关掉窗口","第一步，请不要搜索","第一，风景很好","首先，在花园里散步","第一","第一个","2.",
                       "然后帮我搜索春天","  搜索首先出现的词  ","回复：第一步，打开浏览器"] {
            let actual=SpokenPrefix.clean(source)
            guard actual==source else {throw Failure.unexpected(source,[actual],[source])}
        }
    }
    private static func continuousRecognition() throws {
        func packet(_ text:String,_ start:Int,final:Bool=false,useTime:Bool=true) throws -> SpeechPacket {
            var sentence:[String:Any]=["text":text,"begin_time":start,"sentence_end":final]
            if !useTime {sentence["sentence_id"]=start}
            let data=try JSONSerialization.data(withJSONObject:["header":["task_id":"sample","event":"result-generated"],
                                                                  "payload":["output":["sentence":sentence]]])
            guard case let .update(value)=try BailianSpeech.parse(data,id:"sample") else {
                throw Failure.unexpected(text,[],["sentence"])
            }
            return value
        }
        let first=try packet("打开示例，然后输入",750)
        let drift=try packet("打开示例，然后输入",940)
        var cursor=TranscriptCursor()
        try check(first.sentenceIDIsTimestamp && cursor.update(first, speedProfile: .standard).isEmpty,"timestamp partial (standard)")
        try check(cursor.update(drift, speedProfile: .standard)==["打开示例"],"same early clause despite moving begin_time")
        var turboCursor=TranscriptCursor()
        try check(turboCursor.update(first)==["打开示例"],"ultraFast 1-hit early clause despite moving begin_time")
        try check(turboCursor.update(drift).isEmpty,"ultraFast does not replay early clause on drift")
        let revision=try packet("请打开示例。然后输入嗯",670,final:true)
        try check(cursor.update(revision)==["然后输入嗯"],"revised prefix aligned to its last characters")
        try check(try cursor.update(packet("请打开示例，然后输入嗯！",880,final:true)).isEmpty,"late revised timestamp is not an action")
        try check(try cursor.update(packet("搜索风景",890,final:true))==["搜索风景"],"distinct nearby sentence is still admitted")
        var stable=TranscriptCursor()
        let explicit=try packet("打开示例",1,final:true,useTime:false)
        try check(!explicit.sentenceIDIsTimestamp && stable.update(explicit)==["打开示例"],"declared sentence number wins")
        try check(try stable.update(packet("打开示例",2,final:true,useTime:false))==["打开示例"],"never fuzzy-match explicit IDs")

        var interruption=TranscriptCursor()
        try check(try interruption.update(packet("停一下，打开",260)).isEmpty && interruption.livePartial=="停一下","control clause only")
        interruption.commitLivePartial()
        try check(interruption.committed=="停一下" && interruption.livePartial==nil,"partial is acknowledged once")
        try check(try interruption.update(packet("停一下",280)).isEmpty && interruption.livePartial==nil,"no second live interruption")
        try check(try interruption.update(packet("停一下，打开示例",300,final:true))==["打开示例"],"keep command after interruption")
        var revised=TranscriptCursor()
        _=try revised.update(packet("停下",2))
        revised.commitLivePartial()
        try check(try revised.update(packet("停一下，然后打开示例。",8,final:true))==["然后打开示例"],"refined stop prefix")
        var ignored=TranscriptCursor()
        _=try ignored.update(packet("停一下",250))
        try check(try ignored.update(packet("停一下",260,final:true))==["停一下"],"unconsumed partial still reaches the final")
        var transport=TranscriptCursor()
        _=try transport.update(packet("停止",1))
        transport.commitLivePartial()
        try check(try transport.update(packet("停止播放",2,final:true))==["停止播放"],"never turn a stop into play")
        var parts=TranscriptCursor()
        _=parts.update(.init(text:"停一下",parts:[],last:false))
        parts.commitLivePartial()
        let stopPart=SpeechPart(text:"停一下",start:0,end:400,final:true)
        let nextPart=SpeechPart(text:"打开示例",start:440,end:970,final:true)
        try check(parts.update(.init(text:"停一下打开示例",parts:[stopPart,nextPart],last:true))==["打开示例"],"separate acoustic utterances")
        var quote=TranscriptCursor()
        _=quote.update(.init(text:"输入“",parts:[],last:false),settled:true)
        try check(quote.update(.init(text:"输入“停一下”",parts:[],last:true))==["停一下”"],"do not replay opening quotes")
        var local=TranscriptCursor()
        try check(local.update(.init(text:"打开示例",parts:[],last:false),settled:true)==["打开示例"],"local pause")
        try check(local.update(.init(text:"打开示",parts:[],last:false),settled:true).isEmpty,"shortened correction never replays")
        try check(local.update(.init(text:"打开示例，点击第二个",parts:[],last:true))==["点击第二个"],"local settle leaves the stream open")
        for request in ["不对不对，打开示例","改成示例，接着打开浏览器","不要打开示例，然后输入",
                        "取消上一条，然后打开示例","打开示例，打开示例","输入“新句子，然后打开示例”","搜索「春天，然后打开示例」"] {
            var pending=TranscriptCursor()
            let partial=SpeechPacket(text:request,parts:[],last:false)
            _=pending.update(partial)
            try check(pending.update(partial).isEmpty,"no premature split of \(request)")
        }
        for value in ["停一下","先别点","别发了","取消操作","算了","stop","Cancel"] {
            try check(SpeechBargeIn.isStop(value,partial:true),"allow deliberate live interruption")
        }
        try check(!SpeechBargeIn.isStop("停",partial:true) && SpeechBargeIn.isStop("停",partial:false),"single syllable only at final")
        try check(SpeechBargeIn.splitStop("停一下，打开示例")?.remainder=="打开示例","one-packet interruption and command")
        for value in ["暂停","暂停播放","停止播放","输入停一下","搜索停止","停一下这首歌","“停一下”","回复“停一下，打开示例”"] {
            try check(SpeechBargeIn.splitStop(value)==nil && !SpeechBargeIn.isStop(value,partial:true),"literal or media instruction")
        }
        print("PASS ASR timestamps, live interruption, final tails, revisions and dictation")
    }
    static func run() throws {
        try spokenPrefixes()
        try continuousRecognition()
        let browser=AppTarget(id:"test.default",name:"网页工具",path:URL(fileURLWithPath:"/demo/Browser.app"),defaultBrowser:true)
        let viewer=AppTarget(id:"test.viewer",name:"示例",path:URL(fileURLWithPath:"/demo/Viewer.app"))
        let apps=[browser,viewer]
        let start=Date(timeIntervalSinceReferenceDate:100)
        var commands=SpeechCommands()
        func expect(_ part:String,_ goal:[String],after:TimeInterval=0,reply:Bool=false) throws {
            let received=commands.accept(part,apps:apps,now:start.addingTimeInterval(after),expectReply:reply)
            guard received==goal else {throw Failure.unexpected(part,received,goal)}
        }
        for intro in ["然后帮我","再给我","麻烦你","接下来请你帮我"] {
            try expect(intro+"。",[])
            try expect("播放孙燕姿的《绿光》。",[intro+"播放孙燕姿的《绿光》"])
        }
        try expect("打开浏览器，搜索",["打开浏览器"])
        try expect("林俊杰",["搜索林俊杰"])
        try expect("然后搜索林俊杰的。",[])
        try expect("《江南》。",["然后搜索林俊杰的《江南》"])
        try expect("然后选择第一",[])
        try expect("个网站点击它",["然后选择第一个网站点击它"])
        try expect("然后帮我在示例里面搜索，",[])
        try expect("搜索风景",["然后帮我在示例里面搜索风景"])
        try expect("在示例里搜",[])
        try expect("春天",["在示例里搜春天"])
        try expect("在示例里搜索",[])
        try expect("切换至浏览器",["切换至浏览器"])
        try expect("搜索",[])
        try expect("在示例里搜索标题",["在示例里搜索标题"])
        try expect("输入“先走，",[])
        try expect("然后打开大门”",["输入“先走，然后打开大门”"])
        try expect("输入「搜索」",["输入「搜索」"])
        try expect("输入“",[])
        try expect("不要切换到浏览器”。",["输入“不要切换到浏览器”"])
        try expect("然后帮我",[])
        try expect("这一集的话大家可能都看过了",[])
        try expect("帮我搜索",[])
        try expect("算了",[])
        try expect("春天",[])
        try expect("然后搜索",[])
        try expect("不对，换成昨天",["不对，换成昨天"])
        try expect("再给我",[])
        try expect("播放第二项",["播放第二项"],after:13)
        try expect("春天",["春天"],after:14,reply:true)
        func revision(_ phrase:String,_ previous:String="搜索春天")->SpeechRevision? {
            SpeechRevision.parse(phrase,previous:previous,target:browser,apps:apps)
        }
        try check(revision("不对，改搜夏天。") == .replace("搜索夏天"),"replace only the unfinished search")
        try check(revision("换成夏天","在示例里面搜索春天") == .replace("在示例里搜索夏天"),"keep explicit search target")
        try check(revision("不对，打开示例") == .replace("打开示例"),"explicit redirection")
        try check(revision("取消上一条") == .cancel,"cancel last only")
        try check(revision("然后搜索夏天")==nil && revision("播放第一个")==nil,"independent clauses stay queued")
        try check(revision("输入“不对，改成夏天”")==nil && revision("改成夏天","发给小林春天")==nil,"do not replay messages")
        var stream=SpeechCommands()
        func heard(_ word:String,_ expected:[String],context:Bool=true) throws {
            let result=stream.accept(word,apps:apps,now:start,hasContext:context)
            guard result==expected else {throw Failure.unexpected(word,result,expected)}
        }
        try heard("加口字旁的嗯",[],context:false)
        try heard("加口字旁的嗯",["加口字旁的嗯"])
        try heard("是带三点水的那个偏旁",["是带三点水的那个偏旁"])
        try heard("换右边那个",["换右边那个"])
        try heard("那句写成这样",["那句写成这样"])
        try heard("这一集的话大家可能都看过了",[])
        try heard("输入",[])
        try check(stream.protectsDictation(at:start) && !stream.protectsDictation(at:start.addingTimeInterval(13)),"dictation protection expires")
        try heard("嗯",["输入嗯"])
        try heard("输入",[])
        try heard("停一下",["输入停一下"])
        try heard("帮我输入“",[])
        try check(stream.protectsDictation(at:start),"quoted payload remains protected")
        try heard("停一下，",[])
        try heard("然后打开示例”。",["帮我输入“停一下，然后打开示例”"])
        try heard("然后在示例视频的搜索框上",[])
        try heard("帮我搜索春天",["然后在示例视频的搜索框上帮我搜索春天"])
        try heard("在这个网站的搜索框里",[])
        try heard("请帮我搜索夏天",["在这个网站的搜索框里请帮我搜索夏天"])
        try heard("帮我播放春天第12",[])
        try heard("00集",["帮我播放春天第1200集"])
        try heard("点击《春天》然后播放",[])
        try heard("第1200集",["点击《春天》然后播放第1200集"])
        try heard("播放",["播放"])
        try heard("暂停播放",["暂停播放"])
        try heard("在示例中输入“播放第12”",["在示例中输入“播放第12”"])
        try heard("打开示例，然后打开示例",["打开示例"])
        try heard("打开示例，然后输入“打开另一个应用”",["打开示例","输入“打开另一个应用”"])
        try heard("打开浏览器，然后打开示例，搜索“春天”",["打开浏览器","打开示例，搜索“春天”"])
        try heard("打开浏览器，帮我搜索风景",["打开浏览器","帮我搜索风景"])
        try heard("打开示例然后搜索春天",["打开示例","搜索春天"])
        try heard("输入",[])
        try heard("切换到",["输入切换到"])
        print("PASS speech prefixes, search, dictation, corrections and expiry")
    }
}
