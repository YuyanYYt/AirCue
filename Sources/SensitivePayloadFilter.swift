import Foundation

// MARK: - Deterministic Sensitive Payload Filter (PAN & Context-Bound OTP)

enum SensitivePayloadKind: String, Hashable, CaseIterable, Sendable {
    case paymentCard = "payment_card"
    case verificationCode = "verification_code"

    var placeholder: String {
        switch self {
        case .paymentCard: return "[REDACTED_CARD]"
        case .verificationCode: return "[REDACTED_OTP]"
        }
    }
}

struct SensitivePayloadMatch: Equatable, Sendable {
    let kind: SensitivePayloadKind
    let range: Range<String.Index>
    var placeholder: String { kind.placeholder }
}

struct SensitivePayloadResult: Equatable, Sendable {
    let matches: [SensitivePayloadMatch]
    let kinds: Set<SensitivePayloadKind>

    var hasSensitivePayload: Bool { !kinds.isEmpty }
    var isSensitive: Bool { !kinds.isEmpty }
    var containsPaymentCard: Bool { kinds.contains(.paymentCard) }
    var containsVerificationCode: Bool { kinds.contains(.verificationCode) }

    static let clean = SensitivePayloadResult(matches: [], kinds: [])
}

/// Fast, deterministic, zero-keyword-bloat sensitive payload detector and redactor.
/// - Detects Luhn-valid 13–19 digit payment card numbers (PANs), allowing uniform space or hyphen separators.
/// - Detects 4–8 digit verification/OTP codes strictly bound to explicit verification context markers.
/// - Zero false positives on non-Luhn order IDs, Unix timestamps, phone numbers, room numbers, or temperatures.
enum SensitivePayloadFilter {
    private static let panMinDigits = 13
    private static let panMaxDigits = 19
    private static let otpMinDigits = 4
    private static let otpMaxDigits = 8
    private static let contextProximityScalars = 16

    private static let chineseOTPMarkers: [[UnicodeScalar]] = [
        "一次性验证码",
        "一次性密码",
        "动态验证码",
        "短信验证码",
        "登录验证码",
        "支付验证码",
        "动态口令",
        "验证码",
        "动态码",
        "校验码",
        "口令码",
        "安全码",
    ].map { Array($0.unicodeScalars) }

    private static let englishOTPMarkers: [[String]] = [
        ["verification", "code"],
        ["verify", "code"],
        ["one", "time", "code"],
        ["one", "time", "password"],
        ["auth", "code"],
        ["security", "code"],
        ["2fa", "code"],
        ["mfa", "code"],
        ["otp", "code"],
        ["passcode"],
        ["otp"],
    ]

    private static let chineseCardContextMarkers: [String] = [
        "卡号", "银行卡", "信用卡", "储蓄卡", "借记卡", "支付卡"
    ]

    private static let asciiCardContextTokens: Set<String> = [
        "card", "pan", "visa", "mastercard", "amex", "unionpay", "credit", "debit"
    ]

    private static let forwardChineseConnectors: [[UnicodeScalar]] = [
        "就是", "是", "为"
    ].map { Array($0.unicodeScalars) }

    private static let forwardEnglishConnectors: Set<String> = [
        "is", "are", "was", "code", "number"
    ]

    private static let backwardChineseCopulas: [[UnicodeScalar]] = [
        "是", "为"
    ].map { Array($0.unicodeScalars) }

    private static let backwardChineseFillers: [[UnicodeScalar]] = [
        "您的", "你的", "本次", "当前", "的"
    ].map { Array($0.unicodeScalars) }

    private static let backwardEnglishCopulas: Set<String> = [
        "is", "was"
    ]

    private static let backwardEnglishFillers: Set<String> = [
        "your", "the", "a"
    ]

    private static let blockedOTPSuffixScalars: Set<UnicodeScalar> = Set(
        "%°度元块分秒年月日号楼室层件个米克斤℃℉".unicodeScalars
    )

