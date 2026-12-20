// Local integration targets. This program only handles its own window's events.
// No network, assistive permissions, event posting or real messages.
import AppKit
import Carbon.HIToolbox
import Darwin

@MainActor final class Receipt {
    let path:URL
    var submits=0
    init() {
        path=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(
            "\(Bundle.main.bundleIdentifier ?? "fixture")-\(Int(Date().timeIntervalSince1970)).jsonl")
    }
    func report(_ event:String,_ text:String="",shortcut:String?=nil,cause:String?=nil) {
        if event=="submit" {submits+=1}
        var fields:[String:Any]=["event":event,"time":Date().timeIntervalSince1970,
             "length":text.count,"matched":text=="春天","submits":submits]
        if let shortcut {fields["shortcut"]=shortcut}
        if let cause {fields["cause"]=cause}
        guard var bytes=try? JSONSerialization.data(withJSONObject:fields,options:.sortedKeys) else {return}
        bytes.append(10)
        if !FileManager.default.fileExists(atPath:path.path) {
            FileManager.default.createFile(atPath:path.path,contents:Data())
        }
        if let f=try? FileHandle(forWritingTo:path) {
            _=try? f.seekToEnd()
            try? f.write(contentsOf:bytes)
            try? f.close()
        }
    }
}

@MainActor final class AnimatedCanvas:NSView {
    let receipt=Receipt()
    var draft=""
    var result=""
    var focused=false
    var menuSearch=false
    let field=CGRect(x:135,y:50,width:408,height:49)
    let send=CGRect(x:558,y:50,width:108,height:49)
    override var isFlipped:Bool {true}
    override var acceptsFirstResponder:Bool {true}
    override func isAccessibilityElement() -> Bool {false}
    override func mouseDown(with event:NSEvent) {
        let point=convert(event.locationInWindow,from:nil)
        if field.contains(point) {
            focused=true
            window?.makeFirstResponder(self)
            receipt.report("focus")
        } else if send.contains(point) {submit()}
        else {receipt.report("miss")}
        needsDisplay=true
    }
    func submit(){
        receipt.report("submit",draft)
        result=draft.isEmpty ? "空内容":(menuSearch ? "搜索结果":"已提交")+"「"+draft+"」"
        focused=false
        needsDisplay=true
    }
    override func keyDown(with event:NSEvent) {
        guard focused else {receipt.report("unfocused");return}
        switch event.keyCode {
        case 36,76:receipt.report("return",draft);submit()
        case 51:if !draft.isEmpty {draft.removeLast()}
        default:
            if let text=event.characters,!text.isEmpty,!event.modifierFlags.contains(.command) {
                draft+=text
                receipt.report("typed",draft)
            }
        }
        needsDisplay=true
    }
    override func draw(_ dirtyRect:NSRect) {
        NSColor(white:0.12,alpha:1).setFill()
        NSBezierPath(rect:bounds).fill()
        func draw(_ value:String,_ x:Int,_ y:Int,_ color:NSColor,_ size:CGFloat=19) {
            value.draw(at:NSPoint(x:x,y:y),withAttributes:[.font:NSFont.systemFont(ofSize:size,weight:.medium),.foregroundColor:color])
        }
        let t=Date().timeIntervalSince1970
        for i in 0..<12 {
            let l=0.4+0.26*sin(t*2.9+Double(i)/4)
            NSColor(srgbRed:l,green:0.25+l*0.45,blue:0.88-l*0.42,alpha:1).setFill()
            NSBezierPath(rect:CGRect(x:i*68,y:145,width:68,height:345)).fill()
        }
        NSColor.white.setFill()
        NSBezierPath(roundedRect:field,xRadius:9,yRadius:9).fill()
        if focused {
            NSColor.systemTeal.setStroke()
            let line=NSBezierPath(roundedRect:field.insetBy(dx:-2,dy:-2),xRadius:9,yRadius:9)
            line.lineWidth=4
            line.stroke()
        }
        draw("关键词",49,61,.white,18)
        draw(draft.isEmpty && !focused ? "输入关键词":draft+(focused ? "│":""),148,61,draft.isEmpty && !focused ? .gray:.black)
        NSColor.systemBlue.setFill()
        NSBezierPath(roundedRect:send,xRadius:9,yRadius:9).fill()
        draw("提交",592,61,.white)
        draw(result.isEmpty ? "本机交互测试":result,52,219,.white,26)
        draw("仅供测试，不连接任何网站",52,265,.white,16)
    }
}

