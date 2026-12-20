import Foundation
import CoreGraphics

enum CommandTokenizer {
    private struct WireEnvelope: Decodable {
        let commands: [WireCommand]?
        let repaired: Bool?
        let error: String?
    }

    private struct WireCommand: Decodable {
        let type: String
        let action: Action?
        let text: String?
        let primitive: String?
        let from: UnitPoint?
        let to: UnitPoint?
        let points: [UnitPoint]?
        let x: Double?
        let y: Double?
        let w: Double?
        let h: Double?
        let center: UnitPoint?
        let radius: Double?
        let startAngle: Double?
        let endAngle: Double?
        let point: UnitPoint?
        let color: String?
        let size: Double?
        let speed: Double?
        let label: String?
        let mode: String?
        let op: String?

        func decodeAll() throws -> [DecodedCommand] {
            switch type {
            case "action":
                guard let action else {
                    throw ModelFormatError(description: "动作指令缺少 action 字段。")
                }
                return [.action(action)]
            case "speech":
                guard let text, !text.trimmed.isEmpty else {
                    throw ModelFormatError(description: "语音指令缺少文本内容。")
                }
                return [.speech(text)]
            case "drawing":
                guard let primitive else {
                    throw ModelFormatError(description: "绘图指令缺少 primitive 字段。")
                }
                return try decodeDrawing(primitive)
            default:
                throw ModelFormatError(description: "不支持的指令类型：\(type)")
            }
        }

        private func clampedUnit(_ v: Double) -> UInt16 {
            UInt16(max(0, min(1000, Int(v.rounded()))))
        }

        private func decodeDrawing(_ prim: String) throws -> [DecodedCommand] {
            let resolvedColor = color ?? "red"
            let resolvedSize = size ?? 3.0
            let cleanLabel = label?.trimmed
            switch prim {
            case "line":
                guard let from, let to else {
                    throw ModelFormatError(description: "line 缺少起点或终点。")
                }
                return [.drawing(.line(from: from, to: to, color: resolvedColor, size: resolvedSize, speed: speed))]
            case "polyline":
                guard let points, points.count >= 2 else {
                    throw ModelFormatError(description: "polyline 至少需要 2 个坐标点。")
                }
                return [.drawing(.polyline(points: points, color: resolvedColor, size: resolvedSize, speed: speed))]
            case "rectangle":
                guard let x, let y, let w, let h else {
                    throw ModelFormatError(description: "rectangle 缺少几何参数。")
                }
                let rectPrim = DrawingPrimitive.rectangle(
                    rect: CGRect(x: x, y: y, width: w, height: h),
                    color: resolvedColor,
                    size: resolvedSize,
                    speed: speed
                )
                if let cleanLabel, !cleanLabel.isEmpty {
                    let ax = clampedUnit(x + w * 0.5)
                    let ay = clampedUnit(y > 36 ? y - 20 : min(1000, y + h + 20))
                    return [
                        .drawing(rectPrim),
                        .drawing(.text1(point: UnitPoint(ax, ay), text: cleanLabel, color: resolvedColor, size: resolvedSize))
                    ]
                }
                return [.drawing(rectPrim)]
            case "circle":
                guard let center, let radius else {
                    throw ModelFormatError(description: "circle 缺少圆心或半径。")
                }
                let circlePrim = DrawingPrimitive.circle(
                    center: center,
                    radius: radius,
                    color: resolvedColor,
                    size: resolvedSize,
                    speed: speed
                )
                if let cleanLabel, !cleanLabel.isEmpty {
                    let topY = Double(center.y) - radius
                    let ay = clampedUnit(topY > 30 ? topY - 18 : min(1000, Double(center.y) + radius + 18))
                    return [
                        .drawing(circlePrim),
                        .drawing(.text1(point: UnitPoint(center.x, ay), text: cleanLabel, color: resolvedColor, size: resolvedSize))
                    ]
                }
                return [.drawing(circlePrim)]
            case "arc":
                guard let center, let radius, let startAngle, let endAngle else {
                    throw ModelFormatError(description: "arc 缺少圆心、半径或角度。")
                }
                return [.drawing(.arc(
                    center: center,
                    radius: radius,
                    startAngle: startAngle,
                    endAngle: endAngle,
                    color: resolvedColor,
                    size: resolvedSize,
                    speed: speed
                ))]
            case "arrow":
                guard let from, let to else {
                    throw ModelFormatError(description: "arrow 缺少起点或终点。")
                }
                let arrowPrim = DrawingPrimitive.arrow(from: from, to: to, color: resolvedColor, size: resolvedSize, speed: speed)
                if let cleanLabel, !cleanLabel.isEmpty {
                    let ay = clampedUnit(to.y > 36 ? Double(to.y) - 24 : min(1000, Double(to.y) + 24))
                    return [
                        .drawing(arrowPrim),
                        .drawing(.text1(point: UnitPoint(to.x, ay), text: cleanLabel, color: resolvedColor, size: resolvedSize))
                    ]
                }
                return [.drawing(arrowPrim)]
            case "text1":
                guard let point, let text else {
                    throw ModelFormatError(description: "text1 缺少坐标或文本。")
                }
                return [.drawing(.text1(point: point, text: text, color: resolvedColor, size: resolvedSize))]
            case "background":
                switch mode {
                case "on":
                    return [.drawing(.background(.on(color: color ?? "black")))]
                case "off":
                    return [.drawing(.background(.off))]
                case "move":
                    guard let point else {
                        throw ModelFormatError(description: "bg move 缺少坐标。")
                    }
                    return [.drawing(.background(.move(point: point)))]
                case "down":
                    return [.drawing(.background(.down))]
                case "up":
                    return [.drawing(.background(.up))]
                default:
                    throw ModelFormatError(description: "无效的 bg 模式：\(mode ?? "")")
                }
            case "erase":
                guard let point else {
                    throw ModelFormatError(description: "erase 缺少坐标。")
                }
                return [.drawing(.erase(point: point))]
            case "selection":
                switch op {
                case "copy":
                    return [.drawing(.selection(.copy))]
                case "cut":
                    return [.drawing(.selection(.cut))]
                case "paste":
                    return [.drawing(.selection(.paste(point: point)))]
                default:
                    throw ModelFormatError(description: "无效的 selection 操作：\(op ?? "")")
                }
            case "clear":
                return [.drawing(.clear)]
            default:
                throw ModelFormatError(description: "不支持的绘图原语：\(prim)")
            }
        }
    }

    static func parse(_ raw: String) throws -> [DecodedCommand] {
        let data = Data(raw.utf8)
        guard !data.isEmpty else {
            throw ModelFormatError(description: "指令内容为空。")
        }
        let envelope: WireEnvelope = try data.withUnsafeBytes { buffer in
            let base = buffer.bindMemory(to: UInt8.self).baseAddress
            guard let ptr = cpt_parse_dsl(base, buffer.count) else {
                throw DiveError("指令长度超出限制。")
            }
            defer { cpt_free(ptr) }
            return try JSONDecoder().decode(WireEnvelope.self, from: Data(bytes: ptr, count: strlen(ptr)))
        }
        if let err = envelope.error {
            throw ModelFormatError(description: err)
        }
        guard let wireCommands = envelope.commands, !wireCommands.isEmpty else {
            throw ModelFormatError(description: "未解析出有效指令。")
        }
        return try wireCommands.flatMap { try $0.decodeAll() }
    }
}

extension Core {
    static func parseCommands(_ raw: String) throws -> [DecodedCommand] {
        try CommandTokenizer.parse(raw)
    }
}
