import Combine
import Foundation
import SwiftUI

// MARK: - Dashboard Navigation & Onboarding Steps

enum DashboardSection: String, CaseIterable, Identifiable, Sendable {
    case overview
    case quickstart
    case providers
    case plans
    case permissions
    case shortcuts
    case advanced

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "概览"
        case .quickstart: return "快速开始"
        case .providers: return "模型服务商"
        case .plans: return "模型方案"
        case .permissions: return "系统权限"
        case .shortcuts: return "快捷键"
        case .advanced: return "高级设置"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: return "配置状态与功能可用性总览"
        case .quickstart: return "分步完成权限、模型与连接验证"
        case .providers: return "管理模型接口地址与本地密钥"
        case .plans: return "选择预设方案或切换已保存组合"
        case .permissions: return "检测并授权 macOS 系统能力"
        case .shortcuts: return "全局唤起、对讲与紧急停止"
        case .advanced: return "输出协议、思考等级、双脑规划与安全"
        }
    }

    var icon: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .quickstart: return "sparkles"
        case .providers: return "server.rack"
        case .plans: return "square.stack.3d.up"
        case .permissions: return "lock.shield"
        case .shortcuts: return "command"
        case .advanced: return "slider.horizontal.3"
        }
    }
}

enum OnboardingStep: Int, CaseIterable, Identifiable, Codable, Sendable {
    case permissions = 1
    case models = 2
    case verification = 3
    case complete = 4

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .permissions: return "系统环境与权限"
        case .models: return "模型服务配置"
        case .verification: return "连接检测"
        case .complete: return "完成配置"
        }
    }

    var shortTitle: String {
        switch self {
        case .permissions: return "系统权限"
        case .models: return "模型配置"
        case .verification: return "连接检测"
        case .complete: return "开始使用"
        }
    }

    var summary: String {
        switch self {
        case .permissions: return "授予桌面读取、自动操作与语音所需权限"
        case .models: return "按使用方式挑选最合适的模型组合"
        case .verification: return "用内置模拟窗口检查主模型连接"
        case .complete: return "核对当前可用能力并完成首次体验"
        }
    }

    var icon: String {
        switch self {
        case .permissions: return "lock.shield"
        case .models: return "cpu"
        case .verification: return "checkmark.shield"
        case .complete: return "play.circle"
        }
    }
}

enum StepProgressState: Equatable, Sendable {
    case completed
    case partial
    case pending
    case warning

    var label: String {
        switch self {
        case .completed: return "已完成"
        case .partial: return "部分就绪"
        case .pending: return "待配置"
        case .warning: return "需处理"
        }
    }
}

// MARK: - Model Scheme Presets (Plans A / B / C / D)

enum ModelSchemePreset: String, CaseIterable, Identifiable, Sendable {
    case basic       // 方案 A：基础模式（推荐新手）
    case asrVision   // 方案 B：语音识别 + 视觉模型
    case realtime    // 方案 C：实时对话模式
    case advanced    // 方案 D：高级自定义模式

    var id: String { rawValue }

    var code: String {
        switch self {
        case .basic: return "方案 A"
        case .asrVision: return "方案 B"
        case .realtime: return "方案 C"
        case .advanced: return "方案 D"
        }
    }

    var title: String {
        switch self {
        case .basic: return "基础模式"
        case .asrVision: return "语音识别 + 视觉模型"
        case .realtime: return "实时对话模式"
        case .advanced: return "高级自定义模式"
        }
    }

    var badge: String {
        switch self {
        case .basic: return "推荐新手"
        case .asrVision: return "高准确度"
        case .realtime: return "全双工实时"
        case .advanced: return "完整能力"
        }
    }

    var icon: String {
        switch self {
        case .basic: return "sparkle"
        case .asrVision: return "waveform.and.magnifyingglass"
        case .realtime: return "waveform.circle"
        case .advanced: return "slider.horizontal.3"
        }
    }

    var difficulty: String {
        switch self {
        case .basic: return "简单 · 只需 1 个服务商"
        case .asrVision: return "中等 · 支持不同服务商组合"
        case .realtime: return "进阶 · 需支持 WebRTC 实时协议"
        case .advanced: return "专业 · 开放全部多模型与参数"
        }
    }

    var scenario: String {
        switch self {
        case .basic: return "适合首次使用、日常文字指令和轻量中文语音控制。"
        case .asrVision: return "适合高频中文语音操控，追求更快更准的流式识别与边说边做。"
        case .realtime: return "适合全双工实时语音交流、看屏即时问答与随时打断。"
        case .advanced: return "适合熟悉协议与多模型编排的用户，配置规划模型、备用模型和思考参数。"
        }
    }

    var requiredModels: String {
        switch self {
        case .basic: return "macOS 系统语音识别（免费）+ 1 个视觉理解模型"
        case .asrVision: return "独立语音识别服务（HTTP / WebSocket）+ 独立视觉理解模型"
        case .realtime: return "WebRTC 实时音视频模型 + 可选独立高清视觉定位模型"
        case .advanced: return "视觉/实时主模型 + 独立规划模型 + 备用模型 + 推理参数"
        }
    }

