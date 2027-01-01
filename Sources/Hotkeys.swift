import AppKit
import Carbon
import CoreGraphics
import Foundation
import os

private let diveHotkeySignature: OSType = 0x43505444

/// Pure leaf-locked state machine enforcing all event-tap guardrails for capsule-scoped
/// `Tab` / `Esc` interception (synthetic pass-through, `CapsLock`/`Fn` immunity, 450ms
/// `keyUp` + auto-repeat drain latch, and deadline-bounded timeout recovery).
struct ConfirmKeyTapStateMachine: Sendable {
    enum State: Equatable, Sendable {
        case inactive
        case active(token: UInt64, hardDeadlineTicks: UInt64)
        case drainingUp(token: UInt64, keyCode: Int64, drainDeadlineTicks: UInt64)
    }

    enum Decision: Equatable, Sendable {
        case passThrough
        case swallow
        case swallowAndTriggerTab(token: UInt64, drainDeadlineTicks: UInt64)
        case swallowAndTriggerEscape(token: UInt64, drainDeadlineTicks: UInt64)
        case swallowAndFinishDrain(token: UInt64)
        case passThroughAndExpire(token: UInt64)
        case reenableTap
        case disableTap(token: UInt64?)
    }

    static let syntheticUserDataMask: UInt64 = 0xFFFF_FFFF_0000_0000
    static let syntheticUserDataTag: UInt64 = 0x4350_5444_0000_0000
    static let forbiddenModifiers: CGEventFlags = [
        .maskCommand, .maskControl, .maskAlternate, .maskShift
    ]
    static let keyUpDrainDurationNs: UInt64 = 450_000_000
    static let tabKeyCode = Int64(kVK_Tab)
    static let escapeKeyCode = Int64(kVK_Escape)

    private(set) var state: State = .inactive

    var isActive: Bool {
        if case .active = state { return true }
        return false
    }

    var isDrainingUp: Bool {
        if case .drainingUp = state { return true }
        return false
    }

    mutating func activate(token: UInt64, hardDeadlineTicks: UInt64) {
        state = .active(token: token, hardDeadlineTicks: hardDeadlineTicks)
    }

    /// Returns `true` when the tap must remain installed to finish draining a latched `keyUp`.
    mutating func deactivate(allowDrainToFinish: Bool) -> Bool {
        if allowDrainToFinish, case .drainingUp = state {
            return true
        }
        state = .inactive
        return false
    }

    mutating func forceReset() {
        state = .inactive
    }

    mutating func process(
        eventType: CGEventType,
        keyCode: Int64,
        flags: CGEventFlags,
        isAutorepeat: Bool,
        userData: Int64,
        nowTicks: UInt64
    ) -> Decision {
        // G4: Re-enable tap ONLY while active or draining before deadline.
        if eventType == .tapDisabledByTimeout || eventType == .tapDisabledByUserInput {
            switch state {
            case .inactive:
                return .disableTap(token: nil)
            case .active(let token, let hardDeadline):
                if nowTicks < hardDeadline {
                    return .reenableTap
                }
                state = .inactive
                return .disableTap(token: token)
            case .drainingUp(let token, _, let drainDeadline):
                if nowTicks < drainDeadline {
                    return .reenableTap
                }
                state = .inactive
                return .disableTap(token: token)
            }
        }

        guard eventType == .keyDown || eventType == .keyUp else {
            return .passThrough
        }

        // G1: Always pass through our own synthetic keyboard events.
        if (UInt64(bitPattern: userData) & Self.syntheticUserDataMask) == Self.syntheticUserDataTag {
            return .passThrough
        }

        switch state {
        case .inactive:
            return .passThrough

        case .active(let token, let hardDeadline):
            if nowTicks >= hardDeadline {
                state = .inactive
                return .passThroughAndExpire(token: token)
            }
            // Only intercept the initial non-repeat keyDown for bare Tab / Esc (G2 + G3).
            guard eventType == .keyDown,
                  !isAutorepeat,
                  keyCode == Self.tabKeyCode || keyCode == Self.escapeKeyCode,
                  flags.intersection(Self.forbiddenModifiers).isEmpty else {
                return .passThrough
            }
            let (sum, overflow) = nowTicks.addingReportingOverflow(Self.keyUpDrainDurationNs)
            let drainDeadline = overflow ? UInt64.max : sum
            state = .drainingUp(token: token, keyCode: keyCode, drainDeadlineTicks: drainDeadline)
            if keyCode == Self.tabKeyCode {
                return .swallowAndTriggerTab(token: token, drainDeadlineTicks: drainDeadline)
            }
            return .swallowAndTriggerEscape(token: token, drainDeadlineTicks: drainDeadline)

        case .drainingUp(let token, let latchedKeyCode, let drainDeadline):
            if nowTicks >= drainDeadline {
                state = .inactive
                return .passThroughAndExpire(token: token)
            }
            guard keyCode == latchedKeyCode else {
                return .passThrough
            }
            if eventType == .keyDown {
                return .swallow
            }
            // Matching keyUp: swallow cleanly and immediately release the tap.
            state = .inactive
            return .swallowAndFinishDrain(token: token)
        }
    }
}

