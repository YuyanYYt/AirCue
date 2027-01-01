import AppKit
import Foundation

// MARK: - Execution Cue & OBS-Safe Privacy Model

struct ExecutionCue: Equatable, Sendable {
    enum Kind: Int, Comparable, Sendable {
        case earlyLaunch = 1
        case runtimeProgress = 2
        case pageScan = 3
        case modelSay = 4
        case advisorUnblock = 5
        case mouseTakeover = 6

        static func < (lhs: Kind, rhs: Kind) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    static let maxModelSayLength = 12
    static let maxGeneralLength = 24
    static let maxStructuredTemplateLength = 40
    static let maxAppNameLength = 10
    static let defaultClickHoldOffMs = 250

    let kind: Kind
    let text: String
    let delayMs: Int
    let autoDismissMs: Int?
    let isStructuredTemplate: Bool

    init(
        kind: Kind,
        text: String,
        delayMs: Int = 0,
        autoDismissMs: Int? = nil,
        isStructuredTemplate: Bool = false
    ) {
        self.kind = kind
        self.text = text
        self.delayMs = max(0, delayMs)
        self.autoDismissMs = autoDismissMs.map { max(0, $0) }
        self.isStructuredTemplate = isStructuredTemplate || kind == .pageScan
    }

    private static let maxAllowedDigitsInCue = 3
    private static let maxAllowedDigitsInTemplateCue = 6
    private static let sensitiveChineseNumerals: Set<Character> = Set("零一二三四五六七八九〇壹贰叁肆伍陆柒捌玖两十幺")
    private static let credentialContextMarkers: [String] = ["码", "密", "号", "pin", "otp", "code"]
    private static let secretPrefixesLowercased: [String] = [
        "sk-", "sk_", "rk_", "pk_", "ark-", "akia", "aiza", "hf_", "pplx-",
        "ghp_", "gho_", "github_pat_", "xox", "eyj"
    ]

    private static let unsafeURLOrSecretMarkersLowercased: [String] = [
        "://", "www.", "bearer ",
        "?token=", "&token=", "?code=", "&code=", "?key=", "&key=",
        "?auth=", "&auth=", "?secret=", "&secret=",
        "access_token=", "id_token=", "refresh_token=", "client_secret=",
        "api_key=", "apikey=", "password=", "passwd=", "passcode=", "secret=",
        "/users/", "~/.", "/.ssh"
    ]
    private static let neutralTypingCues: Set<String> = ["正在输入…", "正在输入..."]
    private static let rawTypedTextPrefixes: [String] = [
        "正在输入", "正在键入", "输入", "键入"
    ]
    private static let rawTypedDelimiters: Set<Character> = Set("「『\"“'‘【[(（:：")
    private static let schemelessURLPattern = #"[A-Za-z0-9-]+\.[A-Za-z]{2,}(?::\d+)?[/?#]"#

    /// Whether this cue instance is safe to render on an OBS-visible pill without leaking
    /// raw typed text, sensitive URLs, credentials, or secret-bearing subtitles.
    var isSafeForOBSDisplay: Bool {
        let usesTemplateBudget = (kind == .pageScan || isStructuredTemplate) && kind != .modelSay && kind != .advisorUnblock
        let maxLen: Int
        if kind == .modelSay {
            maxLen = Self.maxModelSayLength
        } else if usesTemplateBudget {
            maxLen = Self.maxStructuredTemplateLength
        } else {
            maxLen = Self.maxGeneralLength
        }
        return Self.isSafeForOBSDisplay(
            text.singleLine,
            maxChars: maxLen,
            maxAllowedDigits: usesTemplateBudget ? Self.maxAllowedDigitsInTemplateCue : Self.maxAllowedDigitsInCue
        )
    }