    var capabilitiesDiff: String {
        switch self {
        case .basic: return "支持文字指令、系统听写、屏幕理解与桌面操控；不含 WebRTC 实时对话。"
        case .asrVision: return "语音识别更准且支持自定义服务商；不含 WebRTC 实时看屏对话。"
        case .realtime: return "解锁全双工实时对话与看屏 Live，也可搭配独立定位模型提升点击精度。"
        case .advanced: return "解锁双脑复杂任务规划、思考等级、动作输出格式与自定义直连地址。"
        }
    }

    static func detect(from prefs: Preferences) -> ModelSchemePreset {
        let hasAdvancedTuning = prefs.providers.count > 2 ||
            !prefs.fallbackModel.trimmed.isEmpty ||
            !prefs.directorModel.trimmed.isEmpty ||
            prefs.directorProviderID != nil ||
            prefs.apiProtocol == .realtime
        if prefs.usesWebRTCVoiceSession {
            return .realtime
        }
        if hasAdvancedTuning {
            return .advanced
        }
        if prefs.speechRoute == .system {
            return .basic
        }
        return .asrVision
    }

    @MainActor
    func apply(to viewModel: ModelConfigViewModel) {
        switch self {
        case .basic:
            viewModel.selectSpeech(.system)
            if viewModel.form.apiProtocol.isRealtimeProtocol {
                viewModel.setVisualProtocol(.chat)
            }
            if viewModel.form.profileName.trimmed.isEmpty {
                viewModel.form.profileName = "基础视觉方案"
            }
        case .asrVision:
            if viewModel.form.speechRoute == .system || viewModel.form.speechRoute == .webRTC {
                viewModel.selectSpeech(.webSocket)
            }
            if viewModel.form.apiProtocol.isRealtimeProtocol {
                viewModel.setVisualProtocol(.chat)
            }
            if viewModel.form.profileName.trimmed.isEmpty {
                viewModel.form.profileName = "语音识别 + 视觉方案"
            }
        case .realtime:
            viewModel.chooseMode(realtime: true)
            if viewModel.form.profileName.trimmed.isEmpty {
                viewModel.form.profileName = "WebRTC 实时对话方案"
            }
        case .advanced:
            if viewModel.form.profileName.trimmed.isEmpty {
                viewModel.form.profileName = "高级自定义方案"
            }
        }
    }
}

// MARK: - Optional Non-Destructive Endpoint Quick-Fill Templates

struct ProviderQuickTemplate: Identifiable, Sendable {
    let id: String
    let name: String
    let baseURL: String
    let suggestedProtocol: APIProtocol
    let note: String
    let supportsWebRTC: Bool

    static let common: [ProviderQuickTemplate] = [
        ProviderQuickTemplate(
            id: "openai",
            name: "OpenAI",
            baseURL: "https://api.openai.com/v1",
            suggestedProtocol: .responses,
            note: "支持 Chat、Responses、Whisper HTTP 及 Realtime WebRTC",
            supportsWebRTC: true
        ),
        ProviderQuickTemplate(
            id: "bailian",
            name: "阿里云百炼",
            baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
            suggestedProtocol: .chat,
            note: "支持千问 VL 视觉模型、ASR 及 Qwen-Omni WebRTC",
            supportsWebRTC: true
        ),
        ProviderQuickTemplate(
            id: "ark",
            name: "火山方舟",
            baseURL: "https://ark.cn-beijing.volces.com/api/v3",
            suggestedProtocol: .chat,
            note: "视觉模型接口，请确认所选模型支持图片输入",
            supportsWebRTC: false
        ),
        ProviderQuickTemplate(
            id: "ark-plan",
            name: "火山方舟套餐",
            baseURL: ArkSpeech.planURL,
            suggestedProtocol: .chat,
            note: "支持套餐视觉模型与豆包双向流式 WebSocket 语音",
            supportsWebRTC: false
        ),
        ProviderQuickTemplate(
            id: "openrouter",
            name: "OpenRouter",
            baseURL: "https://openrouter.ai/api/v1",
            suggestedProtocol: .chat,
            note: "聚合多厂商视觉模型（Chat 协议）",
            supportsWebRTC: false
        ),
        ProviderQuickTemplate(
            id: "ollama",
            name: "本地 Ollama",
            baseURL: "http://127.0.0.1:11434/v1",
            suggestedProtocol: .chat,
            note: "本机运行，无需 API 密钥（需加载多模态视觉模型）",
            supportsWebRTC: false
        )
    ]
}

// MARK: - Model Compatibility Checker

struct ModelCompatibilityIssue: Identifiable, Equatable, Sendable {
    enum Severity: Equatable, Sendable {
        case error
        case warning
        case info
    }

    enum QuickFix: Equatable, Sendable {
        case switchToChat
        case switchToWebRTC
        case switchSpeechToHTTP
        case switchSpeechToSystem
        case useIndependentVision
    }

    let id: String
    let severity: Severity
    let title: String
    let detail: String
    let fixLabel: String?
    let fix: QuickFix?