@MainActor final class WindowDelegate:NSObject,NSApplicationDelegate,NSWindowDelegate {
    var window:NSWindow!
    var field:NSSearchField?
    var result:NSTextField?
    var timer:Timer?
    private var monitor:Any?
    private var closedLastWindow=false
    private var audit=Receipt()
    func applicationDidFinishLaunching(_ n:Notification) {
        let menuSearch=Bundle.main.bundleIdentifier?.hasSuffix("menu")==true
        let motion=menuSearch || Bundle.main.bundleIdentifier?.hasSuffix("motion")==true
        let name=menuSearch ? "菜单练习":motion ? "动态练习":"控件练习"
        window=NSWindow(contentRect:NSRect(x:0,y:0,width:760,height:460),
                        styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        window.title=name
        window.delegate=self
        window.isReleasedWhenClosed=false
        window.center()
        if motion {
            let canvas=AnimatedCanvas(frame:window.contentView!.bounds)
            canvas.menuSearch=menuSearch
            audit=canvas.receipt
            window.contentView=canvas
            timer=Timer.scheduledTimer(withTimeInterval:0.08,repeats:true){[weak canvas] _ in
                MainActor.assumeIsolated {canvas?.needsDisplay=true}
            }
        } else {
            let holder=window.contentView!
            let heading=NSTextField(labelWithString:"查找内容")
            heading.font = .systemFont(ofSize:24,weight:.semibold)
            heading.frame=NSRect(x:65,y:335,width:420,height:36)
            holder.addSubview(heading)
            let input=NSSearchField(frame:NSRect(x:65,y:275,width:465,height:34))
            input.placeholderString="搜索"
            input.sendsWholeSearchString=true
            input.target=self
            input.action=#selector(submit)
            holder.addSubview(input)
            field=input
            let button=NSButton(title:"搜索",target:self,action:#selector(submit))
            button.frame=NSRect(x:552,y:272,width:122,height:39)
            holder.addSubview(button)
            let output=NSTextField(labelWithString:"本机练习，尚未提交。")
            output.frame=NSRect(x:65,y:179,width:625,height:48)
            output.font = .systemFont(ofSize:20,weight:.medium)
            holder.addSubview(output)
            result=output
            window.initialFirstResponder=button
        }
        let bar=NSMenu()
        let app=bar.addItem(withTitle:name,action:nil,keyEquivalent:"")
        app.submenu=NSMenu(title:name)
        let quit=app.submenu?.addItem(withTitle:"退出 "+name,action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        quit?.target=NSApp
        let file=bar.addItem(withTitle:"文件",action:nil,keyEquivalent:"")
        let menu=NSMenu(title:"文件")
        file.submenu=menu
        if motion {
            let tab=menu.addItem(withTitle:"关闭标签页",action:#selector(closeTestTab(_:)),keyEquivalent:"w")
            tab.target=self
        }
        let close=menu.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        close.keyEquivalentModifierMask=motion ? [.command,.shift]:[.command]
        close.target=window
        if menuSearch {
            let edit=bar.addItem(withTitle:"编辑",action:nil,keyEquivalent:"")
            edit.submenu=NSMenu(title:"编辑")
            let find=edit.submenu?.addItem(withTitle:"查找…",action:#selector(findText(_:)),keyEquivalent:"f")
            find?.target=self
        }
        NSApp.mainMenu=bar
        // Observe only three shortcut names delivered to our own key window.
        // Forward every original event unmodified to the normal menu handlers.
        monitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self,let window=self.window,window.isKeyWindow,
                      (event.window ?? NSApp.keyWindow)===window,!event.isARepeat else {return}
                let flags=event.modifierFlags.intersection([.command,.shift,.option,.control,.function])
                switch (Int(event.keyCode),flags) {
                case (kVK_ANSI_W,[.command]):self.audit.report("shortcut",shortcut:"CMD+W")
                case (kVK_ANSI_W,[.command,.shift]):self.audit.report("shortcut",shortcut:"CMD+SHIFT+W")
                case (kVK_ANSI_Q,[.command]):self.audit.report("shortcut",shortcut:"CMD+Q")
                case (kVK_ANSI_F,[.command]):self.audit.report("shortcut",shortcut:"CMD+F")
                case (kVK_Return,[]):if self.field != nil {self.audit.report("return",self.field?.stringValue ?? "")}
                default:break
                }
            }
            return event
        }
        window.makeKeyAndOrderFront(nil)
        audit.report("ready")
    }
    @objc private func findText(_ sender:Any?) {
        guard let canvas=window.contentView as? AnimatedCanvas else {return}
        window.makeFirstResponder(canvas)
        canvas.focused=true
        canvas.needsDisplay=true
        audit.report("focus",cause:"menu")
    }
    @objc func submit() {
        let text=field?.stringValue ?? ""
        result?.stringValue="已搜索「"+text+"」"
        audit.report("submit",text)
    }
    @objc private func closeTestTab(_ sender:Any?) {
        window.title="动态练习 · 已关闭标签页"
        audit.report("close_tab")
    }
    func windowWillClose(_ notification:Notification) {
        guard (notification.object as? NSWindow)===window else {return}
        audit.report("close")
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool {
        closedLastWindow=true
        return true
    }
    func applicationWillTerminate(_ notification:Notification) {
        if let monitor {NSEvent.removeMonitor(monitor)}
        audit.report("quit",cause:closedLastWindow ? "last_window":"application")
    }
}
@main @MainActor struct Fixture {
    static func main(){
        let app=NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate=WindowDelegate()
        app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