    /// Strict unified OBS-pill safety predicate shared across `sanitized`,
    /// `activating(appName:)`, and `ToolSayStreamScanner`.
    static func isSafeForOBSDisplay(
        _ clean: String,
        maxChars: Int,
        maxAllowedDigits: Int = maxAllowedDigitsInCue
    ) -> Bool {
        guard !clean.isEmpty, clean.count <= maxChars else { return false }
        if !neutralTypingCues.contains(clean) {
            for prefix in rawTypedTextPrefixes where clean.hasPrefix(prefix) {
                let tail = clean.dropFirst(prefix.count)
                if let first = tail.first, first.isWhitespace || rawTypedDelimiters.contains(first) {
                    return false
                }
            }
        }
        let piiRedacted = SensitivePayloadFilter.redactForLog(clean)
        let logRedacted = clean.redactedForLog
        guard piiRedacted == clean,
              logRedacted == clean,
              !piiRedacted.contains("［已隐藏］"),
              !logRedacted.contains("［已隐藏］") else {
            return false
        }
        // Reject email-like tokens (`user@domain`).
        if clean.range(of: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+"#, options: .regularExpression) != nil {
            return false
        }
        // Reject scheme-less URLs with path/query/fragment (keeps dotted app names like Node.js / Draw.io).
        if clean.range(of: schemelessURLPattern, options: .regularExpression) != nil {
            return false
        }
        // Reject secret prefixes and sensitive URL/query/path markers regardless of suffix length.
        let lower = clean.lowercased()
        if secretPrefixesLowercased.contains(where: { lower.contains($0) }) ||
           unsafeURLOrSecretMarkersLowercased.contains(where: { lower.contains($0) }) {
            return false
        }
        // Reject excessive decimal digits (default >= 4; app-generated structured templates allow up to 6).
        var decimalDigits = 0
        var chineseDigits = 0
        for scalar in clean.unicodeScalars {
            if scalar.properties.numericType == .decimal {
                decimalDigits += 1
                if decimalDigits > maxAllowedDigits { return false }
            }
        }
        for ch in clean where sensitiveChineseNumerals.contains(ch) {
            chineseDigits += 1
            if chineseDigits > maxAllowedDigits &&
                credentialContextMarkers.contains(where: { lower.contains($0) }) {
                return false
            }
        }
        return true
    }

    /// Zero-PII OBS sanitizer. Drops the entire cue if redaction or OBS safety checks fail
    /// or if a model/advisor cue targets an ephemeral privacy surface.
    static func sanitized(
        _ raw: String,
        kind: Kind,
        isEphemeralSurface: Bool = false,
        isStructuredTemplate: Bool = false
    ) -> String? {
        if isEphemeralSurface && (kind == .modelSay || kind == .advisorUnblock) {
            return nil
        }
        let clean = raw.singleLine
        let usesTemplateBudget = (kind == .pageScan || isStructuredTemplate) && kind != .modelSay && kind != .advisorUnblock
        let maxLen: Int
        if kind == .modelSay {
            maxLen = maxModelSayLength
        } else if usesTemplateBudget {
            maxLen = maxStructuredTemplateLength
        } else {
            maxLen = maxGeneralLength
        }
        guard isSafeForOBSDisplay(
            clean,
            maxChars: maxLen,
            maxAllowedDigits: usesTemplateBudget ? maxAllowedDigitsInTemplateCue : maxAllowedDigitsInCue
        ) else {
            return nil
        }
        return clean
    }

    static func modelSay(_ raw: String, isEphemeralSurface: Bool, autoDismissMs: Int? = 1800) -> ExecutionCue? {
        guard let clean = sanitized(raw, kind: .modelSay, isEphemeralSurface: isEphemeralSurface) else {
            return nil
        }
        return ExecutionCue(kind: .modelSay, text: clean, delayMs: 0, autoDismissMs: autoDismissMs)
    }

    static func advisorUnblock(_ raw: String, isEphemeralSurface: Bool, autoDismissMs: Int? = 2000) -> ExecutionCue? {
        guard let clean = sanitized(raw, kind: .advisorUnblock, isEphemeralSurface: isEphemeralSurface) else {
            return nil
        }
        return ExecutionCue(kind: .advisorUnblock, text: clean, delayMs: 0, autoDismissMs: autoDismissMs)
    }