    init(id: String, severity: Severity, title: String, detail: String, fixLabel: String? = nil, fix: QuickFix? = nil) {
        self.id = id
        self.severity = severity
        self.title = title
        self.detail = detail
        self.fixLabel = fixLabel
        self.fix = fix
    }
}

enum ModelCompatibilityChecker {
    static func inspect(form: Preferences, linked: Bool, apiKeyInput: String = "", speechKeyInput: String = "", groundingKeyInput: String = "") -> [ModelCompatibilityIssue] {
        var issues = [ModelCompatibilityIssue]()
        let endpoint = form.activeEndpoint.trimmed
        let model = form.model.trimmed

        if !endpoint.isEmpty {
            do {
                _ = try Endpoint.normalize(endpoint)
            } catch {
                issues.append(ModelCompatibilityIssue(
                    id: "invalid-vision-url",
                    severity: .error,
                    title: "视觉服务地址格式无效",
                    detail: error.localizedDescription.redacted
                ))
            }
        }

        if !model.isEmpty {
            let cap = DiscoveredModel.classify(model)
            if form.apiProtocol == .webrtc {
                if !DiscoveredModel.isRealtimeVision(model) && cap != .general {
                    issues.append(ModelCompatibilityIssue(
                        id: "non-realtime-on-webrtc",
                        severity: .warning,
                        title: "该模型可能不支持 WebRTC 实时音视频",
                        detail: "「\(model)」不是常见的实时音视频模型（如 omni-realtime / gpt-realtime）。如果服务商不支持 SDP 协商，请切换为独立视觉模型或基础模式。",
                        fixLabel: "改用独立视觉模型",
                        fix: .useIndependentVision
                    ))
                }
            } else {
                if cap == .textOnly {
                    issues.append(ModelCompatibilityIssue(
                        id: "text-only-vision",
                        severity: .warning,
                        title: "请确认所选模型支持图片输入",
                        detail: "从模型名称判断，「\(model)」可能只支持文本或语音。可保存后使用模拟窗口验证。"
                    ))
                } else if cap == .realtime && !form.apiProtocol.isRealtimeProtocol {
                    issues.append(ModelCompatibilityIssue(
                        id: "realtime-on-http",
                        severity: .warning,
                        title: "实时模型建议搭配实时协议使用",
                        detail: "「\(model)」是实时音视频模型，使用普通 \(form.apiProtocol.shortTitle) 接口可能报错或无法发挥实时对话能力。",
                        fixLabel: "切为实时对话模式",
                        fix: .switchToWebRTC
                    ))
                }
            }
        }

        if !endpoint.isEmpty && !Endpoint.isLocal(endpoint) && !Vault.hasSavedKey(endpoint) && apiKeyInput.trimmed.isEmpty {
            issues.append(ModelCompatibilityIssue(
                id: "missing-vision-key",
                severity: .info,
                title: "尚未填写主模型 API 密钥",
                detail: "远程 HTTPS 接口需要提供有效的 API 密钥后才能保存并通过连接检测。"
            ))
        }

        // Speech channel checks
        if form.usesWebRTCVoiceSession && !linked {
            let speechEp = form.effectiveWebRTCEndpoint.trimmed
            let speechModel = form.effectiveWebRTCModel.trimmed
            if !speechEp.isEmpty && !speechModel.isEmpty {
                do {
                    _ = try Endpoint.webrtcURL(baseURL: speechEp, model: speechModel, override: form.effectiveWebRTCOverride)
                } catch {
                    issues.append(ModelCompatibilityIssue(
                        id: "invalid-webrtc-speech",
                        severity: .error,
                        title: "WebRTC 实时语音配置不兼容",
                        detail: error.localizedDescription.redacted,
                        fixLabel: "改用 HTTP 语音",
                        fix: .switchSpeechToHTTP
                    ))
                }
            }
        } else if !form.usesWebRTCVoiceSession && form.speechRoute != .system {
            let speechEp = form.effectiveCustomSpeechEndpoint.trimmed
            let speechModel = form.effectiveCustomSpeechModel.trimmed
            if !speechEp.isEmpty {
                if (try? Endpoint.normalize(speechEp)) == nil {
                    issues.append(ModelCompatibilityIssue(
                        id: "invalid-speech-url",
                        severity: .error,
                        title: "语音服务地址格式无效",
                        detail: "请使用有效的 HTTPS 地址，或本机/局域网 HTTP 地址。"
                    ))
                } else if !Endpoint.isLocal(speechEp) {
                    let hasKey = Vault.speechConfigured(speechEp) ||
                        !speechKeyInput.trimmed.isEmpty ||
                        (!apiKeyInput.trimmed.isEmpty && (try? Endpoint.normalize(speechEp)) == (try? Endpoint.normalize(endpoint)))
                    if !hasKey {
                        issues.append(ModelCompatibilityIssue(
                            id: "missing-speech-key",
                            severity: .info,
                            title: "尚未填写语音服务 API 密钥",
                            detail: "若语音与视觉使用相同地址，可留空自动复用；不同服务商需单独填写语音密钥。"
                        ))
                    }
                }
            }
            if form.speechRoute == .http && !speechModel.isEmpty {
                let cap = DiscoveredModel.classify(speechModel)
                if !DiscoveredModel.isSpeechASR(speechModel) && (cap == .vision || cap == .realtime) {
                    issues.append(ModelCompatibilityIssue(
                        id: "vision-in-http-asr",
                        severity: .warning,
                        title: "语音槽位填入了视觉/实时模型",
                        detail: "HTTP 语音转写（/audio/transcriptions）通常需要 whisper、gpt-4o-transcribe 等转写模型；若无需外部语音服务，可直接使用免费的系统语音识别。",
                        fixLabel: "改用系统语音识别",
                        fix: .switchSpeechToSystem
                    ))
                }
            }
        }

        // Grounding provider check
        if form.apiProtocol.isRealtimeProtocol, let gp = form.activeGroundingProvider {
            if !gp.baseURL.trimmed.isEmpty && !Endpoint.isLocal(gp.baseURL) &&
                !Vault.hasSavedKey(gp.baseURL) && groundingKeyInput.trimmed.isEmpty &&
                !((try? Endpoint.normalize(gp.baseURL)) == (try? Endpoint.normalize(endpoint)) && !apiKeyInput.trimmed.isEmpty) {
                issues.append(ModelCompatibilityIssue(
                    id: "missing-grounding-key",
                    severity: .info,
                    title: "独立定位接口尚未填写密钥",
                    detail: "请为「\(gp.name)」补充 API 密钥，以便执行高清视觉定位。"
                ))
            }
        }

        return issues
    }
}

