import Foundation

enum WebScopeTests {
    static func run() throws {
        let browser=AppTarget(id:"test.browser",name:"星河 Explorer",path:URL(fileURLWithPath:"/demo/Explorer.app"),defaultBrowser:true)
        let other=AppTarget(id:"test.alt",name:"星野 BrowserKit",path:URL(fileURLWithPath:"/demo/BrowserKit.app"),handlesWeb:true)
        let viewer=AppTarget(id:"test.library",name:"星图书库",path:URL(fileURLWithPath:"/demo/Library.app"))
        let apps=[browser,other,viewer]
        let request="帮我打开浏览器，然后打开星图书库，搜索“春天”"
        for goal in [request,"用浏览器打开星图书库，然后搜索春天","打开 Explorer 浏览器，然后打开星图书库，搜一下春天"] {
            try check(CommandPlan.steps(goal,apps:apps)==[goal],"keep browser + destination together")
            let plan=BrowserTask.parse(goal,in:browser)
            try check(plan?.open==true && plan?.destination==viewer.name && plan?.search?.command.query=="春天",
                      "qualified browser request \(goal)")
        }
        let branded="打开 BrowserKit 浏览器，然后打开星图书库，搜索春天"
        try check(BrowserTask.initialApp(branded,from:browser,apps:apps)==other,"installed browser alias")
        try check(BrowserTask.parse(branded,in:other)?.destination==viewer.name,"use requested browser")
        let spoken="然后打开星图书库"
        let routed=BrowserTask.continuation(spoken,after:"打开浏览器",in:browser,apps:apps)
        try check(BrowserTask.initialApp(spoken,from:browser,apps:apps)==viewer && BrowserTask.parse(spoken,in:browser)==nil,
                  "without a browser launch a same-named app stays addressable")
        try check(routed==BrowserTask(scope:.page,search:nil,destination:viewer.name,open:true),"standalone site launch")
        let unlisted=BrowserTask.continuation("打开松林档案馆",after:"打开 BrowserKit",in:other,apps:apps)
        try check(unlisted==BrowserTask(scope:.page,search:nil,destination:"松林档案馆",open:true),
                  "an unlisted site works with an alternate registered browser")
        try check(BrowserTask.continuation(spoken,after:"“打开浏览器”",in:browser,apps:apps)==nil,
                  "a quoted launch supplies no browser context")
        let follow=BrowserTask.continuation("帮我搜索春天",after:spoken,in:browser,apps:apps)
        try check(follow?.destination==viewer.name && follow?.open==false && follow?.route(blank:true) == .page && follow?.search?.command.query=="春天",
                  "do not send an orphaned site query to an empty tab")
        let named=BrowserTask.continuation("在星图书库里搜索春天",after:spoken,in:browser,apps:apps)
        try check(named==follow,"the same site's name must not launch a desktop app")
        let compound=BrowserTask.continuation("打开星图书库，然后搜索春天",after:"打开浏览器",in:browser,apps:apps)
        try check(compound==BrowserTask.parse(request,in:browser),"site and query stay together when they share a voice turn")
        let literal=BrowserTask.continuation("搜索“在地址栏搜索”",after:"打开浏览器，然后打开星图书库",in:browser,apps:apps)
        try check(literal?.destination==viewer.name && literal?.scope == .page && literal?.search?.command.query=="在地址栏搜索",
                  "a scope inside the query cannot override the previous site's scope")
        let quoted=BrowserTask.continuation("搜索“切换到 BrowserKit”，然后播放第1200集",after:spoken,in:browser,apps:apps)
        try check(quoted?.destination==viewer.name && quoted?.search?.command.query=="切换到 BrowserKit" &&
                  SearchSequence.episodeLabel(quoted?.search?.followUp ?? "")=="1200","keep literal query and follow-up separate")
        for goal in ["打开星图书库客户端","打开我的星图书库","切换到星图书库","在星图书库软件里搜索春天","输入“打开星图书库”",
                     "打开『星图书库』","不要打开星图书库","打开 BrowserKit","打开 BrowserKit，然后搜索春天","在地址栏搜索春天"] {
            try check(BrowserTask.continuation(goal,after:"打开浏览器",in:browser,apps:apps)==nil,"native and literal commands keep their scope \(goal)")
        }
        for goal in ["在地址栏搜索春天","在别处搜索春天","在星图书库客户端里搜索春天","切换到 BrowserKit","在当前网页搜索春天"] {
            try check(BrowserTask.continuation(goal,after:spoken,in:browser,apps:apps)==nil,"explicit destination wins \(goal)")
        }
        try check(BrowserTask.continuation("搜索春天",after:spoken,in:viewer,apps:apps)==nil,"native app has no browser context")
        try check(BrowserTask.initialApp("在星图书库里搜索“打开网页”",from:browser,apps:apps)==viewer,"query must not redirect to browser")
        try check(BrowserTask.initialApp("在星图书库这个网页里搜索春天",from:viewer,apps:apps)==browser,"explicit website beats same-named app")
        try check(BrowserTask.continuation(spoken,after:"关闭当前标签页",in:browser,apps:apps)==nil,"not a generic app override")
        for fragment in ["在这个网站的搜索框里","然后在星图书库视频的搜索框上","在搜索栏中"] {
            try check(BrowserTask.pendingLocation(fragment),"hold search location")
        }
        try check(!BrowserTask.pendingLocation("在示例里搜索星图书库") && !BrowserTask.pendingLocation("在示例里输入搜索框上"),"hold only unfinished locations")
        try check(SearchCommand.parse("然后在星图书库视频的搜索框上帮我搜索春天",target:viewer)?.query=="春天","native search after location")
        try check(BrowserTask.parse("在这个网站的搜索框里帮我搜索春天",in:browser)?.scope == .page,"search field belongs to current website")
        try check(BrowserTask.parse("在星图书库的搜索框里搜索春天",in:browser)?.destination==viewer.name,"site search field")
        for title in ["星图书库 - 例子 搜索","星图书库 – Engine Search - Explorer","搜索结果：星图书库 - 搜索引擎"] {
            try check(!BrowserTask.matchesPage(viewer.name,title:title,host:"engine.example"),"web result is not destination \(title)")
        }
        for title in ["星图书库 - 欢迎","春天 搜索结果 · 星图书库","春天 - 搜索结果 - 星图书库 - Explorer","春天 - 星图书库 搜索结果"] {
            try check(BrowserTask.matchesPage(viewer.name,title:title,host:"library.example"),"search results on the correct website \(title)")
        }
        try check(!BrowserTask.matchesPage(viewer.name,title:"其他站",host:nil),"missing evidence")
        let show="在星图书库里搜索“春天”，然后播放第1200集"
        let episode=SearchSequence.parse(show,target:viewer)
        try check(episode?.command.query=="春天" && SearchSequence.episodeLabel(episode?.followUp ?? "")=="1200","episode following a quoted title")
        for text in ["第1200集","播放《春天》第1200话","播放第一千二百集","帮我播放春天第１２００集","播放1200集","并且播放第1200集"] {
            try check(SearchSequence.episodeLabel(text)=="1200" && !ClickRequest.ordinal(text),"numbered label \(text)")
        }
        try check(SearchSequence.episodeLabel("想看名侦探柯南第一百一十集。") == "110" &&
                  SearchSequence.episodeLabel("我想看名侦探柯南一千一百集。") == "1100" &&
                  SearchSequence.episodeLabel("我想看名侦探柯南第一千一百集吧！") == "1100" &&
                  SearchSequence.episodeLabel("看第110集呢") == "110",
                  "spoken episode labels with '想看', omitted '第', or trailing modal particles")
        for text in ["播放第1200多集","播放1200集左右","播放1200到1210集","播放第100集到第1200集","输入“播放第1200集”","搜索第1200集","播放第一千二集","播放第一个视频","播放第0集"] {
            try check(SearchSequence.episodeLabel(text)==nil,"ambiguous or non-episode request \(text)")
        }
        try check(SearchSequence.parse("搜索“春天，然后播放第1200集”",target:viewer)?.followUp==nil,"quoted action is not a command")
        try check(CommandPlan.steps("打开浏览器，然后打开星图书库客户端",apps:apps).count==2,"explicit client stays native")
        func surface(_ url:String,_ window:UInt32=1)->BrowserSurface {
            let address=URL(string:url)!
            return BrowserSurface(content:CGRect(x:0,y:105,width:1080,height:700),
                host:address.host,document:url.hashValue,blank:false,window:window,
                resource:BrowserSurface.resourceKey(address))
        }
        let page=surface("https://demo.example/page?q=1")
        let typed=surface("https://demo.example/page?q=2")
        try check(page.check(typed,beforeInput:true) == .differentPage,"ignore URL query changes only after focus verification")
        try check(page.check(typed,beforeInput:true,verifiedField:true) == .ready,"verified search updates only its query")
        try check(page.check(surface("https://demo.example/page?q=2",2),beforeInput:true,verifiedField:true) == .differentPage,"window identity")
        try check(page.check(surface("https://demo.example/path?q=2"),beforeInput:true,verifiedField:true) == .differentPage,"different page")
        try check(page.check(surface("https://elsewhere.example/page?q=1"),beforeInput:true,verifiedField:true) == .differentSite,"different host")
        try check(page.check(surface("https://demo.example/page?q=2#tab"),beforeInput:true,verifiedField:true) == .differentPage,"different route")
        let simple="然后搜索星图书库"
        let adjacent=BrowserTask.continuation(simple,after:"帮我打开浏览器",in:browser,apps:apps)
        let ordinary=adjacent ?? BrowserTask.parse(simple,in:browser)
        try check(adjacent==nil && ordinary?.route(blank:false) == .page && ordinary?.route(blank:true) == .web,
                  "a browser launch alone does not force an address bar search")
        print("PASS nested browser and site scopes, search locations, explicit episode labels")
    }
}