    static func activating(appName: String, delayMs: Int = 0) -> ExecutionCue {
        let clean = appName.singleLine
        guard isSafeForOBSDisplay(clean, maxChars: 64) else {
            return ExecutionCue(kind: .earlyLaunch, text: "正在打开应用…", delayMs: delayMs)
        }
        let display = clean.count > maxAppNameLength
            ? String(clean.prefix(maxAppNameLength)) + "…"
            : clean
        return ExecutionCue(kind: .earlyLaunch, text: "正在打开「\(display)」…", delayMs: delayMs)
    }

    static func typing(delayMs: Int = 0) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在输入…", delayMs: delayMs)
    }

    static func searching(delayMs: Int = 0) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在搜索…", delayMs: delayMs)
    }

    static func openingPage(delayMs: Int = 0) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在打开网页…", delayMs: delayMs)
    }

    static func runningShell(delayMs: Int = 0) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在运行命令…", delayMs: delayMs)
    }

    static func thinking(delayMs: Int = defaultClickHoldOffMs) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在查看…", delayMs: delayMs)
    }

    static func precisionLocating(delayMs: Int = 0) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在精确定位…", delayMs: delayMs)
    }

    static func clickPending(delayMs: Int = defaultClickHoldOffMs) -> ExecutionCue {
        ExecutionCue(kind: .runtimeProgress, text: "正在点击…", delayMs: delayMs)
    }

    static func pageScan(
        screen: Int,
        tables: Int = 0,
        rows: Int = 0,
        autoDismissMs: Int? = nil
    ) -> ExecutionCue {
        let s = max(1, min(screen, 99))
        let t = max(0, min(tables, 99))
        let r = max(0, min(rows, 999))
        let text: String
        if t == 0 && r == 0 {
            text = "极速扫描第\(s)屏…"
        } else {
            let candidate = "极速扫描第\(s)屏 · 已提取\(t)表\(r)行"
            if candidate.filter(\.isNumber).count <= 6 && candidate.count <= maxStructuredTemplateLength {
                text = candidate
            } else {
                text = "极速扫描第\(s)屏 · 已提取\(t)表"
            }
        }
        return ExecutionCue(kind: .pageScan, text: text, delayMs: 0, autoDismissMs: autoDismissMs, isStructuredTemplate: true)
    }

    static func mouseTakeover() -> ExecutionCue {
        ExecutionCue(kind: .mouseTakeover, text: "检测到你移动了鼠标，已暂停", delayMs: 0, autoDismissMs: 1600)
    }

    static func abortedCleanly(alreadyClicked: Bool) -> ExecutionCue {
        ExecutionCue(
            kind: .runtimeProgress,
            text: alreadyClicked ? "刚已点过，已暂停后续" : "已停下，没点",
            delayMs: 0,
            autoDismissMs: 1200
        )
    }
}

// MARK: - Streaming Tool `"say"` JSON Scanner

/// Incrementally scans streaming `operate` JSON argument deltas for a top-level
/// `"say": "..."` value. Strictly buffers until the closing unescaped `"` arrives,
/// then applies drop-on-change PII and secret filtering before emitting.
struct ToolSayStreamScanner: Sendable {
    private enum State: Sendable {
        case seeking
        case inString(purpose: StringPurpose)
        case afterSayKey
        case afterSayColon
        case done
    }

    private enum StringPurpose: Sendable {
        case key
        case sayValue
        case ignored
    }

    private var state: State = .seeking
    private var braceDepth: Int = 0
    private var bracketDepth: Int = 0
    private var expectingTopLevelKey: Bool = false
    private var escaping: Bool = false
    private var unicodeDigitsRemaining: Int = 0
    private var unicodeBuffer: UInt32 = 0
    private var pendingHighSurrogate: UInt16?
    private var buffer: String = ""
    private var invalidEscape: Bool = false
    private var defaultEphemeralSurface: Bool

    init(isEphemeralSurface: Bool = false) {
        self.defaultEphemeralSurface = isEphemeralSurface
    }

