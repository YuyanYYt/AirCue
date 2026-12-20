// Offline AppKit fixture. The player is a clock and a progress bar, with no audio or network.
import AppKit

@MainActor private final class Meter: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let t = ProcessInfo.processInfo.systemUptime
        NSColor.systemTeal.setFill()
        for i in 0..<8 {
            let h = 19 + 12 * sin(t * 5 + Double(i) * 0.9)
            let bar = NSRect(x: Double(i * 6), y: (bounds.height - h) / 2, width: 4, height: h)
            NSBezierPath(roundedRect: bar, xRadius: 2, yRadius: 2).fill()
        }
    }
}

@MainActor private final class ResultsHost: NSObject, NSApplicationDelegate {
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 520),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    private let meter = Meter(frame: NSRect(x: 34, y: 454, width: 48, height: 36))
    private let field = NSSearchField(frame: NSRect(x: 34, y: 398, width: 590, height: 32))
    private let list = NSView(frame: NSRect(x: 34, y: 119, width: 712, height: 212))
    private let progress = NSProgressIndicator(frame: NSRect(x: 34, y: 31, width: 712, height: 14))
    private let heading = NSTextField(labelWithString: "")
    private let status = NSTextField(labelWithString: "")
    private let counts = NSTextField(labelWithString: "")
    private let example = "春天 海边"
    private var query = ""
    private var titles = [String]()
    private var buttons = [NSButton]()
    private var accessibleRows = [NSView]()
    private var showingResults = false
    private var selected = 0  // One-based visual row. Zero means no selection.
    private var playing = false
    private var started = 0.0
    private var elapsed = 0.0
    private var submits = 0, plays = 0, pauses = 0
    private var sequence = 0
    private let run = UUID().uuidString
    private let log = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("list-results.jsonl")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let app = menu.addItem(withTitle: "列表练习", action: nil, keyEquivalent: "")
        app.submenu = NSMenu(title: "列表练习")
        app.submenu?.addItem(withTitle: "退出列表练习", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let file = menu.addItem(withTitle: "文件", action: nil, keyEquivalent: "")
        file.submenu = NSMenu(title: "文件")
        file.submenu?.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = menu
        window.isReleasedWhenClosed = false
        let content = window.contentView!
        content.addSubview(meter)
        label(NSTextField(labelWithString: "列表练习"), in: content, x: 96, y: 454, width: 240, size: 24)
        let note = NSTextField(labelWithString: "本机离线模拟 · 无音频输出")
        note.alignment = .right
        label(note, in: content, x: 390, y: 462, width: 356, size: 14)
        field.controlSize = .large
        field.placeholderString = "搜索名称或作者"
        field.sendsWholeSearchString = true
        field.target = self
        field.action = #selector(submit(_:))
        content.addSubview(field)
        let submitButton = NSButton(title: "搜索", target: self, action: #selector(submit(_:)))
        submitButton.controlSize = .large
        submitButton.frame = NSRect(x: 634, y: 395, width: 112, height: 38)
        content.addSubview(submitButton)
        window.initialFirstResponder = submitButton
        label(heading, in: content, x: 34, y: 343, width: 712, size: 20)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.group)
        content.addSubview(list)
        label(status, in: content, x: 34, y: 63, width: 410, size: 16)
        counts.alignment = .right
        label(counts, in: content, x: 448, y: 64, width: 298, size: 14)
        progress.isIndeterminate = false
        progress.maxValue = 180
        content.addSubview(progress)
        showRecent()
        window.center()
        window.makeKeyAndOrderFront(nil)
        report("ready")
        Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func label(_ text: NSTextField, in view: NSView, x: CGFloat, y: CGFloat, width: CGFloat, size: CGFloat) {
        text.frame = NSRect(x: x, y: y, width: width, height: size + 10)
        text.font = .systemFont(ofSize: size, weight: size >= 20 ? .semibold : .regular)
        if size < 16 { text.textColor = .secondaryLabelColor }
        text.lineBreakMode = .byTruncatingTail
        view.addSubview(text)
    }

    private func showRecent() {
        resetRows()
        showingResults = false
        heading.stringValue = "最近搜索"
        window.title = "列表练习 · 最近搜索"
        appendRow(example + " · 上次收听")
        appendRow("雨后的山谷")
        status.stringValue = "尚未播放"
    }

    @objc private func submit(_ sender: NSControl) {
        query = field.stringValue
        showRecent()
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        submits += 1
        let request = submits
        let term = query
        window.title = "列表练习 · 正在搜索…"
        heading.stringValue = "最近搜索    ·    正在搜索「\(term)」…"
        let key = NSApp.currentEvent
        let enter = key?.type == .keyDown && (key?.keyCode == 36 || key?.keyCode == 76)
        report("submit", cause: sender === field ? (enter ? "return" : "field") : "button")
        // A history match stays visible while the new request is in flight.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(720)) { [weak self] in
            guard let self, self.submits == request, self.query == term else { return }
            self.resetRows()
            self.showingResults = true
            self.window.title = "列表练习 · 搜索结果 3 项"
            self.heading.stringValue = "「\(term)」的搜索结果"
            self.status.stringValue = "尚未播放"
            self.appendRow(term + " · 原版")
            self.appendRow(term + " · 现场版")
            self.appendRow(term + " · 器乐版")
            self.report("results")
            // A later batch changes the AX traversal order without moving the existing rows.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(850)) { [weak self] in
                guard let self, self.submits == request, self.showingResults else { return }
                self.appendRow(term + " · 录音室版")
                if self.selected == 0 { self.window.title = "列表练习 · 搜索结果 4 项" }
                self.report("expand")
            }
        }
    }

    private func resetRows() {
        accessibleRows.removeAll()
        list.setAccessibilityChildren([])
        list.setAccessibilityVisibleChildren([])
        list.subviews.forEach { $0.removeFromSuperview() }
        titles.removeAll()
        buttons.removeAll()
        selected = 0
        playing = false
        elapsed = 0
        progress.doubleValue = 0
    }

    private func appendRow(_ title: String) {
        let row = titles.count + 1
        let y = CGFloat(212 - row * 53)
        let number = NSTextField(labelWithString: String(format: "%02d", row))
        label(number, in: list, x: 0, y: y + 15, width: 38, size: 14)
        let name = NSTextField(labelWithString: title)
        label(name, in: list, x: 45, y: y + 13, width: 540, size: 17)
        let button = NSButton(title: "播放", target: self, action: #selector(toggle(_:)))
        button.tag = row
        button.frame = NSRect(x: 606, y: y + 8, width: 106, height: 37)
        button.controlSize = .large
        list.addSubview(button)
        titles.append(title)
        buttons.append(button)
        updateButton(button)
        // Expose real controls, newest batch first. Visual rank follows the on-screen Y coordinate.
        accessibleRows.insert(contentsOf: [number, name, button], at: 0)
        list.setAccessibilityChildren(accessibleRows)
        list.setAccessibilityVisibleChildren(accessibleRows)
    }

    private func updateButton(_ button: NSButton) {
        let active = playing && selected == button.tag
        button.title = active ? "暂停" : "播放"
        button.setAccessibilityTitle(button.title + " " + titles[button.tag - 1])
    }

    @objc private func toggle(_ sender: NSButton) {
        guard buttons.contains(sender) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if playing && selected == sender.tag {
            elapsed = now - started
            playing = false
            pauses += 1
        } else {
            if selected != sender.tag { elapsed = 0 }
            selected = sender.tag
            started = now - elapsed
            playing = true
            plays += 1
        }
        buttons.forEach(updateButton)
        updatePlayer()
        report(playing ? "play" : "pause")
    }

    private func tick() {
        meter.needsDisplay = true
        guard playing else { return }
        let previous = Int(elapsed)
        elapsed = ProcessInfo.processInfo.systemUptime - started
        progress.doubleValue = elapsed.truncatingRemainder(dividingBy: progress.maxValue)
        if previous != Int(elapsed) {
            updatePlayer()
            if previous == 0 { report("progress") }
        }
    }

    private func updatePlayer() {
        let seconds = Int(elapsed) % Int(progress.maxValue)
        let clock = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        let state = playing ? "正在播放" : "已暂停"
        status.stringValue = "\(state)    \(clock)    \(titles[selected - 1])"
        window.title = "列表练习 · \(state) \(selected) · \(clock)"
        progress.doubleValue = Double(seconds)
    }

    private func report(_ event: String, cause: String = "") {
        sequence += 1
        counts.stringValue = "提交 \(submits) 次 · 播放 \(plays) 次 · 暂停 \(pauses) 次"
        let receipt: [String: Any] = [
            "run": run, "seq": sequence, "time": Date().timeIntervalSince1970, "event": event, "cause": cause,
            "length": query.count, "matched": query == example,
            "normalizedMatched": query.filter { !$0.isWhitespace } == example.filter { !$0.isWhitespace },
            "submits": submits, "plays": plays, "pauses": pauses, "playing": playing, "seconds": Int(elapsed),
            "section": showingResults ? "results" : "recent", "rows": buttons.count,
            "row": selected, "first": showingResults && selected == 1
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
            counts.stringValue = "本地回执写入失败"
            counts.textColor = .systemRed
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationWillTerminate(_ notification: Notification) { report("quit") }
}

@main @MainActor struct ResultsFixture {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let host = ResultsHost()
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }
}
