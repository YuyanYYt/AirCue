import Foundation

/// The planner supplies both the destination and the payload. Neither the
/// foreground page nor a fragment of a transcript is a default web scope.
enum ModelSearchScope: String, Codable, CaseIterable, Sendable {
    case web, navigate, page, app

    var title: String {
        switch self {
        case .web: return "全网搜索"
        case .navigate: return "访问网站"
        case .page: return "站内搜索"
        case .app: return "应用内搜索"
        }
    }
}

struct ModelSearchPlan: Equatable, Sendable {
    let scope: ModelSearchScope
    let text: String
    let site: String?
    let destinationHost: String?

    static let directive = """
    发起 search 前，先核对当前可见画面与列表中是否已有精确匹配或唯一合理的同音/近音匹配项；若已有则直接点选，严禁跳过可见同音项去盲搜字面转写词。
    检索前结合本轮原话、刚刚打开的应用、当前网页用途与对话，自己决定范围和实际输入。浏览器中用 search 并明确 scope，禁止靠按键、直接粘贴或点击无关搜索框绕开范围。当前非空页面和可见搜索框本身不代表用户要站内搜。
    • navigate 访问确定的网址，text 只放可信的域名或 HTTP(S) 网址。域名不确定时用 web 找官方入口，再看结果选正确站点，避开广告。想访问网站时，看到搜索结果不能算已到站。
    • web 用浏览器全网检索。page 只在当前网页正文检索，限定了站名时另填 site，核实后再输入。在无关页面先导航到正确站点。app 只用于原生应用内。需要换应用先用 activate，等待新画面。
    • text 只放实际要输入的内容。结合发音、实体、上下文修正同音和数字读法，去掉口头指令和无关修饰，保留用户明确要求的原文、否定、数量和限定词。无法区分意图时只问关键歧义。提交后用新画面核实，保留后续目标。
    """

    init(action: Action, inBrowser: Bool) throws {
        guard action.kind == .search, let payload = action.text?.trimmed,
              !payload.isEmpty, payload.count <= 200, payload == payload.redacted,
              payload.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw DiveError("检索内容无效，未输入。")
        }
        // Older planners used a bare search for a native app. A browser
        // always needs an explicit choice, including on an empty tab.
        guard let scope = action.scope ?? (inBrowser ? nil : .app),
              (scope != .app) == inBrowser,
              action.site == nil || scope == .page else {
            throw DiveError("模型尚未明确检索范围，未输入。")
        }
        let name = action.site?.trimmed
        if let name {
            guard !name.isEmpty, name.count <= 100, name == name.redacted,
                  name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw DiveError("无法核实站点名称。")
            }
        }
        self.scope = scope
        site = name
        text = payload
        switch scope {
        case .navigate:
            guard let host = Self.webHost(payload) else { throw DiveError("网址无效，仅接受普通网页地址。") }
            destinationHost = host
        case .web, .page:
            guard BrowserSearch.plainQuery(payload) else { throw DiveError("请提供普通搜索词。") }
            destinationHost = nil
        case .app:
            destinationHost = nil
        }
    }

    /// Reject commands, file paths, credentials and non-web schemes before
    /// touching an address bar. Keep the model's exact validated URL.
    static func webHost(_ text: String) -> String? {
        guard !text.isEmpty, !text.contains("\\"),
              text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
              let parts = URLComponents(string: text.contains("://") ? text : "https://" + text),
              ["https","http"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.port == nil,
              let host = parts.host?.lowercased(), host.utf8.count <= 253,
              host.contains("."), host.last?.isLetter == true,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" }
              }), parts.url != nil else { return nil }
        return host
    }
}