/// Capsule-scoped `CGEventTap` mounted on `CFRunLoopGetMain()` in `.commonModes`.
/// Callback stays leaf-locked (`< 2us`), never invokes IPC, and drains `keyUp` + auto-repeat
/// for up to 450ms so zero `Tab`/`Esc` events leak into foreground apps.
@MainActor
final class ConfirmKeyTap {
    private struct LockedState: @unchecked Sendable {
        var machine = ConfirmKeyTapStateMachine()
        var machPort: CFMachPort?
    }

    private final class CallbackBox: @unchecked Sendable {
        let lock = OSAllocatedUnfairLock(initialState: LockedState())
        weak var owner: ConfirmKeyTap?

        init(owner: ConfirmKeyTap) {
            self.owner = owner
        }
    }

    private struct InstalledTap {
        let token: UInt64
        let box: CallbackBox
        let retainedUserInfo: Unmanaged<CallbackBox>
        let port: CFMachPort
        let source: CFRunLoopSource
    }

    private nonisolated(unsafe) var activeTap: InstalledTap?
    private nonisolated(unsafe) var drainTimer: Timer?
    private var currentToken: UInt64 = 0
    private var onTab: (() -> Void)?
    private var onEscape: (() -> Void)?

    var isActive: Bool {
        guard let tap = activeTap else { return false }
        return tap.box.lock.withLock { $0.machine.isActive }
    }

    var isDrainingUp: Bool {
        guard let tap = activeTap else { return false }
        return tap.box.lock.withLock { $0.machine.isDrainingUp }
    }

    deinit {
        drainTimer?.invalidate()
        drainTimer = nil
        tearDownInstalledTapNonisolated()
    }

    private static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let box = Unmanaged<CallbackBox>.fromOpaque(userInfo).takeUnretainedValue()
        let nowTicks = DispatchTime.now().uptimeNanoseconds
        let isControlEvent = (type == .tapDisabledByTimeout || type == .tapDisabledByUserInput)
        let keyCode: Int64 = isControlEvent ? 0 : event.getIntegerValueField(.keyboardEventKeycode)
        let isAutorepeat: Bool = isControlEvent ? false : (event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        let userData: Int64 = isControlEvent ? 0 : event.getIntegerValueField(.eventSourceUserData)
        let flags: CGEventFlags = isControlEvent ? [] : event.flags

        let (decision, port) = box.lock.withLock { locked -> (ConfirmKeyTapStateMachine.Decision, CFMachPort?) in
            let d = locked.machine.process(
                eventType: type,
                keyCode: keyCode,
                flags: flags,
                isAutorepeat: isAutorepeat,
                userData: userData,
                nowTicks: nowTicks
            )
            return (d, locked.machPort)
        }

        func dispatchCleanup(token: UInt64) {
            DispatchQueue.main.async { [weak box] in
                MainActor.assumeIsolated {
                    box?.owner?.finishDrainCleanup(forToken: token)
                }
            }
        }

        switch decision {
        case .passThrough:
            return Unmanaged.passUnretained(event)
        case .swallow:
            return nil
        case .swallowAndTriggerTab(let token, let drainDeadlineTicks):
            DispatchQueue.main.async { [weak box] in
                MainActor.assumeIsolated {
                    box?.owner?.handleTapTriggered(token: token, isTab: true, drainDeadlineTicks: drainDeadlineTicks)
                }
            }
            return nil
        case .swallowAndTriggerEscape(let token, let drainDeadlineTicks):
            DispatchQueue.main.async { [weak box] in
                MainActor.assumeIsolated {
                    box?.owner?.handleTapTriggered(token: token, isTab: false, drainDeadlineTicks: drainDeadlineTicks)
                }
            }
            return nil
        case .swallowAndFinishDrain(let token):
            if let port { CGEvent.tapEnable(tap: port, enable: false) }
            dispatchCleanup(token: token)
            return nil
        case .passThroughAndExpire(let token):
            if let port { CGEvent.tapEnable(tap: port, enable: false) }
            dispatchCleanup(token: token)
            return Unmanaged.passUnretained(event)
        case .reenableTap:
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        case .disableTap(let token):
            if let port { CGEvent.tapEnable(tap: port, enable: false) }
            if let token { dispatchCleanup(token: token) }
            return Unmanaged.passUnretained(event)
        }
    }