    mutating func reset(isEphemeralSurface: Bool? = nil) {
        if let isEphemeralSurface {
            self.defaultEphemeralSurface = isEphemeralSurface
        }
        state = .seeking
        braceDepth = 0
        bracketDepth = 0
        expectingTopLevelKey = false
        escaping = false
        unicodeDigitsRemaining = 0
        unicodeBuffer = 0
        pendingHighSurrogate = nil
        buffer = ""
        invalidEscape = false
    }

    /// Feeds the next JSON delta chunk. Returns a verified zero-PII string ONLY
    /// after the closing unescaped quote of `"say"` has arrived, otherwise `nil`.
    mutating func feed(_ delta: String, isEphemeralSurface: Bool? = nil) -> String? {
        let ephemeral = isEphemeralSurface ?? defaultEphemeralSurface
        guard !delta.isEmpty else { return nil }
        var emitted: String?

        for scalar in delta.unicodeScalars {
            var reprocess = true
            while reprocess {
                reprocess = false
                switch state {
                case .done:
                    return emitted

                case .seeking:
                    if scalar == "{" {
                        braceDepth += 1
                        expectingTopLevelKey = (braceDepth == 1 && bracketDepth == 0)
                    } else if scalar == "}" {
                        if braceDepth > 0 { braceDepth -= 1 }
                        expectingTopLevelKey = false
                    } else if scalar == "[" {
                        bracketDepth += 1
                        expectingTopLevelKey = false
                    } else if scalar == "]" {
                        if bracketDepth > 0 { bracketDepth -= 1 }
                        expectingTopLevelKey = false
                    } else if scalar == "," {
                        if braceDepth == 1 && bracketDepth == 0 {
                            expectingTopLevelKey = true
                        }
                    } else if scalar == "\"" {
                        let purpose: StringPurpose = (braceDepth == 1 && bracketDepth == 0 && expectingTopLevelKey) ? .key : .ignored
                        expectingTopLevelKey = false
                        beginString(purpose: purpose)
                    } else if !scalar.properties.isWhitespace {
                        if braceDepth == 1 && bracketDepth == 0 && scalar == ":" {
                            expectingTopLevelKey = false
                        }
                    }

                case .afterSayKey:
                    if scalar.properties.isWhitespace {
                        continue
                    } else if scalar == ":" {
                        state = .afterSayColon
                    } else {
                        state = .seeking
                        reprocess = true
                    }

                case .afterSayColon:
                    if scalar.properties.isWhitespace {
                        continue
                    } else if scalar == "\"" {
                        beginString(purpose: .sayValue)
                    } else {
                        state = .seeking
                        reprocess = true
                    }

                case .inString(let purpose):
                    if unicodeDigitsRemaining > 0 {
                        guard let hex = Self.hexValue(scalar) else {
                            invalidEscape = true
                            unicodeDigitsRemaining = 0
                            unicodeBuffer = 0
                            pendingHighSurrogate = nil
                            if scalar == "\"" || scalar == "\\" {
                                reprocess = true
                            }
                            continue
                        }
                        unicodeBuffer = (unicodeBuffer << 4) | hex
                        unicodeDigitsRemaining -= 1
                        if unicodeDigitsRemaining == 0 {
                            consumeCodeUnit(UInt16(truncatingIfNeeded: unicodeBuffer), append: purpose != .ignored)
                            unicodeBuffer = 0
                        }
                        continue
                    }

                    if escaping {
                        escaping = false
                        if scalar != "u", pendingHighSurrogate != nil {
                            pendingHighSurrogate = nil
                            invalidEscape = true
                        }
                        switch scalar {
                        case "\"": if purpose != .ignored { buffer.append("\"") }
                        case "\\": if purpose != .ignored { buffer.append("\\") }
                        case "/": if purpose != .ignored { buffer.append("/") }
                        case "b": if purpose != .ignored { buffer.append("\u{0008}") }
                        case "f": if purpose != .ignored { buffer.append("\u{000C}") }
                        case "n": if purpose != .ignored { buffer.append("\n") }
                        case "r": if purpose != .ignored { buffer.append("\r") }
                        case "t": if purpose != .ignored { buffer.append("\t") }
                        case "u":
                            unicodeDigitsRemaining = 4
                            unicodeBuffer = 0
                        default:
                            invalidEscape = true
                        }
                        continue
                    }

                    if scalar == "\\" {
                        escaping = true
                        continue
                    }

                    if scalar == "\"" {
                        if pendingHighSurrogate != nil {
                            pendingHighSurrogate = nil
                            invalidEscape = true
                        }
                        switch purpose {
                        case .key:
                            if !invalidEscape && buffer == "say" {
                                state = .afterSayKey
                            } else {
                                state = .seeking
                            }
                        case .sayValue:
                            let raw = invalidEscape ? "" : buffer
                            buffer = ""
                            state = .done
                            emitted = Self.validateSayValue(raw, isEphemeralSurface: ephemeral)
                        case .ignored:
                            state = .seeking
                        }
                        buffer = ""
                        invalidEscape = false
                        continue
                    }

                    if pendingHighSurrogate != nil {
                        pendingHighSurrogate = nil
                        invalidEscape = true
                    }
                    if purpose != .ignored {
                        buffer.unicodeScalars.append(scalar)
                    }
                }
            }
        }
        return emitted
    }