    static func inspect(_ text: String) -> SensitivePayloadResult {
        guard !text.isEmpty else { return .clean }
        let scalars = Array(text.unicodeScalars)
        let indices = Array(text.unicodeScalars.indices)
        let n = scalars.count

        var rawMatches: [(kind: SensitivePayloadKind, start: Int, end: Int)] = []
        collectPaymentCardMatches(scalars: scalars, into: &rawMatches)
        collectVerificationCodeMatches(scalars: scalars, into: &rawMatches)

        guard !rawMatches.isEmpty else { return .clean }

        let resolved = resolveOverlaps(rawMatches)
        var matches: [SensitivePayloadMatch] = []
        matches.reserveCapacity(resolved.count)
        var kinds: Set<SensitivePayloadKind> = []
        for item in resolved {
            let startIdx = indices[item.start]
            let endIdx = item.end < n ? indices[item.end] : text.endIndex
            matches.append(SensitivePayloadMatch(kind: item.kind, range: startIdx..<endIdx))
            kinds.insert(item.kind)
        }
        return SensitivePayloadResult(matches: matches, kinds: kinds)
    }

    static func containsSensitivePayload(_ text: String) -> Bool {
        inspect(text).hasSensitivePayload
    }

    static func redact(_ text: String) -> String {
        let result = inspect(text)
        guard !result.matches.isEmpty else { return text }
        var out = text
        for match in result.matches.reversed() {
            out.replaceSubrange(match.range, with: match.placeholder)
        }
        return out
    }

    /// Scrubs PAN/OTP tokens first and then applies AirCue's Layer B log redaction (`redactedForLog`).
    static func redactForLog(_ text: String) -> String {
        redact(text).redactedForLog
    }

    // MARK: - Luhn PAN Detection

    private static func collectPaymentCardMatches(
        scalars: [UnicodeScalar],
        into matches: inout [(kind: SensitivePayloadKind, start: Int, end: Int)]
    ) {
        let n = scalars.count
        var i = 0
        while i < n {
            guard isASCIIDigit(scalars[i]) else {
                i += 1
                continue
            }
            guard isValidNumberLeftBoundary(scalars: scalars, index: i) else {
                while i < n && isASCIIDigit(scalars[i]) { i += 1 }
                continue
            }

            var digits: [Int] = []
            digits.reserveCapacity(panMaxDigits + 1)
            var groupLengths: [Int] = []
            var currentGroupLen = 0
            var separator: UnicodeScalar? = nil
            var firstSeparatorPos: Int? = nil
            var lastDigitEnd = i
            var j = i

            while j < n {
                let u = scalars[j]
                if isASCIIDigit(u) {
                    digits.append(Int(u.value - 48))
                    currentGroupLen += 1
                    j += 1
                    lastDigitEnd = j
                    if digits.count > panMaxDigits {
                        break
                    }
                } else if u == " " || u == "-" {
                    guard j + 1 < n, isASCIIDigit(scalars[j + 1]) else { break }
                    if let existing = separator {
                        if existing != u { break }
                    } else {
                        separator = u
                        firstSeparatorPos = j
                    }
                    groupLengths.append(currentGroupLen)
                    currentGroupLen = 0
                    j += 1
                } else {
                    break
                }
            }
            if currentGroupLen > 0 {
                groupLengths.append(currentGroupLen)
            }

            var runEnd = lastDigitEnd
            let digitCount = digits.count

            guard digitCount >= panMinDigits, digitCount <= panMaxDigits else {
                if let sepPos = firstSeparatorPos, digitCount > panMaxDigits {
                    i = sepPos + 1
                } else {
                    if digitCount > panMaxDigits && separator == nil {
                        while runEnd < n && isASCIIDigit(scalars[runEnd]) { runEnd += 1 }
                    }
                    i = max(runEnd, i + 1)
                }
                continue
            }

            guard isValidNumberRightBoundary(scalars: scalars, endIndex: runEnd) else {
                i = max(runEnd, i + 1)
                continue
            }

            // Reject date/phone-like multi-group shapes where non-final groups have < 3 digits (e.g. 2026-12-29-123456 or 86-138-0013-8000).
            if separator != nil && groupLengths.count > 1 && groupLengths.dropLast().contains(where: { $0 < 3 }) {
                i = (firstSeparatorPos ?? runEnd) + 1
                continue
            }

            // Reject trivial all-identical digits (e.g. 0000000000000000 passes Luhn mod 10).
            if let firstDigit = digits.first, digits.allSatisfy({ $0 == firstDigit }) {
                i = max(runEnd, i + 1)
                continue
            }

            // Guard against 13-digit unspaced Unix-millisecond timestamps (2017-2033) unless card context is adjacent.
            if digitCount == 13 && separator == nil && digits[0] == 1 && (5...9).contains(digits[1]) {
                if !hasAdjacentCardContext(scalars: scalars, start: i, end: runEnd) {
                    i = max(runEnd, i + 1)
                    continue
                }
            }

            if isValidLuhn(digits) {
                matches.append((.paymentCard, i, runEnd))
                i = max(runEnd, i + 1)
            } else if let sepPos = firstSeparatorPos {
                i = sepPos + 1
            } else {
                i = max(runEnd, i + 1)
            }
        }
    }

