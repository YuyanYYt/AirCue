import Foundation

/// A single relative navigation instruction must never turn into "scroll
/// until the model is satisfied". Leave destinations and multi-part requests
/// to the normal planner.
struct ScrollRequest:Equatable {
    enum Direction:String {case down="下",up="上",left="左",right="右"}
    let direction:Direction
    let short:Bool

    static func parse(_ goal:String) -> Self? {
        let input=AppTarget.launchText(goal)
        guard !input.explicit else {return nil}
        let raw=input.rest.filter{!$0.isWhitespace}
        let short=raw.contains("一点") || raw.contains("稍微")
        var s=raw[...]
        while let prefix=["继续","接着","再","稍微","请","帮我"].first(where:s.hasPrefix) {
            s=s.dropFirst(prefix.count)
        }
        if let prep=["向","往","朝"].first(where:s.hasPrefix) {
            s=s.dropFirst(prep.count)
        }
        guard let dirChar=s.first,let d=Direction(rawValue:String(dirChar)) else {return nil}
        s=s.dropFirst()
        guard let verb=["滑动","滚动","滑","滚","翻","浏览"].first(where:s.hasPrefix) else {return nil}
        s=s.dropFirst(verb.count)
        if let extent=["一下","一点点","一点","一页","一屏"].first(where:s.hasPrefix) {
            s=s.dropFirst(extent.count)
        }
        if s=="吧" {s=s.dropFirst()}
        guard s.isEmpty else {return nil}
        return .init(direction:d,short:short)
    }
    func action(in bounds:CGRect) -> Action {
        let vertical=direction == .down || direction == .up
        let extent=vertical ? bounds.height:bounds.width
        let delta=Int(max(30,min(720,extent*(short ? 0.2:0.62)))) * (direction == .down || direction == .right ? -1:1)
        return Action(kind:.scroll,x:540,y:550,dx:vertical ? 0:delta,dy:vertical ? delta:0)
    }
}

/// Handle only a standalone transport request. A title, ordinal, or a
/// pronoun needs result selection instead of toggling the current track.
enum MediaIntent:Equatable {
    case pause, resume

    var verb:String {self == .pause ? "暂停":"播放"}
    var opposite:Self {self == .pause ? .resume:.pause}

    static func parse(_ goal:String)->Self? {
        let input=AppTarget.launchText(goal)
        guard !input.explicit else {return nil}
        let s=input.rest.filter{!$0.isWhitespace}
        if s=="pause" {return .pause}
        var rest=s[...]
        if rest.hasPrefix("把") {
            rest=rest.dropFirst()
            if rest.hasPrefix("正在播放的") {rest=rest.dropFirst(5)}
            else if rest.hasPrefix("当前") {rest=rest.dropFirst(2)}
            if let noun=["音乐","视频","歌曲","播放","音频","歌","它"].first(where:rest.hasPrefix) {
                rest=rest.dropFirst(noun.count)
            } else {rest=s[...]}
        }
        if rest.hasPrefix("暂停") {
            rest=rest.dropFirst(2)
            if rest.hasPrefix("一下") {rest=rest.dropFirst(2)}
            if let tail=["播放","音乐","视频","歌曲","音频"].first(where:rest.hasPrefix) {
                rest=rest.dropFirst(tail.count)
            }
            if rest=="吧" || rest=="就行了" {rest=rest.dropFirst(rest.count)}
            if rest.isEmpty {return .pause}
        }
        if ["播放","播放吧","播放一下","播放一下吧","开始播放","开始播放吧","继续播放","继续播放吧","恢复播放","恢复播放吧","继续播放音乐","继续播放视频","恢复播放音乐","play","resume"].contains(s){return .resume}
        if rest.hasPrefix("播放") || rest.hasPrefix("继续播放") || rest.hasPrefix("开始播放") || rest.hasPrefix("恢复播放") {
            for p in ["继续播放","开始播放","恢复播放","播放"] where rest.hasPrefix(p) {
                rest=rest.dropFirst(p.count)
                break
            }
            if rest.hasPrefix("一下") {rest=rest.dropFirst(2)}
            if let tail=["音乐","视频","歌曲","音频"].first(where:rest.hasPrefix) {
                rest=rest.dropFirst(tail.count)
            }
            if rest=="吧" || rest=="就行了" || rest=="就可以了" {rest=rest.dropFirst(rest.count)}
            if rest.isEmpty {return .resume}
        }
        return nil
    }
    static func action(_ label:String)->Self? {
        switch label.trimmed.lowercased() {
        case "暂停","暫停","暂停播放","pause":return .pause
        case "播放","继续播放","恢復播放","恢复播放","play","resume":return .resume
        default:return nil
        }
    }
    static func neighbor(_ label:String)->Int {
        switch label.trimmed.lowercased() {
        case "上一首","上一曲","上一个","上一个视频","上一集","后退","previous","previous track","skip back":return -1
        case "下一首","下一曲","下一个","下一个视频","下一集","前进","next","next track","skip forward":return 1
        default:return 0
        }
    }
    /// A lone "Play" on a result card gives no information about the
    /// current player. Require a unique previous / toggle / next group.
    static func control(in items:[AXItem])->AXItem? {
        let buttons=items.filter { item in
            ["AXButton","AXMenuButton"].contains(item.role) && !item.windowControl &&
            item.frame.height<=92 && item.frame.width<=164 && !item.frame.isEmpty
        }
        let matches=buttons.filter { candidate in
            guard candidate.canPress,action(candidate.label) != nil else {return false}
            let rect=candidate.frame
            func side(_ sign:Int)->Bool {
                buttons.contains { peer in
                    let dx=(peer.frame.midX-rect.midX)*CGFloat(sign)
                    return neighbor(peer.label)==sign && dx>0 && dx<=max(130,rect.width*3) &&
                        abs(peer.frame.midY-rect.midY)<=max(10,rect.height*0.45)
                }
            }
            return side(-1) && side(1)
        }
        return matches.count==1 ? matches[0]:nil
    }
    static func confirmed(_ intent:Self,at original:AXItem,now:AXItem?)->Bool {
        guard let now else {return false}
        return action(original.label)==intent && action(now.label)==intent.opposite &&
            original.frame.close(to:now.frame,tolerance:6)
    }
    static func oneResult(_ goal:String)->Bool {
        let input=AppTarget.launchText(goal)
        return !input.explicit && (input.rest.hasPrefix("播放") || input.rest.hasPrefix("放")) && PlaybackIntent.refersToResult(goal)
    }
}