    private mutating func beginString(purpose: StringPurpose) {
        state = .inString(purpose: purpose)
        escaping = false
        unicodeDigitsRemaining = 0
        unicodeBuffer = 0
        pendingHighSurrogate = nil
        invalidEscape = false
        buffer = ""
    }

    private mutating func consumeCodeUnit(_ unit: UInt16, append: Bool) {
        if let high = pendingHighSurrogate {
            pendingHighSurrogate = nil
            if (0xDC00...0xDFFF).contains(unit) {
                let value = 0x10000 + ((UInt32(high) - 0xD800) << 10) + (UInt32(unit) - 0xDC00)
                if let scalar = UnicodeScalar(value) {
                    if append { buffer.unicodeScalars.append(scalar) }
                } else {
                    invalidEscape = true
                }
            } else {
                invalidEscape = true
            }
            return
        }
        if (0xD800...0xDBFF).contains(unit) {
            pendingHighSurrogate = unit
        } else if (0xDC00...0xDFFF).contains(unit) {
            invalidEscape = true
        } else if let scalar = UnicodeScalar(unit) {
            if append { buffer.unicodeScalars.append(scalar) }
        } else {
            invalidEscape = true
        }
    }

    private static func hexValue(_ scalar: UnicodeScalar) -> UInt32? {
        switch scalar.value {
        case 48...57: return scalar.value - 48
        case 65...70: return scalar.value - 55
        case 97...102: return scalar.value - 87
        default: return nil
        }
    }

    private static func validateSayValue(_ raw: String, isEphemeralSurface: Bool) -> String? {
        guard !isEphemeralSurface else { return nil }
        let normalized = raw.singleLine
        guard ExecutionCue.isSafeForOBSDisplay(normalized, maxChars: ExecutionCue.maxModelSayLength) else {
            return nil
        }
        return normalized
    }
}

// MARK: - Physical 3rd Display Layer

