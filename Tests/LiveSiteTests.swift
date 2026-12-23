import Foundation

@MainActor enum LiveSiteTests {
    static func run() async throws {
        let browser=AppTarget(id:"test.browser",name:"Orchid Browser",path:URL(fileURLWithPath:"/demo/Orchid.app"),defaultBrowser:true)
        let utterance="在幺六八八里面帮我搜索袜子"
        guard let task=BrowserTask.parse(utterance,in:browser),let site=task.destination else {
            throw Failure.failed("site and query were lost")
        }
        try check(site=="幺六八八" && task.search?.command.query=="袜子" && task.route(blank:true) == .page,
                  "keep the spoken site separate from the exact query, even on an empty tab")
        let grounded=BrowserTask.livePage(site:"1688",query:"鞋子",goal:utterance,in:browser)
        try check(grounded==task,"preserve explicit spoken site and search despite a rewritten suggestion")
        let compound=BrowserTask.livePage(site:"other.example",query:"wrong",
            goal:"在书库里搜索“星空”，然后播放第8集",in:browser)
        try check(compound?.destination=="书库" && compound?.search?.command.query=="星空" &&
                  compound?.search?.followUp=="然后播放第8集" && compound?.open==false,
                  "keep the original follow-up action and on-page constraint")
        let unusual=BrowserTask.livePage(site:"Orchid",query:"CELESTE",goal:"查查兰花馆有没有 Celeste 这部作品",in:browser)
        try check(unusual?.needsSiteReview==true && unusual?.route(blank:true) == .page && unusual?.open==false &&
                  unusual?.search?.command.query=="Celeste","new phrasing uses an untrusted semantic suggestion and the user's spelling")
        try check(BrowserTask.livePage(site:"Orchid",query:"wrong",goal:"查查兰花馆有没有 Celeste 这部作品",in:browser)==nil,
                  "never write an unrelated proposed query")
        let constrained=BrowserTask.livePage(site:"other.example",query:"item.test",
                                            goal:"替我确认 books.example 有没有 item.test",in:browser)
        try check(constrained?.destination=="books.example" && constrained?.search?.command.query=="item.test",
                  "preserve a literal domain in unfamiliar phrasing, independently from the query")
        try check(BrowserTask.livePage(site:"Orchid",query:"星空",goal:"在地址栏搜索星空",in:browser)==nil,
                  "a suggestion cannot override an explicit web request")
        func surface(_ host:String?,document:Int?=1)->BrowserSurface {
            BrowserSurface(content:CGRect(x:0,y:125,width:1080,height:720),host:host,document:document,blank:false,window:4)
        }
        let shop=surface("www.1688.com")
        let title="阿里巴巴 1688 首页"
        try check(!BrowserTask.matchesPage(site,title:title,host:shop.host),"legacy site routing is unchanged")
        try check(BrowserTask.liveSiteEvidence(site,title:title,page:shop) == .needsVision,"numeric speech variant needs the current screen")
        try check(BrowserTask.liveSiteEvidence("1688",title:title,page:shop) == .verified,"retain an unambiguous native shortcut")
        try check(BrowserTask.liveSiteEvidence("星河书架",title:"Constellation Library",page:surface("books.orchid.example")) == .needsVision,
                  "unfamiliar multilingual site")
        try check(BrowserTask.liveSiteEvidence("Orchid",title:"Orchid",page:surface("orchid.other.example")) == .needsVision,
                  "a self-claimed brand is not sufficient for auto-fill")
        try check(BrowserTask.liveSiteEvidence("books.example",title:"Library",page:surface("WWW.BOOKS.EXAMPLE")) == .verified,
                  "case-insensitive explicit host")
        for badHost in ["books.example.spoof.test","notbooks.example","elsewhere.test"] {
            try check(BrowserTask.liveSiteEvidence("books.example",title:"books.example",page:surface(badHost)) == .blocked,
                      "an explicit host cannot be overridden by a title or by the model")
        }
        try check(!BrowserTask.hasSearchTitle("Orchid Research Library"),"an embedded marker is not a search results title")
        for resultTitle in ["1688 - 搜索结果","幺六八八 - Example Search","搜索结果：幺六八八","Results for 1688"] {
            try check(BrowserTask.liveSiteEvidence(site,title:resultTitle,page:surface("engine.example")) == .blocked,
                      "an engine results page does not establish site identity")
        }
        let blank=BrowserSurface(content:shop.content,host:shop.host,document:shop.document,blank:true)
        let hidden=BrowserSurface(content:.zero,host:shop.host,document:shop.document,blank:false)
        for unknown in [blank,hidden,surface(nil),surface("books.example",document:nil),surface("site.test/path?key=private")] {
            try check(BrowserTask.liveSiteEvidence(site,title:title,page:unknown) == .blocked,"no trusted active host or document")
        }
        let review=LiveSiteReview(host:"www.1688.com",utterance:utterance)
        try check(review.observation.contains(utterance) && review.observation.contains("www.1688.com"),
                  "send the host and the original transcription with this visual step")
        let click=Action(kind:.click,x:420,y:260)
        let body=CGPoint(x:450,y:260)
        func permitted(_ action:Action,_ status:String?="matched",at point:CGPoint?=nil,more:Bool=false)->Bool {
            LiveSiteReview.permits(status:status,action:action,point:point ?? body,page:shop,hasMore:more)
        }
        try check(permitted(click),"matched on-page target")
        for status in [nil,"different","uncertain","unknown"] {
            try check(!permitted(click,status),"missing or negative decision fails closed")
        }
        for action in [Action(kind:.ask),Action(kind:.done),Action(kind:.text,text:"袜子"),Action(kind:.key,keys:["CMD","L"]),
                       Action(kind:.activate,app:"other"),Action(kind:.search,text:"袜子"),Action(kind:.clickElement,id:2),
                       Action(kind:.click,x:420,y:260,count:2),Action(kind:.click,x:420,y:260,button:"right")] {
            try check(!permitted(action),"a site decision does not authorize \(action.kind)")
        }
        try check(!permitted(click,at:CGPoint(x:450,y:50)) && !permitted(click,more:true),
                  "reject browser chrome and multi-action replies")
        try check(LiveSiteReview.permitsResult(click,point:body,page:shop,readOnly:false) &&
                  !LiveSiteReview.permitsResult(click,point:body,page:shop,readOnly:true) &&
                  !LiveSiteReview.permitsResult(click,point:CGPoint(x:450,y:50),page:shop,readOnly:false) &&
                  !LiveSiteReview.permitsResult(Action(kind:.key,keys:["CMD","L"]),point:nil,page:shop,readOnly:false),
                  "a requested result click cannot turn into a second submission or leave page content")
        try check(shop.check(surface("elsewhere.test"),beforeInput:true) == .differentSite &&
                  shop.check(surface("www.1688.com",document:2),beforeInput:true) == .differentPage,
                  "switching tabs or documents invalidates visual permission")
        try check(!shop.allows(Action(kind:.text,text:"袜子"),point:nil,query:"袜子",entered:false,verifiedFocus:false),
                  "a missing focus cannot authorize input")
        try checkSiteReply()
        print("PASS Live site evidence, spoken website aliases, guarded in-page search")
    }

