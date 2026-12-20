import AppKit
import Foundation

// Self-contained AppKit hit-testing fixture. No event injection or system permissions.
@MainActor final class Sheet:NSView {
    var presses=0
    var report:((String)->Void)?
    var mark:CGRect {CGRect(x:bounds.midX-98,y:bounds.midY-42,width:196,height:84)}
    override func isAccessibilityElement()->Bool {false}
    override func draw(_ rect:CGRect){
        NSColor.windowBackgroundColor.setFill(); bounds.fill()
        NSColor.systemTeal.setFill(); NSBezierPath(roundedRect:mark,xRadius:17,yRadius:17).fill()
        let label="试点" as NSString
        label.draw(at:CGPoint(x:mark.midX-29,y:mark.midY-20),withAttributes:[.font:NSFont.boldSystemFont(ofSize:28),.foregroundColor:NSColor.white])
    }
    override func mouseDown(with event:NSEvent) {
        if mark.contains(convert(event.locationInWindow,from:nil)){presses+=1; report?("hit")}
        else {report?("miss")}
    }
}
@MainActor final class Shield:NSView {
    var intercepted:(()->Void)?
    override func mouseDown(with event:NSEvent) {intercepted?()}
}
@main @MainActor final class TestWindow:NSObject,NSApplicationDelegate {
    let canvas=Sheet(frame:CGRect(x:0,y:0,width:660,height:400))
    let window=NSWindow(contentRect:CGRect(x:0,y:0,width:660,height:400),styleMask:[.titled,.closable],backing:.buffered,defer:false)
    let floating=NSPanel(contentRect:CGRect(x:0,y:0,width:296,height:168),styleMask:[.nonactivatingPanel,.borderless],backing:.buffered,defer:false)
    let status=NSTextField(labelWithString:"")
    var intercepted=0
    let logURL=Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("hit-\(UUID().uuidString).jsonl")
    static func main(){let app=NSApplication.shared;let host=TestWindow();app.delegate=host;app.setActivationPolicy(.regular);withExtendedLifetime(host){app.run()}}
    func applicationShouldTerminateAfterLastWindowClosed(_ app:NSApplication)->Bool {true}
    func applicationDidFinishLaunching(_ notification:Notification) {
        let bar=NSMenu(),file=NSMenu(title:"文件")
        let item=bar.addItem(withTitle:"文件",action:nil,keyEquivalent:"")
        item.submenu=file
        file.addItem(withTitle:"关闭窗口",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        file.addItem(withTitle:"退出",action:#selector(NSApplication.terminate(_:)),keyEquivalent:"q")
        NSApp.mainMenu=bar
        window.isReleasedWhenClosed=false;window.title="遮挡练习"
        window.contentView=canvas;window.center()
        let control=NSButton(title:"切换覆盖层",target:self,action:#selector(toggle))
        control.frame=CGRect(x:17,y:350,width:125,height:34);canvas.addSubview(control)
        status.frame=CGRect(x:35,y:46,width:590,height:35);status.alignment = .center;status.font = .systemFont(ofSize:16)
        canvas.addSubview(status)
        let shield=Shield(frame:CGRect(x:0,y:0,width:296,height:168))
        shield.intercepted={[weak self] in self?.intercepted+=1;self?.report("intercepted")}
        floating.contentView=shield
        floating.level = .floating;floating.isOpaque=false;floating.hasShadow=false
        floating.hidesOnDeactivate=false;floating.ignoresMouseEvents=true
        floating.backgroundColor=NSColor.systemBlue.withAlphaComponent(0.08)
        window.makeKeyAndOrderFront(nil)
        let hit=window.convertToScreen(canvas.mark)
        floating.setFrameOrigin(CGPoint(x:hit.midX-148,y:hit.midY-84))
        window.addChildWindow(floating,ordered:.above)
        floating.orderFrontRegardless();NSApp.activate(ignoringOtherApps:true)
        canvas.report={[weak self] action in self?.report(action)}
        report("ready")
    }
    @objc func toggle() {
        floating.ignoresMouseEvents.toggle()
        floating.backgroundColor=(floating.ignoresMouseEvents ? NSColor.systemBlue:NSColor.systemRed).withAlphaComponent(0.12)
        report("toggle")
    }
    func report(_ event:String) {
        let flag=floating.ignoresMouseEvents
        let hit=window.convertToScreen(canvas.mark)
        let recipient=NSWindow.windowNumber(at:CGPoint(x:hit.midX,y:hit.midY),belowWindowWithWindowNumber:0)
        status.stringValue="\(flag ? "鼠标穿透":"覆盖拦截")    命中 \(canvas.presses) 次    拦截 \(intercepted) 次"
        let row:[String:Any]=["event":event,"pass":flag,"count":canvas.presses,"intercepts":intercepted,
            "window":window.windowNumber,"overlay":floating.windowNumber,"recipient":recipient,"time":Date().timeIntervalSince1970]
        guard var data=try? JSONSerialization.data(withJSONObject:row,options:.sortedKeys) else {return}
        data.append(10)
        if !FileManager.default.fileExists(atPath:logURL.path) {
            FileManager.default.createFile(atPath:logURL.path,contents:Data(),attributes:[.posixPermissions:0o600])
        }
        if let f=try? FileHandle(forWritingTo:logURL){defer{try? f.close()};_=try? f.seekToEnd();try? f.write(contentsOf:data)}
    }
}