private final class ExecutionProgressPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class ExecutionProgressPillView: NSView {
    private let dotView = NSView()
    private let label = NSTextField(labelWithString: "")
    private static let horizontalPadding: CGFloat = 10
    private static let dotSize: CGFloat = 6
    private static let dotSpacing: CGFloat = 6
    static let height: CGFloat = 24
    static let maxWidth: CGFloat = 280

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.085, green: 0.095, blue: 0.115, alpha: 0.86).cgColor
        layer?.cornerRadius = Self.height / 2
        layer?.borderWidth = 0.5
        layer?.borderColor = NSColor(white: 1, alpha: 0.18).cgColor

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = Self.dotSize / 2
        dotView.layer?.backgroundColor = NSColor(srgbRed: 0.25, green: 0.65, blue: 1.0, alpha: 1.0).cgColor
        dotView.setAccessibilityElement(false)
        addSubview(dotView)

        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor(white: 0.96, alpha: 0.96)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.isBezeled = false
        label.isEditable = false
        label.isSelectable = false
        label.drawsBackground = false
        label.setAccessibilityElement(false)
        addSubview(label)

        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    func configure(text: String, kind: ExecutionCue.Kind, previousWidth: CGFloat = 0) -> CGSize {
        label.stringValue = text
        switch kind {
        case .mouseTakeover:
            dotView.layer?.backgroundColor = NSColor(srgbRed: 1.0, green: 0.68, blue: 0.2, alpha: 1.0).cgColor
        case .advisorUnblock:
            dotView.layer?.backgroundColor = NSColor(srgbRed: 0.45, green: 0.85, blue: 0.62, alpha: 1.0).cgColor
        case .pageScan:
            dotView.layer?.backgroundColor = NSColor(srgbRed: 0.28, green: 0.78, blue: 1.0, alpha: 1.0).cgColor
        default:
            dotView.layer?.backgroundColor = NSColor(srgbRed: 0.25, green: 0.65, blue: 1.0, alpha: 1.0).cgColor
        }
        let chrome = Self.horizontalPadding * 2 + Self.dotSize + Self.dotSpacing
        let measured = ceil(label.attributedStringValue.size().width)
        let rawWidth = min(Self.maxWidth, max(64, measured + chrome))
        let width = ExecutionProgressPanelController.stabilizedWidth(
            measuredWidth: rawWidth,
            previousWidth: previousWidth
        )
        let size = CGSize(width: width, height: Self.height)
        frame = CGRect(origin: .zero, size: size)
        dotView.frame = CGRect(
            x: Self.horizontalPadding,
            y: ((Self.height - Self.dotSize) * 0.5).rounded(),
            width: Self.dotSize,
            height: Self.dotSize
        )
        let labelHeight = ceil(label.intrinsicContentSize.height)
        label.frame = CGRect(
            x: Self.horizontalPadding + Self.dotSize + Self.dotSpacing,
            y: ((Self.height - labelHeight) * 0.5).rounded(),
            width: max(0, width - chrome),
            height: labelHeight
        )
        return size
    }
}

/// Fixed, non-interactive 3rd display layer positioned 6pt below `anchorRect`
/// (`hud.frame`, falling back to top-center of `NSScreen.main?.visibleFrame`).
/// Level sits strictly above `ScreenReply` (`.floating`) and strictly below
/// `AnnotationOverlay` (`.screenSaver`) & pointer indicators.
@MainActor final class ExecutionProgressPanelController {
    private let presentationEnabled: Bool
    private var panel: ExecutionProgressPanel?
    private var pillView: ExecutionProgressPillView?
    private nonisolated(unsafe) var registeredWindowNumber: Int?
    private var anchorRect: CGRect?
    private var pendingTask: Task<Void, Never>?
    private var pendingKind: ExecutionCue.Kind?
    private var dismissTask: Task<Void, Never>?
    private var pendingToken: UInt64 = 0
    private var activeToken: UInt64 = 0
    private var lastDisplayedWidth: CGFloat = 0

    private(set) var activeCue: ExecutionCue?
    private(set) var suspended: Bool = false
    private(set) var isEphemeralSurface: Bool = false

    var isVisible: Bool { panel?.isVisible ?? false }
    var windowNumber: Int { panel?.windowNumber ?? 0 }
    var frame: CGRect { panel?.frame ?? .zero }

