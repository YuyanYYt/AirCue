import Foundation

/// Native Live tool for one proposed action. No shell, arbitrary URLs for
/// launching apps, raw down/up events, approval flags, batches or AX IDs.
/// All accepted actions go through the same executor as the visual planner.
enum LiveOperation {
    static let kinds: [Kind] = [.scroll, .drag, .key, .text, .search, .activate]

    static func tool() -> [String: Any] {
        let coordinate: [String: Any] = ["type": "integer", "minimum": 0, "maximum": 1000]
        let fields: [String: Any] = [
            "goal": ["type": "string", "description": "用户的完整目标和限制"],
            "kind": ["type": "string", "enum": kinds.map(\.rawValue)],
            "x": coordinate, "y": coordinate, "to_x": coordinate, "to_y": coordinate,
            "dx": ["type": "integer", "minimum": -2400, "maximum": 2400],
            "dy": ["type": "integer", "minimum": -2400, "maximum": 2400, "description": "滚轮像素。向上看前文用正值，向下看后文用负值"],
            "duration_ms": ["type": "integer", "minimum": 60, "maximum": 5000],
            "keys": ["type": "array", "items": ["type": "string"]],
            "text": ["type": "string", "description": "输入原文或实际检索词、已知网址"],
            "scope": ["type": "string", "enum": ModelSearchScope.allCases.map(\.rawValue)],
            "site": ["type": "string", "description": "仅 page 可选，用户指明的站点"],
            "app": ["type": "string", "description": "仅 activate，已安装应用的名称或标识"]
        ]
        let parameters: [String: Any] = ["type": "object", "properties": fields,
            "required": ["kind", "goal"], "additionalProperties": false]
        return [
            "type": "function", "name": LiveDecision.Kind.perform.rawValue,
            "description": "根据当前画面提议一个动作。scroll 给 x,y,dx,dy（向上 dy>0，向下 dy<0）；drag 从 x,y 到 to_x,to_y；key 给 keys；text 给 text；search 给 scope 和 text；activate 给 app。只填该动作字段。",
            "parameters": parameters
        ]
    }

    static func decode(_ object: [String:Any]) -> LiveDecision? {
        guard let goal = (object["goal"] as? String)?.trimmed, !goal.isEmpty, goal.count <= 1200,
              goal == goal.redacted, let name = object["kind"] as? String,
              let kind = Kind(rawValue: name), kinds.contains(kind) else { return nil }
        var fields = object.filter { $0.key != "goal" && !($0.value is NSNull) }
        let allowed: Set<String>
        switch kind {
        case .scroll:
            allowed = ["kind","x","y","dx","dy"]
        case .drag:
            allowed = ["kind","x","y","to_x","to_y","duration_ms"]
        case .key:
            allowed = ["kind","keys"]
            guard let keys = fields["keys"] as? [String], !keys.isEmpty else { return nil }
        case .text:
            allowed = ["kind","text"]
        case .search:
            allowed = ["kind","text","scope","site"]
            guard let rawScope = fields["scope"] as? String else { return nil }
            let scope = rawScope.trimmed.lowercased()
            guard ModelSearchScope(rawValue: scope) != nil else { return nil }
            fields["scope"] = scope
            if scope != ModelSearchScope.page.rawValue {
                fields.removeValue(forKey: "site")
            } else if let rawSite = fields["site"] as? String {
                let cleanSite = rawSite.trimmed
                if cleanSite.isEmpty { fields.removeValue(forKey: "site") }
                else { fields["site"] = cleanSite }
            }
        case .activate:
            allowed = ["kind","app"]
        default: return nil
        }
        guard Set(fields.keys).isSubset(of: allowed) else { return nil }
        for key in ["x","y","to_x","to_y","dx","dy","duration_ms"] {
            guard let raw = fields[key] else { continue }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let integer = Int(exactly: number.doubleValue) else { return nil }
            fields[key] = integer
        }
        if kind == .drag {
            guard let x = fields.removeValue(forKey:"x") as? Int,
                  let y = fields.removeValue(forKey:"y") as? Int,
                  let x2 = fields.removeValue(forKey:"to_x") as? Int,
                  let y2 = fields.removeValue(forKey:"to_y") as? Int,
                  x != x2 || y != y2, (fields["duration_ms"] as? Int ?? 300) >= 60 else { return nil }
            fields["from"] = ["x":x, "y":y]
            fields["to"] = ["x":x2, "y":y2]
        }
        guard let bytes = try? JSONSerialization.data(withJSONObject: fields),
              let action = try? Core.parse(String(decoding: bytes, as: UTF8.self)), action.kind == kind,
              action.text == action.text?.redacted, action.app == action.app?.redacted,
              action.site == action.site?.redacted else { return nil }
        return .init(kind:.perform, text:goal, site:action.site, query:kind == .search ? action.text : nil,
                     scope:action.scope, operation:action)
    }
}