    private static func isValidLuhn(_ digits: [Int]) -> Bool {
        var sum = 0
        let count = digits.count
        for idx in stride(from: count - 1, through: 0, by: -1) {
            var value = digits[idx]
            if ((count - 1 - idx) & 1) == 1 {
                value *= 2
                if value > 9 { value -= 9 }
            }
            sum += value
        }
        return sum % 10 == 0
    }

    private static func hasAdjacentCardContext(scalars: [UnicodeScalar], start: Int, end: Int) -> Bool {
        let winStart = max(0, start - 20)
        let winEnd = min(scalars.count, end + 12)
        var slice = ""
        slice.unicodeScalars.append(contentsOf: scalars[winStart..<winEnd])
        let lower = slice.lowercased()
        if chineseCardContextMarkers.contains(where: { slice.contains($0) }) {
            return true
        }
        let words = lower.split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.contains { asciiCardContextTokens.contains(String($0)) }
    }

    // MARK: - Context-Bound OTP Detection

    private static func collectVerificationCodeMatches(
        scalars: [UnicodeScalar],
        into matches: inout [(kind: SensitivePayloadKind, start: Int, end: Int)]
    ) {
        let n = scalars.count
        var i = 0
        while i < n {
            guard let markerEnd = matchOTPMarker(scalars: scalars, at: i) else {
                i += 1
                continue
            }
            if let codeRange = findForwardOTPCode(scalars: scalars, after: markerEnd) {
                matches.append((.verificationCode, codeRange.lowerBound, codeRange.upperBound))
            }
            if let codeRange = findBackwardOTPCode(scalars: scalars, before: i) {
                matches.append((.verificationCode, codeRange.lowerBound, codeRange.upperBound))
            }
            i = markerEnd
        }
    }

    private static func matchOTPMarker(scalars: [UnicodeScalar], at index: Int) -> Int? {
        for marker in chineseOTPMarkers {
            if matchExact(scalars: scalars, at: index, target: marker) {
                return index + marker.count
            }
        }
        if isASCIIWordBoundaryBefore(scalars: scalars, index: index) {
            for words in englishOTPMarkers {
                if let end = matchEnglishPhrase(scalars: scalars, at: index, words: words),
                   isASCIIWordBoundaryAfter(scalars: scalars, endIndex: end) {
                    return end
                }
            }
        }
        return nil
    }

    private static func matchEnglishPhrase(scalars: [UnicodeScalar], at index: Int, words: [String]) -> Int? {
        let n = scalars.count
        var pos = index
        for (wordIdx, word) in words.enumerated() {
            if wordIdx > 0 {
                guard pos < n else { return nil }
                let sep = scalars[pos]
                guard sep == " " || sep == "-" || sep == "_" else { return nil }
                pos += 1
            }
            let target = Array(word.unicodeScalars)
            guard matchASCIICaseInsensitive(scalars: scalars, at: pos, target: target) else {
                return nil
            }
            pos += target.count
        }
        return pos
    }

    private static func findForwardOTPCode(scalars: [UnicodeScalar], after markerEnd: Int) -> Range<Int>? {
        let n = scalars.count
        let limit = min(n, markerEnd + contextProximityScalars)
        var pos = markerEnd

        while pos < limit {
            let u = scalars[pos]
            if isClauseBreaker(u) { return nil }

            if isASCIIDigit(u) {
                var end = pos
                while end < n && isASCIIDigit(scalars[end]) && (end - pos) <= otpMaxDigits { end += 1 }
                let len = end - pos
                guard len >= otpMinDigits, len <= otpMaxDigits else { return nil }
                guard isValidOTPRightBoundary(scalars: scalars, endIndex: end) else { return nil }
                return pos..<end
            }

            if isNeutralConnectorChar(u) {
                pos += 1
                continue
            }

            var matchedConnector = false
            for cn in chineseOTPMarkers {
                if matchExact(scalars: scalars, at: pos, target: cn) {
                    pos += cn.count
                    matchedConnector = true
                    break
                }
            }
            if matchedConnector { continue }

            for cn in forwardChineseConnectors {
                if matchExact(scalars: scalars, at: pos, target: cn) {
                    pos += cn.count
                    matchedConnector = true
                    break
                }
            }
            if matchedConnector { continue }

            if isASCIIAlpha(u), isASCIIWordBoundaryBefore(scalars: scalars, index: pos) {
                var wordEnd = pos
                while wordEnd < n && isASCIIAlpha(scalars[wordEnd]) { wordEnd += 1 }
                if isASCIIWordBoundaryAfter(scalars: scalars, endIndex: wordEnd) {
                    let word = asciiLowercaseString(scalars: scalars, start: pos, end: wordEnd)
                    if forwardEnglishConnectors.contains(word) {
                        pos = wordEnd
                        continue
                    }
                }
            }

            return nil
        }
        return nil
    }