// MARK: - Feature Dependency & Capability Matrix (Section 4)

enum AirCueCapability: String, CaseIterable, Identifiable, Sendable {
    case textCommand
    case voiceInput
    case screenUnderstanding
    case desktopControl
    case realtimeConversation

    var id: String { rawValue }

    var title: String {
        switch self {
        case .textCommand: return "文字指令"
        case .voiceInput: return "语音输入"
        case .screenUnderstanding: return "屏幕理解"
        case .desktopControl: return "桌面操作"
        case .realtimeConversation: return "实时对话"
        }
    }

    var icon: String {
        switch self {
        case .textCommand: return "text.bubble"
        case .voiceInput: return "mic"
        case .screenUnderstanding: return "eye"
        case .desktopControl: return "cursorarrow.click"
        case .realtimeConversation: return "waveform.circle"
        }
    }

    var description: String {
        switch self {
        case .textCommand: return "通过文字指令或悬浮指令条控制电脑"
        case .voiceInput: return "说话下达指令，支持持续聆听与快捷键对讲"
        case .screenUnderstanding: return "读取当前窗口与界面元素，理解屏幕内容"
        case .desktopControl: return "自动移动光标、精准点击与模拟键盘输入"
        case .realtimeConversation: return "WebRTC 全双工实时语音交流与看屏 Live"
        }
    }
}

struct CapabilityStatus: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case available
        case optionalNotEnabled
        case blocked
    }

    let capability: AirCueCapability
    let state: State
    let badgeText: String
    let reason: String
    let actionTitle: String?
    let targetSection: DashboardSection
    let targetOnboardingStep: OnboardingStep?

    var id: String { capability.id }
    var isAvailable: Bool { state == .available }
}

struct CapabilityMatrix: Equatable, Sendable {
    let items: [CapabilityStatus]
    let canUseTextControl: Bool
    let canUseVoiceInput: Bool
    let canUnderstandScreen: Bool
    let canControlDesktop: Bool
    let canUseRealtime: Bool

    let textBlockedReason: String?
    let voiceBlockedReason: String?
    let textFixSection: DashboardSection
    let voiceFixSection: DashboardSection

    func status(for capability: AirCueCapability) -> CapabilityStatus {
        items.first(where: { $0.capability == capability }) ?? items[0]
    }