    init(presentationEnabled: Bool = false) {
        self.presentationEnabled = presentationEnabled
        guard presentationEnabled else {
            self.panel = nil
            self.pillView = nil
            return
        }
        let view = ExecutionProgressPillView(frame: .zero)
        let p = ExecutionProgressPanel(
            contentRect: CGRect(x: 0, y: 0, width: 120, height: ExecutionProgressPillView.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.isFloatingPanel = true
        p.hasShadow = false
        p.isOpaque = false
        p.backgroundColor = .clear
        p.animationBehavior = .none
        p.ignoresMouseEvents = true
        p.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        p.sharingType = .readOnly
        p.appearance = NSAppearance(named: .darkAqua)
        p.setAccessibilityElement(false)
        p.contentView = view
        self.pillView = view
        self.panel = p
    }

    deinit {
        if let num = registeredWindowNumber, num > 0 {
            PassThroughWindowRegistry.set(num, passThrough: false)
        }
    }

    /// Applies quantized step rounding + shrink hysteresis so live scan counters never jitter horizontally.
    static func stabilizedWidth(
        measuredWidth: CGFloat,
        previousWidth: CGFloat,
        shrinkHysteresis: CGFloat = 24,
        step: CGFloat = 12
    ) -> CGFloat {
        let clamped = min(ExecutionProgressPillView.maxWidth, max(64, measuredWidth))
        let quantized = min(ExecutionProgressPillView.maxWidth, ceil(clamped / step) * step)
        guard previousWidth > 0 else { return quantized }
        if quantized > previousWidth { return quantized }
        if (previousWidth - quantized) < shrinkHysteresis { return previousWidth }
        return quantized
    }

    static func layoutFrame(
        size: CGSize,
        anchorRect: CGRect?,
        screenVisibleFrame: CGRect,
        previousWidth: CGFloat = 0
    ) -> CGRect {
        let safe = screenVisibleFrame.insetBy(dx: 8, dy: 4)
        let stabilized = previousWidth > 0
            ? stabilizedWidth(measuredWidth: size.width, previousWidth: previousWidth)
            : size.width
        let w = min(ExecutionProgressPillView.maxWidth, min(stabilized, max(0, safe.width)))
        let h = ExecutionProgressPillView.height
        let x: CGFloat
        var y: CGFloat
        if let anchorRect, !anchorRect.isNull, !anchorRect.isEmpty {
            x = anchorRect.midX - w * 0.5
            y = anchorRect.minY - 6 - h
            if y < safe.minY {
                y = anchorRect.maxY + 6
            }
        } else {
            x = screenVisibleFrame.midX - w * 0.5
            y = safe.maxY - h - 12
        }
        let clampedX = min(max(x.rounded(), safe.minX), max(safe.minX, safe.maxX - w))
        let clampedY = min(max(y.rounded(), safe.minY), max(safe.minY, safe.maxY - h))
        return CGRect(x: clampedX, y: clampedY, width: w, height: h)
    }

    func setSuspended(_ value: Bool) {
        guard suspended != value else { return }
        suspended = value
        if value {
            hide()
        }
    }

    func setEphemeralSurface(_ value: Bool) {
        guard isEphemeralSurface != value else { return }
        isEphemeralSurface = value
        if value {
            if let kind = activeCue?.kind, kind == .modelSay || kind == .advisorUnblock {
                hide()
            } else if let pendingKind, pendingKind == .modelSay || pendingKind == .advisorUnblock {
                cancelPending(ifKind: pendingKind)
            }
        }
    }

    func updateAnchorRect(_ rect: CGRect?) {
        anchorRect = rect
        guard presentationEnabled, let panel, panel.isVisible, let pillView else { return }
        reposition(size: pillView.frame.size)
    }

    func show(_ cue: ExecutionCue, anchorRect: CGRect? = nil, forceReplace: Bool = false) {
        if let anchorRect {
            self.anchorRect = anchorRect
        }
        guard presentationEnabled else { return }
        guard !suspended else { return }
        let resolvedCue: ExecutionCue
        if !cue.isSafeForOBSDisplay {
            // Never leak raw typed text, URLs, or secrets on the OBS-visible pill;
            // drop model/advisor cues and degrade unsafe typing cues to neutral copy
            // without toggling `sharingType` on a visible panel.
            if cue.kind == .runtimeProgress && (isEphemeralSurface || cue.text.singleLine.hasPrefix("正在输入") || cue.text.singleLine.hasPrefix("输入")) {
                resolvedCue = ExecutionCue.typing(delayMs: cue.delayMs)
            } else {
                return
            }
        } else {
            resolvedCue = cue
        }
        guard let cleanText = ExecutionCue.sanitized(
            resolvedCue.text,
            kind: resolvedCue.kind,
            isEphemeralSurface: isEphemeralSurface,
            isStructuredTemplate: resolvedCue.isStructuredTemplate
        ) else {
            return
        }
        if !forceReplace, let current = activeCue, resolvedCue.kind < current.kind {
            return
        }
        if !forceReplace, let pendingKind, resolvedCue.kind < pendingKind {
            return
        }
        let cleanCue = ExecutionCue(
            kind: resolvedCue.kind,
            text: cleanText,
            delayMs: resolvedCue.delayMs,
            autoDismissMs: resolvedCue.autoDismissMs,
            isStructuredTemplate: resolvedCue.isStructuredTemplate
        )

        pendingTask?.cancel()
        pendingTask = nil
        pendingKind = nil
        pendingToken &+= 1
        let token = pendingToken

        if cleanCue.delayMs > 0 {
            pendingKind = cleanCue.kind
            let delayMs = cleanCue.delayMs
            pendingTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(delayMs))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, self.pendingToken == token, !self.suspended else { return }
                self.pendingTask = nil
                self.pendingKind = nil
                if !forceReplace, let current = self.activeCue, cleanCue.kind < current.kind {
                    return
                }
                self.displayImmediately(cleanCue)
            }
            return
        }
        displayImmediately(cleanCue)
    }