    func activate(
        token: UInt64,
        hardDeadlineTicks: UInt64,
        onTab: (() -> Void)?,
        onEscape: (() -> Void)?
    ) -> Bool {
        forceTearDown()
        guard !IsSecureEventInputEnabled() else { return false }

        let box = CallbackBox(owner: self)
        let retained = Unmanaged.passRetained(box)
        let mask: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.tapCallback,
            userInfo: retained.toOpaque()
        ) else {
            retained.release()
            return false
        }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            retained.release()
            return false
        }

        box.lock.withLock { locked in
            locked.machPort = port
            locked.machine.activate(token: token, hardDeadlineTicks: hardDeadlineTicks)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)

        currentToken = token
        self.onTab = onTab
        self.onEscape = onEscape
        activeTap = InstalledTap(
            token: token,
            box: box,
            retainedUserInfo: retained,
            port: port,
            source: source
        )
        return true
    }

    func deactivate(allowDrainToFinish: Bool) {
        onTab = nil
        onEscape = nil
        guard let tap = activeTap else {
            cancelDrainTimer()
            return
        }
        let drainInfo = tap.box.lock.withLock { locked -> (keep: Bool, token: UInt64, deadline: UInt64) in
            let keep = locked.machine.deactivate(allowDrainToFinish: allowDrainToFinish)
            if keep, case .drainingUp(let tok, _, let deadline) = locked.machine.state {
                return (true, tok, deadline)
            }
            return (false, tap.token, 0)
        }
        if drainInfo.keep {
            scheduleDrainTimerIfNeeded(forToken: drainInfo.token, drainDeadlineTicks: drainInfo.deadline)
        } else {
            forceTearDown()
        }
    }

    func forceTearDown() {
        currentToken &+= 1
        onTab = nil
        onEscape = nil
        cancelDrainTimer()
        tearDownInstalledTapNonisolated()
    }

    private func handleTapTriggered(token: UInt64, isTab: Bool, drainDeadlineTicks: UInt64) {
        guard currentToken == token else { return }
        if let tap = activeTap, tap.token == token {
            let stillDraining = tap.box.lock.withLock { $0.machine.isDrainingUp }
            if stillDraining {
                scheduleDrainTimerIfNeeded(forToken: token, drainDeadlineTicks: drainDeadlineTicks)
            }
        }
        let callback = isTab ? onTab : onEscape
        onTab = nil
        onEscape = nil
        callback?()
    }

    private func finishDrainCleanup(forToken token: UInt64) {
        guard let tap = activeTap, tap.token == token else { return }
        cancelDrainTimer()
        tearDownInstalledTapNonisolated()
    }

    private func scheduleDrainTimerIfNeeded(forToken token: UInt64, drainDeadlineTicks: UInt64) {
        guard drainTimer == nil else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let remainingNs: UInt64 = drainDeadlineTicks > now ? (drainDeadlineTicks - now) : 0
        let delaySeconds = min(0.45, max(0.01, Double(remainingNs) / 1_000_000_000.0))
        let timer = Timer(timeInterval: delaySeconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.activeTap?.token == token else { return }
                self.finishDrainCleanup(forToken: token)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        drainTimer = timer
    }

    private func cancelDrainTimer() {
        drainTimer?.invalidate()
        drainTimer = nil
    }

    private nonisolated func tearDownInstalledTapNonisolated() {
        guard let tap = activeTap else { return }
        activeTap = nil
        tap.box.lock.withLock { locked in
            locked.machine.forceReset()
            locked.machPort = nil
        }
        CGEvent.tapEnable(tap: tap.port, enable: false)
        CFRunLoopRemoveSource(CFRunLoopGetMain(), tap.source, .commonModes)
        CFMachPortInvalidate(tap.port)
        let retained = tap.retainedUserInfo
        if Thread.isMainThread {
            retained.release()
        } else {
            DispatchQueue.main.async {
                retained.release()
            }
        }
    }
}