    @MainActor
    static func evaluate(from state: Session) -> CapabilityMatrix {
        let p = state.prefs
        let hasVision = state.configured
        let hasScreen = state.screen
        let hasAccess = state.access
        let hasMic = state.mic
        let hasSpeechPerm = state.speech
        let needsSystemSpeechPerm = !p.usesWebRTCVoiceSession && p.speechRoute == .system

        // 1. 文字指令（不依赖语音权限！缺少语音权限但视觉+屏幕+辅助功能齐全时完全可用）
        let textStatus: CapabilityStatus
        let textBlockedReason: String?
        let textFixSection: DashboardSection
        if hasVision && hasScreen && hasAccess {
            textStatus = CapabilityStatus(
                capability: .textCommand,
                state: .available,
                badgeText: "可用",
                reason: !hasMic || (needsSystemSpeechPerm && !hasSpeechPerm)
                    ? "已就绪（当前语音权限未开启，仍可正常使用文字控制）"
                    : "已就绪，可通过控制台或悬浮指令条执行",
                actionTitle: nil,
                targetSection: .overview,
                targetOnboardingStep: nil
            )
            textBlockedReason = nil
            textFixSection = .overview
        } else if !hasVision {
            let reason = "视觉模型尚未配置完成，暂无法通过 AI 操控电脑。"
            textStatus = CapabilityStatus(
                capability: .textCommand,
                state: .blocked,
                badgeText: "需配置模型",
                reason: reason,
                actionTitle: "前往配置模型",
                targetSection: .plans,
                targetOnboardingStep: .models
            )
            textBlockedReason = reason
            textFixSection = .plans
        } else if !hasScreen {
            let reason = "缺少屏幕录制权限，无法查看屏幕画面。"
            textStatus = CapabilityStatus(
                capability: .textCommand,
                state: .blocked,
                badgeText: "需屏幕权限",
                reason: reason,
                actionTitle: "前往权限设置",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
            textBlockedReason = reason
            textFixSection = .permissions
        } else {
            let reason = "缺少辅助功能权限，无法执行自动点击与键盘控制。"
            textStatus = CapabilityStatus(
                capability: .textCommand,
                state: .blocked,
                badgeText: "需辅助功能",
                reason: reason,
                actionTitle: "前往权限设置",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
            textBlockedReason = reason
            textFixSection = .permissions
        }

        // 2. 语音输入（未完成语音权限时禁用语音通信，保留文字输入）
        let voiceStatus: CapabilityStatus
        let voiceBlockedReason: String?
        let voiceFixSection: DashboardSection
        if !hasMic {
            let reason = "缺少麦克风权限，已禁用语音通信（文字输入仍可使用）。"
            voiceStatus = CapabilityStatus(
                capability: .voiceInput,
                state: .blocked,
                badgeText: "需麦克风权限",
                reason: reason,
                actionTitle: "开启麦克风权限",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
            voiceBlockedReason = reason
            voiceFixSection = .permissions
        } else if needsSystemSpeechPerm && !hasSpeechPerm {
            let reason = "当前使用系统语音识别，需开启系统语音识别权限（或切换为外部 ASR）。"
            voiceStatus = CapabilityStatus(
                capability: .voiceInput,
                state: .blocked,
                badgeText: "需语音权限",
                reason: reason,
                actionTitle: "前往权限设置",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
            voiceBlockedReason = reason
            voiceFixSection = .permissions
        } else if !state.voiceReady {
            let needsPermForRTC = p.usesWebRTCVoiceSession && (!hasScreen || !hasAccess)
            let reason = needsPermForRTC
                ? "WebRTC 实时语音同时需要屏幕录制与辅助功能权限。"
                : "语音模型服务尚未配置完整（缺少模型地址、模型 ID 或 API 密钥）。"
            voiceStatus = CapabilityStatus(
                capability: .voiceInput,
                state: .blocked,
                badgeText: needsPermForRTC ? "需系统权限" : "需配置语音",
                reason: reason,
                actionTitle: needsPermForRTC ? "前往权限设置" : "前往配置模型",
                targetSection: needsPermForRTC ? .permissions : .plans,
                targetOnboardingStep: needsPermForRTC ? .permissions : .models
            )
            voiceBlockedReason = reason
            voiceFixSection = needsPermForRTC ? .permissions : .plans
        } else if !hasVision && !p.usesWebRTCVoiceSession {
            let reason = "语音识别已就绪，但需先配置视觉模型后才能响应桌面操作。"
            voiceStatus = CapabilityStatus(
                capability: .voiceInput,
                state: .blocked,
                badgeText: "需视觉模型",
                reason: reason,
                actionTitle: "前往配置模型",
                targetSection: .plans,
                targetOnboardingStep: .models
            )
            voiceBlockedReason = reason
            voiceFixSection = .plans
        } else {
            voiceStatus = CapabilityStatus(
                capability: .voiceInput,
                state: .available,
                badgeText: "可用",
                reason: p.usesWebRTCVoiceSession
                    ? "WebRTC 实时语音通道已就绪"
                    : "已就绪（\(p.speechRoute.title)）",
                actionTitle: nil,
                targetSection: .overview,
                targetOnboardingStep: nil
            )
            voiceBlockedReason = nil
            voiceFixSection = .overview
        }

        // 3. 屏幕理解（需要屏幕录制权限 + 视觉模型）
        let screenStatus: CapabilityStatus
        if hasScreen && hasVision {
            screenStatus = CapabilityStatus(
                capability: .screenUnderstanding,
                state: .available,
                badgeText: "可用",
                reason: "已授权屏幕录制并配置视觉模型（\(p.visionTitle.isEmpty ? p.model : p.visionTitle)）",
                actionTitle: nil,
                targetSection: .overview,
                targetOnboardingStep: nil
            )
        } else if !hasScreen {
            screenStatus = CapabilityStatus(
                capability: .screenUnderstanding,
                state: .blocked,
                badgeText: "需屏幕权限",
                reason: "未获得屏幕录制权限，已禁止所有依赖屏幕画面的操作。",
                actionTitle: "开启屏幕录制",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
        } else {
            screenStatus = CapabilityStatus(
                capability: .screenUnderstanding,
                state: .blocked,
                badgeText: "需视觉模型",
                reason: "视觉模型未配置完成，无法理解屏幕内容。",
                actionTitle: "前往配置模型",
                targetSection: .plans,
                targetOnboardingStep: .models
            )
        }

        // 4. 桌面操作（需要视觉模型 + 屏幕录制 + 辅助功能）
        let desktopStatus: CapabilityStatus
        if hasVision && hasScreen && hasAccess {
            desktopStatus = CapabilityStatus(
                capability: .desktopControl,
                state: .available,
                badgeText: p.guideMode ? "引导模式" : "可用",
                reason: p.guideMode
                    ? "当前为引导模式（只标不点），可随时切换回自动操控。"
                    : "自动点击、输入与快捷键操控均已就绪。",
                actionTitle: nil,
                targetSection: .overview,
                targetOnboardingStep: nil
            )
        } else if !hasAccess {
            desktopStatus = CapabilityStatus(
                capability: .desktopControl,
                state: .blocked,
                badgeText: "需辅助功能",
                reason: "未获得辅助功能权限，已禁止自动点击和键盘控制。",
                actionTitle: "开启辅助功能",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
        } else if !hasScreen {
            desktopStatus = CapabilityStatus(
                capability: .desktopControl,
                state: .blocked,
                badgeText: "需屏幕权限",
                reason: "未获得屏幕录制权限，无法定位界面元素。",
                actionTitle: "开启屏幕录制",
                targetSection: .permissions,
                targetOnboardingStep: .permissions
            )
        } else {
            desktopStatus = CapabilityStatus(
                capability: .desktopControl,
                state: .blocked,
                badgeText: "需视觉模型",
                reason: "视觉模型未配置完成，已禁止 AI 操控电脑。",
                actionTitle: "前往配置模型",
                targetSection: .plans,
                targetOnboardingStep: .models
            )
        }

        // 5. 实时对话（未配置实时模型时，明确标注可选且不影响基础视觉模式）
        let realtimeStatus: CapabilityStatus
        if !p.usesWebRTCVoiceSession {
            realtimeStatus = CapabilityStatus(
                capability: .realtimeConversation,
                state: .optionalNotEnabled,
                badgeText: "未启用",
                reason: "尚未配置 WebRTC 实时模型（不影响基础视觉模式与文字/ASR 控制）。",
                actionTitle: "切换实时方案",
                targetSection: .plans,
                targetOnboardingStep: .models
            )
        } else if state.voiceReady && hasVision && hasMic && hasScreen && hasAccess {
            realtimeStatus = CapabilityStatus(
                capability: .realtimeConversation,
                state: .available,
                badgeText: p.allowsWebRTCScreen ? "音视频就绪" : "语音就绪",
                reason: p.allowsWebRTCScreen
                    ? "WebRTC 全双工实时音视频对话已就绪。"
                    : "WebRTC 实时语音已就绪（实时画面共享已关闭，操作时仍由视觉模型看屏）。",
                actionTitle: nil,
                targetSection: .overview,
                targetOnboardingStep: nil
            )
        } else {
            let missingPerm = !hasMic || !hasScreen || !hasAccess
            realtimeStatus = CapabilityStatus(
                capability: .realtimeConversation,
                state: .blocked,
                badgeText: missingPerm ? "缺少权限" : "待补全配置",
                reason: missingPerm
                    ? "实时对话需要麦克风、屏幕录制与辅助功能权限。"
                    : "请补全 WebRTC 实时模型地址、模型 ID 与 API 密钥。",
                actionTitle: missingPerm ? "前往权限设置" : "前往配置模型",
                targetSection: missingPerm ? .permissions : .plans,
                targetOnboardingStep: missingPerm ? .permissions : .models
            )
        }

        return CapabilityMatrix(
            items: [textStatus, voiceStatus, screenStatus, desktopStatus, realtimeStatus],
            canUseTextControl: textStatus.isAvailable,
            canUseVoiceInput: voiceStatus.isAvailable,
            canUnderstandScreen: screenStatus.isAvailable,
            canControlDesktop: desktopStatus.isAvailable,
            canUseRealtime: realtimeStatus.isAvailable,
            textBlockedReason: textBlockedReason,
            voiceBlockedReason: voiceBlockedReason,
            textFixSection: textFixSection,
            voiceFixSection: voiceFixSection
        )
    }
}

// MARK: - Connection Verification Status & Persistence

enum ConnectionDiagnosticStatus: Equatable {
    case unconfigured, configuredUnverified, testing, connected, failed

    var title: String {
        switch self {
        case .unconfigured: return "未配置"
        case .configuredUnverified: return "已配置，尚未验证"
        case .testing: return "正在检测"
        case .connected: return "主模型检测通过"
        case .failed: return "主模型检测未通过"
        }
    }

    var icon: String {
        switch self {
        case .unconfigured: return "circle.dashed"
        case .configuredUnverified: return "clock.badge.questionmark"
        case .testing: return "arrow.triangle.2.circlepath"
        case .connected: return "checkmark.seal.fill"
        case .failed: return "exclamationmark.triangle"
        }
    }

    var tint: Color {
        switch self {
        case .unconfigured: return .quiet
        case .configuredUnverified: return .orange
        case .testing: return .accentBlue
        case .connected: return .readyGreen
        case .failed: return .red
        }
    }
}

/// Only the main model is exercised by Session.test. Keep results in memory,
/// without copying provider errors, request contents or credentials into setup state.
struct ConnectionVerificationRecord {
    let status: ConnectionDiagnosticStatus
    let latencyMs: Int
    let explanation: String

    init(result: Result<Void, Error>, webRTC: Bool, latencyMs: Int) {
        self.latencyMs = latencyMs
        switch result {
        case .success:
            status = .connected
            explanation = webRTC
                ? "WebRTC 会话已建立，模拟画面已编码。语音和实际桌面操作仍需单独确认。"
                : "主模型成功定位了模拟窗口的发送按钮。语音和实际桌面操作仍需单独确认。"
        case .failure(let error):
            status = .failed
            let message = error.localizedDescription
            if message.contains("401") || message.contains("403") {
                explanation = "请检查服务地址、API 密钥和模型访问权限。"
            } else if message.contains("429") {
                explanation = "请检查服务商的额度和请求频率限制，稍后再试。"
            } else if message.contains("未准确定位") {
                explanation = "模型已响应，但未能定位模拟按钮。请确认所选模型支持图片和坐标定位。"
            } else if error is URLError {
                explanation = "无法连接服务。请检查网络和服务地址。"
            } else if webRTC {
                explanation = "请确认服务和模型支持 WebRTC 会话及 H.264 视频，或改用独立视觉模型。"
            } else {
                explanation = "请核对模型 ID、接口协议、密钥与图片输入能力后再试。"
            }
        }
    }
}

struct SetupPersistedState: Codable, Equatable, Sendable {
    var onboardingCompleted: Bool = false
    var onboardingSkipped: Bool = false
    var lastOnboardingStep: OnboardingStep = .permissions
}

struct PendingActionItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let detail: String
    let icon: String
    let actionTitle: String
    let targetSection: DashboardSection
    let targetOnboardingStep: OnboardingStep?
    let priority: Int
}

// MARK: - Setup Coordinator

@MainActor
final class SetupCoordinator: ObservableObject {
    @Published var selectedSection: DashboardSection = .overview
    @Published var onboardingStep: OnboardingStep = .permissions
    @Published var persisted = SetupPersistedState()
    @Published private(set) var lastVerification: ConnectionVerificationRecord?
    @Published var costNoticeAcknowledged = false
    @Published var selectedSchemeDraft: ModelSchemePreset = .basic

    private let stateURL: URL?
    private var configurationObserver: AnyCancellable?
    private var revision = 0

    init(state: Session) {
        self.stateURL = state.configurationDirectory?.appendingPathComponent("setup-state.json")
        self.selectedSchemeDraft = ModelSchemePreset.detect(from: state.prefs)
        loadPersisted(from: state)
        // Session reevaluates configured on save and key removal, including
        // a key replacement where the endpoint and ready flag are unchanged.
        configurationObserver = state.$configured.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            self.revision += 1
            self.lastVerification = nil
            self.costNoticeAcknowledged = false
        }
    }

    private func loadPersisted(from state: Session) {
        if let url = stateURL,
           FileManager.default.fileExists(atPath: url.path),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(SetupPersistedState.self, from: data) {
            persisted = decoded
            onboardingStep = decoded.lastOnboardingStep
            return
        }
        // Do not interrupt users upgrading with an existing profile.
        if state.prefs.hasModelSettings {
            persisted.onboardingCompleted = true
            persisted.lastOnboardingStep = .complete
            onboardingStep = .complete
            savePersisted()
        } else {
            onboardingStep = recommendedNextStep(for: state)
        }
    }

    private func savePersisted() {
        guard let url = stateURL else { return }
        if let data = try? JSONEncoder().encode(persisted) {
            try? data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    var shouldAutoOpenDashboardOnLaunch: Bool {
        !persisted.onboardingCompleted && !persisted.onboardingSkipped
    }

    func setOnboardingStep(_ step: OnboardingStep) {
        onboardingStep = step
        persisted.lastOnboardingStep = step
        savePersisted()
    }

    func skipOnboarding() {
        persisted.onboardingSkipped = true
        savePersisted()
        selectedSection = .overview
    }

    func completeOnboarding() {
        persisted.onboardingCompleted = true
        persisted.onboardingSkipped = false
        persisted.lastOnboardingStep = .complete
        onboardingStep = .complete
        savePersisted()
        selectedSection = .overview
    }

    func restartOnboarding(for state: Session) {
        persisted.onboardingSkipped = false
        selectedSection = .quickstart
        setOnboardingStep(recommendedNextStep(for: state))
    }

    func currentDiagnosticStatus(for state: Session) -> ConnectionDiagnosticStatus {
        guard state.prefs.hasModelSettings && state.configured else { return .unconfigured }
        if state.testing { return .testing }
        return lastVerification?.status ?? .configuredUnverified
    }

    func stepState(_ step: OnboardingStep, for state: Session) -> StepProgressState {
        let caps = CapabilityMatrix.evaluate(from: state)
        let diag = currentDiagnosticStatus(for: state)
        switch step {
        case .permissions:
            let needsSysSpeech = !state.prefs.usesWebRTCVoiceSession && state.prefs.speechRoute == .system
            let allRequired = state.access && state.screen && state.mic && (!needsSysSpeech || state.speech)
            if allRequired { return .completed }
            if state.access && state.screen { return .partial }
            return .pending
        case .models:
            let voiceConfigured = state.prefs.speechRoute == .system ||
                (!state.prefs.speechTitle.trimmed.isEmpty &&
                 (Endpoint.isLocal(state.prefs.speechService) || Vault.speechConfigured(state.prefs.speechService)))
            if state.prefs.hasModelSettings && state.configured && voiceConfigured {
                return .completed
            }
            if state.prefs.hasModelSettings {
                return .partial
            }
            return .pending
        case .verification:
            switch diag {
            case .connected: return .completed
            case .testing: return .partial
            case .configuredUnverified: return .partial
            case .unconfigured: return .pending
            case .failed: return .warning
            }
        case .complete:
            if caps.canControlDesktop && diag == .connected { return .completed }
            if caps.canControlDesktop { return .partial }
            return .pending
        }
    }

    func completedStepCount(for state: Session) -> Int {
        OnboardingStep.allCases.filter { stepState($0, for: state) == .completed }.count
    }

    func recommendedNextStep(for state: Session) -> OnboardingStep {
        if !state.access || !state.screen { return .permissions }
        if !state.configured { return .models }
        let diag = currentDiagnosticStatus(for: state)
        if diag != .connected { return .verification }
        return .complete
    }

    func pendingActions(for state: Session) -> [PendingActionItem] {
        var list = [PendingActionItem]()
        if !state.access {
            list.append(PendingActionItem(
                id: "perm-access",
                title: "开启「辅助功能」权限",
                detail: "缺少此权限时将禁止自动点击和键盘控制。",
                icon: "hand.tap",
                actionTitle: "去开启",
                targetSection: .permissions,
                targetOnboardingStep: .permissions,
                priority: 1
            ))
        }
        if !state.screen {
            list.append(PendingActionItem(
                id: "perm-screen",
                title: "开启「屏幕录制」权限",
                detail: "缺少此权限时将禁止依赖屏幕画面的理解和操作。",
                icon: "macwindow",
                actionTitle: "去开启",
                targetSection: .permissions,
                targetOnboardingStep: .permissions,
                priority: 2
            ))
        }
        if !state.configured {
            list.append(PendingActionItem(
                id: "model-vision",
                title: state.prefs.hasModelSettings ? "补全视觉模型或 API 密钥" : "配置视觉理解模型",
                detail: "视觉模型未完成配置前，AI 无法操控电脑。",
                icon: "cpu",
                actionTitle: "去配置",
                targetSection: .plans,
                targetOnboardingStep: .models,
                priority: 3
            ))
        }
        if !state.mic {
            list.append(PendingActionItem(
                id: "perm-mic",
                title: "开启「麦克风」权限（语音通信需要）",
                detail: "未开启时将禁用语音输入，但仍可使用文字指令操控电脑。",
                icon: "mic",
                actionTitle: "去开启",
                targetSection: .permissions,
                targetOnboardingStep: .permissions,
                priority: 4
            ))
        } else if !state.prefs.usesWebRTCVoiceSession && state.prefs.speechRoute == .system && !state.speech {
            list.append(PendingActionItem(
                id: "perm-speech",
                title: "开启「系统语音识别」权限",
                detail: "基础模式使用 macOS 系统听写，开启后即可语音输入。",
                icon: "waveform",
                actionTitle: "去开启",
                targetSection: .permissions,
                targetOnboardingStep: .permissions,
                priority: 5
            ))
        }
        let diag = currentDiagnosticStatus(for: state)
        if state.configured && diag != .connected {
            list.append(PendingActionItem(
                id: "verify-conn",
                title: diag == .failed ? "修复模型连接问题（\(diag.title)）" : "运行一次连接检测",
                detail: diag == .failed
                    ? "上次检测未通过，请查看诊断建议并重新验证。"
                    : "配置已保存，但尚未验证实际调用是否可用。",
                icon: "checkmark.shield",
                actionTitle: "立即检测",
                targetSection: .quickstart,
                targetOnboardingStep: .verification,
                priority: 6
            ))
        }
        return list.sorted { $0.priority < $1.priority }
    }

    func runDiagnostic(for state: Session) {
        guard costNoticeAcknowledged, !state.testing, !state.busy, !state.listening,
              state.prefs.hasModelSettings, state.configured else { return }
        lastVerification = nil
        let start = Date()
        let webRTC = state.prefs.apiProtocol == .webrtc
        let testedRevision = revision
        state.test(state.prefs, key: "") { [weak self] result in
            guard let self, self.revision == testedRevision else { return }
            self.lastVerification = ConnectionVerificationRecord(
                result: result, webRTC: webRTC, latencyMs: Int(-start.timeIntervalSinceNow * 1000)
            )
        }
    }

    func navigate(to section: DashboardSection, onboardingStep step: OnboardingStep? = nil) {
        selectedSection = section
        if let step {
            setOnboardingStep(step)
        }
    }
}
