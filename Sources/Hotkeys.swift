import AppKit
import Carbon

private let diveHotkeySignature: OSType = 0x43505444

@MainActor
final class GlobalHotkeys {
    private var refs:[EventHotKeyRef]=[]
    private var escapeRef: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var pressed = Set<UInt32>()
    private var voiceDown: (()->Void)?
    private var voiceUp: (()->Void)?
    private var show: (()->Void)?
    private var escape: (()->Void)?
    private(set) var voiceLabel="⌥ 空格"
    private(set) var showLabel="⌃⌥ 空格"

    func install(onVoiceDown:@escaping ()->Void,onVoiceUp:@escaping ()->Void,
                 onShow:@escaping ()->Void, onEscape:(()->Void)? = nil)->[String] {
        uninstall()
        voiceDown=onVoiceDown
        voiceUp=onVoiceUp
        show=onShow
        escape=onEscape
        var types=[EventTypeSpec(eventClass:OSType(kEventClassKeyboard), eventKind:UInt32(kEventHotKeyPressed)),
                   EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyReleased))]
        let status=InstallEventHandler(GetApplicationEventTarget(),{ _,event,context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotID=EventHotKeyID()
            let result=GetEventParameter(event,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),
                                         nil,MemoryLayout<EventHotKeyID>.size,nil,&hotID)
            guard result==noErr,hotID.signature==diveHotkeySignature else { return OSStatus(eventNotHandledErr) }
            let down=GetEventKind(event)==UInt32(kEventHotKeyPressed)
            let listener=Unmanaged<GlobalHotkeys>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { listener.handle(hotID.id,down:down) }
            return noErr
        }, types.count,&types,Unmanaged.passUnretained(self).toOpaque(),&handler)
        guard status==noErr else { return ["全局快捷键监听未启动。请使用界面按钮。"] }
        var warnings=[String]()
        func register(_ id:UInt32,_ key:Int,_ modifiers:Int)->Bool {
            var ref: EventHotKeyRef?
            let ok=RegisterEventHotKey(UInt32(key),UInt32(modifiers),EventHotKeyID(signature:diveHotkeySignature,id:id),
                                       GetApplicationEventTarget(),0,&ref)
            guard ok==noErr,let ref else { return false }
            refs.append(ref)
            return true
        }
        if !register(1,kVK_Space,optionKey) {
            if register(1,kVK_ANSI_V,controlKey|optionKey) { voiceLabel="⌃⌥ V" }
            else { voiceLabel="按钮";warnings.append("听写快捷键被占用，请点击麦克风按钮。") }
        }
        if !register(3,kVK_Space,controlKey|optionKey) {
            if register(3,kVK_ANSI_D,controlKey|optionKey) { showLabel="⌃⌥ D" }
            else { showLabel="菜单栏";warnings.append("呼出快捷键被占用，请通过菜单栏打开。") }
        }
        return warnings
    }
    func setEscapeStop(enabled: Bool) {
        if enabled {
            guard escapeRef == nil, handler != nil else { return }
            var ref: EventHotKeyRef?
            let ok = RegisterEventHotKey(UInt32(kVK_Escape), 0, EventHotKeyID(signature: diveHotkeySignature, id: 2),
                                         GetApplicationEventTarget(), 0, &ref)
            if ok == noErr, let ref {
                escapeRef = ref
            }
        } else {
            if let ref = escapeRef {
                UnregisterEventHotKey(ref)
                escapeRef = nil
            }
            pressed.remove(2)
        }
    }
    private func handle(_ id:UInt32,down:Bool) {
        if down {
            guard pressed.insert(id).inserted else { return }
            switch id {
            case 1: voiceDown?()
            case 2: escape?()
            case 3: show?()
            default: break
            }
        } else if pressed.remove(id) != nil, id==1 { voiceUp?() }
    }
    func uninstall() {
        setEscapeStop(enabled: false)
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        pressed.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler=nil
    }
}