@MainActor
final class GlobalHotkeys {
    private nonisolated(unsafe) var refs: [EventHotKeyRef] = []
    private nonisolated(unsafe) var escapeRefs: [EventHotKeyRef] = []
    private nonisolated(unsafe) var confirmTabRefs: [EventHotKeyRef] = []
    private nonisolated(unsafe) var handler: EventHandlerRef?
    private nonisolated(unsafe) var confirmDeadlineTimer: Timer?
    private nonisolated(unsafe) var carbonTabDrainTimer: Timer?
    private nonisolated(unsafe) var carbonEscapeDrainTimer: Timer?
    private let confirmKeyTap = ConfirmKeyTap()
    private var pressed = Set<UInt32>()
    private var escapeStopEnabled = false
    private(set) var confirmCapsuleActive = false
    private var confirmCapsuleToken: UInt64 = 0
    private var carbonDrainingTabID: UInt32?
    private var carbonDrainingEscapeID: UInt32?
    private var voiceDown: (() -> Void)?
    private var voiceUp: (() -> Void)?
    private var show: (() -> Void)?
    private var escape: (() -> Void)?
    private var confirmCapsuleTab: (() -> Void)?
    private var confirmCapsuleEscape: (() -> Void)?
    private(set) var voiceLabel = "⌥ 空格"
    private(set) var showLabel = "⌃⌥ 空格"
    var isEscapeRegistered: Bool { !escapeRefs.isEmpty }
    var isConfirmTabRegistered: Bool { confirmKeyTap.isActive || !confirmTabRefs.isEmpty }

