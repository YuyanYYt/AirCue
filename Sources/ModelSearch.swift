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
    search 先核对可见项（遵循可见优先与同音分级规则）；浏览器中用 search 并明确 scope：
    • navigate：访问可信域名或 HTTP(S) 网址（域名不确定先 web 找官方入口）。
    • web：浏览器全网检索；page：当前网页正文检索（限站填 site）；app：原生应用内搜索（换应用先 activate）。
    • text：仅放修正同音/数字后的实际检索词，保留原文/否定/数量；提交后看新画面核实结果区。
    """

    init(action: Action, inBrowser: Bool) throws {
        guard action.kind == .search, let payload = action.text?.trimmed,
              !payload.isEmpty, payload.count <= 200, payload == payload.redacted,
              payload.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw DiveError("检索内容无效，未输入。")
        }
        // Older planners used a bare search for a native app. A browser
        // always needs an explicit choice, including on an empty tab.
        guard let scope = action.scope ?? (inBrowser ? nil : .app) else {
            throw DiveError("模型尚未明确检索范围，未输入。")
        }
        if !inBrowser && scope != .app {
            throw DiveError("当前前台应用不是浏览器，不能直接执行网页\(scope.title)，请先用 activate 切换到浏览器。")
        }
        guard (scope != .app) == inBrowser,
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