    private static func findBackwardOTPCode(scalars: [UnicodeScalar], before markerStart: Int) -> Range<Int>? {
        let limit = max(0, markerStart - contextProximityScalars)
        var pos = markerStart
        var sawCopula = false

        while pos > limit {
            let prev = scalars[pos - 1]
            if isClauseBreaker(prev) { return nil }

            if isASCIIDigit(prev) {
                guard sawCopula else { return nil }
                let end = pos
                var start = end
                while start > 0 && isASCIIDigit(scalars[start - 1]) && (end - start) <= otpMaxDigits { start -= 1 }
                let len = end - start
                guard len >= otpMinDigits, len <= otpMaxDigits else { return nil }
                guard isValidNumberLeftBoundary(scalars: scalars, index: start),
                      isValidOTPRightBoundary(scalars: scalars, endIndex: end) else {
                    return nil
                }
                return start..<end
            }

            if isNeutralConnectorChar(prev) {
                pos -= 1
                continue
            }

            var matched = false
            for cn in backwardChineseCopulas {
                if pos >= cn.count && matchExact(scalars: scalars, at: pos - cn.count, target: cn) {
                    pos -= cn.count
                    sawCopula = true
                    matched = true
                    break
                }
            }
            if matched { continue }

            for cn in backwardChineseFillers {
                if pos >= cn.count && matchExact(scalars: scalars, at: pos - cn.count, target: cn) {
                    pos -= cn.count
                    matched = true
                    break
                }
            }
            if matched { continue }

            if isASCIIAlpha(prev), isASCIIWordBoundaryAfter(scalars: scalars, endIndex: pos) {
                var wordStart = pos
                while wordStart > 0 && isASCIIAlpha(scalars[wordStart - 1]) { wordStart -= 1 }
                if isASCIIWordBoundaryBefore(scalars: scalars, index: wordStart) {
                    let word = asciiLowercaseString(scalars: scalars, start: wordStart, end: pos)
                    if backwardEnglishCopulas.contains(word) {
                        pos = wordStart
                        sawCopula = true
                        continue
                    }
                    if backwardEnglishFillers.contains(word) {
                        pos = wordStart
                        continue
                    }
                }
            }

            return nil
        }
        return nil
    }

    // MARK: - Overlap Resolution & Boundaries

    private static func resolveOverlaps(
        _ raw: [(kind: SensitivePayloadKind, start: Int, end: Int)]
    ) -> [(kind: SensitivePayloadKind, start: Int, end: Int)] {
        let sorted = raw.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            let lhsLen = lhs.end - lhs.start
            let rhsLen = rhs.end - rhs.start
            if lhsLen != rhsLen { return lhsLen > rhsLen }
            return lhs.kind == .paymentCard && rhs.kind != .paymentCard
        }