    private static func checkSiteReply() throws {
        let matched=#"{"kind":"click","x":420,"y":260,"site_status":"matched"}"#
        func chat(_ content:String)throws->ReplyStream {
            var reply=ReplyStream()
            let message:[String:Any]=["message":["content":content],"finish_reason":"stop"]
            try reply.add(JSONSerialization.data(withJSONObject:["choices":[message]]))
            return reply
        }
        var tool=ReplyStream()
        try tool.add(JSONSerialization.data(withJSONObject:["type":"response.function_call_arguments.done",
            "call_id":"site","name":"operate","arguments":matched]))
        try check(tool.siteStatus()==nil,"an unfinished tool call has no usable site decision")
        try tool.add(Data(#"{"type":"response.completed"}"#.utf8))
        for reply in [try chat(matched),tool] {
            let commands=try reply.commands()
            guard commands.count==1,case .action(let action)=commands[0] else {
                throw Failure.failed("site status must not produce a second action")
            }
            try check(reply.siteStatus()=="matched" && action.isVisualTap && action.x==420 && action.y==260,
                      "one visual response preserves the site decision and exact action")
        }
        for invalid in [#"{"kind":"click","x":420,"y":260}"#,
                        #"{"site_status":"confirmed"}"#,
                        #"{"kind":"click","site_status":"different","site_status":"matched"}"#,
                        #"{"kind":"click","metadata":{"site_status":"matched"}}"#] {
            try check(try chat(invalid).siteStatus()==nil,"missing, unknown, duplicated or nested site status is not proof")
        }
    }
}