    func cancelPending(ifKind kind: ExecutionCue.Kind? = nil) {
        guard pendingTask != nil else { return }
        if let kind, pendingKind != kind { return }
        pendingToken &+= 1
        pendingTask?.cancel()
        pendingTask = nil
        pendingKind = nil
    }

    func hide() {
        pendingToken &+= 1
        activeToken &+= 1
        pendingTask?.cancel()
        pendingTask = nil
        pendingKind = nil
        dismissTask?.cancel()
        dismissTask = nil
        activeCue = nil
        lastDisplayedWidth = 0
        panel?.orderOut(nil)
    }

    private func displayImmediately(_ cue: ExecutionCue) {
        guard presentationEnabled, let panel, let pillView else { return }
        guard !suspended,
              !(isEphemeralSurface && (cue.kind == .modelSay || cue.kind == .advisorUnblock)) else {
            return
        }
        pendingToken &+= 1
        pendingTask?.cancel()
        pendingTask = nil
        pendingKind = nil
        activeToken &+= 1
        let token = activeToken
        dismissTask?.cancel()
        dismissTask = nil

        let prevWidth = panel.isVisible ? lastDisplayedWidth : 0
        activeCue = cue
        let size = pillView.configure(text: cue.text, kind: cue.kind, previousWidth: prevWidth)
        lastDisplayedWidth = size.width
        reposition(size: size)

        panel.ignoresMouseEvents = true
        panel.orderFrontRegardless()
        registerPassThrough(panel.windowNumber)

        if let dismissMs = cue.autoDismissMs {
            dismissTask = Task { @MainActor [weak self] in
                do {
                    try await Task.sleep(for: .milliseconds(dismissMs))
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, self.activeToken == token else { return }
                self.hide()
            }
        }
    }

    private func reposition(size: CGSize) {
        guard let panel else { return }
        let visible = screenForAnchor()?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        let target = Self.layoutFrame(size: size, anchorRect: anchorRect, screenVisibleFrame: visible)
        panel.setFrame(target, display: true)
    }

    private func screenForAnchor() -> NSScreen? {
        if let anchorRect, !anchorRect.isNull, !anchorRect.isEmpty {
            let center = CGPoint(x: anchorRect.midX, y: anchorRect.midY)
            if let exact = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
                return exact
            }
        }
        return NSScreen.main ?? NSScreen.screens.first
    }

    private func registerPassThrough(_ windowNumber: Int) {
        guard windowNumber > 0 else { return }
        if let previous = registeredWindowNumber, previous != windowNumber {
            PassThroughWindowRegistry.set(previous, passThrough: false)
        }
        PassThroughWindowRegistry.set(windowNumber, passThrough: true)
        registeredWindowNumber = windowNumber
    }
}