        var result: [(kind: SensitivePayloadKind, start: Int, end: Int)] = []
        result.reserveCapacity(sorted.count)
        for item in sorted {
            if let last = result.last, item.start < last.end {
                let lastLen = last.end - last.start
                let itemLen = item.end - item.start
                if (item.kind == .paymentCard && last.kind != .paymentCard) || itemLen > lastLen {
                    result[result.count - 1] = item
                }
                continue
            }
            result.append(item)
        }
        return result
    }

    private static func isValidNumberLeftBoundary(scalars: [UnicodeScalar], index: Int) -> Bool {
        guard index > 0 else { return true }
        let prev = scalars[index - 1]
        if isASCIIDigit(prev) || isASCIIAlpha(prev) || prev == "_" || prev == "+" || isCombiningOrVariationScalar(prev) {
            return false
        }
        if prev == ".", index >= 2, isASCIIDigit(scalars[index - 2]) {
            return false
        }
        return true
    }

    private static func isValidNumberRightBoundary(scalars: [UnicodeScalar], endIndex: Int) -> Bool {
        guard endIndex < scalars.count else { return true }
        let next = scalars[endIndex]
        if isASCIIDigit(next) || isASCIIAlpha(next) || next == "_" || isCombiningOrVariationScalar(next) {
            return false
        }
        if next == ".", endIndex + 1 < scalars.count, isASCIIDigit(scalars[endIndex + 1]) {
            return false
        }
        return true
    }

    private static func isValidOTPRightBoundary(scalars: [UnicodeScalar], endIndex: Int) -> Bool {
        guard isValidNumberRightBoundary(scalars: scalars, endIndex: endIndex) else { return false }
        guard endIndex < scalars.count else { return true }
        return !blockedOTPSuffixScalars.contains(scalars[endIndex])
    }

    private static func isCombiningOrVariationScalar(_ u: UnicodeScalar) -> Bool {
        if u.value == 0x200D
            || (u.value >= 0xFE00 && u.value <= 0xFE0F)
            || (u.value >= 0xE0100 && u.value <= 0xE01EF) {
            return true
        }
        switch u.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    private static func isClauseBreaker(_ u: UnicodeScalar) -> Bool {
        switch u {
        case "\n", "\r", "。", "！", "？", "；", ";", "!", "?", ",", "，", "{", "}":
            return true
        default:
            return false
        }
    }

    private static func isNeutralConnectorChar(_ u: UnicodeScalar) -> Bool {
        switch u {
        case " ", "\t", ":", "：", "=", "\"", "'", "(", "（", ")", "）", "[", "【", "「", "『":
            return true
        default:
            return false
        }
    }

    private static func isASCIIDigit(_ u: UnicodeScalar) -> Bool {
        u.value >= 48 && u.value <= 57
    }

    private static func isASCIIAlpha(_ u: UnicodeScalar) -> Bool {
        (u.value >= 65 && u.value <= 90) || (u.value >= 97 && u.value <= 122)
    }

    private static func isASCIIIdent(_ u: UnicodeScalar) -> Bool {
        isASCIIDigit(u) || isASCIIAlpha(u) || u == "_"
    }

    private static func isASCIIWordBoundaryBefore(scalars: [UnicodeScalar], index: Int) -> Bool {
        index == 0 || !isASCIIIdent(scalars[index - 1])
    }

    private static func isASCIIWordBoundaryAfter(scalars: [UnicodeScalar], endIndex: Int) -> Bool {
        endIndex >= scalars.count || !isASCIIIdent(scalars[endIndex])
    }

    private static func matchExact(scalars: [UnicodeScalar], at index: Int, target: [UnicodeScalar]) -> Bool {
        guard index + target.count <= scalars.count else { return false }
        for k in 0..<target.count {
            if scalars[index + k] != target[k] { return false }
        }
        return true
    }

    private static func matchASCIICaseInsensitive(
        scalars: [UnicodeScalar],
        at index: Int,
        target: [UnicodeScalar]
    ) -> Bool {
        guard index + target.count <= scalars.count else { return false }
        for k in 0..<target.count {
            let a = scalars[index + k].value
            let b = target[k].value
            let lowerA = (a >= 65 && a <= 90) ? a + 32 : a
            if lowerA != b { return false }
        }
        return true
    }

    private static func asciiLowercaseString(scalars: [UnicodeScalar], start: Int, end: Int) -> String {
        var out = ""
        out.reserveCapacity(end - start)
        for idx in start..<end {
            let v = scalars[idx].value
            let lower = (v >= 65 && v <= 90) ? v + 32 : v
            if let s = UnicodeScalar(lower) {
                out.unicodeScalars.append(s)
            }
        }
        return out
    }
}

extension String {
    /// Replaces detected Luhn-valid PANs and context-bound OTPs with `[REDACTED_CARD]` / `[REDACTED_OTP]`.
    nonisolated var redactedSensitivePayload: String {
        SensitivePayloadFilter.redact(self)
    }

    /// Combines structured PAN/OTP scrubbing with AirCue's Layer B log redaction.
    nonisolated var redactedPayloadForLog: String {
        SensitivePayloadFilter.redactForLog(self)
    }
}