enum PlaybackIntent {
    static func refersToResult(_ goal:String)->Bool {
        let s=AppTarget.launchText(goal)
        var rest=(s.explicit && goal.contains("打开") ? "打开"+s.rest:s.rest)[...]
        if let p=["请","帮我","给我"].first(where:rest.hasPrefix) {rest=rest.dropFirst(p.count)}
        guard let v=["播放","点开","点击","打开","放"].first(where:rest.hasPrefix) else {return false}
        rest=rest.dropFirst(v.count)
        if rest.hasPrefix("一下") {rest=rest.dropFirst(2)}
        guard let obj=["这首歌","这一首","这一部","这首","这个","它","他","她"].first(where:rest.hasPrefix) else {return false}
        rest=rest.dropFirst(obj.count)
        return rest.isEmpty || rest=="吧" || rest=="就行了" || rest=="就可以了"
    }
    static func isFirst(_ goal:String)->Bool {
        let s=AppTarget.launchText(goal)
        guard !s.explicit else {return false}
        var rest=s.rest[...]
        if rest.hasPrefix("并且") {rest=rest.dropFirst(2)}
        else if rest.hasPrefix("并") {rest=rest.dropFirst(1)}
        if rest.hasPrefix("帮我") {rest=rest.dropFirst(2)}
        guard rest.hasPrefix("播放") else {return false}
        rest=rest.dropFirst(2)
        if rest.hasPrefix("一下") {rest=rest.dropFirst(2)}
        guard rest.hasPrefix("第一") || rest.hasPrefix("第1") else {return false}
        rest=rest.dropFirst(2)
        if let unit=rest.first,"个条首集项".contains(unit) {rest=rest.dropFirst()}
        if let noun=["搜索结果","结果","歌曲","视频","音乐","歌"].first(where:rest.hasPrefix) {
            rest=rest.dropFirst(noun.count)
        }
        return rest.isEmpty || rest=="吧"
    }
    static func isPause(_ label:String)->Bool {
        let lower=label.lowercased()
        if lower.hasPrefix("暂停") || lower.hasPrefix("暫停") {return true}
        guard lower.hasPrefix("pause") else {return false}
        guard let next=lower.dropFirst(5).first else {return true}
        return !(next.isLetter || next.isNumber || next=="_")
    }
    static func isControl(_ item:AXItem)->Bool {
        guard item.canPress,["AXButton","AXLink","AXMenuButton"].contains(item.role),item.frame.height<92 else {return false}
        let label=item.label.lowercased().trimmed
        guard !["播放全部","全部播放","播放列表","播放队列","play all","playlist","播放设置","播放速度","播放模式","播放记录","下一首","上一首"].contains(where:label.contains) else {return false}
        if isPause(label) {return true}
        let rest:Substring
        if label.hasPrefix("播放") {rest=label.dropFirst(2)}
        else if label.hasPrefix("play") {rest=label.dropFirst(4)}
        else {return false}
        guard let next=rest.first else {return true}
        return next.isWhitespace || "「《“·:：".contains(next)
    }
    // AX traversal order is unrelated to row order. Use one unambiguous
    // column of same-sized controls and resolve the visible first row.
    static func first(in items:[AXItem],query:String?=nil) -> AXItem? {
        let candidates=items.filter(isControl).sorted{$0.frame.midY<$1.frame.midY}
        guard let head=candidates.first,candidates.count>=2 else {return nil}
        for (a,b) in zip(candidates,candidates.dropFirst()) {
            guard abs(b.frame.midX-head.frame.midX)<=12,abs(b.frame.height-head.frame.height)<=6,
                  b.frame.midY-a.frame.midY>min(a.frame.height,b.frame.height)*0.7 else {return nil}
        }
        if let query,!SearchEvidence.includesTerms(head.label,query:query) {return nil}
        return head
    }
    static func confirmed(from before:[AXItem],to after:[AXItem],at point:CGPoint?) -> Bool {
        after.contains { item in
            guard isControl(item),isPause(item.label) else {return false}
            let here=point.map{item.frame.insetBy(dx:-5,dy:-5).contains($0)} ?? false
            return here || !before.contains(where:{isPause($0.label) && $0.frame.close(to:item.frame,tolerance:5)})
        }
    }
}