    deinit {
        confirmDeadlineTimer?.invalidate()
        confirmDeadlineTimer = nil
        carbonTabDrainTimer?.invalidate()
        carbonTabDrainTimer = nil
        carbonEscapeDrainTimer?.invalidate()
        carbonEscapeDrainTimer = nil
        for ref in confirmTabRefs {
            UnregisterEventHotKey(ref)
        }
        confirmTabRefs.removeAll()
        for ref in escapeRefs {
            UnregisterEventHotKey(ref)
        }
        escapeRefs.removeAll()
        for ref in refs {
            UnregisterEventHotKey(ref)
        }
        refs.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    func install(onVoiceDown: @escaping () -> Void, onVoiceUp: @escaping () -> Void,
                 onShow: @escaping () -> Void, onEscape: (() -> Void)? = nil) -> [String] {
        uninstall()
        voiceDown = onVoiceDown
        voiceUp = onVoiceUp
        show = onShow
        escape = onEscape
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var hotID = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &hotID)
            guard result == noErr, hotID.signature == diveHotkeySignature else { return OSStatus(eventNotHandledErr) }
            let down = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let listener = Unmanaged<GlobalHotkeys>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { listener.handle(hotID.id, down: down) }
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return ["全局快捷键监听未启动。请使用界面按钮。"] }
        var warnings = [String]()
        func register(_ id: UInt32, _ key: Int, _ modifiers: Int) -> Bool {
            var ref: EventHotKeyRef?
            let ok = RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: diveHotkeySignature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
            guard ok == noErr, let ref else { return false }
            refs.append(ref)
            return true
        }
        if !register(1, kVK_Space, optionKey) {
            if register(1, kVK_ANSI_V, controlKey | optionKey) { voiceLabel = "⌃⌥ V" }
            else { voiceLabel = "按钮"; warnings.append("听写快捷键被占用，请点击麦克风按钮。") }
        }
        if !register(3, kVK_Space, controlKey | optionKey) {
            if register(3, kVK_ANSI_D, controlKey | optionKey) { showLabel = "⌃⌥ D" }
            else { showLabel = "菜单栏"; warnings.append("呼出快捷键被占用，请通过菜单栏打开。") }
        }
        return warnings
    }

    func setEscapeStop(enabled: Bool) {
        escapeStopEnabled = enabled
        syncEscapeRegistration()
    }

    /// Scoped hotkey lease for an active confirmation capsule.
    /// Prefers a capsule-scoped `ConfirmKeyTap` (`CGEventTap` with synthetic pass-through,
    /// `CapsLock`/`Fn` immunity, and 450ms `keyUp` drain latch), falling back cleanly to
    /// Carbon `RegisterEventHotKey` (`0` + `alphaLock`) with delayed `keyUp` unregistration
    /// and a hard deadline watchdog so `Tab`/`Esc` can never remain intercepted.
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
                clearConfirmCapsuleState(forceImmediate: true)
                return
            }
            unregisterConfirmTabRefs()
            carbonEscapeDrainTimer?.invalidate()
            carbonEscapeDrainTimer = nil
            carbonDrainingEscapeID = nil
            confirmCapsuleActive = true
            confirmCapsuleTab = onTab
            confirmCapsuleEscape = onEscape
            syncEscapeRegistration()

            let clamped = (deadlineSeconds.isFinite && deadlineSeconds > 0)
                ? min(30.0, max(0.5, deadlineSeconds))
                : 10.5
            let nowTicks = DispatchTime.now().uptimeNanoseconds
            let deadlineNs = UInt64((clamped * 1_000_000_000.0).rounded())
            let (hardDeadlineTicks, overflow) = nowTicks.addingReportingOverflow(deadlineNs)
            let token = confirmCapsuleToken

            let tapStarted = confirmKeyTap.activate(
                token: token,
                hardDeadlineTicks: overflow ? UInt64.max : hardDeadlineTicks,
                onTab: { [weak self] in
                    guard let self, self.confirmCapsuleActive, self.confirmCapsuleToken == token else { return }
                    let cb = self.confirmCapsuleTab
                    cb?()
                },
                onEscape: { [weak self] in
                    guard let self, self.confirmCapsuleActive, self.confirmCapsuleToken == token else { return }
                    let cb = self.confirmCapsuleEscape
                    cb?()
                }
            )
            if !tapStarted {
                registerCarbonConfirmTabFallback()
            }

            let timer = Timer(timeInterval: clamped, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.confirmCapsuleToken == token else { return }
                    self.clearConfirmCapsuleState(forceImmediate: true)
                }
            }
            RunLoop.main.add(timer, forMode: .common)
            confirmDeadlineTimer = timer
        } else {
            clearConfirmCapsuleState(forceImmediate: false)
        }
    }

    private func registerCarbonConfirmTabFallback() {
        unregisterConfirmTabRefs()
        let variants: [(id: UInt32, modifiers: UInt32)] = [
            (4, 0),
            (5, UInt32(alphaLock))
        ]
        for variant in variants {
            var ref: EventHotKeyRef?
            let ok = RegisterEventHotKey(
                UInt32(kVK_Tab),
                variant.modifiers,
                EventHotKeyID(signature: diveHotkeySignature, id: variant.id),
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if ok == noErr, let ref {
                confirmTabRefs.append(ref)
            }
        }
    }

    private func unregisterConfirmTabRefs() {
        carbonTabDrainTimer?.invalidate()
        carbonTabDrainTimer = nil
        carbonDrainingTabID = nil
        for ref in confirmTabRefs {
            UnregisterEventHotKey(ref)
        }
        confirmTabRefs.removeAll()
        pressed.remove(4)
        pressed.remove(5)
    }

    private func scheduleCarbonTabDrainTimer(forID id: UInt32) {
        carbonTabDrainTimer?.invalidate()
        let timer = Timer(timeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.carbonDrainingTabID == id else { return }
                self.unregisterConfirmTabRefs()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        carbonTabDrainTimer = timer
    }

    private func scheduleCarbonEscapeDrainTimer(forID id: UInt32) {
        carbonEscapeDrainTimer?.invalidate()
        let timer = Timer(timeInterval: 0.45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.carbonDrainingEscapeID == id else { return }
                self.finishCarbonEscapeDrain(clearPressed: true)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        carbonEscapeDrainTimer = timer
    }

    private func finishCarbonEscapeDrain(clearPressed: Bool) {
        carbonEscapeDrainTimer?.invalidate()
        carbonEscapeDrainTimer = nil
        carbonDrainingEscapeID = nil
        if clearPressed {
            pressed.remove(2)
            pressed.remove(6)
        }
        syncEscapeRegistration()
    }

    private func clearConfirmCapsuleState(forceImmediate: Bool) {
        confirmCapsuleActive = false
        confirmCapsuleTab = nil
        confirmCapsuleEscape = nil
        if forceImmediate {
            confirmKeyTap.forceTearDown()
            unregisterConfirmTabRefs()
            carbonEscapeDrainTimer?.invalidate()
            carbonEscapeDrainTimer = nil
            carbonDrainingEscapeID = nil
            pressed.remove(2)
            pressed.remove(6)
        } else {
            confirmKeyTap.deactivate(allowDrainToFinish: true)
            if carbonDrainingTabID == nil {
                unregisterConfirmTabRefs()
            }
        }
        syncEscapeRegistration()
    }

    private func syncEscapeRegistration() {
        let shouldRegister = escapeStopEnabled || confirmCapsuleActive || carbonDrainingEscapeID != nil
        if shouldRegister {
            guard escapeRefs.isEmpty, handler != nil else { return }
            let variants: [(id: UInt32, modifiers: UInt32)] = [
                (2, 0),
                (6, UInt32(alphaLock))
            ]
            for variant in variants {
                var ref: EventHotKeyRef?
                let ok = RegisterEventHotKey(
                    UInt32(kVK_Escape),
                    variant.modifiers,
                    EventHotKeyID(signature: diveHotkeySignature, id: variant.id),
                    GetApplicationEventTarget(),
                    0,
                    &ref
                )
                if ok == noErr, let ref {
                    escapeRefs.append(ref)
                }
            }
        } else {
            for ref in escapeRefs {
                UnregisterEventHotKey(ref)
            }
            escapeRefs.removeAll()
            pressed.remove(2)
            pressed.remove(6)
        }
    }

    private func handle(_ id: UInt32, down: Bool) {
        if down {
            guard pressed.insert(id).inserted else { return }
            switch id {
            case 1: voiceDown?()
            case 2, 6:
                if confirmCapsuleActive {
                    guard carbonDrainingEscapeID == nil else { return }
                    carbonDrainingEscapeID = id
                    scheduleCarbonEscapeDrainTimer(forID: id)
                    let cb = confirmCapsuleEscape
                    cb?()
                } else if escapeStopEnabled, carbonDrainingEscapeID == nil {
                    escape?()
                }
            case 3: show?()
            case 4, 5:
                if confirmCapsuleActive {
                    carbonDrainingTabID = id
                    scheduleCarbonTabDrainTimer(forID: id)
                    let cb = confirmCapsuleTab
                    cb?()
                }
            default: break
            }
        } else {
            let wasPressed = pressed.remove(id) != nil
            if wasPressed && id == 1 {
                voiceUp?()
            } else if carbonDrainingTabID == id {
                unregisterConfirmTabRefs()
            } else if carbonDrainingEscapeID != nil && (id == 2 || id == 6) {
                finishCarbonEscapeDrain(clearPressed: false)
            }
        }
    }

    func uninstall() {
        escapeStopEnabled = false
        confirmDeadlineTimer?.invalidate()
        confirmDeadlineTimer = nil
        carbonEscapeDrainTimer?.invalidate()
        carbonEscapeDrainTimer = nil
        carbonDrainingEscapeID = nil
        clearConfirmCapsuleState(forceImmediate: true)
        syncEscapeRegistration()
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        pressed.removeAll()
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }
}

