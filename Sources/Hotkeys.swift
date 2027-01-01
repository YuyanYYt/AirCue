import AppKit
import Carbon

private let diveHotkeySignature: OSType = 0x43505444

@MainActor
final class GlobalHotkeys {
    private nonisolated(unsafe) var refs:[EventHotKeyRef]=[]
    private nonisolated(unsafe) var escapeRef: EventHotKeyRef?
    private nonisolated(unsafe) var confirmTabRef: EventHotKeyRef?
    private nonisolated(unsafe) var handler: EventHandlerRef?
    private nonisolated(unsafe) var confirmDeadlineTimer: Timer?
    private var pressed = Set<UInt32>()
    private var escapeStopEnabled = false
    private(set) var confirmCapsuleActive = false
    private var confirmCapsuleToken: UInt64 = 0
    private var voiceDown: (()->Void)?
    private var voiceUp: (()->Void)?
    private var show: (()->Void)?
    private var escape: (()->Void)?
    private var confirmCapsuleTab: (()->Void)?
    private var confirmCapsuleEscape: (()->Void)?
    private(set) var voiceLabel="⌥ 空格"
    private(set) var showLabel="⌃⌥ 空格"
    var isEscapeRegistered: Bool { escapeRef != nil }
    var isConfirmTabRegistered: Bool { confirmTabRef != nil }

    deinit {
        confirmDeadlineTimer?.invalidate()
        confirmDeadlineTimer = nil
        if let ref = confirmTabRef {
            UnregisterEventHotKey(ref)
            confirmTabRef = nil
        }
        if let ref = escapeRef {
            UnregisterEventHotKey(ref)
            escapeRef = nil
        }
        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        refs.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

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
        escapeStopEnabled = enabled
        syncEscapeRegistration()
    }
    /// Scoped hotkey lease for an active confirmation capsule.
    /// Reuses ref-counted `kVK_Escape` (`id = 2`) without duplicating it and
    /// registers bare `kVK_Tab` (`id = 4`, `modifiers = 0`) with a hard deadline
    /// watchdog so `Tab` can never remain intercepted.
    func setConfirmCapsuleHotkeys(
        enabled: Bool,
        deadlineSeconds: TimeInterval = 10.5,
        onTab: (() -> Void)? = nil,
        onEscape: (() -> Void)? = nil
    ) {
        confirmCapsuleToken &+= 1
        confirmDeadlineTimer?.invalidate()
        confirmDeadlineTimer = nil

        if enabled {
            guard handler != nil else {
                clearConfirmCapsuleState()
                return
            }
            confirmCapsuleActive = true
            confirmCapsuleTab = onTab
            confirmCapsuleEscape = onEscape
            syncEscapeRegistration()
            if confirmTabRef == nil {
                var ref: EventHotKeyRef?
                let ok = RegisterEventHotKey(
                    UInt32(kVK_Tab),
                    0,
                    EventHotKeyID(signature: diveHotkeySignature, id: 4),
                    GetApplicationEventTarget(),
                    0,
                    &ref
                )
                if ok == noErr, let ref {
                    confirmTabRef = ref
                }
            }
            let clamped = (deadlineSeconds.isFinite && deadlineSeconds > 0)
                ? min(30.0, max(0.5, deadlineSeconds))
                : 10.5
            let token = confirmCapsuleToken
            let timer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.confirmCapsuleToken == token else { return }
                    self.setConfirmCapsuleHotkeys(enabled: false)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            confirmDeadlineTimer = timer
        } else {
            clearConfirmCapsuleState()
        }
    }
    private func clearConfirmCapsuleState() {
        confirmCapsuleActive = false
        confirmCapsuleTab = nil
        confirmCapsuleEscape = nil
        if let ref = confirmTabRef {
            UnregisterEventHotKey(ref)
            confirmTabRef = nil
        }
        pressed.remove(4)
        pressed.remove(2)
        syncEscapeRegistration()
    }
    private func syncEscapeRegistration() {
        let shouldRegister = escapeStopEnabled || confirmCapsuleActive
        if shouldRegister {
            guard escapeRef == nil, handler != nil else { return }
            var ref: EventHotKeyRef?
            let ok = RegisterEventHotKey(
                UInt32(kVK_Escape),
                0,
                EventHotKeyID(signature: diveHotkeySignature, id: 2),
                GetApplicationEventTarget(),
                0,
                &ref
            )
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
            case 2:
                if confirmCapsuleActive {
                    let cb = confirmCapsuleEscape
                    cb?()
                } else {
                    escape?()
                }
            case 3: show?()
            case 4:
                if confirmCapsuleActive {
                    let cb = confirmCapsuleTab
                    cb?()
                }
            default: break
            }
        } else if pressed.remove(id) != nil, id==1 { voiceUp?() }
    }
    func uninstall() {
        escapeStopEnabled = false
        setConfirmCapsuleHotkeys(enabled: false)
        syncEscapeRegistration()
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        pressed.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler=nil
    }
}

