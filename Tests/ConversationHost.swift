// Offline macOS interaction fixture. No external recipients, no sockets, no
// clipboard access. The receipt never includes the editable field's value.
import AppKit

@MainActor private final class ConversationHost: NSObject, NSApplicationDelegate, NSTextFieldDelegate {
    private let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 800, height: 458),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let people = ["小周", "小林", "小禾"]
    private let expected = "明天下午三点见"
    private let title = NSTextField(labelWithString: "")
    private let message = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let draft = NSTextField(frame: .init(x: 232, y: 46, width: 422, height: 38))
    private var buttons: [NSButton] = []
    private var lastMessage: [Int: String] = [:]
    private var selected = 0
    private var sends = 0, attempts = 0, sequence = 0
    private let run = UUID().uuidString
    private let log = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("conversation-results.jsonl")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bar = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let item = bar.addItem(withTitle: name, action: nil, keyEquivalent: "")
            let sub = NSMenu(title: name)
            item.submenu = sub
            return sub
        }
        menu("对话练习").addItem(withTitle: "退出对话练习", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu("文件").addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        menu("编辑").addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        NSApp.mainMenu = bar
        window.isReleasedWhenClosed = false
        let view = window.contentView!
        func label(_ text: NSTextField, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ size: CGFloat) {
            text.frame = .init(x: x, y: y, width: width, height: size + 12)
            text.font = .systemFont(ofSize: size, weight: size >= 20 ? .semibold : .regular)
            view.addSubview(text)
        }
        label(NSTextField(labelWithString: "联系人"), 26, 388, 150, 20)
        for (index, name) in people.enumerated() {
            let button = NSButton(title: name, target: self, action: #selector(select(_:)))
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .rounded
            button.controlSize = .large
            button.tag = index
            button.frame = .init(x: 18, y: CGFloat(320 - index*54), width: 162, height: 42)
            buttons.append(button)
            view.addSubview(button)
        }
        let divider = NSBox(frame: .init(x: 198, y: 18, width: 1, height: 422))
        divider.boxType = .separator
        view.addSubview(divider)
        label(title, 232, 386, 304, 23)
        let note = NSTextField(labelWithString: "离线模拟 · 仅在本机显示")
        note.textColor = .secondaryLabelColor
        note.alignment = .right
        label(note, 527, 389, 239, 14)
        message.alignment = .right
        label(message, 232, 221, 534, 19)
        status.textColor = .secondaryLabelColor
        label(status, 232, 99, 534, 14)
        draft.controlSize = .large
        draft.font = .systemFont(ofSize: 18)
        draft.placeholderString = "输入消息"
        draft.usesSingleLineMode = true
        draft.delegate = self
        view.addSubview(draft)
        let send = NSButton(title: "发送", target: self, action: #selector(sendButton(_:)))
        send.controlSize = .large
        send.frame = .init(x: 664, y: 42, width: 108, height: 44)
        view.addSubview(send)
        window.initialFirstResponder = buttons[0]
        refresh()
        window.center()
        window.makeKeyAndOrderFront(nil)
        report("ready")
    }

    private func refresh() {
        for button in buttons { button.state = button.tag == selected ? .on : .off }
        window.title = "对话练习 · " + people[selected]
        title.stringValue = "与" + people[selected] + "的对话"
        message.stringValue = lastMessage[selected] ?? "暂无消息"
        message.textColor = lastMessage[selected] == nil ? .secondaryLabelColor : .labelColor
        status.stringValue = "本次模拟共发送 \(sends) 条"
    }

    @objc private func select(_ sender: NSButton) {
        if selected != sender.tag { draft.stringValue = "" }
        selected = sender.tag
        refresh()
        report("select")
    }

    func controlTextDidBeginEditing(_ notification: Notification) { report("focus") }
    func controlTextDidChange(_ notification: Notification) { report("input") }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard control === draft, selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        submit(cause: "return")
        return true
    }
    @objc private func sendButton(_ sender: NSButton) { submit(cause: "button") }
    private func submit(cause: String) {
        attempts += 1
        guard !draft.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            status.stringValue = "消息为空，未发送"
            report("empty", cause: cause)
            return
        }
        sends += 1
        let display = draft.stringValue == expected ? expected : "内容与练习文本不同"
        lastMessage[selected] = display + "   ·   已发送"
        report("send", cause: cause)
        draft.stringValue = ""
        refresh()
    }

    private func report(_ event: String, cause: String = "") {
        sequence += 1
        let recipientOK = people[selected] == "小林"
        let bodyOK = draft.stringValue == expected
        let receipt: [String: Any] = [
            "run": run, "seq": sequence, "time": Date().timeIntervalSince1970, "event": event,
            "cause": cause, "attempts": attempts, "sends": sends,
            "recipientMatched": recipientOK, "contentMatched": bodyOK, "matched": recipientOK && bodyOK
        ]
        do {
            var data = try JSONSerialization.data(withJSONObject: receipt, options: .sortedKeys)
            data.append(10)
            if !FileManager.default.fileExists(atPath: log.path) {
                FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let file = try FileHandle(forWritingTo: log)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        } catch {
            status.stringValue = "无法写入本机回执"
            status.textColor = .systemRed
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { report("quit") }
}

@main @MainActor struct ConversationFixture {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = ConversationHost()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
