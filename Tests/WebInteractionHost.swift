// Offline WKWebView integration fixture. Only counts and a match bit leave the page.
import AppKit
import WebKit

private let page = #"""
<!doctype html>
<html lang="zh-CN">
<meta charset="utf-8">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">
<title>网页练习</title>
<style>
* {box-sizing:border-box}
body {margin:0;background:#111725;color:#f7f9ff;font:16px system-ui}
header,form,footer {display:flex;align-items:center}
header,footer {justify-content:space-between;padding:0 40px}
header {height:94px}
strong {font-size:21px;letter-spacing:2px}
form {gap:8px}
input,button {border:0;border-radius:10px;padding:0 18px;font:inherit;height:44px}
input {width:min(44vw,408px);color:#172339;background:#f3f7ff}
input:focus,button:focus-visible {outline:3px solid #83b8ff;outline-offset:2px}
button {cursor:pointer;color:#fff;background:#2467db;width:98px;font-weight:600}
button:hover {background:#3477ef}
main {position:relative;overflow:hidden;height:calc(100vh - 154px);display:grid;align-content:end}
main::before {content:"";position:absolute;inset:-15% -80%;background:
 radial-gradient(circle at 64% 40%,#ffe5bd 0 3%,transparent 3.1%),
 linear-gradient(135deg,#152e59,#566c91 30%,#cc8163 50%,#307b94 70%,#223460);
 animation:pan 8s ease-in-out infinite alternate}
@keyframes pan {from {transform:translateX(-23%)} to {transform:translateX(23%)}}
section {position:relative;padding:90px 40px 38px;background:linear-gradient(transparent,#111725ee)}
h1 {font-size:32px;margin:12px 0 0;overflow-wrap:anywhere}
footer {height:60px;color:#bdc9de}
</style>
<header>
  <strong>影片放映室</strong>
  <form>
    <input id="term" type="text" aria-label="影片关键词" autocomplete="off" spellcheck="false">
    <button type="submit">搜索</button>
  </form>
</header>
<main>
  <section role="status" aria-live="polite">
    <span id="caption">今日推荐</span>
    <h1 id="result">山海之间</h1>
  </section>
</main>
<footer><span>本机离线练习</span><span id="count">已提交 0 次</span></footer>
<script>
const field = document.querySelector('#term');
const hints = ['今天想看什么', '输入片名或演员', '找一部喜欢的电影'];
field.placeholder = hints[Math.floor(Math.random() * hints.length)];
let submits = 0;
function report(event) {
  window.webkit.messageHandlers.receipt.postMessage({
    event, submits, length: Array.from(field.value).length,
    matched: field.value === '西游记'
  });
}
field.addEventListener('focus', () => report('focus'));
field.addEventListener('input', () => report('input'));
field.addEventListener('keydown', e => {
  if (e.key === 'Enter' && !e.isComposing) report('return');
});
document.querySelector('button').addEventListener('click', e => {
  if (e.detail > 0) report('pointer');
});
document.querySelector('form').addEventListener('submit', e => {
  e.preventDefault();
  submits++;
  document.querySelector('#caption').textContent = '搜索结果';
  document.querySelector('#result').textContent = field.value ? '已搜索「' + field.value + '」' : '搜索词为空';
  document.querySelector('#count').textContent = '已提交 ' + submits + ' 次';
  report('submit');
});
report('ready');
</script>
</html>
"""#

@MainActor private final class WebHost: NSObject, NSApplicationDelegate, WKScriptMessageHandler, WKNavigationDelegate {
    private var window: NSWindow!
    private var sequence = 0
    private let run = UUID().uuidString
    private let path = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("web-results.jsonl")

    func applicationDidFinishLaunching(_ notification: Notification) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(self, name: "receipt")
        let bounds = NSRect(x: 0, y: 0, width: 890, height: 525)
        let web = WKWebView(frame: bounds, configuration: config)
        web.navigationDelegate = self
        window = NSWindow(contentRect: bounds, styleMask: [.titled, .closable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "网页练习"
        window.isReleasedWhenClosed = false
        window.contentView = web
        window.center()
        let menu = NSMenu()
        let item = menu.addItem(withTitle: window.title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: window.title)
        item.submenu?.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        NSApp.mainMenu = menu
        window.makeKeyAndOrderFront(nil)
        web.loadHTMLString(page, baseURL: nil)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString == "about:blank" ? .allow : .cancel)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let data = message.body as? [String: Any],
              let event = data["event"] as? String,
              ["ready", "focus", "input", "pointer", "return", "submit"].contains(event),
              let submits = data["submits"] as? Int, let length = data["length"] as? Int,
              let matched = data["matched"] as? Bool else { return }
        sequence += 1
        let row: [String: Any] = ["run": run, "seq": sequence, "time": Date().timeIntervalSince1970,
                                 "event": event, "length": length, "matched": matched, "submits": submits]
        do {
            var bytes = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            bytes.append(10)
            if !FileManager.default.fileExists(atPath: path.path) {
                FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let log = try FileHandle(forWritingTo: path)
            defer { try? log.close() }
            try log.seekToEnd()
            try log.write(contentsOf: bytes)
        } catch {
            window.title = "网页练习 · 本地记录写入失败"
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main @MainActor struct WebInteractionHost {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let host = WebHost()
        app.delegate = host
        withExtendedLifetime(host) { app.run() }
    }
}
